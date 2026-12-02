import os.log
import WatchConnectivity

final class WatchConnectivity: NSObject, WCSessionDelegate, Sendable {
    static let shared = WatchConnectivity()

    override init() {
        super.init()

        if WCSession.isSupported() {
            Log.watch.notice("Activating watchOS WC Receiver")
            let session = WCSession.default
            session.delegate = self
            session.activate()
        } else {
            Log.watch.notice("Cannot activate WC receiver because not supported")
        }
    }

    func session(_: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Log.watch.notice("Got application context from iphone \(applicationContext, privacy: .public)")
        handleAddDevices(applicationContext)
    }

    func session(
        _: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        Log.watch.notice("Got message from iphone \(message, privacy: .public)")
        handleAddDevices(message)

        replyHandler([:])
    }

    func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        Log.watch.notice("Got user info from iphone \(userInfo, privacy: .public)")
        handleAddDevices(userInfo)
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        Log.watch.notice("WCSession reachablilty changed from watchOS to: \(session.isReachable, privacy: .public)")
        // Send message to iphone
        session.sendMessage(["message": "please send devices"], replyHandler: { reply in
            self.handleAddDevices(reply)
        }, errorHandler: { error in
            Log.watch.notice("Tried to send from watch with error \(error, privacy: .public)")
        })
    }

    func handleAddDevices(_ devices: [String: Any]) {
        if let deviceMap = devices as? [String: [String: String]] {
            Log.watch.notice("Trying to add devices \(deviceMap, privacy: .public)")
            // Delivery returns before these writes finish, and a suspension
            // while one holds the app-group flock is a 0xdead10cc kill. One
            // expiring-activity assertion covers the whole batch, since each
            // parks a Dispatch worker.
            Task { @MainActor in
                let dontKillAssertion = QRunInBackgroundAssertion(name: "roam-watch-device-sync")
                defer { dontKillAssertion.release() }
                let dataHandler = RoamDataHandler.shared
                for device in deviceMap {
                    if var existingDevice = await dataHandler.requestDevice(id: device.key) {
                        Log.watch
                            .notice("Device aleady exists, only updating name, location \(device.key, privacy: .public)")
                        if let location = device.value["location"] {
                            let name = device.value["name"] ?? existingDevice.name
                            let hiddenAtIso8601 = device.value["hiddenAt"]
                            let hiddenAt = hiddenAtIso8601.flatMap {
                                let formatter = ISO8601DateFormatter()
                                return formatter.date(from: $0)
                            }
                            existingDevice.name = name
                            existingDevice.location = location
                            existingDevice.hiddenAt = hiddenAt
                            try? await dataHandler.setDeviceDetails(
                                device: existingDevice
                            )
                        }
                        continue
                    }
                    if let location = device.value["location"], let udn = device.value["udn"], let serial = device.value["serial"] {
                        let hiddenAtIso8601 = device.value["hiddenAt"]
                        let hiddenAt = hiddenAtIso8601.flatMap {
                            let formatter = ISO8601DateFormatter()
                            return formatter.date(from: $0)
                        }
                        let name = device.value["name"] ?? getGlobalNewDeviceName()
                        _ = try? await dataHandler.addDevice(
                            location: location,
                            friendlyDeviceName: name,
                            udn: udn,
                            serial: serial,
                            hidden: hiddenAt != nil
                        )
                    }
                }
            }
        } else {
            Log.watch
                .warning("Error parsing devices as [String: [String: String]]: \(String(describing: devices))")
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith _: WCSessionActivationState, error: (any Error)?) {
        if let error {
            Log.watch.notice("WCSession activated from watchOS with error \(error, privacy: .public)")
        } else {
            Log.watch.notice("WCSession activated from watchOS successfully!")
        }
        // Send message to iphone
        session.sendMessage(["message": "please send devices"], replyHandler: { reply in
            self.handleAddDevices(reply)
        }, errorHandler: { error in
            Log.watch.notice("Tried to send from watch with error \(error, privacy: .public)")
        })
    }
}

extension WatchConnectivity {
    /// Asks the phone to run `request` over its `ecp-session` connection.
    func relay(_ request: ECPRelayRequest) async -> Result<Void, ECPRelayFailure> {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            Log.watch.notice("Cannot relay to the phone: it is not reachable")
            return .failure(.phoneUnreachable)
        }
        let message = ECPRelayMessage.encode(request)
        return await withCheckedContinuation { continuation in
            session.sendMessage(message, replyHandler: { reply in
                continuation.resume(returning: ECPRelayMessage.decodeReply(reply))
            }, errorHandler: { error in
                Log.watch.notice("Relay to the phone failed: \(error, privacy: .public)")
                continuation.resume(returning: .failure(.phoneUnreachable))
            })
        }
    }
}

/// Runs remote actions from the watch: direct HTTP ECP where the TV allows it,
/// otherwise through the phone.
enum WatchECPRelay {
    static let router = ECPWatchRouter(memory: ECPRestrictionMemory(defaults: .standard))

    static func perform(_ action: ECPRelayAction, on device: Device) async -> ECPRouteOutcome {
        let request = ECPRelayRequest(action: action, deviceId: device.id, location: device.location)
        let macs = device.macs()
        return await router.perform(
            deviceId: device.id,
            direct: { await directECPAction(action, location: request.location, macs: macs) },
            relay: { await WatchConnectivity.shared.relay(request) }
        )
    }

    /// Notes a 403 from a query, so the next action skips direct HTTP.
    static func noteRefused(deviceId: String) {
        router.memory.markRestricted(deviceId, at: Date())
    }
}
