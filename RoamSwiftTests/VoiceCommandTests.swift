import Foundation
import Testing
@testable import Roam

/// The apps on the owner's Roku Streaming Stick (query-apps, 2026-12-01), plus
/// a few common ones it does not have.
let voiceTestApps: [VoiceApp] = [
    ("683311", "Live TV Guide"), ("12", "Netflix"), ("13", "Prime Video"), ("61322", "HBO Max"),
    ("2285", "Hulu"), ("291097", "Disney Plus"), ("151908", "The Roku Channel"), ("551012", "Apple TV"),
    ("837", "YouTube"), ("68669", "NBC"), ("92207", "WRAL-TV North Carolina"), ("773622", "Backdrops"),
    ("606242", "Kids & Family on The Roku Channel"), ("41468", "Tubi - Free Movies & TV"),
    ("808732", "FOX One: Live News, Sports, TV"), ("298229", "Frndly TV"), ("22297", "Spotify Music"),
    ("31440", "Paramount Plus"), ("593099", "Peacock TV"), ("195316", "YouTube TV"),
].map { VoiceApp(id: $0.0, name: $0.1) }

private func plan(_ phrase: String, apps: [VoiceApp] = voiceTestApps) -> VoiceActionPlan? {
    VoiceInterpreter.standard.interpret(phrase, apps: apps, locale: Locale(identifier: "en_US"))
}

private func app(_ id: String) -> VoiceApp {
    voiceTestApps.first { $0.id == id }!
}

struct VoiceInterpreterTests {
    @Test(arguments: [
        ("search for star trek", "star trek"),
        ("Search for Star Trek.", "Star Trek"),
        ("search star trek", "star trek"),
        ("find the office", "the office"),
        ("find me comedies", "comedies"),
        ("look up Breaking Bad", "Breaking Bad"),
        ("look for cooking shows", "cooking shows"),
        ("show me horror movies", "horror movies"),
        ("hey roku search for the bear", "the bear"),
        ("can you please find dune part two", "dune part two"),
        ("search for star trek please", "star trek"),
        ("watch stranger things", "stranger things"),
        ("play the mandalorian", "the mandalorian"),
        ("I want to watch Bluey", "Bluey"),
    ])
    func searchPhrasings(phrase: String, query: String) throws {
        let result = try #require(plan(phrase))
        #expect(result.actions == [.search(query: query)])
        #expect(result.recipeId == "search")
    }

    @Test(arguments: [
        "star trek", "Ted Lasso", "the great british baking show", "comedies from the nineties",
        "channel", "live", "kids", "music",
    ])
    func barePhraseFallsThroughToSearch(phrase: String) throws {
        let result = try #require(plan(phrase))
        #expect(result.actions == [.search(query: phrase)])
        #expect(result.recipeId == SearchRecipe.fallbackId)
    }

    @Test(arguments: [
        ("netflix", "12"),
        ("Netflix.", "12"),
        ("hey roku netflix", "12"),
        ("roku netflix", "12"),
        ("the netflix app", "12"),
        ("roku channel", "151908"),
        ("The Roku Channel", "151908"),
        ("hey roku roku channel", "151908"),
        ("roku channel please", "151908"),
        ("youtube", "837"),
        ("disney plus", "291097"),
        ("disney", "291097"),
        ("prime video", "13"),
        ("hbo max", "61322"),
        ("tubi", "41468"),
    ])
    func bareInstalledAppLaunches(phrase: String, appId: String) throws {
        let result = try #require(plan(phrase))
        guard case .launch(let launched, _) = result.actions.first else {
            Issue.record("\(phrase) planned \(result.actions)")
            return
        }
        #expect(launched.id == appId, "\(phrase) matched \(launched.name)")
    }

    @Test func rokuWakeWordStillStripsForCommands() throws {
        let paused = try #require(plan("roku pause"))
        #expect(paused.actions == [.transport(.pause)])
        let searched = try #require(plan("roku search for star trek"))
        #expect(searched.actions == [.search(query: "star trek")])
    }

