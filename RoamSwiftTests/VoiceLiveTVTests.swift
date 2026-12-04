import Foundation
import Testing
@testable import Roam

/// Runs typed utterances through the real interpreter, executor and
/// `ecp-session` client against a TV, and checks the TV's own state. Off
/// unless `ROAM_LIVE_TV` holds the TV's address. Run it with:
///
///     TEST_RUNNER_ROAM_LIVE_TV=10.168.9.214 xcodebuild test -scheme RoamSwiftTests \
///         -destination platform=macOS -only-testing:RoamSwiftTests/VoiceLiveTVTests
///
/// Signs in with Roam's `client-id` key only. Leaves the TV on its home screen.
private let liveHost = ProcessInfo.processInfo.environment["ROAM_LIVE_TV"]

private final class NotifiedId: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ id: String?) { lock.withLock { value = id } }
    func get() -> String? { lock.withLock { value } }
}

/// Forces the `core.launch` fallback by refusing the `launch` request.
private struct RefuseLaunchRequest: VoiceECPClient {
    let inner: ECPVoiceClient
    func launchApp(channelId: String) async throws { throw VoiceExecutionError(kind: .requestFailed("refused by test")) }
    func pressKey(_ button: RemoteButton) async throws { try await inner.pressKey(button) }
    func openSearch() async throws { try await inner.openSearch() }
    func notifiedTexteditId() async -> String? { await inner.notifiedTexteditId() }
    func queryTexteditId() async throws -> String? { try await inner.queryTexteditId() }
    func setTextEditText(_ text: String, texteditId: String) async throws { try await inner.setTextEditText(text, texteditId: texteditId) }
    func sendVoiceEvents(sessionId: String, eventsJSON: String) async throws -> Bool {
        try await inner.sendVoiceEvents(sessionId: sessionId, eventsJSON: eventsJSON)
    }
}

@Suite(.serialized, .enabled(if: liveHost != nil))
struct VoiceLiveTVTests {
    /// Written to the test host's temporary directory, since hosted test output is not captured.
    static let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("voice-live-report.txt")

    private func report(_ line: String) {
        print("VOICE-LIVE: \(line)")
        let stamped = "\(Date().formatted(.iso8601)) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: Self.reportURL) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            try? handle.close()
        } else {
            try? Data(stamped.utf8).write(to: Self.reportURL)
        }
    }

    @Test(.timeLimit(.minutes(5)))
    func commandsAgainstTheTV() async throws {
        guard #available(macOS 27.0, *) else { return }
        let host = try #require(liveHost)
        let notified = NotifiedId()
        let session = ECPWebsocketClient(
            location: URL(string: "http://\(host):8060/")!,
            notificationHandler: { notification in
                switch notification {
                case .texteditOpened(let state), .texteditChanged(let state): notified.set(state.texteditId)
                case .texteditClosed: notified.set(nil)
                case .other: break
                }
            }
        )
        await session.start()
        let started = ContinuousClock.now
        while await session.state != .connected {
            try #require(ContinuousClock.now - started < .seconds(10), "could not connect to \(host)")
            try await Task.sleep(for: .milliseconds(100))
        }
        try await session.requestEventsNotify()
        let client = ECPVoiceClient(session: session, notifiedId: { notified.get() })
        let context = VoiceSessionContext(
            client: client, apps: try await liveApps(session), locale: Locale(identifier: "en_US"))
        report("connected with client-id auth, \(context.apps.count) apps")

        func activeApp() async throws -> String {
            let xml = try await session.queryActiveApp()
            let id = xml.firstMatch(of: /app id="([^"]+)"/)?.1 ?? "?"
            let name = xml.firstMatch(of: />([^<]+)<\/app>/)?.1 ?? "?"
            return id == "?" ? "? \(xml.replacingOccurrences(of: "\n", with: " "))" : "\(id) \(name)"
        }
        func goHome() async throws {
            try await session.pressButton(.home)
            for _ in 0..<10 {
                try await Task.sleep(for: .seconds(1))
                if try await activeApp().hasPrefix("562859 ") { break }
            }
            try await Task.sleep(for: .seconds(1))
        }
        func run(_ utterance: String) async -> (Result<VoiceCommandOutcome, VoiceCommandFailure>, Duration) {
            let clock = ContinuousClock()
            let start = clock.now
            let result = await LocalVoiceCommandBackend.handle(transcript: utterance, context: context)
            return (result, clock.now - start)
        }

        try await goHome()
        report("start: active app \(try await activeApp())")

        for (utterance, expected) in [("search for star trek", "star trek"), ("the office", "the office")] {
            let (result, took) = await run(utterance)
            try await Task.sleep(for: .milliseconds(500))
            let text = try await session.queryTexteditState().text
            report("search \"\(utterance)\": \(result) in \(took), field text \(text ?? "nil")")
            #expect(text == expected)
            try await goHome()
        }

        for (utterance, appId) in [("open netflix", "12"), ("open hbo", "61322")] {
            let (result, took) = await run(utterance)
            try await Task.sleep(for: .seconds(3))
            let active = try await activeApp()
            report("launch \"\(utterance)\": \(result) in \(took), active \(active)")
            #expect(active.hasPrefix(appId + " "))
            try await goHome()
        }

        let coreLaunch = VoiceSessionContext(
            client: RefuseLaunchRequest(inner: client), apps: context.apps, locale: context.locale)
        let forced = await LocalVoiceCommandBackend.handle(transcript: "open youtube", context: coreLaunch)
        var afterCore = ""
        for second in 1...8 {
            try await Task.sleep(for: .seconds(1))
            afterCore = try await activeApp()
            report("core.launch fallback +\(second)s active \(afterCore)")
            if afterCore.hasPrefix("837 ") { break }
        }
        report("core.launch fallback \"open youtube\": \(forced), active \(afterCore)")
        #expect(afterCore.hasPrefix("837 "))

        // Search from inside an app, where the first `search` may be ignored.
        let (inApp, inAppTook) = await run("search for the bear")
        try await Task.sleep(for: .milliseconds(500))
        let inAppText = try await session.queryTexteditState().text
        report("search from inside YouTube: \(inApp) in \(inAppTook), field text \(inAppText ?? "nil")")
        try await goHome()

        // Status only: nothing is playing, so on-screen effect is not checked.
        let executor = VoiceCommandExecutor(client: client)
        var intents = VoiceTransportRoutes.table.values.map(\.intent).sorted()
        intents.append("transport.notareal")
        for intent in intents {
            let json = try VoiceEventBuilder.eventsJSON(
                for: VoiceDeviceIntent(intent: intent, transcription: intent, isDestructive: false),
                cultureCode: executor.cultureCode, created: .now, makeId: { UUID() })
            let reply = try await session.sendVoiceEvents(sessionId: UUID().uuidString.lowercased(), events: json)
            let status = reply.firstMatch(of: /<status>([^<]*)<\/status>/)?.1 ?? "?"
            report("intent \(intent): status \(status)")
            try await Task.sleep(for: .seconds(1.5))
        }

        try await goHome()
        let end = try await activeApp()
        report("end: active app \(end)")
        #expect(end.contains("home") || end.hasPrefix("562859 "))
        await session.shutdown()
    }

    private func liveApps(_ session: ECPWebsocketClient) async throws -> [VoiceApp] {
        try await session.getDeviceApps().map { VoiceApp(id: $0.id, name: $0.name) }
    }
}
