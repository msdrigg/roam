import Foundation
import os
import Testing
@testable import Roam

struct AudioSessionMetricsTests {
    private func sample(_ seconds: Int, gapMs: Int = 0, concealedMs: Int = 0, callback: Int = 480) -> AudioStreamSample {
        AudioStreamSample(
            playedMs: seconds * 1000, receivedFrames: seconds * 100, gapMs: gapMs,
            concealedMs: concealedMs, latencyMs: 40 + seconds, syncShortfallMs: 5, callbackFrames: callback
        )
    }

    @Test func countsChoppyWindowsAndLockedScreenOnesApart() {
        var summary = AudioSessionSummary(transport: "mobile-sas")
        summary.add(AudioStreamSample(), atMs: 250, muted: false)
        #expect(summary.firstAudioMs == nil)
        summary.add(sample(1), atMs: 1000, muted: false)
        summary.add(sample(6), atMs: 6000, muted: false)
        summary.add(sample(11, gapMs: 49), atMs: 11000, muted: false)
        summary.add(sample(16, gapMs: 2000, callback: 4096), atMs: 16000, muted: false)
        summary.add(sample(21, gapMs: 2000, concealedMs: 50, callback: 4096), atMs: 21000, muted: false)
        #expect(summary.firstAudioMs == 1000)
        #expect(summary.windows == 4)
        #expect(summary.choppyWindows == 2)
        #expect(summary.largeCallbackWindows == 2)
        #expect(summary.largeCallbackChoppyWindows == 2)
        #expect(summary.listenedMs == 20000)
        #expect(summary.totals.gapMs == 2000)
        #expect(summary.maxLatencyMs == 61)
    }

    @Test func separatesSilentAndMutedTime() {
        var summary = AudioSessionSummary(transport: "mobile-sas")
        summary.add(sample(1), atMs: 1000, muted: false)
        summary.add(sample(1), atMs: 6000, muted: false)
        var starved = sample(6)
        starved.receivedFrames = 100
        summary.add(starved, atMs: 11000, muted: false)
        summary.add(sample(11), atMs: 16000, muted: true)
        #expect(summary.silentMs == 10000)
        #expect(summary.mutedMs == 5000)
        #expect(summary.listenedMs == 0)
        #expect(summary.windows == 1)
    }

    @Test func totalsCarryAcrossAFallback() {
        var summary = AudioSessionSummary(transport: "none")
        summary.beginStream(transport: "mobile-sas")
        summary.add(sample(1), atMs: 1000, muted: false)
        summary.add(sample(6, gapMs: 30), atMs: 6000, muted: false)
        summary.beginStream(transport: "datagram")
        summary.add(sample(1), atMs: 9000, muted: false)
        summary.add(sample(6, gapMs: 20), atMs: 14000, muted: false)
        #expect(summary.totals.gapMs == 50)
        #expect(summary.firstAudioMs == 1000)
        #expect(summary.properties["transport"] == "datagram")
    }

    @Test func outcomesNameTheErrorWithoutItsText() {
        func outcome(_ error: Error?, cancelled: Bool = false) -> (String?, String?) {
            var summary = AudioSessionSummary(transport: "none")
            #expect(summary.properties["outcome"] == "app_exited")
            summary.finish(error.map { .failure($0) } ?? .success(()), cancelled: cancelled, atMs: 10)
            return (summary.properties["outcome"], summary.properties["error"])
        }
        #expect(outcome(CancellationError()) == ("stopped", nil))
        #expect(outcome(HeadphonesModeError.badURL, cancelled: true) == ("stopped", nil))
        #expect(outcome(HeadphonesModeError.badURL) == ("failed", "HeadphonesModeError.badURL"))
        #expect(outcome(HeadphonesModeError.headphonesDisconnected).0 == "headphones_removed")
        #expect(outcome(ECPWebsocketClient.ECPError.requestFailed("192.168.1.9")).1 == "ECPError.requestFailed")
        #expect(outcome(URLError(.timedOut)).1 == "NSURLErrorDomain.-1001")
    }

    private final class Backend: Sendable {
        let batches = OSAllocatedUnfairLock(initialState: [[[String: String]]]())
        let accepts = OSAllocatedUnfairLock(initialState: true)

        func receive(_ events: [AnalyticsEventPayload]) -> Bool {
            batches.withLock { $0.append(events.compactMap(\.properties)) }
            return accepts.withLock { $0 }
        }
    }

    private func withDefaults(_ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "audio-metrics-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }

    @Test func audioSyncTipWaitsForTheSecondUse() async throws {
        try await withDefaults { defaults in
            #expect(!AudioSyncPreferences.recordStart(offsetMs: 0, defaults: defaults))
            #expect(AudioSyncPreferences.recordStart(offsetMs: 0, defaults: defaults))
            #expect(!AudioSyncPreferences.recordStart(offsetMs: 33, defaults: defaults))
            defaults.set(true, forKey: UserDefaultKeys.audioSyncTipShown)
            #expect(!AudioSyncPreferences.recordStart(offsetMs: 0, defaults: defaults))
        }
    }

    @Test func storeKeepsReportsUntilTheyAreSent() async throws {
        try await withDefaults { defaults in
            let backend = Backend()
            let store = AudioSessionStore(defaults: defaults) { backend.receive($0) }
            for index in 0 ..< 25 {
                store.save(.init(startedAtMs: Int64(index), properties: [:]), id: "\(index)", active: index == 24)
            }
            backend.accepts.withLock { $0 = false }
            await store.sendFinished()
            backend.accepts.withLock { $0 = true }
            await store.sendFinished()
            await store.sendFinished()
            // The newest 20 are kept, and the one still playing is held back.
            #expect(backend.batches.withLock { $0.map(\.count) } == [19, 19])

            // A new launch has nothing playing, so the leftover goes out.
            await AudioSessionStore(defaults: defaults) { backend.receive($0) }.sendFinished()
            #expect(backend.batches.withLock { $0.last?.first?["session"] } == "24")
        }
    }

    @Test func recorderReportsACancelledSession() async throws {
        try await withDefaults { defaults in
            let backend = Backend()
            let store = AudioSessionStore(defaults: defaults) { backend.receive($0) }
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let session = Task {
                try await AudioSessionRecorder.record(transport: "mobile-sas", deviceId: nil, store: store) { metrics in
                    await metrics?.sample {
                        let count = reads.withLock { $0 += 1; return $0 }
                        return AudioStreamSample(playedMs: count * 100, receivedFrames: count, gapMs: count > 1 ? 7 : 0)
                    }
                    try Task.checkCancellation()
                }
            }
            while reads.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(5)) }
            session.cancel()
            await #expect(throws: CancellationError.self) { try await session.value }
            for _ in 0 ..< 400 where backend.batches.withLock({ $0.isEmpty }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            let report = try #require(backend.batches.withLock { $0.first?.first })
            #expect(report["outcome"] == "stopped")
            #expect(report["first_audio_ms"] != nil)
            #expect(report["gap_ms"] == "7")
            #expect(report["session"] != nil)
        }
    }
}