    @Test(arguments: [
        ("open netflix", "12"),
        ("Open Netflix.", "12"),
        ("launch hulu", "2285"),
        ("go to YouTube", "837"),
        ("start disney plus", "291097"),
        ("open disney", "291097"),
        ("open Disney+", "291097"),
        ("open hbo", "61322"),
        ("open max", "61322"),
        ("open prime", "13"),
        ("open amazon prime", "13"),
        ("launch prime video", "13"),
        ("open the roku channel", "151908"),
        ("open roku channel", "151908"),
        ("open tubi", "41468"),
        ("open spotify", "22297"),
        ("open the netflix app", "12"),
        ("switch to apple tv", "551012"),
        ("open apple tv plus", "551012"),
        ("open youtube tv", "195316"),
        ("open you tube", "837"),
        ("open netflicks", "12"),
        ("open paramount", "31440"),
        ("open peacock", "593099"),
        ("open fox one", "808732"),
        ("please open netflix", "12"),
        ("play netflix", "12"),
        ("watch youtube", "837"),
    ])
    func launchPhrasings(phrase: String, appId: String) throws {
        let result = try #require(plan(phrase))
        guard case .launch(let launched, _) = result.actions.first else {
            Issue.record("\(phrase) planned \(result.actions)")
            return
        }
        #expect(launched.id == appId, "\(phrase) matched \(launched.name)")
    }

    @Test(arguments: [
        ("open stranger things", "stranger things"),
        ("open crunchyroll", "crunchyroll"),
        ("launch the great outdoors", "great outdoors"),
    ])
    func launchWithoutMatchSearches(phrase: String, query: String) throws {
        let result = try #require(plan(phrase))
        #expect(result.actions == [.search(query: query)])
        #expect(result.recipeId == "launch")
        #expect(result.fallbackReason != nil)
    }

    @Test(arguments: [
        ("pause", VoiceTransportCommand.pause), ("Pause.", .pause), ("pause it", .pause),
        ("pause the movie", .pause), ("stop", .pause), ("hey roku pause", .pause),
        ("play", .play), ("play it", .play), ("press play", .play),
        ("resume", .resume), ("continue", .resume), ("unpause", .resume), ("keep playing", .resume),
        ("rewind", .rewind), ("rewind a bit", .rewind), ("go back a bit", .rewind),
        ("fast forward", .fastForward), ("Fast-forward", .fastForward), ("skip ahead", .fastForward),
        ("next", .next), ("skip", .next), ("next episode", .next), ("play the next episode", .next),
        ("replay", .replay), ("instant replay", .replay), ("what did they say", .replay),
        ("start over", .startOver), ("restart", .startOver), ("start from the beginning", .startOver),
    ])
    func transportPhrasings(phrase: String, command: VoiceTransportCommand) throws {
        let result = try #require(plan(phrase))
        #expect(result.actions == [.transport(command)])
    }

    @Test(arguments: [
        ("home", RemoteButton.home, 1), ("go home", .home, 1), ("go to the home screen", .home, 1),
        ("back", .back, 1), ("go back", .back, 1),
        ("mute", .mute, 1), ("unmute", .mute, 1), ("mute the tv", .mute, 1),
        ("volume up", .volumeUp, RemoteKeyRecipe.volumeSteps), ("turn it up", .volumeUp, RemoteKeyRecipe.volumeSteps),
        ("louder", .volumeUp, RemoteKeyRecipe.volumeSteps), ("volume down", .volumeDown, RemoteKeyRecipe.volumeSteps),
        ("turn the volume down", .volumeDown, RemoteKeyRecipe.volumeSteps),
        ("power", .power, 1), ("turn off the tv", .powerOff, 1), ("turn on the tv", .powerOn, 1),
    ])
    func remoteKeyPhrasings(phrase: String, button: RemoteButton, count: Int) throws {
        let result = try #require(plan(phrase))
        #expect(result.actions == Array(repeating: .key(button), count: count))
    }

