import Foundation
import Synchronization

/// An Apple TV found over Bonjour (`_companion-link._tcp`).
public struct AppleTVService: Sendable, Hashable, Identifiable, Codable {
    /// Stable across IP changes and reboots.
    public var id: String
    public var name: String
    public var host: String
    public var port: UInt16
    public var model: String?

    public init(id: String, name: String, host: String, port: UInt16, model: String?) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.model = model
    }
}

public enum AppleTVDiscovery {
    /// Browses for `duration` seconds and returns every Apple TV seen.
    public static func scan(duration: TimeInterval = 4) async -> [AppleTVService] {
        let latest = Mutex<[AppleTVService]>([])
        let task = Task {
            for await services in browse() { latest.withLock { $0 = services } }
        }
        try? await Task.sleep(for: .seconds(duration))
        task.cancel()
        return latest.withLock { $0 }
    }

    /// Live list of Apple TVs on the network until the stream is cancelled.
    public static func browse() -> AsyncStream<[AppleTVService]> {
        CompanionBrowser.browse()
    }
}

/// Long-term keys from a completed pairing. Store in the Keychain.
public struct AppleTVCredentials: Sendable, Hashable, Codable {
    public var clientID: String
    public var clientPrivateKey: Data
    public var clientPublicKey: Data
    public var serverID: String
    public var serverPublicKey: Data

    public init(clientID: String, clientPrivateKey: Data, clientPublicKey: Data, serverID: String, serverPublicKey: Data) {
        self.clientID = clientID
        self.clientPrivateKey = clientPrivateKey
        self.clientPublicKey = clientPublicKey
        self.serverID = serverID
        self.serverPublicKey = serverPublicKey
    }
}

public enum AppleTVError: Error, Sendable, Equatable {
    case notImplemented
    case connectionFailed(String)
    case wrongPIN
    case pairingFailed(String)
    /// The TV refuses pairing for a while after recent attempts. `seconds` is its stated wait.
    case backOff(seconds: Int?)
    /// Another device is pairing with the TV right now.
    case busy
    case notPaired
    case timeout
    case protocolError(String)
}

/// One pairing attempt. `begin()` makes the TV show a 4-digit PIN; `finish(pin:)` completes it.
public final class AppleTVPairing: Sendable {
    private let session: PairingSession

    public init(service: AppleTVService, clientName: String) {
        session = PairingSession(service: service, clientName: clientName)
    }

    public func begin() async throws { try await session.begin() }

    public func finish(pin: String) async throws -> AppleTVCredentials { try await session.finish(pin: pin) }

    public func cancel() async { await session.cancel() }
}

public enum AppleTVButton: String, Sendable, CaseIterable, Codable {
    case up, down, left, right, select
    case menu, home, playPause, play, pause
    case next, previous, skipForward, skipBackward
    case volumeUp, volumeDown, mute
    case wake, sleep, siri, screensaver
}

public enum AppleTVPressAction: Sendable {
    case tap, doubleTap, hold
}

public enum AppleTVTouchPhase: Sendable {
    case began, moved, ended
    /// A still finger held long enough for a context menu. The iPhone remote
    /// holds Select until the finger lifts.
    case holdBegan, holdEnded
}

public struct AppleTVApp: Sendable, Hashable, Codable, Identifiable {
    public var bundleID: String
    public var name: String
    public var id: String { bundleID }

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

public enum AppleTVConnectionState: Sendable, Equatable {
    case disconnected, connecting, connected
    case failed(AppleTVError)
}
