@preconcurrency import AVFoundation

public enum OpusDecoderError: Error {
    case invalidFormat
    case invalidPacket
    case converterUnavailable
    case decodeFailed(Error?)
}

public extension AVAudioFormat {
    static func roamOpusPCM(
        sampleRate: Double = 48000,
        channels: AVAudioChannelCount = 2
    ) -> AVAudioFormat {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: channels != 1
        )!
    }

    var isValidOpusPCMFormat: Bool {
        let validRates: Set<Double> = [8000, 12000, 16000, 24000, 48000]
        guard validRates.contains(sampleRate), channelCount == 1 || channelCount == 2 else {
            return false
        }
        if channelCount != 1, !isInterleaved {
            return false
        }
        return commonFormat == .pcmFormatInt16 || commonFormat == .pcmFormatFloat32
    }
}

/// Opus decoder backed by AudioToolbox's `kAudioFormatOpus` codec.
public final class RoamOpusDecoder {
    let format: AVAudioFormat
    private var converter: AVAudioConverter
    private var opusFormat: AVAudioFormat
    private var framesPerPacket: Int
    private var compressedBuffer: AVAudioCompressedBuffer

    public init(format: AVAudioFormat, defaultFramesPerPacket: Int = 480) throws {
        guard format.isValidOpusPCMFormat, defaultFramesPerPacket > 0 else {
            throw OpusDecoderError.invalidFormat
        }
        self.format = format
        framesPerPacket = defaultFramesPerPacket

        let opusFormat = Self.makeOpusFormat(
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            framesPerPacket: defaultFramesPerPacket
        )
        guard let converter = AVAudioConverter(from: opusFormat, to: format) else {
            throw OpusDecoderError.converterUnavailable
        }
        self.opusFormat = opusFormat
        self.converter = converter
        compressedBuffer = AVAudioCompressedBuffer(
            format: opusFormat,
            packetCapacity: 1,
            maximumPacketSize: 1500
        )
        primeConverter()
    }

    public func reset() throws {
        converter.reset()
    }

    /// Parses the RFC 6716 TOC byte and frame count to compute total PCM frames
    /// at `sampleRate`, matching `opus_decoder_get_nb_samples`.
    public static func packetSampleCount(_ input: Data, sampleRate: Int) -> Int? {
        guard let toc = input.first else { return nil }
        let config = Int((toc >> 3) & 0x1F)
        let framesAt48k: Int
        if config < 12 {
            // SILK-only: 10, 20, 40, 60 ms
            switch config & 0x03 {
            case 0: framesAt48k = 480
            case 1: framesAt48k = 960
            case 2: framesAt48k = 1920
            default: framesAt48k = 2880
            }
        } else if config < 16 {
            // Hybrid: 10, 20 ms
            framesAt48k = (config & 0x01) == 0 ? 480 : 960
        } else {
            // CELT-only: 2.5, 5, 10, 20 ms
            switch config & 0x03 {
            case 0: framesAt48k = 120
            case 1: framesAt48k = 240
            case 2: framesAt48k = 480
            default: framesAt48k = 960
            }
        }

        let frameCount: Int
        switch toc & 0x03 {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        default:
            guard input.count >= 2 else { return nil }
            let count = Int(input[input.index(after: input.startIndex)] & 0x3F)
            guard count >= 1, count <= 48 else { return nil }
            frameCount = count
        }

        // RFC 6716 caps any single Opus packet at 120 ms (5760 samples at 48 kHz).
        let totalAt48k = frameCount * framesAt48k
        guard totalAt48k <= 5760 else { return nil }
        return totalAt48k * sampleRate / 48000
    }

    public func decode(_ input: Data) throws -> AVAudioPCMBuffer {
        guard !input.isEmpty,
              let sampleCount = Self.packetSampleCount(input, sampleRate: Int(format.sampleRate)),
              sampleCount > 0
        else {
            throw OpusDecoderError.invalidPacket
        }
        try ensureFramesPerPacket(sampleCount)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)) else {
            throw OpusDecoderError.invalidFormat
        }
        try decodeInto(output, payload: input)
        return output
    }

    public func decode_loss_concealment(sampleCount: Int64) throws -> AVAudioPCMBuffer {
        guard sampleCount > 0 else {
            throw OpusDecoderError.invalidFormat
        }
        let frames = Int(sampleCount)
        try ensureFramesPerPacket(frames)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw OpusDecoderError.invalidFormat
        }
        try decodeInto(output, payload: nil)
        return output
    }

    private func ensureFramesPerPacket(_ frames: Int) throws {
        guard frames != framesPerPacket else { return }
        let newOpusFormat = Self.makeOpusFormat(
            sampleRate: format.sampleRate,
            channels: format.channelCount,
            framesPerPacket: frames
        )
        guard let newConverter = AVAudioConverter(from: newOpusFormat, to: format) else {
            throw OpusDecoderError.converterUnavailable
        }
        opusFormat = newOpusFormat
        converter = newConverter
        framesPerPacket = frames
        compressedBuffer = AVAudioCompressedBuffer(
            format: newOpusFormat,
            packetCapacity: 1,
            maximumPacketSize: max(compressedBuffer.maximumPacketSize, 1500)
        )
        primeConverter()
    }

    private func primeConverter() {
        // Core Audio withholds Opus's 120-sample (2.5 ms) MDCT overlap on the
        // first decode call. Priming once with an empty PLC packet drains that
        // lead-in so the first real packet returns its full frame count.
        if let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(framesPerPacket)) {
            _ = try? decodeInto(scratch, payload: nil)
        }
    }

    private func decodeInto(_ output: AVAudioPCMBuffer, payload: Data?) throws {
        if let payload, payload.count > compressedBuffer.maximumPacketSize {
            compressedBuffer = AVAudioCompressedBuffer(
                format: opusFormat,
                packetCapacity: 1,
                maximumPacketSize: payload.count
            )
        }

        compressedBuffer.packetCount = 1
        if let payload {
            payload.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    compressedBuffer.data.copyMemory(from: base, byteCount: payload.count)
                }
            }
            compressedBuffer.byteLength = UInt32(payload.count)
            compressedBuffer.packetDescriptions?[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(payload.count)
            )
        } else {
            compressedBuffer.byteLength = 0
            compressedBuffer.packetDescriptions?[0] = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: 0
            )
        }

        output.frameLength = 0
        nonisolated(unsafe) var provided = false
        let input = compressedBuffer
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if !provided {
                provided = true
                status.pointee = .haveData
                return input
            }
            status.pointee = .noDataNow
            return nil
        }

        if let error {
            throw OpusDecoderError.decodeFailed(error)
        }
        guard output.frameLength > 0 else {
            throw OpusDecoderError.decodeFailed(nil)
        }
    }

    private static func makeOpusFormat(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        framesPerPacket: Int
    ) -> AVAudioFormat {
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        return AVAudioFormat(streamDescription: &description)!
    }
}
