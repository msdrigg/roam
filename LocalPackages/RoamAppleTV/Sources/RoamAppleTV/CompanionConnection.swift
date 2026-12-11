import Foundation
import Network
import Synchronization

/// Companion frame header byte (pyatv/protocols/companion/connection.py).
enum FrameType: UInt8, Sendable {
    case noOp = 1
    case pairSetupStart = 3
    case pairSetupNext = 4
    case pairVerifyStart = 5
    case pairVerifyNext = 6
    case unencryptedOPACK = 7
    case encryptedOPACK = 8
    case packedOPACK = 9
}

/// ChaCha20-Poly1305 per direction; the nonce is a 64-bit little-endian frame
/// counter in a 12-byte field, and the 4-byte frame header is the AAD.
struct FrameCipher: Sendable {
    let outputKey: Data
    let inputKey: Data
    private(set) var outputCounter: UInt64 = 0
    private(set) var inputCounter: UInt64 = 0

    init(outputKey: Data, inputKey: Data) {
        self.outputKey = outputKey
        self.inputKey = inputKey
    }

    static func nonce(_ counter: UInt64) -> Data {
        var d = Data()
        d.append(littleEndian: counter, count: 8)
        return d + Data(count: 4)
    }

    mutating func seal(_ payload: Data, header: Data) throws -> Data {
        defer { outputCounter += 1 }
        return try HAPCrypto.seal(payload, key: outputKey, nonce: Self.nonce(outputCounter), aad: header)
    }

    mutating func open(_ payload: Data, header: Data) throws -> Data {
        defer { inputCounter += 1 }
        return try HAPCrypto.open(payload, key: inputKey, nonce: Self.nonce(inputCounter), aad: header)
    }
}

enum Frame {
    static let headerLength = 4
    static let tagLength = 16

    /// Header is the type byte then a 24-bit big-endian payload length that
    /// counts the Poly1305 tag when the payload is encrypted.
    static func header(_ type: UInt8, length: Int) -> Data {
        Data([type, UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
    }

    /// Splits complete frames off the front of `buffer`.
    static func split(_ buffer: inout Data) -> [(header: Data, payload: Data)] {
        var frames: [(Data, Data)] = []
        while buffer.count >= headerLength {
            let b = buffer.startIndex
            let length = Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            guard buffer.count >= headerLength + length else { break }
            let header = Data(buffer[b..<(b + headerLength)])
            let payload = Data(buffer[(b + headerLength)..<(b + headerLength + length)])
            frames.append((header, payload))
            buffer = Data(buffer[(b + headerLength + length)...])
        }
        return frames
    }
}

/// One TCP connection speaking Companion frames, with request/response
/// matching on the OPACK `_x` transaction id.
final class CompanionConnection: Sendable {
    typealias EventHandler = @Sendable (String, OPACKValue) -> Void
    typealias CloseHandler = @Sendable (AppleTVError?) -> Void

    private struct State {
        var cipher: FrameCipher?
        var buffer = Data()
        var ready: CheckedContinuation<Void, Error>?
        var auth: CheckedContinuation<OPACKValue, Error>?
        // Identifies the exchange `auth` belongs to, so an earlier exchange's
        // timer cannot fail a later one on the same connection.
        var authExchange = 0
        var pending: [Int64: CheckedContinuation<OPACKValue, Error>] = [:]
        var xid = Int64.random(in: 0..<0x10000)
        var closed = false
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "RoamAppleTV.companion")
    private let state = Mutex(State())
    private let onEvent: EventHandler
    private let onClose: CloseHandler

    init(host: String, port: UInt16, onEvent: @escaping EventHandler = { _, _ in },
         onClose: @escaping CloseHandler = { _ in }) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 49153,
                                  using: NWParameters(tls: nil, tcp: tcp))
        self.onEvent = onEvent
        self.onClose = onClose
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    func connect(timeout: TimeInterval = 6) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            state.withLock { $0.ready = cont }
            connection.stateUpdateHandler = { [weak self] newState in
                guard let self else { return }
                switch newState {
                case .ready:
                    self.state.withLock { s in
                        s.ready?.resume()
                        s.ready = nil
                    }
                    self.receive()
                case .waiting(let error), .failed(let error):
                    self.close(.connectionFailed(error.localizedDescription))
                case .cancelled:
                    self.close(nil)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.state.withLock({ $0.ready != nil }) else { return }
                self.close(.timeout)
            }
        }
    }

    func close(_ error: AppleTVError? = nil) {
        let drained = state.withLock { s -> (ready: CheckedContinuation<Void, Error>?, waiters: [CheckedContinuation<OPACKValue, Error>])? in
            guard !s.closed else { return nil }
            s.closed = true
            defer { s.pending = [:]; s.auth = nil; s.ready = nil }
            return (s.ready, Array(s.pending.values) + (s.auth.map { [$0] } ?? []))
        }
        guard let drained else { return }
        let failure = error ?? .connectionFailed("Connection closed")
        drained.ready?.resume(throwing: failure)
        for w in drained.waiters { w.resume(throwing: failure) }
        connection.cancel()
        onClose(error)
    }

    func enableEncryption(output: Data, input: Data) {
        state.withLock { $0.cipher = FrameCipher(outputKey: output, inputKey: input) }
    }

    // MARK: Sending

