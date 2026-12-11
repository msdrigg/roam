@preconcurrency import AVFoundation
import Foundation

/// Siri push-to-talk over Companion, in the order the iOS remote uses
/// (TVRemoteCore and Rapport's RPSiriSession). The TV ignores `_siriStart`
/// unless the Siri button is held, and releasing it must come before `_siriStop`.
extension AppleTVClient {
    public func beginSiri() async throws {
        let connection = try await liveConnection()
        _ = try await connection.request("_hidC", ["_hBtS": 1, "_hidC": 10])
        _ = try await connection.request("_siriStart", [:])
    }

    /// One `_siA` event per packet: key 3 holds the packet, key 4 the linear
    /// gain, and key 5 its `{1: length, 2: offset}` description. The format
    /// allows several packets per event, but the TV only understands speech
    /// sent one packet at a time. Send packets as they are recorded.
    public func sendSiriAudio(_ packets: [Data], gain: Double = 1) async throws {
        let connection = try await liveConnection()
        for packet in packets {
            try connection.event("_siA", .dictionary([
                OPACKPair(3, .data(packet)),
                OPACKPair(4, .double(gain)),
                OPACKPair(5, .array([.dictionary([
                    OPACKPair(1, .int(Int64(packet.count))),
                    OPACKPair(2, 0),
                ])])),
            ]))
        }
    }

    public func endSiri() async throws {
        let connection = try await liveConnection()
        _ = try? await connection.request("_hidC", ["_hBtS": 2, "_hidC": 10])
        _ = try await connection.request("_siriStop", [:])
    }
}

/// Encodes microphone audio to the packets `sendSiriAudio` takes: Opus,
/// 16 kHz mono, 320 frames (20 ms) per packet. Not thread safe.
public final class SiriOpusEncoder {
    static let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    static let opusFormat: AVAudioFormat = {
        var description = AudioStreamBasicDescription(
            mSampleRate: 16000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 320, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)!
    }()

    private var resampler: AVAudioConverter?
    private let encoder: AVAudioConverter

    public init() throws {
        guard let encoder = AVAudioConverter(from: Self.pcmFormat, to: Self.opusFormat) else {
            throw AppleTVError.protocolError("Opus encoding is unavailable")
        }
        self.encoder = encoder
    }

    /// Whole packets ready to send. Audio short of a packet waits inside the
    /// converter for the next buffer.
    public func encode(_ buffer: AVAudioPCMBuffer) -> [Data] {
        guard buffer.frameLength > 0, let pcm = resample(Self.firstChannel(of: buffer)) else { return [] }
        return drain(input: pcm, endOfStream: false)
    }

    /// With voice processing on, a Mac microphone delivers three channels and
    /// only the first carries the cleaned-up voice. A converter downmix of all
    /// three is near silent.
    public static func firstChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard buffer.format.channelCount > 1, let source = buffer.floatChannelData,
              let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
              let target = output.floatChannelData
        else { return buffer }
        let stride = buffer.stride
        for frame in 0..<Int(buffer.frameLength) {
            target[0][frame] = source[0][frame * stride]
        }
        output.frameLength = buffer.frameLength
        return output
    }

    /// The last partial packet, padded by the encoder.
    public func flush() -> [Data] {
        drain(input: nil, endOfStream: true)
    }

    private func resample(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if resampler?.inputFormat != buffer.format {
            resampler = AVAudioConverter(from: buffer.format, to: Self.pcmFormat)
        }
        guard let resampler else { return nil }
        let ratio = Self.pcmFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: Self.pcmFormat, frameCapacity: capacity) else { return nil }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = buffer
        var error: NSError?
        resampler.convert(to: output, error: &error) { _, status in
            status.pointee = pending == nil ? .noDataNow : .haveData
            defer { pending = nil }
            return pending
        }
        return output.frameLength > 0 ? output : nil
    }

    private func drain(input: AVAudioPCMBuffer?, endOfStream: Bool) -> [Data] {
        nonisolated(unsafe) var pending = input
        var packets: [Data] = []
        while true {
            let output = AVAudioCompressedBuffer(
                format: Self.opusFormat, packetCapacity: 16,
                maximumPacketSize: max(encoder.maximumOutputPacketSize, 1500))
            var error: NSError?
            let status = encoder.convert(to: output, error: &error) { _, inputStatus in
                if let next = pending {
                    pending = nil
                    inputStatus.pointee = .haveData
                    return next
                }
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if let descriptions = output.packetDescriptions {
                for index in 0..<Int(output.packetCount) {
                    let description = descriptions[index]
                    packets.append(Data(
                        bytes: output.data.advanced(by: Int(description.mStartOffset)),
                        count: Int(description.mDataByteSize)))
                }
            }
            if status != .haveData || output.packetCount == 0 { break }
        }
        return packets
    }
}
