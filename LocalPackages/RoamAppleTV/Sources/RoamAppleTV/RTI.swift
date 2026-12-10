import Foundation

/// Remote Text Input payloads: NSKeyedArchiver documents carried in `_tiD`
/// (pyatv/protocols/companion/plist_payloads/rti_text_operations.py and
/// keyed_archiver.py). Object order matches pyatv byte for byte.
enum RTI {
    struct Session: Equatable, Sendable {
        var uuid: Data
        var text: String
    }

    private static func archive(_ objects: [PlistValue]) -> Data {
        BinaryPlist.encode(.dict([
            ("$version", .int(100000)),
            ("$archiver", .string("RTIKeyedArchiver")),
            ("$top", .dict([("textOperations", .uid(1))])),
            ("$objects", .array(objects)),
        ]))
    }

    private static func classInfo(_ name: String) -> PlistValue {
        .dict([("$classname", .string(name)), ("$classes", .array([.string(name), .string("NSObject")]))])
    }

    static func clearPayload(session uuid: Data) -> Data {
        archive([
            .string("$null"),
            .dict([("$class", .uid(7)), ("targetSessionUUID", .uid(5)), ("keyboardOutput", .uid(2)), ("textToAssert", .uid(4))]),
            .dict([("$class", .uid(3))]),
            classInfo("TIKeyboardOutput"),
            .string(""),
            .dict([("NS.uuidbytes", .data(uuid)), ("$class", .uid(6))]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    static func insertPayload(session uuid: Data, text: String) -> Data {
        archive([
            .string("$null"),
            .dict([("keyboardOutput", .uid(2)), ("$class", .uid(7)), ("targetSessionUUID", .uid(5))]),
            .dict([("insertionText", .uid(3)), ("$class", .uid(4))]),
            .string(text),
            classInfo("TIKeyboardOutput"),
            .dict([("NS.uuidbytes", .data(uuid)), ("$class", .uid(6))]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    /// Follows UID references from `$top` along `path`.
    static func property(_ archive: PlistValue, _ path: [String]) -> PlistValue? {
        guard case .array(let objects)? = archive["$objects"] else { return nil }
        var element = archive["$top"]
        for key in path {
            element = element?[key]
            if case .uid(let i)? = element {
                element = objects.indices.contains(Int(i)) ? objects[Int(i)] : nil
            }
        }
        return element
    }

    /// Reads the session id and current text from a `_tiStart` / `_tiStarted` payload.
    static func parseSession(_ data: Data) -> Session? {
        guard let archive = try? BinaryPlist.decode(data) else { return nil }
        let uuid: Data
        switch property(archive, ["sessionUUID"]) {
        case .data(let d)?: uuid = d
        case let other?:
            guard case .data(let d)? = property(.dict([("$objects", archive["$objects"] ?? .null), ("$top", other)]),
                                               ["NS.uuidbytes"]) ?? other["NS.uuidbytes"]
            else { return nil }
            uuid = d
        case nil: return nil
        }
        var text = ""
        for field in ["contextBeforeInput", "selectedText", "contextAfterInput"] {
            if case .string(let s)? = property(archive, ["documentState", "docSt", field]) { text += s }
        }
        return Session(uuid: uuid, text: text)
    }
}