    @Test(arguments: ["", "   ", "um", "search", "open", "find", "search for"])
    func emptyOrIncompleteIsNotUnderstood(phrase: String) {
        #expect(plan(phrase) == nil)
    }

    @Test func noAppsStillSearches() throws {
        let result = try #require(plan("open netflix", apps: []))
        #expect(result.actions == [.search(query: "netflix")])
    }

    @Test func templateOptionalWordsAndSlots() {
        let template = VoiceTemplate("pause the? {thing} now?")
        let words = VoiceUtterance.tokenize("Pause the big show", locale: Locale(identifier: "en_US"))
        #expect(template.match(words) == ["thing": "big show"])
        let without = VoiceUtterance.tokenize("pause show now", locale: Locale(identifier: "en_US"))
        #expect(template.match(without) == ["thing": "show"])
    }

    @Test func otherLanguagesFallBackToEnglishPhrasebook() {
        #expect(VoicePhrasebook.forLocale(Locale(identifier: "de_DE")).languageCode == "en")
    }
}

struct VoiceAppMatcherTests {
    @Test func exactBeatsPrefix() throws {
        let youtube = try #require(VoiceAppMatcher.bestMatch(for: "youtube", in: voiceTestApps))
        #expect(youtube.app.id == "837")
        #expect(youtube.score == 1)
        let roku = try #require(VoiceAppMatcher.bestMatch(for: "the roku channel", in: voiceTestApps))
        #expect(roku.app.id == "151908")
    }

    @Test func unrelatedNamesScoreLow() throws {
        for spoken in ["stranger things", "the bear", "weather"] {
            let match = try #require(VoiceAppMatcher.bestMatch(for: spoken, in: voiceTestApps))
            #expect(match.score < LaunchAppRecipe.launchThreshold, "\(spoken) matched \(match.app.name) at \(match.score)")
        }
    }

    @Test func subtitlesAreIgnored() {
        #expect(VoiceAppMatcher.nameForms("Tubi - Free Movies & TV").contains("tubi"))
        #expect(VoiceAppMatcher.nameForms("FOX One: Live News, Sports, TV").contains("fox one"))
    }
}

// MARK: - Executor

private actor FakeVoiceClient: VoiceECPClient {
    var calls: [String] = []
    var launchFails = false
    var acceptVoiceEvents = true
    /// The id `textedit-opened` reports after `search`, nil for none.
    var notifyIdOnSearch: String? = "8"
    /// Answers to `query-textedit-state`, in order; the last one repeats.
    var queryAnswers: [String?] = [nil]
    private var notified: String?
    private(set) var events: [String] = []

    func configure(_ body: @Sendable (isolated FakeVoiceClient) -> Void) { body(self) }

    func launchApp(channelId: String) async throws {
        calls.append("launch \(channelId)")
        if launchFails { throw VoiceExecutionError(kind: .requestFailed("403")) }
    }

    func pressKey(_ button: RemoteButton) async throws {
        calls.append("key \(button.rawValue)")
    }

    func openSearch() async throws {
        calls.append("search")
        if let notifyIdOnSearch { notified = notifyIdOnSearch }
    }

    func notifiedTexteditId() async -> String? { notified }

    func queryTexteditId() async throws -> String? {
        calls.append("query")
        return queryAnswers.count > 1 ? queryAnswers.removeFirst() : queryAnswers.first ?? nil
    }

    func setTextEditText(_ text: String, texteditId: String) async throws {
        calls.append("text \(texteditId) \(text)")
    }

    func sendVoiceEvents(sessionId: String, eventsJSON: String) async throws -> Bool {
        events.append(eventsJSON)
        let intent = (try? JSONSerialization.jsonObject(with: Data(eventsJSON.utf8)) as? [[String: Any]])
            .flatMap { ($0.first?["parameters"] as? [String: Any])?["intent"] as? [String: Any] }?["intent"] as? String
        calls.append("voice \(intent ?? "?")")
        return acceptVoiceEvents
    }
}

