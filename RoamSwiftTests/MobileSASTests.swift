@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import Roam

// The protocol, FEC, playout and capture-replay tests live in swift-roku-sas.

/// Runs only with `TEST_RUNNER_SAS_LIVE_TV=<tv ip>` in xcodebuild's environment:
/// streams from a real TV through the app's own ECP client and checks teardown.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAS_LIVE_TV"] != nil), .serialized)
struct MobileSASLiveTests {
    private func destinations(_ client: ECPWebsocketClient) async throws -> String {
        let result = try await client.sendCommand(.queryDeviceCapabilities(Roam.QueryAudioDevice(requestId: "")))
        guard case let .base(response) = result, let data = response.contentData else { return "" }
        return try XMLStreamDecoder().decode(AudioDevice.self, from: data).globalInfo.destinationList ?? ""
    }

    @Test func streamsThenRestoresTheTVSpeakers() async throws {
        let tv = try #require(ProcessInfo.processInfo.environment["SAS_LIVE_TV"])
        let location = "http://\(tv):8060/"
        let client = ECPWebsocketClient(location: URL(string: location)!)
        await client.start()
        #expect(await client.supportsMobileSAS())
        let task = Task { try await listenContinually(ecpSession: client, location: location, rtcpPort: nil) }
        try await Task.sleep(for: .seconds(6))
        let during = try await destinations(client)
        task.cancel()
        let result = await task.result
        try await Task.sleep(for: .milliseconds(500))
        let after = try await destinations(client)
        await client.shutdown()
        #expect(during == "mobile-sas")
        #expect(!after.contains("mobile-sas"), "after: \(after)")
        if case let .failure(error) = result {
            #expect(error is CancellationError, "\(error)")
        }
    }
}

