// TEMP: Companion Link man-in-the-middle. Advertises itself as an Apple TV,
// accepts PIN pair-setup and pair-verify from an iPhone, then pair-verifies to
// the real TV with saved credentials and relays every frame, logging the
// plaintext OPACK in both directions.
import CryptoKit
import Foundation
import Network
@testable import RoamAppleTV

// MARK: Options

var arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = arguments.firstIndex(of: name), i + 1 < arguments.count else { return nil }
    defer { arguments.removeSubrange(i...(i + 1)) }
    return arguments[i + 1]
}

let baseDir = option("--dir") ?? "/private/tmp/claude-501/s/007189583549/scratchpad/atv/proxy"
let upstreamPath = option("--upstream") ?? "/private/tmp/claude-501/s/007189583549/scratchpad/atv/creds.json"
let serviceName = option("--name") ?? "Roam Proxy"
let pin = option("--pin") ?? "4321"
let listenPort = option("--port").flatMap(UInt16.init) ?? 0
let rewriteSysInfo = arguments.contains("--rewrite-sysinfo")
/// Seconds added to every forwarded iPhone _hidT _ns, to test whether the TV reads it as an absolute clock.
let nsShift = option("--ns-shift").flatMap(Double.init).map { Int64($0 * 1e9) } ?? 0
/// Holds the first iPhone touch after a pause, and everything after it, this many ms, then sends them together.
let burstMillis = option("--burst-ms").flatMap(Int.init) ?? 0
/// Replay switches: keep the recorded _ns untouched, or use a new client session id.
let rawNS = arguments.contains("--raw-ns")
let freshSID = arguments.contains("--fresh-sid")
/// With --raw-ns, still pass touch frames through the decoder and encoder.
let reencode = arguments.contains("--reencode")
/// Live proxy: this many seconds after the upstream verifies, send the _hidT frames of a recording into the iPhone's session.
let injectPath = option("--inject")
let injectAfter = option("--inject-after").flatMap(Double.init) ?? 6
try? FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)

// MARK: Logging

final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let start = DispatchTime.now().uptimeNanoseconds
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    init(path: String) {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        handle = FileHandle(forWritingAtPath: path)!
        handle.seekToEndOfFile()
    }

    func line(_ text: String) {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        let wall = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts.tv_sec)))
            + String(format: ".%06d", ts.tv_nsec / 1000)
        let mono = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let out = String(format: "%@ [%12.6f] ", wall, mono) + text + "\n"
        lock.lock()
        defer { lock.unlock() }
        handle.write(Data(out.utf8))
        FileHandle.standardOutput.write(Data(out.utf8))
    }
}

let log = Log(path: baseDir + "/traffic.log")

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

func unhex(_ s: String) -> Data {
    let c = Array(s)
    return Data(stride(from: 0, to: c.count - 1, by: 2).compactMap { UInt8(String(c[$0...$0 + 1]), radix: 16) })
}

func quote(_ s: String) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes]),
          let encoded = String(data: data, encoding: .utf8) else {
        return "\"\(s)\""
    }
    return String(encoded.dropFirst().dropLast())
}

func render(_ v: OPACKValue) -> String {
    switch v {
    case .bool(let b): return b ? "true" : "false"
    case .null: return "null"
    case .uuid(let u): return "uuid(\(u.uuidString))"
    case .int(let i): return "\(i)"
    case .double(let d): return "\(d)"
    case .string(let s): return quote(s)
    case .data(let d):
        var s = "h'\(hex(d))'"
        if d.starts(with: Data("bplist00".utf8)) {
            s += " /*bplist \(d.count)B*/"
        } else if d.count > 1, let inner = try? OPACK.decode(d), inner.pairs != nil, OPACK.encode(inner).count == d.count {
            s += " /*opack: \(render(inner))*/"
        }
        return s
    case .array(let items): return "[" + items.map(render).joined(separator: ", ") + "]"
    case .dictionary(let pairs):
        return "{" + pairs.map { "\(render($0.key)): \(render($0.value))" }.joined(separator: ", ") + "}"
    }
}

let tlvNames: [UInt8: String] = [0: "method", 1: "identifier", 2: "salt", 3: "publicKey", 4: "proof", 5: "encryptedData",
                                 6: "seqNo", 7: "error", 8: "backOff", 10: "signature", 0x11: "name/info", 0x13: "flags",
                                 0x1B: "tag27"]

func renderTLV(_ d: Data) -> String {
    guard let tlv = try? TLV8.decode(d) else { return "h'\(hex(d))'" }
    return "TLV{" + tlv.keys.sorted().map { k in
        let v = tlv[k]!
        let shown = v.count > 48 ? "\(v.count)B:\(hex(v.prefix(16)))..." : hex(v)
        return "\(tlvNames[k] ?? String(format: "0x%02x", k))=\(shown)"
    }.joined(separator: ", ") + "}"
}

