import Foundation
import os
#if !os(macOS)
    import AVFoundation
#endif

/// A transport's running totals. They only grow while one stream is up.
struct AudioStreamSample: Equatable, Sendable {
    var playedMs = 0
    /// Audio frames received from the TV.
    var receivedFrames = 0
    /// Silence played because no audio was ready.
    var gapMs = 0
    var gaps = 0
    /// Made-up audio covering lost packets.
    var concealedMs = 0
    var underruns = 0
    var latePackets = 0
    var recoveredPackets = 0
    var restarts = 0
    var latencyMs: Int?
    /// How far the applied sync delay falls short of the wanted one. The TV leads by this much.
    var syncShortfallMs: Int?
    var callbackFrames = 0
}

/// One headphones mode session, reported as an `audio_session` analytics event.
/// The property names are read by `backend/src/audio_report.rs`.
struct AudioSessionSummary: Sendable {
    /// iOS moves to 4096-frame callbacks while the screen is locked.
    static let largeCallbackFrames = 2048
    static let shortestWindowMs = 2500

    var transport: String
    var supportsMobileSAS: Bool?
    var fallback: String?
    /// Stays this way when the app dies while playing.
    var outcome = "app_exited"
    var error: String?
    var route: String?
    var tvModel: String?
    var tvSoftware: String?
    var offsetMs = 0

    private(set) var firstAudioMs: Int?
    private(set) var durationMs = 0
    private(set) var listenedMs = 0
    private(set) var silentMs = 0
    private(set) var mutedMs = 0
    private(set) var windows = 0
    private(set) var choppyWindows = 0
    private(set) var largeCallbackWindows = 0
    private(set) var largeCallbackChoppyWindows = 0
    private(set) var maxLatencyMs: Int?
    private(set) var totals = AudioStreamSample()

    private var previous: AudioStreamSample?
    private var previousMs = 0

    init(transport: String) {
        self.transport = transport
    }

    /// The next sample's totals count from zero again.
    mutating func beginStream(transport: String) {
        self.transport = transport
        previous = nil
    }

    mutating func add(_ sample: AudioStreamSample, atMs now: Int, muted: Bool) {
        durationMs = max(durationMs, now)
        guard let last = previous else {
            guard sample.receivedFrames > 0, sample.playedMs > 0 else { return }
            firstAudioMs = firstAudioMs ?? now
            previous = sample
            previousMs = now
            recordLevels(sample)
            return
        }
        let elapsed = max(0, now - previousMs)
        let played = max(0, sample.playedMs - last.playedMs)
        let gap = max(0, sample.gapMs - last.gapMs)
        let concealed = max(0, sample.concealedMs - last.concealedMs)
        totals.playedMs += played
        totals.receivedFrames += max(0, sample.receivedFrames - last.receivedFrames)
        totals.gapMs += gap
        totals.gaps += max(0, sample.gaps - last.gaps)
        totals.concealedMs += concealed
        totals.underruns += max(0, sample.underruns - last.underruns)
        totals.latePackets += max(0, sample.latePackets - last.latePackets)
        totals.recoveredPackets += max(0, sample.recoveredPackets - last.recoveredPackets)
        totals.restarts += max(0, sample.restarts - last.restarts)

        let silent = elapsed >= Self.shortestWindowMs
            && (played * 2 < elapsed || sample.receivedFrames <= last.receivedFrames)
        if silent {
            silentMs += elapsed
        } else if muted {
            mutedMs += elapsed
        } else {
            listenedMs += elapsed
        }
        if elapsed >= Self.shortestWindowMs, !silent {
            let choppy = (gap + concealed) * 100 >= elapsed
            let large = sample.callbackFrames >= Self.largeCallbackFrames
            windows += 1
            choppyWindows += choppy ? 1 : 0
            largeCallbackWindows += large ? 1 : 0
            largeCallbackChoppyWindows += large && choppy ? 1 : 0
        }
        previous = sample
        previousMs = now
        recordLevels(sample)
    }

    private mutating func recordLevels(_ sample: AudioStreamSample) {
        totals.callbackFrames = max(totals.callbackFrames, sample.callbackFrames)
        totals.syncShortfallMs = sample.syncShortfallMs ?? totals.syncShortfallMs
        if let latency = sample.latencyMs {
            totals.latencyMs = latency
            maxLatencyMs = max(maxLatencyMs ?? latency, latency)
        }
    }

