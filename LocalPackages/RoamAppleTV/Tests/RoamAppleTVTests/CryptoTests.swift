import CryptoKit
import Foundation
import Testing
@testable import RoamAppleTV

@Suite struct BigUIntTests {
    @Test func bytesRoundTrip() {
        let x = BigUInt(bytes: hex("00000102030405060708090a0b0c0d0e0f10"))
        #expect(x.bytes() == hex("0102030405060708090a0b0c0d0e0f10"))
        #expect(x.bytes(paddedTo: 20) == hex("00000000") + hex("0102030405060708090a0b0c0d0e0f10"))
        #expect(BigUInt(bytes: Data()).isZero)
    }

    @Test func arithmetic() {
        let a = BigUInt(hex: "ffffffffffffffffffffffffffffffff")!
        let one = BigUInt(1)
        #expect((a + one).bytes() == hex("0100000000000000000000000000000000"))
        #expect(((a + one) - one) == a)
        #expect((a * a).bytes() == hex("fffffffffffffffffffffffffffffffe00000000000000000000000000000001"))
    }

    @Test func modularPower() {
        let m = Montgomery(modulus: BigUInt(1_000_000_007))
        #expect(m.power(BigUInt(2), BigUInt(10)) == BigUInt(1024))
        #expect(m.power(BigUInt(3), BigUInt(1_000_000_006)) == BigUInt(1))
        #expect(m.power(BigUInt(123_456_789), BigUInt(0)) == BigUInt(1))
        #expect(m.reduce(BigUInt(2_000_000_015)) == BigUInt(1))
        #expect(m.reduce(BigUInt(UInt64.max)) == BigUInt(UInt64.max % 1_000_000_007))
        #expect(m.multiply(BigUInt(UInt64.max), BigUInt(UInt64.max)) ==
            BigUInt((UInt64.max % 1_000_000_007) * (UInt64.max % 1_000_000_007) % 1_000_000_007))

        let p = SRPClient.prime
        #expect(SRPClient.group.power(SRPClient.generator, p - BigUInt(1)) == BigUInt(1))
    }
}

@Suite struct SRPTests {
    func check(_ v: SRPVectors.Vector) throws {
        let (_, verifier) = SRPClient.verifier(salt: hex(v.salt), username: v.username, password: v.password)
        #expect(verifier.bytes(paddedTo: 384) == hex(v.v))

        let result = try #require(SRPClient.compute(
            salt: hex(v.salt), serverPublicKey: hex(v.B), username: v.username, password: v.password,
            privateKey: BigUInt(bytes: hex(v.a))
        ))
        #expect(result.publicKey == hex(v.A))
        #expect(result.sessionKey == hex(v.K))
        #expect(result.proof == hex(v.M1))
        #expect(result.expectedServerProof == hex(v.M2))
    }

    @Test func homeKitSpecificationVector() throws { try check(SRPVectors.alice) }

    @Test func pairSetupVector() throws { try check(SRPVectors.pairSetup) }

    @Test func degenerateServerKeyIsRejected() {
        #expect(SRPClient.compute(salt: hex("00"), serverPublicKey: Data(count: 384), password: "1234",
                                  privateKey: BigUInt(7)) == nil)
        #expect(SRPClient.compute(salt: hex("00"), serverPublicKey: SRPClient.prime.bytes(), password: "1234",
                                  privateKey: BigUInt(7)) == nil)
    }
}

@Suite struct FrameTests {
    @Test func nonceIsLittleEndianCounter() {
        #expect(FrameCipher.nonce(0) == Data(count: 12))
        #expect(FrameCipher.nonce(0x0102) == hex("020100000000000000000000"))
    }

