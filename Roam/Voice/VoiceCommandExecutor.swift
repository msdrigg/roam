import Foundation

/// The ECP calls the executor needs. `ECPVoiceClient` implements it over
/// Roam's `ecp-session` client; tests use a fake. Plain types only, because
/// the test target compiles its own copy of the ECP message types.
protocol VoiceECPClient: Sendable {
    func launchApp(channelId: String) async throws
    func pressKey(_ button: RemoteButton) async throws
    /// Sends the `search` request, which opens the TV's search screen.
    func openSearch() async throws
    /// The id of the text field the TV last reported through a
    /// `textedit-opened` or `textedit-changed` notification. No network.
    func notifiedTexteditId() async -> String?
    /// Asks the TV with `query-textedit-state`; nil when no field is open.
    func queryTexteditId() async throws -> String?
    func setTextEditText(_ text: String, texteditId: String) async throws
    /// Sends `send-voice-events` and returns true when the TV answered OK.
    func sendVoiceEvents(sessionId: String, eventsJSON: String) async throws -> Bool
}

enum VoiceLaunchRoute: String, Equatable, Sendable {
    case launchRequest
    case voiceIntent
}

enum VoiceTransportRoute: String, Equatable, Sendable {
    case intent
    case key
}

enum VoiceStepResult: Equatable, Sendable {
    case searched(query: String)
    case launched(app: VoiceApp, via: VoiceLaunchRoute)
    case transport(VoiceTransportCommand, via: VoiceTransportRoute)
    case pressed(RemoteButton)
    case intentSent(String)
    /// The TV took the audio and ran its own voice search.
    case handedToTV
}

struct VoiceExecutionError: Error, Equatable {
    enum Kind: Equatable {
        case searchFieldDidNotOpen
        case rejected(String)
        case requestFailed(String)
    }
    let kind: Kind
}

/// How each transport command reaches the TV. Status 200 from
/// `send-voice-events` does not prove an intent took effect: during live TV
/// every `transport.*` intent returned 200 and nothing changed. So only
/// `verifiedOnScreen` entries are known to work, and `preferKey` sends the
/// remote key first wherever the key is unambiguous.
struct VoiceTransportRoutes {
    struct Route: Equatable {
        let intent: String
        let verifiedOnScreen: Bool
        let fallbackKey: RemoteButton?
        let preferKey: Bool
    }

    static let table: [VoiceTransportCommand: Route] = [
        // intent                                verified  fallback key   prefer key
        .pause: Route(intent: "transport.pause", verifiedOnScreen: true, fallbackKey: .playPause, preferKey: false),
        .play: Route(intent: "transport.play", verifiedOnScreen: false, fallbackKey: .playPause, preferKey: false),
        .resume: Route(intent: "transport.resume", verifiedOnScreen: false, fallbackKey: .playPause, preferKey: false),
        .rewind: Route(intent: "transport.rewind", verifiedOnScreen: false, fallbackKey: .rewind, preferKey: true),
        .fastForward: Route(intent: "transport.forward", verifiedOnScreen: false, fallbackKey: .fastForward, preferKey: true),
        .next: Route(intent: "transport.next", verifiedOnScreen: false, fallbackKey: nil, preferKey: false),
        .replay: Route(intent: "transport.replay", verifiedOnScreen: false, fallbackKey: .instantReplay, preferKey: true),
        .startOver: Route(intent: "transport.startover", verifiedOnScreen: false, fallbackKey: nil, preferKey: false),
    ]
}

struct VoiceCommandExecutor: Sendable {
    let client: any VoiceECPClient
    var cultureCode = "en_US"
    var searchOpenTimeout: Duration = .milliseconds(2500)
    var pollInterval: Duration = .milliseconds(500)
    var notificationCheckInterval: Duration = .milliseconds(50)
    /// Pause after pressing Home before the one retry of `search`.
    var homeSettleDelay: Duration = .milliseconds(1200)
    var now: @Sendable () -> Date = { Date() }
    var makeId: @Sendable () -> UUID = { UUID() }

    func execute(_ plan: VoiceActionPlan) async throws -> [VoiceStepResult] {
        var results: [VoiceStepResult] = []
        for action in plan.actions {
            results.append(try await execute(action, transcript: plan.transcript))
        }
        return results
    }

