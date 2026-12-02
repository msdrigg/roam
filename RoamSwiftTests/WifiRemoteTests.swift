@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import Roam

struct WifiRemoteProtocolTests {
    private let identity = WifiRemoteIdentity(mac: [0x02, 0x52, 0x4f, 0x41, 0x4d, 0x04])

    @Test func keyPacketMatchesTheCapturedBytes() {
        let packet = WifiRemotePacket(
            mac: identity.mac, kind: .key, sequence: 7, payload: WifiRemotePayload.key(WifiRemotePayload.searchKey))
        #expect(
            [UInt8](packet.encoded()) == [
                0x00, 0x16, 0x02, 0x52, 0x4f, 0x41, 0x4d, 0x04, 0x00, 0x04, 0x00, 0x00, 0x00, 0x07, 0, 0, 0, 0,
                0x00, 0x40, 0x00, 0x00,
            ])
    }

    @Test func decodesAMicrophoneStartFromTheTV() throws {
        let bytes: [UInt8] = [
            0x00, 0x16, 0, 0, 0, 0, 0, 0, 0x10, 0x06, 0x00, 0x00, 0x00, 0x09, 1, 0, 0, 0, 0x01, 0x01, 0x00, 0x00,
        ]
        let packet = try #require(WifiRemotePacket(decoding: Data(bytes)))
        #expect(packet.kind == .microphone)
        #expect(packet.sequence == 9)
        #expect(WifiRemotePayload.microphoneStarts(packet.payload))
        #expect(!WifiRemotePayload.microphoneStarts(Data([0, 0, 0, 0])))
    }

    @Test func rejectsShortAndOverlongLengths() {
        #expect(WifiRemotePacket(decoding: Data(repeating: 0, count: 17)) == nil)
        var claimsTooMuch = [UInt8](repeating: 0, count: 18)
        claimsTooMuch[1] = 40
        #expect(WifiRemotePacket(decoding: Data(claimsTooMuch)) == nil)
        var claimsTooLittle = [UInt8](repeating: 0, count: 18)
        claimsTooLittle[1] = 4
        #expect(WifiRemotePacket(decoding: Data(claimsTooLittle)) == nil)
    }

    @Test func decodingIgnoresBytesPastTheStatedLength() throws {
        var bytes = [UInt8](
            WifiRemotePacket(mac: identity.mac, kind: .ack, sequence: 3).encoded())
        bytes += [0xff, 0xff]
        let packet = try #require(WifiRemotePacket(decoding: Data(bytes).dropFirst(0)))
        #expect(packet.payload.isEmpty)
        #expect(packet.sequence == 3)
    }

    @Test func versionReportCarriesSerialMacAndTheVoiceBit() {
        let payload = [UInt8](WifiRemotePayload.version(identity))
        #expect(payload.count == 0x68)
        #expect(String(bytes: payload[0..<8], encoding: .utf8) == "rtn.4052")
        #expect(payload[8] == 0)
        #expect(String(bytes: payload[0x20..<0x30], encoding: .utf8) == "ROAM02524F414D04")
        let mac: [UInt8] = Array(payload[0x38..<0x3e])
        let features: [UInt8] = Array(payload[0x48..<0x4c])
        #expect(mac == identity.mac)
        #expect(features == [0, 0, 0, 4])
    }

    @Test func answersTheReportsTheTVAsksFor() {
        let now = Date(timeIntervalSince1970: 1)
        #expect(WifiRemotePayload.report(1, identity: identity, now: now)?.0 == .version)
        #expect(WifiRemotePayload.report(6, identity: identity, now: now)?.1 == Data([0, 2, 0, 0, 0x0c, 0x1c]))
        #expect(WifiRemotePayload.report(0x0c, identity: identity, now: now)?.1 == Data([0, 0, 0, 0, 0, 0, 0x03, 0xe8]))
        #expect(WifiRemotePayload.report(2, identity: identity, now: now) == nil)
    }

    @Test func identityIsMadeOnceAndIsLocallyAdministered() throws {
        let name = "wifi-remote-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = WifiRemoteIdentity.stored(in: defaults)
        #expect(first.mac.count == 6)
        #expect(first.mac[0] == 0x02)
        #expect(WifiRemoteIdentity.stored(in: defaults) == first)
        #expect(first.serial.utf8.count == 16)
    }

    @Test func aFailedTVIsRetriedOnlyAfterAWhile() {
        let availability = WifiRemoteAvailability()
        let failed = Date(timeIntervalSince1970: 1000)
        #expect(availability.shouldTry("10.0.0.2"))
        availability.record("10.0.0.2", works: false, now: failed)
        #expect(!availability.shouldTry("10.0.0.2", now: failed.addingTimeInterval(60)))
        #expect(availability.shouldTry("10.0.0.3", now: failed))
        #expect(availability.shouldTry("10.0.0.2", now: failed.addingTimeInterval(WifiRemoteAvailability.retryAfter)))
        availability.record("10.0.0.2", works: true)
        #expect(availability.hasWorked("10.0.0.2"))
        #expect(availability.shouldTry("10.0.0.2", now: failed.addingTimeInterval(1)))
    }

    @Test func linkRefusesAHostThatIsNotIPv4() {
        #expect(throws: WifiRemoteLink.LinkError.hostIsNotIPv4) {
            _ = try WifiRemoteLink(host: "roku.local", identity: identity)
        }
    }
}

