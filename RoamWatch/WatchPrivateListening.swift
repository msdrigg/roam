import AVFoundation
import Foundation
import Network
import Observation
import os
import RokuSAS

enum WatchPrivateListeningError: Error, LocalizedError {
    case noAudioRoute

    var errorDescription: String? {
        switch self {
        case .noAudioRoute:
            return String(
                localized: "Connect Bluetooth headphones to listen privately on your watch.",
                comment: "Error when no headphones were picked for watch private listening"
            )
        }
    }
}

/// Private listening on the watch, relayed by the phone (see `WatchAudioRelayMessage`).
/// TN3135 only lets watchOS apps use the Network framework while a long-form audio session
/// is active, so the session comes up before the relay connection and stays up until it ends.
@MainActor @Observable
final class WatchPrivateListening {
    private(set) var deviceId: String?
    var error: Error?

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    func isEnabled(for deviceId: String?) -> Bool {
        deviceId != nil && self.deviceId == deviceId
    }

    func toggle(device: Device?) {
        if let device, isEnabled(for: device.id) {
            stop()
        } else {
            start(device: device)
        }
    }

    func stop() {
        guard deviceId != nil || task != nil else { return }
        Log.headphones.notice("Stopping watch private listening")
        generation += 1
        task?.cancel()
        task = nil
        deviceId = nil
    }

    private func start(device: Device?) {
        guard let device else { return }
        // The previous stream must release the audio session before this one claims it.
        let previous = task
        stop()
        let generation = generation
        let id = device.id
        let location = device.location
        deviceId = id
        task = Task {
            await previous?.value
            do {
                try Task.checkCancellation()
                try await AudioSessionRecorder.record(transport: "watch-relay", deviceId: id) { metrics in
                    try await Self.stream(deviceId: id, location: location, metrics: metrics)
                }
            } catch {
                Log.headphones.warning("Watch private listening ended: \(error, privacy: .public)")
                if !(error is CancellationError), generation == self.generation {
                    self.error = error
                }
            }
            if generation == self.generation {
                task = nil
                deviceId = nil
            }
        }
    }

    private nonisolated static func stream(deviceId: String, location: String, metrics: AudioSessionRecorder?) async throws {
        let session = WatchAudioSession()
        try await session.activate()
        metrics?.restartClock()

        let output = SASEngineOutput()
        let totals = OSAllocatedUnfairLock(initialState: AudioStreamSample())
        let result: Result<Void, Error>
        do {
            try output.start()
            try await withThrowingDiscardingTaskGroup { group in
                group.addTask { await session.keepNetworkGranted() }
                group.addTask { try await session.waitForHeadphonesRemoved() }
                group.addTask {
                    try await relayWithReconnect(deviceId: deviceId, location: location, output: output, totals: totals)
                }
                if let metrics {
                    group.addTask {
                        await metrics.sample {
                            var sample = totals.withLock { $0 }
                            let ring = output.ring.stats
                            sample.playedMs = Int(ring.renderedFrames) * 1000 / SAS.sampleRate
                            sample.gapMs = Int(ring.unfilledFrames) * 1000 / SAS.sampleRate
                            sample.gaps = ring.gaps
                            sample.callbackFrames = ring.callbackFrames
                            sample.latencyMs = WatchRelayReceiver.latencyMs(of: output)
                            return sample
                        }
                    }
                }
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }

        // Outside the cancelled task, so deactivate's retry delay still waits.
        await Task {
            WatchConnectivity.shared.stopAudioRelay()
            output.stop()
            await session.deactivate()
        }.value
        try result.get()
    }

    /// iOS can suspend the phone app mid-stream, which drops the socket. Asking again
    /// wakes it, so a drop costs a short gap. Three drops inside 30 s end the session.
    private nonisolated static func relayWithReconnect(deviceId: String, location: String, output: SASEngineOutput, totals: OSAllocatedUnfairLock<AudioStreamSample>) async throws {
        var drops: [Date] = []
        while true {
            do {
                let endpoint = try await WatchConnectivity.shared.startAudioRelay(deviceId: deviceId, location: location).get()
                Log.headphones.notice("Phone relay at \(endpoint.host, privacy: .public):\(endpoint.port, privacy: .public)")
                try await WatchRelayReceiver.play(endpoint, into: output, totals: totals)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                drops = drops.filter { -$0.timeIntervalSinceNow < 30 } + [Date()]
                guard drops.count < 3 else { throw error }
                totals.withLock { $0.restarts += 1 }
                Log.headphones.warning("Phone relay dropped (\(error, privacy: .public)), reconnecting")
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Plays the phone's relay stream through a small jitter buffer in the output ring.
enum WatchRelayReceiver {
    /// Buffered ahead of the render position, to ride out Bluetooth bursts.
    private static let target = Int64(SAS.sampleRate) * 25 / 100
    /// Past this, incoming frames are dropped. Stays below the ring's 20480 samples.
    private static let ceiling = Int64(SAS.sampleRate) * 38 / 100

    struct Stats {
        var frames = 0
        var lateRestarts = 0
        var dropped = 0
        var maxGapMs = 0
    }
    private static let stallSeconds: Double = 5

    static func play(_ endpoint: WatchAudioRelayMessage.Endpoint, into output: SASEngineOutput, totals: OSAllocatedUnfairLock<AudioStreamSample>) async throws {
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw WatchAudioRelayError.connectFailed }
        // The default route, not Wi-Fi: near the phone it crosses Bluetooth, which stays up
        // with the wrist down.
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: params)
        try await withTaskCancellationHandler {
            try await connect(connection)
            Log.headphones.notice("Connected to the phone relay")
            connection.send(content: WatchAudioRelayMessage.frame(endpoint.token), completion: .idempotent)

            let lastFrame = OSAllocatedUnfairLock(initialState: Date.now)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    guard let decoder = SASOpusDecoder() else { throw MobileSASError.decoderUnavailable }
                    var cursor: Int64?
                    var stats = Stats()
                    var previous: Date?
                    var lastReport = Date()
                    while true {
                        let packet = try await connection.receiveRelayFrame()
                        let now = Date()
                        lastFrame.withLock { $0 = now }
                        if let previous {
                            stats.maxGapMs = max(stats.maxGapMs, Int(now.timeIntervalSince(previous) * 1000))
                        }
                        previous = now
                        guard let pcm = decoder.decode(packet) else { continue }
                        stats.frames += 1
                        let lost = stats.lateRestarts + stats.dropped
                        cursor = write(pcm, to: output.ring, cursor: cursor, stats: &stats)
                        let late = stats.lateRestarts + stats.dropped - lost
                        totals.withLock {
                            $0.receivedFrames += 1
                            $0.latePackets += late
                        }
                        if stats.frames == 1 {
                            Log.headphones.notice("First audio frame from the phone relay")
                        }
                        if now.timeIntervalSince(lastReport) >= 10 {
                            lastReport = now
                            Log.headphones.notice(
                                "Relay stats: \(stats.frames, privacy: .public) frames, \(stats.lateRestarts, privacy: .public) late restarts, \(stats.dropped, privacy: .public) dropped, max gap \(stats.maxGapMs, privacy: .public) ms"
                            )
                            stats = Stats()
                        }
                    }
                }
                group.addTask {
                    var reported: Int?
                    while !Task.isCancelled {
                        let milliseconds = latencyMs(of: output)
                        if milliseconds != reported {
                            reported = milliseconds
                            connection.send(
                                content: WatchAudioRelayMessage.frame(WatchAudioRelayMessage.latencyPayload(milliseconds: milliseconds)),
                                completion: .idempotent
                            )
                        }
                        try await Task.sleep(for: .seconds(1))
                        if lastFrame.withLock({ -$0.timeIntervalSinceNow }) > stallSeconds {
                            throw WatchAudioRelayError.stalled
                        }
                    }
                }
                try await group.next()
                group.cancelAll()
            }
        } onCancel: {
            connection.cancel()
        }
        connection.cancel()
    }

    static func latencyMs(of output: SASEngineOutput) -> Int {
        Int(((output.latency + Double(target) / Double(SAS.sampleRate)) * 1000).rounded())
    }

    private static func connect(_ connection: NWConnection) async throws {
        let queue = DispatchQueue(label: "watch-audio-relay")
        try await withTimeout(delay: 8) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Result<Void, Error>) -> Void = { result in
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    continuation.resume(with: result)
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: finish(.success(()))
                    case let .waiting(error), let .failed(error):
                        Log.headphones.notice("Phone relay connection \(String(describing: state), privacy: .public): \(error, privacy: .public)")
                        if case .failed = state { finish(.failure(WatchAudioRelayError.connectFailed)) }
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }
    }

