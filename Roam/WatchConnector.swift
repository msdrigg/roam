#if os(iOS)
    @preconcurrency import AVFoundation
    import Copus
    import Network
    import UIKit
    import os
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
            if let kind = message[WatchAudioRelayMessage.marker] as? String {
                let deviceId = message["deviceId"] as? String
                let location = message["location"] as? String
                Task {
                    if kind == "check", let deviceId, let location {
                        let supported = await PhoneWatchAudioRelay.shared.supports(deviceId: deviceId, location: location)
                        replyHandler(supported.map { ["supported": $0] } ?? WatchAudioRelayMessage.errorReply("unreachable"))
                    } else if kind == "start", let deviceId, let location {
                        switch await PhoneWatchAudioRelay.shared.start(deviceId: deviceId, location: location) {
                        case let .success(endpoint): replyHandler(WatchAudioRelayMessage.endpointReply(endpoint))
                        case let .failure(error): replyHandler(WatchAudioRelayMessage.errorReply(error.localizedDescription))
                        }
                    } else {
                        await PhoneWatchAudioRelay.shared.stop()
                        replyHandler([:])
                    }
                }
                return
            }
            if WatchDiscoveryMessage.isRequest(message) {
                Task {
                    replyHandler(await PhoneWatchDiscovery.scan())
                }
                return
            }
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
                let apps = await dataHandler.watchSyncApps(for: devices)
                await transferDevices(session, devices: devices, apps: apps)
            }
        }

        @MainActor
        func transferDevices(_ session: WCSession, devices: [Device], apps: [String: [AppLink]] = [:]) {
            let tuple = "\(session.activationState == .activated)-\(session.isPaired)-\(session.isWatchAppInstalled)-\(session.isReachable)"
            Log.watch
                .notice("WCSession with activated-paired-installed-reachable \(tuple, privacy: .public) trying to send devices \(devices.map(\.name), privacy: .public)")
            if session.activationState == .activated && session.isPaired && session.isWatchAppInstalled {
                if devices.count == 0 {
                    Log.watch.notice("Not transfering devices because devices is empty")
                    return
                }
                let sendTimeout = Date(timeIntervalSinceNow: 60 * 60 * 24 * 7)
                let sending = devices.filter { $0.lastSentToWatch ?? Date.distantPast < sendTimeout }
                let deviceMap = WatchDeviceSync.map(sending, apps: apps)
                let transferingDevices = sending.map(\.id)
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
                    Log.watch.error("Error transfering app context for \(transferingDevices, privacy: .public): \(error, privacy: .public)")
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
                    Log.watch.error("Error sending devices \(transferingDevices, privacy: .public) to the watch: \(error, privacy: .public)")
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

    extension RoamDataHandler {
        func watchSyncApps(for devices: [Device]) -> [String: [AppLink]] {
            Dictionary(
                devices.map { ($0.id, requestDeviceApps(deviceId: $0.id)) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    /// Scans for TVs on the watch's behalf. The message may wake the app in the
    /// background, so the scan holds a background task and stays short.
    enum PhoneWatchDiscovery {
        static func scan() async -> [String: Any] {
            let assertion = await MainActor.run { QRunInBackgroundAssertion(name: "roam-watch-discovery") }
            defer { Task { @MainActor in assertion.release() } }

            Log.watch.notice("Scanning for devices on behalf of the watch")
            let discovery = await DeviceDiscoveryActor()
            let duration = WatchDiscoveryMessage.scanDuration
            await withDiscardingTaskGroup { group in
                group.addTask { await discovery.scanSSDPOnce(duration: duration) }
                group.addTask { _ = try? await withTimeout(delay: duration) { await discovery.scanIPV4Once() } }
            }

            guard let dataHandler = try? await RoamDataHandler.sharedChecked() else {
                Log.watch.error("Could not load data handler after scanning for the watch")
                return [:]
            }
            let devices = await dataHandler.requestAllDevices(await dataHandler.requestDeviceList())
            Log.watch.notice("Sending \(devices.count, privacy: .public) devices to the watch after a scan")
            for device in devices {
                await dataHandler.sentToWatch(deviceId: device.id)
            }
            return WatchDeviceSync.map(devices, apps: await dataHandler.watchSyncApps(for: devices))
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

    /// Runs headphones mode for the watch: the phone holds the mobile SAS session
    /// and streams the audio to the watch over `WatchAudioRelayMessage`'s TCP format.
    actor PhoneWatchAudioRelay {
        static let shared = PhoneWatchAudioRelay()

        private var current: Task<Void, Never>?

        func start(deviceId: String, location: String) async -> Result<WatchAudioRelayMessage.Endpoint, WatchAudioRelayError> {
            let assertion = await MainActor.run { QRunInBackgroundAssertion(name: "roam-watch-audio-relay") }
            defer { Task { @MainActor in assertion.release() } }
            await stop()

            let device = await (try? RoamDataHandler.sharedChecked())?.requestDevice(id: deviceId)
            guard let url = URL(string: device?.location ?? location) else {
                return .failure(.phoneFailed("Invalid device address for headphones mode."))
            }
            let ecp = ECPWebsocketClient(
                location: url,
                macs: device?.macs() ?? [],
                firmware: device?.softwareVersion,
                model: device?.modelNumber ?? device?.friendlyModelName
            )
            await ecp.start()
            let host: String
            let link: WatchRelayLink
            do {
                host = try await ecp.privateListeningAddress()
                guard await ecp.supportsMobileSAS() else {
                    await ecp.shutdown()
                    return .failure(.phoneFailed(String(
                        localized: "This TV doesn't support headphones mode on the watch.",
                        comment: "Error when the TV lacks the mobile SAS stream the watch relay needs"
                    )))
                }
                link = try await WatchRelayLink.listen()
            } catch {
                Log.headphones.error("Watch audio relay could not start: \(error, privacy: .public)")
                await ecp.shutdown()
                return .failure(.phoneFailed(error.localizedDescription))
            }

            var token = Data(count: WatchAudioRelayMessage.tokenLength)
            _ = token.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            let endpoint = WatchAudioRelayMessage.Endpoint(host: host, port: link.port, token: token)
            Log.headphones.notice("Watch audio relay listening on \(host, privacy: .public):\(link.port, privacy: .public)")
            current = Task.detached(priority: .userInitiated) {
                await Self.run(ecp: ecp, link: link, token: token)
            }
            return .success(endpoint)
        }

        /// Nil when the TV could not be asked.
        func supports(deviceId: String, location: String) async -> Bool? {
            let assertion = await MainActor.run { QRunInBackgroundAssertion(name: "roam-watch-audio-relay-check") }
            defer { Task { @MainActor in assertion.release() } }
            let device = await (try? RoamDataHandler.sharedChecked())?.requestDevice(id: deviceId)
            guard let url = URL(string: device?.location ?? location) else { return nil }
            let ecp = ECPWebsocketClient(
                location: url,
                macs: device?.macs() ?? [],
                firmware: device?.softwareVersion,
                model: device?.modelNumber ?? device?.friendlyModelName
            )
            await ecp.start()
            let supported = try? await withTimeout(delay: 8) {
                try await ecp.mobileSASSupport()
            }
            await ecp.shutdown()
            Log.headphones.notice("Watch relay support for \(url.absoluteString, privacy: .public): \(String(describing: supported), privacy: .public)")
            return supported
        }

        func stop() async {
            guard let current else { return }
            self.current = nil
            current.cancel()
            await current.value
        }

        private static func run(ecp: ECPWebsocketClient, link: WatchRelayLink, token: Data) async {
            let output = SASRelayOutput(send: { link.send($0) })
            let observers = observeLifecycle()
            defer {
                for observer in observers {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
            do {
                try await withTimeout(delay: 10) {
                    try await link.waitForWatch(token: token)
                }
                Log.headphones.notice("Watch connected to the audio relay")
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        while true {
                            output.setWatchLatency(milliseconds: try await link.receiveLatency())
                        }
                    }
                    group.addTask {
                        try await listenMobileSAS(ecpSession: ecp, output: output, followsHeadphones: false)
                    }
                    group.addTask {
                        while true {
                            try await Task.sleep(for: .seconds(10))
                            let state = await MainActor.run { UIApplication.shared.applicationState.rawValue }
                            let remaining = await MainActor.run { UIApplication.shared.backgroundTimeRemaining }
                            Log.headphones.notice(
                                "Relay health: \(link.statsDescription, privacy: .public), engine running \(output.isRunning, privacy: .public), app state \(state, privacy: .public), background time \(remaining, privacy: .public)"
                            )
                        }
                    }
                    try await group.next()
                    group.cancelAll()
                }
            } catch {
                Log.headphones.notice("Watch audio relay ended: \(error, privacy: .public)")
            }
            link.close()
            await ecp.shutdown()
        }
    }

    extension PhoneWatchAudioRelay {
        fileprivate static func observeLifecycle() -> [NSObjectProtocol] {
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                UIApplication.didEnterBackgroundNotification,
                UIApplication.willEnterForegroundNotification,
                UIApplication.willTerminateNotification,
                AVAudioSession.mediaServicesWereResetNotification,
            ]
            var observers = names.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { _ in
                    Log.headphones.notice("Watch audio relay saw \(name.rawValue, privacy: .public)")
                }
            }
            observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { note in
                let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                Log.headphones.notice(
                    "Watch audio relay interrupted: type \(String(describing: type), privacy: .public), reason \(String(describing: reason), privacy: .public)"
                )
            })
            return observers
        }
    }

    /// The TCP end of the watch relay. Only the connection that presents the
    /// token is kept; the rest are closed.
    final class WatchRelayLink: @unchecked Sendable {
        /// About 1 s of audio. Past this the watch link is stalled and new
        /// frames are dropped rather than queued.
        private static let maxInFlightBytes = 16 * 1024

        private let queue = DispatchQueue(label: "watch-audio-relay-link", qos: .userInteractive)
        private let listener: NWListener
        private var connection: NWConnection?
        private var inFlightBytes = 0
        private var dropped = 0
        private var pending: [NWConnection] = []
        private var watchContinuation: CheckedContinuation<NWConnection, Error>?
        private var token = Data()

        let port: UInt16

        private init(listener: NWListener, port: UInt16) {
            self.listener = listener
            self.port = port
        }

        static func listen() async throws -> WatchRelayLink {
            let params = NWParameters.tcp
            if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
                tcp.noDelay = true
            }
            let listener = try NWListener(using: params)
            let queue = DispatchQueue(label: "watch-audio-relay-listener")
            let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                listener.stateUpdateHandler = { state in
                    let result: Result<UInt16, Error>?
                    switch state {
                    case .ready: result = listener.port.map { .success($0.rawValue) } ?? .failure(MobileSASError.noPort)
                    case let .failed(error): result = .failure(error)
                    default: result = nil
                    }
                    guard let result, resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                listener.newConnectionHandler = { $0.cancel() }
                listener.start(queue: queue)
            }
            let link = WatchRelayLink(listener: listener, port: port)
            listener.newConnectionHandler = { [weak link] connection in
                guard let link else { return connection.cancel() }
                link.queue.async { link.offer(connection) }
            }
            return link
        }

        func waitForWatch(token: Data) async throws {
            let connection = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        self.token = token
                        self.watchContinuation = continuation
                    }
                }
            } onCancel: {
                queue.async {
                    self.watchContinuation?.resume(throwing: CancellationError())
                    self.watchContinuation = nil
                }
            }
            queue.sync { self.connection = connection }
            listener.cancel()
        }

        func receiveLatency() async throws -> Int {
            guard let connection = queue.sync(execute: { self.connection }) else {
                throw WatchAudioRelayError.streamEnded
            }
            return try await withTaskCancellationHandler {
                let payload = try await connection.receiveRelayFrame()
                guard payload.count == 2 else { return 0 }
                return Int(payload[0]) << 8 | Int(payload[1])
            } onCancel: {
                connection.cancel()
            }
        }

        func send(_ payload: some Collection<UInt8>) {
            let frame = WatchAudioRelayMessage.frame(payload)
            queue.async {
                guard let connection = self.connection else { return }
                guard self.inFlightBytes + frame.count <= Self.maxInFlightBytes else {
                    self.dropped += 1
                    if self.dropped.isMultiple(of: 100) {
                        Log.headphones.notice("Watch audio relay dropped \(self.dropped, privacy: .public) frames")
                    }
                    return
                }
                self.inFlightBytes += frame.count
                self.sentFrames += 1
                connection.send(content: frame, completion: .contentProcessed { _ in
                    self.queue.async { self.inFlightBytes -= frame.count }
                })
            }
        }

        private var sentFrames = 0

        var statsDescription: String {
            queue.sync { "\(sentFrames) frames sent, \(dropped) dropped, \(inFlightBytes) bytes in flight" }
        }

        func close() {
            listener.cancel()
            queue.sync {
                connection?.cancel()
                connection = nil
                for candidate in pending {
                    candidate.cancel()
                }
                pending.removeAll()
                watchContinuation?.resume(throwing: CancellationError())
                watchContinuation = nil
            }
        }

        private func offer(_ candidate: NWConnection) {
            guard connection == nil else { return candidate.cancel() }
            pending.append(candidate)
            candidate.start(queue: queue)
            Task {
                let presented = try? await candidate.receiveRelayFrame()
                queue.async {
                    self.pending.removeAll { $0 === candidate }
                    guard presented.map({ Data($0) }) == self.token, let continuation = self.watchContinuation else {
                        candidate.cancel()
                        return
                    }
                    self.watchContinuation = nil
                    continuation.resume(returning: candidate)
                }
            }
        }
    }

    /// Libopus encoder for the relay, one 10 ms frame at a time.
    private final class RelayOpusEncoder {
        private let encoder: OpaquePointer
        private var packet = [UInt8](repeating: 0, count: 1500)

        init?() {
            var error: Int32 = 0
            guard let encoder = opus_encoder_create(
                Int32(SAS.sampleRate), Int32(SAS.channels), OPUS_APPLICATION_AUDIO, &error
            ), error == OPUS_OK else {
                return nil
            }
            self.encoder = encoder
        }

        deinit {
            opus_encoder_destroy(encoder)
        }

        func encode(_ pcm: [Float]) -> ArraySlice<UInt8>? {
            let count = pcm.withUnsafeBufferPointer { input in
                packet.withUnsafeMutableBufferPointer { output in
                    opus_encode_float(encoder, input.baseAddress!, Int32(SAS.frameSamples), output.baseAddress!, Int32(output.count))
                }
            }
            return count > 0 ? packet[0 ..< Int(count)] : nil
        }
    }

    /// A mobile SAS output that sends the audio to the watch instead of playing
    /// it. A silent, mixable engine keeps the app running in the background and
    /// clocks the render side, so the TV-driven playout timing is unchanged.
    final class SASRelayOutput: SASAudioOutputDevice, @unchecked Sendable {
        /// Assumed transport delay from the phone to the watch's buffer.
        private static let transportLatency: TimeInterval = 0.06
        private static let frameFloats = SAS.frameSamples * SAS.channels

        let ring = SASOutputRing()
        private let engine = AVAudioEngine()
        private let send: @Sendable ([UInt8]) -> Void
        private let pcm = OSAllocatedUnfairLock(initialState: [Float]())
        private let watchLatency = OSAllocatedUnfairLock(initialState: 0.3)
        private let queue = DispatchQueue(label: "watch-audio-relay-encode", qos: .userInteractive)
        private var timer: DispatchSourceTimer?
        private var encoder: RelayOpusEncoder?
        private var source: AVAudioSourceNode?
        private var configurationObserver: NSObjectProtocol?

        init(send: @escaping @Sendable ([UInt8]) -> Void) {
            self.send = send
        }

        var latency: TimeInterval {
            watchLatency.withLock { $0 } + Self.transportLatency + AVAudioSession.sharedInstance().ioBufferDuration
        }

        var isRunning: Bool {
            engine.isRunning
        }

        func setWatchLatency(milliseconds: Int) {
            watchLatency.withLock { $0 = Double(milliseconds) / 1000 }
        }

        func start() throws {
            guard let encoder = RelayOpusEncoder() else { throw MobileSASError.decoderUnavailable }
            self.encoder = encoder
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let format = AVAudioFormat(standardFormatWithSampleRate: Double(SAS.sampleRate), channels: AVAudioChannelCount(SAS.channels))!
            let ring = ring
            let pcm = pcm
            let node = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
                let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
                guard buffers.count >= 2,
                      let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                      let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                else { return noErr }
                let frames = Int(frameCount)
                ring.render(left: left, right: right, frames: frames, ticks: mach_absolute_time())
                pcm.withLockUnchecked { pending in
                    // Bounded so a stalled encoder cannot grow this without limit.
                    if pending.count > SAS.sampleRate * SAS.channels {
                        pending.removeAll(keepingCapacity: true)
                    }
                    for i in 0 ..< frames {
                        pending.append(left[i])
                        pending.append(right[i])
                    }
                }
                left.update(repeating: 0, count: frames)
                right.update(repeating: 0, count: frames)
                return noErr
            }
            source = node
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                try? self?.engine.start()
            }
            try engine.start()

            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in
                self?.encodePending()
            }
            self.timer = timer
            timer.resume()
        }

        func stop() {
            timer?.cancel()
            timer = nil
            if let configurationObserver {
                NotificationCenter.default.removeObserver(configurationObserver)
            }
            engine.stop()
            if let source {
                engine.detach(source)
            }
            source = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        private func encodePending() {
            while let frame = pcm.withLock({ pending -> [Float]? in
                guard pending.count >= Self.frameFloats else { return nil }
                defer { pending.removeFirst(Self.frameFloats) }
                return Array(pending.prefix(Self.frameFloats))
            }) {
                if let packet = encoder?.encode(frame) {
                    send(Array(packet))
                }
            }
        }
    }
#endif