private func executor(_ client: FakeVoiceClient) -> VoiceCommandExecutor {
    var executor = VoiceCommandExecutor(client: client)
    executor.searchOpenTimeout = .milliseconds(400)
    executor.pollInterval = .milliseconds(60)
    executor.notificationCheckInterval = .milliseconds(10)
    executor.homeSettleDelay = .milliseconds(10)
    return executor
}

struct VoiceExecutorTests {
    @Test func searchWaitsForTexteditOpened() async throws {
        let client = FakeVoiceClient()
        try await executor(client).search("star trek")
        #expect(await client.calls.filter { $0 != "query" } == ["search", "text 8 star trek"])
    }

    @Test func searchFallsBackToPolling() async throws {
        let client = FakeVoiceClient()
        await client.configure {
            $0.notifyIdOnSearch = nil
            $0.queryAnswers = [nil, nil, "11"]
        }
        try await executor(client).search("dune")
        let calls = await client.calls
        #expect(calls.first(where: { $0 != "query" }) == "search")
        #expect(calls.filter { $0 == "query" }.count == 3)
        #expect(calls.last == "text 11 dune")
        #expect(!calls.contains("key Home"))
    }

    @Test func searchTimeoutPressesHomeAndRetriesOnce() async throws {
        let client = FakeVoiceClient()
        await client.configure { $0.notifyIdOnSearch = nil }
        await #expect(throws: VoiceExecutionError(kind: .searchFieldDidNotOpen)) {
            try await executor(client).search("dune")
        }
        let calls = await client.calls.filter { $0 != "query" }
        #expect(calls == ["search", "key Home", "search"])
    }

    @Test func searchIgnoresAStaleFieldId() async throws {
        let client = FakeVoiceClient()
        await client.configure {
            $0.notifyIdOnSearch = nil
            $0.queryAnswers = ["5", "5", "5", "6"]
        }
        try await executor(client).search("bluey")
        #expect(await client.calls.last == "text 6 bluey")
    }

    @Test func launchUsesTheLaunchRequest() async throws {
        let client = FakeVoiceClient()
        let route = try await executor(client).launch(app("12"), spoken: "netflix", transcript: "open netflix")
        #expect(route == .launchRequest)
        #expect(await client.calls == ["launch 12"])
    }

    @Test func launchFallsBackToCoreLaunch() async throws {
        let client = FakeVoiceClient()
        await client.configure { $0.launchFails = true }
        let route = try await executor(client).launch(app("12"), spoken: "netflix", transcript: "open netflix")
        #expect(route == .voiceIntent)
        #expect(await client.calls == ["launch 12", "voice core.launch"])
    }

    @Test func pauseSendsTheIntent() async throws {
        let client = FakeVoiceClient()
        let route = try await executor(client).transport(.pause, transcript: "pause")
        #expect(route == .intent)
        #expect(await client.calls == ["voice transport.pause"])
    }

    @Test func refusedIntentFallsBackToTheKey() async throws {
        let client = FakeVoiceClient()
        await client.configure { $0.acceptVoiceEvents = false }
        let route = try await executor(client).transport(.resume, transcript: "resume")
        #expect(route == .key)
        #expect(await client.calls == ["voice transport.resume", "key Play"])
    }

    @Test func unambiguousKeysSkipTheIntent() async throws {
        let client = FakeVoiceClient()
        let executor = executor(client)
        #expect(try await executor.transport(.rewind, transcript: "rewind") == .key)
        #expect(try await executor.transport(.fastForward, transcript: "fast forward") == .key)
        #expect(try await executor.transport(.replay, transcript: "replay") == .key)
        #expect(await client.calls == ["key Rev", "key Fwd", "key InstantReplay"])
    }

    @Test func refusedIntentWithoutKeyFails() async throws {
        let client = FakeVoiceClient()
        await client.configure { $0.acceptVoiceEvents = false }
        await #expect(throws: VoiceExecutionError(kind: .rejected("transport.next"))) {
            try await executor(client).transport(.next, transcript: "next")
        }
    }

    @Test func onlyPauseIsVerifiedOnScreen() {
        let verified = VoiceTransportRoutes.table.filter(\.value.verifiedOnScreen).map(\.key)
        #expect(verified == [.pause])
        #expect(VoiceTransportRoutes.table.count == VoiceTransportCommand.allCases.count)
    }

    @Test func planRunsEveryStepInOrder() async throws {
        let client = FakeVoiceClient()
        let plan = try #require(VoiceInterpreter.standard.interpret("volume up", apps: [], locale: Locale(identifier: "en_US")))
        let results = try await executor(client).execute(plan)
        #expect(results == Array(repeating: .pressed(.volumeUp), count: RemoteKeyRecipe.volumeSteps))
        #expect(await client.calls == Array(repeating: "key VolumeUp", count: RemoteKeyRecipe.volumeSteps))
    }

    @Test func handleReportsNothingHeardAndNotUnderstood() async {
        guard #available(macOS 27.0, *) else { return }
        let context = VoiceSessionContext(client: FakeVoiceClient(), apps: voiceTestApps, locale: Locale(identifier: "en_US"))
        #expect(await LocalVoiceCommandBackend.handle(transcript: " ", context: context) == .failure(.nothingHeard))
        #expect(await LocalVoiceCommandBackend.handle(transcript: "search", context: context) == .failure(.notUnderstood("search")))
    }
}

