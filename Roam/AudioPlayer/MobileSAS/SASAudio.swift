@preconcurrency import AVFoundation
import Copus
import Foundation
import os

/// libopus at 48 kHz stereo, float output, no in-band FEC (LibSAS uses none).
final class SASOpusDecoder: SASFrameDecoder {
    private let decoder: OpaquePointer
    private var pcm = [Float](repeating: 0, count: SAS.frameSamples * SAS.channels)

    init?() {
        var error: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(SAS.sampleRate), Int32(SAS.channels), &error), error == 0 else {
            return nil
        }
        self.decoder = decoder
    }

    deinit {
        opus_decoder_destroy(decoder)
    }

    func decode(_ payload: [UInt8]) -> [Float]? {
        let n = payload.withUnsafeBufferPointer { input in
            pcm.withUnsafeMutableBufferPointer { output in
                opus_decode_float(decoder, input.baseAddress, Int32(input.count), output.baseAddress!, Int32(SAS.frameSamples), 0)
            }
        }
        return n == SAS.frameSamples ? pcm : nil
    }

    func conceal() -> [Float] {
        let n = pcm.withUnsafeMutableBufferPointer { output in
            opus_decode_float(decoder, nil, 0, output.baseAddress!, Int32(SAS.frameSamples), 0)
        }
        return n == SAS.frameSamples ? pcm : [Float](repeating: 0, count: pcm.count)
    }

    func reset() {
        opus_decoder_init(decoder, Int32(SAS.sampleRate), Int32(SAS.channels))
    }
}

/// A 20480-frame ring indexed by absolute 48 kHz output sample position
/// (LibSAS `EventDrivenAudioOutput`). The render side zero-fills anything
/// that has not been written.
final class SASOutputRing: SASOutputSink, @unchecked Sendable {
    static let capacity = 20480

    private struct State {
        var samples = [Float](repeating: 0, count: SASOutputRing.capacity * SAS.channels)
        var writtenEnd: Int64 = 0
        var renderPosition: Int64 = 0
        var lastRenderTicks: UInt64?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ticksPerSecond: Double = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    func write(_ interleaved: ArraySlice<Float>, at position: Int64) {
        let frames = interleaved.count / SAS.channels
        state.withLock { s in
            var src = interleaved.startIndex
            for i in 0 ..< frames {
                let slot = Int((position + Int64(i)) % Int64(Self.capacity)) * SAS.channels
                s.samples[slot] = interleaved[src]
                s.samples[slot + 1] = interleaved[src + 1]
                src += 2
            }
            s.writtenEnd = max(s.writtenEnd, position + Int64(frames))
        }
    }

    /// Pulls `frames` frames for the output device and advances the render position.
    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, ticks: UInt64) {
        state.withLockUnchecked { s in
            let start = s.renderPosition
            for i in 0 ..< frames {
                let p = start + Int64(i)
                if p < s.writtenEnd, p >= s.writtenEnd - Int64(Self.capacity) {
                    let slot = Int(p % Int64(Self.capacity)) * SAS.channels
                    left[i] = s.samples[slot]
                    right[i] = s.samples[slot + 1]
                } else {
                    left[i] = 0
                    right[i] = 0
                }
            }
            s.renderPosition = start + Int64(frames)
            s.lastRenderTicks = ticks
        }
    }

    /// Render position extrapolated to `ticks`, at most 1920 samples past the
    /// last callback. Nil until the output has rendered once.
    func renderPosition(atTicks ticks: UInt64) -> Int64? {
        let (position, last) = state.withLock { ($0.renderPosition, $0.lastRenderTicks) }
        guard let last else { return nil }
        let elapsed = ticks > last ? Double(ticks - last) / ticksPerSecond : 0
        return position + min(1920, Int64(elapsed * Double(SAS.sampleRate)))
    }

    func reset() {
        state.withLock { $0 = State() }
    }
}

protocol SASAudioOutputDevice: AnyObject, Sendable {
    var ring: SASOutputRing { get }
    /// Output path latency in seconds, played early through the algorithmic delay.
    var latency: TimeInterval { get }
    func start() throws
    func stop()
}

/// Pulls from the ring through an `AVAudioSourceNode` at 48 kHz; the engine
/// converts to whatever the device runs at.
final class SASEngineOutput: SASAudioOutputDevice, @unchecked Sendable {
    let ring = SASOutputRing()
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var configurationObserver: NSObjectProtocol?

    var latency: TimeInterval {
        #if os(macOS)
            engine.outputNode.presentationLatency
        #else
            AVAudioSession.sharedInstance().outputLatency + AVAudioSession.sharedInstance().ioBufferDuration
        #endif
    }

    func start() throws {
        // On watchOS WatchPrivateListening owns the session and its long-form
        // policy, which setting the category here would drop.
        #if !os(macOS) && !os(watchOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        #endif
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(SAS.sampleRate), channels: AVAudioChannelCount(SAS.channels))!
        let ring = ring
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
            else { return noErr }
            ring.render(left: left, right: right, frames: Int(frameCount), ticks: mach_absolute_time())
            return noErr
        }
        source = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            try? self?.engine.start()
        }
        try engine.start()
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        engine.stop()
        if let source {
            engine.detach(source)
        }
        source = nil
    }
}
