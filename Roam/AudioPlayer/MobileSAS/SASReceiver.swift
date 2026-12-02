import Foundation

/// The receiver's link layer (LibSAS `LinkHandler`): parses datagrams, runs the
/// FEC decoder, feeds the playout and decides which status datagrams to send.
/// Pure logic: times are microseconds on any monotonic clock, supplied by the caller.
final class SASReceiver {
    struct Stats: Equatable {
        var datagrams = 0
        var badDatagrams = 0
        var audioPackets = 0
        var fecPackets = 0
        var recovered = 0
        var lateRecovered = 0
        var statuses = 0
        var keepalives = 0
        var retryRequests = 0
        var version: UInt8 = 0
        var syncValid = false
        var syncOffset: Int64?
        var rate: Int16 = 0
    }

    static let fastStartStatuses = 26
    static let statusIntervalUs: Int64 = 45000
    static let keepaliveIntervalUs: Int64 = 200_001
    static let maxTimingAgeUs: Int64 = 999_999

    let playout: SASPlayout
    let fec = SASFecDecoder()
    private(set) var stats = Stats()
    private(set) var link = SASAckWindow()
    private(set) var audio = SASAckWindow()
    private(set) var version: UInt8 = 0
    private var lastStatusRx: Int64?
    private var lastSend: Int64?
    private var fastStart = 0
    private var lastLinkSeq: UInt32 = 0
    private var cachedSync: SASSyncEntry?

    init(decoder: SASFrameDecoder) {
        playout = SASPlayout(decoder: decoder)
    }

    /// Handles one datagram and returns the datagrams to send back.
    /// `renderPosition` is the output's sample index now, or nil when it is not running.
    func receive(_ bytes: [UInt8], rxUs: Int64, nowUs: Int64, renderPosition: Int64?, sink: SASOutputSink) -> [[UInt8]] {
        stats.datagrams += 1
        let packet: SASDataPacket
        do {
            packet = try SASDataPacket(bytes)
        } catch {
            stats.badDatagrams += 1
            return []
        }
        if version == 0 {
            version = packet.version
        }
        link.ack(packet.linkSeq)
        lastLinkSeq = packet.linkSeq

        if let length = packet.systematicLength, packet.audioHeader != nil {
            handleAudio(packet, recovered: false)
            let symbol = SASFec.systematicSymbol(bytes, length: length)
            handleRecovered(fec.addSystematic(packet.audioNo, symbol: symbol))
        }
        if let header = packet.fec {
            stats.fecPackets += 1
            handleRecovered(fec.addCoded(header))
        }
        if let renderPosition {
            playout.fill(renderPosition: renderPosition, into: sink)
        }
        return statusIfDue(rxUs: rxUs, nowUs: nowUs, renderPosition: renderPosition)
    }

    /// Periodic work while idle: playout refill and the 200 ms keepalive.
    func tick(nowUs: Int64, renderPosition: Int64?, sink: SASOutputSink) -> [[UInt8]] {
        if let renderPosition {
            playout.fill(renderPosition: renderPosition, into: sink)
        }
        guard version != 0, let lastSend, nowUs - lastSend >= Self.keepaliveIntervalUs else { return [] }
        var status = baseStatus()
        status.audioStatus = nil
        self.lastSend = nowUs
        stats.keepalives += 1
        return [status.serialize()]
    }

    private func handleRecovered(_ recovered: [SASFecDecoder.Recovered]) {
        for r in recovered {
            guard let packet = try? SASDataPacket(r.datagram, recovered: true), packet.audioHeader != nil else { continue }
            stats.recovered += 1
            if !handleAudio(packet, recovered: true) {
                stats.lateRecovered += 1
            }
        }
    }

    @discardableResult
    private func handleAudio(_ packet: SASDataPacket, recovered: Bool) -> Bool {
        guard let header = packet.audioHeader else { return false }
        version = packet.version
        stats.version = version
        stats.audioPackets += recovered ? 0 : 1
        if audio.highest != 0, min(packet.audioNo &- audio.highest, audio.highest &- packet.audioNo) > 64 {
            audio.reset()
        }
        audio.ack(packet.audioNo)

        if let entry = packet.sync.first(where: { $0.receiverId == 0 || $0.receiverId == 0xFF }) {
            cachedSync = entry
        }
        let streamBefore = playout.currentStreamId
        let accepted = playout.receive(
            audioNo: packet.audioNo, header: header, sync: recovered ? nil : cachedSync, payload: packet.payload
        )
        if playout.currentStreamId != streamBefore {
            fastStart = 0
        }
        stats.syncValid = playout.syncOffset != nil
        stats.syncOffset = playout.syncOffset
        stats.rate = playout.rate
        return accepted
    }

    private func statusIfDue(rxUs: Int64, nowUs: Int64, renderPosition: Int64?) -> [[UInt8]] {
        if fastStart >= Self.fastStartStatuses, let lastStatusRx, abs(rxUs - lastStatusRx) <= Self.statusIntervalUs {
            return []
        }
        var status = baseStatus()
        let ageUs = max(0, nowUs - rxUs)
        if status.audioStatus != nil, ageUs <= Self.maxTimingAgeUs {
            let age = ageUs * 48 / 1000
            status.audioTiming = SASStatusPacket.AudioTiming(
                resamplerOffset: playout.resamplerOffset,
                playoutPositionAtRx: renderPosition.map { $0 - age } ?? -1,
                ageSamples: UInt32(clamping: age),
                refLinkSeq: lastLinkSeq
            )
        }
        if fastStart < Self.fastStartStatuses {
            fastStart += 1
        }
        lastStatusRx = rxUs
        lastSend = rxUs
        stats.statuses += 1
        return [status.serialize()]
    }

    private func baseStatus() -> SASStatusPacket {
        var status = SASStatusPacket(version: version, link: link, audio: audio)
        if let stream = playout.currentStreamId {
            let s = playout.stats
            status.audioStatus = SASStatusPacket.AudioStatus(
                streamId: stream,
                a: UInt32(clamping: s.concealedSamples),
                b: UInt16(truncatingIfNeeded: s.playoutStarts),
                c: UInt16(truncatingIfNeeded: s.framesConcealed + s.silentFrames),
                d: 0
            )
        }
        if version >= 44 {
            status.fecStatus = [fec.recoveredCount, 0, fec.codedCount, stats.badDatagrams, stats.lateRecovered]
                .map { UInt16(truncatingIfNeeded: $0) }
        }
        if version >= 45, let retry = fec.retryRequest() {
            status.fecRetry = retry
            stats.retryRequests += 1
        }
        return status
    }
}
