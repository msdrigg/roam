import Foundation

/// Sliding-window random linear erasure code over GF(16) (LibSAS `ConvolutionalFec`).
/// Each byte holds two independent 4-bit symbols; addition is XOR.
enum SASFec {
    /// GF(2^4) with reduction polynomial x^4 + x + 1.
    static let mul: [[UInt8]] = (0 ..< 16).map { a in
        (0 ..< 16).map { b in
            var r = 0
            for i in 0 ..< 4 where b >> i & 1 == 1 {
                r ^= a << i
            }
            for i in stride(from: 7, through: 4, by: -1) where r >> i & 1 == 1 {
                r ^= 0x13 << (i - 4)
            }
            return UInt8(r)
        }
    }

    static let inverse: [UInt8] = [0, 1, 9, 14, 13, 11, 7, 6, 15, 2, 12, 5, 10, 4, 3, 8]

    /// Byte-wise lookup for multiplying both nibbles of a byte by `c`.
    static let byteMul: [[UInt8]] = (0 ..< 16).map { c in
        (0 ..< 256).map { b in mul[c][b & 15] | mul[c][b >> 4] << 4 }
    }

    /// `[format - 5][P % 8][Q % 8]`, copied from LibSAS.
    static let coefficientTable: [[[UInt8]]] = [
        [[3, 1, 6, 5, 1, 2, 14, 6], [13, 8, 7, 7, 6, 8, 8, 5], [2, 6, 13, 2, 1, 7, 8, 15], [3, 12, 12, 10, 10, 1, 11, 8],
         [15, 1, 15, 3, 12, 13, 14, 1], [6, 12, 12, 5, 6, 15, 11, 15], [10, 6, 14, 4, 7, 4, 14, 7], [7, 6, 10, 3, 13, 9, 3, 1]],
        [[10, 5, 12, 3, 3, 7, 6, 14], [2, 2, 13, 14, 13, 2, 8, 5], [5, 11, 4, 7, 2, 6, 14, 2], [3, 6, 1, 6, 13, 2, 13, 7],
         [3, 10, 7, 1, 10, 1, 8, 4], [13, 14, 8, 1, 6, 6, 15, 8], [5, 5, 9, 11, 6, 5, 1, 6], [5, 10, 8, 7, 14, 13, 11, 14]],
        [[2, 14, 14, 10, 9, 11, 4, 7], [15, 9, 11, 13, 4, 2, 4, 9], [5, 2, 6, 2, 6, 7, 2, 5], [5, 5, 11, 3, 8, 15, 13, 3],
         [13, 13, 3, 7, 7, 15, 4, 11], [14, 8, 13, 8, 7, 1, 4, 14], [1, 10, 15, 14, 6, 8, 10, 4], [2, 13, 12, 3, 11, 10, 12, 6]],
        [[13, 10, 15, 11, 14, 8, 3, 15], [10, 5, 5, 12, 11, 11, 14, 9], [3, 14, 9, 12, 9, 7, 1, 14], [13, 1, 10, 13, 2, 3, 15, 3],
         [5, 6, 2, 1, 14, 10, 13, 5], [13, 11, 8, 7, 12, 3, 9, 12], [9, 11, 1, 3, 4, 12, 15, 3], [15, 6, 4, 7, 14, 14, 3, 13]],
        [[3, 3, 7, 9, 5, 11, 1, 2], [1, 2, 3, 15, 4, 2, 9, 15], [6, 6, 2, 14, 15, 10, 8, 6], [7, 10, 15, 8, 13, 5, 5, 8],
         [7, 10, 1, 7, 8, 12, 13, 11], [12, 3, 8, 2, 3, 7, 3, 4], [15, 11, 2, 14, 5, 2, 10, 3], [1, 2, 2, 2, 6, 3, 8, 6]],
        [[13, 8, 9, 2, 6, 10, 5, 6], [2, 4, 15, 8, 6, 10, 6, 2], [12, 8, 9, 9, 7, 12, 12, 1], [9, 14, 8, 3, 13, 5, 15, 13],
         [10, 11, 10, 2, 14, 6, 13, 14], [13, 15, 8, 1, 10, 10, 14, 1], [7, 2, 8, 2, 9, 11, 6, 9], [5, 15, 2, 8, 12, 2, 14, 11]],
        [[7, 4, 2, 3, 6, 9, 10, 7], [7, 6, 12, 13, 5, 8, 5, 14], [5, 6, 2, 6, 6, 1, 4, 8], [14, 5, 4, 9, 3, 14, 7, 1],
         [9, 4, 5, 8, 11, 3, 6, 11], [15, 13, 10, 11, 10, 6, 4, 2], [2, 3, 4, 5, 15, 8, 1, 5], [3, 8, 3, 1, 6, 14, 6, 12]],
    ]

