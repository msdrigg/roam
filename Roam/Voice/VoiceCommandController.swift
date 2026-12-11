@preconcurrency import AVFoundation
import Foundation
import Observation
import RoamAppleTV

/// What the HUD shows after a command ran.
struct VoiceCommandSummary: Equatable {
    enum Glyph: Equatable {
        case symbol(String)
        case app(AppLink)
    }

    let title: String
    let detail: String?
    let glyph: Glyph
}

/// What the HUD shows when a command could not run, with the one thing the
/// user can do about it.
struct VoiceFailureSummary: Equatable {
    enum Action: Equatable {
        case openMicrophoneSettings
        case stopPrivateListening
        case retry
        case none
    }

    let failure: VoiceCommandFailure
    let title: String
    let message: String
    let symbol: String
    let action: Action
}

/// Owns one voice command at a time: capture, the backend session, end of
/// speech, and the state the mic button and HUD draw.
@MainActor @Observable
final class VoiceCommandController {
    enum Phase: Equatable {
        case idle
        case preparing
        case listening
        case processing
        case succeeded(VoiceCommandSummary)
        case failed(VoiceFailureSummary)

        var isActive: Bool {
            switch self {
            case .preparing, .listening, .processing: true
            default: false
            }
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var transcript = ""
    /// The tail of `transcript` that changed in the latest partial result,
    /// drawn dimmer as the words arrive.
    private(set) var arrivingWordCount = 0
    /// Smoothed microphone level, 0...1.
    private(set) var level: Float = 0
    /// Recent levels, oldest first, for the waveform.
    private(set) var levels: [Float] = Array(repeating: 0, count: VoiceCommandController.levelHistory)
    private(set) var isHolding = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var successCount = 0
    private(set) var errorCount = 0

    static let levelHistory = 24
    /// Silence after speech that ends a tap-started command.
    static let silenceTimeout: Duration = .milliseconds(1400)
    static let nothingHeardTimeout: Duration = .seconds(6)
    static let maximumDuration: Duration = .seconds(15)
    static let outcomeVisibleFor: Duration = .seconds(4)
    static let failureVisibleFor: Duration = .seconds(8)
    /// A press shorter than this is a tap and toggles; longer is hold-to-talk.
    static let holdThreshold: TimeInterval = 0.35

    @ObservationIgnored var isPrivateListeningActive: @MainActor () -> Bool = { false }
    @ObservationIgnored var stopPrivateListening: @MainActor () -> Void = {}
    @ObservationIgnored private let monitor: ECPMonitor
    @ObservationIgnored private(set) var device: Device?
    @ObservationIgnored private var run: (any VoiceCommandRunning)?
    @ObservationIgnored private var endpointTask: Task<Void, Never>?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var apps: [AppLink] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pressBeganAt: Date?
    @ObservationIgnored private var lastActivity = ContinuousClock.now
    private(set) var heardSpeech = false

    init(monitor: ECPMonitor) {
        self.monitor = monitor
    }

    /// User setting under Settings -> Behavior. Defaults to on so voice search
    /// works out of the box on supported devices and can be hidden if unwanted.
    var isEnabled: Bool = UserDefaults.standard.object(forKey: UserDefaultKeys.voiceSearchEnabled) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: UserDefaultKeys.voiceSearchEnabled)
            if !isEnabled {
                if phase.isActive {
                    cancel()
                } else {
                    dismiss()
                }
            }
        }
    }

    /// The mic is hidden below OS 27 and on hardware without the on-device transcriber.
    let isSupported: Bool = {
        #if DEBUG
            if VoiceCommandController.previewState != nil { return true }
        #endif
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            return SpeechRecognizer.isSupported
        }
        return false
    }()

    /// Apple TV commands go to Siri on the TV, so they need no on-device transcriber.
    let supportsAppleTV: Bool = {
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) { return true }
        return false
    }()

    func isAvailable(appleTV: Bool) -> Bool {
        isEnabled && (appleTV ? supportsAppleTV : isSupported)
    }

    /// True while the first command downloads the speech model.
    private(set) var downloadingModel = false

    var isListening: Bool { phase == .listening || phase == .preparing }

    func setDevice(_ selected: Device?) {
        let device = selected
        guard device?.id != self.device?.id else { return }
        if phase.isActive { cancel() }
        self.device = device
        #if DEBUG
            if let state = Self.previewState, let device {
                Task {
                    let apps = await RoamDataHandler.shared.requestDeviceApps(deviceId: device.udn)
                    showPreview(state, apps: apps)
                }
            }
        #endif
    }

    // MARK: - Input

    func toggle() {
        if phase.isActive {
            if phase == .processing { return }
            endOfSpeech()
        } else {
            start()
        }
    }

    func pressBegan() {
        guard !phase.isActive else {
            pressBeganAt = nil
            return
        }
        pressBeganAt = .now
        isHolding = true
        start()
    }

    /// A short press leaves the command running until silence or a second
    /// tap; a long one ends it on release.
    func pressEnded() {
        isHolding = false
        guard let began = pressBeganAt else {
            if phase.isActive, phase != .processing { endOfSpeech() }
            return
        }
        pressBeganAt = nil
        if Date.now.timeIntervalSince(began) >= Self.holdThreshold, phase.isActive {
            endOfSpeech()
        }
    }

    func cancel() {
        generation += 1
        tearDown()
        isHolding = false
        pressBeganAt = nil
        if phase.isActive { stopCount += 1 }
        phase = .idle
        transcript = ""
    }

    func dismiss() {
        guard !phase.isActive else { return }
        dismissTask?.cancel()
        phase = .idle
    }

    func perform(_ action: VoiceFailureSummary.Action) {
        switch action {
        case .stopPrivateListening:
            stopPrivateListening()
            phase = .idle
        case .retry:
            phase = .idle
            start()
        case .openMicrophoneSettings, .none:
            phase = .idle
        }
    }

    // MARK: - Running a command

    func start() {
        guard isEnabled, !phase.isActive else { return }
        dismissTask?.cancel()
        generation += 1
        let generation = generation
        transcript = ""
        heardSpeech = false
        levels = Array(repeating: 0, count: Self.levelHistory)
        level = 0

        guard let device else {
            fail(.notConnected)
            return
        }
        if device.isAppleTV {
            startOnAppleTV(device, generation: generation)
            return
        }
        guard let client = monitor.ecpClient,
            client.location.absoluteString == device.location
        else {
            fail(.notConnected)
            return
        }
        if case .disconnected = monitor.status {
            fail(.notConnected)
            return
        }
        if Self.blocksCapture(privateListening: isPrivateListeningActive()) {
            fail(.privateListeningActive)
            return
        }
        phase = .preparing
        startCount += 1

        Task {
            guard await VoiceMicrophonePermission.request() else {
                guard generation == self.generation else { return }
                fail(.microphonePermissionDenied)
                return
            }
            let apps = await RoamDataHandler.shared.requestDeviceApps(deviceId: device.udn)
            guard generation == self.generation else { return }
            self.apps = apps
            await begin(
                .roku(VoiceSessionContext(
                    client: ECPVoiceClient(session: client, monitor: monitor),
                    apps: apps.map { VoiceApp(id: $0.id, name: $0.name) },
                    tvHost: client.location.host()
                )),
                generation: generation
            )
        }
    }

    /// Uses the remote screen's Companion connection; Siri on the TV does the rest.
    private func startOnAppleTV(_ device: Device, generation: Int) {
        guard let client = try? AppleTVSessionRegistry.session(for: device.id)?.connectedClient() else {
            fail(.notConnected)
            return
        }
        phase = .preparing
        startCount += 1
        Task {
            guard await VoiceMicrophonePermission.request() else {
                guard generation == self.generation else { return }
                fail(.microphonePermissionDenied)
                return
            }
            guard generation == self.generation else { return }
            apps = []
            await begin(.appleTV(client), generation: generation)
        }
    }

    private enum Target {
        case roku(VoiceSessionContext)
        case appleTV(AppleTVClient)
    }

    private static func blocksCapture(privateListening: Bool) -> Bool {
        #if os(macOS)
            false
        #else
            privateListening
        #endif
    }

    private func begin(_ target: Target, generation: Int) async {
        guard #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) else {
            fail(.recognizerUnavailable)
            return
        }
        let run = switch target {
        case .roku(let context): VoiceCommandRun(backend: VoiceCommandBackends.makeDefault(), context: context)
        case .appleTV(let client): VoiceCommandRun(session: AppleTVSiriVoiceSession(client: client))
        }
        self.run = run
        do {
            try await run.start(
                privateListeningActive: isPrivateListeningActive(),
                onLevel: { [weak self] value in
                    Task { @MainActor in self?.receive(level: value, generation: generation) }
                },
                onEvent: { [weak self] event in
                    self?.handle(event, generation: generation)
                }
            )
        } catch {
            guard generation == self.generation else { return }
            run.cancel()
            self.run = nil
            fail(Self.failure(for: error))
            return
        }
        guard generation == self.generation else {
            run.cancel()
            return
        }
        lastActivity = .now
        endpointTask = Task { [weak self] in
            await self?.watchForEndOfSpeech(generation: generation)
        }
    }

    private static func failure(for error: Error) -> VoiceCommandFailure {
        switch error as? VoiceCaptureError {
        case .noInputDevice: .noMicrophone
        case .privateListeningActive: .privateListeningActive
        case .engineFailed(let detail): .audioFailed(detail)
        case .none: .audioFailed(String(describing: error))
        }
    }

    private func receive(level value: Float, generation: Int) {
        guard generation == self.generation, isListening else { return }
        level = level * 0.6 + value * 0.4
        levels.removeFirst()
        levels.append(value)
        if heardSpeech, value > 0.35 {
            lastActivity = .now
        }
    }

    private func handle(_ event: VoiceCommandEvent, generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .preparing(let downloading):
            downloadingModel = downloading
            if phase != .listening { phase = .preparing }
        case .listening:
            downloadingModel = false
            if phase == .preparing { phase = .listening }
        case .partialTranscript(let text):
            if text != transcript {
                arrivingWordCount = Self.changedTailCount(from: transcript, to: text)
                transcript = text
                if !text.isEmpty {
                    heardSpeech = true
                    lastActivity = .now
                }
            }
        case .speechDetected:
            heardSpeech = true
            lastActivity = .now
        case .finalTranscript(let text):
            if !text.isEmpty { transcript = text }
            arrivingWordCount = 0
            stopCapture()
            phase = .processing
        case .executing:
            phase = .processing
        case .finished(let outcome):
            tearDown()
            successCount += 1
            show(.succeeded(Self.summary(for: outcome, apps: apps)), for: Self.outcomeVisibleFor)
        case .failed(let failure):
            tearDown()
            fail(failure)
        }
    }

    static func changedTailCount(from old: String, to new: String) -> Int {
        let before = old.split(separator: " ")
        let after = new.split(separator: " ")
        let shared = zip(before, after).prefix { $0.lowercased() == $1.lowercased() }.count
        return after.count - min(shared, max(0, after.count - 1))
    }

    private func watchForEndOfSpeech(generation: Int) async {
        let started = ContinuousClock.now
        while !Task.isCancelled, generation == self.generation, isListening {
            try? await Task.sleep(for: .milliseconds(100))
            let now = ContinuousClock.now
            if now - started > Self.maximumDuration {
                endOfSpeech()
                return
            }
            guard !isHolding else { continue }
            if heardSpeech, now - lastActivity > Self.silenceTimeout {
                endOfSpeech()
                return
            }
            if !heardSpeech, now - started > Self.nothingHeardTimeout {
                endOfSpeech()
                return
            }
        }
    }

    private func endOfSpeech() {
        guard isListening else { return }
        stopCapture()
        stopCount += 1
        phase = .processing
        run?.endOfSpeech()
    }

    private func stopCapture() {
        run?.stopCapture()
        endpointTask?.cancel()
        endpointTask = nil
        level = 0
    }

    private func tearDown() {
        stopCapture()
        run?.cancel()
        run = nil
        downloadingModel = false
    }

    private func fail(_ failure: VoiceCommandFailure) {
        Log.voice.notice("Voice command failed: \(String(describing: failure), privacy: .public)")
        tearDown()
        errorCount += 1
        isHolding = false
        show(.failed(Self.summary(for: failure)), for: Self.failureVisibleFor)
    }

    private func show(_ phase: Phase, for duration: Duration) {
        self.phase = phase
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.phase == phase else { return }
            self.phase = .idle
        }
    }

    /// For previews and screenshot tests.
    func preview(phase: Phase, transcript: String = "", levels: [Float]? = nil, downloadingModel: Bool = false) {
        self.phase = phase
        self.transcript = transcript
        self.heardSpeech = !transcript.isEmpty
        self.arrivingWordCount = transcript.isEmpty ? 0 : 1
        self.downloadingModel = downloadingModel
        if let levels {
            self.levels = levels
            self.level = levels.last ?? 0
        }
    }
}

