import Foundation

/// A value in Apple's OPACK serialization, the payload format of Companion frames.
/// Dictionaries keep insertion order because the encoded bytes depend on it.
enum OPACKValue: Sendable, Hashable {
    case bool(Bool)
    case null
    case uuid(UUID)
    case int(Int64)
    case double(Double)
    case string(String)
    case data(Data)
    case array([OPACKValue])
    case dictionary([OPACKPair])

    subscript(key: String) -> OPACKValue? {
        guard case .dictionary(let pairs) = self else { return nil }
        return pairs.first { $0.key == .string(key) }?.value
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case .int(let v): return v
        case .double(let v): return Int64(exactly: v.rounded())
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    var dataValue: Data? {
        if case .data(let d) = self { return d }
        return nil
    }

    var pairs: [OPACKPair]? {
        if case .dictionary(let p) = self { return p }
        return nil
    }
}

struct OPACKPair: Sendable, Hashable {
    var key: OPACKValue
    var value: OPACKValue

    init(_ key: OPACKValue, _ value: OPACKValue) {
        self.key = key
        self.value = value
    }
}

extension OPACKValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(arrayLiteral elements: OPACKValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, OPACKValue)...) {
        self = .dictionary(elements.map { OPACKPair(.string($0.0), $0.1) })
    }
    init(nilLiteral: ()) { self = .null }
}

/// Port of pyatv/support/opack.py, including its back-reference table: every
/// non-trivial scalar is remembered and later repeats are written as an index.
enum OPACK {
    struct DecodeError: Error, Sendable, Equatable {
        var reason: String
    }

    static func encode(_ value: OPACKValue) -> Data {
        var table: [Data] = []
        return encode(value, &table)
    }

    private static func encode(_ value: OPACKValue, _ table: inout [Data]) -> Data {
        var out = Data()
        switch value {
        case .bool(let b):
            return Data([b ? 0x01 : 0x02])
        case .null:
            return Data([0x04])
        case .uuid(let u):
            out.append(0x05)
            withUnsafeBytes(of: u.uuid) { out.append(contentsOf: $0) }
        case .int(let v):
            if v >= 0 && v < 0x28 { return Data([UInt8(v + 8)]) }
            // Sized integers are signed on the wire: 200 in one byte reads back as -56.
            let bits = UInt64(bitPattern: v)
            if Int8(exactly: v) != nil {
                out.append(0x30); out.append(littleEndian: bits, count: 1)
            } else if Int16(exactly: v) != nil {
                out.append(0x31); out.append(littleEndian: bits, count: 2)
            } else if Int32(exactly: v) != nil {
                out.append(0x32); out.append(littleEndian: bits, count: 4)
            } else {
                out.append(0x33); out.append(littleEndian: bits, count: 8)
            }
        case .double(let d):
            out.append(0x36); out.append(littleEndian: d.bitPattern, count: 8)
        case .string(let s):
            let bytes = Data(s.utf8)
            out.append(lengthPrefixed: bytes, inline: 0x40, inlineMax: 0x20, sized: 0x60)
        case .data(let d):
            out.append(lengthPrefixed: d, inline: 0x70, inlineMax: 0x20, sized: 0x90)
        case .array(let items):
            out.append(0xD0 + UInt8(min(items.count, 0xF)))
            for item in items { out.append(encode(item, &table)) }
            if items.count >= 0xF { out.append(0x03) }
            return out
        case .dictionary(let pairs):
            out.append(0xE0 + UInt8(min(pairs.count, 0xF)))
            for pair in pairs {
                out.append(encode(pair.key, &table))
                out.append(encode(pair.value, &table))
            }
            if pairs.count >= 0xF { out.append(0x03) }
            return out
        }

        if let index = table.firstIndex(of: out) {
            let i = UInt64(index)
            var ref = Data()
            if i < 0x21 {
                ref.append(0xA0 + UInt8(i))
            } else if i <= 0xFF {
                ref.append(0xC1); ref.append(littleEndian: i, count: 1)
            } else if i <= 0xFFFF {
                ref.append(0xC2); ref.append(littleEndian: i, count: 2)
            } else if i <= 0xFF_FFFF {
                ref.append(0xC3); ref.append(littleEndian: i, count: 3)
            } else {
                ref.append(0xC4); ref.append(littleEndian: i, count: 4)
            }
            return ref
        }
        if out.count > 1 { table.append(out) }
        return out
    }

    static func decode(_ data: Data) throws -> OPACKValue {
        var reader = Reader(bytes: [UInt8](data))
        var table: [OPACKValue] = []
        return try reader.value(&table)
    }

    private struct Reader {
        let bytes: [UInt8]
        var pos = 0

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, pos + n <= bytes.count else { throw DecodeError(reason: "truncated at \(pos)") }
            defer { pos += n }
            return bytes[pos..<(pos + n)]
        }