    func execute(_ action: VoiceAction, transcript: String) async throws -> VoiceStepResult {
        switch action {
        case .search(let query):
            try await search(query)
            return .searched(query: query)
        case .launch(let app, let spoken):
            return .launched(app: app, via: try await launch(app, spoken: spoken, transcript: transcript))
        case .transport(let command):
            return .transport(command, via: try await transport(command, transcript: transcript))
        case .key(let button):
            try await wrap { try await client.pressKey(button) }
            return .pressed(button)
        case .deviceIntent(let intent):
            guard try await send(intent) else {
                throw VoiceExecutionError(kind: .rejected(intent.intent))
            }
            return .intentSent(intent.intent)
        }
    }

    /// `search` opens the screen with an empty field and `set-textedit-text`
    /// fills it. `search` is sent once per attempt, since sending it again
    /// reopens the screen and clears the field. Some apps ignore it, so a
    /// timeout presses Home and tries once more from the home screen.
    func search(_ query: String) async throws {
        for attempt in 0..<2 {
            if attempt == 1 {
                try await wrap { try await client.pressKey(.home) }
                try await Task.sleep(for: homeSettleDelay)
            }
            var before = await client.notifiedTexteditId()
            if before == nil {
                before = try? await client.queryTexteditId()
            }
            try await wrap { try await client.openSearch() }
            if let id = try await waitForSearchField(previous: before) {
                try await wrap { try await client.setTextEditText(query, texteditId: id) }
                return
            }
        }
        throw VoiceExecutionError(kind: .searchFieldDidNotOpen)
    }

    private func waitForSearchField(previous: String?) async throws -> String? {
        let clock = ContinuousClock()
        let deadline = clock.now + searchOpenTimeout
        var nextPoll = clock.now + pollInterval
        while clock.now < deadline {
            if let id = await client.notifiedTexteditId(), id != previous {
                return id
            }
            if clock.now >= nextPoll {
                nextPoll = clock.now + pollInterval
                if let id = try? await client.queryTexteditId(), id != previous {
                    return id
                }
            }
            try await Task.sleep(for: notificationCheckInterval)
        }
        // The field may have opened with the same id it had before.
        if let id = try? await client.queryTexteditId(), previous != nil, id == previous {
            return id
        }
        return nil
    }

    /// The `launch` request is the documented ECP route, answers with a real
    /// status, and shows no voice overlay, so it goes first. The `core.launch`
    /// voice intent is the fallback for a TV that refuses it.
    func launch(_ app: VoiceApp, spoken: String, transcript: String) async throws -> VoiceLaunchRoute {
        do {
            try await client.launchApp(channelId: app.id)
            return .launchRequest
        } catch {
            Log.voice.notice("launch request failed for \(app.id, privacy: .public), trying core.launch: \(error, privacy: .public)")
        }
        let intent = VoiceDeviceIntent.launch(app: app, spoken: spoken, transcription: transcript)
        guard try await send(intent) else {
            throw VoiceExecutionError(kind: .rejected(intent.intent))
        }
        return .voiceIntent
    }

    func transport(_ command: VoiceTransportCommand, transcript: String) async throws -> VoiceTransportRoute {
        guard let route = VoiceTransportRoutes.table[command] else {
            throw VoiceExecutionError(kind: .rejected(command.rawValue))
        }
        if route.preferKey, let key = route.fallbackKey {
            try await wrap { try await client.pressKey(key) }
            return .key
        }
        let intent = VoiceDeviceIntent(intent: route.intent, transcription: transcript, isDestructive: false)
        let accepted: Bool
        do {
            accepted = try await send(intent)
        } catch {
            Log.voice.notice("\(route.intent, privacy: .public) failed: \(error, privacy: .public)")
            accepted = false
        }
        if accepted {
            return .intent
        }
        guard let key = route.fallbackKey else {
            throw VoiceExecutionError(kind: .rejected(route.intent))
        }
        try await wrap { try await client.pressKey(key) }
        return .key
    }

    private func send(_ intent: VoiceDeviceIntent) async throws -> Bool {
        let json = try VoiceEventBuilder.eventsJSON(
            for: intent, cultureCode: cultureCode, created: now(), makeId: makeId)
        let sessionId = makeId().uuidString.lowercased()
        return try await wrap { try await client.sendVoiceEvents(sessionId: sessionId, eventsJSON: json) }
    }

    private func wrap<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as VoiceExecutionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VoiceExecutionError(kind: .requestFailed(String(describing: error)))
        }
    }
}
