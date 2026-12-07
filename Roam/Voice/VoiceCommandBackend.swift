@preconcurrency import AVFoundation
import Foundation

struct VoiceSessionContext: Sendable {
    let client: any VoiceECPClient
    let apps: [VoiceApp]
    var locale: Locale = .current
    /// The TV's LAN address, dotted IPv4, when it is known.
    var tvHost: String?
}

struct VoiceCommandOutcome: Equatable, Sendable {
    let plan: VoiceActionPlan
    let results: [VoiceStepResult]
}

enum VoiceCommandFailure: Error, Equatable, Sendable {
    case microphonePermissionDenied
    case localeUnsupported(String)
    case recognizerUnavailable
    case modelInstallFailed
    case noMicrophone
    case privateListeningActive
    case audioFailed(String)
    case notConnected
    case nothingHeard
    case notUnderstood(String)
    case searchFieldDidNotOpen
    case commandFailed(String)
    case backendUnavailable
    case tvVoiceUnreachable
}

enum VoiceCommandEvent: Equatable, Sendable {
    /// Getting ready; `downloadingModel` when the speech model is being fetched.
    case preparing(downloadingModel: Bool)
    /// Audio is being recognised.
    case listening
    case partialTranscript(String)
    /// Speech was heard, from a backend that produces no transcript.
    case speechDetected
    case finalTranscript(String)
    case executing(VoiceActionPlan)
    case finished(VoiceCommandOutcome)
    case failed(VoiceCommandFailure)
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
/// The swappable boundary: audio and end-of-speech in, progress and one final
/// outcome out, for one TV session. `finished` or `failed` ends `events`.
protocol VoiceCommandBackend: Sendable {
    func startSession(_ context: VoiceSessionContext) -> any VoiceCommandSession
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
protocol VoiceCommandSession: AnyObject, Sendable {
    var events: AsyncStream<VoiceCommandEvent> { get }
    /// Called on the audio thread with buffers in the microphone's format.
    func append(_ buffer: AVReadOnlyAudioPCMBuffer)
    func endOfSpeech()
    func cancel()
}

/// The one place the backend is chosen.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
enum VoiceCommandBackends {
    static func makeDefault(route: VoiceCommandRoute = .stored) -> any VoiceCommandBackend {
        switch route {
        case .automatic: TVVoiceCommandBackend()
        case .onDevice: LocalVoiceCommandBackend()
        // A fresh availability record, so an earlier failed probe does not
        // skip the attempt.
        case .tv:
            TVVoiceCommandBackend(
                fallback: FailingVoiceCommandBackend(failure: .tvVoiceUnreachable), availability: WifiRemoteAvailability())
        }
    }
}

/// Which backend takes voice commands. Anything but `automatic` is for
/// testing one route on its own.
enum VoiceCommandRoute: String, CaseIterable, Sendable {
    case automatic = "auto"
    /// The TV's own voice search, with no fallback.
    case tv
    case onDevice = "on-device"

    static var stored: VoiceCommandRoute {
        UserDefaults.standard.string(forKey: UserDefaultKeys.voiceCommandRoute).flatMap(Self.init) ?? .automatic
    }
}

/// Ends every session with `failure`.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
struct FailingVoiceCommandBackend: VoiceCommandBackend {
    let failure: VoiceCommandFailure

