import Foundation
import Network

/// A remote action the watch can hand to the phone.
///
/// A Roku with "Control by mobile apps" set to Limited answers the plain HTTP
/// ECP the watch sends with 403, but still accepts the authenticated
/// `ecp-session` WebSocket. watchOS does not allow that socket outside audio
/// sessions, so the watch relays the action through the phone, which holds one.
enum ECPRelayAction: Equatable, Sendable {
    case keypress(String)
    case launch(String)
}

/// Why the phone could not run a relayed action. The raw values match the
/// failure reasons Roku's own watch app uses.
enum ECPRelayFailure: String, Error, Equatable, Sendable {
    case noNetwork = "NoNetwork"
    case needsReconnect = "NeedsReconnect"
    case noBox = "NoBox"
    /// The watch could not reach the phone at all.
    case phoneUnreachable = "PhoneUnreachable"
}

struct ECPRelayRequest: Equatable, Sendable {
    let action: ECPRelayAction
    let deviceId: String
    let location: String
}

/// The WatchConnectivity message format, `{"keypress": "Select"}` or
/// `{"launch": "12"}` plus routing fields, answered with `{"success": true}` or
/// `{"success": false, "reason": "NeedsReconnect"}`.
enum ECPRelayMessage {
    static let marker = "ecpRelay"

    static func encode(_ request: ECPRelayRequest) -> [String: Any] {
        var message: [String: Any] = [
            marker: 1,
            "deviceId": request.deviceId,
            "location": request.location,
        ]
        switch request.action {
        case let .keypress(key): message["keypress"] = key
        case let .launch(appId): message["launch"] = appId
        }
        return message
    }

    static func decode(_ message: [String: Any]) -> ECPRelayRequest? {
        guard message[marker] != nil,
            let deviceId = message["deviceId"] as? String,
            let location = message["location"] as? String
        else {
            return nil
        }
        let action: ECPRelayAction
        if let key = message["keypress"] as? String {
            action = .keypress(key)
        } else if let appId = message["launch"] as? String {
            action = .launch(appId)
        } else {
            return nil
        }
        return ECPRelayRequest(action: action, deviceId: deviceId, location: location)
    }

    static func encodeReply(_ result: Result<Void, ECPRelayFailure>) -> [String: Any] {
        switch result {
        case .success: ["success": true]
        case let .failure(failure): ["success": false, "reason": failure.rawValue]
        }
    }

    static func decodeReply(_ reply: [String: Any]) -> Result<Void, ECPRelayFailure> {
        if reply["success"] as? Bool == true {
            return .success(())
        }
        let reason = (reply["reason"] as? String).flatMap(ECPRelayFailure.init(rawValue:))
        return .failure(reason ?? .needsReconnect)
    }
}

/// Remembers, per device, when it last refused direct control with a 403, and
/// when the watch last could not reach it while the phone could.
/// `UserDefaults` is thread-safe but not marked `Sendable` in this SDK.
struct ECPRestrictionMemory: Sendable {
    /// How long a refusal is trusted before the watch tries direct HTTP again,
    /// in case the user changed the TV's setting back.
    static let reprobeInterval: TimeInterval = 15 * 60
    /// Shorter, since the watch's Wi-Fi comes back as soon as the wrist is raised.
    static let unreachableReprobeInterval: TimeInterval = 2 * 60

    nonisolated(unsafe) let defaults: UserDefaults
    var prefix = "ecp-restricted-since:"
    var unreachablePrefix = "ecp-unreachable-since:"
    var offlinePrefix = "ecp-offline-since:"

    func restrictedSince(_ deviceId: String) -> Date? {
        defaults.object(forKey: prefix + deviceId) as? Date
    }

    func markRestricted(_ deviceId: String, at date: Date) {
        defaults.set(date, forKey: prefix + deviceId)
    }

    func unreachableSince(_ deviceId: String) -> Date? {
        defaults.object(forKey: unreachablePrefix + deviceId) as? Date
    }

    func markUnreachable(_ deviceId: String, at date: Date) {
        defaults.set(date, forKey: unreachablePrefix + deviceId)
    }

    /// When the watch last got no answer at all from the TV. Routing ignores
    /// it; the UI uses it to stop calling an offline TV limited.
    func offlineSince(_ deviceId: String) -> Date? {
        defaults.object(forKey: offlinePrefix + deviceId) as? Date
    }

    func markOffline(_ deviceId: String, at date: Date) {
        defaults.set(date, forKey: offlinePrefix + deviceId)
    }

