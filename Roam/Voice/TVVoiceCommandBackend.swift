@preconcurrency import AVFoundation
import Foundation
import RoamAppleTV

/// Converts microphone buffers to what the TV's voice capture takes: 16 kHz
/// mono signed 16 bit little-endian PCM in 20 ms frames. Not thread safe.
final class VoicePCM16Encoder {
    static let frameBytes = 640
    static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!

    private var converter: AVAudioConverter?
    private var remainder = Data()

    /// Whole frames ready to send. A partial frame waits for the next buffer.
    func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: Self.format)
        }
        guard let converter, buffer.frameLength > 0 else { return [] }
        let ratio = Self.format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: capacity) else { return [] }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = buffer
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            status.pointee = pending == nil ? .noDataNow : .haveData
            defer { pending = nil }
            return pending
        }
        if let samples = output.int16ChannelData, output.frameLength > 0 {
            remainder.append(UnsafeBufferPointer(start: samples[0], count: Int(output.frameLength)))
        }
        var frames: [Data] = []
        while remainder.count >= Self.frameBytes {
            frames.append(Data(remainder.prefix(Self.frameBytes)))
            remainder = Data(remainder.dropFirst(Self.frameBytes))
        }
        return frames
    }

    /// The last partial frame, padded with silence.
    func flush() -> Data? {
        guard !remainder.isEmpty else { return nil }
        defer { remainder = Data() }
        return remainder + Data(count: Self.frameBytes - remainder.count)
    }
}

/// Uses the TV's own voice search when the TV can be reached as a Wi-Fi
/// remote (`WifiRemoteLink`), and `fallback` otherwise. The TV then does the
/// recognising and acts on what it heard, as it does for its own remote.
///
/// The choice is made per command, while the microphone already runs:
/// 1. the TV acks a report sent to its Wi-Fi Direct address, and
/// 2. it asks for microphone audio once Search is held.
/// If either does not happen the audio captured so far goes to `fallback`.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
struct TVVoiceCommandBackend: VoiceCommandBackend {
    var fallback: any VoiceCommandBackend = LocalVoiceCommandBackend()
    var availability = WifiRemoteAvailability.shared
    var identity: @Sendable () -> WifiRemoteIdentity = { .stored() }

    func startSession(_ context: VoiceSessionContext) -> any VoiceCommandSession {
        guard let host = context.tvHost, availability.shouldTry(host) else {
            return fallback.startSession(context)
        }
        return TVVoiceCommandSession(
            host: host, context: context, fallback: fallback, availability: availability, identity: identity())
    }
}

@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
private final class TVVoiceCommandSession: VoiceCommandSession, @unchecked Sendable {
    private enum Route {
        case deciding
        case tv(WifiRemoteLink)
        case fallback(any VoiceCommandSession)
    }

    /// Buffers above this level count as speech; see `VoiceAudioCapture.level`.
    private static let speechLevel: Float = 0.35
    private static let speechBuffers = 4

    let events: AsyncStream<VoiceCommandEvent>
    private let continuation: AsyncStream<VoiceCommandEvent>.Continuation
    private let lock = NSLock()
    private var route = Route.deciding
    private var backlog: [AVReadOnlyAudioPCMBuffer] = []
    private var ended = false
    private var cancelled = false
    private var loudBuffers = 0
    /// Encoding and sending happen here so frames leave in capture order.
    private let audioQueue = DispatchQueue(label: "com.msdrigg.roam.tv-voice-audio")
    private let encoder = VoicePCM16Encoder()
    private var task: Task<Void, Never>?

    init(
        host: String, context: VoiceSessionContext, fallback: any VoiceCommandBackend,
        availability: WifiRemoteAvailability, identity: WifiRemoteIdentity
    ) {
        (events, continuation) = AsyncStream.makeStream(of: VoiceCommandEvent.self)
        task = Task { [weak self] in
            await self?.run(host: host, context: context, fallback: fallback, availability: availability, identity: identity)
        }
    }