// MARK: - Wire shapes

struct VoiceWireShapeTests {
    @Test func deviceImplementedEventMatchesTheVerifiedShape() throws {
        let ids = ["5d8f4f43-7b0c-4b3e-9a51-000000000001", "5d8f4f43-7b0c-4b3e-9a51-000000000002"]
        let counter = Counter()
        let json = try VoiceEventBuilder.eventsJSON(
            for: .launch(app: app("12"), spoken: "Netflix", transcription: "Open Netflix"),
            cultureCode: "en_US",
            created: Date(timeIntervalSince1970: 1_796_166_728),
            makeId: { UUID(uuidString: ids[counter.next()])! }
        )
        let array = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        #expect(array.count == 1)
        let event = array[0]
        #expect(Set(event.keys) == ["created", "id", "name", "parameters"])
        #expect(event["created"] as? Int64 == 1_796_166_728_000)
        #expect(event["id"] as? String == ids[0])
        #expect(event["name"] as? String == "device_implemented")
        let parameters = try #require(event["parameters"] as? [String: Any])
        #expect(Set(parameters.keys) == ["is_destructive", "intent"])
        #expect(parameters["is_destructive"] as? Bool == true)
        let intent = try #require(parameters["intent"] as? [String: Any])
        #expect(Set(intent.keys) == [
            "intent", "transcription", "simple_query", "entities", "fulfillments", "id", "score", "version",
            "chosen", "culture_code", "sources", "confidences", "contains_guardwords", "dnlu", "metadata",
        ])
        #expect(intent["intent"] as? String == "core.launch")
        #expect(intent["transcription"] as? String == "open netflix")
        #expect(intent["simple_query"] as? String == "open netflix")
        let channels = try #require((intent["entities"] as? [String: Any])?["roku_channel"] as? [[String: String]])
        #expect(channels == [["channelId": "12", "value": "Netflix", "literal": "netflix"]])
        #expect((intent["fulfillments"] as? [String: Any])?.keys.sorted() == ["irs"])
        #expect(((intent["fulfillments"] as? [String: Any])?["irs"] as? [String: Any])?.isEmpty == true)
        #expect(intent["id"] as? String == ids[1])
        #expect(intent["score"] as? Int == 1)
        #expect(intent["version"] as? Int == 2)
        #expect(intent["chosen"] as? Bool == false)
        #expect(intent["culture_code"] as? String == "en_US")
        #expect(intent["sources"] as? [String] == ["DLUNLUClient"])
        #expect(intent["confidences"] as? [String: Int] == ["DLUNLUClient": 1])
        #expect(intent["contains_guardwords"] as? Bool == false)
        #expect(intent["dnlu"] as? String == "cache")
        #expect((intent["metadata"] as? [String: Any])?.isEmpty == true)
    }

    @Test func transportEventHasNoEntitiesAndIsNotDestructive() throws {
        let json = try VoiceEventBuilder.eventsJSON(
            for: VoiceDeviceIntent(intent: "transport.pause", transcription: "pause", isDestructive: false),
            cultureCode: "en_US", created: .now, makeId: { UUID() })
        let event = try #require((try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])?.first)
        let parameters = try #require(event["parameters"] as? [String: Any])
        #expect(parameters["is_destructive"] as? Bool == false)
        let intent = try #require(parameters["intent"] as? [String: Any])
        #expect((intent["entities"] as? [String: Any])?.isEmpty == true)
    }

    @Test func cultureCodes() {
        #expect(VoiceEventBuilder.cultureCode(for: Locale(identifier: "en_US")) == "en_US")
        #expect(VoiceEventBuilder.cultureCode(for: Locale(identifier: "en_GB")) == "en_GB")
        #expect(VoiceEventBuilder.cultureCode(for: Locale(identifier: "en")) == "en_US")
    }

    private func encode(_ message: ECPRequestMessage) throws -> [String: String] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = kebabParamEncodingStrategy()
        return try JSONDecoder().decode([String: String].self, from: encoder.encode(message.withId("7")))
    }

    @Test func searchRequestEncoding() throws {
        #expect(try encode(.search(SearchRequest(requestId: ""))) == [
            "request": "search", "request-id": "7", "param-command": "browse",
        ])
    }

    @Test func voiceEventsRequestEncoding() throws {
        let fields = try encode(.requestVoiceService(VoiceServiceRequest(sessionId: "abc", events: "[]", requestId: "")))
        #expect(fields == [
            "request": "send-voice-events", "request-id": "7", "param-session-id": "abc", "param-events": "[]",
        ])
    }

    @Test func texteditStateReplyDecoding() throws {
        let open = #"{"textedit-state":{"masked":"false","max-length":"75","text":"star trek","textedit-id":"8","textedit-type":"full"}}"#
        #expect(try JSONDecoder().decode(TexteditStateQueryReply.self, from: Data(open.utf8)).openTexteditId == "8")
        let none = #"{"textedit-state":{"textedit-id":"none"}}"#
        #expect(try JSONDecoder().decode(TexteditStateQueryReply.self, from: Data(none.utf8)).openTexteditId == nil)
    }
}