    /// A refusal the TV has not been seen offline since.
    func isCurrentlyRestricted(_ deviceId: String) -> Bool {
        guard let restricted = restrictedSince(deviceId) else { return false }
        guard let offline = offlineSince(deviceId) else { return true }
        return restricted > offline
    }

    func clear(_ deviceId: String) {
        defaults.removeObject(forKey: prefix + deviceId)
        defaults.removeObject(forKey: unreachablePrefix + deviceId)
        defaults.removeObject(forKey: offlinePrefix + deviceId)
    }
}

enum ECPDirectResult: Equatable, Sendable {
    case sent
    /// HTTP 403: the TV limits control by mobile apps.
    case refused
    case failed
}

enum ECPRouteOutcome: Equatable, Sendable {
    case sent
    case failed
    /// The TV refused direct control and the phone could not run the action.
    case relayFailed(ECPRelayFailure)
}

/// Decides, for one action, whether the watch talks to the TV directly or
/// through the phone. The phone is used when the TV refuses plain HTTP (403)
/// and when the watch cannot reach the TV at all, since the watch is often on
/// the phone's Bluetooth link rather than the TV's network.
struct ECPWatchRouter: Sendable {
    let memory: ECPRestrictionMemory
    var now: @Sendable () -> Date = { Date() }

    func isRestricted(_ deviceId: String) -> Bool {
        guard let since = memory.restrictedSince(deviceId) else { return false }
        return now().timeIntervalSince(since) < ECPRestrictionMemory.reprobeInterval
    }

    func prefersRelay(_ deviceId: String) -> Bool {
        if isRestricted(deviceId) { return true }
        guard let since = memory.unreachableSince(deviceId) else { return false }
        return now().timeIntervalSince(since) < ECPRestrictionMemory.unreachableReprobeInterval
    }

    func perform(
        deviceId: String,
        direct: @Sendable () async -> ECPDirectResult,
        relay: @Sendable () async -> Result<Void, ECPRelayFailure>
    ) async -> ECPRouteOutcome {
        let skippedDirect = prefersRelay(deviceId)
        var refused = isRestricted(deviceId)
        var unreachable = false
        if !skippedDirect {
            switch await direct() {
            case .sent:
                memory.clear(deviceId)
                return .sent
            case .failed:
                unreachable = true
                memory.markOffline(deviceId, at: now())
            case .refused:
                refused = true
                memory.markRestricted(deviceId, at: now())
            }
        }

        switch await relay() {
        case .success:
            if unreachable {
                memory.markUnreachable(deviceId, at: now())
            }
            return .sent
        case let .failure(failure):
            // Like Roku's own app, try HTTP when the phone cannot help. Only
            // worth it if this action has not already been tried.
            if skippedDirect {
                switch await direct() {
                case .sent:
                    memory.clear(deviceId)
                    return .sent
                case .refused:
                    refused = true
                    memory.markRestricted(deviceId, at: now())
                case .failed:
                    memory.markOffline(deviceId, at: now())
                }
            }
            return refused ? .relayFailed(failure) : .failed
        }
    }
}

/// The device map the phone sends the watch, keyed by device id. The watch can
/// only create a device it has never seen when `udn` is present.
///
/// Every value stays a string, because watch builds that predate a field cast
/// the whole map to `[String: [String: String]]` and drop it if one is not.
/// `apps` is a JSON array of `[id, name, type]` triples from the phone's cache,
/// for when the watch cannot reach the TV to ask itself.
enum WatchDeviceSync {
    typealias DeviceMap = [String: [String: String]]

    struct Inbox {
        private var active: DeviceMap = [:]
        private var pending: DeviceMap = [:]

        // Older phones can send partial maps. Only supersede the devices in this delivery.
        mutating func receive(_ devices: DeviceMap) -> DeviceMap? {
            for (id, fields) in devices where fields["location"] != nil {
                pending[id] = active[id] == fields ? nil : fields
            }
            return active.isEmpty ? advance() : nil
        }

        mutating func advance() -> DeviceMap? {
            active = pending
            pending = [:]
            return active.isEmpty ? nil : active
        }
    }

    /// WatchConnectivity messages are capped near 64 KB across every device.
    static let maxApps = 60

    static func entry(_ device: Device, apps: [AppLink] = []) -> [String: String] {
        var entry = ["location": device.location, "name": device.name, "udn": device.udn]
        if let serial = device.serial {
            entry["serial"] = serial
        }
        if let hiddenAt = device.hiddenAt?.ISO8601Format() {
            entry["hiddenAt"] = hiddenAt
        }
        if let encoded = encodeApps(apps) {
            entry["apps"] = encoded
        }
        return entry
    }