#if DEBUG
    /// Fixed states for previews and screenshots: launch with
    /// `-VoiceCommandPreview <state>`, where state is one of `previewStates`.
    extension VoiceCommandController {
        static let previewState = UserDefaults.standard.string(forKey: "VoiceCommandPreview")

        static let previewStates = [
            "idle", "preparing", "downloading", "listeningEmpty", "listening", "processing", "searched",
            "searchedFallback", "launched", "paused", "pausedByKey", "micDenied", "notConnected", "nothingHeard",
            "notUnderstood", "privateListening", "languageUnsupported", "searchDidNotOpen",
        ]

        static let previewLevels: [Float] = [
            0.05, 0.1, 0.2, 0.45, 0.7, 0.55, 0.8, 0.62, 0.4, 0.66, 0.9, 0.5, 0.3, 0.58, 0.75, 0.42, 0.2, 0.35, 0.6,
            0.82, 0.48, 0.3, 0.55, 0.7,
        ]

        /// Spoken phrases for the fixtures, in the app's current language so screenshots carry no English.
        struct PreviewPhrases {
            var openPartial, search, open, pause, resume, notUnderstood: String
        }

        static let previewPhrases: [String: PreviewPhrases] = [
            "en": .init(openPartial: "Open Netf", search: "Search for Star Trek", open: "Open Netflix", pause: "Pause", resume: "Resume", notUnderstood: "Search"),
            "ar": .init(openPartial: "افتح Netf", search: "ابحث عن Star Trek", open: "افتح Netflix", pause: "إيقاف مؤقت", resume: "استئناف", notUnderstood: "ابحث"),
            "de": .init(openPartial: "Öffne Netf", search: "Suche nach Star Trek", open: "Öffne Netflix", pause: "Pause", resume: "Weiter", notUnderstood: "Suche"),
            "es": .init(openPartial: "Abre Netf", search: "Busca Star Trek", open: "Abre Netflix", pause: "Pausa", resume: "Continúa", notUnderstood: "Busca"),
            "es-419": .init(openPartial: "Abre Netf", search: "Busca Star Trek", open: "Abre Netflix", pause: "Pausa", resume: "Continúa", notUnderstood: "Busca"),
            "fil": .init(openPartial: "Buksan ang Netf", search: "Hanapin ang Star Trek", open: "Buksan ang Netflix", pause: "I-pause", resume: "Ituloy", notUnderstood: "Hanapin"),
            "fr": .init(openPartial: "Ouvre Netf", search: "Cherche Star Trek", open: "Ouvre Netflix", pause: "Pause", resume: "Reprends", notUnderstood: "Cherche"),
            "fr-CA": .init(openPartial: "Ouvre Netf", search: "Cherche Star Trek", open: "Ouvre Netflix", pause: "Pause", resume: "Reprends", notUnderstood: "Cherche"),
            "it": .init(openPartial: "Apri Netf", search: "Cerca Star Trek", open: "Apri Netflix", pause: "Pausa", resume: "Riprendi", notUnderstood: "Cerca"),
            "pa": .init(openPartial: "Netf ਖੋਲ੍ਹੋ", search: "Star Trek ਲਈ ਖੋਜੋ", open: "Netflix ਖੋਲ੍ਹੋ", pause: "ਰੋਕੋ", resume: "ਜਾਰੀ ਰੱਖੋ", notUnderstood: "ਖੋਜੋ"),
            "pt-BR": .init(openPartial: "Abrir Netf", search: "Buscar Star Trek", open: "Abrir Netflix", pause: "Pausar", resume: "Continuar", notUnderstood: "Buscar"),
            "pt-PT": .init(openPartial: "Abrir Netf", search: "Pesquisar Star Trek", open: "Abrir Netflix", pause: "Pausa", resume: "Retomar", notUnderstood: "Pesquisar"),
            "vi": .init(openPartial: "Mở Netf", search: "Tìm Star Trek", open: "Mở Netflix", pause: "Tạm dừng", resume: "Tiếp tục", notUnderstood: "Tìm"),
            "zh-Hans": .init(openPartial: "打开 Netf", search: "搜索 Star Trek", open: "打开 Netflix", pause: "暂停", resume: "继续播放", notUnderstood: "搜索"),
        ]

        static var phrases: PreviewPhrases {
            let language = Bundle.main.preferredLocalizations.first ?? "en"
            return previewPhrases[language] ?? previewPhrases["en"]!
        }

        func showPreview(_ state: String, apps: [AppLink]) {
            func outcome(_ plan: VoiceActionPlan, _ result: VoiceStepResult) -> Phase {
                .succeeded(Self.summary(for: VoiceCommandOutcome(plan: plan, results: [result]), apps: apps))
            }
            let say = Self.phrases
            let netflix = apps.first { $0.name == "Netflix" }.map { VoiceApp(id: $0.id, name: $0.name) }
                ?? VoiceApp(id: "12", name: "Netflix")
            switch state {
            case "preparing": preview(phase: .preparing)
            case "downloading": preview(phase: .preparing, downloadingModel: true)
            case "listeningEmpty": preview(phase: .listening, levels: Self.previewLevels.map { $0 * 0.3 })
            case "listening": preview(phase: .listening, transcript: say.openPartial, levels: Self.previewLevels)
            case "processing": preview(phase: .processing, transcript: say.search)
            case "searched":
                preview(phase: outcome(
                    VoiceActionPlan(transcript: say.search, recipeId: "search", actions: [.search(query: "Star Trek")]),
                    .searched(query: "Star Trek")))
            case "searchedFallback":
                preview(phase: outcome(
                    VoiceActionPlan(transcript: "Ted Lasso", recipeId: SearchRecipe.fallbackId, actions: [.search(query: "Ted Lasso")]),
                    .searched(query: "Ted Lasso")))
            case "launched":
                preview(phase: outcome(
                    VoiceActionPlan(transcript: say.open, recipeId: "launch", actions: [.launch(app: netflix, spoken: "Netflix")]),
                    .launched(app: netflix, via: .launchRequest)))
            case "paused":
                preview(phase: outcome(
                    VoiceActionPlan(transcript: say.pause, recipeId: "transport.pause", actions: [.transport(.pause)]),
                    .transport(.pause, via: .intent)))
            case "pausedByKey":
                preview(phase: outcome(
                    VoiceActionPlan(transcript: say.resume, recipeId: "transport.resume", actions: [.transport(.resume)]),
                    .transport(.resume, via: .key)))
            case "micDenied": preview(phase: .failed(Self.summary(for: .microphonePermissionDenied)))
            case "notConnected": preview(phase: .failed(Self.summary(for: .notConnected)))
            case "nothingHeard": preview(phase: .failed(Self.summary(for: .nothingHeard)))
            case "notUnderstood": preview(phase: .failed(Self.summary(for: .notUnderstood(say.notUnderstood))))
            case "privateListening": preview(phase: .failed(Self.summary(for: .privateListeningActive)))
            case "languageUnsupported": preview(phase: .failed(Self.summary(for: .localeUnsupported("xx"))))
            case "searchDidNotOpen": preview(phase: .failed(Self.summary(for: .searchFieldDidNotOpen)))
            default: preview(phase: .idle)
            }
        }
    }