let frameNames: [UInt8: String] = [1: "NoOp", 3: "PS_Start", 4: "PS_Next", 5: "PV_Start", 6: "PV_Next",
                                   7: "U_OPACK", 8: "E_OPACK", 9: "P_OPACK"]

func describe(_ type: UInt8, _ payload: Data) -> String {
    let name = frameNames[type] ?? "type\(type)"
    guard !payload.isEmpty else { return "\(name) (empty)" }
    guard let msg = try? OPACK.decode(payload) else { return "\(name) raw h'\(hex(payload))'" }
    if [3, 4, 5, 6].contains(type), case .dictionary(let pairs) = msg {
        let shown = pairs.map { p -> String in
            if p.key == .string("_pd"), let d = p.value.dataValue { return "\"_pd\": \(renderTLV(d))" }
            return "\(render(p.key)): \(render(p.value))"
        }
        return "\(name) {" + shown.joined(separator: ", ") + "}"
    }
    let kind: String = switch msg["_t"]?.intValue {
    case 1: "event"
    case 2: "request"
    case 3: "response"
    default: "msg"
    }
    let ident = msg["_i"]?.stringValue ?? "-"
    let xid = msg["_x"].map(render) ?? "-"
    return "\(name) \(kind) \(ident) x=\(xid) \(render(msg))"
}

// MARK: Identity

struct Identity: Codable {
    var pairingID: String
    var ltsk: Data
    var rpBA: String
    var rpHN: String
    var rpHA: String
    var rpHI: String
    var rpAD: String
}

struct Controller: Codable {
    var id: String
    var ltpk: Data
    var name: String
    var pairedAt: Date
}

func randomHex(_ n: Int) -> String { hex(Data((0..<n).map { _ in UInt8.random(in: 0...255) })) }

let identityPath = baseDir + "/identity.json"
let controllersPath = baseDir + "/controllers.json"

let identity: Identity = {
    if let data = FileManager.default.contents(atPath: identityPath),
       let id = try? JSONDecoder().decode(Identity.self, from: data) { return id }
    let ba = (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined(separator: ":")
    let id = Identity(pairingID: UUID().uuidString, ltsk: Curve25519.Signing.PrivateKey().rawRepresentation,
                      rpBA: ba, rpHN: randomHex(6), rpHA: randomHex(6), rpHI: randomHex(6), rpAD: randomHex(6))
    do {
        try JSONEncoder().encode(id).write(to: URL(fileURLWithPath: identityPath))
    } catch {
        fatalError("Failed to write identity: \(error)")
    }
    return id
}()
let ltsk: Curve25519.Signing.PrivateKey = {
    do {
        return try Curve25519.Signing.PrivateKey(rawRepresentation: identity.ltsk)
    } catch {
        fatalError("Failed to load signing key: \(error)")
    }
}()
let pairingID = Data(identity.pairingID.utf8)

let controllersLock = NSLock()
func loadControllers() -> [Controller] {
    guard let data = FileManager.default.contents(atPath: controllersPath) else { return [] }
    return (try? JSONDecoder().decode([Controller].self, from: data)) ?? []
}

func saveController(_ c: Controller) {
    controllersLock.lock()
    defer { controllersLock.unlock() }
    var all = loadControllers().filter { $0.id != c.id }
    all.append(c)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted]
    try? enc.encode(all).write(to: URL(fileURLWithPath: controllersPath))
}

struct SavedPairing: Codable {
    var service: AppleTVService
    var credentials: AppleTVCredentials
}

let upstream: SavedPairing = {
    guard let data = FileManager.default.contents(atPath: upstreamPath),
          let saved = try? JSONDecoder().decode(SavedPairing.self, from: data) else {
        FileHandle.standardError.write(Data("Cannot read upstream credentials at \(upstreamPath)\n".utf8))
        exit(1)
    }
    return saved
}()

// MARK: Frame link

final class FrameLink: @unchecked Sendable {
    let connection: NWConnection
    let label: String
    let frames: AsyncStream<(header: Data, payload: Data)>
    private let continuation: AsyncStream<(header: Data, payload: Data)>.Continuation
    private let lock = NSLock()
    private var cipher: FrameCipher?
    private var buffer = Data()
    private let queue: DispatchQueue

    init(_ connection: NWConnection, label: String) {
        self.connection = connection
        self.label = label
        queue = DispatchQueue(label: "atvproxy.\(label)")
        (frames, continuation) = AsyncStream.makeStream()
    }