struct VoicePCM16EncoderTests {
    private func buffer(sampleRate: Double, channels: AVAudioChannelCount, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(frames) {
                buffer.floatChannelData![channel][frame] = sin(Float(frame) * 2 * .pi * 440 / Float(sampleRate)) * 0.5
            }
        }
        return buffer
    }

    @Test func resamplesTo16kHzMonoIn20msFrames() throws {
        let encoder = VoicePCM16Encoder()
        var bytes = 0
        var loudest: Int16 = 0
        for _ in 0..<10 {
            for frame in encoder.encode(try buffer(sampleRate: 48000, channels: 2, frames: 4800)) {
                #expect(frame.count == VoicePCM16Encoder.frameBytes)
                bytes += frame.count
                frame.withUnsafeBytes { loudest = max(loudest, $0.bindMemory(to: Int16.self).max() ?? 0) }
            }
        }
        if let tail = encoder.flush() {
            #expect(tail.count == VoicePCM16Encoder.frameBytes)
            bytes += tail.count
        }
        // One second of input is 32000 bytes, less whatever the resampler
        // still holds, rounded up to a frame.
        #expect((30000...32640).contains(bytes))
        #expect(loudest > 8000)
        #expect(encoder.flush() == nil)
    }

    @Test func aPartialFrameWaitsForMoreAudio() throws {
        let encoder = VoicePCM16Encoder()
        #expect(encoder.encode(try buffer(sampleRate: 16000, channels: 1, frames: 100)).isEmpty)
        #expect(encoder.flush()?.count == VoicePCM16Encoder.frameBytes)
    }
}

struct VoiceCommandRouteTests {
    @Test func theOverrideChoosesTheBackend() {
        guard #available(macOS 27.0, *) else { return }
        #expect(VoiceCommandBackends.makeDefault(route: .automatic) is TVVoiceCommandBackend)
        #expect(VoiceCommandBackends.makeDefault(route: .onDevice) is LocalVoiceCommandBackend)
        let forced = VoiceCommandBackends.makeDefault(route: .tv) as? TVVoiceCommandBackend
        #expect(forced?.fallback is FailingVoiceCommandBackend)
        #expect(forced?.availability !== WifiRemoteAvailability.shared)
    }

    @Test func unknownStoredValuesMeanAutomatic() {
        #expect(VoiceCommandRoute(rawValue: "tv") == .tv)
        #expect(VoiceCommandRoute(rawValue: "on-device") == .onDevice)
        #expect(VoiceCommandRoute(rawValue: "nonsense") == nil)
    }
}

/// Speaks a command into the real TV voice session and checks what the TV
/// did. Off unless `ROAM_LIVE_TV` holds the TV's address, and the TV's Wi-Fi
/// Direct address must route to it from this machine:
///
///     sudo route -n add -host 172.29.243.225 <TV address>
///     TEST_RUNNER_ROAM_LIVE_TV=<TV address> xcodebuild test -scheme RoamSwiftTests \
///         -destination platform=macOS -only-testing:RoamSwiftTests/WifiRemoteLiveTests
///
/// Leaves the TV on its home screen and one extra remote in its remote list
/// until the TV restarts.
private let liveHost = ProcessInfo.processInfo.environment["ROAM_LIVE_TV"]

private struct UnusedClient: VoiceECPClient {
    func launchApp(channelId: String) async throws {}
    func pressKey(_ button: RemoteButton) async throws {}
    func openSearch() async throws {}
    func notifiedTexteditId() async -> String? { nil }
    func queryTexteditId() async throws -> String? { nil }
    func setTextEditText(_ text: String, texteditId: String) async throws {}
    func sendVoiceEvents(sessionId: String, eventsJSON: String) async throws -> Bool { false }
}

@available(macOS 27.0, iOS 27.0, visionOS 27.0, *)
private struct RecordingFallback: VoiceCommandBackend {
    final class Session: VoiceCommandSession, @unchecked Sendable {
        let events: AsyncStream<VoiceCommandEvent>
        private let continuation: AsyncStream<VoiceCommandEvent>.Continuation
        init() { (events, continuation) = AsyncStream.makeStream(of: VoiceCommandEvent.self) }
        func append(_ buffer: AVReadOnlyAudioPCMBuffer) {}
        func endOfSpeech() {
            continuation.yield(.failed(.backendUnavailable))
            continuation.finish()
        }
        func cancel() { continuation.finish() }
    }
    func startSession(_ context: VoiceSessionContext) -> any VoiceCommandSession { Session() }
}