    static func coefficients(newest p: UInt32, offsets: [UInt8], format: UInt8) -> [(packet: UInt32, coefficient: UInt8)] {
        if format == 2 {
            var result = [(p, UInt8(1))]
            for o in offsets {
                if o == 0 { break }
                result.append((p &- UInt32(o), 1))
            }
            return result
        }
        guard (5 ... 11).contains(format) else { return [(p, 0)] }
        let table = coefficientTable[Int(format) - 5][Int(p & 7)]
        var result = [(p, table[Int(p & 7)])]
        for o in offsets {
            if o == 0 { break }
            let q = p &- UInt32(o)
            result.append((q, table[Int(q & 7)]))
        }
        return result
    }

    /// `u16le(len) ++ packet[0 ..< len]`, the byte string the code protects.
    static func systematicSymbol(_ datagram: [UInt8], length: Int) -> [UInt8] {
        [UInt8(length & 0xFF), UInt8(length >> 8)] + datagram[0 ..< length]
    }

    /// `dst ^= c * src`, extending `dst` with zeros when `src` is longer.
    static func multiplyAdd(_ dst: inout [UInt8], _ src: [UInt8], _ c: UInt8) {
        guard c != 0 else { return }
        if dst.count < src.count {
            dst.append(contentsOf: repeatElement(0, count: src.count - dst.count))
        }
        let table = byteMul[Int(c)]
        dst.withUnsafeMutableBufferPointer { d in
            src.withUnsafeBufferPointer { s in
                for i in 0 ..< s.count {
                    d[i] ^= table[Int(s[i])]
                }
            }
        }
    }

    static func scale(_ src: [UInt8], _ c: UInt8) -> [UInt8] {
        let table = byteMul[Int(c)]
        return src.map { table[Int($0)] }
    }

    /// The coded payload a sender would emit for `symbols` (used by tests).
    static func encode(_ terms: [(packet: UInt32, coefficient: UInt8)], symbols: [UInt32: [UInt8]]) -> [UInt8]? {
        var out: [UInt8] = []
        for (packet, coefficient) in terms {
            guard let symbol = symbols[packet] else { return nil }
            multiplyAdd(&out, symbol, coefficient)
        }
        return out
    }
}

/// Incremental Gaussian elimination over a window of at most 80 packets
/// (`ConvolutionalFec::Decoder<80, 20, GF16>`). Rows are kept fully reduced, so
/// every pivot appears in exactly one row and a one-term row is a solution.
final class SASFecDecoder {
    struct Recovered: Equatable {
        var packet: UInt32
        /// The rebuilt datagram prefix (without the u16 length).
        var datagram: [UInt8]
    }

    private struct Row {
        var terms: [UInt32: UInt8]
        var buffer: [UInt8]
        var pivot: UInt32 { terms.keys.min()! }
    }

    static let window: UInt32 = 80

    private(set) var known: [UInt32: [UInt8]] = [:]
    private var rows: [Row] = []
    private(set) var newest: UInt32?

    private(set) var recoveredCount = 0
    private(set) var redundantCount = 0
    private(set) var codedCount = 0

    func reset() {
        known.removeAll()
        rows.removeAll()
        newest = nil
    }

    func isKnown(_ packet: UInt32) -> Bool {
        known[packet] != nil
    }

    func addSystematic(_ packet: UInt32, symbol: [UInt8]) -> [Recovered] {
        advance(to: packet)
        guard known[packet] == nil, inWindow(packet) else { return [] }
        return learn(packet, symbol, recovered: false)
    }

    func addCoded(_ header: SASFecHeader) -> [Recovered] {
        codedCount += 1
        var terms: [UInt32: UInt8] = [:]
        for (packet, coefficient) in header.coefficients {
            terms[packet, default: 0] ^= coefficient
        }
        terms = terms.filter { $0.value != 0 }
        guard let highest = terms.keys.max() else {
            redundantCount += 1
            return []
        }
        advance(to: highest)
        guard terms.keys.allSatisfy(inWindow) else {
            redundantCount += 1
            return []
        }
        var row = Row(terms: terms, buffer: header.payload)
        for (packet, coefficient) in row.terms {
            if let symbol = known[packet] {
                SASFec.multiplyAdd(&row.buffer, symbol, coefficient)
                row.terms[packet] = nil
            }
        }
        guard insert(row) else {
            redundantCount += 1
            return []
        }
        return resolve()
    }