    func start() async throws {
        let once = NSLock()
        nonisolated(unsafe) var done = false
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            @Sendable func finish(_ error: Error?) {
                once.lock()
                defer { once.unlock() }
                guard !done else { return }
                done = true
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: finish(nil)
                case .failed(let e), .waiting(let e):
                    finish(e)
                    self?.cancel()
                case .cancelled:
                    finish(AppleTVError.connectionFailed("cancelled"))
                    self?.continuation.finish()
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 6) { finish(AppleTVError.timeout) }
        }
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.lock()
                self.buffer.append(data)
                let frames = Frame.split(&self.buffer)
                self.lock.unlock()
                for f in frames { self.continuation.yield(f) }
            }
            if error != nil || complete {
                self.continuation.finish()
                self.connection.cancel()
            } else {
                self.receive()
            }
        }
    }

    func enableEncryption(output: Data, input: Data) {
        lock.lock()
        cipher = FrameCipher(outputKey: output, inputKey: input)
        lock.unlock()
    }

    var encrypted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cipher != nil
    }

    func open(_ header: Data, _ payload: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard cipher != nil, !payload.isEmpty else { return payload }
        return try cipher!.open(payload, header: header)
    }

    func send(_ type: UInt8, _ plaintext: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        var body = plaintext
        var length = plaintext.count
        if cipher != nil, !plaintext.isEmpty { length += Frame.tagLength }
        let header = Frame.header(type, length: length)
        if cipher != nil, !plaintext.isEmpty { body = try cipher!.seal(plaintext, header: header) }
        connection.send(content: header + body, completion: .contentProcessed { _ in })
    }

    func send(_ type: UInt8, _ message: OPACKValue) throws { try send(type, OPACK.encode(message)) }

    func cancel() {
        connection.cancel()
        continuation.finish()
    }
}

// MARK: SRP server

struct SRPServer {
    let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let v: BigUInt
    let b: BigUInt
    let publicKey: BigUInt

    init(pin: String) {
        v = SRPClient.verifier(salt: salt, password: pin).v
        let group = SRPClient.group
        while true {
            let b = SRPClient.randomPrivateKey()
            let bigB = group.reduce(group.multiply(SRPClient.multiplier, v) + group.power(SRPClient.generator, b))
            if bigB.bytes().count == SRPClient.length {
                self.b = b
                publicKey = bigB
                return
            }
        }
    }

    /// Checks the client's proof; returns (session key, server proof). Tries the
    /// padded and unpadded encodings implementations disagree on.
    func verify(clientPublicKey a: Data, proof: Data) -> (key: Data, serverProof: Data, variant: String)? {
        let group = SRPClient.group
        let bigA = BigUInt(bytes: a)
        guard !group.reduce(bigA).isZero else { return nil }
        let hash = SRPClient.hash
        let pad = SRPClient.pad
        let n = SRPClient.prime
        let xor = Data(zip(hash(n.bytes()), hash(SRPClient.generator.bytes())).map { $0 ^ $1 })
        let hu = hash(Data(SRPClient.username.utf8))
        let aForms = [("Araw", a), ("Apad", pad(bigA)), ("Amin", bigA.bytes())]
        let bForms = [("Bmin", publicKey.bytes()), ("Bpad", pad(publicKey))]
        for (uName, u) in [("upad", hash(pad(bigA), pad(publicKey))), ("umin", hash(bigA.bytes(), publicKey.bytes()))] {
            let s = group.power(group.multiply(bigA, group.power(v, BigUInt(bytes: u))), b)
            for (sName, sBytes) in [("Smin", s.bytes()), ("Spad", pad(s))] {
                let k = hash(sBytes)
                for (aName, aBytes) in aForms {
                    for (bName, bBytes) in bForms where hash(xor, hu, salt, aBytes, bBytes, k) == proof {
                        return (k, hash(aBytes, proof, k), [uName, sName, aName, bName].joined(separator: ","))
                    }
                }
            }
        }
        return nil
    }
}

// MARK: Session

