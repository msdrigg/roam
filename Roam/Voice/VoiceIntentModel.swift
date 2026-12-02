import Foundation

#if canImport(FoundationModels)
    import FoundationModels
#endif

/// What a language model made of a wordy request the templates could not
/// place, such as "can you try to find if anywhere has death note".
struct VoiceModelIntent: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case search, openApp, pause, play, rewind, fastForward, nextEpisode, replay, startOver
        case home, back, mute, volumeUp, volumeDown, other
    }

    let kind: Kind
    /// The search query or app name, empty for the rest.
    let subject: String
}

/// Second opinion on plans the templates are unsure about. `VoiceInterpreter`
/// stays the fast path, so a device without a model behaves as before.
protocol VoiceIntentRefiner: Sendable {
    /// Called when listening starts, so the model is loaded by the time speech ends.
    func prewarm(locale: Locale) async
    func intent(for transcript: String, locale: Locale) async -> VoiceModelIntent?
}

enum VoiceIntentRefiners {
    static func makeDefault() -> (any VoiceIntentRefiner)? {
        #if canImport(FoundationModels)
            if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
                return SystemModelIntentRefiner()
            }
        #endif
        return nil
    }
}

/// Decides when a template plan is worth a model pass and turns the model's
/// answer back into a plan. Pure, so it is tested without a model.
enum VoiceModelPlanner {
    /// A bare phrase this short is almost always a title already.
    static let bareWordLimit = 3
    static let searchQueryWordLimit = 4

    static func wantsRefinement(_ plan: VoiceActionPlan) -> Bool {
        guard plan.actions.count == 1, case .search(let query) = plan.actions[0] else { return false }
        let words = query.split(separator: " ").count
        if plan.recipeId == SearchRecipe.fallbackId { return words >= bareWordLimit }
        return words >= searchQueryWordLimit
    }

    /// The model's plan, or `base` when its answer cannot be trusted.
    static func plan(
        from intent: VoiceModelIntent, base: VoiceActionPlan, apps: [VoiceApp], locale: Locale
    ) -> VoiceActionPlan {
        // A template that already found a search verb only lets the model trim the query.
        let searchOnly = base.recipeId != SearchRecipe.fallbackId
        func made(_ suffix: String, _ actions: [VoiceAction]) -> VoiceActionPlan {
            VoiceActionPlan(transcript: base.transcript, recipeId: "model.\(suffix)", actions: actions)
        }
        func transport(_ command: VoiceTransportCommand) -> VoiceActionPlan {
            searchOnly ? base : made("transport.\(command.rawValue)", [.transport(command)])
        }
        func key(_ button: RemoteButton, count: Int = 1) -> VoiceActionPlan {
            searchOnly ? base : made("key.\(button.rawValue)", Array(repeating: .key(button), count: count))
        }
        switch intent.kind {
        case .search:
            guard let query = quoted(intent.subject, from: base.transcript, locale: locale) else { return base }
            return made("search", [.search(query: query)])
        case .openApp:
            guard !searchOnly, let name = quoted(intent.subject, from: base.transcript, locale: locale) else {
                return base
            }
            if let match = VoiceAppMatcher.bestMatch(for: name, in: apps),
                match.score >= LaunchAppRecipe.launchThreshold
            {
                return made("launch", [.launch(app: match.app, spoken: name)])
            }
            return made("search", [.search(query: name)])
        case .pause: return transport(.pause)
        case .play: return transport(.play)
        case .rewind: return transport(.rewind)
        case .fastForward: return transport(.fastForward)
        case .nextEpisode: return transport(.next)
        case .replay: return transport(.replay)
        case .startOver: return transport(.startOver)
        case .home: return key(.home)
        case .back: return key(.back)
        case .mute: return key(.mute)
        case .volumeUp: return key(.volumeUp, count: RemoteKeyRecipe.volumeSteps)
        case .volumeDown: return key(.volumeDown, count: RemoteKeyRecipe.volumeSteps)
        case .other: return base
        }
    }

    /// `subject` as the speaker said it, or nil unless its words appear in
    /// the transcript in order. Keeps an invented title off the TV.
    static func quoted(_ subject: String, from transcript: String, locale: Locale) -> String? {
        let wanted = VoiceUtterance.tokenize(subject, locale: locale)
        let spoken = VoiceUtterance.tokenize(transcript, locale: locale)
        guard !wanted.isEmpty else { return nil }
        var picked: [String] = []
        var index = 0
        for word in wanted {
            guard let found = spoken[index...].firstIndex(where: { $0.folded == word.folded }) else { return nil }
            picked.append(spoken[found].original)
            index = found + 1
        }
        return picked.joined(separator: " ")
    }
}

#if canImport(FoundationModels)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    @Generable(description: "What a spoken TV remote request asks for")
    struct VoiceModelExtraction {
        @Generable
        enum Kind: String {
            case search, openApp, pause, play, rewind, fastForward, nextEpisode, replay, startOver
            case home, back, mute, volumeUp, volumeDown, other
        }

        @Guide(description: "The action requested")
        var kind: Kind
        @Guide(
            description:
                "For search: only the title, person or genre to look for, copied word for word from the request with no extra words. For openApp: only the app name. Otherwise empty."
        )
        var subject: String
    }

    /// The on-device system model with its output constrained to
    /// `VoiceModelExtraction`. Nothing leaves the device.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    actor SystemModelIntentRefiner: VoiceIntentRefiner {
        static let timeout: Duration = .seconds(3)
        static let instructions = """
            You turn one spoken request to a TV remote into an action. The request is speech recognition output, so it may be wordy.
            For search, subject is only the thing to look up (a title, actor, director or genre), copied exactly from the request. \
            Drop politeness, hedging and words such as "find", "if anywhere has", "something with", "on any channel".
            Use openApp only when the request names a streaming app to open. Asking to watch or find a title is search.
            """

        private var warm: LanguageModelSession?

        private func usable(for locale: Locale) -> Bool {
            let model = SystemLanguageModel.default
            return model.isAvailable && model.supportsLocale(locale)
        }

        private func makeSession() -> LanguageModelSession {
            LanguageModelSession(model: .default, instructions: Self.instructions)
        }

        func prewarm(locale: Locale) {
            guard usable(for: locale), warm == nil else { return }
            let session = makeSession()
            session.prewarm()
            warm = session
        }

        func intent(for transcript: String, locale: Locale) async -> VoiceModelIntent? {
            guard usable(for: locale) else { return nil }
            let session = warm ?? makeSession()
            warm = nil
            let started = ContinuousClock.now
            let work = Task { () -> VoiceModelIntent? in
                let response = try await session.respond(
                    to: "Request: \(transcript)",
                    generating: VoiceModelExtraction.self,
                    options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 60)
                )
                guard let kind = VoiceModelIntent.Kind(rawValue: response.content.kind.rawValue) else { return nil }
                return VoiceModelIntent(kind: kind, subject: response.content.subject)
            }
            let watchdog = Task {
                try? await Task.sleep(for: Self.timeout)
                work.cancel()
            }
            defer { watchdog.cancel() }
            do {
                let intent = try await work.value
                let elapsed = ContinuousClock.now - started
                Log.voice.notice(
                    "Model intent \(intent?.kind.rawValue ?? "none", privacy: .public) in \(elapsed.description, privacy: .public)"
                )
                return intent
            } catch {
                Log.voice.error("Model intent failed: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
    }
#endif