    mutating func finish(_ result: Result<Void, Error>, cancelled: Bool, atMs now: Int) {
        durationMs = max(durationMs, now)
        guard case let .failure(error) = result, !cancelled, !(error is CancellationError) else {
            outcome = "stopped"
            return
        }
        self.error = Self.code(for: error)
        if case HeadphonesModeError.headphonesDisconnected = error {
            outcome = "headphones_removed"
        } else {
            outcome = "failed"
        }
    }

    /// The type and case only. Descriptions can hold addresses and device names.
    static func code(for error: Error) -> String {
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            return "\(type(of: error)).\(mirror.children.first?.label ?? String(describing: error))"
        }
        let error = error as NSError
        return "\(error.domain).\(error.code)"
    }

    var properties: [String: String] {
        let values: [String: Any?] = [
            "transport": transport,
            "sas_supported": supportsMobileSAS.map { $0 ? 1 : 0 },
            "fallback": fallback,
            "outcome": outcome,
            "error": error,
            "route": route,
            "tv_model": tvModel,
            "tv_software": tvSoftware,
            "first_audio_ms": firstAudioMs,
            "duration_ms": durationMs,
            "listened_ms": listenedMs,
            "silent_ms": silentMs,
            "muted_ms": mutedMs,
            "windows": windows,
            "choppy_windows": choppyWindows,
            "large_callback_windows": largeCallbackWindows,
            "large_callback_choppy_windows": largeCallbackChoppyWindows,
            "gap_ms": totals.gapMs,
            "gaps": totals.gaps,
            "concealed_ms": totals.concealedMs,
            "underruns": totals.underruns,
            "late_packets": totals.latePackets,
            "recovered_packets": totals.recoveredPackets,
            "restarts": totals.restarts,
            "latency_ms": totals.latencyMs,
            "latency_max_ms": maxLatencyMs,
            "offset_ms": offsetMs,
            "sync_shortfall_ms": totals.syncShortfallMs,
            "callback_frames_max": totals.callbackFrames,
        ]
        return values.compactMapValues { $0.map { String(String(describing: $0).prefix(80)) } }
    }
}

/// Reports kept on disk until the backend has them, so offline sessions and
/// sessions cut short by the app exiting still arrive.
final class AudioSessionStore: Sendable {
    struct Report: Codable, Equatable, Sendable {
        var startedAtMs: Int64
        var properties: [String: String]
    }

    typealias Send = @Sendable ([AnalyticsEventPayload]) async -> Bool

    static let shared = AudioSessionStore(defaults: .standard) { await sendAnalyticsEvents($0) }
    private static let limit = 20

    private struct State {
        var active: Set<String> = []
        var sending = false
    }

    private nonisolated(unsafe) let defaults: UserDefaults
    private let send: Send
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(defaults: UserDefaults, send: @escaping Send) {
        self.defaults = defaults
        self.send = send
    }

    func save(_ report: Report, id: String, active: Bool) {
        state.withLock { state in
            if active {
                state.active.insert(id)
            } else {
                state.active.remove(id)
            }
            var reports = load()
            reports[id] = report
            for (id, _) in reports.sorted(by: { $0.value.startedAtMs > $1.value.startedAtMs }).dropFirst(Self.limit) {
                reports[id] = nil
            }
            store(reports)
        }
    }

    func sendFinished() async {
        let ready: [String: Report] = state.withLock { state in
            guard !state.sending else { return [:] }
            let ready = load().filter { !state.active.contains($0.key) }
            state.sending = !ready.isEmpty
            return ready
        }
        guard !ready.isEmpty else { return }
        let sent = await send(ready.map { id, report in
            AnalyticsEventPayload(
                name: "audio_session",
                occurredAtMs: report.startedAtMs,
                properties: report.properties.merging(["session": id]) { $1 }
            )
        })
        state.withLock { state in
            state.sending = false
            if sent {
                store(load().filter { ready[$0.key] == nil })
            }
        }
    }

    private func load() -> [String: Report] {
        defaults.data(forKey: UserDefaultKeys.pendingAudioSessions)
            .flatMap { try? JSONDecoder().decode([String: Report].self, from: $0) } ?? [:]
    }

