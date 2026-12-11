#if !os(watchOS) || !WIDGET
import Network
import Dispatch
import OSLog

typealias ECPStateCallback = @Sendable (ECPWebsocketState) -> Void
typealias ECPNotificationCallback = @Sendable (ECPNotification) -> Void
typealias ECPResponseCompletion = @Sendable (Result<ECPResponse, ECPWebsocketClient.ECPError>) -> Void

enum ECPWebsocketState: Equatable, CustomDebugStringConvertible {
    case connected
    case disconnected(Date)
    case connecting(Date)

    var debugDescription: String {
        switch self {
        case .connected:
            return "connected"
        case .disconnected(let date):
            return "disconnected at \(date)"
        case .connecting(let date):
            return "connecting at \(date)"
        }
    }
}

actor ECPWebsocketClient {
    static let PrintAllTraffic = false

    static func logTraffic(_ label: String, data: Data) {
        guard PrintAllTraffic else { return }
        if let text = String(data: data, encoding: .utf8) {
            Log.connection.notice("[TRAFFIC] \(label, privacy: .public) [\(data.count, privacy: .public) bytes text]: \(text, privacy: .public)")
        } else {
            Log.connection.notice("[TRAFFIC] \(label, privacy: .public) [\(data.count, privacy: .public) bytes hex]: \(data.toHexString(), privacy: .public)")
        }
    }

    enum ECPError: Error {
        case requestFailed(String)
        case badKeypress(RemoteButton)
        case noValidInterface([NWInterface])
        case sendFailed(NWError)
        case connectionFailed
        case notImplemented
        case badTexteditId
        case invalidResponse
    }

    var websocketStateUpdated: ECPStateCallback
    var notificationhandler: ECPNotificationCallback
    var responseHandlers: [String: ECPResponseCompletion]
    // Request IDs whose sendCommand was cancelled before `sendMessage` got to
    // register a completion handler. Consumed by `sendMessage`; cleared on
    // every restart via `clearHandlers`.
    private var failedRequestIds: Set<String> = []

    var connection: NWConnection
    var internalState: ECPWebsocketState

    // Set by `shutdown()`. A shut-down client refuses to `start()` again, so
    // a stale start task can never resurrect a client that has been replaced.
    private var isShutdown = false

    var state: ECPWebsocketState {
        internalState
    }

    private let errorWhileWaitingLimit = 2
    private var errorWhileWaitingCount = 0

    // Held volume keys repeat faster than a Roku (or a TV behind it over CEC)
    // applies them. Steps start at least `volumeStepInterval` apart with at
    // most `maxVolumeInFlight` awaiting a response, and presses past
    // `maxVolumeBacklog` are dropped, so releasing a held key leaves at most
    // that many steps still to send. 45ms keeps a 100-press intent inside its
    // 5 second timeout.
    private let volumeStepInterval: Duration = .milliseconds(45)
    private let maxVolumeInFlight = 2
    private let maxVolumeBacklog = 3
    private var volumeBacklog = 0
    private var volumeInFlight = 0
    private var volumeSlotWaiter: CheckedContinuation<Void, Never>?
    private var volumeDirection: RemoteButton?
    private var volumeEpoch = 0
    private var lastVolumeStep: ContinuousClock.Instant?
    private var volumeTail: Task<Bool, Never>?

    private var inError: Bool = false

    private let uuid = UUID()

    let endpoint: NWEndpoint
    let location: URL
    let macs: [String]
    /// The TV's `software-version`, when known, which picks its auth key.
    let firmware: String?
    let model: String?
    private let authUnsupportedHandler: @Sendable () -> Void
    private var authOutcome: ECPAuthOutcome?

    /// Keys to answer the auth challenge with, in order. The client stays on
    /// the one that last worked and moves on only when the TV answers 601.
    private var authKeys: [ECPAuthKey] = []
    private var authKeyIndex = 0
    /// Requests sent before the connection was ready. The framer writes
    /// nothing until auth succeeds, so a 601 retry can send these again on
    /// the next connection instead of failing them.
    private var sentBeforeReady: [String: (message: ECPRequestMessage, timeout: TimeInterval?)] = [:]

    /// One counter for the whole client, the auth request included, so ids
    /// never repeat across reconnects.
    var requestId = 1

    let connectionQueue: DispatchQueue = DispatchQueue.makeNetworkQueue()

    init (
        location: URL,
        macs: [String] = [],
        firmware: String? = nil,
        model: String? = nil,
        websocketStateUpdated: @escaping ECPStateCallback = {_ in },
        notificationHandler: @escaping ECPNotificationCallback = {_ in },
        authUnsupportedHandler: @escaping @Sendable () -> Void = {}
    ) {
        self.websocketStateUpdated = websocketStateUpdated
        self.notificationhandler = notificationHandler
        self.responseHandlers = [:]
        self.internalState = .connecting(.now)

        endpoint = NWEndpoint.url(location)
        self.location = location
        connection = NWConnection(to: endpoint, using: NWParameters.ecp(authKey: .builtIn))
        self.macs = macs
        self.firmware = firmware
        self.model = model
        self.authUnsupportedHandler = authUnsupportedHandler
    }

    deinit {
        if self.connection.state != .cancelled {
            self.connection.cancel()
        }
        let staleHandlers = self.responseHandlers
        self.responseHandlers = [:]
        Log.connection.notice("De-initting \(self.uuid, privacy: .public) for \(self.endpoint.debugDescription, privacy: .public)")
        for handler in staleHandlers.values {
            handler(.failure(.connectionFailed))
        }

    }

    public func cancel() {
        if self.connection.state != .cancelled {
            self.connection.cancel()
        }
        self.clearHandlers()
    }

    /// Permanently retire this client. Unlike `cancel()`, which is part of the
    /// normal error/restart cycle, a shut-down client can never `start()`
    /// again. `ECPMonitor` calls this when replacing the client so that a
    /// still-queued `start()` task for the old client becomes a no-op instead
    /// of resurrecting an orphaned connection.
    public func shutdown() {
        isShutdown = true
        cancel()
    }

    private func newRequestId() -> String {
        let reqId = String(requestId)
        requestId += 1
        return reqId
    }

    public func run<T: Sendable>(_ block: (isolated ECPWebsocketClient) async throws -> T) async rethrows -> T {
        return try await block(self)
    }

    public nonisolated func pressCharacter(_ character: Character) async throws {
        let keypress = getKeypressForKey(key: character)
        try await self.sendKey(keypress)
    }

    public nonisolated func pressButton(_ button: RemoteButton) async throws {
        guard button != .power else {
            await powerToggleDevice()
            return
        }

        guard let keypress = button.apiValue else {
            Log.connection.fault("Bad key with no api value \(button.description, privacy: .public)")
            throw ECPError.badKeypress(button)
        }

        if button == .volumeUp || button == .volumeDown {
            guard let step = await self.enqueueVolumeStep(button, keypress: keypress) else {
                Log.connection.notice("Dropping \(button.description, privacy: .public) - volume backlog full")
                return
            }
            try await step.value
            return
        }

        try await self.sendKey(keypress)
    }

    @discardableResult
    public nonisolated func sendCommand(_ command: ECPRequestMessage, timeout: TimeInterval = 5) async throws -> ECPResponse {
        Log.connection.notice("Sending command \(command.debugDescription, privacy: .public)")

        let reqId = await self.newRequestId()
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ECPResponse, Error>) in
                Task {
                    await self.sendMessage(command, requestId: reqId, timeout: timeout, completion: { response in
                        switch response {
                        case .success(let response):
                            Log.connection.notice("Got success response for message \(response.debugDescription, privacy: .public)")
                            continuation.resume(returning: response)
                        case .failure(let error):
                            Log.connection.notice("Got failure for command \(command.debugDescription, privacy: .public)")
                            continuation.resume(throwing: error)
                        }
                    })
                    // Timeout safety net: fail just this request so the
                    // continuation always resumes. Runs after `sendMessage`
                    // registered the handler, so it can never race ahead of it.
                    try? await Task.sleep(duration: timeout)
                    await self.expireRequest(reqId)
                }
            }
        } onCancel: {
            // Fail only this request - cancelling one caller's task (e.g. a
            // pager page disappearing mid-refresh) must not tear down the
            // shared connection for everyone else.
            Task {
                Log.connection.notice("Failing request \(reqId, privacy: .public) because sendCommand was cancelled")
                await self.failRequest(reqId)
            }
        }

        guard response.isSuccess else {
            throw ECPError.requestFailed(response.status)
        }
        return response
    }

    private nonisolated func sendKey(_ string: String, delay: TimeInterval = 5) async throws {
        try await self.sendCommand(.keyPress(KeyPressRequest(key: string, requestId: "")), timeout: delay)
    }

    public nonisolated func launchApp(_ appId: String, params: [String: String]? = nil, mode: String? = nil) async throws {
        try await self.sendCommand(.launchApp(AppLaunchRequest(requestId: "", channelId: appId, params: params, mode: mode)))
    }

    /// Launches Roku's built-in AV Sync flash-and-beep calibration channel (`639619`).
    /// Async launches on Roku may return status 503 while starting the channel asynchronously.
    public nonisolated func launchRokuAVSync() async {
        let params = [
            "url": "https://ovp-selector.sr.roku.com/v1/1252406c-3f99-4e94-9537-ce67f77bcfeb?format=dash",
            "streamformat": "dash",
        ]
        do {
            try await launchApp("639619", params: params, mode: "async")
        } catch ECPError.requestFailed("503") {
            Log.connection.notice("Roku AV Sync async launch returned 503 (expected while channel starts)")
        } catch {
            Log.connection.warning("Error launching Roku AV Sync: \(error, privacy: .public)")
        }
    }

    public nonisolated func setTextEdit(_ text: String, texteditId: String) async throws {
        guard texteditId != "none" else {
            Log.connection.error("Can't set textedit state with 'none' Textedit ID")
            throw ECPError.badTexteditId
        }

        try await self.sendCommand(.setTexteditState(SetTexteditStateRequest(requestId: "", text: text, texteditId: texteditId)))
    }

    public nonisolated func openSearch() async throws {
        try await self.sendCommand(.search(SearchRequest(requestId: "")))
    }

    /// The open text field's id, nil when the TV reports none, and its text.
    public nonisolated func queryTexteditState() async throws -> (id: String?, text: String?) {
        let response = try await self.sendCommand(.queryTexteditState(TexteditStateQueryRequest(requestId: "")))
        guard case .base(let base) = response, let data = base.contentData else {
            throw ECPError.invalidResponse
        }
        let reply = try JSONDecoder().decode(TexteditStateQueryReply.self, from: data)
        return (reply.openTexteditId, reply.texteditState.text)
    }

    /// The raw `query-active-app` XML.
    public nonisolated func queryActiveApp() async throws -> String {
        let response = try await self.sendCommand(.queryActiveApp(ActiveAppQueryRequest(requestId: "")))
        guard case .base(let base) = response, let data = base.contentData else {
            throw ECPError.invalidResponse
        }
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    /// Returns the reply body, `<send-voice-events><status>OK</status>...`.
    public nonisolated func sendVoiceEvents(sessionId: String, events: String) async throws -> String {
        let response = try await self.sendCommand(
            .requestVoiceService(VoiceServiceRequest(sessionId: sessionId, events: events, requestId: "")))
        guard case .base(let base) = response, let data = base.contentData else {
            return ""
        }
        return String(bytes: data, encoding: .utf8) ?? ""
    }

#if !WIDGET
    public nonisolated func getDeviceInfo() async throws -> DeviceInfo {
        let result = try await self.sendCommand(.queryDeviceInfo(QueryDeviceInfo(requestId: "")))
        // Parse device info from result
        switch result {
        case .base(let resp):
            guard let data = resp.contentData else {
                throw ECPError.invalidResponse
            }
            Self.logTraffic("DeviceInfo XML pre-decode", data: data)
            let decoder = XMLStreamDecoder(.convertFromKebabCase)
            do {
                return try decoder.decode(DeviceInfo.self, from: data)
            } catch {
                Log.connection.error("Error decoding DeviceInfo response \(error, privacy: .public)")
                throw ECPError.invalidResponse
            }
        }
    }

    public nonisolated func getDeviceCapabilities() async throws -> DeviceCapabilities {
        let result = try await self.sendCommand(.queryDeviceCapabilities(QueryAudioDevice(requestId: "")))
        switch result {
        case .base(let resp):
            guard let data = resp.contentData else {
                Log.connection.notice("Error getting device capaibilities -- no content data")
                throw ECPError.invalidResponse
            }

            Self.logTraffic("AudioDevice XML pre-decode", data: data)
            let decoder = XMLStreamDecoder()
            let audioDevice = try decoder.decode(AudioDevice.self, from: data)

            let isDatagramSupported = audioDevice.capabilities.allDestinations?.contains("datagram")
            let rtcpPort = audioDevice.rtpInfo?.rtcpPort

            return DeviceCapabilities(supportsDatagram: isDatagramSupported ?? false, rtcpPort: rtcpPort)
        }
    }

    public nonisolated func getDeviceApps() async throws -> [ AppLink] {
        let result = try await self.sendCommand(.queryDeviceApps(QueryApps(requestId: "")))
        switch result {
        case .base(let resp):
            guard let data = resp.contentData else {
                Log.connection.notice("Error getting device apps -- no content data")
                throw ECPError.invalidResponse
            }

            Self.logTraffic("Apps XML pre-decode", data: data)
            let decoder = XMLStreamDecoder()
            let apps: Apps
            do {
                apps = try decoder.decode(Apps.self, from: data)
            } catch {
                let responseBody = String(bytes: data, encoding: .utf8) ?? data.toHexString()
                Log.connection.error("Error decoding Apps response \(error, privacy: .public). Received \(data.count, privacy: .public) bytes: \(responseBody, privacy: .public)")
                throw error
            }

            return apps
        }
    }
#endif

    public nonisolated func getDeviceAppIcon(_ appId: String) async throws -> Data {
        let result = try await self.sendCommand(.queryAppIcon(QueryAppIcon(requestId: "", channelId: appId)))
        switch result {
        case .base(let resp):
            guard let data = resp.contentData, let contentType = resp.contentType else {
                Log.connection.notice("Error getting device app icon -- no content data")
                throw ECPError.invalidResponse
            }

            return try await decodeImage(data: data, mimeType: contentType)
        }
    }

    public nonisolated func requestEventsNotify(events: String? = nil) async throws {
        // +media-player-state-changed,+power-mode-changed,+volume-changed
        // +ecs-microphone-start,+ecs-microphone-stop,+audio-setting-changed,+audio-settings-invalidated
        try await self.sendCommand(.requestEventsNotify(EventsNotifyRequest(requestId: "", events: events ?? "+textedit-opened,+textedit-changed,+textedit-closed")))
    }

    public nonisolated func powerToggleDevice() async {
        await withDiscardingTaskGroup { taskGroup in
            taskGroup.addTask {
                try? await Task.sleep(for: .milliseconds(200))
                Log.connection.notice("Sending wol to wakeup if not already awake")
                await sendWolToDevice(macs: self.macs)
            }

            taskGroup.addTask {
                try? await self.sendKey(RemoteButton.power.apiValue!, delay: 0.5)
            }
        }
    }

    public func requestHeadphonesMode() async throws {
        let localAddress = try await privateListeningAddress()
        try await self.sendCommand(.configureAudio(ConfigureAudioRequest.headphonesMode(
            hostIp: localAddress,
            requestId: ""
        )))
    }

    /// The IPv4 address of the interface this connection reaches the TV on.
    public func privateListeningAddress() async throws -> String {
        // The local address comes from the connection's path, which a connection that is still
        // coming up (just after launch or a device switch) doesn't have yet.
        try await waitUntilConnected(timeout: .seconds(10))
        guard let connectingInterfaces = connection.currentPath?.availableInterfaces else {
            Log.connection.notice("Error requesting headphones mode: no path")
            throw ECPError.noValidInterface([])
        }

        let localInterfaces = await allAddressedInterfaces()
        let matchedInterface = connectingInterfaces.compactMap({ connectingInterface in
            localInterfaces
                .first(where: { connectingInterface.name == $0.name && $0.isIPv4 })
        }).first
        #if os(watchOS)
            // A connection proxied through the iPhone reports only utun4, which
            // has no address the TV can reach.
            let fallbackInterface = localInterfaces.first {
                $0.isIPv4 && !$0.isLoopback && $0.name.hasPrefix("en")
            }
        #else
            let fallbackInterface: Addressed4NetworkInterface? = nil
        #endif
        guard let localNWInterface = matchedInterface ?? fallbackInterface else {
            Log.connection
                .error(
                    "Connected with interfaces \(connectingInterfaces.map(\.name), privacy: .public) but no match in \(localInterfaces.map(\.name), privacy: .public)"
                )
            throw ECPError.noValidInterface(connectingInterfaces)
        }
        let localAddress = localNWInterface.address.addressString
        Log.connection.notice("Got local address for PL request \(localAddress, privacy: .public)")
        return localAddress
    }

    private func waitUntilConnected(timeout: Duration) async throws {
        let deadline = ContinuousClock.now + timeout
        while state != .connected {
            guard ContinuousClock.now < deadline else {
                throw ECPError.connectionFailed
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func sendMessage(_ inputMessage: ECPRequestMessage, requestId reqId: String, timeout: TimeInterval? = nil, completion: @escaping ECPResponseCompletion) {
        if failedRequestIds.remove(reqId) != nil {
            Log.connection.notice("Not sending request \(reqId, privacy: .public) because it was cancelled before send")
            completion(.failure(.connectionFailed))
            return
        }
        if self.inError {
            Log.connection.notice("Restarting on send message because we are in error state")
            self.start()
        }
        let message = inputMessage.withId(reqId)

        Log.connection.notice("Current response handlers \(self.responseHandlers.count, privacy: .public) and new request \(message.requestId, privacy: .public) with state \(self.state.debugDescription, privacy: .public) and ws state \(String(describing: self.connection.state), privacy: .public)")
        if Self.PrintAllTraffic {
            Log.connection.notice("[TRAFFIC] OUT request \(message.requestId, privacy: .public): \(message.debugDescription, privacy: .public)")
        }
        self.responseHandlers[reqId] = completion
        if connection.state != .ready {
            sentBeforeReady[reqId] = (message, timeout)
        }
        transmit(message, timeout: timeout)
    }

    private func transmit(_ message: ECPRequestMessage, timeout: TimeInterval?) {
        let metadata = NWProtocolFramer.Message(ecpRequest: message)
        let context = NWConnection.ContentContext(
            identifier: "ecpMessage",
            expiration: UInt64((timeout ?? 0) * 1000),
            metadata: [metadata]
        )

        let sending = self.connection
        sending.send(
            content: nil,
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed({ [weak self] error in
                guard let self = self else {
                    return
                }
                if let error {
                    Task {
                        await self.handleError(error, requestId: message.requestId, from: sending)
                    }
                }
            })
        )
    }

    private func enqueueVolumeStep(_ button: RemoteButton, keypress: String) -> Task<Void, Error>? {
        if button != volumeDirection {
            // Reversing direction discards the steps still queued the other way.
            volumeDirection = button
            volumeEpoch += 1
            volumeBacklog = 0
        }
        guard volumeBacklog < maxVolumeBacklog else {
            return nil
        }
        volumeBacklog += 1

        let epoch = volumeEpoch
        let previous = volumeTail
        // Resolves once this step holds an in-flight slot, or false if a
        // reversal made it stale. Steps start in press order.
        let dispatch = Task<Bool, Never> {
            _ = await previous?.value
            if epoch == self.volumeEpoch, let last = self.lastVolumeStep {
                try? await Task.sleep(until: last + self.volumeStepInterval)
            }
            while epoch == self.volumeEpoch && self.volumeInFlight >= self.maxVolumeInFlight {
                await withCheckedContinuation { self.volumeSlotWaiter = $0 }
            }
            guard epoch == self.volumeEpoch else {
                return false
            }
            self.volumeInFlight += 1
            self.lastVolumeStep = .now
            return true
        }
        volumeTail = dispatch

        return Task<Void, Error> {
            let shouldSend = await dispatch.value
            defer {
                if epoch == self.volumeEpoch {
                    self.volumeBacklog -= 1
                }
            }
            guard shouldSend else {
                return
            }
            defer {
                self.volumeInFlight -= 1
                self.volumeSlotWaiter?.resume()
                self.volumeSlotWaiter = nil
            }
            try await self.sendKey(keypress)
        }
    }

    private func clearHandlers() {
        Log.connection.notice("Clearing handlers")
        let staleHandlers = self.responseHandlers
        self.responseHandlers = [:]
        self.sentBeforeReady = [:]
        self.failedRequestIds = []
        for handler in staleHandlers.values {
            handler(.failure(.connectionFailed))
        }
    }

    /// Fail a single in-flight request without touching the connection. If the
    /// request hasn't been registered yet (the cancel raced ahead of
    /// `sendMessage`), leave a marker so the send fails immediately instead of
    /// leaving its continuation unresumed.
    private func failRequest(_ requestId: String) {
        if let handler = responseHandlers.removeValue(forKey: requestId) {
            handler(.failure(.connectionFailed))
        } else {
            failedRequestIds.insert(requestId)
        }
    }

    /// Timeout expiry for a request that was definitely registered: fail it if
    /// it is still pending, no-op if it already completed.
    private func expireRequest(_ requestId: String) {
        if let handler = responseHandlers.removeValue(forKey: requestId) {
            Log.connection.notice("Request \(requestId, privacy: .public) timed out")
            handler(.failure(.requestFailed("timeout")))
        }
    }

    public func start() {
        guard !isShutdown else {
            Log.connection.notice("Refusing to start ECP client for \(self.endpoint.debugDescription, privacy: .public) because it has been shut down")
            return
        }
        // Detach the old connection's handlers before cancelling it: its
        // asynchronous `.cancelled` callback would otherwise land *after* the
        // new connection reports `.ready` and stomp the fresh state with
        // disconnected/inError.
        let oldConnection = connection
        oldConnection.stateUpdateHandler = nil
        oldConnection.pathUpdateHandler = nil
        oldConnection.betterPathUpdateHandler = nil
        oldConnection.viabilityUpdateHandler = nil
        if oldConnection.state != .cancelled {
            Log.connection.notice("Cancelling existing connection to restart")
            oldConnection.cancel()
        }
        ECPAuthKeyStore.shared.refreshIfStale()
        if authKeyIndex >= authKeys.count {
            authKeys = ECPAuthKeyStore.shared.candidates(firmware: firmware)
            authKeyIndex = 0
        }
        self.clearHandlers()
        let outcome = ECPAuthOutcome()
        authOutcome = outcome
        connection = NWConnection(
            to: endpoint,
            using: NWParameters.ecp(authKey: authKeys[authKeyIndex], authRequestId: newRequestId(), outcome: outcome)
        )
        Log.connection.notice("No longer in error b/c restarting")
        self.inError = false
        connection.pathUpdateHandler = { [weak self] path in
            guard let self else {
                return
            }
            Task {
                await self.pathDidChange(to: path)
            }
        }
        let started = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                return
            }
            Task {
                await self.stateDidChange(to: state, from: started)
            }
        }
        connection.betterPathUpdateHandler = { [weak self] isAvailable in
            guard let self else {
                return
            }
            Task {
                await self.betterPath(isAvailable: isAvailable)
            }
        }
        connection.viabilityUpdateHandler = { [weak self] isViable in
            guard let self else {
                return
            }
            Task {
                await self.viabilityDidChange(isViable: isViable)
            }
        }

        self.reportStateChange(.connecting(.distantPast))
        connection.start(queue: connectionQueue)
        self.listen()
    }

    private func listen() {
        let listening = connection
        listening.receiveMessage { [weak self] (_, context, _, error) in
            guard let self = self else {
                Log.connection.info("Triggering receive message with no self. Dropping ws client...")
                return
            }

            if let error = error {
                Log.connection.warning("Triggering receive message with error")
                Task {
                    await self.handleError(error, from: listening)
                }
                return
            } else {
                Task {
                    await self.listen()
                }
            }

            if let context = context {
                Task {
                    await self.receiveMessage(context: context)
                }
            } else {
                Log.connection.warning("No data context in message")
            }
        }
    }

    private func handleError(_ error: NWError, requestId: String? = nil, from failed: NWConnection? = nil) {
        if let failed, failed !== connection {
            Log.connection.notice("Ignoring error \(error, privacy: .public) from a replaced connection")
            return
        }
        if retryWithNextAuthKey(after: error) {
            return
        }
        noteAuthMethodUnsupported(after: error)
        Log.connection.notice("In error because getting req error")
        self.inError = true
        if let requestId {
            Log.connection.notice("Getting error for req \(requestId, privacy: .public)")
            self.responseHandlers.removeValue(forKey: requestId)?(.failure(.sendFailed(error)))
        }
        self.cancel()
    }

    private func receiveMessage(context: NWConnection.ContentContext) {
        guard context.protocolMetadata.count != 0 || !context.isFinal else {
            Log.connection.notice("Received final message unexpectedly. Shutting down now")
            return
        }
        guard let metadata = context.protocolMetadata(definition: ECPProtocol.definition) as? NWProtocolFramer.Message else {
            Log.connection.warning("Received data without ecp message")
            return
        }
        guard let response = metadata.ecpResponse else {
            Log.connection.warning("Received message without ECP response metadata")
            return
        }

        switch response {
        case .notify(let notify):
            Log.connection.notice("Getting notify \(notify.notifyName, privacy: .public)")
            if Self.PrintAllTraffic {
                Log.connection.notice("[TRAFFIC] IN notify type=\(notify.notifyName, privacy: .public): \(String(describing: notify), privacy: .public)")
            }
            self.notificationhandler(notify)
        case .response(let response):
            Log.connection.notice("Getting success for req \(response.responseId, privacy: .public): \(response.responseType, privacy: .public)")
            if Self.PrintAllTraffic {
                Log.connection.notice("[TRAFFIC] IN response \(response.responseId, privacy: .public) type=\(response.responseType, privacy: .public) status=\(response.status, privacy: .public)")
            }
            if let handler = self.responseHandlers.removeValue(forKey: response.responseId) {
                handler(.success(response))
            } else {
                Log.connection.warning("Received ECP handler for unknown response ID \(response.responseId, privacy: .public)")
            }
        }
    }

    func reportStateChange(_ newState: ECPWebsocketState) {
        switch (self.state, newState) {
        case (.connecting(_), .connecting(_)), (.disconnected(_), .disconnected(_)), (.connected, .connected):
            Log.connection.notice("Ignoring state change because it is the same \(String(describing: newState), privacy: .public)")
            return
        case (.connected, .connecting(_)), (.connected, .disconnected(_)), (.disconnected(_), .connected), (.connecting(_), .connected):
            Log.connection.notice("Entering new state \(String(describing: newState), privacy: .public) from \(String(describing: self.state), privacy: .public)")
            self.internalState = newState
        case (.connecting(let date), .disconnected(_)):
            Log.connection.notice("Disconnecting after attempting connection")
            self.internalState = .disconnected(date)
        case (.disconnected(let date), .connecting(_)):
            Log.connection.notice("connecting after being disconnected")
            self.internalState = .connecting(date)
        }
        self.websocketStateUpdated(self.state)
    }

    func stateDidChange(to state: NWConnection.State, from changed: NWConnection) {
        // A state queued before `start()` replaced the connection describes
        // the old one, and acting on it would fail the new one.
        guard changed === connection else {
            return
        }
        switch state {
        case .ready:
            sentBeforeReady = [:]
            Log.connection.notice("No longer in error with state \(String(describing: state), privacy: .public)")
            self.reportStateChange(.connected)
            self.inError = false
        case .waiting(let error):
            Log.connection.notice("In waiting state, failing with error \(error, privacy: .public). Currently in state \(String(describing: self.connection.state), privacy: .public)")
            self.reportStateChange(.connecting(.now))
            self.inError = true

            /// Workaround to prevent loop while reconnecting
            errorWhileWaitingCount += 1
            if errorWhileWaitingCount >= errorWhileWaitingLimit {
                Log.connection.notice("Cancelling after \(self.errorWhileWaitingLimit, privacy: .public) errors in waiting state")
                self.cancel()
            }
        case .failed(let error):
            if retryWithNextAuthKey(after: error) {
                return
            }
            noteAuthMethodUnsupported(after: error)
            Log.connection.notice("In error with state \(String(describing: state), privacy: .public)")
            self.reportStateChange(.disconnected(.now))
            self.inError = true
            self.handleError(error)
        case .setup, .preparing:
            Log.connection.notice("No longer in error with state \(String(describing: state), privacy: .public)")
            self.reportStateChange(.connecting(.now))
            self.inError = false
            errorWhileWaitingCount = 0
        case .cancelled:
            Log.connection.notice("In error with state \(String(describing: state), privacy: .public)")
            self.reportStateChange(.disconnected(.now))
            self.inError = true
        @unknown default:
            Log.connection.warning("Unknown state \(String(describing: state), privacy: .public)")
        }
    }

    /// On a 601, restarts with the next candidate key and asks for a fresh
    /// key map. Returns false once every candidate has been refused, leaving
    /// the next `start()` to begin again from a freshly loaded list.
    private func retryWithNextAuthKey(after error: NWError) -> Bool {
        guard error == WebsocketError.credentialsRejectedError, !isShutdown, authKeyIndex < authKeys.count else {
            return false
        }
        ECPAuthKeyStore.shared.refreshAfterRejection()
        let refused = authKeys[authKeyIndex].description
        authKeyIndex += 1
        guard authKeyIndex < authKeys.count else {
            Log.connection.error("\(self.endpoint.debugDescription, privacy: .public) refused every auth key, last the \(refused, privacy: .public)")
            return false
        }
        Log.connection.notice("\(self.endpoint.debugDescription, privacy: .public) refused the \(refused, privacy: .public); retrying with the \(self.authKeys[self.authKeyIndex].description, privacy: .public)")

        let pending = sentBeforeReady.compactMap { id, entry in
            responseHandlers.removeValue(forKey: id).map { (id, entry, $0) }
        }
        start()
        for (id, entry, handler) in pending {
            responseHandlers[id] = handler
            sentBeforeReady[id] = entry
            transmit(entry.message, timeout: entry.timeout)
        }
        return true
    }

    /// The TV refused sign-in without offering `client-id`. Reported once per
    /// connection; the reporter limits backend reports to one per TV and
    /// app version.
    private func noteAuthMethodUnsupported(after error: NWError) {
        guard error == WebsocketError.authMethodUnsupportedError, let outcome = authOutcome else {
            return
        }
        authOutcome = nil
        let methods = outcome.offeredMethods ?? []
        Log.connection.error("\(self.endpoint.debugDescription, privacy: .public) refused sign-in and offers only \(methods, privacy: .public)")
        ECPAuthMethodReporter.shared.reportOnce(
            location: location.absoluteString, firmware: firmware, model: model, offeredMethods: methods)
        authUnsupportedHandler()
    }

    func betterPath(isAvailable: Bool) {
        if isAvailable {
            Log.connection.notice("Reconnecting with better path")
        } else {
            Log.connection.notice("Not reconnecting because no better path available")
        }
    }

    func pathDidChange(to path: NWPath) {
        Log.connection.notice("WS path changed to \(String(describing: path), privacy: .public)")
    }

    func viabilityDidChange(isViable: Bool) {
        if isViable {
            // Only report connected when the connection is actually ready -
            // viability alone doesn't mean the websocket handshake completed.
            if case .ready = connection.state {
                self.reportStateChange(.connected)
            }
        } else {
            self.reportStateChange(.disconnected(.now))
        }
        Log.connection.notice("Network viability changed \(isViable, privacy: .public)")
    }
}

extension ECPWebsocketClient {
    public func oneOff<T: Sendable>(timeout: TimeInterval = 5, _ block: @escaping @Sendable (isolated ECPWebsocketClient) async throws -> T) async throws -> T {
        Log.connection.notice("Running quick oneoff with id \(self.uuid, privacy: .public) for endpoint \(self.endpoint.debugDescription, privacy: .public)")
        self.start()
        defer {
            self.cancel()
        }

        return try await withTimeout(delay: timeout) {
            return try await self.run(block)
        }
    }
}
#endif
