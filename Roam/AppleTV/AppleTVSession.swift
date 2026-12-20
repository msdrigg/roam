import Foundation
import OSLog
import RoamAppleTV
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

enum AppleTVSessionError: LocalizedError {
    case notConnected
    case notPaired

    var errorDescription: String? {
        switch self {
        case .notConnected:
            String(
                localized: "Couldn't connect to the Apple TV",
                comment: "Error when a command is sent to an Apple TV that is not connected"
            )
        case .notPaired:
            String(
                localized: "This Apple TV needs to be paired again. Delete it in Settings and add it back.",
                comment: "Error when an Apple TV has no stored pairing keys"
            )
        }
    }
}

/// A long-lived Companion connection to one paired Apple TV. Reconnects with
/// backoff, looks the TV up again over Bonjour when its address stops
/// answering, and reconnects when the app returns to the foreground.
@MainActor
final class AppleTVSession {
    enum State: Equatable {
        case connecting
        case connected
        case disconnected
    }

    /// Stands in for a Roku textedit id, so the keyboard UI treats an Apple TV
    /// text field like a Roku one.
    static let texteditID = "apple-tv"

    let deviceID: String
    private(set) var device: Device
    private(set) var state: State = .disconnected
    private(set) var focusedText: String?
    private(set) var paired = true

    var onStateChange: (State) -> Void = { _ in }
    var onTextFocusChange: (String?) -> Void = { _ in }

    private var client: AppleTVClient?
    private var connectionTask: Task<Void, Never>?
    private var lostConnection: CheckedContinuation<Void, Never>?
    private var touchQueue: AsyncStream<(AppleTVTouchPhase, Double, Double, TimeInterval)>.Continuation?
    private var touchTask: Task<Void, Never>?
    private var foregroundObserver: (any NSObjectProtocol)?
    private var lastAppsRefresh: Date?
    private var isShutdown = false
    private var attempt = 0
    private var connectionLost = false

    private static let appsRefreshInterval: TimeInterval = 10 * 60

    init(device: Device) {
        self.deviceID = device.id
        self.device = device
    }

    func start() {
        guard !isShutdown, connectionTask == nil else { return }
        AppleTVSessionRegistry.register(self)
        let (stream, continuation) = AsyncStream<(AppleTVTouchPhase, Double, Double, TimeInterval)>.makeStream(
            bufferingPolicy: .bufferingNewest(64))
        touchQueue = continuation
        touchTask = Task { [weak self] in
            for await (phase, x, y, uptime) in stream {
                guard let client = self?.client else { continue }
                do {
                    try await client.touch(phase, x: x, y: y, uptime: uptime)
                } catch {
                    Log.connection.notice("Apple TV touch failed: \(error, privacy: .public)")
                }
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: Self.didBecomeActive, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconnectNow()
            }
        }
        connectionTask = Task { [weak self] in
            await self?.runConnectionLoop()
        }
    }

    func shutdown() async {
        isShutdown = true
        AppleTVSessionRegistry.unregister(self)
        connectionTask?.cancel()
        connectionTask = nil
        resumeLostConnection()
        touchQueue?.finish()
        touchTask?.cancel()
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
        foregroundObserver = nil
        let client = client
        self.client = nil
        setFocusedText(nil)
        setState(.disconnected)
        await client?.disconnect()
    }

    /// Skips the rest of the backoff when the session is down, for a network
    /// change or a return to the foreground.
    func reconnectNow() {
        guard !isShutdown, state != .connected else { return }
        Log.connection.notice("Reconnecting to Apple TV \(self.deviceID, privacy: .public) now")
        connectionTask?.cancel()
        resumeLostConnection()
        connectionTask = Task { [weak self] in
            await self?.runConnectionLoop()
        }
    }

