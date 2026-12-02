import Foundation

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

/// Remembers, per device, when it last refused direct control with a 403.
/// `UserDefaults` is thread-safe but not marked `Sendable` in this SDK.
struct ECPRestrictionMemory: Sendable {
    /// How long a refusal is trusted before the watch tries direct HTTP again,
    /// in case the user changed the TV's setting back.
    static let reprobeInterval: TimeInterval = 15 * 60

    nonisolated(unsafe) let defaults: UserDefaults
    var prefix = "ecp-restricted-since:"

    func restrictedSince(_ deviceId: String) -> Date? {
        defaults.object(forKey: prefix + deviceId) as? Date
    }

    func markRestricted(_ deviceId: String, at date: Date) {
        defaults.set(date, forKey: prefix + deviceId)
    }

    func clear(_ deviceId: String) {
        defaults.removeObject(forKey: prefix + deviceId)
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
/// through the phone.
struct ECPWatchRouter: Sendable {
    let memory: ECPRestrictionMemory
    var now: @Sendable () -> Date = { Date() }

    func prefersRelay(_ deviceId: String) -> Bool {
        guard let since = memory.restrictedSince(deviceId) else {
            return false
        }
        return now().timeIntervalSince(since) < ECPRestrictionMemory.reprobeInterval
    }

    func perform(
        deviceId: String,
        direct: @Sendable () async -> ECPDirectResult,
        relay: @Sendable () async -> Result<Void, ECPRelayFailure>
    ) async -> ECPRouteOutcome {
        let skippedDirect = prefersRelay(deviceId)
        if !skippedDirect {
            switch await direct() {
            case .sent:
                memory.clear(deviceId)
                return .sent
            case .failed:
                return .failed
            case .refused:
                memory.markRestricted(deviceId, at: now())
            }
        }

        switch await relay() {
        case .success:
            return .sent
        case let .failure(failure):
            // Like Roku's own app, try HTTP when the phone cannot help. Only
            // worth it if this action has not already been refused.
            if skippedDirect {
                switch await direct() {
                case .sent:
                    memory.clear(deviceId)
                    return .sent
                case .refused:
                    memory.markRestricted(deviceId, at: now())
                case .failed:
                    break
                }
            }
            return .relayFailed(failure)
        }
    }
}
