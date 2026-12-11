import Foundation
import AudioToolbox
import AVFoundation
import RoamAppleTV

struct SavedPairing: Codable {
    var service: AppleTVService
    var credentials: AppleTVCredentials
}

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
    usage:
      atvctl scan [--duration <seconds>]
      atvctl pair <name-or-id> --out <file> [--client-name <name>]
      atvctl --creds <file> press <button> [tap|double|hold]
      atvctl --creds <file> swipe up|down|left|right
      atvctl --creds <file> text-get | text-set <s> | text-append <s> | text-clear
      atvctl --creds <file> apps
      atvctl --creds <file> launch <bundleID|url>
      atvctl --creds <file> power on|off|status
      atvctl --creds <file> watch
      atvctl --creds <file> request <identifier> [<json content>]
      atvctl --creds <file> event <identifier> [<json content>]
      atvctl --creds <file> listen [<event name>...]
      atvctl --creds <file> siri-speak <any audio file>
      atvctl --creds <file> siri <16 kHz mono opus .caf> [<_siriStart json>]

    buttons: \(AppleTVButton.allCases.map(\.rawValue).joined(separator: " "))
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func describe(_ error: Error) -> String {
    guard let e = error as? AppleTVError else { return "\(error)" }
    switch e {
    case .notImplemented: return "not implemented"
    case .connectionFailed(let m): return "connection failed: \(m)"
    case .wrongPIN: return "wrong PIN"
    case .pairingFailed(let m): return "pairing failed: \(m)"
    case .backOff(let seconds): return "Apple TV refused pairing: too many attempts" + (seconds.map { ", retry in \($0)s" } ?? "")
    case .busy: return "Apple TV is busy pairing with another device"
    case .notPaired: return "not paired (credentials rejected by the Apple TV)"
    case .timeout: return "timed out"
    case .protocolError(let m): return "protocol error: \(m)"
    }
}

var args = Array(CommandLine.arguments.dropFirst())

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

let credsPath = option("--creds")
let outPath = option("--out")
let clientName = option("--client-name") ?? "Roam (atvctl)"
let duration = option("--duration").flatMap(TimeInterval.init) ?? 4

guard let command = args.first else { fail(usage) }
let rest = Array(args.dropFirst())

