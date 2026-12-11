import Foundation

/// Just enough of bplist00 to read and write NSKeyedArchiver documents,
/// which need UID objects that PropertyListSerialization cannot produce.
indirect enum PlistValue: Equatable, Sendable {
    case string(String)
    case int(Int64)
    case real(Double)
    case bool(Bool)
    case data(Data)
    case uid(UInt64)
    case array([PlistValue])
    case dict([(String, PlistValue)])
    case null

    static func == (a: PlistValue, b: PlistValue) -> Bool {
        switch (a, b) {
        case let (.string(x), .string(y)): return x == y
        case let (.int(x), .int(y)): return x == y
        case let (.real(x), .real(y)): return x == y
        case let (.bool(x), .bool(y)): return x == y
        case let (.data(x), .data(y)): return x == y
        case let (.uid(x), .uid(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.dict(x), .dict(y)): return x.map(\.0) == y.map(\.0) && x.map(\.1) == y.map(\.1)
        case (.null, .null): return true
        default: return false
        }
    }

    subscript(key: String) -> PlistValue? {
        guard case .dict(let pairs) = self else { return nil }
        return pairs.first { $0.0 == key }?.1
    }

    subscript(index: Int) -> PlistValue? {
        guard case .array(let items) = self, items.indices.contains(index) else { return nil }
        return items[index]
    }
}

enum BinaryPlist {
    struct FormatError: Error {}

    static func encode(_ root: PlistValue) -> Data {
        var objects: [Data] = []
        func add(_ value: PlistValue) -> Int {
            let index = objects.count
            objects.append(Data())
            var body = Data()
            switch value {
            case .null:
                body.append(0x00)
            case .bool(let b):
                body.append(b ? 0x09 : 0x08)
            case .int(let v):
                body.append(0x13)
                body.append(bigEndian: UInt64(bitPattern: v), count: 8)
            case .real(let d):
                body.append(0x23)
                body.append(bigEndian: d.bitPattern, count: 8)
            case .uid(let u):
                body.append(0x87)
                body.append(bigEndian: u, count: 8)
            case .data(let d):
                body.append(marker: 0x40, count: d.count)
                body.append(d)
            case .string(let s):
                if s.allSatisfy(\.isASCII) {
                    body.append(marker: 0x50, count: s.utf8.count)
                    body.append(contentsOf: s.utf8)
                } else {
                    let units = Array(s.utf16)
                    body.append(marker: 0x60, count: units.count)
                    for u in units { body.append(bigEndian: UInt64(u), count: 2) }
                }
            case .array(let items):
                let refs = items.map { add($0) }
                body.append(marker: 0xA0, count: refs.count)
                for r in refs { body.append(bigEndian: UInt64(r), count: 2) }
            case .dict(let pairs):
                let keys = pairs.map { add(.string($0.0)) }
                let values = pairs.map { add($0.1) }
                body.append(marker: 0xD0, count: pairs.count)
                for r in keys + values { body.append(bigEndian: UInt64(r), count: 2) }
            }
            objects[index] = body
            return index
        }
        _ = add(root)

        var out = Data("bplist00".utf8)
        var offsets: [Int] = []
        for object in objects {
            offsets.append(out.count)
            out.append(object)
        }
        let tableOffset = out.count
        for o in offsets { out.append(bigEndian: UInt64(o), count: 4) }
        out.append(Data(count: 6))
        out.append(contentsOf: [4, 2])
        out.append(bigEndian: UInt64(objects.count), count: 8)
        out.append(bigEndian: 0, count: 8)
        out.append(bigEndian: UInt64(tableOffset), count: 8)
        return out
    }

    static func decode(_ data: Data) throws -> PlistValue {
        let b = [UInt8](data)
        guard b.count >= 40, b.starts(with: Array("bplist0".utf8)) else { throw FormatError() }
        func uint(_ at: Int, _ n: Int) throws -> UInt64 {
            guard at >= 0, n <= 8, at + n <= b.count else { throw FormatError() }
            return b[at..<(at + n)].reduce(0) { $0 << 8 | UInt64($1) }
        }
        let t = b.count - 32
        let offsetSize = Int(b[t + 6]), refSize = Int(b[t + 7])
        let count = Int(try uint(t + 8, 8)), top = Int(try uint(t + 16, 8)), table = Int(try uint(t + 24, 8))
        guard count < 1_000_000 else { throw FormatError() }

        func object(_ index: Int, depth: Int) throws -> PlistValue {
            guard index < count, depth < 64 else { throw FormatError() }
            var p = Int(try uint(table + index * offsetSize, offsetSize))
            guard p < b.count else { throw FormatError() }
            let marker = b[p]
            p += 1
            let low = Int(marker & 0x0F)
            func length() throws -> Int {
                guard low == 0x0F else { return low }
                guard p < b.count, b[p] & 0xF0 == 0x10 else { throw FormatError() }
                let n = 1 << Int(b[p] & 0x0F)
                let v = Int(try uint(p + 1, n))
                p += 1 + n
                return v
            }
            func bytes(_ n: Int) throws -> ArraySlice<UInt8> {
                guard n >= 0, p + n <= b.count else { throw FormatError() }
                return b[p..<(p + n)]
            }
            switch marker >> 4 {
            case 0x0:
                switch marker {
                case 0x08: return .bool(false)
                case 0x09: return .bool(true)
                default: return .null
                }
            case 0x1:
                let n = 1 << low
                return .int(Int64(bitPattern: try uint(p, min(n, 8))))
            case 0x2:
                let raw = try uint(p, 1 << low)
                return .real(low == 2 ? Double(Float(bitPattern: UInt32(raw))) : Double(bitPattern: raw))
            case 0x3:
                return .real(Double(bitPattern: try uint(p, 8)))
            case 0x4:
                return .data(Data(try bytes(try length())))
            case 0x5:
                guard let string = String(bytes: try bytes(try length()), encoding: .utf8) else {
                    throw FormatError()
                }
                return .string(string)
            case 0x6:
                let n = try length()
                let raw = try bytes(n * 2)
                let units = stride(from: raw.startIndex, to: raw.endIndex, by: 2).map { UInt16(raw[$0]) << 8 | UInt16(raw[$0 + 1]) }
                return .string(String(decoding: units, as: UTF16.self))
            case 0x8:
                return .uid(try uint(p, low + 1))
            case 0xA:
                let n = try length()
                return .array(try (0..<n).map { try object(Int(try uint(p + $0 * refSize, refSize)), depth: depth + 1) })
            case 0xD:
                let n = try length()
                return .dict(try (0..<n).map { i in
                    guard case .string(let key) = try object(Int(try uint(p + i * refSize, refSize)), depth: depth + 1) else {
                        throw FormatError()
                    }
                    return (key, try object(Int(try uint(p + (n + i) * refSize, refSize)), depth: depth + 1))
                })
            default:
                throw FormatError()
            }
        }
        return try object(top, depth: 0)
    }
}

extension Data {
    mutating func append(bigEndian value: UInt64, count: Int) {
        for i in stride(from: count - 1, through: 0, by: -1) { append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))) }
    }

    fileprivate mutating func append(marker: UInt8, count: Int) {
        if count < 15 {
            append(marker | UInt8(count))
        } else {
            append(marker | 0x0F)
            append(0x13)
            append(bigEndian: UInt64(count), count: 8)
        }
    }
}
