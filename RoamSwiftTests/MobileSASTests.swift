import Foundation
import Testing
@testable import Roam

private final class FixtureToken {}

/// A trimmed capture: TV-to-receiver and receiver-to-TV datagrams with their
/// relative times. Record layout: u8 direction (0 from the TV), u32 microseconds, u16 length, bytes.
private struct SASCapture {
    struct Record {
        var fromTV: Bool
        var microseconds: Int64
        var bytes: [UInt8]
    }

    let records: [Record]

    init(_ name: String) throws {
        let url = try #require(Bundle(for: FixtureToken.self).url(forResource: name, withExtension: "bin"))
        let data = [UInt8](try Data(contentsOf: url))
        var records: [Record] = []
        var i = 0
        while i + 7 <= data.count {
            let us = Int64(data[i + 1]) | Int64(data[i + 2]) << 8 | Int64(data[i + 3]) << 16 | Int64(data[i + 4]) << 24
            let length = Int(data[i + 5]) | Int(data[i + 6]) << 8
            records.append(Record(fromTV: data[i] == 0, microseconds: us, bytes: Array(data[i + 7 ..< i + 7 + length])))
            i += 7 + length
        }
        self.records = records
    }

    var tvDatagrams: [[UInt8]] { records.filter(\.fromTV).map(\.bytes) }
    var phoneDatagrams: [[UInt8]] { records.filter { !$0.fromTV }.map(\.bytes) }

    /// Systematic symbols of every audio packet the capture holds.
    func symbols() throws -> [UInt32: [UInt8]] {
        var symbols: [UInt32: [UInt8]] = [:]
        for bytes in tvDatagrams {
            let packet = try SASDataPacket(bytes)
            if let length = packet.systematicLength, packet.audioHeader != nil {
                symbols[packet.audioNo] = SASFec.systematicSymbol(bytes, length: length)
            }
        }
        return symbols
    }
}

private func hex(_ s: String) -> [UInt8] {
    let clean = s.filter(\.isHexDigit)
    var out: [UInt8] = []
    var i = clean.startIndex
    while i < clean.endIndex {
        let j = clean.index(i, offsetBy: 2)
        out.append(UInt8(clean[i ..< j], radix: 16)!)
        i = j
    }
    return out
}

private final class CountingSink: SASOutputSink {
    var samples: [Int64: Float] = [:]
    var written = 0
    var nonSilentFrames = 0

    func write(_ interleaved: ArraySlice<Float>, at position: Int64) {
        written += interleaved.count / 2
        if interleaved.contains(where: { abs($0) > 1e-4 }) {
            nonSilentFrames += 1
        }
    }
}

private final class RecordingSink: SASOutputSink {
    var left: [Int64: Float] = [:]

    func write(_ interleaved: ArraySlice<Float>, at position: Int64) {
        var p = position
        var i = interleaved.startIndex
        while i < interleaved.endIndex {
            left[p] = interleaved[i]
            p += 1
            i += 2
        }
    }
}

/// Decodes a payload `[v]` to a frame of constant value `v`.
private final class FakeDecoder: SASFrameDecoder {
    var decoded: [UInt8] = []
    func decode(_ payload: [UInt8]) -> [Float]? {
        decoded.append(payload[0])
        return [Float](repeating: Float(payload[0]), count: SAS.frameSamples * SAS.channels)
    }

    func conceal() -> [Float] { [Float](repeating: -1, count: SAS.frameSamples * SAS.channels) }
    func reset() {}
}

struct MobileSASWireTests {
    @Test func parsesEveryCapturedDatagram() throws {
        for name in ["sas-session-2026", "sas-programme-2024"] {
            let capture = try SASCapture(name)
            var audio = 0
            var fec = 0
            for bytes in capture.tvDatagrams {
                let packet = try SASDataPacket(bytes)
                #expect(packet.version == 45)
                if let header = packet.audioHeader {
                    audio += 1
                    #expect(header.frameSamples == 480)
                    #expect(packet.sync.count == 1)
                    #expect(packet.sync.first?.receiverId == 0xFF)
                    #expect(packet.systematicLength != nil)
                    if header.hasAudio, let payload = packet.payload {
                        #expect(payload.first == 0xF4)
                    }
                }
                if packet.directFec != nil { fec += 1 }
            }
            #expect(audio > 90)
            #expect(fec > 90)
        }
    }