    func waitUntilConnected(timeout: TimeInterval) async throws {
        let deadline = Date.now.addingTimeInterval(timeout)
        while state != .connected {
            if !paired { throw AppleTVSessionError.notPaired }
            guard Date.now < deadline, !Task.isCancelled else { throw AppleTVSessionError.notConnected }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Commands

    func press(_ button: RemoteButton) async throws {
        let client = try connectedClient()
        do {
            if button == .power {
                if (try? await client.isPoweredOn()) == false {
                    try await client.powerOn()
                } else {
                    try await client.powerOff()
                }
            } else if let keyPress = button.appleTVKeyPress {
                Log.connection.notice(
                    "Apple TV press \(button.description, privacy: .public) as \(keyPress.button.rawValue, privacy: .public) \(String(describing: keyPress.action), privacy: .public)")
                try await client.press(keyPress.button, keyPress.action)
            } else {
                Log.connection.notice("No Apple TV equivalent for \(button.description, privacy: .public)")
            }
        } catch {
            commandFailed(error)
            throw error
        }
    }

    /// Typed characters go into the focused text field. With none focused,
    /// only the keys that map to remote buttons do anything.
    func pressCharacter(_ character: Character) async throws {
        let button = RemoteButton.fromCharacter(character: character)
        if let focusedText {
            if button == .backspace {
                try await setText(String(focusedText.dropLast()))
            } else if button == nil {
                let client = try connectedClient()
                do {
                    try await client.appendText(String(character))
                } catch {
                    commandFailed(error)
                    throw error
                }
            }
            return
        }
        if let button {
            try await press(button)
        }
    }

    func setText(_ text: String) async throws {
        let client = try connectedClient()
        do {
            if text.isEmpty {
                try await client.clearText()
            } else {
                try await client.setText(text)
            }
        } catch {
            commandFailed(error)
            throw error
        }
    }

    func launchApp(_ bundleID: String) async throws {
        let client = try connectedClient()
        do {
            try await client.launch(bundleID: bundleID)
        } catch {
            commandFailed(error)
            throw error
        }
    }

    /// Falls back to launching the app when the TV refuses the URL, which it
    /// answers with a protocol error and keeps the connection up.
    func openLaunchTarget(_ target: AppleTVLaunchTarget) async throws {
        if let url = target.url {
            do {
                try await open(url)
                return
            } catch AppleTVError.protocolError where target.bundleID != nil {
                Log.connection.notice("Apple TV refused \(url, privacy: .public), launching the app instead")
            }
        }
        guard let bundleID = target.bundleID else { throw AppleTVError.protocolError("No way to open this link") }
        try await launchApp(bundleID)
    }

    func open(_ url: URL) async throws {
        let client = try connectedClient()
        do {
            try await client.launch(url: url)
        } catch {
            commandFailed(error)
            throw error
        }
    }

    /// Sends touches in order without making the caller wait on the network.
    /// `x` and `y` run 0...1000 from the top-left.
    func touch(_ phase: AppleTVTouchPhase, x: Double, y: Double, uptime: TimeInterval) {
        guard state == .connected else { return }
        touchQueue?.yield((phase, min(max(x, 0), 1000), min(max(y, 0), 1000), uptime))
    }

    func apps() async throws -> [AppleTVApp] {
        let client = try connectedClient()
        do {
            return try await client.apps()
        } catch {
            commandFailed(error)
            throw error
        }
    }

    /// Stores the TV's app list with App Store icons, at most every ten
    /// minutes unless `force` is set.
    func refreshApps(force: Bool = false) async {
        guard state == .connected else { return }
        if !force, let lastAppsRefresh, Date.now.timeIntervalSince(lastAppsRefresh) < Self.appsRefreshInterval {
            return
        }
        lastAppsRefresh = .now
        do {
            let apps = try await apps()
            let deviceID = deviceID
            let links = apps.map { AppLink(name: $0.name, deviceId: deviceID, id: $0.bundleID, type: "appl") }
            await RoamDataHandler.shared.refreshApps(
                deviceId: deviceID, fetched: links, iconsCurrentSince: AppleTVAppIcons.currentSince
            ) { app in
                await AppleTVAppIcons.icon(bundleID: app.id, name: app.name)
            }
        } catch {
            lastAppsRefresh = nil
            Log.data.error("Could not refresh Apple TV apps: \(error, privacy: .public)")
        }
    }

    // MARK: - Connection

    func connectedClient() throws -> AppleTVClient {
        guard let client, state == .connected else {
            reconnectNow()
            throw paired ? AppleTVSessionError.notConnected : AppleTVSessionError.notPaired
        }
        return client
    }

    private func commandFailed(_ error: any Error) {
        Log.connection.error("Apple TV command failed: \(error, privacy: .public)")
        if let error = error as? AppleTVError, Self.dropsConnection(error) {
            resumeLostConnection()
        }
    }

    private static func dropsConnection(_ error: AppleTVError) -> Bool {
        switch error {
        case .connectionFailed, .timeout, .notPaired:
            true
        case .notImplemented, .wrongPIN, .pairingFailed, .backOff, .busy, .protocolError:
            false
        }
    }

    private func runConnectionLoop() async {
        var delay: TimeInterval = 1
        while !Task.isCancelled, !isShutdown {
            await connectOnce()
            guard !Task.isCancelled, !isShutdown, paired else { return }
            if state == .connected {
                delay = 1
                continue
            }
            Log.connection.notice("Retrying Apple TV connection in \(delay, privacy: .public)s")
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 60)
        }
    }

    /// Connects, then returns once the connection is lost.
    private func connectOnce() async {
        attempt += 1
        let mine = attempt
        connectionLost = false
        guard let credentials = AppleTVCredentialStore.load(deviceID: deviceID) else {
            Log.connection.error("No Apple TV credentials for \(self.deviceID, privacy: .public)")
            paired = false
            setState(.disconnected)
            return
        }
        guard let service = AppleTVDevices.service(for: device) else {
            Log.connection.error("Apple TV \(self.deviceID, privacy: .public) has no usable address")
            setState(.disconnected)
            await resolveAddress()
            return
        }

        let client = AppleTVClient(service: service, credentials: credentials)
        setState(.connecting)
        do {
            try await client.connect()
        } catch {
            Log.connection.error("Apple TV connect to \(service.host, privacy: .public) failed: \(error, privacy: .public)")
            await client.disconnect()
            guard mine == attempt, !isShutdown else { return }
            setState(.disconnected)
            if case .notPaired = error as? AppleTVError {
                paired = false
                return
            }
            await resolveAddress()
            return
        }
        guard mine == attempt, !Task.isCancelled, !isShutdown else {
            await client.disconnect()
            return
        }

        self.client = client
        setState(.connected)
        Log.connection.notice("Connected to Apple TV \(service.host, privacy: .public)")
        await markOnline()
        Task { await self.refreshApps() }

        let watcher = Task {
            await withDiscardingTaskGroup { group in
                group.addTask {
                    for await state in client.stateUpdates {
                        if case .connected = state { continue }
                        if case .connecting = state { continue }
                        await self.resumeLostConnection()
                        return
                    }
                }
                group.addTask {
                    for await text in client.textFocusUpdates {
                        await self.setFocusedText(text)
                    }
                }
            }
        }
        if !connectionLost {
            await withCheckedContinuation { continuation in
                lostConnection = continuation
            }
        }
        watcher.cancel()
        await client.disconnect()
        guard mine == attempt, !isShutdown else { return }
        self.client = nil
        setFocusedText(nil)
        setState(.disconnected)
        Log.connection.notice("Lost the Apple TV connection to \(service.host, privacy: .public)")
    }

    private func resumeLostConnection() {
        connectionLost = true
        lostConnection?.resume()
        lostConnection = nil
    }

    /// Finds the TV again by its Bonjour id and saves its new address.
    private func resolveAddress() async {
        guard let serviceID = device.appleTVServiceID else { return }
        let found = await AppleTVDiscovery.scan(duration: 3).first { $0.id == serviceID }
        guard let found, !Task.isCancelled else { return }
        let location = Device.companionLocation(host: found.host, port: found.port)
        guard location != device.location else { return }
        Log.connection.notice("Apple TV \(self.deviceID, privacy: .public) moved to \(found.host, privacy: .public)")
        device.location = location
        try? await RoamDataHandler.shared.updateDeviceLocation(id: deviceID, location: location)
    }

    private func markOnline() async {
        guard var stored = await RoamDataHandler.shared.requestDevice(id: deviceID) else { return }
        if let lastOnlineAt = stored.lastOnlineAt, Date.now.timeIntervalSince(lastOnlineAt) < 30 {
            return
        }
        stored.lastOnlineAt = .now
        try? await RoamDataHandler.shared.setDeviceDetails(device: stored)
    }

    private func setState(_ new: State) {
        guard state != new else { return }
        state = new
        onStateChange(new)
    }

    private func setFocusedText(_ text: String?) {
        guard focusedText != text else { return }
        focusedText = text
        onTextFocusChange(text)
    }

    private static var didBecomeActive: Notification.Name {
        #if os(macOS)
            NSApplication.didBecomeActiveNotification
        #else
            UIApplication.didBecomeActiveNotification
        #endif
    }
}

/// The sessions alive in this process, so a Shortcut or the CLI reuses the
/// remote's connection instead of opening a second one.
@MainActor
enum AppleTVSessionRegistry {
    private static var sessions: [String: AppleTVSession] = [:]

    static func register(_ session: AppleTVSession) {
        sessions[session.deviceID] = session
    }

    static func unregister(_ session: AppleTVSession) {
        if sessions[session.deviceID] === session {
            sessions[session.deviceID] = nil
        }
    }

    static func session(for deviceID: String) -> AppleTVSession? {
        sessions[deviceID]
    }
}

/// Runs commands on an Apple TV from outside the remote screen.
enum AppleTVRemote {
    @MainActor
    static func perform<T>(
        on device: Device, timeout: TimeInterval = 8, _ body: @MainActor (AppleTVSession) async throws -> T
    ) async throws -> T {
        if let session = AppleTVSessionRegistry.session(for: device.id) {
            try await session.waitUntilConnected(timeout: timeout)
            return try await body(session)
        }
        let session = AppleTVSession(device: device)
        session.start()
        do {
            try await session.waitUntilConnected(timeout: timeout)
            let result = try await body(session)
            await session.shutdown()
            return result
        } catch {
            await session.shutdown()
            throw error
        }
    }
}