@Suite(.serialized, .enabled(if: liveHost != nil))
struct WifiRemoteLiveTests {
    static let reportURL = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-remote-live-report.txt")

    private func report(_ line: String) {
        print("WIFI-REMOTE-LIVE: \(line)")
        let stamped = Data("\(Date().formatted(.iso8601)) \(line)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: Self.reportURL) {
            handle.seekToEndOfFile()
            handle.write(stamped)
            try? handle.close()
        } else {
            try? stamped.write(to: Self.reportURL)
        }
    }

    /// Synthesised speech, in the synthesiser's own format.
    private func speech(_ text: String) async -> [AVAudioPCMBuffer] {
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        return await withCheckedContinuation { done in
            nonisolated(unsafe) var buffers: [AVAudioPCMBuffer] = []
            nonisolated(unsafe) var finished = false
            synthesizer.write(utterance) { buffer in
                guard !finished else { return }
                if let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 {
                    buffers.append(pcm)
                } else {
                    finished = true
                    done.resume(returning: buffers)
                }
            }
        }
    }

    @available(macOS 27.0, *)
    private func say(
        _ text: String, to host: String, availability: WifiRemoteAvailability
    ) async throws -> VoiceCommandEvent? {
        let buffers = await speech(text)
        try #require(!buffers.isEmpty, "no speech synthesised")
        let backend = TVVoiceCommandBackend(
            fallback: RecordingFallback(), availability: availability,
            identity: { WifiRemoteIdentity(mac: [0x02, 0x52, 0x4f, 0x41, 0x4d, 0x05]) })
        let session = backend.startSession(
            VoiceSessionContext(client: UnusedClient(), apps: [], locale: Locale(identifier: "en_US"), tvHost: host))
        let last = Task { () -> VoiceCommandEvent? in
            var last: VoiceCommandEvent?
            for await event in session.events {
                report("  event \(event)")
                last = event
            }
            return last
        }
        // Paced like a microphone, starting before the TV is ready as a
        // real capture does.
        for buffer in buffers {
            session.append(AVReadOnlyAudioPCMBuffer(copying: buffer))
            try await Task.sleep(for: .seconds(Double(buffer.frameLength) / buffer.format.sampleRate))
        }
        try await Task.sleep(for: .milliseconds(400))
        session.endOfSpeech()
        return await last.value
    }

    @Test(.timeLimit(.minutes(3)))
    func spokenCommandsReachTheTV() async throws {
        guard #available(macOS 27.0, *) else { return }
        let host = try #require(liveHost)
        let ecp = ECPWebsocketClient(location: URL(string: "http://\(host):8060/")!, notificationHandler: { _ in })
        await ecp.start()
        let started = ContinuousClock.now
        while await ecp.state != .connected {
            try #require(ContinuousClock.now - started < .seconds(10), "could not connect to \(host)")
            try await Task.sleep(for: .milliseconds(100))
        }
        func activeApp() async throws -> String {
            let xml = try await ecp.queryActiveApp()
            return String(xml.firstMatch(of: /app id="([^"]+)"/)?.1 ?? "?")
        }
        /// Home pressed while an app is still loading can leave the TV on a
        /// page where a spoken launch does nothing, so it is pressed again
        /// once the first press has landed.
        func goHome() async throws {
            for _ in 0..<2 {
                try await ecp.pressButton(.home)
                try await Task.sleep(for: .seconds(4))
            }
        }
        try await goHome()
        let availability = WifiRemoteAvailability()

        // Different apps, because the TV answers a repeat of the same
        // phrase with search results instead of launching again.
        for (phrase, appId) in [("Open Netflix", "12"), ("Open YouTube", "837")] {
            let event = try await say(phrase, to: host, availability: availability)
            report("\(phrase): last event \(String(describing: event))")
            #expect(event == .finished(.handedToTV))
            var active = ""
            for _ in 0..<8 {
                try await Task.sleep(for: .seconds(1))
                active = try await activeApp()
                if active == appId { break }
            }
            report("\(phrase): active app \(active)")
            #expect(active == appId)
            try await goHome()
        }
        #expect(availability.hasWorked(host))
    }

    @Test(.timeLimit(.minutes(1)))
    func aHostThatIsNotARokuFallsBack() async throws {
        guard #available(macOS 27.0, *) else { return }
        // The gateway acks nothing from port 7700, so the session must hand
        // the command to the fallback backend.
        let availability = WifiRemoteAvailability()
        let event = try await say("Open Netflix", to: "10.255.255.1", availability: availability)
        report("non-Roku host: last event \(String(describing: event))")
        #expect(event == .failed(.backendUnavailable))
        #expect(!availability.shouldTry("10.255.255.1"))
    }
}
