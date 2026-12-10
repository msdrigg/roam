import CryptoKit
import Foundation

/// HomeKit-style pair-setup and pair-verify crypto (pyatv/auth/hap_srp.py),
/// kept free of I/O so it can be tested offline.
enum HAPCrypto {
    static func hkdf(_ secret: Data, salt: String, info: String) -> Data {
        let key = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: secret),
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// Pairing messages use an 8-byte ASCII label such as "PS-Msg05",
    /// left-padded with zeros to ChaCha20's 12-byte nonce.
    static func labelNonce(_ label: String) -> Data {
        Data(count: 12 - label.utf8.count) + Data(label.utf8)
    }

    static func seal(_ plaintext: Data, key: Data, nonce: Data, aad: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: key),
                                      nonce: ChaChaPoly.Nonce(data: nonce), authenticating: aad)
        return Data(box.ciphertext) + box.tag
    }

    static func open(_ sealed: Data, key: Data, nonce: Data, aad: Data = Data()) throws -> Data {
        guard sealed.count >= 16 else { throw AppleTVError.protocolError("ciphertext too short") }
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonce),
                                           ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return try ChaChaPoly.open(box, using: SymmetricKey(data: key), authenticating: aad)
    }

    static func checkError(_ tlv: [UInt8: Data], step: String) throws {
        guard let raw = tlv[.error]?.first else { return }
        switch TLV8.ErrorCode(rawValue: raw) {
        case .authentication: throw AppleTVError.wrongPIN
        case .backOff, .maxTries:
            let wait = tlv[.backOff].map { d in d.reversed().reduce(0) { $0 << 8 | Int($1) } }
            throw AppleTVError.backOff(seconds: wait)
        case .maxPeers: throw AppleTVError.pairingFailed("Apple TV has too many paired devices")
        case .busy: throw AppleTVError.busy
        default: throw AppleTVError.pairingFailed("Apple TV rejected \(step) (error \(raw))")
        }
    }
}

/// Client side of pair-setup M1...M6.
struct PairSetup: Sendable {
    let clientID: String
    let signingKey: Curve25519.Signing.PrivateKey
    let clientName: String
    private(set) var srp: SRPClient.Result?
    private var serverSalt = Data()
    private var serverKey = Data()

    init(clientID: String = UUID().uuidString, signingKey: Curve25519.Signing.PrivateKey = .init(), clientName: String) {
        self.clientID = clientID
        self.signingKey = signingKey
        self.clientName = clientName
    }

    static func m1() -> Data {
        TLV8.encode([(.method, Data([0x00])), (.seqNo, Data([0x01]))])
    }

    mutating func handleM2(_ data: Data) throws {
        let tlv = try TLV8.decode(data)
        try HAPCrypto.checkError(tlv, step: "pairing")
        guard let salt = tlv[.salt], let key = tlv[.publicKey] else {
            throw AppleTVError.pairingFailed("M2 is missing salt or public key")
        }
        serverSalt = salt
        serverKey = key
    }

    mutating func m3(pin: String) throws -> Data {
        let result = try SRPClient.compute(salt: serverSalt, serverPublicKey: serverKey, password: pin)
        srp = result
        return TLV8.encode([(.seqNo, Data([0x03])), (.publicKey, result.publicKey), (.proof, result.proof)])
    }

    func handleM4(_ data: Data) throws {
        let tlv = try TLV8.decode(data)
        try HAPCrypto.checkError(tlv, step: "the PIN")
        guard let proof = tlv[.proof], let srp else { throw AppleTVError.pairingFailed("M4 is missing proof") }
        guard proof == srp.expectedServerProof else { throw AppleTVError.wrongPIN }
    }