actor ProxySession {
    let id: Int
    let down: FrameLink
    var up: FrameLink?
    var upReady = false
    var upStarted = false
    var queued: [(UInt8, Data)] = []
    var systemInfoXIDs: Set<Int64> = []

    var srp: SRPServer?
    var setupKey: Data?
    var verifyShared: Data?
    var verifyEphemeral: Curve25519.KeyAgreement.PrivateKey?
    var verifyClientPublic: Data?

    init(id: Int, connection: NWConnection) {
        self.id = id
        down = FrameLink(connection, label: "down\(id)")
    }

    func note(_ s: String) { log.line("#\(id) \(s)") }

    func run() async {
        note("iPhone connected from \(down.connection.endpoint)")
        recorder.append(id: id, type: 0, plain: Data(), direction: "connect")
        do { try await down.start() } catch {
            note("downstream failed to start: \(error)")
            return
        }
        for await frame in down.frames {
            handleDown(frame.header, frame.payload)
        }
        note("iPhone side closed")
        up?.cancel()
    }

    private func handleDown(_ header: Data, _ payload: Data) {
        let type = header[header.startIndex]
        if !down.encrypted {
            note("iPhone->proxy " + describe(type, payload))
            guard let msg = try? OPACK.decode(payload) else { return }
            switch type {
            case 3, 4: pairSetup(msg)
            case 5, 6: pairVerify(msg)
            default: queued.append((type, payload))
            }
            return
        }
        var plain: Data
        do { plain = try down.open(header, payload) } catch {
            note("iPhone->proxy could not decrypt frame type \(type): \(error)")
            down.cancel()
            return
        }
        note("iPhone->TV " + describe(type, plain))
        recorder.append(id: id, type: type, plain: plain)
        if nsShift != 0, let msg = try? OPACK.decode(plain), msg["_i"]?.stringValue == "_hidT", var pairs = msg.pairs,
           let ci = pairs.firstIndex(where: { $0.key == "_c" }), var content = pairs[ci].value.pairs,
           let ni = content.firstIndex(where: { $0.key == "_ns" }), let ns = content[ni].value.intValue {
            content[ni].value = .int(ns + nsShift)
            pairs[ci].value = OPACKValue.dictionary(content)
            plain = OPACK.encode(OPACKValue.dictionary(pairs))
            note("shifted _ns \(ns) -> \(ns + nsShift)")
        }
        if let msg = try? OPACK.decode(plain), msg["_i"]?.stringValue == "_systemInfo", let x = msg["_x"]?.intValue {
            systemInfoXIDs.insert(x)
        }
        if burstMillis > 0, upReady, let up {
            let isTouch = (try? OPACK.decode(plain))?["_i"]?.stringValue == "_hidT"
            let now = ContinuousClock.now
            let idle = lastTouch.map { now - $0 > .milliseconds(300) } ?? true
            if isTouch { lastTouch = now }
            if holding {
                held.append((type, plain))
                return
            }
            if isTouch, idle {
                holding = true
                held = [(type, plain)]
                note("holding touches \(burstMillis) ms")
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(burstMillis))
                    await self?.releaseHeld(up: up)
                }
                return
            }
        }
        if upReady, let up {
            try? up.send(type, plain)
        } else {
            queued.append((type, plain))
        }
    }

    private func releaseHeld(up: FrameLink) {
        let frames = held
        held = []
        holding = false
        for (t, p) in frames { try? up.send(t, p) }
        note("released \(frames.count) held frame(s)")
    }

    private var holding = false
    private var held: [(UInt8, Data)] = []
    private var lastTouch: ContinuousClock.Instant?

    // Pair-setup, accessory side (HAP M1...M6 over Companion PS_ frames).
    private func pairSetup(_ msg: OPACKValue) {
        guard let pd = msg["_pd"]?.dataValue, let tlv = try? TLV8.decode(pd), let seq = tlv[6]?.first else {
            note("pair-setup frame without _pd")
            return
        }
        func reply(_ items: [(UInt8, Data)], extra: [OPACKPair] = []) {
            let message = OPACKValue.dictionary([OPACKPair("_pd", .data(TLV8.encode(items)))] + extra)
            note("proxy->iPhone " + describe(4, OPACK.encode(message)))
            try? down.send(4, message)
        }
        switch seq {
        case 1:
            let server = SRPServer(pin: pin)
            srp = server
            note("pair-setup M1 (method=\(tlv[0].map(hex) ?? "-"), flags=\(tlv[0x13].map(hex) ?? "-")). PIN is \(pin)")
            reply([(6, Data([2])), (2, server.salt), (3, server.publicKey.bytes()), (0x1B, Data([1]))],
                  extra: [OPACKPair("_pwTy", 1)])
        case 3:
            guard let srp, let a = tlv[3], let proof = tlv[4],
                  let result = srp.verify(clientPublicKey: a, proof: proof) else {
                note("pair-setup M3: proof mismatch (wrong PIN?)")
                reply([(6, Data([4])), (7, Data([2]))])
                return
            }
            note("pair-setup M3: proof OK (\(result.variant))")
            setupKey = result.key
            reply([(6, Data([4])), (4, result.serverProof)])
        case 5:
            guard let key = setupKey, let sealed = tlv[5] else { return }
            let encKey = HAPCrypto.hkdf(key, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
            guard let plain = try? HAPCrypto.open(sealed, key: encKey, nonce: HAPCrypto.labelNonce("PS-Msg05")),
                  let inner = try? TLV8.decode(plain), let cid = inner[1], let cpk = inner[3], let sig = inner[10],
                  let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: cpk) else {
                note("pair-setup M5: could not decrypt or parse")
                reply([(6, Data([6])), (7, Data([2]))])
                return
            }
            let deviceX = HAPCrypto.hkdf(key, salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info")
            guard pk.isValidSignature(sig, for: deviceX + cid + cpk) else {
                note("pair-setup M5: bad controller signature")
                reply([(6, Data([6])), (7, Data([2]))])
                return
            }
            let info = inner[0x11].flatMap { try? OPACK.decode($0) }
            note("pair-setup M5: controller id=\(String(data: cid, encoding: .utf8) ?? hex(cid)) other tags=\(inner.keys.sorted()) info=\(info.map(render) ?? "-")")
            saveController(Controller(id: String(data: cid, encoding: .utf8) ?? "hex:" + hex(cid), ltpk: cpk,
                                      name: info?["name"]?.stringValue ?? "?", pairedAt: Date()))
            let accX = HAPCrypto.hkdf(key, salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info")
            let ourPK = ltsk.publicKey.rawRepresentation
            do {
                let ourSig = try ltsk.signature(for: accX + pairingID + ourPK)
                let blob = OPACK.encode(["name": .string(serviceName), "model": "AppleTV14,1",
                                         "wifiMAC": .data(unhex(identity.rpBA.replacingOccurrences(of: ":", with: ""))),
                                         "mac": .data(unhex(identity.rpBA.replacingOccurrences(of: ":", with: "")))])
                let out = TLV8.encode([(1, pairingID), (3, ourPK), (10, ourSig), (0x11, blob)])
                let enc = try HAPCrypto.seal(out, key: encKey, nonce: HAPCrypto.labelNonce("PS-Msg06"))
                reply([(6, Data([6])), (5, enc)])
                note("pair-setup complete; controller saved to \(controllersPath)")
            } catch {
                note("pair-setup M5: failed to sign or seal response: \(error)")
                reply([(6, Data([6])), (7, Data([2]))])
            }
        default:
            note("pair-setup: unexpected seqNo \(seq)")
        }
    }

    // Pair-verify, accessory side.
    private func pairVerify(_ msg: OPACKValue) {
        guard let pd = msg["_pd"]?.dataValue, let tlv = try? TLV8.decode(pd), let seq = tlv[6]?.first else {
            note("pair-verify frame without _pd")
            return
        }
        func reply(_ items: [(UInt8, Data)]) {
            let message: OPACKValue = ["_pd": .data(TLV8.encode(items))]
            note("proxy->iPhone " + describe(6, OPACK.encode(message)))
            try? down.send(6, message)
        }
        switch seq {
        case 1:
            guard let clientPub = tlv[3], let peer = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: clientPub) else { return }
            let eph = Curve25519.KeyAgreement.PrivateKey()
            do {
                let shared = try eph.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
                let ephPub = eph.publicKey.rawRepresentation
                let sig = try ltsk.signature(for: ephPub + pairingID + clientPub)
                let key = HAPCrypto.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
                let enc = try HAPCrypto.seal(TLV8.encode([(1, pairingID), (10, sig)]), key: key, nonce: HAPCrypto.labelNonce("PV-Msg02"))
                verifyEphemeral = eph
                verifyShared = shared
                verifyClientPublic = clientPub
                note("pair-verify M1 (_auTy=\(msg["_auTy"].map(render) ?? "-"))")
                reply([(6, Data([2])), (3, ephPub), (5, enc)])
            } catch {
                note("pair-verify M1: failed to sign or seal response: \(error)")
                reply([(6, Data([2])), (7, Data([2]))])
            }
        case 3:
            guard let shared = verifyShared, let eph = verifyEphemeral, let clientPub = verifyClientPublic,
                  let sealed = tlv[5] else { return }
            let key = HAPCrypto.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
            guard let plain = try? HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.labelNonce("PV-Msg03")),
                  let inner = try? TLV8.decode(plain), let cid = inner[1], let sig = inner[10] else {
                note("pair-verify M3: could not decrypt")
                reply([(6, Data([4])), (7, Data([2]))])
                return
            }
            let idString = String(data: cid, encoding: .utf8) ?? "hex:" + hex(cid)
            guard let controller = loadControllers().first(where: { $0.id == idString }),
                  let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: controller.ltpk),
                  pk.isValidSignature(sig, for: clientPub + cid + eph.publicKey.rawRepresentation) else {
                note("pair-verify M3: unknown controller \(idString) or bad signature; asking it to pair")
                reply([(6, Data([4])), (7, Data([2]))])
                return
            }
            note("pair-verify OK for controller \(idString) (\(controller.name))")
            reply([(6, Data([4]))])
            down.enableEncryption(output: HAPCrypto.hkdf(shared, salt: "", info: "ServerEncrypt-main"),
                                  input: HAPCrypto.hkdf(shared, salt: "", info: "ClientEncrypt-main"))
            if !upStarted {
                upStarted = true
                Task { await self.connectUpstream() }
            }
        default:
            note("pair-verify: unexpected seqNo \(seq)")
        }
    }

    /// Swaps the real TV's identifiers in its `_systemInfo` reply for the proxy's.
    private func rewriteSystemInfo(_ plain: Data) -> Data? {
        guard let msg = try? OPACK.decode(plain), let x = msg["_x"]?.intValue, systemInfoXIDs.contains(x),
              msg["_t"]?.intValue == 3, case .dictionary(var top) = msg,
              let ci = top.firstIndex(where: { $0.key == .string("_c") }), case .dictionary(let content) = top[ci].value
        else { return nil }
        let drop: Set<String> = ["_idsID", "_hkID", "_hkUID", "_idsCID", "_spID"]
        let replace: [String: OPACKValue] = [
            "_mRtID": .string(identity.pairingID), "_mrID": .string(identity.pairingID), "name": .string(serviceName),
            "_lP": .int(Int64(listener.port?.rawValue ?? 0)), "_pubID": .string(identity.rpBA), "_i": .string(identity.rpHI),
        ]
        let newContent = content.compactMap { p -> OPACKPair? in
            guard let k = p.key.stringValue else { return p }
            if drop.contains(k) { return nil }
            return replace[k].map { OPACKPair(p.key, $0) } ?? p
        }
        top[ci].value = .dictionary(newContent)
        return OPACK.encode(.dictionary(top))
    }

    // MARK: Upstream

    private func connectUpstream() async {
        let svc = upstream.service
        note("connecting upstream to \(svc.name) \(svc.host):\(svc.port)")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let link = FrameLink(NWConnection(host: NWEndpoint.Host(svc.host), port: NWEndpoint.Port(rawValue: svc.port)!,
                                          using: NWParameters(tls: nil, tcp: tcp)), label: "up\(id)")
        up = link
        var frames = link.frames.makeAsyncIterator()
        do {
            try await link.start()
            var verify = PairVerify(credentials: upstream.credentials)
            func exchange(_ type: UInt8, _ message: OPACKValue) async throws -> OPACKValue {
                note("proxy->TV " + describe(type, OPACK.encode(message)))
                try link.send(type, message)
                guard let f = await frames.next() else { throw AppleTVError.connectionFailed("TV closed during verify") }
                note("TV->proxy " + describe(f.header[f.header.startIndex], f.payload))
                return try OPACK.decode(f.payload)
            }
            let m2 = try await exchange(5, ["_pd": .data(verify.m1()), "_auTy": 4, "_x": .int(Int64.random(in: 0..<0x10000))])
            guard let m2d = m2["_pd"]?.dataValue else { throw AppleTVError.notPaired }
            let m3 = try verify.m3(fromM2: m2d)
            let m4 = try await exchange(6, ["_pd": .data(m3), "_x": .int(Int64.random(in: 0..<0x10000))])
            if let m4d = m4["_pd"]?.dataValue { try verify.handleM4(m4d) }
            let keys = verify.sessionKeys()
            link.enableEncryption(output: keys.output, input: keys.input)
        } catch {
            note("upstream verify failed: \(error); closing iPhone side")
            link.cancel()
            down.cancel()
            return
        }
        note("upstream verified; flushing \(queued.count) queued frame(s)")
        recorder.append(id: id, type: 0, plain: Data(), direction: "verified")
        for (type, plain) in queued { try? link.send(type, plain) }
        queued = []
        upReady = true
        if let injectPath {
            Task.detached { [id] in
                try? await Task.sleep(for: .milliseconds(Int(injectAfter * 1000)))
                await injectTouches(injectPath, into: link) { log.line("#\(id) INJECT \($0)") }
            }
        }
        while let f = await frames.next() {
            let type = f.header[f.header.startIndex]
            do {
                var plain = try link.open(f.header, f.payload)
                note("TV->iPhone " + describe(type, plain))
                recorder.append(id: id, type: type, plain: plain, direction: "down")
                if rewriteSysInfo, let rewritten = rewriteSystemInfo(plain) {
                    plain = rewritten
                    note("REWROTE _systemInfo response, sending: " + describe(type, plain))
                }
                try down.send(type, plain)
            } catch {
                note("TV->proxy could not decrypt/forward: \(error)")
                break
            }
        }
        note("TV side closed")
        down.cancel()
    }
}