        mutating func uint(_ n: Int) throws -> UInt64 {
            var v: UInt64 = 0
            for (i, b) in try take(n).enumerated() { v |= UInt64(b) << (8 * UInt64(i)) }
            return v
        }

        mutating func value(_ table: inout [OPACKValue]) throws -> OPACKValue {
            let tag = try take(1).first!
            var remember = true
            let value: OPACKValue
            switch tag {
            case 0x01: value = .bool(true); remember = false
            case 0x02: value = .bool(false); remember = false
            case 0x04: value = .null; remember = false
            case 0x05:
                let b = Array(try take(16))
                value = .uuid(UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                                          b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])))
            case 0x06:
                // Absolute time: a float64 of seconds since 2001-01-01.
                value = .double(Double(bitPattern: try uint(8)))
            case 0x08...0x2F:
                value = .int(Int64(tag) - 8); remember = false
            case 0x30...0x33:
                let n = 1 << Int(tag & 0x0F)
                let raw = try uint(n)
                let unused = UInt64(64 - 8 * n)
                value = .int(Int64(bitPattern: raw << unused) >> Int64(unused))
            case 0x35:
                value = .double(Double(Float(bitPattern: UInt32(try uint(4)))))
            case 0x36:
                value = .double(Double(bitPattern: try uint(8)))
            case 0x40...0x60:
                value = .string(try string(Int(tag - 0x40)))
            case 0x61...0x64:
                value = .string(try string(Int(try uint(Int(tag & 0x0F)))))
            case 0x70...0x90:
                value = .data(Data(try take(Int(tag - 0x70))))
            case 0x91...0x94:
                let n = 1 << (Int(tag & 0x0F) - 1)
                value = .data(Data(try take(Int(try uint(n)))))
            case 0xA0...0xC0:
                value = try lookup(Int(tag - 0xA0), table)
            case 0xC1...0xC4:
                value = try lookup(Int(try uint(Int(tag - 0xC0))), table)
            case 0xD0...0xDF:
                var items: [OPACKValue] = []
                if tag == 0xDF {
                    while try peek() != 0x03 { items.append(try self.value(&table)) }
                    pos += 1
                } else {
                    for _ in 0..<Int(tag & 0x0F) { items.append(try self.value(&table)) }
                }
                value = .array(items); remember = false
            case 0xE0...0xEF:
                var pairs: [OPACKPair] = []
                if tag == 0xEF {
                    while try peek() != 0x03 {
                        let k = try self.value(&table)
                        pairs.append(OPACKPair(k, try self.value(&table)))
                    }
                    pos += 1
                } else {
                    for _ in 0..<Int(tag & 0x0F) {
                        let k = try self.value(&table)
                        pairs.append(OPACKPair(k, try self.value(&table)))
                    }
                }
                value = .dictionary(pairs); remember = false
            default:
                throw DecodeError(reason: String(format: "unknown tag 0x%02X at %d", tag, pos - 1))
            }
            if remember && !table.contains(value) { table.append(value) }
            return value
        }

        func peek() throws -> UInt8 {
            guard pos < bytes.count else { throw DecodeError(reason: "unterminated container") }
            return bytes[pos]
        }

        mutating func string(_ n: Int) throws -> String {
            guard let s = String(bytes: try take(n), encoding: .utf8) else {
                throw DecodeError(reason: "invalid UTF-8")
            }
            return s
        }

        func lookup(_ index: Int, _ table: [OPACKValue]) throws -> OPACKValue {
            guard index < table.count else { throw DecodeError(reason: "bad back-reference \(index)") }
            return table[index]
        }
    }
}

extension Data {
    mutating func append(littleEndian value: UInt64, count: Int) {
        for i in 0..<count { append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))) }
    }

    fileprivate mutating func append(lengthPrefixed bytes: Data, inline: UInt8, inlineMax: Int, sized: UInt8) {
        let n = UInt64(bytes.count)
        if bytes.count <= inlineMax {
            append(inline + UInt8(bytes.count))
        } else if n <= 0xFF {
            append(sized + 1); append(littleEndian: n, count: 1)
        } else if n <= 0xFFFF {
            append(sized + 2); append(littleEndian: n, count: 2)
        } else if n <= 0xFFFF_FFFF {
            // Strings use 0x63 for 3-byte lengths, data jumps to 0x93 for 4.
            if sized == 0x60 && n <= 0xFF_FFFF {
                append(0x63); append(littleEndian: n, count: 3)
            } else {
                append(sized + (sized == 0x60 ? 4 : 3)); append(littleEndian: n, count: 4)
            }
        } else {
            append(sized + 4); append(littleEndian: n, count: 8)
        }
        append(bytes)
    }
}