    /// Packets the window still lacks: gaps between stored packets and unknowns
    /// referenced by stored rows, as a FecRetry body. Nil when nothing is missing.
    func retryRequest() -> SASStatusPacket.FecRetry? {
        guard let newest else { return nil }
        var missing = Set<UInt32>()
        if let oldest = known.keys.min() {
            var n = oldest
            while n != newest {
                if known[n] == nil { missing.insert(n) }
                n &+= 1
            }
        }
        for row in rows {
            missing.formUnion(row.terms.keys)
        }
        missing = missing.filter { known[$0] == nil }
        guard let first = missing.min() else { return nil }
        let base = min(known.keys.min() ?? first, first)
        var bitmap = [UInt8](repeating: 0, count: 10)
        for n in missing where n &- base < 80 {
            let i = Int(n &- base)
            bitmap[i / 8] |= 1 << UInt8(i % 8)
        }
        return SASStatusPacket.FecRetry(base: base, bitmap: bitmap)
    }

    private func inWindow(_ packet: UInt32) -> Bool {
        guard let newest else { return true }
        return newest &- packet < Self.window || packet &- newest < Self.window
    }

    private func advance(to packet: UInt32) {
        guard let current = newest else {
            newest = packet
            return
        }
        let ahead = packet &- current
        if ahead == 0 {
            return
        }
        if ahead >= 0x8000_0000 {
            // The sender restarted its numbering well below the window.
            if current &- packet > 1000 {
                reset()
                newest = packet
            }
            return
        }
        if ahead > 1000 {
            reset()
        }
        newest = packet
        known = known.filter { packet &- $0.key < Self.window }
        rows.removeAll { row in row.terms.keys.contains { packet &- $0 >= Self.window } }
    }

    /// Reduces `row` against every stored pivot, then removes its own pivot from
    /// the other rows. Returns false when the row adds nothing new.
    @discardableResult
    private func insert(_ newRow: Row) -> Bool {
        var row = newRow
        for other in rows {
            if let c = row.terms[other.pivot] {
                eliminate(&row, using: other, coefficient: c)
            }
        }
        guard !row.terms.isEmpty else { return false }
        let pivot = row.pivot
        let inversePivot = SASFec.inverse[Int(row.terms[pivot]!)]
        for i in rows.indices {
            if let c = rows[i].terms[pivot] {
                eliminate(&rows[i], using: row, factor: SASFec.mul[Int(c)][Int(inversePivot)])
            }
        }
        rows.append(row)
        return true
    }

    private func eliminate(_ row: inout Row, using other: Row, coefficient: UInt8) {
        let factor = SASFec.mul[Int(coefficient)][Int(SASFec.inverse[Int(other.terms[other.pivot]!)])]
        eliminate(&row, using: other, factor: factor)
    }

    private func eliminate(_ row: inout Row, using other: Row, factor: UInt8) {
        for (packet, c) in other.terms {
            let v = (row.terms[packet] ?? 0) ^ SASFec.mul[Int(factor)][Int(c)]
            row.terms[packet] = v == 0 ? nil : v
        }
        SASFec.multiplyAdd(&row.buffer, other.buffer, factor)
    }

    private func learn(_ packet: UInt32, _ symbol: [UInt8], recovered: Bool) -> [Recovered] {
        known[packet] = symbol
        for i in rows.indices {
            if let c = rows[i].terms.removeValue(forKey: packet) {
                SASFec.multiplyAdd(&rows[i].buffer, symbol, c)
            }
        }
        let previous = rows
        rows.removeAll()
        for row in previous where !row.terms.isEmpty {
            insert(row)
        }
        var out: [Recovered] = []
        if recovered {
            let length = Int(symbol[0]) | Int(symbol[1]) << 8
            out.append(Recovered(packet: packet, datagram: Array(symbol[2 ..< 2 + length])))
        }
        return out + resolve()
    }

    private func resolve() -> [Recovered] {
        var out: [Recovered] = []
        while let index = rows.firstIndex(where: { $0.terms.count == 1 }) {
            let row = rows.remove(at: index)
            let (packet, coefficient) = row.terms.first!
            let symbol = SASFec.scale(row.buffer, SASFec.inverse[Int(coefficient)])
            guard symbol.count >= 2 else { continue }
            let length = Int(symbol[0]) | Int(symbol[1]) << 8
            guard length <= symbol.count - 2, length >= 10 else { continue }
            recoveredCount += 1
            out += learn(packet, Array(symbol[0 ..< 2 + length]), recovered: true)
        }
        return out
    }
}
