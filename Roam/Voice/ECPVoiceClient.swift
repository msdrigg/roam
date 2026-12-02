import Foundation

/// `VoiceECPClient` over Roam's `ecp-session` client, which signs in with the
/// shared `client-id` key. Nothing here talks to a Roku cloud service.
struct ECPVoiceClient: VoiceECPClient {
    let session: ECPWebsocketClient
    /// Reads the id from the monitor's textedit notifications. Nil when the
    /// session has no monitor, as in the live test harness.
    let notifiedId: @Sendable () async -> String?

    @MainActor
    init(session: ECPWebsocketClient, monitor: ECPMonitor) {
        self.session = session
        self.notifiedId = { [weak monitor] in await MainActor.run { monitor?.textEditStatus.texteditId } }
    }

    init(session: ECPWebsocketClient, notifiedId: @escaping @Sendable () async -> String? = { nil }) {
        self.session = session
        self.notifiedId = notifiedId
    }

    func launchApp(channelId: String) async throws {
        try await session.launchApp(channelId)
    }

    func pressKey(_ button: RemoteButton) async throws {
        try await session.pressButton(button)
    }

    func openSearch() async throws {
        try await session.openSearch()
    }

    func notifiedTexteditId() async -> String? {
        await notifiedId()
    }

    func queryTexteditId() async throws -> String? {
        try await session.queryTexteditState().id
    }

    func setTextEditText(_ text: String, texteditId: String) async throws {
        try await session.setTextEdit(text, texteditId: texteditId)
    }

    func sendVoiceEvents(sessionId: String, eventsJSON: String) async throws -> Bool {
        let reply = try await session.sendVoiceEvents(sessionId: sessionId, events: eventsJSON)
        return reply.contains("<status>OK</status>")
    }
}