#endif

// MARK: - Copy

extension VoiceCommandController {
    static func summary(for outcome: VoiceCommandOutcome, apps: [AppLink]) -> VoiceCommandSummary {
        let plan = outcome.plan
        let spoken = String(
            localized: "“\(plan.transcript)”", comment: "The words the user said, shown under a voice command result")
        if plan.recipeId == VoiceCommandOutcome.appleTVSiriRecipeId {
            return VoiceCommandSummary(
                title: String(localized: "Sent to Siri", comment: "Voice command result when Siri on the Apple TV took the command"),
                detail: String(
                    localized: "Siri on your Apple TV heard it and is handling it.",
                    comment: "Voice command result detail when Siri on the Apple TV took the command"),
                glyph: .symbol("appletv.fill"))
        }
        if outcome.results.last == .handedToTV {
            return VoiceCommandSummary(
                title: String(localized: "Sent to your TV", comment: "Voice command result when the TV's own voice search took the command"),
                detail: String(
                    localized: "Your Roku heard it and is handling it.",
                    comment: "Voice command result detail when the TV's own voice search took the command"),
                glyph: .symbol("tv.fill"))
        }
        guard let result = outcome.results.last else {
            return VoiceCommandSummary(
                title: String(localized: "Done", comment: "Voice command result when no step needs describing"),
                detail: spoken, glyph: .symbol("checkmark.circle.fill"))
        }
        switch result {
        case .searched(let query):
            let title = String(
                localized: "Searched for “\(query)”", comment: "Voice command result after searching on the TV")
            let detail: String
            if plan.fallbackReason != nil {
                detail = String(
                    localized: "No app called “\(query)” on this TV, so Roam searched for it.",
                    comment: "Voice command result detail when an open command matched no installed app")
            } else if plan.recipeId == SearchRecipe.fallbackId {
                detail = String(
                    localized: "That isn't a command, so Roam searched for it.",
                    comment: "Voice command result detail when the phrase was searched because no command matched")
            } else {
                detail = spoken
            }
            return VoiceCommandSummary(title: title, detail: detail, glyph: .symbol("magnifyingglass"))
        case .launched(let app, _):
            let title = String(localized: "Opened \(app.name)", comment: "Voice command result after opening an app")
            let glyph: VoiceCommandSummary.Glyph = apps.first { $0.id == app.id }.map { .app($0) }
                ?? .symbol("square.grid.2x2.fill")
            return VoiceCommandSummary(title: title, detail: spoken, glyph: glyph)
        case .transport(let command, let route):
            var detail = spoken
            if route == .key, let key = VoiceTransportRoutes.table[command]?.fallbackKey {
                detail = String(
                    localized: "Pressed \(key.description) on the remote",
                    comment: "Voice command result detail when a playback command was sent as a remote button")
            }
            return VoiceCommandSummary(title: transportTitle(command), detail: detail, glyph: .symbol(transportSymbol(command)))
        case .pressed(let button):
            return VoiceCommandSummary(
                title: String(localized: "Pressed \(button.description)", comment: "Voice command result after pressing a remote button"),
                detail: spoken,
                glyph: .symbol(button.systemIcon ?? "button.programmable"))
        case .intentSent, .handedToTV:
            return VoiceCommandSummary(
                title: String(localized: "Done", comment: "Voice command result when no step needs describing"),
                detail: spoken, glyph: .symbol("checkmark.circle.fill"))
        }
    }

