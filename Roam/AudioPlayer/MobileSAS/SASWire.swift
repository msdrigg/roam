import Foundation

/// Roku "mobile SAS" private listening (the official app's LibSAS
/// `SimpleAudioV2` receiver). Everything on the wire is little-endian.
enum SAS {
    static let minVersion: UInt8 = 43
    static let maxVersion: UInt8 = 45
    static let sampleRate = 48000
    static let channels = 2
    static let frameSamples = 480
    /// LibSAS reads into an 885-byte buffer, so longer datagrams are truncated.
    static let maxDatagram = 885

    /// Header ids, numbered 7 per presence byte (bit `i` of byte `k` is id `7k + i`).
    /// The data-path spec numbers them 8 per byte; the bit positions are the same.
    enum DataID {
        static let audioHeader = 0
        static let audioPayload = 1
        static let sfxHeader = 2
        static let sfxPayload = 3
        static let syncHeader = 4
        static let sfxSyncHeader = 5
        static let groupFec = 9
        static let directFec = 13
    }

    enum StatusID {
        static let audioStatus = 2
        static let audioTiming = 3
        static let fecStatus = 6
        static let fecRetry = 7
    }
}

enum SASParseError: Error, Equatable {
    case tooShort
    case badVersion(UInt8)
    case truncated(id: Int)
    case badAudioHeader
    case badSyncHeader
}

struct SASByteReader {
    let bytes: [UInt8]
    var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw SASParseError.tooShort }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint(_ size: Int) throws -> UInt64 {
        guard remaining >= size else { throw SASParseError.tooShort }
        var value: UInt64 = 0
        for i in 0 ..< size {
            value |= UInt64(bytes[offset + i]) << (8 * i)
        }
        offset += size
        return value
    }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw SASParseError.tooShort }
        defer { offset += count }
        return Array(bytes[offset ..< offset + count])
    }

    /// One byte below 0x80, or two bytes `(b0 & 0x7f) | b1 << 7`.
    mutating func varint() throws -> Int {
        let first = Int(try u8())
        guard first & 0x80 != 0 else { return first }
        return (first & 0x7F) | Int(try u8()) << 7
    }

    /// Header presence set: 7 ids per byte, bit 7 means another byte follows.
    mutating func idSet() throws -> [Int] {
        var ids: [Int] = []
        var k = 0
        while true {
            let byte = try u8()
            for bit in 0 ..< 7 where byte >> bit & 1 == 1 {
                ids.append(7 * k + bit)
            }
            k += 1
            if byte & 0x80 == 0 { return ids }
        }
    }
}

struct SASByteWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 128) {
        bytes.reserveCapacity(capacity)
    }

    mutating func u8(_ v: UInt8) { bytes.append(v) }

    mutating func uint(_ v: UInt64, size: Int) {
        for i in 0 ..< size {
            bytes.append(UInt8(truncatingIfNeeded: v >> (8 * i)))
        }
    }

    mutating func u16(_ v: UInt16) { uint(UInt64(v), size: 2) }
    mutating func u32(_ v: UInt32) { uint(UInt64(v), size: 4) }
    mutating func u64(_ v: UInt64) { uint(v, size: 8) }
    mutating func i48(_ v: Int64) { uint(UInt64(bitPattern: v), size: 6) }
    mutating func i64(_ v: Int64) { uint(UInt64(bitPattern: v), size: 8) }
    mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }

    /// LibSAS writes `0x80` for every byte but the last, then ORs the bits in.
    mutating func idSet(_ ids: [Int]) {
        let count = (ids.max() ?? 0) / 7 + 1
        var set = [UInt8](repeating: 0x80, count: count)
        set[count - 1] = 0
        for id in ids {
            set[id / 7] |= 1 << UInt8(id % 7)
        }
        append(set)
    }
}

extension Int64 {
    /// Sign-extends a 48-bit two's complement value.
    init(int48 raw: UInt64) {
        let masked = raw & 0xFFFF_FFFF_FFFF
        self = masked & 0x8000_0000_0000 != 0 ? Int64(bitPattern: masked | 0xFFFF_0000_0000_0000) : Int64(masked)
    }
}

/// Cumulative ACK window shared by the link and audio sequence numbers.
/// Bit `k` of `mask` means packet `highest - 1 - k` was received.
struct SASAckWindow: Equatable {
    var mask: UInt64 = 0
    var highest: UInt32 = 0

    mutating func ack(_ n: UInt32) {
        if n > highest {
            let d = n - highest
            if highest != 0 {
                mask = d > 64 ? 0 : ((mask << 1) | 1) << (d - 1)
            }
            highest = n
        } else if n < highest {
            let d = highest - n
            if d <= 64 {
                mask |= 1 << (d - 1)
            }
        }
    }

    mutating func reset() {
        self = SASAckWindow()
    }
}