    /// Writes one decoded frame and returns the next write position. A late frame restarts
    /// the buffer at `target`; a full buffer drops the frame.
    private static func write(_ pcm: [Float], to ring: SASOutputRing, cursor: Int64?, stats: inout Stats) -> Int64 {
        let render = ring.renderPosition(atTicks: mach_absolute_time()) ?? 0
        let frame = Int64(SAS.frameSamples)
        var position = cursor ?? render + target
        if position < render {
            // Silence over the gap, or the ring would replay its previous lap there.
            let restart = render + target
            let gap = [Float](repeating: 0, count: Int(restart - render) * SAS.channels)
            ring.write(gap[...], at: render)
            position = restart
            if cursor != nil {
                stats.lateRestarts += 1
            }
        } else if position - render > ceiling {
            stats.dropped += 1
            return position
        }
        ring.write(pcm[...], at: position)
        return position + frame
    }
}

/// Keeps the AVAudioSession IPC off the main actor.
private actor WatchAudioSession {
    // watchOS 26 withdraws the network grant about 36 s after each activation, even while audio
    // plays (FB24377808). Re-activating ahead of that keeps the RTP stream alive.
    private static let reactivateInterval: Duration = .seconds(30)

    func activate() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        // `setActive(true)` can succeed on watchOS without unlocking the network; only the
        // asynchronous activation does.
        guard try await session.activate(options: []) else {
            throw WatchPrivateListeningError.noAudioRoute
        }
        Log.headphones.notice("Watch audio session active on \(session.currentRoute.outputs.map(\.portName), privacy: .public)")
    }

    func keepNetworkGranted() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.reactivateInterval)
            guard !Task.isCancelled else { return }
            do {
                try await activate()
            } catch {
                Log.headphones.warning("Re-activating watch audio session failed: \(error, privacy: .public)")
            }
        }
    }

    /// Ends the stream when the headphones go away. AudioPlayer only stops the engine, which would
    /// leave the network running and the toggle on with nothing playing.
    func waitForHeadphonesRemoved() async throws {
        let notifications = NotificationCenter.default.notifications(named: AVAudioSession.routeChangeNotification)
        for await notification in notifications {
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            if reason == .oldDeviceUnavailable {
                throw WatchPrivateListeningError.noAudioRoute
            }
        }
    }

    // RokuSession stops the audio engine from unstructured tasks, so it can still be running here,
    // and deactivating a session with running I/O fails.
    func deactivate() async {
        for attempt in 1 ... 5 {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                return
            } catch {
                Log.headphones.notice("Unable to deactivate watch audio session (attempt \(attempt, privacy: .public)): \(error, privacy: .public)")
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}
