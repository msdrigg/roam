@preconcurrency import AVFoundation
import Foundation
import Speech

enum SpeechRecognizerError: Error, Equatable {
    case localeUnsupported(String)
    case unavailable
    case modelInstallFailed(String)
}

/// One utterance being recognised. `append` is called from the audio thread.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
protocol LiveTranscription: AnyObject, Sendable {
    func append(_ buffer: AVReadOnlyAudioPCMBuffer)
    /// Ends the audio and returns the final transcript, "" when nothing was said.
    func finish() async throws -> String
    func cancel()
}

/// On-device recognition with `SpeechAnalyzer` and `SpeechTranscriber`:
/// streaming, volatile partial results, no speech permission prompt, and
/// nothing leaves the device. The model is downloaded once per language.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
struct SpeechRecognizer: Sendable {
    let locale: Locale
    var contextualStrings: [String] = []

    /// Whether this device can run the transcriber at all. Drives whether the mic shows.
    static var isSupported: Bool {
        SpeechTranscriber.isAvailable
    }

    /// Whether the model for `locale` still has to be downloaded.
    static func needsModelDownload(locale: Locale = .current) async -> Bool {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return false }
        let status = await AssetInventory.status(forModules: [makeTranscriber(supported)])
        return status < .installed
    }

    /// Resolves the locale and installs its model if needed.
    static func prepare(locale: Locale = .current, contextualStrings: [String] = []) async throws -> SpeechRecognizer {
        guard SpeechTranscriber.isAvailable else { throw SpeechRecognizerError.unavailable }
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SpeechRecognizerError.localeUnsupported(locale.identifier)
        }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [makeTranscriber(supported)]) {
                Log.voice.notice("Installing speech model for \(supported.identifier, privacy: .public)")
                try await request.downloadAndInstall()
            }
        } catch {
            throw SpeechRecognizerError.modelInstallFailed(String(describing: error))
        }
        return SpeechRecognizer(locale: supported, contextualStrings: contextualStrings)
    }

    static func makeTranscriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
    }

    func start(onPartial: @escaping @Sendable (String) -> Void) async throws -> any LiveTranscription {
        try await AnalyzerTranscription(locale: locale, contextualStrings: contextualStrings, onPartial: onPartial)
    }

    /// Feeds an audio file through the same live path the microphone uses,
    /// as fast as it can be read. Used by tests and the speech harness.
    func transcribe(fileURL: URL, onPartial: @escaping @Sendable (String) -> Void = { _ in }) async throws -> String {
        let file = try AVAudioFile(forReading: fileURL)
        let transcription = try await start(onPartial: onPartial)
        while file.framePosition < file.length {
            let buffer = try file.read(frameCount: 4096)
            if buffer.frameLength == 0 { break }
            transcription.append(buffer)
        }
        return try await transcription.finish()
    }

    static func join(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private final class AnalyzerTranscription: LiveTranscription, @unchecked Sendable {
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let converter: AnalyzerInputConverter
    private let results: Task<String, Error>
    private var padded = false

    init(locale: Locale, contextualStrings: [String], onPartial: @escaping @Sendable (String) -> Void) async throws {
        let transcriber = SpeechRecognizer.makeTranscriber(locale)
        analyzer = SpeechAnalyzer(modules: [transcriber])
        converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        input = continuation
        results = Task {
            var finalized: [String] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    finalized.append(text)
                    onPartial(SpeechRecognizer.join(finalized))
                } else {
                    onPartial(SpeechRecognizer.join(finalized + [text]))
                }
            }
            return SpeechRecognizer.join(finalized)
        }
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }
        try await analyzer.start(inputSequence: stream)
    }

    /// The transcriber drops the first word when speech starts at the very
    /// first sample, which happens when someone talks as they press the mic.
    /// Measured with `scripts/voice-check.sh`: one-word commands came back
    /// empty without this lead-in.
    static let leadingSilence = 0.3

    func append(_ buffer: AVReadOnlyAudioPCMBuffer) {
        do {
            let copy = AVAudioPCMBuffer(copying: buffer)
            if !padded {
                padded = true
                let frames = AVAudioFrameCount(copy.format.sampleRate * Self.leadingSilence)
                if let silence = AVAudioPCMBuffer(pcmFormat: copy.format, frameCapacity: frames) {
                    silence.frameLength = frames
                    for audio in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                        if let data = audio.mData { memset(data, 0, Int(audio.mDataByteSize)) }
                    }
                    for converted in try converter.convert(silence, at: nil) {
                        input.yield(converted)
                    }
                }
            }
            for converted in try converter.convert(copy, at: nil) {
                input.yield(converted)
            }
        } catch {
            Log.voice.error("Audio conversion failed: \(error, privacy: .public)")
        }
    }

    func finish() async throws -> String {
        if let tail = try? converter.flush() {
            tail.forEach { input.yield($0) }
        }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await results.value
    }

    func cancel() {
        input.finish()
        results.cancel()
        let analyzer = analyzer
        Task { await analyzer.cancelAndFinishNow() }
    }
}
