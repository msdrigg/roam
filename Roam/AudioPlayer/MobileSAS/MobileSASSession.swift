import Foundation
import Network
import os

enum MobileSASError: Error, LocalizedError {
    case listenerFailed(Error)
    case noPort
    case decoderUnavailable
    /// No datagram arrived soon after the TV accepted the session.
    case noAudio
    /// Nothing arrived for 20 seconds mid-session.
    case watchdog

    var errorDescription: String? {
        switch self {
        case let .listenerFailed(error): "Couldn't open the private listening socket: \(error.localizedDescription)"
        case .noPort: "The private listening socket has no port."
        case .decoderUnavailable: "The Opus decoder could not be created."
        case .noAudio: "The TV accepted private listening but sent no audio."
        case .watchdog: "The TV stopped sending audio."
        }
    }
}

/// One UDP socket for a mobile-SAS stream: the TV sends first, and every reply
/// goes to the source of the TV's latest datagram, which changes mid-session.
final class MobileSASSession: @unchecked Sendable {
    struct Snapshot {
        var receiver: SASReceiver.Stats
        var playout: SASPlayout.Stats
        var fecRecovered: Int
        var fecRedundant: Int
        var fecCoded: Int
        var linkHighest: UInt32
        var linkFirst: UInt32?
        var audioHighest: UInt32
        var bufferedSamples: Int64?
        var ringEntries: Int
        var sourcePorts: Int
        var sendErrors: Int
        var secondsSinceLastDatagram: Double?
    }

    static let watchdogSeconds: Double = 20

    private let queue = DispatchQueue(label: "mobile-sas", qos: .userInteractive)
    private let receiver: SASReceiver
    let output: SASAudioOutputDevice
    private let log: @Sendable (String) -> Void
    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var latest: NWConnection?
    private var sourcePorts = Set<UInt16>()
    private var timer: DispatchSourceTimer?
    private var lastDatagramTicks: UInt64?
    private var linkFirst: UInt32?
    private var sendErrors = 0
    private var watchdogFired = false
    private var stopped = false

    /// Called on the session queue when nothing has arrived for 20 seconds.
    var onWatchdog: (@Sendable () -> Void)?
    /// Called on the session queue for every datagram received.
    var onDatagram: (@Sendable ([UInt8]) -> Void)?

    init(output: SASAudioOutputDevice, decoder: SASFrameDecoder, log: @escaping @Sendable (String) -> Void) {
        self.output = output
        self.log = log
        receiver = SASReceiver(decoder: decoder)
    }

    /// Opens the socket on `localAddress` and returns the bound port to advertise.
    func start(localAddress: String) async throws -> UInt16 {
        let params = NWParameters.udp
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(localAddress), port: .any)
        #if os(watchOS)
            // The watch's default route is the iPhone proxy, which the TV's
            // datagrams never cross.
            params.requiredInterfaceType = .wifi
        #endif
        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw MobileSASError.listenerFailed(error)
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let claim: @Sendable () -> Bool = { resumed.withLock { done in
                defer { done = true }
                return !done
            } }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard claim() else { return }
                    if let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: MobileSASError.noPort)
                    }
                case let .failed(error):
                    self?.log("SAS listener failed: \(error)")
                    guard claim() else { return }
                    continuation.resume(throwing: MobileSASError.listenerFailed(error))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        try output.start()
        startTimer()
        log("SAS socket bound to \(localAddress):\(port)")
        return port
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            listener?.cancel()
            for connection in connections {
                connection.cancel()
            }
            connections.removeAll()
            latest = nil
        }
        output.stop()
    }

    /// Plays audio this much earlier to cover output and headset latency.
    func setAlgorithmicDelay(milliseconds: Int) {
        queue.async {
            self.receiver.playout.algorithmicDelay = Int64(milliseconds) * Int64(SAS.sampleRate) / 1000
        }
    }

    func snapshot() -> Snapshot {
        queue.sync {
            let now = mach_absolute_time()
            let render = output.ring.renderPosition(atTicks: now)
            return Snapshot(
                receiver: receiver.stats,
                playout: receiver.playout.stats,
                fecRecovered: receiver.fec.recoveredCount,
                fecRedundant: receiver.fec.redundantCount,
                fecCoded: receiver.fec.codedCount,
                linkHighest: receiver.link.highest,
                linkFirst: linkFirst,
                audioHighest: receiver.audio.highest,
                bufferedSamples: render.map { receiver.playout.writeCursor - $0 },
                ringEntries: receiver.playout.ring.count,
                sourcePorts: sourcePorts.count,
                sendErrors: sendErrors,
                secondsSinceLastDatagram: lastDatagramTicks.map { Self.seconds(now - $0) }
            )
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else {
            connection.cancel()
            return
        }
        connections.append(connection)
        if case let .hostPort(_, port) = connection.endpoint {
            sourcePorts.insert(port.rawValue)
        }
        connection.start(queue: queue)
        receiveLoop(connection)
    }

    private func receiveLoop(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.handle(Array(data.prefix(SAS.maxDatagram)), from: connection)
            }
            if error == nil {
                self.receiveLoop(connection)
            }
        }
    }

    private func handle(_ bytes: [UInt8], from connection: NWConnection) {
        let ticks = mach_absolute_time()
        latest = connection
        lastDatagramTicks = ticks
        watchdogFired = false
        onDatagram?(bytes)
        if linkFirst == nil, bytes.count >= 5 {
            linkFirst = UInt32(bytes[1]) | UInt32(bytes[2]) << 8 | UInt32(bytes[3]) << 16 | UInt32(bytes[4]) << 24
        }
        let us = Self.microseconds(ticks)
        let replies = receiver.receive(
            bytes, rxUs: us, nowUs: Self.microseconds(mach_absolute_time()),
            renderPosition: output.ring.renderPosition(atTicks: mach_absolute_time()), sink: output.ring
        )
        send(replies)
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        self.timer = timer
        timer.resume()
    }

    private func tick() {
        guard !stopped else { return }
        let now = mach_absolute_time()
        let replies = receiver.tick(
            nowUs: Self.microseconds(now), renderPosition: output.ring.renderPosition(atTicks: now), sink: output.ring
        )
        send(replies)
        if let lastDatagramTicks, !watchdogFired, Self.seconds(now - lastDatagramTicks) >= Self.watchdogSeconds {
            watchdogFired = true
            log("No SAS datagram for \(Self.watchdogSeconds) s")
            onWatchdog?()
        }
    }

    private func send(_ datagrams: [[UInt8]]) {
        guard let latest else { return }
        for datagram in datagrams {
            latest.send(content: Data(datagram), completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.sendErrors += 1
                }
            })
        }
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func microseconds(_ ticks: UInt64) -> Int64 {
        Int64(Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1000)
    }

    static func seconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}