private final class Counter: @unchecked Sendable {
    private var value = -1
    func next() -> Int {
        value += 1
        return value
    }
}

// MARK: - Summaries

@MainActor
struct VoiceSummaryTests {
    @Test func searchFallbackSaysItSearched() {
        let bare = VoiceActionPlan(transcript: "star trek", recipeId: SearchRecipe.fallbackId, actions: [.search(query: "star trek")])
        let summary = VoiceCommandController.summary(
            for: VoiceCommandOutcome(plan: bare, results: [.searched(query: "star trek")]), apps: [])
        #expect(summary.title.contains("star trek"))
        #expect(summary.detail?.contains("searched") == true)
    }

    @Test func noCopyUsesAnEmDash() {
        let failures: [VoiceCommandFailure] = [
            .microphonePermissionDenied, .localeUnsupported("xx"), .recognizerUnavailable, .modelInstallFailed,
            .noMicrophone, .privateListeningActive, .audioFailed(""), .notConnected, .nothingHeard,
            .notUnderstood("x"), .searchFieldDidNotOpen, .commandFailed(""), .backendUnavailable,
            .tvVoiceUnreachable,
        ]
        for failure in failures {
            let summary = VoiceCommandController.summary(for: failure)
            #expect(!summary.title.contains("\u{2014}") && !summary.message.contains("\u{2014}"))
        }
        for command in VoiceTransportCommand.allCases {
            #expect(!VoiceCommandController.transportTitle(command).contains("\u{2014}"))
        }
    }
}

