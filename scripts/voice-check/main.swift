// Speech checks for voice commands, built by scripts/voice-check.sh against
// the app's own recogniser, capture and interpreter sources.
//   files: synthesises phrases with `say`, recognises them, interprets them.
//   mic:   records from the microphone while `afplay` speaks a phrase.
@preconcurrency import AVFoundation
import Foundation

import os

enum Log {
    static let voice = Logger(subsystem: "voice-check", category: "Voice")
}

let apps: [VoiceApp] = [
    ("683311", "Live TV Guide"), ("12", "Netflix"), ("13", "Prime Video"), ("61322", "HBO Max"),
    ("2285", "Hulu"), ("291097", "Disney Plus"), ("151908", "The Roku Channel"), ("551012", "Apple TV"),
    ("837", "YouTube"), ("68669", "NBC"), ("773622", "Backdrops"), ("41468", "Tubi - Free Movies & TV"),
    ("22297", "Spotify Music"),
].map { VoiceApp(id: $0.0, name: $0.1) }

let phrases: [(String, String)] = [
    ("Open Netflix", "launch:12"), ("Launch Hulu", "launch:2285"), ("Go to YouTube", "launch:837"),
    ("Open Disney Plus", "launch:291097"), ("Open HBO Max", "launch:61322"), ("Open Prime Video", "launch:13"),
    ("Open Tubi", "launch:41468"), ("Open the Roku Channel", "launch:151908"), ("Open Spotify", "launch:22297"),
    ("Search for Star Trek", "search:star trek"), ("Find comedies", "search:comedies"),
    ("Look up Breaking Bad", "search:breaking bad"), ("Show me cooking shows", "search:cooking shows"),
    ("The Office", "search:the office"), ("Stranger Things", "search:stranger things"),
    ("Pause", "transport:pause"), ("Play", "transport:play"), ("Resume", "transport:resume"),
    ("Rewind", "transport:rewind"), ("Fast forward", "transport:fastForward"), ("Next episode", "transport:next"),
    ("Instant replay", "transport:replay"), ("Start over", "transport:startOver"),
    ("Go home", "key:Home"), ("Go back", "key:Back"), ("Mute", "key:VolumeMute"),
    ("Volume up", "key:VolumeUp"), ("Volume down", "key:VolumeDown"), ("Turn off the TV", "key:PowerOff"),
    ("Hey Roku, pause", "transport:pause"),
]
let voices = ["Samantha", "Daniel", "Karen", "Rishi"]

func describe(_ plan: VoiceActionPlan?) -> String {
    switch plan?.actions.first {
    case .search(let query): "search:\(query.lowercased())"
    case .launch(let app, _): "launch:\(app.id)"
    case .transport(let command): "transport:\(command.rawValue)"
    case .key(let button): "key:\(button.rawValue)"
    case .deviceIntent(let intent): "intent:\(intent.intent)"
    case nil: "none"
    }
}

func fold(_ text: String) -> String {
    VoiceUtterance.tokenize(text, locale: Locale(identifier: "en_US")).map(\.folded).joined(separator: " ")
}

func run(_ path: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
}

func interpret(_ text: String) -> VoiceActionPlan? {
    VoiceInterpreter.standard.interpret(text, apps: apps, locale: Locale(identifier: "en_US"))
}

func filesCheck(workDir: URL) async throws {
    let recognizer = try await SpeechRecognizer.prepare(
        locale: Locale(identifier: "en_US"), contextualStrings: apps.map(\.name))
    var exact = 0
    var planned = 0
    var total = 0
    var latencies: [Double] = []
    for voice in voices {
        for (index, (phrase, expected)) in phrases.enumerated() {
            let url = workDir.appendingPathComponent("\(voice)-\(index).wav")
            // Leading silence, as when the mic opens before the user speaks.
            let lead = ProcessInfo.processInfo.environment["VOICE_CHECK_LEAD_MS"] ?? "400"
            try run("/usr/bin/say", ["-v", voice, "-o", url.path, "--file-format=WAVE", "--data-format=LEI16@16000",
                                     "[[slnc \(lead)]] \(phrase)"])
            let start = Date()
            let text = try await recognizer.transcribe(fileURL: url)
            latencies.append(Date().timeIntervalSince(start))
            let got = describe(interpret(text))
            total += 1
            if fold(text) == fold(phrase) { exact += 1 }
            if got == expected { planned += 1 }
            let mark = got == expected ? "ok  " : "MISS"
            print("\(mark) [\(voice)] \"\(phrase)\" -> \"\(text)\" -> \(got)\(got == expected ? "" : " (want \(expected))")")
        }
    }
    let sorted = latencies.sorted()
    print("transcripts exact: \(exact)/\(total), commands right: \(planned)/\(total)")
    print(String(format: "recognition per file (file decode, not real time): median %.2fs, max %.2fs",
                 sorted[sorted.count / 2], sorted.last ?? 0))
}

final class Recorder: @unchecked Sendable {
    let lock = NSLock()
    var file: AVAudioFile?
    var peak: Float = 0
    var buffers = 0
}

func micCheck(workDir: URL, phrase: String) async throws {
    guard await VoiceMicrophonePermission.request() else {
        print("microphone permission denied for this process; grant it in System Settings > Privacy & Security > Microphone")
        exit(2)
    }
    let recognizer = try await SpeechRecognizer.prepare(
        locale: Locale(identifier: "en_US"), contextualStrings: apps.map(\.name))
    let spoken = workDir.appendingPathComponent("mic-phrase.aiff")
    try run("/usr/bin/say", ["-v", "Samantha", "-o", spoken.path, phrase])
    let recordingURL = workDir.appendingPathComponent("mic-recording.caf")
    let recorder = Recorder()
    let live = try await recognizer.start { partial in print("  partial: \(partial)") }
    let capture = VoiceAudioCapture()
    try await capture.start(
        privateListeningActive: false,
        onBuffer: { buffer in
            recorder.lock.withLock {
                if recorder.file == nil {
                    recorder.file = try? AVAudioFile(forWriting: recordingURL, settings: buffer.format.settings)
                }
                try? recorder.file?.write(from: buffer)
                recorder.buffers += 1
            }
            live.append(buffer)
        },
        onLevel: { level in recorder.lock.withLock { recorder.peak = max(recorder.peak, level) } }
    )
    try await Task.sleep(for: .milliseconds(600))
    try run("/usr/bin/afplay", [spoken.path])
    try await Task.sleep(for: .milliseconds(1200))
    capture.stop()
    let text = try await live.finish()
    let (buffers, peak) = recorder.lock.withLock { (recorder.buffers, recorder.peak) }
    recorder.lock.withLock { recorder.file = nil }
    print("captured \(buffers) buffers, peak level \(String(format: "%.2f", peak)), saved \(recordingURL.path)")
    print("heard: \"\(text)\" -> \(describe(interpret(text)))")
    let replay = try await recognizer.transcribe(fileURL: recordingURL)
    print("recording re-run through the file path: \"\(replay)\"")
}

let arguments = CommandLine.arguments
let workDir = URL(fileURLWithPath: arguments.count > 2 ? arguments[2] : NSTemporaryDirectory())
try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
switch arguments.count > 1 ? arguments[1] : "files" {
case "mic":
    try await micCheck(workDir: workDir, phrase: arguments.count > 3 ? arguments[3] : "Open Netflix")
default:
    try await filesCheck(workDir: workDir)
}