    @Test func encryptedFramesRoundTrip() throws {
        let k1 = Data(repeating: 1, count: 32), k2 = Data(repeating: 2, count: 32)
        var client = FrameCipher(outputKey: k1, inputKey: k2)
        var server = FrameCipher(outputKey: k2, inputKey: k1)
        for i in 0..<5 {
            let payload = OPACK.encode(["_i": "_hidC", "_x": .int(Int64(i))])
            let header = Frame.header(FrameType.encryptedOPACK.rawValue, length: payload.count + Frame.tagLength)
            let sealed = try client.seal(payload, header: header)
            #expect(sealed.count == payload.count + 16)
            #expect(try server.open(sealed, header: header) == payload)

            let reply = Data("reply \(i)".utf8)
            let replyHeader = Frame.header(8, length: reply.count + 16)
            #expect(try client.open(try server.seal(reply, header: replyHeader), header: replyHeader) == reply)
        }
    }

    @Test func tamperingIsDetected() throws {
        let k = Data(repeating: 9, count: 32)
        var a = FrameCipher(outputKey: k, inputKey: k)
        var b = FrameCipher(outputKey: k, inputKey: k)
        let header = Frame.header(8, length: 19)
        var sealed = try a.seal(Data("abc".utf8), header: header)
        sealed[0] ^= 1
        #expect(throws: (any Error).self) { try b.open(sealed, header: header) }

        var c = FrameCipher(outputKey: k, inputKey: k)
        var d = FrameCipher(outputKey: k, inputKey: k)
        let good = try c.seal(Data("abc".utf8), header: header)
        #expect(throws: (any Error).self) { try d.open(good, header: Frame.header(7, length: 19)) }
    }

    @Test func splitHandlesPartialFrames() {
        var buffer = Frame.header(8, length: 3) + Data([1, 2, 3]) + Frame.header(7, length: 2) + Data([9])
        let frames = Frame.split(&buffer)
        #expect(frames.count == 1)
        #expect(frames.first?.payload == Data([1, 2, 3]))
        #expect(buffer == Frame.header(7, length: 2) + Data([9]))
        buffer.append(8)
        #expect(Frame.split(&buffer).first?.payload == Data([9, 8]))
        #expect(buffer.isEmpty)
    }

    @Test func headerLengthIs24BitBigEndian() {
        #expect(Frame.header(3, length: 0x012345) == Data([3, 0x01, 0x23, 0x45]))
    }
}

/// Plays the Apple TV's side of pair-setup and pair-verify.
struct FakeAppleTV {
    let pin: String
    let identifier = Data("A1B2C3D4-0000-1111-2222-333344445555".utf8)
    let longTermKey = Curve25519.Signing.PrivateKey()
    let salt = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let b = SRPClient.randomPrivateKey()
    var sessionKey = Data()
    var clientLTPK = Data()
    var clientID = Data()
    var clientName: OPACKValue?

    var verifier: BigUInt { SRPClient.verifier(salt: salt, password: pin).v }

    var publicKey: BigUInt {
        let g = SRPClient.group
        return g.reduce(g.multiply(SRPClient.multiplier, verifier) + g.power(SRPClient.generator, b))
    }

    func m2() -> Data {
        TLV8.encode([(.seqNo, Data([2])), (.salt, salt), (.publicKey, publicKey.bytes(paddedTo: 384))])
    }

    mutating func m4(_ m3: Data) throws -> Data {
        let tlv = try TLV8.decode(m3)
        let bigA = BigUInt(bytes: tlv[.publicKey]!)
        let bigB = publicKey
        let u = BigUInt(bytes: SRPClient.hash(SRPClient.pad(bigA), SRPClient.pad(bigB)))
        let g = SRPClient.group
        let s = g.power(g.multiply(bigA, g.power(verifier, u)), b)
        let k = SRPClient.hash(s.bytes())
        let xor = Data(zip(SRPClient.hash(SRPClient.prime.bytes()), SRPClient.hash(Data([5]))).map { $0 ^ $1 })
        let m1 = SRPClient.hash(xor, SRPClient.hash(Data("Pair-Setup".utf8)), salt, bigA.bytes(), bigB.bytes(), k)
        guard m1 == tlv[.proof] else {
            return TLV8.encode([(.seqNo, Data([4])), (.error, Data([TLV8.ErrorCode.authentication.rawValue]))])
        }
        sessionKey = k
        return TLV8.encode([(.seqNo, Data([4])), (.proof, SRPClient.hash(bigA.bytes(), m1, k))])
    }

