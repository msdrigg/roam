import Foundation

/// HomeKit TLV8 (pyatv/auth/hap_tlv8.py). Values over 255 bytes are split into
/// consecutive items with the same tag and concatenated again on read.
enum TLV8 {
    enum Tag: UInt8 {
        case method = 0x00
        case identifier = 0x01
        case salt = 0x02
        case publicKey = 0x03
        case proof = 0x04
        case encryptedData = 0x05
        case seqNo = 0x06
        case error = 0x07
        case backOff = 0x08
        case signature = 0x0A
        case name = 0x11
    }

    enum ErrorCode: UInt8 {
        case unknown = 0x01
        case authentication = 0x02
        case backOff = 0x03
        case maxPeers = 0x04
        case maxTries = 0x05
        case unavailable = 0x06
        case busy = 0x07
    }

    static func encode(_ items: [(Tag, Data)]) -> Data {
        encode(items.map { ($0.0.rawValue, $0.1) })
    }

    static func encode(_ items: [(UInt8, Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            if value.isEmpty {
                out.append(contentsOf: [tag, 0])
                continue
            }
            var start = value.startIndex
            while start < value.endIndex {
                let end = value.index(start, offsetBy: 255, limitedBy: value.endIndex) ?? value.endIndex
                out.append(tag)
                out.append(UInt8(end - start))
                out.append(value[start..<end])
                start = end
            }
        }
        return out
    }

    static func decode(_ data: Data) throws -> [UInt8: Data] {
        let bytes = [UInt8](data)
        var result: [UInt8: Data] = [:]
        var pos = 0
        while pos < bytes.count {
            guard pos + 2 <= bytes.count else { throw AppleTVError.protocolError("truncated TLV8") }
            let tag = bytes[pos]
            let length = Int(bytes[pos + 1])
            guard pos + 2 + length <= bytes.count else { throw AppleTVError.protocolError("truncated TLV8") }
            result[tag, default: Data()].append(contentsOf: bytes[(pos + 2)..<(pos + 2 + length)])
            pos += 2 + length
        }
        return result
    }
}

extension Dictionary where Key == UInt8, Value == Data {
    subscript(tag: TLV8.Tag) -> Data? { self[tag.rawValue] }
}