    @Test func statusDatagramsRoundTripByteExact() throws {
        var count = 0
        for name in ["sas-session-2026", "sas-programme-2024"] {
            for bytes in try SASCapture(name).phoneDatagrams {
                let status = try SASStatusPacket(bytes)
                #expect(status.serialize() == bytes)
                count += 1
            }
        }
        #expect(count == 150)
    }

    /// Verbatim v3 datagrams from the session spec, section 2.4.
    @Test func buildsSpecExampleStatusAndKeepalives() throws {
        let status = SASStatusPacket(
            version: 45,
            link: SASAckWindow(mask: 0, highest: 1),
            audio: SASAckWindow(mask: 0, highest: 1),
            audioStatus: .init(streamId: 0x9AE0_35B2, a: 0, b: 0, c: 0, d: 0),
            audioTiming: .init(resamplerOffset: -1600, playoutPositionAtRx: 0x2D3E, ageSamples: 10, refLinkSeq: 1),
            fecStatus: [0, 0, 0, 0, 0]
        )
        #expect(status.serialize() == hex("""
        2d 0000000000000000 01000000 0000000000000000 01000000 4c
        0e b235e09a 00000000 0000 0000 0000
        26 c0f9ffffffff 3e2d000000000000 0000000000000000 0000000000000000 0a000000 01000000
        0a 0000 0000 0000 0000 0000
        """))

        let keepalive = hex("2d ffffffffffffe77f db000000 ffffffffffffffff 6b000000 40 0a 1000 0000 5000 0000 0100")
        #expect(try SASStatusPacket(keepalive).serialize() == keepalive)
        let nack = hex("""
        2d 01feffffffe79fe1 a3020000 f0ffffffffffffff 4f010000 c0 01 0a 3200 0000 eb00 0000 0300
        0e 47010000 f0000000000000000000
        """)
        let parsed = try SASStatusPacket(nack)
        let wanted: [UInt32] = [331, 332, 333, 334]
        #expect(parsed.fecRetry?.packets == wanted)
        #expect(parsed.serialize() == nack)
    }

    @Test func ackWindowFollowsSpecExamples() {
        var w = SASAckWindow()
        w.ack(1)
        #expect(w.mask == 0 && w.highest == 1)
        w.ack(2)
        #expect(w.mask == 1 && w.highest == 2)
        var v = SASAckWindow()
        for n in UInt32(1) ... 10 {
            v.ack(n)
        }
        v.ack(17)
        #expect(v.highest == 17 && v.mask == 0xFFC0)
        v.ack(12)
        #expect(v.mask == 0xFFC0 | 1 << 4)
        v.ack(200)
        #expect(v.mask == 0 && v.highest == 200)
    }

    /// The official receiver's ACK windows, replayed against a clean capture.
    /// Its status for link packet N is often captured after N + 1 arrived, so
    /// each one is compared with the windows as they stood right after N.
    @Test func ackWindowsMatchOfficialReceiver() throws {
        let capture = try SASCapture("sas-session-2026")
        let receiver = SASReceiver(decoder: FakeDecoder())
        let sink = CountingSink()
        var after: [UInt32: (SASAckWindow, SASAckWindow)] = [:]
        var compared = 0
        var matched = 0
        for record in capture.records {
            if record.fromTV {
                _ = receiver.receive(record.bytes, rxUs: record.microseconds, nowUs: record.microseconds, renderPosition: nil, sink: sink)
                after[receiver.link.highest] = (receiver.link, receiver.audio)
            } else {
                let status = try SASStatusPacket(record.bytes)
                guard let ours = after[status.link.highest] else { continue }
                compared += 1
                if status.link == ours.0, status.audio == ours.1 { matched += 1 }
            }
        }
        #expect(compared >= 125)
        #expect(matched == compared, "matched \(matched) of \(compared)")
    }

    @Test func recoveredPrefixParsesWithoutSyncOrFec() throws {
        let capture = try SASCapture("sas-programme-2024")
        let datagrams = capture.tvDatagrams
        let bytes = try #require(datagrams.first { ((try? SASDataPacket($0))?.payload?.count ?? 0) > 300 })
        let full = try SASDataPacket(bytes)
        let prefix = Array(bytes[0 ..< full.systematicLength!])
        let recovered = try SASDataPacket(prefix, recovered: true)
        #expect(recovered.audioHeader == full.audioHeader)
        #expect(recovered.payload == full.payload)
        #expect(recovered.sync.isEmpty)
        #expect(throws: SASParseError.self) { try SASDataPacket(prefix) }
    }

    @Test func rejectsBadVersionAndShortDatagrams() {
        #expect(throws: SASParseError.badVersion(42)) { try SASDataPacket([42] + [UInt8](repeating: 0, count: 12)) }
        #expect(throws: SASParseError.tooShort) { try SASDataPacket([45, 0, 0]) }
    }
}

struct MobileSASFecTests {
    @Test func fieldTablesMatchLibSAS() {
        for a in 1 ..< 16 {
            #expect(SASFec.mul[a][Int(SASFec.inverse[a])] == 1)
            #expect(SASFec.mul[1][a] == UInt8(a))
        }
        #expect(SASFec.mul[2][8] == 3)
    }

    /// Section 2.4 worked example: P = 1, format 5, no offsets, coefficient 8.
    @Test func specWorkedExample() throws {
        let terms = SASFec.coefficients(newest: 1, offsets: [0, 0, 0, 0], format: 5)
        #expect(terms.count == 1 && terms[0].packet == 1 && terms[0].coefficient == 8)
        #expect(SASFec.scale([0x1D, 0x00, 0x2D], 8) == [0x82, 0x00, 0x32])
        let datagrams = try SASCapture("sas-session-2026").tvDatagrams
        let first = try #require(datagrams.first { (try? SASDataPacket($0))?.directFec?.newest == 3270 })
        #expect(try SASDataPacket(first).directFec?.format == 5)
    }

    @Test func everyCapturedFecPacketReEncodes() throws {
        for (name, minimum) in [("sas-session-2026", 150), ("sas-programme-2024", 50)] {
            let capture = try SASCapture(name)
            let symbols = try capture.symbols()
            var verified = 0
            for bytes in capture.tvDatagrams {
                guard let fec = try SASDataPacket(bytes).directFec,
                      var encoded = SASFec.encode(fec.coefficients, symbols: symbols)
                else { continue }
                if encoded.count < fec.payload.count {
                    encoded += [UInt8](repeating: 0, count: fec.payload.count - encoded.count)
                }
                #expect(Array(encoded.prefix(fec.payload.count)) == fec.payload, "\(name) P=\(fec.newest)")
                #expect(encoded.dropFirst(fec.payload.count).allSatisfy { $0 == 0 })
                verified += 1
            }
            #expect(verified >= minimum, "\(name): \(verified)")
        }
    }

    @Test func recoversEverySingleErasure() throws {
        let capture = try SASCapture("sas-session-2026")
        let symbols = try capture.symbols()
        var tried = 0
        for bytes in capture.tvDatagrams {
            guard let fec = try SASDataPacket(bytes).directFec else { continue }
            let terms = fec.coefficients
            guard terms.count >= 2, terms.allSatisfy({ symbols[$0.packet] != nil }) else { continue }
            for lost in terms.map(\.packet) {
                let decoder = SASFecDecoder()
                for term in terms where term.packet != lost {
                    _ = decoder.addSystematic(term.packet, symbol: symbols[term.packet]!)
                }
                let recovered = decoder.addCoded(fec)
                let symbol = symbols[lost]!
                #expect(recovered == [.init(packet: lost, datagram: Array(symbol[2...]))])
                tried += 1
            }
        }
        #expect(tried > 500)
    }

    /// Rate 1/2 over five packets repairs two adjacent losses from the stream itself.
    @Test func recoversBurstLossesInStream() throws {
        let capture = try SASCapture("sas-programme-2024")
        let symbols = try capture.symbols()
        for (first, count) in [(UInt32(2300), 1), (2320, 2), (2340, 2), (2360, 3)] {
            let lost = Set((0 ..< count).map { first + UInt32($0) })
            guard lost.allSatisfy({ symbols[$0] != nil }) else { continue }
            let decoder = SASFecDecoder()
            var recovered: [UInt32: [UInt8]] = [:]
            for bytes in capture.tvDatagrams {
                let packet = try SASDataPacket(bytes)
                if let length = packet.systematicLength, packet.audioHeader != nil, !lost.contains(packet.audioNo) {
                    for r in decoder.addSystematic(packet.audioNo, symbol: SASFec.systematicSymbol(bytes, length: length)) {
                        recovered[r.packet] = r.datagram
                    }
                }
                if let fec = packet.directFec {
                    for r in decoder.addCoded(fec) {
                        recovered[r.packet] = r.datagram
                    }
                }
            }
            if count <= 2 {
                for n in lost {
                    #expect(recovered[n] == Array(symbols[n]![2...]), "burst at \(first) len \(count), packet \(n)")
                }
            }
        }
    }

    @Test func retryRequestNamesTheGap() {
        let decoder = SASFecDecoder()
        for n in UInt32(100) ... 104 {
            _ = decoder.addSystematic(n, symbol: [10, 0] + [UInt8](repeating: UInt8(n), count: 10))
        }
        for n in UInt32(108) ... 110 {
            _ = decoder.addSystematic(n, symbol: [10, 0] + [UInt8](repeating: UInt8(n), count: 10))
        }
        let retry = decoder.retryRequest()
        #expect(retry?.base == 100)
        #expect(retry?.packets == [105, 106, 107])
    }
}

struct MobileSASPlayoutTests {
    private func header(_ ts: Int64, stream: UInt32 = 7, flags: UInt8 = 0x09) -> SASAudioHeader {
        SASAudioHeader(timestamp: ts, streamId: stream, frameUnits: 0x1E, flags: flags)
    }

    private let sync = SASSyncEntry(offset: -1000, rate: 0, receiverId: 0xFF)

    @Test func keepsRingSortedByTimestamp() {
        let playout = SASPlayout(decoder: FakeDecoder())
        for (n, ts) in [(UInt32(1), Int64(0)), (3, 960), (2, 480), (5, 1920), (4, 1440)] {
            playout.receive(audioNo: n, header: header(ts), sync: nil, payload: [UInt8(n)])
        }
        #expect(playout.ring.map(\.timestamp) == [0, 480, 960, 1440, 1920])
    }

    @Test func staysSilentUntilSynchronised() {
        let playout = SASPlayout(decoder: FakeDecoder())
        let sink = RecordingSink()
        playout.receive(audioNo: 1, header: header(0), sync: SASSyncEntry(offset: SASSyncEntry.notSynchronised, rate: 0, receiverId: 0xFF), payload: [1])
        playout.fill(renderPosition: 0, into: sink)
        #expect(sink.left.isEmpty)
    }

    @Test func playsEachTimestampAtItsOutputSample() {
        let decoder = FakeDecoder()
        let playout = SASPlayout(decoder: decoder)
        let sink = RecordingSink()
        for n in 0 ..< 10 {
            playout.receive(audioNo: UInt32(n + 1), header: header(Int64(n) * 480), sync: sync, payload: [UInt8(n + 1)])
        }
        // Output sample W carries sender timestamp W - 1000.
        for r in stride(from: Int64(1000), through: 5000, by: 100) {
            playout.fill(renderPosition: r, into: sink)
        }
        #expect(sink.left[1000] == 1)
        #expect(sink.left[1479] == 1)
        #expect(sink.left[1480] == 2)
        #expect(sink.left[1000 + 4 * 480 + 7] == 5)
        #expect(decoder.decoded == decoder.decoded.sorted())
    }

    @Test func dropsLatePacketsAndConcealsTheGap() {
        let playout = SASPlayout(decoder: FakeDecoder())
        let sink = RecordingSink()
        for n in [0, 1, 3, 4, 5, 6, 7, 8] {
            playout.receive(audioNo: UInt32(n + 1), header: header(Int64(n) * 480), sync: sync, payload: [UInt8(n + 1)])
        }
        for r in stride(from: Int64(1000), through: 3500, by: 100) {
            playout.fill(renderPosition: r, into: sink)
        }
        #expect(sink.left[1000 + 2 * 480] == -1)
        #expect(sink.left[1000 + 3 * 480] == 4)
        let accepted = playout.receive(audioNo: 3, header: header(960), sync: sync, payload: [3])
        #expect(!accepted)
        #expect(playout.stats.latePackets == 1)
    }

    @Test func resetsOnNewStreamAndDropsThePreviousOne() {
        let playout = SASPlayout(decoder: FakeDecoder())
        playout.receive(audioNo: 1, header: header(0, stream: 1), sync: sync, payload: [1])
        playout.receive(audioNo: 2, header: header(480, stream: 2), sync: sync, payload: [2])
        #expect(playout.currentStreamId == 2)
        #expect(playout.ring.count == 1)
        #expect(!playout.receive(audioNo: 3, header: header(960, stream: 1), sync: sync, payload: [3]))
        #expect(playout.stats.staleStreamPackets == 1)
    }

    @Test func silenceMarkersCarryNoPayload() {
        let playout = SASPlayout(decoder: FakeDecoder())
        playout.receive(audioNo: 1, header: header(0, flags: 0x0D), sync: sync, payload: nil)
        #expect(playout.ring.first?.payload == nil)
    }

    @Test func algorithmicDelayPlaysEarlier() {
        let playout = SASPlayout(decoder: FakeDecoder())
        playout.algorithmicDelay = 480
        let sink = RecordingSink()
        for n in 0 ..< 6 {
            playout.receive(audioNo: UInt32(n + 1), header: header(Int64(n) * 480), sync: sync, payload: [UInt8(n + 1)])
        }
        playout.fill(renderPosition: 1000, into: sink)
        #expect(sink.left[1000] == 2)
    }

    @Test func negativeRateConsumesInputFaster() {
        let playout = SASPlayout(decoder: FakeDecoder())
        let fast = SASSyncEntry(offset: -1000, rate: -10000, receiverId: 0xFF)
        let sink = RecordingSink()
        for n in 0 ..< 300 {
            playout.receive(audioNo: UInt32(n + 1), header: header(Int64(n) * 480), sync: fast, payload: [UInt8(n % 200 + 1)])
        }
        for r in stride(from: Int64(1000), through: 120_000, by: 480) {
            playout.fill(renderPosition: r, into: sink)
        }
        // 1000 ppm over about 120000 samples is about 120 extra input samples.
        #expect(playout.resamplerOffset < SASPlayout.resamplerBaseOffset - 10000)
        #expect(playout.resamplerOffset > SASPlayout.resamplerBaseOffset - 14000)
    }
}

struct MobileSASReceiverTests {
    @Test func versionGatesFecMessages() throws {
        for (version, expected) in [(UInt8(43), [false, false]), (44, [true, false]), (45, [true, true])] {
            let receiver = SASReceiver(decoder: FakeDecoder())
            let sink = CountingSink()
            var bytes = try SASCapture("sas-session-2026").tvDatagrams[0]
            bytes[0] = version
            let reply = try #require(receiver.receive(bytes, rxUs: 0, nowUs: 0, renderPosition: 100, sink: sink).first)
            let status = try SASStatusPacket(reply)
            #expect(status.version == version)
            #expect((status.fecStatus != nil) == expected[0])
            #expect(status.audioStatus != nil && status.audioTiming != nil)
        }
    }

    @Test func fastStartThenRateLimitedThenKeepalive() throws {
        let capture = try SASCapture("sas-session-2026")
        let receiver = SASReceiver(decoder: FakeDecoder())
        let sink = CountingSink()
        var sent = 0
        for bytes in capture.tvDatagrams.prefix(26) {
            sent += receiver.receive(bytes, rxUs: 1000, nowUs: 1000, renderPosition: 100, sink: sink).count
        }
        #expect(sent == 26)
        #expect(receiver.receive(capture.tvDatagrams[26], rxUs: 2000, nowUs: 2000, renderPosition: 100, sink: sink).isEmpty)
        #expect(receiver.receive(capture.tvDatagrams[27], rxUs: 50000, nowUs: 50000, renderPosition: 100, sink: sink).count == 1)
        #expect(receiver.tick(nowUs: 200_000, renderPosition: 100, sink: sink).isEmpty)
        let keepaliveBytes = try #require(receiver.tick(nowUs: 250_002, renderPosition: 100, sink: sink).first)
        let keepalive = try SASStatusPacket(keepaliveBytes)
        #expect(keepalive.audioStatus == nil && keepalive.audioTiming == nil && keepalive.fecStatus != nil)
    }

    @Test func timingReportsRenderPositionAtArrival() throws {
        let receiver = SASReceiver(decoder: FakeDecoder())
        let bytes = try SASCapture("sas-session-2026").tvDatagrams[0]
        let out = receiver.receive(bytes, rxUs: 10000, nowUs: 11000, renderPosition: 5000, sink: CountingSink())
        let first = try #require(out.first)
        let timing = try #require(try SASStatusPacket(first).audioTiming)
        #expect(timing.ageSamples == 48)
        #expect(timing.playoutPositionAtRx == 5000 - 48)
        #expect(timing.refLinkSeq == 6658)
        #expect(timing.resamplerOffset == -1600)
    }

    /// Replays real programme audio with the render clock the official receiver
    /// reported, through the real Opus decoder.
    @Test func replayDecodesProgrammeAudio() throws {
        let capture = try SASCapture("sas-programme-2024")
        let decoder = try #require(SASOpusDecoder())
        let receiver = SASReceiver(decoder: decoder)
        let sink = CountingSink()
        var renderBase: Int64?
        var lastTick: Int64 = 0
        var captured = Set<UInt32>()
        func render(_ us: Int64) -> Int64? { renderBase.map { $0 + us * 48 / 1000 } }
        for record in capture.records {
            while lastTick + 5000 < record.microseconds {
                lastTick += 5000
                _ = receiver.tick(nowUs: lastTick, renderPosition: render(lastTick), sink: sink)
            }
            if record.fromTV {
                let packet = try SASDataPacket(record.bytes)
                if packet.audioHeader != nil { captured.insert(packet.audioNo) }
                _ = receiver.receive(record.bytes, rxUs: record.microseconds, nowUs: record.microseconds, renderPosition: render(record.microseconds), sink: sink)
            } else if let timing = try SASStatusPacket(record.bytes).audioTiming, timing.playoutPositionAtRx >= 0 {
                renderBase = timing.playoutPositionAtRx + Int64(timing.ageSamples) - record.microseconds * 48 / 1000
            }
        }
        let end = capture.records.last!.microseconds
        while lastTick < end + 2_000_000 {
            lastTick += 5000
            _ = receiver.tick(nowUs: lastTick, renderPosition: render(lastTick), sink: sink)
        }
        // The same datagrams through a bare decoder name the packets FEC can rebuild.
        let fec = SASFecDecoder()
        var rebuilt = Set<UInt32>()
        for bytes in capture.tvDatagrams {
            let packet = try SASDataPacket(bytes)
            if let length = packet.systematicLength, packet.audioHeader != nil {
                rebuilt.formUnion(fec.addSystematic(packet.audioNo, symbol: SASFec.systematicSymbol(bytes, length: length)).map(\.packet))
            }
            if let header = packet.directFec {
                rebuilt.formUnion(fec.addCoded(header).map(\.packet))
            }
        }
        let lo = captured.min()!
        let hi = captured.max()!
        let missing = Set((lo ... hi).filter { !captured.contains($0) })
        let unrecovered = missing.subtracting(rebuilt).count
        let stats = receiver.stats
        #expect(stats.badDatagrams == 0)
        #expect(stats.syncValid)
        #expect(stats.recovered == rebuilt.count)
        #expect(missing.intersection(rebuilt).count >= missing.count * 3 / 4, "rebuilt \(missing.intersection(rebuilt).count) of \(missing.count)")
        let playout = receiver.playout.stats
        #expect(playout.latePackets == 0 && stats.lateRecovered == 0)
        #expect(playout.framesDecoded >= captured.count + missing.intersection(rebuilt).count)
        // Three more for the fade-out after the capture ends.
        #expect(playout.framesConcealed <= max(0, unrecovered) + playout.latePackets + 3, "unrecovered \(unrecovered)")
        #expect(sink.nonSilentFrames > 50)
    }
}

/// Runs only with `TEST_RUNNER_SAS_LIVE_TV=<tv ip>` in xcodebuild's environment:
/// streams from a real TV through the app's own ECP client and checks teardown.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SAS_LIVE_TV"] != nil), .serialized)
struct MobileSASLiveTests {
    private func destinations(_ client: ECPWebsocketClient) async throws -> String {
        let result = try await client.sendCommand(.queryDeviceCapabilities(Roam.QueryAudioDevice(requestId: "")))
        guard case let .base(response) = result, let data = response.contentData else { return "" }
        return try XMLStreamDecoder().decode(AudioDevice.self, from: data).globalInfo.destinationList ?? ""
    }

    @Test func streamsThenRestoresTheTVSpeakers() async throws {
        let tv = try #require(ProcessInfo.processInfo.environment["SAS_LIVE_TV"])
        let location = "http://\(tv):8060/"
        let client = ECPWebsocketClient(location: URL(string: location)!)
        await client.start()
        #expect(await client.supportsMobileSAS())
        let task = Task { try await listenContinually(ecpSession: client, location: location, rtcpPort: nil) }
        try await Task.sleep(for: .seconds(6))
        let during = try await destinations(client)
        task.cancel()
        let result = await task.result
        try await Task.sleep(for: .milliseconds(500))
        let after = try await destinations(client)
        await client.shutdown()
        #expect(during == "mobile-sas")
        #expect(!after.contains("mobile-sas"), "after: \(after)")
        if case let .failure(error) = result {
            #expect(error is CancellationError, "\(error)")
        }
    }
}
