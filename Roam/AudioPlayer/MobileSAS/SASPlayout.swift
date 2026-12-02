import Foundation

/// Decodes one 10 ms frame to 480 interleaved stereo float frames (960 floats).
protocol SASFrameDecoder: AnyObject {
    func decode(_ payload: [UInt8]) -> [Float]?
    /// Packet loss concealment for one frame.
    func conceal() -> [Float]
    func reset()
}

/// Where decoded audio goes, addressed by absolute output sample index.
protocol SASOutputSink: AnyObject {
    func write(_ interleaved: ArraySlice<Float>, at position: Int64)
}

/// Jitter ring, TV-driven playout and concealment (LibSAS `ReceiverStreamHandler`,
/// `AudioHandler` and the output state machine). The TV says which sender
/// timestamp belongs at each output sample: `ts = W + syncOffset + delay`.
final class SASPlayout {
    struct Entry {
        var audioNo: UInt32
        var timestamp: Int64
        var flags: UInt8
        var payload: [UInt8]?
    }

    struct Stats: Equatable {
        var framesInserted = 0
        var framesDecoded = 0
        var framesConcealed = 0
        var silentFrames = 0
        var latePackets = 0
        var staleStreamPackets = 0
        var streamResets = 0
        var playoutRestarts = 0
        var playoutStarts = 0
        var underruns = 0
        var concealedSamples = 0
        var droppedOverflow = 0
    }

    static let ringCapacity = 150
    static let fillTarget: Int64 = 960
    static let refillTarget: Int64 = 1344
    /// Matches the 0x4680-sample write ceiling LibSAS applies per pass.
    static let maxWritePerPass: Int64 = 18048
    /// LibSAS reports its resampler's filter delay of 16 samples in AudioTiming.
    static let resamplerBaseOffset: Int64 = -1600

    private let decoder: SASFrameDecoder
    private(set) var stats = Stats()

    private(set) var currentStreamId: UInt32?
    private var previousStreamId: UInt32?
    private var currentMode: Int?
    private var lastTimestamp: Int64 = -1
    private var lastAudioNo: UInt32 = 0
    private(set) var ring: [Entry] = []

    private(set) var syncOffset: Int64?
    private(set) var rate: Int16 = 0
    /// Samples to play early, for output and headset latency.
    var algorithmicDelay: Int64 = 0

    private(set) var isRunning = false
    private(set) var writeCursor: Int64 = 0
    private var target = SASPlayout.fillTarget
    /// Input samples consumed minus output samples written, from the TV's rate.
    private var driftSamples: Double = 0
    private var concealCount = 0
    private var decoderActive = false
    private var cachedFrame: (timestamp: Int64, pcm: [Float])?

    init(decoder: SASFrameDecoder) {
        self.decoder = decoder
    }

    /// Reported as AudioTiming field 0, in 1/100 sample.
    var resamplerOffset: Int64 {
        Self.resamplerBaseOffset - Int64((driftSamples * 100).rounded())
    }

    /// The next sender timestamp that will be written.
    var playTimestamp: Int64? {
        guard let syncOffset, isRunning else { return nil }
        return writeCursor + syncOffset + algorithmicDelay + Int64(driftSamples.rounded(.down))
    }

    /// Returns false if the packet was dropped or arrived after its playout time.
    @discardableResult
    func receive(audioNo: UInt32, header: SASAudioHeader, sync: SASSyncEntry?, payload: [UInt8]?) -> Bool {
        if let previousStreamId, header.streamId == previousStreamId, header.streamId != currentStreamId {
            stats.staleStreamPackets += 1
            return false
        }
        let backwards = header.timestamp < lastTimestamp && audioNo > lastAudioNo
        if header.streamId != currentStreamId || header.mode != currentMode || backwards {
            resetStream(streamId: header.streamId, mode: header.mode)
        }
        lastTimestamp = max(lastTimestamp, header.timestamp)
        lastAudioNo = max(lastAudioNo, audioNo)

        if let sync {
            if !sync.isValid {
                if syncOffset != nil {
                    syncOffset = nil
                    isRunning = false
                }
            } else if sync.offset != syncOffset {
                if syncOffset != nil {
                    stats.playoutRestarts += 1
                }
                syncOffset = sync.offset
                isRunning = false
            }
            rate = Int16(clamping: max(-10000, min(10000, Int(sync.rate))))
        }

        if let play = playTimestamp, header.timestamp + Int64(header.frameSamples) <= play {
            stats.latePackets += 1
            return false
        }

        var stored = payload
        if !header.hasAudio || header.isMultiPlane || header.isSilenceMarker || (payload?.isEmpty ?? true) {
            stored = nil
        }
        insert(Entry(audioNo: audioNo, timestamp: header.timestamp, flags: header.flags, payload: stored))
        return true
    }

