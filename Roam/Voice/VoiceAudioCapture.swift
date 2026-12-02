@preconcurrency import AVFoundation
import Foundation

enum VoiceCaptureError: Error, Equatable {
    case noInputDevice
    case privateListeningActive
    case engineFailed(String)
}

enum VoiceMicrophonePermission {
    static func request() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }
}

/// Microphone capture with level metering. Hands read-only PCM buffers to
/// whoever started it and knows nothing about recognition.
///
/// Private listening on iOS and visionOS holds the shared audio session in
/// `.playback` with the long-form route policy, which cannot be combined with
/// recording, so capture refuses to start while it runs. On macOS each engine
/// talks to its device directly and the two run side by side.
@available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
final class VoiceAudioCapture: @unchecked Sendable {
    typealias BufferHandler = @Sendable (AVReadOnlyAudioPCMBuffer) -> Void
    /// Level in 0...1, roughly -50 dBFS to 0 dBFS, once per buffer.
    typealias LevelHandler = @Sendable (Float) -> Void

    private let engine = AVAudioEngine()
    private var running = false

    func start(privateListeningActive: Bool, onBuffer: @escaping BufferHandler, onLevel: @escaping LevelHandler) async throws {
        guard !running else { return }
        #if !os(macOS)
            if privateListeningActive {
                throw VoiceCaptureError.privateListeningActive
            }
            try await Self.configureSession(active: true)
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw VoiceCaptureError.noInputDevice
        }
        do {
            try input.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                onBuffer(buffer)
                onLevel(Self.level(of: buffer))
            }
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw VoiceCaptureError.engineFailed(String(describing: error))
        }
        running = true
    }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        #if !os(macOS)
            Task.detached { try? await Self.configureSession(active: false) }
        #endif
    }

    #if !os(macOS)
        /// `setCategory` and `setActive` block on IPC to the media server, so
        /// they run off the main actor.
        private static func configureSession(active: Bool) async throws {
            try await Task.detached {
                let session = AVAudioSession.sharedInstance()
                if active {
                    try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
                    try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                } else {
                    try session.setActive(false, options: .notifyOthersOnDeactivation)
                    try session.setCategory(.ambient)
                }
            }.value
        }
    #endif

    static func level(of buffer: AVReadOnlyAudioPCMBuffer) -> Float {
        let frames = buffer.frameLength
        guard frames > 0 else { return 0 }
        var sum: Float = 0
        switch buffer.channelData(0) {
        case .float(let samples):
            for i in 0..<min(frames, samples.count) { sum += samples[i] * samples[i] }
        case .int16(let samples):
            for i in 0..<min(frames, samples.count) {
                let sample = Float(samples[i]) / Float(Int16.max)
                sum += sample * sample
            }
        case .int32(let samples):
            for i in 0..<min(frames, samples.count) {
                let sample = Float(samples[i]) / Float(Int32.max)
                sum += sample * sample
            }
        @unknown default:
            return 0
        }
        return normalized(rms: (sum / Float(frames)).squareRoot())
    }

    static func normalized(rms: Float) -> Float {
        let decibels = 20 * log10(max(rms, 1e-7))
        return min(1, max(0, (decibels + 50) / 50))
    }
}