// MARK: - Model refinement

struct VoiceModelPlannerTests {
    private let locale = Locale(identifier: "en_US")
    private let wordy = "can you try to find if anywhere has Death Note"

    private func base(_ phrase: String) -> VoiceActionPlan {
        VoiceInterpreter.standard.interpret(phrase, apps: voiceTestApps, locale: locale)!
    }

    private func refined(_ phrase: String, _ kind: VoiceModelIntent.Kind, _ subject: String = "") -> VoiceActionPlan {
        VoiceModelPlanner.plan(
            from: VoiceModelIntent(kind: kind, subject: subject), base: base(phrase), apps: voiceTestApps,
            locale: locale)
    }

    @Test func onlyWordyPlansAreRefined() {
        #expect(VoiceModelPlanner.wantsRefinement(base(wordy)))
        #expect(VoiceModelPlanner.wantsRefinement(base("find me something with tom hanks in it")))
        #expect(!VoiceModelPlanner.wantsRefinement(base("death note")))
        #expect(!VoiceModelPlanner.wantsRefinement(base("search for star trek")))
        #expect(!VoiceModelPlanner.wantsRefinement(base("open netflix")))
        #expect(!VoiceModelPlanner.wantsRefinement(base("pause")))
    }

    @Test func searchSubjectReplacesTheWholePhrase() {
        let plan = refined(wordy, .search, "death note")
        #expect(plan.actions == [.search(query: "Death Note")])
        #expect(plan.recipeId == "model.search")
    }

    @Test func inventedSubjectKeepsTheTemplatePlan() {
        #expect(refined(wordy, .search, "Death Note the anime") == base(wordy))
        #expect(refined(wordy, .search, "") == base(wordy))
        #expect(refined(wordy, .other) == base(wordy))
    }

    @Test func appAndTransportIntents() {
        let phrase = "could you maybe get netflix up for me"
        #expect(refined(phrase, .openApp, "Netflix").actions == [.launch(app: voiceTestApps[1], spoken: "netflix")])
        #expect(refined(phrase, .openApp, "crunchyroll") == base(phrase))
        #expect(refined("ugh just make it stop for a second", .pause).actions == [.transport(.pause)])
        #expect(refined("it is way too loud in here", .volumeDown).actions.count == RemoteKeyRecipe.volumeSteps)
    }

    @Test func modelPromptIncludesInstalledApps() {
        let prompt = VoiceModelPlanner.prompt(for: "can you put on roku channel", apps: voiceTestApps)
        #expect(prompt.contains("Installed apps:"))
        #expect(prompt.contains("Netflix"))
        #expect(prompt.contains("The Roku Channel"))
        #expect(prompt.hasSuffix("Request: can you put on roku channel"))

        let emptyPrompt = VoiceModelPlanner.prompt(for: "find a comedy", apps: [])
        #expect(emptyPrompt == "Request: find a comedy")
    }

    @Test func canonicalInstalledAppFromModelLaunchesWhenMentioned() {
        let rokuPhrase = "could you maybe pull up roku channel for me"
        let rokuPlan = refined(rokuPhrase, .openApp, "The Roku Channel")
        #expect(rokuPlan.actions == [.launch(app: app("151908"), spoken: "roku channel")])

        let primePhrase = "let's see what's on amazon right now"
        let primePlan = refined(primePhrase, .openApp, "Prime Video")
        #expect(primePlan.actions == [.launch(app: app("13"), spoken: "amazon")])

        // Reject an installed app the user never mentioned.
        let mystery = "could you find a good mystery movie tonight"
        #expect(refined(mystery, .openApp, "Netflix") == base(mystery))
    }