struct RoamOpusDecoderTests {
    private func encodeTone(frames: AVAudioFrameCount, count: Int, bitRate: Int = 128_000) throws -> [Data] {
        let pcmFormat = AVAudioFormat.roamOpusPCM(sampleRate: 48000, channels: 2)
        var desc = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: frames,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        let opusFormat = try #require(AVAudioFormat(streamDescription: &desc))
        let encoder = try #require(AVAudioConverter(from: pcmFormat, to: opusFormat))
        encoder.bitRate = bitRate
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: frames))
        pcm.frameLength = frames

        var packets: [Data] = []
        for idx in 0 ..< count {
            let ptr = try #require(pcm.floatChannelData)[0]
            for i in 0 ..< Int(frames) {
                let sample = Float(sin(2 * .pi * 440 * Double(idx * Int(frames) + i) / 48000.0) * 0.5)
                ptr[i * 2] = sample
                ptr[i * 2 + 1] = sample
            }
            let out = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 1, maximumPacketSize: 1500)
            nonisolated(unsafe) var provided = false
            var error: NSError?
            _ = encoder.convert(to: out, error: &error) { _, status in
                if !provided {
                    provided = true
                    status.pointee = .haveData
                    return pcm
                }
                status.pointee = .noDataNow
                return nil
            }
            #expect(error == nil)
            #expect(out.packetCount == 1 && out.byteLength > 0)
            packets.append(Data(bytes: out.data, count: Int(out.byteLength)))
        }
        return packets
    }

    @Test func packetSampleCountMatchesRFC6716() {
        // CELT FB 10 ms stereo 1 frame (TOC 0xF4, config 30, code 0)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xF4]), sampleRate: 48000) == 480)
        // CELT FB 20 ms stereo 1 frame (TOC 0xFC, config 31, code 0)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xFC]), sampleRate: 48000) == 960)
        // CELT FB 2.5 ms, 1 frame (config 28 -> 0xE0)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xE0]), sampleRate: 48000) == 120)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xE0]), sampleRate: 16000) == 40)
        // SILK NB 60 ms, 2 frames (config 3 -> 0x18, code 1 -> 0x19) -> 120 ms max
        #expect(RoamOpusDecoder.packetSampleCount(Data([0x19]), sampleRate: 48000) == 5760)
        // Code 3 with 3 frames of 20 ms (60 ms)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xFF, 0x03]), sampleRate: 48000) == 2880)
        // Code 3 exceeding 120 ms (7 * 20 ms = 140 ms) is rejected
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xFF, 0x07]), sampleRate: 48000) == nil)
        // Empty or truncated code-3 packet is rejected
        #expect(RoamOpusDecoder.packetSampleCount(Data(), sampleRate: 48000) == nil)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xFF]), sampleRate: 48000) == nil)
        #expect(RoamOpusDecoder.packetSampleCount(Data([0xFF, 0x00]), sampleRate: 48000) == nil)
    }

    @Test func decodes10msAnd20msWithPLCAndReset() throws {
        let format = AVAudioFormat.roamOpusPCM(sampleRate: 48000, channels: 2)
        let decoder = try RoamOpusDecoder(format: format, defaultFramesPerPacket: 480)

        func peak(_ buffer: AVAudioPCMBuffer) -> Float {
            guard let ptr = buffer.floatChannelData?[0] else { return 0 }
            let count = Int(buffer.frameLength) * Int(buffer.format.channelCount)
            var maxVal: Float = 0
            for i in 0 ..< count {
                maxVal = max(maxVal, abs(ptr[i]))
            }
            return maxVal
        }

        // Initial buffer-fill PLC before any real packet is silent and exact length
        let prePLC = try decoder.decode_loss_concealment(sampleCount: 480)
        #expect(prePLC.frameLength == 480)
        #expect(peak(prePLC) == 0)

        // Decode 10 ms packets
        let packets10ms = try encodeTone(frames: 480, count: 4)
        for pkt in packets10ms {
            let pcm = try decoder.decode(pkt)
            #expect(pcm.frameLength == 480)
            #expect(peak(pcm) > 0.2)
        }

        // PLC after real audio produces non-zero continuation
        let plc10 = try decoder.decode_loss_concealment(sampleCount: 480)
        #expect(plc10.frameLength == 480)
        #expect(peak(plc10) > 0.1)

        // Switching to 20 ms packets rebuilds cleanly
        let packets20ms = try encodeTone(frames: 960, count: 3)
        for pkt in packets20ms {
            let pcm = try decoder.decode(pkt)
            #expect(pcm.frameLength == 960)
            #expect(peak(pcm) > 0.2)
        }

        let plc20 = try decoder.decode_loss_concealment(sampleCount: 960)
        #expect(plc20.frameLength == 960)
        #expect(peak(plc20) > 0.1)

        // Reset clears decoder state
        try decoder.reset()
        let postReset = try decoder.decode_loss_concealment(sampleCount: 960)
        #expect(postReset.frameLength == 960)
        #expect(peak(postReset) == 0)
    }
}

struct RtpPacketTests {
    @Test func parsesBasicHeaderAndRollingSequenceWrap() throws {
        // V=2, P=0, X=0, CC=0, M=1, PT=97, seq=65535, ts=0x01020304, ssrc=0x11223344
        let raw = Data([
            0x80, 0xE1, 0xFF, 0xFF,
            0x01, 0x02, 0x03, 0x04,
            0x11, 0x22, 0x33, 0x44,
            0xAA, 0xBB, 0xCC,
        ])
        var packet = try RtpPacket(data: raw)
        #expect(packet.marker)
        #expect(packet.payloadType == 97)
        #expect(packet.validOpus)
        #expect(packet.unwrappedSequenceNumber == 65535)
        #expect(packet.timestamp == 0x0102_0304)
        #expect(packet.ssrc == 0x1122_3344)
        #expect(packet.csrcs.isEmpty)
        #expect(packet.headerExtension == nil)
        #expect(packet.payload == Data([0xAA, 0xBB, 0xCC]))

        // Wrap from 65535 to 0 -> 65536 (not 65535)
        let rls1 = packet.updateWithRollingSequenceNumber(nil)
        #expect(rls1 == 65535)
        let wrappedRaw = Data([
            0x80, 0x61, 0x00, 0x00,
            0x00, 0x00, 0x01, 0xE0,
            0x00, 0x00, 0x00, 0x00,
            0xDD,
        ])
        var wrapped = try RtpPacket(data: wrappedRaw)
        let rls2 = wrapped.updateWithRollingSequenceNumber(rls1)
        #expect(rls2 == 65536)
        #expect(wrapped.sequenceNumber == 65536)
    }