    func startSession(_ context: VoiceSessionContext) -> any VoiceCommandSession {
        FailingVoiceCommandSession(failure: failure)
    }
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private final class FailingVoiceCommandSession: VoiceCommandSession {
    let events: AsyncStream<VoiceCommandEvent>

    init(failure: VoiceCommandFailure) {
        events = AsyncStream { continuation in
            continuation.yield(.failed(failure))
            continuation.finish()
        }
    }

    func append(_ buffer: AVReadOnlyAudioPCMBuffer) {}
    func endOfSpeech() {}
    func cancel() {}
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
/// Recognises on the phone or Mac, interprets with `VoiceInterpreter`, and
/// runs the plan with `VoiceCommandExecutor`.
struct LocalVoiceCommandBackend: VoiceCommandBackend {
    var interpreter = VoiceInterpreter.standard
    var refiner: (any VoiceIntentRefiner)? = VoiceIntentRefiners.makeDefault()

    func startSession(_ context: VoiceSessionContext) -> any VoiceCommandSession {
        LocalVoiceCommandSession(context: context, interpreter: interpreter, refiner: refiner)
    }

    /// Interprets and runs a finished transcript. The live session and the
    /// text harness both end here.
    static func handle(
        transcript: String, context: VoiceSessionContext, interpreter: VoiceInterpreter = .standard,
        refiner: (any VoiceIntentRefiner)? = nil,
        onPlan: @Sendable (VoiceActionPlan) -> Void = { _ in }
    ) async -> Result<VoiceCommandOutcome, VoiceCommandFailure> {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.nothingHeard) }
        guard var plan = interpreter.interpret(trimmed, apps: context.apps, locale: context.locale) else {
            return .failure(.notUnderstood(trimmed))
        }
        if let refiner, VoiceModelPlanner.wantsRefinement(plan),
            let intent = await refiner.intent(for: trimmed, apps: context.apps, locale: context.locale)
        {
            plan = VoiceModelPlanner.plan(from: intent, base: plan, apps: context.apps, locale: context.locale)
        }
        onPlan(plan)
        let executor = VoiceCommandExecutor(
            client: context.client, cultureCode: VoiceEventBuilder.cultureCode(for: context.locale))
        do {
            let results = try await executor.execute(plan)
            Log.voice.notice("Ran \(plan.recipeId, privacy: .public) with \(results.count, privacy: .public) steps")
            return .success(VoiceCommandOutcome(plan: plan, results: results))
        } catch let error as VoiceExecutionError {
            Log.voice.error("Voice command \(plan.recipeId, privacy: .public) failed: \(String(describing: error.kind), privacy: .public)")
            switch error.kind {
            case .searchFieldDidNotOpen: return .failure(.searchFieldDidNotOpen)
            case .rejected(let what): return .failure(.commandFailed(what))
            case .requestFailed(let what): return .failure(.commandFailed(what))
            }
        } catch {
            return .failure(.commandFailed(String(describing: error)))
        }
    }
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private final class LocalVoiceCommandSession: VoiceCommandSession, @unchecked Sendable {
    let events: AsyncStream<VoiceCommandEvent>
    private let continuation: AsyncStream<VoiceCommandEvent>.Continuation
    private let lock = NSLock()
    private var pending: [AVReadOnlyAudioPCMBuffer] = []
    private var transcription: (any LiveTranscription)?
    private var ended = false
    private var endWaiter: CheckedContinuation<Void, Never>?
    private var task: Task<Void, Never>?

    init(context: VoiceSessionContext, interpreter: VoiceInterpreter, refiner: (any VoiceIntentRefiner)?) {
        (events, continuation) = AsyncStream.makeStream(of: VoiceCommandEvent.self)
        task = Task { [weak self] in
            await self?.run(context: context, interpreter: interpreter, refiner: refiner)
        }
    }

    private func run(
        context: VoiceSessionContext, interpreter: VoiceInterpreter, refiner: (any VoiceIntentRefiner)?
    ) async {
        Task { await refiner?.prewarm(locale: context.locale) }
        continuation.yield(.preparing(downloadingModel: await SpeechRecognizer.needsModelDownload(locale: context.locale)))
        let recognizer: SpeechRecognizer
        do {
            recognizer = try await SpeechRecognizer.prepare(
                locale: context.locale, contextualStrings: context.apps.map(\.name))
            let live = try await recognizer.start { [continuation] partial in
                continuation.yield(.partialTranscript(partial))
            }
            let backlog: [AVReadOnlyAudioPCMBuffer] = lock.withLock {
                transcription = live
                defer { pending = [] }
                return pending
            }
            backlog.forEach(live.append)
        } catch {
            finish(.failed(Self.failure(for: error)))
            return
        }
        continuation.yield(.listening)

        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let alreadyEnded = lock.withLock {
                if !ended { endWaiter = waiter }
                return ended
            }
            if alreadyEnded { waiter.resume() }
        }
        guard !Task.isCancelled, let live = lock.withLock({ transcription }) else { return }

        let transcript: String
        do {
            transcript = try await live.finish()
        } catch {
            finish(.failed(.recognizerUnavailable))
            return
        }
        continuation.yield(.finalTranscript(transcript))
        let result = await LocalVoiceCommandBackend.handle(
            transcript: transcript, context: context, interpreter: interpreter, refiner: refiner
        ) { [continuation] plan in
            continuation.yield(.executing(plan))
        }
        switch result {
        case .success(let outcome): finish(.finished(outcome))
        case .failure(let failure): finish(.failed(failure))
        }
    }

    private func finish(_ event: VoiceCommandEvent) {
        continuation.yield(event)
        continuation.finish()
    }

    private static func failure(for error: Error) -> VoiceCommandFailure {
        switch error as? SpeechRecognizerError {
        case .localeUnsupported(let id): .localeUnsupported(id)
        case .modelInstallFailed: .modelInstallFailed
        case .unavailable, .none: .recognizerUnavailable
        }
    }

    func append(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let live: (any LiveTranscription)? = lock.withLock {
            if transcription == nil, !ended { pending.append(buffer) }
            return ended ? nil : transcription
        }
        live?.append(buffer)
    }

    func endOfSpeech() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            ended = true
            defer { endWaiter = nil }
            return endWaiter
        }
        waiter?.resume()
    }

    func cancel() {
        let live = lock.withLock { transcription }
        live?.cancel()
        task?.cancel()
        endOfSpeech()
        continuation.finish()
    }
}