    static func transportTitle(_ command: VoiceTransportCommand) -> String {
        switch command {
        case .pause: String(localized: "Paused", comment: "Voice command result after pausing playback")
        case .play: String(localized: "Playing", comment: "Voice command result after starting playback")
        case .resume: String(localized: "Resumed", comment: "Voice command result after resuming playback")
        case .rewind: String(localized: "Rewinding", comment: "Voice command result after starting to rewind")
        case .fastForward: String(localized: "Fast forwarding", comment: "Voice command result after starting to fast forward")
        case .next: String(localized: "Skipped to the next one", comment: "Voice command result after skipping to the next episode or video")
        case .replay: String(localized: "Instant replay", comment: "Voice command result after replaying the last few seconds")
        case .startOver: String(localized: "Started over", comment: "Voice command result after restarting from the beginning")
        }
    }

    static func transportSymbol(_ command: VoiceTransportCommand) -> String {
        switch command {
        case .pause: "pause.fill"
        case .play, .resume: "play.fill"
        case .rewind: "backward.fill"
        case .fastForward: "forward.fill"
        case .next: "forward.end.fill"
        case .replay: "gobackward"
        case .startOver: "backward.end.fill"
        }
    }

    static func summary(for failure: VoiceCommandFailure) -> VoiceFailureSummary {
        func make(_ title: String, _ message: String, _ symbol: String, _ action: VoiceFailureSummary.Action) -> VoiceFailureSummary {
            VoiceFailureSummary(failure: failure, title: title, message: message, symbol: symbol, action: action)
        }
        switch failure {
        case .microphonePermissionDenied:
            return make(
                String(localized: "Microphone access is off", comment: "Voice command error title"),
                String(localized: "Allow Roam to use the microphone in Settings to give voice commands.", comment: "Voice command error message"),
                "mic.slash.fill", .openMicrophoneSettings)
        case .localeUnsupported:
            return make(
                String(localized: "Your language isn't supported yet", comment: "Voice command error title"),
                String(localized: "Speech recognition isn't available for your language on this device.", comment: "Voice command error message"),
                "globe", .none)
        case .recognizerUnavailable:
            return make(
                String(localized: "Speech recognition isn't available", comment: "Voice command error title"),
                String(localized: "Try again in a moment.", comment: "Voice command error message"),
                "waveform.slash", .retry)
        case .modelInstallFailed:
            return make(
                String(localized: "Couldn't get speech recognition ready", comment: "Voice command error title"),
                String(localized: "Roam needs to download the speech model once. Connect to the internet and try again.", comment: "Voice command error message"),
                "arrow.down.circle", .retry)
        case .noMicrophone:
            return make(
                String(localized: "No microphone found", comment: "Voice command error title"),
                String(localized: "Connect a microphone and try again.", comment: "Voice command error message"),
                "mic.slash.fill", .retry)
        case .privateListeningActive:
            return make(
                String(localized: "Private listening is on", comment: "Voice command error title"),
                String(localized: "Voice commands can't use the microphone while the TV plays through this device.", comment: "Voice command error message"),
                "headphones", .stopPrivateListening)
        case .audioFailed:
            return make(
                String(localized: "Couldn't start the microphone", comment: "Voice command error title"),
                String(localized: "Another app may be using it. Try again in a moment.", comment: "Voice command error message"),
                "mic.slash.fill", .retry)
        case .notConnected:
            return make(
                String(localized: "Can't reach your TV", comment: "Voice command error title"),
                String(localized: "Make sure your Roku is on and on the same Wi-Fi as this device.", comment: "Voice command error message"),
                "wifi.exclamationmark", .retry)
        case .nothingHeard:
            return make(
                String(localized: "Didn't hear anything", comment: "Voice command error title"),
                String(localized: "Speak after tapping the mic, for example “Open YouTube”.", comment: "Voice command error message"),
                "ear", .retry)
        case .notUnderstood(let text):
            return make(
                String(localized: "Didn't understand “\(text)”", comment: "Voice command error title"),
                String(localized: "Try “Search for comedies”, “Open Netflix” or “Pause”.", comment: "Voice command error message"),
                "questionmark.bubble", .retry)
        case .searchFieldDidNotOpen:
            return make(
                String(localized: "The TV didn't open search", comment: "Voice command error title"),
                String(localized: "Go to the Roku home screen and try again.", comment: "Voice command error message"),
                "magnifyingglass", .retry)
        case .commandFailed:
            return make(
                String(localized: "The TV didn't respond", comment: "Voice command error title"),
                String(localized: "Check that your Roku is on and try again.", comment: "Voice command error message"),
                "exclamationmark.triangle.fill", .retry)
        case .backendUnavailable:
            return make(
                String(localized: "Voice commands aren't available", comment: "Voice command error title"),
                String(localized: "This kind of voice command isn't supported yet.", comment: "Voice command error message"),
                "exclamationmark.triangle.fill", .none)
        case .tvVoiceUnreachable:
            return make(
                String(localized: "Your TV's voice search didn't answer", comment: "Voice command error title"),
                String(
                    localized: "Roam couldn't reach it on this network. See this TV's settings in Roam for how to set it up.",
                    comment: "Voice command error message"),
                "tv.slash", .retry)
        }
    }
}