    private func send(_ type: FrameType, _ message: OPACKValue) throws {
        let payload = OPACK.encode(message)
        try state.withLock { s in
            guard !s.closed else { throw AppleTVError.connectionFailed("Not connected") }
            var body = payload
            var length = payload.count
            if s.cipher != nil, !payload.isEmpty { length += Frame.tagLength }
            let header = Frame.header(type.rawValue, length: length)
            if s.cipher != nil, !payload.isEmpty {
                body = try s.cipher!.seal(payload, header: header)
            }
            // Sent inside the lock so frames hit the wire in nonce order.
            connection.send(content: header + body, completion: .contentProcessed { [weak self] error in
                if let error { self?.close(.connectionFailed(error.localizedDescription)) }
            })
        }
    }

    private func nextXID() -> Int64 {
        state.withLock { s in
            defer { s.xid += 1 }
            return s.xid
        }
    }

    /// Pair-setup and pair-verify: replies always arrive as the *_Next type.
    func exchangeAuth(_ type: FrameType, _ fields: OPACKValue, timeout: TimeInterval = 10) async throws -> OPACKValue {
        let pairs = (fields.pairs ?? []) + [OPACKPair("_x", .int(nextXID()))]
        let message = OPACKValue.dictionary(pairs)
        return try await withCheckedThrowingContinuation { cont in
            let exchange: Int? = state.withLock { s in
                guard !s.closed else { return nil }
                s.auth = cont
                s.authExchange += 1
                return s.authExchange
            }
            guard let exchange else {
                cont.resume(throwing: AppleTVError.connectionFailed("Not connected"))
                return
            }
            do {
                try send(type, message)
            } catch {
                if let c = state.withLock({ s -> CheckedContinuation<OPACKValue, Error>? in
                    defer { s.auth = nil }
                    return s.auth
                }) {
                    c.resume(throwing: error)
                }
                return
            }
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self else { return }
                let c = self.state.withLock { s -> CheckedContinuation<OPACKValue, Error>? in
                    guard s.authExchange == exchange else { return nil }
                    defer { s.auth = nil }
                    return s.auth
                }
                c?.resume(throwing: AppleTVError.timeout)
            }
        }
    }

    /// Sends a request (`_t` 2) and waits for the response with the same `_x`.
    func request(_ identifier: String, _ content: OPACKValue = [:], timeout: TimeInterval = 5,
                 extra: [OPACKPair] = []) async throws -> OPACKValue {
        let xid = nextXID()
        var message: OPACKValue = ["_i": .string(identifier), "_t": 2, "_c": content, "_x": .int(xid)]
        if ProcessInfo.processInfo.environment["ATV_BTHP"] != nil || !extra.isEmpty {  // TEMP
            var pairs = message.pairs ?? []
            if ProcessInfo.processInfo.environment["ATV_BTHP"] != nil { pairs.append(OPACKPair("_btHP", false)) }
            message = .dictionary(pairs + extra)
        }
        let response: OPACKValue = try await withCheckedThrowingContinuation { cont in
            let registered: Bool = state.withLock { s in
                guard !s.closed else { return false }
                s.pending[xid] = cont
                return true
            }
            guard registered else {
                cont.resume(throwing: AppleTVError.connectionFailed("Not connected"))
                return
            }
            do {
                try send(.encryptedOPACK, message)
            } catch {
                state.withLock { $0.pending.removeValue(forKey: xid) }?.resume(throwing: error)
                return
            }
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.state.withLock { $0.pending.removeValue(forKey: xid) }?.resume(throwing: AppleTVError.timeout)
            }
        }
        if let message = response["_em"] {
            throw AppleTVError.protocolError("\(identifier) failed: \(message.stringValue ?? "\(message)")")
        }
        return response
    }

    /// Fire-and-forget event (`_t` 1).
    func event(_ identifier: String, _ content: OPACKValue) throws {
        try send(.encryptedOPACK, ["_i": .string(identifier), "_t": 1, "_c": content, "_x": .int(nextXID())])
    }

    // MARK: Receiving

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.ingest(data) }
            if let error {
                self.close(.connectionFailed(error.localizedDescription))
            } else if isComplete {
                self.close(.connectionFailed("Apple TV closed the connection"))
            } else if !self.isClosed {
                self.receive()
            }
        }
    }

    private func ingest(_ data: Data) {
        let frames: [(type: UInt8, payload: Data)]
        do {
            frames = try state.withLock { s in
                s.buffer.append(data)
                return try Frame.split(&s.buffer).map { header, payload in
                    if s.cipher != nil, !payload.isEmpty {
                        return (header[header.startIndex], try s.cipher!.open(payload, header: header))
                    }
                    return (header[header.startIndex], payload)
                }
            }
        } catch {
            close(.protocolError("Could not decrypt frame from Apple TV"))
            return
        }
        for frame in frames { dispatch(frame.type, frame.payload) }
    }

    private func dispatch(_ rawType: UInt8, _ payload: Data) {
        guard let type = FrameType(rawValue: rawType), !payload.isEmpty,
              let message = try? OPACK.decode(payload), message.pairs != nil
        else { return }

        switch type {
        case .pairSetupNext, .pairVerifyNext:
            let c = state.withLock { s -> CheckedContinuation<OPACKValue, Error>? in
                defer { s.auth = nil }
                return s.auth
            }
            c?.resume(returning: message)
        case .unencryptedOPACK, .encryptedOPACK, .packedOPACK:
            switch message["_t"]?.intValue {
            case 1:
                if let name = message["_i"]?.stringValue { onEvent(name, message["_c"] ?? [:]) }
            case 3:
                guard let xid = message["_x"]?.intValue else { return }
                state.withLock { $0.pending.removeValue(forKey: xid) }?.resume(returning: message)
            default:
                break
            }
        default:
            break
        }
    }
}