    @Test func parsesCSRCsExtensionPaddingAndSlicedData() throws {
        // V=2, P=1, X=1, CC=2 -> 0b10_1_1_0010 = 0xB2; M=0, PT=97 -> 0x61
        var bytes: [UInt8] = [
            0xFF, 0xFF, // prefix bytes to exercise non-zero Data slice startIndex
            0xB2, 0x61, 0x00, 0x05,
            0x00, 0x00, 0x03, 0xC0,
            0x00, 0x00, 0x00, 0x00,
            // CSRC 0 and CSRC 1 (each 4 bytes)
            0xDE, 0xAD, 0xBE, 0xEF,
            0xCA, 0xFE, 0xBA, 0xBE,
            // Extension: profile 0xBEDE, length = 1 word (4 bytes)
            0xBE, 0xDE, 0x00, 0x01,
            0x10, 0x20, 0x30, 0x40,
            // Payload (2 bytes) + 3 bytes of padding (last byte == 3)
            0xF4, 0x99, 0x00, 0x00, 0x03,
        ]
        let sliced = Data(bytes)[2...]
        let packet = try RtpPacket(data: sliced)
        #expect(packet.csrcs == [0xDEAD_BEEF, 0xCAFE_BABE])
        #expect(packet.headerExtension == RtpHeaderExtension(profileID: 0xBEDE, data: Data([0x10, 0x20, 0x30, 0x40])))
        #expect(packet.payload == Data([0xF4, 0x99]))

        // Corrupt padding count (0 with P=1) is rejected
        bytes[bytes.count - 1] = 0
        #expect(throws: RtpParseError.invalidPadding(padding: 0, available: 5)) {
            _ = try RtpPacket(data: Data(bytes)[2...])
        }
    }

    @Test func rejectsMalformedPackets() {
        #expect(throws: RtpParseError.truncatedHeader(actual: 4, expected: 12)) {
            _ = try RtpPacket(data: Data([0x80, 0x61, 0x00, 0x01]))
        }
        // Version 1 instead of 2
        #expect(throws: RtpParseError.unsupportedVersion(1)) {
            _ = try RtpPacket(data: Data([0x40, 0x61, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        }
        // Truncated extension body (declares 2 words = 8 bytes, provides 2)
        #expect(throws: RtpParseError.truncatedExtension(actual: 6, expected: 12)) {
            _ = try RtpPacket(data: Data([0x90, 0x61, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xBE, 0xDE, 0x00, 0x02, 0x01, 0x02]))
        }
    }
}

private extension OpusDecoderWithJitterBuffer {
    var bufferedPacketCount: Int { jitterBuffer.heap.count }
}

