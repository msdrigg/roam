import Foundation

/// The selected device's control channel: ECP for a Roku, Companion for an
/// Apple TV. Views send through this instead of reaching for either client.
enum DeviceRemote: Sendable {
    case roku(ECPWebsocketClient)
    case appleTV(AppleTVSession)

    func pressButton(_ button: RemoteButton) async throws {
        switch self {
        case .roku(let client):
            try await client.pressButton(button)
        case .appleTV(let session):
            try await session.press(button)
        }
    }

    func pressCharacter(_ character: Character) async throws {
        switch self {
        case .roku(let client):
            try await client.pressCharacter(character)
        case .appleTV(let session):
            try await session.pressCharacter(character)
        }
    }

    func launchApp(_ appId: String, params: [String: String]? = nil) async throws {
        switch self {
        case .roku(let client):
            try await client.launchApp(appId, params: params)
        case .appleTV(let session):
            try await session.launchApp(appId)
        }
    }

    func setTextEdit(_ text: String, texteditId: String) async throws {
        switch self {
        case .roku(let client):
            try await client.setTextEdit(text, texteditId: texteditId)
        case .appleTV(let session):
            try await session.setText(text)
        }
    }

    /// Opens a pasted link: a Roku needs it parsed into a channel and content
    /// id, while an Apple TV takes the URL itself. Returns false when a Roku
    /// has no channel for the link.
    func openLink(_ link: String) async throws -> Bool {
        switch self {
        case .roku(let client):
            guard let (appId, params) = parsePastedUrl(link) else { return false }
            try await client.launchApp(appId, params: params)
            return true
        case .appleTV(let session):
            guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme != nil else {
                return false
            }
            try await session.open(url)
            return true
        }
    }

    var isAppleTV: Bool {
        if case .appleTV = self { true } else { false }
    }
}
