#if os(macOS)
@preconcurrency import AVFoundation
import Foundation
import ImageIO
import os
import RokuSAS
import UniformTypeIdentifiers

/// Waits for Ctrl-C, SIGTERM, or `limit` seconds, whichever comes first.
@MainActor
enum CLIInterrupt {
    private static var sources: [DispatchSourceSignal] = []

    static func wait(limit: Double?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume()
                }
            }
            for sig in [SIGINT, SIGTERM] {
                signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                source.setEventHandler(handler: finish)
                source.resume()
                sources.append(source)
            }
            if let limit {
                DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: finish)
            }
        }
        for source in sources { source.cancel() }
        sources = []
        for sig in [SIGINT, SIGTERM] { signal(sig, SIG_DFL) }
    }
}

extension CLICommands {
    // MARK: Events

    static let defaultEvents = [
        "textedit-opened", "textedit-changed", "textedit-closed", "power-mode-changed", "volume-changed",
        "media-player-state-changed", "audio-setting-changed", "ecs-microphone-start", "ecs-microphone-stop",
    ]

    func watch(_ args: [String]) async throws -> CLIResult {
        var events = Self.defaultEvents
        var until: Set<String> = []
        var limit: Double?
        var count: Int?
        var index = 0
        func value() throws -> String {
            index += 1
            guard index < args.count else { throw CLIError.usage("\(args[index - 1]) needs a value") }
            return args[index]
        }
        while index < args.count {
            switch args[index] {
            case "--events": events = try value().split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            case "--until": until.formUnion(try value().split(separator: ",").map(String.init))
            case "--for": limit = try CLIRunner.duration(try value())
            case "--count", "-n":
                guard let parsed = Int(try value()), parsed > 0 else { throw CLIError.usage("--count needs a positive number") }
                count = parsed
            default: throw CLIError.usage("watch [--events a,b] [--until event] [--for 30s] [--count n]")
            }
            index += 1
        }
        let session = try await remote.requireSession(for: "Watching events")
        try await session.requestEventsNotify(events: events.map { "+" + $0 }.joined(separator: ","))

        let stream = remote.notifications
        let json = options.json
        let watcher = Task { @MainActor () -> (seen: Int, matched: String?) in
            var seen = 0
            for await notification in stream {
                let (name, fields) = Self.describe(notification)
                let time = Date.now.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true))
                if json {
                    let object: JSONValue = .object([
                        ("event", .string(name)), ("time", .string(time)),
                        ("fields", .object(fields.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })),
                    ])
                    CLIStream.out(object.rendered())
                } else {
                    let detail = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                    CLIStream.out("\(time) \(name)\(detail.isEmpty ? "" : " " + detail)")
                }
                seen += 1
                if until.contains(name) { return (seen, name) }
                if let count, seen >= count { return (seen, nil) }
            }
            return (seen, nil)
        }
        let stopper = Task { @MainActor in
            await CLIInterrupt.wait(limit: limit)
            watcher.cancel()
        }
        let (seen, matched) = await watcher.value
        stopper.cancel()
        if !until.isEmpty && matched == nil {
            throw CLIError(message: "Stopped after \(seen) events without seeing \(until.sorted().joined(separator: " or "))")
        }
        // Events were already printed one per line, so the summary is only for --json batches.
        return CLIResult(text: "", json: ["events": .int(seen), "matched": .opt(matched)], printed: true)
    }

    private static func describe(_ notification: ECPNotification) -> (String, [String: String]) {
        switch notification {
        case .texteditOpened(let state), .texteditChanged(let state):
            var fields = ["texteditId": state.texteditId]
            fields["text"] = state.text
            fields["textEditType"] = state.textEditType
            fields["masked"] = state.masked
            return (notification.notifyName, fields)
        case .texteditClosed:
            return (notification.notifyName, [:])
        case .other(let type, let fields):
            return (type, fields)
        }
    }

    // MARK: Links and icons

    func open(_ args: [String]) async throws -> CLIResult {
        guard let link = args.first, link.contains("://") else {
            return try await launch(args)
        }
        guard let (appId, params) = parsePastedUrl(link) else {
            throw CLIError(message: "Roam does not recognise \(link) as a link to a show or video it can open on a Roku")
        }
        try await remote.launch(appId, params: params)
        let name = (try? await installedApps().first { $0.id == appId }?.name) ?? appId
        return .done("Opened \(link) in \(name)", [
            "url": .string(link), "id": .string(appId), "name": .string(name),
            "params": .object(params.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) }),
        ])
    }

    func icon(_ args: [String]) async throws -> CLIResult {
        let raw = args.contains("--raw")
        let query = args.filter { $0 != "--raw" }.joined(separator: " ")
        guard !query.isEmpty else { throw CLIError.usage("icon <app name or id> [--raw] > icon.png") }
        let app = try await resolveApp(query)
        let reply = try await remote.request("query-icon", ["channel-id": app.id])
        guard !reply.body.isEmpty else { throw CLIError(message: "\(name) sent no icon for \(app.name)") }
        var body = reply.body
        var type = reply.contentType ?? "application/octet-stream"
        if !raw, !type.contains("png"), let png = Self.png(from: body) {
            body = png
            type = "image/png"
        }
        if options.json {
            return .done("", [
                "id": .string(app.id), "name": .string(app.name), "content_type": .string(type),
                "bytes": .int(body.count), "data_base64": .string(body.base64EncodedString()),
            ])
        }
        guard !CLIStream.stdoutIsTerminal else {
            throw CLIError.usage("The icon is binary. Redirect it: roam icon \(query) > icon.png")
        }
        CLIStream.write(body)
        return CLIResult(text: "", json: [:], printed: true)
    }

    /// Roku serves most icons as WebP, which plenty of tools still cannot open.
    private static func png(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: Headphones mode

    func headphones(_ args: [String]) async throws -> CLIResult {
        var format: CLIAudioFormat?
        var play = false
        var limit: Double?
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--out", "-o":
                index += 1
                guard index < args.count, let parsed = CLIAudioFormat(rawValue: args[index]) else {
                    throw CLIError.usage("--out takes wav, s16le or f32le")
                }
                format = parsed
            case "--play": play = true
            case "--for":
                index += 1
                limit = try CLIRunner.duration(index < args.count ? args[index] : nil)
            default:
                throw CLIError.usage("headphones [--out wav|s16le|f32le [--play]] [--for 30s]")
            }
            index += 1
        }
        if format != nil && CLIStream.stdoutIsTerminal {
            throw CLIError.usage("--out writes audio to stdout. Redirect it, e.g. roam headphones --out wav > tv.wav")
        }
        let session = try await remote.requireSession(for: "Headphones mode")
        let target = remote.target

        let stream: Task<Void, Error>
        if let format {
            let output = CLIAudioOutput(format: format, play: play)
            stream = Task { try await listenMobileSAS(ecpSession: session, output: output, followsHeadphones: false) }
        } else {
            stream = Task { try await listenContinually(ecpSession: session, location: target.location, rtcpPort: target.rtcpPort) }
        }
        if !options.json {
            CLIStream.err("roam: \(format == nil ? "playing" : "streaming") \(name) audio, the TV speakers are muted. Ctrl-C to stop.")
        }
        let started = ContinuousClock.now
        let watcher = Task { @MainActor in
            await CLIInterrupt.wait(limit: limit)
            stream.cancel()
        }
        let result = await stream.result
        watcher.cancel()
        let seconds = Double((ContinuousClock.now - started).components.seconds)
        if case .failure(let error) = result, !(error is CancellationError) {
            throw CLIError(message: "Headphones mode ended: \(error.localizedDescription)")
        }
        let summary: JSONValue = ["seconds": .double(seconds), "output": .string(format?.rawValue ?? "speakers")]
        return CLIResult(text: "", json: summary, printed: format != nil)
    }
}