struct RTPPlaybackTests {
    private func packet(_ sequence: UInt16) throws -> RtpPacket {
        try RtpPacket(data: Data([
            0x80, 0x61, UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence),
            0, 0, 0, 0, 0, 0, 0, 0,
            0xF4, 0xFF, 0xFE, // 10 ms Opus silence
        ]))
    }

    private func renderTime(_ packet: RtpPacket, tick: Int64) -> AVAudioTime {
        AVAudioTime(
            hostTime: packet.receivedAt + secondsToMachTime(Double(tick) / 100),
            sampleTime: tick * 480, atRate: 48000
        )
    }

    @Test func stalledPlaybackKeepsOnlyRecentPackets() async throws {
        let decoder = try OpusDecoderWithJitterBuffer(audioBuffer: 0.4)
        for sequence in 1 ... 10_000 {
            await decoder.addPacket(packet: try packet(UInt16(sequence)))
        }
        #expect(await decoder.bufferedPacketCount <= 100)
        #expect(await decoder.rollingSequenceNumber == 10_000)
    }

    @Test func frozenRenderClockLimitsSchedulingLead() async throws {
        let decoder = try OpusDecoderWithJitterBuffer(audioBuffer: 0.4)
        let first = try packet(500)
        await decoder.addPacket(packet: first)
        #expect(await decoder.syncAudio(time: renderTime(first, tick: 0), additionalAudioDelay: 0.2))
        var scheduled = 0
        for _ in 0 ..< 1000 where await decoder.nextPacket(atTime: renderTime(first, tick: 0)) != nil {
            scheduled += 1
        }
        #expect(scheduled == 30)
        let resumed = await decoder.nextPacket(atTime: renderTime(first, tick: 1))
        #expect(resumed != nil)
    }

    @Test func playerBoundsOutstandingBuffersAndReusesCapacity() async throws {
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        try engine.start()
        defer {
            node.stop()
            engine.stop()
        }
        node.play()
        let queue = AudioBufferQueue()
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        for tick in 0 ..< 100 {
            try queue.schedule(buffer, at: AVAudioTime(sampleTime: Int64(tick) * 480, atRate: 48000), on: node)
        }
        let nextTime = AVAudioTime(sampleTime: 48000, atRate: 48000)
        do {
            try queue.schedule(buffer, at: nextTime, on: node)
            Issue.record("The undrained player accepted more than one second of audio")
        } catch HeadphonesModeError.audioStreamingTimeout {}

        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        for _ in 0 ..< 10 {
            #expect(try engine.renderOffline(480, to: output) == .success)
        }
        // AVAudioPlayerNode delivers consumption callbacks on a separate queue.
        for _ in 0 ..< 100 {
            do {
                try queue.schedule(buffer, at: nextTime, on: node)
                return
            } catch HeadphonesModeError.audioStreamingTimeout {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        Issue.record("Rendered audio did not free any queue capacity")
    }

    @Test func longGapStopsConcealmentAndFreshAudioResumes() async throws {
        let decoder = try OpusDecoderWithJitterBuffer(audioBuffer: 0.4)
        let first = try packet(500)
        await decoder.addPacket(packet: first)
        #expect(await decoder.syncAudio(time: renderTime(first, tick: 0), additionalAudioDelay: 0.2))
        for tick in 0 ..< 200 {
            _ = await decoder.nextPacket(atTime: renderTime(first, tick: Int64(tick)))
        }
        #expect(await decoder.decodedRealPackets == 1)
        #expect(await decoder.concealedPackets > 0)
        let idle = await decoder.nextPacket(atTime: renderTime(first, tick: 200))
        #expect(idle == nil)

        let resumed = try packet(12)
        await decoder.addPacket(packet: resumed)
        for tick in 0 ..< 40 {
            _ = await decoder.nextPacket(atTime: renderTime(resumed, tick: Int64(tick)))
        }
        #expect(await decoder.decodedRealPackets == 2)
    }
}

struct AudioSyncCalibrationTests {
    @Test func lightFlashDetectorTriggersOnRisingEdgeAndRearms() {
        var detector = LightFlashDetector()
        // Establish dark baseline
        for i in 0 ..< 10 {
            let hit = detector.process(luma: 20.0, at: Double(i) * 0.016)
            #expect(!hit)
        }
        // Sharp flash triggers once, sustained brightness does not re-trigger
        let firstFlash = detector.process(luma: 140.0, at: 0.20)
        #expect(firstFlash)
        let sustained1 = detector.process(luma: 145.0, at: 0.216)
        #expect(!sustained1)
        let sustained2 = detector.process(luma: 140.0, at: 0.60)
        #expect(!sustained2)

        // Drop back to dark baseline to re-arm, then flash again after cooldown
        for i in 0 ..< 6 {
            let hit = detector.process(luma: 20.0, at: 0.65 + Double(i) * 0.016)
            #expect(!hit)
        }
        let secondFlash = detector.process(luma: 135.0, at: 0.80)
        #expect(secondFlash)
    }

    @Test func audioTransientDetectorTriggersAfterQuietAndRearms() {
        var detector = AudioTransientDetector()
        // Quiet frames establish noise floor and quiet duration
        for i in 0 ..< 12 {
            let hit = detector.process(rms: 0.002, at: Double(i) * 0.01)
            #expect(!hit)
        }
        // Loud beep triggers once; continued tone does not re-trigger
        let firstBeep = detector.process(rms: 0.25, at: 0.15)
        #expect(firstBeep)
        let sustained1 = detector.process(rms: 0.24, at: 0.16)
        #expect(!sustained1)
        let sustained2 = detector.process(rms: 0.24, at: 0.55)
        #expect(!sustained2)

        // Return to silence past minQuietSeconds and cooldown
        for i in 0 ..< 12 {
            let hit = detector.process(rms: 0.002, at: 0.60 + Double(i) * 0.01)
            #expect(!hit)
        }
        let secondBeep = detector.process(rms: 0.22, at: 0.75)
        #expect(secondBeep)
    }

    @Test func matcherPairsPositiveNegativeOffsetsAndTrimsOutliers() {
        var matcher = AudioSyncMatcher(targetSamples: 5, maxPairWindowSeconds: 0.6)

        // Stale flash outside window is discarded once audio arrives >0.6s later
        let staleFlash = matcher.recordFlash(at: 0.0)
        let staleAudio = matcher.recordAudio(at: 1.0)
        #expect(staleFlash == nil)
        #expect(staleAudio == nil)
        #expect(matcher.measurementsMs.isEmpty)

        // Pair 1..4: audio 80..90 ms after flash (positive offset)
        let f1 = matcher.recordFlash(at: 2.000)
        let a1 = matcher.recordAudio(at: 2.085)
        #expect(f1 == nil)
        #expect(a1 == 85)

        let f2 = matcher.recordFlash(at: 3.000)
        let a2 = matcher.recordAudio(at: 3.090)
        #expect(f2 == nil)
        #expect(a2 == 90)

        let f3 = matcher.recordFlash(at: 4.000)
        let a3 = matcher.recordAudio(at: 4.080)
        #expect(f3 == nil)
        #expect(a3 == 80)

        // Outlier (+320 ms) should be trimmed from median
        let f4 = matcher.recordFlash(at: 5.000)
        let a4 = matcher.recordAudio(at: 5.320)
        #expect(f4 == nil)
        #expect(a4 == 320)

        // Pair 5: completes matcher
        let f5 = matcher.recordFlash(at: 6.000)
        let a5 = matcher.recordAudio(at: 6.086)
        #expect(f5 == nil)
        #expect(a5 == 86)

        #expect(matcher.isComplete)
        #expect(matcher.medianOffsetMs == 86)

        // Negative offset (audio arrived 40 ms before flash)
        matcher.reset()
        let leadAudio = matcher.recordAudio(at: 10.000)
        let leadFlash = matcher.recordFlash(at: 10.040)
        #expect(leadAudio == nil)
        #expect(leadFlash == -40)
        #expect(matcher.medianOffsetMs == -40)
    }

    @Test func preferencesStoreClampAndClearPerDevice() {
        let suiteName = "AudioSyncCalibrationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(AudioSyncPreferences.offsetMs(for: "tv-1", defaults: defaults) == 0)

        AudioSyncPreferences.setOffsetMs(90, for: "tv-1", defaults: defaults)
        AudioSyncPreferences.setOffsetMs(-50, for: "tv-2", defaults: defaults)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-1", defaults: defaults) == 90)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-2", defaults: defaults) == -50)

        // Clamping beyond bounds
        AudioSyncPreferences.setOffsetMs(999, for: "tv-1", defaults: defaults)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-1", defaults: defaults) == AudioSyncPreferences.maxOffsetMs)

        AudioSyncPreferences.setOffsetMs(-999, for: "tv-1", defaults: defaults)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-1", defaults: defaults) == AudioSyncPreferences.minOffsetMs)

        // Reset to 0 clears entry while preserving other devices
        AudioSyncPreferences.setOffsetMs(0, for: "tv-1", defaults: defaults)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-1", defaults: defaults) == 0)
        #expect(AudioSyncPreferences.offsetMs(for: "tv-2", defaults: defaults) == -50)
    }
}