    private var encryptKey: Data {
        HAPCrypto.hkdf(srp?.sessionKey ?? Data(), salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
    }

    func m5() throws -> Data {
        guard let srp else { throw AppleTVError.pairingFailed("M5 before M3") }
        let deviceX = HAPCrypto.hkdf(srp.sessionKey, salt: "Pair-Setup-Controller-Sign-Salt",
                                     info: "Pair-Setup-Controller-Sign-Info")
        let publicKey = signingKey.publicKey.rawRepresentation
        let signature = try signingKey.signature(for: deviceX + Data(clientID.utf8) + publicKey)
        let inner = TLV8.encode([
            (.identifier, Data(clientID.utf8)),
            (.publicKey, publicKey),
            (.signature, signature),
            (.name, OPACK.encode(["name": .string(clientName)])),
        ])
        let sealed = try HAPCrypto.seal(inner, key: encryptKey, nonce: HAPCrypto.labelNonce("PS-Msg05"))
        return TLV8.encode([(.seqNo, Data([0x05])), (.encryptedData, sealed)])
    }

    func handleM6(_ data: Data) throws -> AppleTVCredentials {
        let tlv = try TLV8.decode(data)
        try HAPCrypto.checkError(tlv, step: "pairing")
        guard let sealed = tlv[.encryptedData] else { throw AppleTVError.pairingFailed("M6 is missing data") }
        let plain: Data
        do {
            plain = try HAPCrypto.open(sealed, key: encryptKey, nonce: HAPCrypto.labelNonce("PS-Msg06"))
        } catch {
            throw AppleTVError.pairingFailed("could not decrypt M6")
        }
        let inner = try TLV8.decode(plain)
        // The M6 signature is not checked (pyatv does not either); the TV has
        // already proven knowledge of the PIN through the SRP proof in M4.
        guard let serverID = inner[.identifier], let serverKey = inner[.publicKey], serverKey.count == 32 else {
            throw AppleTVError.pairingFailed("M6 is missing identity")
        }
        return AppleTVCredentials(
            clientID: clientID,
            clientPrivateKey: signingKey.rawRepresentation,
            clientPublicKey: signingKey.publicKey.rawRepresentation,
            serverID: AppleTVCredentials.encodeIdentifier(serverID),
            serverPublicKey: serverKey
        )
    }
}

/// Client side of pair-verify. Produces the session's transport keys.
struct PairVerify: Sendable {
    let credentials: AppleTVCredentials
    let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    private var shared = Data()

    init(credentials: AppleTVCredentials) {
        self.credentials = credentials
    }

    func m1() -> Data {
        TLV8.encode([(.seqNo, Data([0x01])), (.publicKey, ephemeral.publicKey.rawRepresentation)])
    }

    /// Checks the TV's identity from M2 and returns M3.
    mutating func m3(fromM2 data: Data) throws -> Data {
        let tlv = try TLV8.decode(data)
        do { try HAPCrypto.checkError(tlv, step: "verification") } catch AppleTVError.wrongPIN {
            throw AppleTVError.notPaired
        }
        guard let serverEphemeral = tlv[.publicKey], let sealed = tlv[.encryptedData] else {
            throw AppleTVError.protocolError("pair-verify M2 is incomplete")
        }
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverEphemeral)
        shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        let key = HAPCrypto.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")

        let inner = try TLV8.decode(try HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.labelNonce("PV-Msg02")))
        guard let identifier = inner[.identifier], let signature = inner[.signature] else {
            throw AppleTVError.protocolError("pair-verify M2 is missing identity")
        }
        guard identifier == AppleTVCredentials.decodeIdentifier(credentials.serverID) else {
            throw AppleTVError.notPaired
        }
        let ltpk = try Curve25519.Signing.PublicKey(rawRepresentation: credentials.serverPublicKey)
        let ourPublic = ephemeral.publicKey.rawRepresentation
        guard ltpk.isValidSignature(signature, for: serverEphemeral + identifier + ourPublic) else {
            throw AppleTVError.notPaired
        }

        let ltsk = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.clientPrivateKey)
        let clientID = Data(credentials.clientID.utf8)
        let ourSignature = try ltsk.signature(for: ourPublic + clientID + serverEphemeral)
        let reply = TLV8.encode([(.identifier, clientID), (.signature, ourSignature)])
        let sealedReply = try HAPCrypto.seal(reply, key: key, nonce: HAPCrypto.labelNonce("PV-Msg03"))
        return TLV8.encode([(.seqNo, Data([0x03])), (.encryptedData, sealedReply)])
    }

    func handleM4(_ data: Data) throws {
        let tlv = try TLV8.decode(data)
        do { try HAPCrypto.checkError(tlv, step: "verification") } catch AppleTVError.wrongPIN {
            throw AppleTVError.notPaired
        }
    }

    /// (output, input) keys for the encrypted Companion session.
    func sessionKeys() -> (output: Data, input: Data) {
        (HAPCrypto.hkdf(shared, salt: "", info: "ClientEncrypt-main"),
         HAPCrypto.hkdf(shared, salt: "", info: "ServerEncrypt-main"))
    }
}

extension AppleTVCredentials {
    /// The TV's pairing identifier is bytes on the wire; it is normally UTF-8,
    /// anything else is kept as "hex:" so it round-trips exactly.
    static func encodeIdentifier(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8), !s.hasPrefix("hex:") { return s }
        return "hex:" + data.map { String(format: "%02x", $0) }.joined()
    }

    static func decodeIdentifier(_ string: String) -> Data {
        guard string.hasPrefix("hex:") else { return Data(string.utf8) }
        let hex = Array(string.dropFirst(4))
        return Data(stride(from: 0, to: hex.count - 1, by: 2).compactMap { UInt8(String(hex[$0...$0 + 1]), radix: 16) })
    }
}