// MARK: Recording and replay

/// Appends every decrypted iPhone->TV frame to rec-<session>.jsonl as {w: wall seconds, type, hex}.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    func append(id: Int, type: UInt8, plain: Data, direction: String = "up") {
        let line = String(format: "{\"w\":%.6f,\"type\":%d,\"dir\":\"%@\",\"hex\":\"%@\"}\n",
                          Date().timeIntervalSince1970, type, direction, hex(plain))
        lock.lock()
        defer { lock.unlock() }
        let path = baseDir + "/rec-\(id).jsonl"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}
let recorder = Recorder()

struct Recorded: Decodable {
    let w: Double
    let type: UInt8
    let dir: String?
    let hex: String
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ v: T) { stored = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

func setContent(_ plain: Data, _ key: String, _ transform: (Int64) -> Int64) -> Data {
    guard let msg = try? OPACK.decode(plain), var pairs = msg.pairs,
          let ci = pairs.firstIndex(where: { $0.key == "_c" }), var content = pairs[ci].value.pairs,
          let ni = content.firstIndex(where: { $0.key == .string(key) }), let v = content[ni].value.intValue else { return plain }
    content[ni].value = .int(transform(v))
    pairs[ci].value = .dictionary(content)
    return OPACK.encode(.dictionary(pairs))
}

/// Sends only the _hidT frames of a recording over an existing link, keeping their spacing.
func injectTouches(_ path: String, into link: FrameLink, note: (String) -> Void) async {
    let all = (try? String(contentsOfFile: path, encoding: .utf8))?
        .split(separator: "\n")
        .compactMap { try? JSONDecoder().decode(Recorded.self, from: Data($0.utf8)) } ?? []
    let touches = all.filter { r in
        (r.dir ?? "up") == "up" && (try? OPACK.decode(unhex(r.hex)))?["_i"]?.stringValue == "_hidT"
    }
    guard let first = touches.first else { return note("no touches in \(path)") }
    note("injecting \(touches.count) touch frames")
    let shift = Int64((Date().timeIntervalSince1970 - first.w) * 1e9)
    let start = ContinuousClock.now
    for record in touches {
        let deadline = start + .microseconds(Int64((record.w - first.w) * 1e6))
        try? await Task.sleep(until: deadline - .milliseconds(60), clock: .continuous)
        while ContinuousClock.now < deadline {}
        var plain = setContent(unhex(record.hex), "_ns") { $0 + shift }
        if let msg = try? OPACK.decode(plain), var pairs = msg.pairs, let xi = pairs.firstIndex(where: { $0.key == "_x" }),
           let x = pairs[xi].value.intValue {
            pairs[xi].value = .int(x + 500_000_000)
            plain = OPACK.encode(.dictionary(pairs))
        }
        note("-> " + describe(record.type, plain))
        try? link.send(record.type, plain)
    }
    note("inject done")
}

/// Sends a recording to the TV over a fresh upstream session, keeping each
/// frame's bytes and spacing. Only _hidT _ns moves, by the time since recording.
func replay(_ path: String, skip: Set<String>, from: Double?, compress: Bool, xShift: Int64) async {
    func note(_ s: String) { log.line("R \(s)") }
    let all = (try? String(contentsOfFile: path, encoding: .utf8))?
        .split(separator: "\n")
        .compactMap { try? JSONDecoder().decode(Recorded.self, from: Data($0.utf8)) } ?? []
    // The timeline starts at the iPhone's connect, so the replay keeps the
    // live gap between connecting, verifying and the first frame.
    let records = all.filter { ($0.dir ?? "up") == "up" }
    guard let first = all.first(where: { $0.dir == "connect" }) ?? records.first else {
        return note("empty recording \(path)")
    }
    let svc = upstream.service
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let link = FrameLink(NWConnection(host: NWEndpoint.Host(svc.host), port: NWEndpoint.Port(rawValue: svc.port)!,
                                      using: NWParameters(tls: nil, tcp: tcp)), label: "replay")
    var frames = link.frames.makeAsyncIterator()
    let connectStart = ContinuousClock.now
    do {
        try await link.start()
        var verify = PairVerify(credentials: upstream.credentials)
        try link.send(5, ["_pd": .data(verify.m1()), "_auTy": 4, "_x": .int(Int64.random(in: 0..<0x10000))])
        guard let f2 = await frames.next(), let m2 = try OPACK.decode(f2.payload)["_pd"]?.dataValue else {
            throw AppleTVError.notPaired
        }
        try link.send(6, ["_pd": .data(try verify.m3(fromM2: m2)), "_x": .int(Int64.random(in: 0..<0x10000))])
        guard let f4 = await frames.next() else { throw AppleTVError.notPaired }
        if let m4 = try OPACK.decode(f4.payload)["_pd"]?.dataValue { try verify.handleM4(m4) }
        let keys = verify.sessionKeys()
        link.enableEncryption(output: keys.output, input: keys.input)
    } catch {
        return note("verify failed: \(error)")
    }
    let verifyMillis = (ContinuousClock.now - connectStart) / .milliseconds(1)
    note("replaying \(records.count) frames from \(path), skipping \(skip.sorted()); verify took \(Int(verifyMillis)) ms")
    let rest = frames
    let tvSID = Box<Int64>(0)
    let startX = Box<Int64>(-1)
    let newSID = Int64(UInt32.random(in: 1...UInt32.max / 2))
    Task {
        var it = rest
        while let f = await it.next() {
            if let p = try? link.open(f.header, f.payload) {
                note("TV-> " + describe(f.header[f.header.startIndex], p))
                if let m = try? OPACK.decode(p), m["_x"]?.intValue == startX.value, let sid = m["_c"]?["_sid"]?.intValue {
                    tvSID.value = sid
                }
            }
        }
    }
    let shift = rawNS ? 0 : Int64((Date().timeIntervalSince1970 - first.w) * 1e9)
    // The connect mark is a moment before pair-verify ran; frames are due relative to it.
    let start = ContinuousClock.now - .milliseconds(Int64(verifyMillis))
    var gapCut = 0.0
    var last = first.w
    for record in records {
        // With --compress, idle gaps over 2 s shrink to 2 s.
        let gap = record.w - last
        last = record.w
        if compress, gap > 2, from == nil || record.w - first.w > from! { gapCut += gap - 2 }
        let due = record.w - first.w - gapCut
        // Timer wake-ups after an idle pause run tens of ms late, so sleep to
        // within 60 ms and spin the rest.
        let deadline = start + .microseconds(Int64(due * 1e6))
        try? await Task.sleep(until: deadline - .milliseconds(60), clock: .continuous)
        while ContinuousClock.now < deadline {}
        var plain = unhex(record.hex)
        if let msg = try? OPACK.decode(plain), let name = msg["_i"]?.stringValue {
            if skip.contains(name) { continue }
            if xShift != 0, var pairs = msg.pairs, let xi = pairs.firstIndex(where: { $0.key == "_x" }),
               let x = pairs[xi].value.intValue {
                pairs[xi].value = .int(x + xShift)
                plain = OPACK.encode(OPACKValue.dictionary(pairs))
            }
            if freshSID, name == "_sessionStart" {
                startX.value = msg["_x"]?.intValue ?? -1
                plain = setContent(plain, "_sid") { _ in newSID }
            }
            if freshSID, name == "_sessionStop", tvSID.value != 0 {
                plain = setContent(plain, "_sid") { _ in Int64(bitPattern: UInt64(tvSID.value) << 32 | UInt64(newSID)) }
            }
            if name == "_hidT", !rawNS || reencode, let msg = try? OPACK.decode(plain), var pairs = msg.pairs,
               let ci = pairs.firstIndex(where: { $0.key == "_c" }), var content = pairs[ci].value.pairs,
               let ni = content.firstIndex(where: { $0.key == "_ns" }), let ns = content[ni].value.intValue {
                content[ni].value = .int(ns + shift)
                pairs[ci].value = .dictionary(content)
                plain = OPACK.encode(.dictionary(pairs))
            }
            note("-> " + describe(record.type, plain))
        }
        try? link.send(record.type, plain)
    }
    try? await Task.sleep(for: .seconds(2))
    note("replay done")
}

if let path = option("--replay") {
    let skip = Set((option("--skip") ?? "").split(separator: ",").map(String.init))
    let from = option("--from").flatMap(Double.init)
    Task {
        let xShift = option("--x-shift").flatMap(Int64.init) ?? 0
        await replay(path, skip: skip, from: from, compress: arguments.contains("--compress"), xShift: xShift)
        exit(0)
    }
    dispatchMain()
}

// MARK: Listener

let txt: [String: String] = [
    "rpMac": "1",
    "rpHN": identity.rpHN,
    "rpFl": "0x367A2",
    "rpHA": identity.rpHA,
    "rpMd": "AppleTV14,1",
    "rpVr": "715.2",
    "rpAD": identity.rpAD,
    "rpHI": identity.rpHI,
    "rpBA": identity.rpBA,
    "rpMRtID": identity.pairingID,
]

let tcp = NWProtocolTCP.Options()
tcp.noDelay = true
let params = NWParameters(tls: nil, tcp: tcp)
params.includePeerToPeer = false
let listener = try NWListener(using: params, on: listenPort == 0 ? .any : NWEndpoint.Port(rawValue: listenPort)!)
listener.service = NWListener.Service(name: serviceName, type: "_companion-link._tcp", domain: nil,
                                      txtRecord: NWTXTRecord(txt))
var nextID = 0
var sessions: [ProxySession] = []
listener.newConnectionHandler = { connection in
    nextID += 1
    let session = ProxySession(id: nextID, connection: connection)
    sessions.append(session)
    Task { await session.run() }
}
listener.stateUpdateHandler = { state in
    switch state {
    case .ready:
        log.line("listening on port \(listener.port?.rawValue ?? 0) as \"\(serviceName)\" id=\(identity.pairingID) PIN=\(pin); upstream \(upstream.service.name) \(upstream.service.host):\(upstream.service.port)")
        log.line("TXT \(txt.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
    case .failed(let error):
        log.line("listener failed: \(error)")
        exit(1)
    default:
        break
    }
}
listener.serviceRegistrationUpdateHandler = { change in log.line("bonjour: \(change)") }
listener.start(queue: .main)
log.line("atvproxy starting, controllers known: \(loadControllers().map { "\($0.id) (\($0.name))" })")
dispatchMain()
