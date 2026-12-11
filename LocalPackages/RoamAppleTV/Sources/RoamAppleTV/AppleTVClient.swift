import Foundation
import Synchronization

/// Opens a Companion connection, rediscovering the TV by its stable id when
/// the stored address no longer answers.
func openConnection(
    to service: AppleTVService,
    onEvent: @escaping CompanionConnection.EventHandler = { _, _ in },
    onClose: @escaping CompanionConnection.CloseHandler = { _ in }
) async throws -> (CompanionConnection, AppleTVService) {
    let first = CompanionConnection(host: service.host, port: service.port, onEvent: onEvent, onClose: onClose)
    do {
        try await first.connect(timeout: 4)
        return (first, service)
    } catch {
        let found = await AppleTVDiscovery.scan(duration: 3).first { $0.id == service.id }
        guard let found, found.host != service.host || found.port != service.port else { throw error }
        let second = CompanionConnection(host: found.host, port: found.port, onEvent: onEvent, onClose: onClose)
        try await second.connect()
        return (second, found)
    }
}

/// Values the connection's event callback writes from its own queue.
private final class ClientEvents: Sendable {
    let state = Broadcaster<AppleTVConnectionState>(initial: .disconnected)
    let textFocus = Broadcaster<String?>()
    let power = Broadcaster<Bool>()
    let mediaControlFlags = Mutex<Int64?>(nil)
    let raw = Broadcaster<String>()

    func handle(_ name: String, _ content: OPACKValue) {
        raw.yield("\(name): \(content.debugText())")
        switch name {
        case "_tiStarted":
            textFocus.yield(content["_tiD"]?.dataValue.flatMap { RTI.parseSession($0)?.text } ?? "")
        case "_tiStopped":
            textFocus.yield(nil)
        case "SystemStatus", "TVSystemStatus":
            if let state = content["state"]?.intValue { power.yield(AppleTVClient.isAwake(systemStatus: state)) }
        case "_iMC":
            mediaControlFlags.withLock { $0 = content["_mcF"]?.intValue }
        default:
            break
        }
    }
}