enum CLIAudioFormat: String {
    case wav
    case s16le
    case f32le
}

/// A mobile SAS output that writes the stream to stdout, clocked by the Mac's speakers when it
/// also plays, and by a timer otherwise.
final class CLIAudioOutput: SASAudioOutputDevice, @unchecked Sendable {
    let ring = SASOutputRing()
    private let format: CLIAudioFormat
    private let play: Bool
    private let queue = DispatchQueue(label: "roam-cli-audio", qos: .userInteractive)
    private let pending = OSAllocatedUnfairLock(initialState: [Float]())
    private var engine: AVAudioEngine?
    private var timer: DispatchSourceTimer?
    private var startTicks: UInt64 = 0
    private var renderedFrames = 0
    private var bytesWritten: UInt32 = 0

    init(format: CLIAudioFormat, play: Bool) {
        self.format = format
        self.play = play
    }

    var latency: TimeInterval {
        engine?.outputNode.presentationLatency ?? 0.02
    }

    func start() throws {
        if format == .wav { CLIStream.write(Self.wavHeader(dataBytes: UInt32.max - 36)) }
        if play {
            let engine = AVAudioEngine()
            let audioFormat = AVAudioFormat(standardFormatWithSampleRate: Double(SAS.sampleRate), channels: AVAudioChannelCount(SAS.channels))!
            let ring = ring
            let pending = pending
            let node = AVAudioSourceNode(format: audioFormat) { _, _, frameCount, bufferList in
                let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
                guard buffers.count >= 2,
                      let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                      let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                else { return noErr }
                let frames = Int(frameCount)
                ring.render(left: left, right: right, frames: frames, ticks: mach_absolute_time())
                pending.withLockUnchecked { samples in
                    if samples.count > SAS.sampleRate * SAS.channels { samples.removeAll(keepingCapacity: true) }
                    for i in 0..<frames {
                        samples.append(left[i])
                        samples.append(right[i])
                    }
                }
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: audioFormat)
            try engine.start()
            self.engine = engine
        }
        startTicks = mach_absolute_time()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        engine?.stop()
        engine = nil
        queue.sync { self.drain() }
        if format == .wav { CLIStream.patchWavSizes(dataBytes: bytesWritten) }
    }