    private func run(
        host: String, context: VoiceSessionContext, fallback: any VoiceCommandBackend,
        availability: WifiRemoteAvailability, identity: WifiRemoteIdentity
    ) async {
        continuation.yield(.preparing(downloadingModel: false))
        guard let link = await Self.openLink(host: host, availability: availability, identity: identity) else {
            availability.record(host, works: false)
            await runFallback(fallback, context: context)
            return
        }
        if lock.withLock({ cancelled }) {
            link.close()
            return
        }
        let microphoneAsked = await link.pressSearch()
        if lock.withLock({ cancelled }) {
            await link.releaseSearch(timeout: .zero)
            link.close()
            return
        }
        guard microphoneAsked else {
            Log.voice.notice("TV at \(host, privacy: .public) acked the remote link but did not ask for audio")
            await link.releaseSearch(timeout: .zero)
            link.close()
            availability.record(host, works: false)
            await runFallback(fallback, context: context)
            return
        }
        availability.record(host, works: true)

        lock.withLock {
            route = .tv(link)
            let waiting = backlog
            backlog = []
            audioQueue.async { [self] in waiting.forEach { transmit($0, over: link) } }
        }
        continuation.yield(.listening)

        // The TV closes the microphone itself when it has heard enough.
        while !lock.withLock({ ended }), link.isMicrophoneOpen {
            try? await Task.sleep(for: .milliseconds(20))
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            audioQueue.async { [self] in
                if let tail = encoder.flush(), link.isMicrophoneOpen { link.send(audio: tail) }
                done.resume()
            }
        }
        await link.releaseSearch()
        link.close()
        guard !lock.withLock({ cancelled }) else { return }
        Log.voice.notice("Voice command handed to the TV at \(host, privacy: .public)")
        continuation.yield(.finished(.handedToTV))
        continuation.finish()
    }

    private static func openLink(
        host: String, availability: WifiRemoteAvailability, identity: WifiRemoteIdentity
    ) async -> WifiRemoteLink? {
        let link: WifiRemoteLink
        do {
            link = try WifiRemoteLink(host: host, identity: identity)
        } catch {
            Log.voice.notice("Wi-Fi remote link not opened: \(String(describing: error), privacy: .public)")
            return nil
        }
        guard await link.hello() else {
            link.close()
            return nil
        }
        // A TV that already knows this remote asks for nothing, so the wait
        // can be short. After a restart it asks again and extends the wait.
        await link.settle(quiet: .milliseconds(availability.hasWorked(host) ? 50 : 150))
        return link
    }

    private func runFallback(_ backend: any VoiceCommandBackend, context: VoiceSessionContext) async {
        let session = backend.startSession(context)
        let (waiting, alreadyEnded, isCancelled): ([AVReadOnlyAudioPCMBuffer], Bool, Bool) = lock.withLock {
            route = .fallback(session)
            defer { backlog = [] }
            return (backlog, ended, cancelled)
        }
        guard !isCancelled else {
            session.cancel()
            return
        }
        waiting.forEach(session.append)
        if alreadyEnded { session.endOfSpeech() }
        for await event in session.events {
            continuation.yield(event)
        }
        continuation.finish()
    }

    /// Runs on `audioQueue`.
    private func transmit(_ buffer: AVReadOnlyAudioPCMBuffer, over link: WifiRemoteLink) {
        guard link.isMicrophoneOpen else { return }
        for frame in encoder.encode(AVAudioPCMBuffer(copying: buffer)) {
            link.send(audio: frame)
        }
    }

    func append(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let loud = VoiceAudioCapture.level(of: buffer) >= Self.speechLevel
        let (target, speechBegan): (Route, Bool) = lock.withLock {
            guard !ended else { return (.deciding, false) }
            var began = false
            if loud {
                loudBuffers += 1
                began = loudBuffers == Self.speechBuffers
            }
            switch route {
            case .deciding: backlog.append(buffer)
            case .tv(let link): audioQueue.async { [self] in transmit(buffer, over: link) }
            case .fallback: break
            }
            return (route, began)
        }
        switch target {
        case .fallback(let session): session.append(buffer)
        // The TV sends no transcript, so this is what tells the controller
        // that silence from here on means the command is over.
        case .tv: if speechBegan { continuation.yield(.speechDetected) }
        case .deciding: break
        }
    }

    func endOfSpeech() {
        let target = lock.withLock {
            ended = true
            return route
        }
        if case .fallback(let session) = target { session.endOfSpeech() }
    }

    func cancel() {
        let target = lock.withLock {
            cancelled = true
            ended = true
            return route
        }
        if case .fallback(let session) = target { session.cancel() }
        continuation.finish()
    }
}