/// Encrypted Companion session to a paired Apple TV
/// (pyatv/protocols/companion/api.py and __init__.py).
public actor AppleTVClient {
    public private(set) var service: AppleTVService
    public let credentials: AppleTVCredentials
    public let clientName: String

    private let events = ClientEvents()
    private var connection: CompanionConnection?
    private var connecting: Task<CompanionConnection, Error>?
    private var sessionID: UInt64 = 0
    private var touchEpoch = ContinuousClock.now
    private var lastInput: ContinuousClock.Instant?
    private var screensaverPossible = true
    private var touchEpochUptime = ProcessInfo.processInfo.systemUptime

    public init(service: AppleTVService, credentials: AppleTVCredentials) {
        self.init(service: service, credentials: credentials, clientName: "Roam")
    }

    public init(service: AppleTVService, credentials: AppleTVCredentials, clientName: String) {
        self.service = service
        self.credentials = credentials
        self.clientName = clientName
    }

    public nonisolated var stateUpdates: AsyncStream<AppleTVConnectionState> { events.state.stream() }

    /// Whether a text field is focused on the TV, and its current contents.
    public nonisolated var textFocusUpdates: AsyncStream<String?> { events.textFocus.stream() }

    /// Power state pushed by the TV: true when awake or showing the screensaver.
    public nonisolated var powerUpdates: AsyncStream<Bool> { events.power.stream() }

    nonisolated var probeEvents: Broadcaster<String> { events.raw }

    // MARK: Connection

    public func connect() async throws {
        _ = try await liveConnection()
    }

    public func disconnect() async {
        connecting?.cancel()
        connecting = nil
        guard let connection else { return }
        self.connection = nil
        if !connection.isClosed {
            _ = try? await connection.request("_sessionStop", ["_srvT": "com.apple.tvremoteservices",
                                                               "_sid": .int(Int64(bitPattern: sessionID))], timeout: 1)
            _ = try? await connection.request("_touchStop", ["_i": 1], timeout: 1)
            _ = try? await connection.request("_tiStop", [:], timeout: 1)
        }
        connection.close()
        events.state.yield(.disconnected)
    }

    func liveConnection() async throws -> CompanionConnection {
        if let connection, !connection.isClosed { return connection }
        if let connecting { return try await connecting.value }
        let task = Task { try await establish() }
        connecting = task
        defer { connecting = nil }
        do {
            let c = try await task.value
            connection = c
            events.state.yield(.connected)
            return c
        } catch {
            let failure = error as? AppleTVError ?? .connectionFailed(error.localizedDescription)
            events.state.yield(.failed(failure))
            throw failure
        }
    }

    private func establish() async throws -> CompanionConnection {
        events.state.yield(.connecting)
        let events = self.events
        let (connection, resolved) = try await openConnection(
            to: service,
            onEvent: { name, content in events.handle(name, content) },
            onClose: { error in
                events.state.yield(error.map { .failed($0) } ?? .disconnected)
                events.textFocus.yield(nil)
            }
        )
        service = resolved
        do {
            try await verify(connection)
            try await handshake(connection)
        } catch {
            connection.close()
            throw error
        }
        return connection
    }

    private func verify(_ connection: CompanionConnection) async throws {
        var verify = PairVerify(credentials: credentials)
        let m2 = try await connection.exchangeAuth(.pairVerifyStart, ["_pd": .data(verify.m1()), "_auTy": 4])
        guard let m2Data = m2["_pd"]?.dataValue else { throw AppleTVError.notPaired }
        let m3 = try verify.m3(fromM2: m2Data)
        let m4 = try await connection.exchangeAuth(.pairVerifyNext, ["_pd": .data(m3)])
        if let m4Data = m4["_pd"]?.dataValue { try verify.handleM4(m4Data) }
        let keys = verify.sessionKeys()
        connection.enableEncryption(output: keys.output, input: keys.input)
    }

    /// Session setup the iOS remote performs after pair-verify, in pyatv's order.
    private func handshake(_ connection: CompanionConnection) async throws {
        let digest = Array(HAPCrypto.hkdf(Data(credentials.clientID.utf8), salt: "Roam", info: "rpid").prefix(6))
        let rpID = digest.map { String(format: "%02x", $0) }.joined()
        let pubID = ([(digest[0] & 0xFE) | 0x02] + digest[1...]).map { String(format: "%02X", $0) }.joined(separator: ":")
        var info: OPACKValue = [
            "_bf": 0,
            "_cf": 512,
            "_clFl": 128,
            "_i": .string(rpID),
            "_idsID": .data(Data(credentials.clientID.utf8)),
            "_pubID": .string(pubID),
            "_sf": 256,
            "_sv": "170.18",
            "model": "iPhone10,6",
            "name": .string(clientName),
        ]
        if ProcessInfo.processInfo.environment["ATV_SYSINFO_NEW"] != nil {  // TEMP
            info = [
                "_bf": 0,
                "_cf": 512,
                "_clFl": 128,
                "_i": .string(rpID),
                "_idsID": .data(Data(credentials.clientID.utf8)),
                "_pubID": .string(pubID),
                "_sf": .int(1_099_511_628_032),
                "_sv": "715.2",
                "_osV": "27.2.1",
                "model": "iPhone17,5",
                "productType": "iPhone17,5",
                "userInterfaceIdiom": "PHONE",
                "name": .string(clientName),
            ]
        }
        if ProcessInfo.processInfo.environment["ATV_NO_SYSINFO"] == nil {  // TEMP
            _ = try await connection.request("_systemInfo", info)
        }

        let touchLate = ProcessInfo.processInfo.environment["ATV_TOUCH_LATE"] != nil  // TEMP
        if !touchLate {
            touchEpoch = .now
            touchEpochUptime = ProcessInfo.processInfo.systemUptime
            _ = try await connection.request("_touchStart", ["_height": 1000.0, "_tFl": 0, "_width": 1000.0])
        }

        let localSID = UInt64(UInt32.random(in: 0...UInt32.max))
        let session = try await connection.request("_sessionStart", ["_srvT": "com.apple.tvremoteservices",
                                                                     "_sid": .int(Int64(localSID))])
        let remoteSID = UInt64(bitPattern: session["_c"]?["_sid"]?.intValue ?? 0)
        sessionID = remoteSID << 32 | localSID

        let inUse = ProcessInfo.processInfo.environment["ATV_INUSE"] != nil  // TEMP
        _ = try? await connection.request("TVRCSessionStart", ["ProtocolVersionKey": "1.2"], timeout: 2,
                                          extra: inUse ? [OPACKPair("_inUseProc", "tvremoted")] : [])
        if ProcessInfo.processInfo.environment["ATV_FETCH"] != nil {  // TEMP: the iPhone remote's start-up requests.
            await withTaskGroup(of: Void.self) { group in
                for name in ["FetchAttentionState", "FetchSiriRemoteInfo", "FetchSupportedActionsEvent",
                             "FetchCurrentNowPlayingInfoEvent", "FetchCurrentTopShelfItemsEvent", "FetchMediaControlStatus"] {
                    group.addTask { _ = try? await connection.request(name, [:], timeout: 3) }
                }
            }
        }
        if touchLate {
            touchEpoch = .now
            touchEpochUptime = ProcessInfo.processInfo.systemUptime
            _ = try await connection.request("_touchStart", ["_height": 1000.0, "_tFl": 0, "_width": 1000.0])
        }

        if let ti = try? await connection.request("_tiStart", [:], timeout: 2) {
            events.textFocus.yield(ti["_c"]?["_tiD"]?.dataValue.flatMap { RTI.parseSession($0)?.text })
        }
        for name in ProcessInfo.processInfo.environment["ATV_NO_INTEREST"] != nil ? [] : ["_iMC", "SystemStatus", "TVSystemStatus"] {
            try connection.event("_interest", ["_regEvents": [.string(name)]])
        }
        if let state = try? await attentionState(connection) {
            events.power.yield(Self.isAwake(systemStatus: state))
        }
    }

    // MARK: Buttons and touch

    /// HID usage codes for `_hidC` (pyatv HidCommand).
    private static func hidCode(_ button: AppleTVButton) -> Int64? {
        switch button {
        case .up: 1
        case .down: 2
        case .left: 3
        case .right: 4
        case .menu: 5
        case .select: 6
        case .home: 7
        case .volumeUp: 8
        case .volumeDown: 9
        case .siri: 10
        case .screensaver: 11
        case .sleep: 12
        case .wake: 13
        case .playPause: 14
        default: nil
        }
    }

    /// Media control codes for `_mcc` (pyatv MediaControlCommand).
    private static func mediaCommand(_ button: AppleTVButton) -> OPACKValue? {
        switch button {
        case .play: ["_mcc": 1]
        case .pause: ["_mcc": 2]
        case .next: ["_mcc": 3]
        case .previous: ["_mcc": 4]
        case .skipForward: ["_mcc": 7, "_skpS": 10.0]
        case .skipBackward: ["_mcc": 7, "_skpS": -10.0]
        default: nil
        }
    }

    private func hid(_ code: Int64, down: Bool) async throws {
        _ = try await liveConnection().request("_hidC", ["_hBtS": down ? 1 : 2, "_hidC": .int(code)])
    }

    /// The screensaver needs minutes without input to start, and the TV does
    /// not push a status event when it does, so a pause is what arms the check.
    private func noteInput() {
        let now = ContinuousClock.now
        if let lastInput, now - lastInput > .seconds(60) { screensaverPossible = true }
        lastInput = now
    }

    private func screensaverShowing() async -> Bool {
        guard screensaverPossible, let connection = try? await liveConnection() else { return false }
        screensaverPossible = false
        return (try? await attentionState(connection)) == 2
    }

    public func press(_ button: AppleTVButton, _ action: AppleTVPressAction = .tap) async throws {
        noteInput()
        // Select does nothing on the screensaver. Menu dismisses it.
        if button == .select, action == .tap, await screensaverShowing() {
            return try await press(.menu)
        }
        if let media = Self.mediaCommand(button) {
            for _ in 0..<(action == .doubleTap ? 2 : 1) {
                _ = try await liveConnection().request("_mcc", media)
            }
            return
        }
        guard let code = Self.hidCode(button) else {
            throw AppleTVError.protocolError("\(button.rawValue) is not available over Companion")
        }
        if button == .wake || button == .sleep {
            // pyatv's power on/off sends only the release.
            try await hid(code, down: false)
            return
        }
        switch action {
        case .tap:
            try await hid(code, down: true)
            try await hid(code, down: false)
        case .doubleTap:
            for _ in 0..<2 {
                try await hid(code, down: true)
                try await hid(code, down: false)
            }
        case .hold:
            try await hid(code, down: true)
            try await Task.sleep(for: .seconds(1))
            try await hid(code, down: false)
        }
    }

    /// Touchpad coordinates run 0...1000 on both axes, origin top-left.
    /// `uptime` is when the touch happened on the `systemUptime` clock, as
    /// `UITouch.timestamp` reports it. The TV derives swipe velocity from these
    /// stamps, and ignores any older than the last it saw, even across
    /// connections, so they are absolute like the iPhone remote's.
    public func touch(_ phase: AppleTVTouchPhase, x: Double, y: Double, uptime: TimeInterval? = nil) async throws {
        switch phase {
        case .holdBegan:
            // Select goes down first, then phase 5 cancels any touch in progress.
            try await hid(6, down: true)
        case .holdEnded:
            try await hid(6, down: false)
            return
        case .began, .moved, .ended:
            break
        }
        noteInput()
        let connection = try await liveConnection()
        let ns: Int64
        if let uptime {
            ns = Int64(uptime * 1_000_000_000)
        } else if ProcessInfo.processInfo.environment["ATV_TOUCH_ABS"] != nil {
            ns = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        } else {
            let elapsed = ContinuousClock.now - touchEpoch
            ns = elapsed.components.seconds * 1_000_000_000 + elapsed.components.attoseconds / 1_000_000_000
        }
        // 1 began, 2 moved, 4 ended. pyatv sends 3 for moves, which the TV
        // treats as a resting finger; 3 on release never ends the touch.
        var phaseCode: Int64 = switch phase {
        case .began: 1
        case .moved: 2
        case .ended: 4
        case .holdBegan, .holdEnded: 5
        }
        // TEMP: touch experiments from atvctl.
        if let codes = ProcessInfo.processInfo.environment["ATV_TOUCH_PHASES"]?.split(separator: ",").compactMap({ Int64($0) }), codes.count == 3 {
            phaseCode = switch phase {
            case .began: codes[0]
            case .moved: codes[1]
            case .ended: codes[2]
            case .holdBegan, .holdEnded: 5
            }
        }
        let (x, y) = phase == .holdBegan ? (0.0, 0.0) : (x, y)
        try connection.event("_hidT", [
            "_ns": .int(max(0, ns)),
            "_tFg": 1,
            "_cx": .int(Int64(min(max(x, 0), 1000))),
            "_tPh": .int(phaseCode),
            "_cy": .int(Int64(min(max(y, 0), 1000))),
        ])
    }

    /// A touchpad swipe from one point to another, sampled every 16 ms like the iOS remote.
    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: TimeInterval = 0.2) async throws {
        let steps = max(2, Int(duration / 0.016))
        try await touch(.began, x: fromX, y: fromY)
        for i in 1..<steps {
            try await Task.sleep(for: .milliseconds(16))
            let t = Double(i) / Double(steps)
            try await touch(.moved, x: fromX + (toX - fromX) * t, y: fromY + (toY - fromY) * t)
        }
        try await Task.sleep(for: .milliseconds(16))
        try await touch(.ended, x: toX, y: toY)
    }

    // MARK: Text input

    private func textSession() async throws -> (CompanionConnection, RTI.Session) {
        let connection = try await liveConnection()
        _ = try? await connection.request("_tiStop", [:], timeout: 2)
        let response = try await connection.request("_tiStart", [:])
        guard let data = response["_c"]?["_tiD"]?.dataValue else {
            events.textFocus.yield(nil)
            throw AppleTVError.protocolError("No text field is focused on the Apple TV")
        }
        guard let session = RTI.parseSession(data) else {
            throw AppleTVError.protocolError("Unreadable text input session")
        }
        return (connection, session)
    }

    private func sendText(_ connection: CompanionConnection, _ payload: Data) throws {
        try connection.event("_tiC", ["_tiV": 1, "_tiD": .data(payload)])
    }

    public func setText(_ text: String) async throws {
        let (connection, session) = try await textSession()
        try sendText(connection, RTI.clearPayload(session: session.uuid))
        if !text.isEmpty { try sendText(connection, RTI.insertPayload(session: session.uuid, text: text)) }
        events.textFocus.yield(text)
    }

    public func appendText(_ text: String) async throws {
        let (connection, session) = try await textSession()
        guard !text.isEmpty else { return }
        try sendText(connection, RTI.insertPayload(session: session.uuid, text: text))
        events.textFocus.yield(session.text + text)
    }

    public func clearText() async throws {
        let (connection, session) = try await textSession()
        try sendText(connection, RTI.clearPayload(session: session.uuid))
        events.textFocus.yield("")
    }

    /// Current contents of the focused text field, or nil when none is focused.
    public func currentText() async throws -> String? {
        let connection = try await liveConnection()
        _ = try? await connection.request("_tiStop", [:], timeout: 2)
        let response = try await connection.request("_tiStart", [:])
        let text = response["_c"]?["_tiD"]?.dataValue.flatMap { RTI.parseSession($0)?.text }
        events.textFocus.yield(text)
        return text
    }

    // MARK: Apps

    public func apps() async throws -> [AppleTVApp] {
        let response = try await liveConnection().request("FetchLaunchableApplicationsEvent", [:], timeout: 10)
        guard let pairs = response["_c"]?.pairs else { throw AppleTVError.protocolError("App list missing") }
        return pairs.compactMap { pair in
            guard let id = pair.key.stringValue else { return nil }
            return AppleTVApp(bundleID: id, name: pair.value.stringValue ?? id)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func launch(bundleID: String) async throws {
        _ = try await liveConnection().request("_launchApp", ["_bundleID": .string(bundleID)], timeout: 10)
    }

    public func launch(url: URL) async throws {
        _ = try await liveConnection().request("_launchApp", ["_urlS": .string(url.absoluteString)], timeout: 10)
    }

    // MARK: Power

    /// SystemStatus values: 1 asleep, 2 screensaver, 3 awake, 4 idle.
    static func isAwake(systemStatus: Int64) -> Bool { systemStatus != 1 }

    private func attentionState(_ connection: CompanionConnection) async throws -> Int64 {
        let response = try await connection.request("FetchAttentionState", [:], timeout: 3)
        guard let state = response["_c"]?["state"]?.intValue else {
            throw AppleTVError.protocolError("Attention state missing")
        }
        return state
    }

    public func powerOn() async throws {
        try await press(.wake)
        events.power.yield(true)
    }

    public func powerOff() async throws {
        try await press(.sleep)
        events.power.yield(false)
    }

    /// Newer tvOS answers FetchAttentionState with "No request handler"; the
    /// last pushed SystemStatus is used then.
    public func isPoweredOn() async throws -> Bool {
        let connection = try await liveConnection()
        if let state = try? await attentionState(connection) {
            let awake = Self.isAwake(systemStatus: state)
            events.power.yield(awake)
            return awake
        }
        if let known = events.power.latest { return known }
        throw AppleTVError.protocolError("Apple TV did not report its power state")
    }
}