    private func tick() {
        if play {
            drain()
            return
        }
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        let elapsed = Double(mach_absolute_time() - startTicks) * Double(info.numer) / Double(info.denom) / 1e9
        var due = Int(elapsed * Double(SAS.sampleRate)) - renderedFrames
        var left = [Float](repeating: 0, count: 4096)
        var right = [Float](repeating: 0, count: 4096)
        while due > 0 {
            let frames = min(due, 4096)
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    ring.render(left: l.baseAddress!, right: r.baseAddress!, frames: frames, ticks: mach_absolute_time())
                }
            }
            var interleaved = [Float](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                interleaved[2 * i] = left[i]
                interleaved[2 * i + 1] = right[i]
            }
            emit(interleaved)
            renderedFrames += frames
            due -= frames
        }
    }

    private func drain() {
        let samples = pending.withLock { samples -> [Float] in
            defer { samples.removeAll(keepingCapacity: true) }
            return samples
        }
        if !samples.isEmpty { emit(samples) }
    }

    private func emit(_ samples: [Float]) {
        var data: Data
        switch format {
        case .f32le:
            data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        case .s16le, .wav:
            let ints = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)).littleEndian }
            data = ints.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        bytesWritten &+= UInt32(truncatingIfNeeded: data.count)
        CLIStream.write(data)
    }

    static func wavHeader(dataBytes: UInt32) -> Data {
        var header = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) } }
        let channels = UInt16(SAS.channels)
        let rate = UInt32(SAS.sampleRate)
        header.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) &+ dataBytes)
        header.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(channels)
        append(rate)
        append(rate * UInt32(channels) * 2)
        append(channels * 2)
        append(UInt16(16))
        header.append(contentsOf: Array("data".utf8))
        append(dataBytes)
        return header
    }
}
#endif