    @Test func aSearchTemplateOnlyAcceptsATrimmedQuery() {
        let phrase = "find me something with tom hanks in it"
        #expect(refined(phrase, .search, "tom hanks").actions == [.search(query: "tom hanks")])
        #expect(refined(phrase, .pause) == base(phrase))
        #expect(refined(phrase, .openApp, "tom hanks") == base(phrase))
    }
}

@Suite(.serialized)
struct VoiceSearchSettingTests {
    @MainActor @Test func disablingVoiceSearchHidesAvailabilityAndPersists() {
        let key = UserDefaultKeys.voiceSearchEnabled
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        UserDefaults.standard.removeObject(forKey: key)
        let controller = VoiceCommandController(monitor: ECPMonitor())
        #expect(controller.isEnabled == true)
        #expect(controller.isAvailable(appleTV: false) == controller.isSupported)
        #expect(controller.isAvailable(appleTV: true) == controller.supportsAppleTV)

        controller.isEnabled = false
        #expect(UserDefaults.standard.object(forKey: key) as? Bool == false)
        #expect(controller.isAvailable(appleTV: false) == false)
        #expect(controller.isAvailable(appleTV: true) == false)

        let reloaded = VoiceCommandController(monitor: ECPMonitor())
        #expect(reloaded.isEnabled == false)
        #expect(reloaded.isAvailable(appleTV: false) == false)
        #expect(reloaded.isAvailable(appleTV: true) == false)
    }

    @Test func voiceRouteCommandBuildsAddAndClearWithoutPlaintextBinaryString() {
        let withSudo = TVVoiceRouteSetup.command(host: "192.168.1.42", service: "Wi-Fi", includeSudo: true)
        #expect(withSudo.hasPrefix("sudo "))
        #expect(withSudo.contains("'Wi-Fi' \(WifiRemoteLink.directAddress) 255.255.255.255 192.168.1.42"))

        let withoutSudo = TVVoiceRouteSetup.command(host: "192.168.1.42", service: "USB 10/100 LAN", includeSudo: false)
        #expect(!withoutSudo.hasPrefix("sudo "))
        #expect(withoutSudo.contains("'USB 10/100 LAN' \(WifiRemoteLink.directAddress) 255.255.255.255 192.168.1.42"))

        let cleared = TVVoiceRouteSetup.clearCommand(service: "Wi-Fi", includeSudo: false)
        #expect(cleared.hasSuffix("'Wi-Fi'"))
        #expect(!cleared.contains(WifiRemoteLink.directAddress))
    }
}

/// Runs the real on-device model. Set TEST_RUNNER_ROAM_VOICE_MODEL=1.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["ROAM_VOICE_MODEL"] == "1"))
struct VoiceSystemModelTests {
    @available(macOS 27.0, iOS 27.0, *)
    @Test(arguments: [
        ("can you try to find if anywhere has death note", "death note"),
        ("I was wondering if there is anywhere I could watch the office", "the office"),
        ("see if you can find that show stranger things for me", "stranger things"),
        ("do they have any movies with tom hanks in them", "tom hanks"),
        ("the lord of the rings the fellowship of the ring", "the lord of the rings the fellowship of the ring"),
    ])
    func extractsTheQuery(phrase: String, query: String) async throws {
        let locale = Locale(identifier: "en_US")
        let context = VoiceSessionContext(client: FakeVoiceClient(), apps: voiceTestApps, locale: locale)
        let seen = PlanBox()
        _ = await LocalVoiceCommandBackend.handle(
            transcript: phrase, context: context, refiner: VoiceIntentRefiners.makeDefault()
        ) { seen.set($0) }
        #expect(seen.plan?.actions == [.search(query: query)])
    }
}

private final class PlanBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: VoiceActionPlan?
    var plan: VoiceActionPlan? { lock.withLock { stored } }
    func set(_ plan: VoiceActionPlan) { lock.withLock { stored = plan } }
}