    mutating func m6(_ m5: Data) throws -> Data {
        let key = HAPCrypto.hkdf(sessionKey, salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info")
        let sealed = try TLV8.decode(m5)[.encryptedData]!
        let inner = try TLV8.decode(try HAPCrypto.open(sealed, key: key, nonce: HAPCrypto.labelNonce("PS-Msg05")))
        clientID = inner[.identifier]!
        clientLTPK = inner[.publicKey]!
        clientName = try OPACK.decode(inner[.name]!)
        let controllerX = HAPCrypto.hkdf(sessionKey, salt: "Pair-Setup-Controller-Sign-Salt",
                                         info: "Pair-Setup-Controller-Sign-Info")
        let ltpk = try Curve25519.Signing.PublicKey(rawRepresentation: clientLTPK)
        #expect(ltpk.isValidSignature(inner[.signature]!, for: controllerX + clientID + clientLTPK))

        let accessoryX = HAPCrypto.hkdf(sessionKey, salt: "Pair-Setup-Accessory-Sign-Salt",
                                        info: "Pair-Setup-Accessory-Sign-Info")
        let ourKey = longTermKey.publicKey.rawRepresentation
        let signature = try longTermKey.signature(for: accessoryX + identifier + ourKey)
        let reply = TLV8.encode([(.identifier, identifier), (.publicKey, ourKey), (.signature, signature)])
        let encrypted = try HAPCrypto.seal(reply, key: key, nonce: HAPCrypto.labelNonce("PS-Msg06"))
        return TLV8.encode([(.seqNo, Data([6])), (.encryptedData, encrypted)])
    }

    /// Pair-verify: returns M2 and the session keys (server output, server input).
    func verifyM2(_ m1: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey) throws -> (Data, Data) {
        let clientEphemeral = try TLV8.decode(m1)[.publicKey]!
        let shared = try ephemeral.sharedSecretFromKeyAgreement(
            with: .init(rawRepresentation: clientEphemeral)).withUnsafeBytes { Data($0) }
        let key = HAPCrypto.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        let ours = ephemeral.publicKey.rawRepresentation
        let signature = try longTermKey.signature(for: ours + identifier + clientEphemeral)
        let inner = TLV8.encode([(.identifier, identifier), (.signature, signature)])
        let sealed = try HAPCrypto.seal(inner, key: key, nonce: HAPCrypto.labelNonce("PV-Msg02"))
        return (TLV8.encode([(.seqNo, Data([2])), (.publicKey, ours), (.encryptedData, sealed)]), shared)
    }
}

@Suite struct PairingTests {
    @Test func pairSetupThenVerify() throws {
        var tv = FakeAppleTV(pin: "4821")
        var setup = PairSetup(clientName: "Roam Test")
        #expect(PairSetup.m1() == Data([0x00, 0x01, 0x00, 0x06, 0x01, 0x01]))
        try setup.handleM2(tv.m2())
        let m3 = try setup.m3(pin: "4821")
        try setup.handleM4(try tv.m4(m3))
        let credentials = try setup.handleM6(try tv.m6(try setup.m5()))

        #expect(tv.clientName == ["name": "Roam Test"])
        #expect(credentials.serverID == "A1B2C3D4-0000-1111-2222-333344445555")
        #expect(credentials.serverPublicKey == tv.longTermKey.publicKey.rawRepresentation)
        #expect(Data(credentials.clientID.utf8) == tv.clientID)
        #expect(credentials.clientPublicKey == tv.clientLTPK)

        let json = try JSONEncoder().encode(credentials)
        let restored = try JSONDecoder().decode(AppleTVCredentials.self, from: json)
        #expect(restored == credentials)

        var verify = PairVerify(credentials: restored)
        let serverEphemeral = Curve25519.KeyAgreement.PrivateKey()
        let (m2, shared) = try tv.verifyM2(verify.m1(), ephemeral: serverEphemeral)
        let verifyM3 = try verify.m3(fromM2: m2)

        let key = HAPCrypto.hkdf(shared, salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info")
        let inner = try TLV8.decode(try HAPCrypto.open(try TLV8.decode(verifyM3)[.encryptedData]!, key: key,
                                                       nonce: HAPCrypto.labelNonce("PV-Msg03")))
        #expect(inner[.identifier] == tv.clientID)
        let clientLTPK = try Curve25519.Signing.PublicKey(rawRepresentation: tv.clientLTPK)
        let transcript = verify.ephemeral.publicKey.rawRepresentation + tv.clientID + serverEphemeral.publicKey.rawRepresentation
        #expect(clientLTPK.isValidSignature(inner[.signature]!, for: transcript))

        try verify.handleM4(TLV8.encode([(.seqNo, Data([4]))]))
        let keys = verify.sessionKeys()
        #expect(keys.output == HAPCrypto.hkdf(shared, salt: "", info: "ClientEncrypt-main"))
        #expect(keys.input == HAPCrypto.hkdf(shared, salt: "", info: "ServerEncrypt-main"))
        #expect(keys.output != keys.input)
    }

    @Test func wrongPINIsReported() throws {
        var tv = FakeAppleTV(pin: "4821")
        var setup = PairSetup(clientName: "Roam Test")
        try setup.handleM2(tv.m2())
        let m4 = try tv.m4(try setup.m3(pin: "0000"))
        #expect(throws: AppleTVError.wrongPIN) { try setup.handleM4(m4) }
    }

    @Test func forgedServerProofIsWrongPIN() throws {
        let tv = FakeAppleTV(pin: "4821")
        var setup = PairSetup(clientName: "Roam Test")
        try setup.handleM2(tv.m2())
        _ = try setup.m3(pin: "4821")
        let m4 = TLV8.encode([(.seqNo, Data([4])), (.proof, Data(repeating: 0, count: 64))])
        #expect(throws: AppleTVError.wrongPIN) { try setup.handleM4(m4) }
    }

    @Test func backOffIsPairingFailure() throws {
        var setup = PairSetup(clientName: "Roam Test")
        let m2 = TLV8.encode([(.seqNo, Data([2])), (.error, Data([3])), (.backOff, Data([30]))])
        #expect(throws: AppleTVError.backOff(seconds: 30)) {
            try setup.handleM2(m2)
        }
    }

    @Test func verifyRejectsUnknownTV() throws {
        let tv = FakeAppleTV(pin: "1111")
        let credentials = AppleTVCredentials(
            clientID: "client", clientPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
            clientPublicKey: Data(count: 32), serverID: "A1B2C3D4-0000-1111-2222-333344445555",
            serverPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        )
        var verify = PairVerify(credentials: credentials)
        let (m2, _) = try tv.verifyM2(verify.m1(), ephemeral: .init())
        #expect(throws: AppleTVError.notPaired) { try verify.m3(fromM2: m2) }

        let unpaired = TLV8.encode([(.seqNo, Data([2])), (.error, Data([2]))])
        #expect(throws: AppleTVError.notPaired) { try verify.m3(fromM2: unpaired) }
    }

    @Test func identifierEncoding() {
        #expect(AppleTVCredentials.decodeIdentifier(AppleTVCredentials.encodeIdentifier(Data([0xFF, 0x00, 0x10]))) ==
            Data([0xFF, 0x00, 0x10]))
        #expect(AppleTVCredentials.encodeIdentifier(Data("abc".utf8)) == "abc")
    }
}
