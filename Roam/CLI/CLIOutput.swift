#if os(macOS)
import Foundation

/// JSON with stable key order, so agents and diffs see fields where they expect them.
enum JSONValue: Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([(String, JSONValue)])

    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(elements) }
    init(nilLiteral: ()) { self = .null }

    static func opt(_ value: String?) -> JSONValue { value.map { .string($0) } ?? .null }
    static func opt(_ value: Int?) -> JSONValue { value.map { .int($0) } ?? .null }
    static func opt(_ value: Bool?) -> JSONValue { value.map { .bool($0) } ?? .null }

    func rendered() -> String {
        var out = ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        switch self {
        case .string(let value): out += Self.quote(value)
        case .int(let value): out += String(value)
        case .double(let value): out += value.isFinite ? String(value) : "null"
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        case .array(let values):
            out += "["
            for (index, value) in values.enumerated() {
                if index > 0 { out += "," }
                value.write(into: &out)
            }
            out += "]"
        case .object(let pairs):
            out += "{"
            for (index, pair) in pairs.enumerated() {
                if index > 0 { out += "," }
                out += Self.quote(pair.0) + ":"
                pair.1.write(into: &out)
            }
            out += "}"
        }
    }

    private static func quote(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let s where s.value < 0x20: out += String(format: "\\u%04x", s.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

struct CLIResult {
    var text: String
    var json: JSONValue
    /// The command wrote its own output to stdout (events, audio, an icon), so nothing more is printed.
    var printed = false

    static func done(_ text: String, _ json: JSONValue = [:]) -> CLIResult {
        CLIResult(text: text, json: json)
    }
}

struct CLIError: Error {
    enum Kind {
        case usage
        case device
        case failed
    }

    let message: String
    var kind: Kind = .failed

    static func usage(_ message: String) -> CLIError { CLIError(message: message, kind: .usage) }
    static func device(_ message: String) -> CLIError { CLIError(message: message, kind: .device) }

    var exitCode: Int32 {
        switch kind {
        case .failed: 1
        case .usage: 2
        case .device: 3
        }
    }
}

/// Output for the CLI. Anything else in the process that prints (shared code logs to stdout in
/// places) is pointed away from the real stdout before a command runs, so `--json` stays parseable.
enum CLIStream {
    nonisolated(unsafe) private static var stdoutHandle = FileHandle.standardOutput

    static func isolateStdout(verbose: Bool) {
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0 else { return }
        stdoutHandle = FileHandle(fileDescriptor: saved, closeOnDealloc: false)
        let sink = verbose ? STDERR_FILENO : open("/dev/null", O_WRONLY)
        if sink >= 0 {
            dup2(sink, STDOUT_FILENO)
        }
    }

    static func out(_ line: String) {
        write(Data((line + "\n").utf8))
    }

    /// A reader that has gone away ends the command the way SIGPIPE would, which `start` ignores.
    static func write(_ data: Data) {
        let failure = writeAll(data, to: stdoutHandle.fileDescriptor)
        if failure != 0 { exit(failure == EPIPE ? 128 + SIGPIPE : 1) }
    }

    /// A WAV written to a file can have its sizes fixed once the length is known. A pipe cannot seek,
    /// and keeps the open-ended sizes from the header.
    static func patchWavSizes(dataBytes: UInt32) {
        let fd = stdoutHandle.fileDescriptor
        guard lseek(fd, 4, SEEK_SET) == 4 else { return }
        var riff = (UInt32(36) &+ dataBytes).littleEndian
        _ = Darwin.write(fd, &riff, 4)
        if lseek(fd, 40, SEEK_SET) == 40 {
            var data = dataBytes.littleEndian
            _ = Darwin.write(fd, &data, 4)
        }
        lseek(fd, 0, SEEK_END)
    }

    static func err(_ line: String) {
        _ = writeAll(Data((line + "\n").utf8), to: STDERR_FILENO)
    }

    /// `FileHandle.write(_:)` raises an Objective-C exception on a closed pipe or descriptor and
    /// aborts the process. Returns the errno of a failed write, or 0.
    private static func writeAll(_ data: Data, to fd: Int32) -> Int32 {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                offset += written
            }
            return 0
        }
    }

    static var stdoutIsTerminal: Bool {
        isatty(stdoutHandle.fileDescriptor) != 0
    }
}

/// Flattens an ECP XML reply into JSON: attributes and leaf elements become fields,
/// repeated elements become arrays.
enum ECPXML {
    static func document(_ data: Data) throws -> XMLElement {
        guard let root = try XMLDocument(data: data).rootElement() else {
            throw CLIError(message: "The device sent an empty reply")
        }
        return root
    }

    static func json(_ element: XMLElement) -> JSONValue {
        let children = element.children?.compactMap { $0 as? XMLElement } ?? []
        let attributes = element.attributes ?? []
        if children.isEmpty && attributes.isEmpty {
            return .string(element.stringValue ?? "")
        }
        var pairs: [(String, JSONValue)] = attributes.map { ($0.name ?? "", .string($0.stringValue ?? "")) }
        if children.isEmpty, let text = element.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pairs.append(("value", .string(text)))
        }
        var order: [String] = []
        var grouped: [String: [JSONValue]] = [:]
        for child in children {
            let name = child.name ?? ""
            if grouped[name] == nil { order.append(name) }
            grouped[name, default: []].append(json(child))
        }
        for name in order {
            let values = grouped[name] ?? []
            pairs.append((name, values.count == 1 ? values[0] : .array(values)))
        }
        return .object(pairs)
    }

    static func text(_ root: XMLElement, _ path: String) -> String? {
        guard let node = try? root.nodes(forXPath: path).first else { return nil }
        let value = node.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}
#endif