@MainActor func find(_ query: String) async -> AppleTVService {
    let services = await AppleTVDiscovery.scan(duration: duration)
    let match = services.first { $0.id.caseInsensitiveCompare(query) == .orderedSame }
        ?? services.first { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    guard let match else {
        fail("No Apple TV named or with id \"\(query)\". Seen: \(services.map(\.name).joined(separator: ", "))")
    }
    return match
}

@MainActor func loadPairing() -> SavedPairing {
    guard let credsPath else { fail("This command needs --creds <file>\n\n" + usage) }
    do {
        return try JSONDecoder().decode(SavedPairing.self, from: Data(contentsOf: URL(fileURLWithPath: credsPath)))
    } catch {
        fail("Could not read \(credsPath): \(error)")
    }
}

@MainActor func run() async throws {
    switch command {
    case "scan":
        let services = await AppleTVDiscovery.scan(duration: duration)
        if services.isEmpty { print("No Apple TVs found") }
        for s in services {
            print("\(s.name)\tid=\(s.id)\t\(s.host):\(s.port)\t\(s.model ?? "?")")
        }

    case "pair":
        guard let query = rest.first, let outPath else { fail(usage) }
        let service = await find(query)
        print("Pairing with \(service.name) (\(service.host):\(service.port))")
        let pairing = AppleTVPairing(service: service, clientName: clientName)
        try await pairing.begin()
        print("Enter PIN: ", terminator: "")
        fflush(stdout)
        guard let pin = readLine(), !pin.isEmpty else {
            await pairing.cancel()
            fail("Cancelled")
        }
        let credentials = try await pairing.finish(pin: pin)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(SavedPairing(service: service, credentials: credentials))
            .write(to: URL(fileURLWithPath: outPath), options: .atomic)
        print("Paired. Credentials saved to \(outPath)")

    default:
        let saved = loadPairing()
        let client = AppleTVClient(service: saved.service, credentials: saved.credentials, clientName: clientName)
        try await client.connect()
        try await runConnected(client)
        await client.disconnect()
    }
}

@MainActor func runConnected(_ client: AppleTVClient) async throws {
    switch command {
    case "press":
        guard let name = rest.first, let button = AppleTVButton(rawValue: name) else { fail(usage) }
        let action: AppleTVPressAction = switch rest.dropFirst().first {
        case "double": .doubleTap
        case "hold": .hold
        default: .tap
        }
        try await client.press(button, action)
        print("ok")

    case "replay":
        // TEMP: replays captured _hidT swipes, [[ms, x, y, phase], ...] per swipe, 3 s apart.
        guard let path = rest.first,
              let swipes = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[[Double]]]
        else { fail(usage) }
        if let wait = ProcessInfo.processInfo.environment["ATV_WAIT"].flatMap(Double.init) {
            try await Task.sleep(for: .seconds(wait))
        }
        for (index, swipe) in swipes.enumerated() {
            if index > 0 { try await Task.sleep(for: .seconds(3)) }
            let start = ContinuousClock.now
            // ATV_NS_BASE: seconds to stamp the first event with, e.g. the captured device's clock.
            let base = ProcessInfo.processInfo.environment["ATV_NS_BASE"].flatMap(Double.init)
                ?? ProcessInfo.processInfo.systemUptime
            var report: [String] = []
            for event in swipe {
                // Five fields: [send ms, timestamp ms, x, y, phase]; four: [ms, x, y, phase].
                let event = event.count == 5 ? event : [event[0]] + event
                try await Task.sleep(until: start + .microseconds(Int(event[0] * 1000)), clock: .continuous)
                let phase: AppleTVTouchPhase = switch Int(event[4]) {
                case 1: .began
                case 4: .ended
                default: .moved
                }
                if ProcessInfo.processInfo.environment["ATV_TOUCH_ABS"] != nil {
                    try await client.touch(phase, x: event[2], y: event[3])
                } else {
                    try await client.touch(phase, x: event[2], y: event[3], uptime: base + event[1] / 1000)
                }
                let sent = (ContinuousClock.now - start) / .milliseconds(1)
                report.append(String(format: "target %6.1f sent %6.1f ts %6.1f  %4.0f,%4.0f ph%.0f",
                                     event[0], sent, event[1], event[2], event[3], event[4]))
            }
            print(report.joined(separator: "\n"))
            print("replayed \(index + 1)")
        }

    case "swipe":
        // TEMP: several directions run over one connection, 3 s apart.
        for (index, direction) in rest.enumerated() {
            if index > 0 { try await Task.sleep(for: .seconds(3)) }
            let (from, to): ((Double, Double), (Double, Double)) = switch direction {
            case "up": ((500, 800), (500, 200))
            case "down": ((500, 200), (500, 800))
            case "left": ((800, 500), (200, 500))
            case "right": ((200, 500), (800, 500))
            default: fail(usage)
            }
            try await client.swipe(fromX: from.0, fromY: from.1, toX: to.0, toY: to.1)
            print("ok \(direction)")
        }

    case "text-get":
        print(try await client.currentText().map { "\"\($0)\"" } ?? "(no text field focused)")
    case "text-set":
        try await client.setText(rest.joined(separator: " "))
        print("ok")
    case "text-append":
        try await client.appendText(rest.joined(separator: " "))
        print("ok")
    case "text-clear":
        try await client.clearText()
        print("ok")

    case "apps":
        for app in try await client.apps() { print("\(app.bundleID)\t\(app.name)") }

    case "launch":
        guard let target = rest.first else { fail(usage) }
        if target.contains(":"), let url = URL(string: target) {
            try await client.launch(url: url)
        } else {
            try await client.launch(bundleID: target)
        }
        print("ok")

    case "power":
        switch rest.first {
        case "on": try await client.powerOn(); print("ok")
        case "off": try await client.powerOff(); print("ok")
        case "status": print(try await client.isPoweredOn() ? "on" : "off")
        default: fail(usage)
        }

    case "request":
        guard let identifier = rest.first else { fail(usage) }
        print(try await client.rawRequest(identifier, contentJSON: rest.dropFirst().first ?? "{}", timeout: duration))

    case "event":
        guard let identifier = rest.first else { fail(usage) }
        try await client.rawEvent(identifier, contentJSON: rest.dropFirst().first ?? "{}")
        print("sent")

    case "siri":
        guard let path = rest.first else { fail(usage) }
        let packets = try readPackets(path)
        let events = Task {
            for await line in client.rawEvents { print("event \(line)") }
        }
        try await client.registerInterest(["_siriEndpoint", "SiriStopped", "_siriStop"])
        // Knobs for protocol experiments: SIRI_HID=1 wraps the session in HID 10
        // down/up, SIRI_HID_DELAY_MS waits after button down, SIRI_ORDER=phone
        // releases the button before _siriStop as TVRemoteCore does, SIRI_CHUNK
        // sets packets per _siA event (paced in real time), SIRI_STOP=0 skips
        // _siriStop and waits for the TV to end the session, SIRI_GAIN sets key 4.
        let env = ProcessInfo.processInfo.environment
        let holdButton = env["SIRI_HID"] == "1"
        let phoneOrder = env["SIRI_ORDER"] == "phone"
        let sendStop = env["SIRI_STOP"] != "0"
        let chunk = max(1, Int(env["SIRI_CHUNK"] ?? "") ?? 5)
        let gain = Double(env["SIRI_GAIN"] ?? "") ?? 1
        func button(_ state: Int) async throws {
            let json = #"{"_hBtS":\#(state),"_hidC":10}"#
            print("siri button \(state == 1 ? "down" : "up") -> " + (try await client.rawRequest("_hidC", contentJSON: json)))
        }
        if holdButton {
            try await button(1)
            try await Task.sleep(for: .milliseconds(Int(env["SIRI_HID_DELAY_MS"] ?? "") ?? 300))
        }
        print("_siriStart -> " + (try await client.rawRequest("_siriStart", contentJSON: rest.dropFirst().first ?? "{}")))
        let clock = ContinuousClock()
        let began = clock.now
        for start in stride(from: 0, to: packets.count, by: chunk) {
            try await client.sendSiriAudio(Array(packets[start..<min(start + chunk, packets.count)]), gain: gain)
            try await clock.sleep(until: began + .milliseconds(20 * (start + chunk)))
        }
        print("sent \(packets.count) packets")
        if holdButton && phoneOrder { try await button(2) }
        if sendStop { print("_siriStop -> " + (try await client.rawRequest("_siriStop"))) }
        if holdButton && !phoneOrder { try await button(2) }
        try await Task.sleep(for: .seconds(Int(env["SIRI_WAIT_S"] ?? "") ?? 8))
        if !sendStop { print("_siriStop -> " + (try await client.rawRequest("_siriStop"))) }
        events.cancel()

    case "siri-speak":
        // Reads any audio file and streams it through SiriOpusEncoder in real
        // time, as the app streams the microphone.
        guard let path = rest.first else { fail(usage) }
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let encoder = try SiriOpusEncoder()
        let slice = AVAudioFrameCount(file.processingFormat.sampleRate / 50)
        try await client.beginSiri()
        var sent = 0
        let started = ContinuousClock.now
        while let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: slice),
              (try? file.read(into: buffer, frameCount: slice)) != nil, buffer.frameLength > 0 {
            let packets = encoder.encode(buffer)
            if !packets.isEmpty { try await client.sendSiriAudio(packets) }
            sent += packets.count
            try await Task.sleep(until: started + .milliseconds(20 * sent), clock: .continuous)
        }
        let tail = encoder.flush()
        if !tail.isEmpty { try await client.sendSiriAudio(tail) }
        try await client.endSiri()
        print("sent \(sent + tail.count) packets")

    case "siri-mic":
        // Streams the microphone like the app: SIRI_VP=0 turns voice processing
        // off, SIRI_BOOST multiplies samples, and the 16 kHz audio sent is
        // saved to SIRI_WAV for inspection.
        let seconds = rest.first.flatMap(Double.init) ?? 4
        let env = ProcessInfo.processInfo.environment
        let boost = env["SIRI_BOOST"].flatMap(Float.init) ?? 1
        let engine = AVAudioEngine()
        try engine.inputNode.setVoiceProcessingEnabled(env["SIRI_VP"] != "0")
        let format = engine.inputNode.outputFormat(forBus: 0)
        print("mic format: \(format)")
        let encoder = try SiriOpusEncoder()
        let wav = try AVAudioFile(
            forWriting: URL(fileURLWithPath: env["SIRI_WAV"] ?? "siri-mic.wav"),
            settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1,
                       AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true])
        let (stream, sink) = AsyncStream.makeStream(of: [Data].self)
        let peak = PeakMeter()
        engine.inputNode.installTap(
            onBus: 0, bufferSize: 1024, format: format,
            block: micTap(encoder: encoder, wav: wav, boost: boost, peak: peak, sink: sink))
        try await client.beginSiri()
        try engine.start()
        print("SPEAK NOW for \(seconds)s")
        let sender = Task {
            var count = 0
            for await batch in stream {
                try? await client.sendSiriAudio(batch)
                count += batch.count
            }
            return count
        }
        try await Task.sleep(for: .seconds(seconds))
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        sink.yield(encoder.flush())
        sink.finish()
        let sent = await sender.value
        try await client.endSiri()
        print("sent \(sent) packets, peak \(peak.value), channel peaks \(peak.channels)")

    case "siri-hold":
        let seconds = rest.first.flatMap(Double.init) ?? 4
        let events = Task {
            for await line in client.rawEvents { print("event \(line)") }
        }
        print("down -> " + (try await client.rawRequest("_hidC", contentJSON: #"{"_hBtS":1,"_hidC":10}"#)))
        try await Task.sleep(for: .seconds(seconds))
        print("up -> " + (try await client.rawRequest("_hidC", contentJSON: #"{"_hBtS":2,"_hidC":10}"#)))
        try await Task.sleep(for: .seconds(3))
        events.cancel()

    case "listen":
        if !rest.isEmpty { try await client.registerInterest(rest) }
        print("Connected. Printing every event, Ctrl-C to stop.")
        for await line in client.rawEvents { print(line) }

    case "watch":
        print("Connected. Watching for events, Ctrl-C to stop.")
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for await state in client.stateUpdates { print("state: \(state)") }
            }
            group.addTask {
                for await text in client.textFocusUpdates {
                    print(text.map { "text field focused: \"\($0)\"" } ?? "text field unfocused")
                }
            }
            group.addTask {
                for await on in client.powerUpdates { print("power: \(on ? "on" : "off")") }
            }
        }

    default:
        fail(usage)
    }
}

func readPackets(_ path: String) throws -> [Data] {
    var file: AudioFileID?
    guard AudioFileOpenURL(URL(fileURLWithPath: path) as CFURL, .readPermission, 0, &file) == noErr, let file else {
        fail("Could not open \(path)")
    }
    defer { AudioFileClose(file) }
    var count: UInt64 = 0
    var size = UInt32(MemoryLayout<UInt64>.size)
    AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &count)
    var packets: [Data] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    for index in 0..<Int64(count) {
        var bytes = UInt32(buffer.count)
        var n: UInt32 = 1
        var description = AudioStreamPacketDescription()
        let status = AudioFileReadPacketData(file, false, &bytes, &description, index, &n, &buffer)
        guard status == noErr, n == 1 else { break }
        packets.append(Data(buffer[Int(description.mStartOffset)..<Int(description.mStartOffset) + Int(description.mDataByteSize)]))
    }
    return packets
}

do {
    try await run()
} catch {
    fail("Error: \(describe(error))")
}

final class PeakMeter: @unchecked Sendable {
    var value: Float = 0
    var channels: [Float] = []
}

/// Built outside the main actor: the tap runs on the audio thread.
nonisolated func micTap(
    encoder: SiriOpusEncoder, wav: AVAudioFile, boost: Float, peak: PeakMeter,
    sink: AsyncStream<[Data]>.Continuation
) -> AVAudioNodeTapBlock {
    nonisolated(unsafe) let encoder = encoder
    nonisolated(unsafe) let wav = wav
    return { buffer, _ in
        if let raw = buffer.floatChannelData {
            let count = Int(buffer.format.channelCount)
            if peak.channels.count != count { peak.channels = Array(repeating: 0, count: count) }
            for c in 0..<count {
                for i in 0..<Int(buffer.frameLength) { peak.channels[c] = max(peak.channels[c], abs(raw[c][i * buffer.stride])) }
            }
        }
        let mono = SiriOpusEncoder.firstChannel(of: buffer)
        if let samples = mono.floatChannelData {
            for i in 0..<Int(mono.frameLength) {
                samples[0][i] *= boost
                peak.value = max(peak.value, abs(samples[0][i]))
            }
        }
        try? wav.write(from: mono)
        let packets = encoder.encode(mono)
        if !packets.isEmpty { sink.yield(packets) }
    }
}