    private func store(_ reports: [String: Report]) {
        guard !reports.isEmpty, let data = try? JSONEncoder().encode(reports) else {
            defaults.removeObject(forKey: UserDefaultKeys.pendingAudioSessions)
            return
        }
        defaults.set(data, forKey: UserDefaultKeys.pendingAudioSessions)
    }
}

final class AudioSessionRecorder: Sendable {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    private struct State {
        var summary: AudioSessionSummary
        var started = ContinuousClock.now
        var elapsedMs: Int {
            Int((ContinuousClock.now - started) / .milliseconds(1))
        }
    }

    private let id = UUID().uuidString
    private let startedAtMs = Int64(Date.now.timeIntervalSince1970 * 1000)
    private let deviceId: String?
    private let store: AudioSessionStore
    private let app: [String: String]
    private let state: OSAllocatedUnfairLock<State>

    private init(transport: String, deviceId: String?, store: AudioSessionStore) {
        self.deviceId = deviceId
        self.store = store
        let installation = InstallationInfo()
        // The backend stamps events with the version that sends them, which can be newer.
        var app = ["app_version": installation.releaseVersion, "app_build": installation.buildVersion].compactMapValues { $0 }
        #if DEBUG
            app["debug"] = "1"
        #endif
        self.app = app
        state = OSAllocatedUnfairLock(initialState: State(summary: AudioSessionSummary(transport: transport)))
    }

    /// Runs one headphones mode session and reports how it went.
    static func record(
        transport: String,
        deviceId: String?,
        store: AudioSessionStore? = isEnabled ? .shared : nil,
        isolation _: isolated (any Actor)? = #isolation,
        _ body: (AudioSessionRecorder?) async throws -> Void
    ) async throws {
        guard let store else { return try await body(nil) }
        let recorder = AudioSessionRecorder(transport: transport, deviceId: deviceId, store: store)
        recorder.save(active: true)
        Task.detached(priority: .utility) { await recorder.lookUpTV() }
        do {
            try await body(recorder)
            recorder.finish(.success(()))
        } catch {
            recorder.finish(.failure(error))
            throw error
        }
    }

    func update(_ body: @Sendable (inout AudioSessionSummary) -> Void) {
        state.withLock { body(&$0.summary) }
    }

    /// Leaves out time spent before the stream could start, such as picking headphones.
    func restartClock() {
        state.withLock { $0.started = .now }
    }

    /// Reads a stream's totals until cancelled: often until the first audio, then every 5 s.
    func sample(_ read: @Sendable () async -> AudioStreamSample) async {
        var count = 0
        while !Task.isCancelled {
            let playing = add(await read())
            if playing {
                if count % 6 == 0 {
                    recordRoute()
                    save(active: true)
                }
                count += 1
            }
            try? await Task.sleep(for: playing ? .seconds(5) : .milliseconds(250))
        }
        _ = add(await read())
    }

    /// Whether any audio has played yet.
    private func add(_ sample: AudioStreamSample) -> Bool {
        #if os(macOS)
            let muted = false
        #else
            let muted = HeadphonesOutputGate.shared.isPaused
        #endif
        let offset = AudioSyncPreferences.offsetMs(for: deviceId)
        return state.withLock { state in
            state.summary.offsetMs = offset
            state.summary.add(sample, atMs: state.elapsedMs, muted: muted)
            return state.summary.firstAudioMs != nil
        }
    }

    private func recordRoute() {
        #if !os(macOS)
            // The port's kind, never its name, which people set themselves.
            let route = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType.rawValue
            update { $0.route = route }
        #endif
    }

    private func lookUpTV() async {
        guard let deviceId, let device = await (try? RoamDataHandler.sharedChecked())?.requestDevice(id: deviceId) else { return }
        let (model, software) = (device.modelNumber, device.softwareVersion)
        update {
            $0.tvModel = model
            $0.tvSoftware = software
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let cancelled = Task.isCancelled
        state.withLock { $0.summary.finish(result, cancelled: cancelled, atMs: $0.elapsedMs) }
        save(active: false)
        Task.detached(priority: .utility) { [store] in await store.sendFinished() }
    }

    private func save(active: Bool) {
        let properties = state.withLock { $0.summary.properties }.merging(app) { $1 }
        store.save(.init(startedAtMs: startedAtMs, properties: properties), id: id, active: active)
    }
}