    /// Writes audio ahead of `renderPosition`, the output's current sample index.
    func fill(renderPosition: Int64, into sink: SASOutputSink) {
        guard syncOffset != nil else { return }
        if !isRunning {
            isRunning = true
            stats.playoutStarts += 1
            writeCursor = renderPosition
            target = Self.fillTarget
            cachedFrame = nil
        } else {
            let buffered = writeCursor - renderPosition
            if buffered <= Int64(SAS.frameSamples) {
                stats.underruns += 1
                target = Self.refillTarget
                if buffered < 0 {
                    writeCursor = renderPosition
                }
            } else if buffered <= Self.fillTarget {
                target = Self.refillTarget
            } else {
                target = Self.fillTarget
            }
        }
        var written: Int64 = 0
        while writeCursor < renderPosition + target, written < Self.maxWritePerPass {
            let count = writeOne(into: sink)
            written += count
        }
    }

    private func writeOne(into sink: SASOutputSink) -> Int64 {
        guard let play = playTimestamp else { return Int64(SAS.frameSamples) }
        let frame = Int64(SAS.frameSamples)
        let count: Int64
        if let index = entryIndex(containing: play) {
            let entry = ring[index]
            let start = Int(play - entry.timestamp)
            let pcm = pcmFor(entry)
            count = frame - Int64(start)
            sink.write(pcm[(start * SAS.channels)...], at: writeCursor)
        } else {
            let next = ring.first { $0.timestamp > play }?.timestamp
            count = next.map { min(frame, $0 - play) } ?? frame
            let pcm = concealment()
            sink.write(pcm[0 ..< Int(count) * SAS.channels], at: writeCursor)
            stats.concealedSamples += Int(count)
        }
        writeCursor += count
        driftSamples += Double(count) * (1e7 / (1e7 + Double(rate)) - 1)
        return count
    }

    private func pcmFor(_ entry: Entry) -> [Float] {
        if let cachedFrame, cachedFrame.timestamp == entry.timestamp {
            return cachedFrame.pcm
        }
        let pcm: [Float]
        if let payload = entry.payload {
            if let decoded = decoder.decode(payload), decoded.count == SAS.frameSamples * SAS.channels {
                pcm = decoded
                stats.framesDecoded += 1
                concealCount = 0
                decoderActive = true
            } else {
                pcm = concealment()
            }
        } else if decoderActive {
            // A silence marker ends the talk spurt with one faded concealment frame.
            concealCount = 2
            pcm = concealment()
        } else {
            stats.silentFrames += 1
            pcm = Self.silence
        }
        cachedFrame = (entry.timestamp, pcm)
        return pcm
    }

    private static let silence = [Float](repeating: 0, count: SAS.frameSamples * SAS.channels)

    /// libopus PLC for two frames, a linear fade on the third, then silence.
    private func concealment() -> [Float] {
        guard decoderActive else { return Self.silence }
        concealCount += 1
        stats.framesConcealed += 1
        if concealCount <= 2 {
            return decoder.conceal()
        }
        var pcm = decoder.conceal()
        let n = SAS.frameSamples
        for i in 0 ..< n {
            let gain = 1 - Float(i + 1) / Float(n)
            pcm[2 * i] *= gain
            pcm[2 * i + 1] *= gain
        }
        decoder.reset()
        decoderActive = false
        return pcm
    }

    private func entryIndex(containing ts: Int64) -> Int? {
        var lo = 0
        var hi = ring.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ring[mid].timestamp <= ts { lo = mid + 1 } else { hi = mid }
        }
        let index = lo - 1
        guard index >= 0, ts < ring[index].timestamp + Int64(SAS.frameSamples) else { return nil }
        return index
    }

    private func insert(_ entry: Entry) {
        var index = ring.count
        while index > 0, ring[index - 1].timestamp > entry.timestamp {
            index -= 1
        }
        ring.insert(entry, at: index)
        stats.framesInserted += 1
        if ring.count > Self.ringCapacity {
            ring.removeFirst(ring.count - Self.ringCapacity)
            stats.droppedOverflow += 1
        }
        if let play = playTimestamp {
            ring.removeAll { $0.timestamp + Int64(SAS.frameSamples) <= play - Int64(SAS.frameSamples) }
        }
    }

    private func resetStream(streamId: UInt32, mode: Int) {
        if currentStreamId != nil {
            stats.streamResets += 1
        }
        if currentStreamId != streamId {
            previousStreamId = currentStreamId
        }
        currentStreamId = streamId
        currentMode = mode
        ring.removeAll()
        lastTimestamp = -1
        lastAudioNo = 0
        syncOffset = nil
        isRunning = false
        driftSamples = 0
        cachedFrame = nil
        concealCount = 0
        decoderActive = false
        decoder.reset()
    }
}