/// Lets the controller drive a run without naming OS 27 types.
@MainActor
protocol VoiceCommandRunning: AnyObject {
    func endOfSpeech()
    func stopCapture()
    func cancel()
}

/// One command: the capture component feeding one backend session.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
@MainActor
final class VoiceCommandRun: VoiceCommandRunning {
    private let session: any VoiceCommandSession
    private let capture = VoiceAudioCapture()
    private var events: Task<Void, Never>?

    init(backend: any VoiceCommandBackend, context: VoiceSessionContext) {
        session = backend.startSession(context)
    }

    init(session: any VoiceCommandSession) {
        self.session = session
    }

    func start(
        privateListeningActive: Bool,
        onLevel: @escaping VoiceAudioCapture.LevelHandler,
        onEvent: @escaping @MainActor (VoiceCommandEvent) -> Void
    ) async throws {
        let session = session
        events = Task {
            for await event in session.events {
                onEvent(event)
            }
        }
        try await capture.start(
            privateListeningActive: privateListeningActive,
            onBuffer: { session.append($0) },
            onLevel: onLevel
        )
    }

    func endOfSpeech() {
        capture.stop()
        session.endOfSpeech()
    }

    func stopCapture() {
        capture.stop()
    }

    func cancel() {
        capture.stop()
        session.cancel()
        events?.cancel()
    }
}
