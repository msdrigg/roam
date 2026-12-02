#if os(iOS)
    import os.log
    @preconcurrency import WatchConnectivity

    final class WatchConnectivity: NSObject, WCSessionDelegate, Sendable {
        static let shared = WatchConnectivity()
        override init() {
            super.init()

            if WCSession.isSupported() {
                Log.watch.notice("Activating iOS WC Sender")
                let session = WCSession.default
                session.delegate = self
                session.activate()
            } else {
                Log.watch.notice("Cannot activate WC receiver because not supported")
            }
        }

        func sessionReachabilityDidChange(_ session: WCSession) {
            Log.watch.notice("WCSession reachability changed to \(session.isReachable, privacy: .public)")
            if session.isReachable {
                transferCurrentDevices(session)
            }
        }

        func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
            Log.watch.notice("WCSession got message from watch to \(message, privacy: .public). Sending devices")
            transferCurrentDevices(session)
        }

        func session(
            _ session: WCSession,
            didReceiveMessage message: [String: Any],
            replyHandler: @escaping ([String: Any]) -> Void
        ) {
            nonisolated(unsafe) let replyHandler = replyHandler
            guard let request = ECPRelayMessage.decode(message) else {
                Log.watch.notice("WCSession got message from watch to \(message, privacy: .public). Sending devices")
                transferCurrentDevices(session)
                replyHandler([:])
                return
            }
            Task {
                let result = await PhoneECPRelay.shared.perform(request)
                replyHandler(ECPRelayMessage.encodeReply(result))
            }
        }

        private func transferCurrentDevices(_ session: WCSession) {
            Task {
                guard let dataHandler = try? await RoamDataHandler.sharedChecked() else {
                    Log.watch.error("Could not load data handler while refreshing devices for watch")
                    return
                }

                let deviceIds = await dataHandler.requestDeviceList()
                let devices = await dataHandler.requestAllDevices(deviceIds)
                await transferDevices(session, devices: devices)
            }
        }

        @MainActor
        func transferDevices(_ session: WCSession, devices: [Device]) {
            let tuple = "\(session.activationState == .activated)-\(session.isPaired)-\(session.isWatchAppInstalled)-\(session.isReachable)"
            Log.watch
                .notice("WCSession with activated-paired-installed-reachable \(tuple, privacy: .public) trying to send devices \(devices.map(\.name), privacy: .public)")
            if session.activationState == .activated && session.isPaired && session.isWatchAppInstalled {
                if devices.count == 0 {
                    Log.watch.notice("Not transfering devices because devices is empty")
                    return
                }
                var deviceMap: [String: [String: String]] = [:]
                var transferingDevicesBuilder: [String] = []
                let sendTimeout = Date(timeIntervalSinceNow: 60 * 60 * 24 * 7)
                for device in devices.filter({ $0.lastSentToWatch ?? Date.distantPast < sendTimeout }) {
                    var map = ["location": device.location, "name": device.name]
                    if let hiddenAt = device.hiddenAt?.ISO8601Format() {
                        map["hiddenAt"] = hiddenAt
                    }
                    deviceMap[device.id] = map

                    transferingDevicesBuilder.append(device.id)
                }
                let transferingDevices = transferingDevicesBuilder
                let completeDeviceMap = deviceMap
                if completeDeviceMap.isEmpty {
                    Log.watch.notice("Not sending because all devices have been sent in the past day")
                    return
                }
                Log.watch.notice("Transferring devices \(devices.map(\.name), privacy: .public) to watch")
                if session.outstandingUserInfoTransfers.count > 0 {
                    Log.watch.notice("Cancelling ongoing transfer because we are creating a new one")
                    session.outstandingUserInfoTransfers.last?.cancel()
                }
                do {
                    try session.updateApplicationContext(completeDeviceMap)
                } catch {
                    Log.watch.error("Error transfering app context \(completeDeviceMap, privacy: .public)")
                }

                session.sendMessage(completeDeviceMap, replyHandler: { @Sendable reply in
                    Task {
                        guard let dataHandler = try? await RoamDataHandler.sharedChecked() else {
                            return
                        }
                        for device in transferingDevices {
                            await dataHandler.sentToWatch(deviceId: device)
                        }
                    }
                    Log.watch.notice("Successfully sent devices to watch with reply \(reply, privacy: .public)")
                }, errorHandler: { @Sendable error in
                    Log.watch.error("Error sending message \(completeDeviceMap, privacy: .public). \(error, privacy: .public)")
                })

                session.transferUserInfo(deviceMap)
            } else {
                Log.watch
                    .notice("Not transfering devices activation state not activated-paired-installed \(tuple)")
            }
        }

        func session(_ session: WCSession, activationDidCompleteWith _: WCSessionActivationState, error: (any Error)?) {
            if let error {
                Log.watch.error("WCSession activated with error: \(error, privacy: .public)")
                Task {
                    await RoamDataHandler.shared.resetWatchData()
                }
            } else {
                Log.watch.notice("WCSession activated no error")
                transferCurrentDevices(session)
            }
        }

        func sessionDidBecomeInactive(_: WCSession) {
            Log.watch.notice("WatchConnectivity session became inactive")

            Task {
                await RoamDataHandler.shared.resetWatchData()
            }
        }

        func sessionDidDeactivate(_: WCSession) {
            Log.watch.notice("WatchConnectivity session deactivated")

            Task {
                await RoamDataHandler.shared.resetWatchData()
            }
        }
    }

    /// Runs actions the watch relays because the TV refused its plain HTTP ECP.
    ///
    /// The message may wake the app in the background, so each action holds a
    /// background task and is bounded well inside the reply timeout. The client
    /// stays up briefly so a run of presses reuses one authenticated session.
    actor PhoneECPRelay {
        static let shared = PhoneECPRelay()
        private static let actionTimeout: TimeInterval = 6
        private static let idleLifetime: Duration = .seconds(30)

        private var client: ECPWebsocketClient?
        private var idleShutdown: Task<Void, Never>?

        func perform(_ request: ECPRelayRequest) async -> Result<Void, ECPRelayFailure> {
            let assertion = await MainActor.run { QRunInBackgroundAssertion(name: "roam-watch-relay") }
            defer { Task { @MainActor in assertion.release() } }

            let device = await (try? RoamDataHandler.sharedChecked())?.requestDevice(id: request.deviceId)
            guard let url = URL(string: device?.location ?? request.location) else {
                return .failure(.noBox)
            }
            let client = await client(for: url, device: device)
            scheduleIdleShutdown()
            do {
                try await withTimeout(delay: Self.actionTimeout) {
                    switch request.action {
                    case let .keypress(key):
                        if key == RemoteButton.power.apiValue {
                            try await client.pressButton(.power)
                        } else {
                            try await client.sendCommand(.keyPress(KeyPressRequest(key: key, requestId: "")))
                        }
                    case let .launch(appId):
                        try await client.launchApp(appId)
                    }
                }
                Log.watch.notice("Ran a relayed watch action on \(url.absoluteString, privacy: .public)")
                return .success(())
            } catch {
                Log.watch.error("Relayed watch action failed on \(url.absoluteString, privacy: .public): \(error, privacy: .public)")
                await self.client?.shutdown()
                self.client = nil
                return .failure(.needsReconnect)
            }
        }

        private func client(for url: URL, device: Device?) async -> ECPWebsocketClient {
            if let client, client.location == url {
                return client
            }
            let old = client
            let fresh = ECPWebsocketClient(
                location: url,
                macs: device?.macs() ?? [],
                firmware: device?.softwareVersion,
                model: device?.modelNumber ?? device?.friendlyModelName
            )
            client = fresh
            await old?.shutdown()
            await fresh.start()
            return fresh
        }

        private func scheduleIdleShutdown() {
            idleShutdown?.cancel()
            idleShutdown = Task {
                try? await Task.sleep(for: Self.idleLifetime)
                guard !Task.isCancelled else { return }
                await self.shutdownIdleClient()
            }
        }

        private func shutdownIdleClient() async {
            await client?.shutdown()
            client = nil
        }
    }
#endif