    /// Apple TVs stay on the phone: the watch only speaks ECP.
    static func map(_ devices: [Device], apps: [String: [AppLink]] = [:]) -> DeviceMap {
        Dictionary(
            devices.filter { !$0.isAppleTV }.map { ($0.id, entry($0, apps: apps[$0.id] ?? [])) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    static func encodeApps(_ apps: [AppLink]) -> String? {
        guard !apps.isEmpty else { return nil }
        let triples = apps.prefix(maxApps).map { [$0.id, $0.name, $0.type] }
        guard let data = try? JSONEncoder().encode(triples) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Nil when the entry carries no apps. Icon hashes the watch already has
    /// for an app are kept.
    static func decodeApps(_ fields: [String: String], deviceId: String, existing: [AppLink]) -> [AppLink]? {
        guard let data = fields["apps"]?.data(using: .utf8),
            let triples = try? JSONDecoder().decode([[String]].self, from: data)
        else { return nil }
        let icons = Dictionary(existing.map { ($0.id, $0.iconHash) }, uniquingKeysWith: { first, _ in first })
        return triples.compactMap { triple in
            guard triple.count == 3 else { return nil }
            return AppLink(
                name: triple[1], deviceId: deviceId, id: triple[0], type: triple[2],
                iconHash: icons[triple[0]] ?? nil
            )
        }
    }
}

/// App icons for the watch, which often cannot query the TV itself.
///
/// The phone pushes each icon once as a `transferFile` carrying
/// `fileMetadata`, which reaches the watch even while its app is closed.
/// When the watch still lacks icons it asks for one TV's:
/// `{"appIcons": 1, "deviceId", "location", "missing": [appId]}`. The phone
/// refreshes that TV over its own session if its cache lacks them too, and
/// answers `{"apps", "icons", "iconData"}`: a `WatchDeviceSync` app list, a
/// JSON `{appId: hash}` map, and `{hash: Data}` for as many missing icons as fit.
/// The watch asks again for those that did not fit. Icons are scaled down to
/// watch size first, so their hashes differ from the phone's.
enum WatchIconMessage {
    static let marker = "appIcons"
    static let fileMarker = "roamIcon"
    /// WatchConnectivity replies are capped near 64 KB.
    static let inlineBudget = 48_000

    struct FileInfo: Equatable, Sendable {
        let hash: String
        let deviceId: String
        let appId: String
    }

    static func request(deviceId: String, location: String, missing: [String]) -> [String: Any] {
        [marker: 1, "deviceId": deviceId, "location": location, "missing": missing]
    }

    static func isRequest(_ message: [String: Any]) -> Bool {
        message[marker] != nil
    }

    static func fileMetadata(_ info: FileInfo) -> [String: Any] {
        [fileMarker: info.hash, "deviceId": info.deviceId, "appId": info.appId]
    }

    static func decodeFileMetadata(_ metadata: [String: Any]?) -> FileInfo? {
        guard let hash = metadata?[fileMarker] as? String,
            let deviceId = metadata?["deviceId"] as? String,
            let appId = metadata?["appId"] as? String
        else { return nil }
        return FileInfo(hash: hash, deviceId: deviceId, appId: appId)
    }

    static func encodeIcons(_ icons: [String: String]) -> String? {
        guard !icons.isEmpty, let data = try? JSONEncoder().encode(icons) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decodeIcons(_ string: String?) -> [String: String] {
        guard let data = string?.data(using: .utf8),
            let icons = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return icons
    }

    /// Icon bytes the watch can trust: the hash names the file.
    static func verified(_ data: Data, hash: String) -> Bool {
        !data.isEmpty && fastHashData(data: data) == hash
    }
}

/// Asks the phone to scan its network for TVs, since the watch cannot send the
/// SSDP multicast itself. The reply is a `WatchDeviceSync` map of every device
/// the phone knows once the scan ends.
enum WatchDiscoveryMessage {
    static let marker = "discoverDevices"
    /// Well inside the WatchConnectivity reply window.
    static let scanDuration: TimeInterval = 6

    static func request() -> [String: Any] {
        [marker: 1]
    }

    static func isRequest(_ message: [String: Any]) -> Bool {
        message[marker] != nil
    }
}

/// Devices the user deleted on the watch, so a phone sync does not bring them back.
enum WatchDeletedDevices {
    private static let key = "watch-deleted-device-ids"

    static func contains(_ id: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(id) ?? false
    }

    static func remember(_ id: String) {
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !ids.contains(id) else { return }
        ids.append(id)
        UserDefaults.standard.set(ids, forKey: key)
    }

    static func forget(_ id: String) {
        let ids = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != id }
        UserDefaults.standard.set(ids, forKey: key)
    }
}

/// Headphones mode on the watch, relayed by the phone.
///
/// The watch's own Wi-Fi goes idle when the wrist drops, so the TV cannot
/// stream to it directly. The phone runs the mobile SAS session and forwards
/// the audio over TCP on the watch's default route, which crosses the phone.
///
/// Start: `{"audioRelay": "start", "deviceId", "location"}`, answered with
/// `{"host", "port", "token"}` or `{"error"}`. Stop: `{"audioRelay": "stop"}`.
/// Check: `{"audioRelay": "check", "deviceId", "location"}`.
///
/// Stream: frames of a big-endian UInt16 length and a payload. The phone sends
/// one 10 ms Opus packet (48 kHz stereo) per frame. The watch sends the token
/// first, then its playback latency in milliseconds as a UInt16 payload.
enum WatchAudioRelayMessage {
    static let marker = "audioRelay"
    static let tokenLength = 16

    struct Endpoint: Sendable {
        let host: String
        let port: UInt16
        let token: Data
    }

    static func start(deviceId: String, location: String) -> [String: Any] {
        [marker: "start", "deviceId": deviceId, "location": location]
    }

    static func stop() -> [String: Any] {
        [marker: "stop"]
    }

    /// Asks whether the TV can be relayed, answered with `{"supported": Bool}` or `{"error"}`.
    static func check(deviceId: String, location: String) -> [String: Any] {
        [marker: "check", "deviceId": deviceId, "location": location]
    }

    static func endpointReply(_ endpoint: Endpoint) -> [String: Any] {
        ["host": endpoint.host, "port": Int(endpoint.port), "token": endpoint.token]
    }

    static func errorReply(_ message: String) -> [String: Any] {
        ["error": message]
    }

    static func decodeReply(_ reply: [String: Any]) -> Result<Endpoint, WatchAudioRelayError> {
        if let host = reply["host"] as? String,
           let port = (reply["port"] as? Int).flatMap(UInt16.init(exactly:)),
           let token = reply["token"] as? Data, token.count == tokenLength
        {
            return .success(Endpoint(host: host, port: port, token: token))
        }
        return .failure(.phoneFailed(reply["error"] as? String))
    }

    static func frame(_ payload: some Collection<UInt8>) -> Data {
        var data = Data(capacity: payload.count + 2)
        data.append(UInt8(truncatingIfNeeded: payload.count >> 8))
        data.append(UInt8(truncatingIfNeeded: payload.count))
        data.append(contentsOf: payload)
        return data
    }

    static func latencyPayload(milliseconds: Int) -> [UInt8] {
        let clamped = UInt16(clamping: milliseconds)
        return [UInt8(clamped >> 8), UInt8(clamped & 0xFF)]
    }
}

enum WatchAudioRelayError: Error, LocalizedError, Equatable {
    case phoneUnreachable
    case phoneFailed(String?)
    case connectFailed
    case streamEnded
    case stalled

    var errorDescription: String? {
        switch self {
        case .phoneUnreachable:
            String(
                localized: "Headphones mode needs your iPhone nearby with Roam installed.",
                comment: "Error when the watch can't reach the phone to start headphones mode"
            )
        case let .phoneFailed(reason):
            reason ?? String(
                localized: "Your iPhone couldn't start headphones mode.",
                comment: "Error when the phone fails to start headphones mode for the watch"
            )
        case .connectFailed:
            String(
                localized: "Couldn't connect to the audio stream from your iPhone.",
                comment: "Error when the watch can't open the headphones mode stream from the phone"
            )
        case .streamEnded:
            String(
                localized: "Your iPhone stopped sending audio.",
                comment: "Error when the phone ends the headphones mode audio stream"
            )
        case .stalled:
            String(
                localized: "Lost the audio stream from your iPhone.",
                comment: "Error when the watch stops receiving headphones mode audio from the phone"
            )
        }
    }
}

extension NWConnection {
    /// Reads one relay frame: a big-endian UInt16 length, then that many bytes.
    func receiveRelayFrame() async throws -> [UInt8] {
        let header = try await receiveExactly(2)
        let length = Int(header[0]) << 8 | Int(header[1])
        return length == 0 ? [] : try await receiveExactly(length)
    }

    private func receiveExactly(_ count: Int) async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: Array(data))
                } else {
                    continuation.resume(throwing: WatchAudioRelayError.streamEnded)
                }
            }
        }
    }
}
