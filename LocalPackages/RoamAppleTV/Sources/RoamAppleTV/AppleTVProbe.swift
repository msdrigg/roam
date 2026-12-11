import Foundation

/// Raw Companion access for protocol exploration from `atvctl`. Content goes in
/// as JSON (a string "hex:..." becomes data) and comes back as readable text,
/// with binary plists expanded inline.
extension AppleTVClient {
    public func rawRequest(_ identifier: String, contentJSON: String = "{}", timeout: TimeInterval = 5) async throws -> String {
        let connection = try await liveConnection()
        let response = try await connection.request(identifier, try OPACKValue(json: contentJSON), timeout: timeout)
        return response.debugText()
    }

    public func rawEvent(_ identifier: String, contentJSON: String = "{}") async throws {
        try await liveConnection().event(identifier, try OPACKValue(json: contentJSON))
    }

    public func registerInterest(_ names: [String]) async throws {
        try await liveConnection().event("_interest", ["_regEvents": .array(names.map { .string($0) })])
    }

    /// Every event the TV sends, as `name: content`.
    public nonisolated var rawEvents: AsyncStream<String> { probeEvents.stream() }
}

extension OPACKValue {
    init(json: String) throws {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed])
        self.init(foundation: object)
    }

    init(foundation object: Any) {
        switch object {
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID():
            self = .bool(n.boolValue)
        case let n as NSNumber:
            self = CFNumberIsFloatType(n) ? .double(n.doubleValue) : .int(n.int64Value)
        case let s as String:
            if s.hasPrefix("hex:"), let data = Data(hex: String(s.dropFirst(4))) {
                self = .data(data)
            } else {
                self = .string(s)
            }
        case let a as [Any]:
            self = .array(a.map { OPACKValue(foundation: $0) })
        case let d as [String: Any]:
            self = .dictionary(d.sorted { $0.key < $1.key }.map { OPACKPair(.string($0.key), OPACKValue(foundation: $0.value)) })
        default:
            self = .null
        }
    }

    func debugText(indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .bool(let b): return "\(b)"
        case .null: return "null"
        case .uuid(let u): return "uuid(\(u))"
        case .int(let v): return "\(v)"
        case .double(let v): return "\(v)"
        case .string(let s): return "\"\(s)\""
        case .data(let d):
            var text = "data(\(d.count)) \(d.map { String(format: "%02x", $0) }.joined())"
            if let plist = try? PropertyListSerialization.propertyList(from: d, format: nil) {
                text += "\n\(inner)plist: " + "\(plist)".replacingOccurrences(of: "\n", with: "\n" + inner)
            } else if let opack = try? OPACK.decode(d), opack.pairs != nil {
                text += "\n\(inner)opack: " + opack.debugText(indent: inner)
            }
            return text
        case .array(let items):
            return "[\n" + items.map { inner + $0.debugText(indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case .dictionary(let pairs):
            return "{\n" + pairs.map { inner + $0.key.debugText(indent: inner) + ": " + $0.value.debugText(indent: inner) }
                .joined(separator: ",\n") + "\n\(indent)}"
        }
    }
}

extension Data {
    init?(hex: String) {
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
                  let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