extension VoiceCommandOutcome {
    /// The TV recognised and ran the command itself, so there is no
    /// transcript and no plan to report.
    static let handedToTV = VoiceCommandOutcome(
        plan: VoiceActionPlan(transcript: "", recipeId: "tv.voice", actions: []), results: [.handedToTV])
}

/// Streams the microphone to Siri on an Apple TV, which recognises and runs
/// the command itself, as it does for the iPhone's Apple TV Remote.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
final class AppleTVSiriVoiceSession: VoiceCommandSession, @unchecked Sendable {
    let events: AsyncStream<VoiceCommandEvent>
    private let continuation: AsyncStream<VoiceCommandEvent>.Continuation
    private let packets: AsyncStream<[Data]>.Continuation
    private let lock = NSLock()
    private var ended = false
    private var cancelled = false
    private var loudBuffers = 0
    /// Encoding happens here so packets leave in capture order.
    private let audioQueue = DispatchQueue(label: "com.msdrigg.roam.appletv-siri-audio")
    private let encoder: SiriOpusEncoder?
    private var task: Task<Void, Never>?

    init(client: AppleTVClient) {
        (events, continuation) = AsyncStream.makeStream(of: VoiceCommandEvent.self)
        let (stream, packets) = AsyncStream.makeStream(of: [Data].self)
        self.packets = packets
        encoder = try? SiriOpusEncoder()
        task = Task { [weak self] in
            await self?.run(client: client, packets: stream)
        }
    }

    private func run(client: AppleTVClient, packets: AsyncStream<[Data]>) async {
        continuation.yield(.preparing(downloadingModel: false))
        guard encoder != nil else {
            finish(.failed(.audioFailed("Opus encoder unavailable")))
            return
        }
        do {
            try await client.beginSiri()
        } catch {
            Log.voice.error("Apple TV Siri did not start: \(error, privacy: .public)")
            try? await client.endSiri()
            finish(.failed(.commandFailed(error.localizedDescription)))
            return
        }
        continuation.yield(.listening)
        for await batch in packets {
            do {
                try await client.sendSiriAudio(batch)
            } catch {
                Log.voice.error("Apple TV Siri audio failed: \(error, privacy: .public)")
                break
            }
        }
        // Always release the Siri button, or the TV keeps listening.
        try? await client.endSiri()
        guard !lock.withLock({ cancelled }) else { return }
        Log.voice.notice("Voice command handed to Siri on the Apple TV")
        finish(.finished(.handedToAppleTV))
    }

    private func finish(_ event: VoiceCommandEvent) {
        continuation.yield(event)
        continuation.finish()
    }

    func append(_ buffer: AVReadOnlyAudioPCMBuffer) {
        let loud = VoiceAudioCapture.level(of: buffer) >= 0.35
        let (accept, speechBegan): (Bool, Bool) = lock.withLock {
            guard !ended else { return (false, false) }
            if loud { loudBuffers += 1 }
            return (true, loud && loudBuffers == 4)
        }
        guard accept, encoder != nil else { return }
        let copy = AVAudioPCMBuffer(copying: buffer)
        audioQueue.async { [self] in
            guard let encoder else { return }
            let encoded = encoder.encode(copy)
            if !encoded.isEmpty { packets.yield(encoded) }
        }
        // Siri sends no transcript back, so this is what tells the controller
        // that silence from here on means the command is over.
        if speechBegan { continuation.yield(.speechDetected) }
    }

    func endOfSpeech() {
        let first: Bool = lock.withLock {
            defer { ended = true }
            return !ended
        }
        guard first else { return }
        audioQueue.async { [self] in
            if let tail = encoder?.flush(), !tail.isEmpty { packets.yield(tail) }
            packets.finish()
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            ended = true
        }
        audioQueue.async { [packets] in packets.finish() }
        continuation.finish()
    }
}

extension VoiceCommandOutcome {
    static let appleTVSiriRecipeId = "appletv.siri"

    /// Siri on the Apple TV recognised and ran the command.
    static let handedToAppleTV = VoiceCommandOutcome(
        plan: VoiceActionPlan(transcript: "", recipeId: appleTVSiriRecipeId, actions: []), results: [.handedToTV])
}
