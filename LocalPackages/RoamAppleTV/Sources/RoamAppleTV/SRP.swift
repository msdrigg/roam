import CryptoKit
import Foundation

/// SRP-6a client with the RFC 5054 3072-bit group and SHA-512, as HomeKit
/// pair-setup uses it (pyatv/auth/hap_srp.py via srptools). Username is
/// "Pair-Setup" and the password is the PIN shown on the TV.
struct SRPClient: Sendable {
    static let prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DD\
        EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED\
        EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
        83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B\
        E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA0510\
        15728E5A8AAAC42DAD33170D04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7\
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D87602733EC86A64521F2B18177B200C\
        BBE117577A615D6C770988C0BAD946E208E24FA074E5AB3143DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """)!
    static let generator = BigUInt(5)
    static let length = 384
    static let username = "Pair-Setup"
    static let group = Montgomery(modulus: prime)

    struct Result: Sendable {
        var publicKey: Data
        var proof: Data
        var sessionKey: Data
        var expectedServerProof: Data
    }

    static func hash(_ parts: Data...) -> Data {
        var h = SHA512()
        for part in parts { h.update(data: part) }
        return Data(h.finalize())
    }

    static func pad(_ x: BigUInt) -> Data { x.bytes(paddedTo: length) }

    static var multiplier: BigUInt { BigUInt(bytes: hash(prime.bytes(), pad(generator))) }

    static func verifier(salt: Data, username: String = username, password: String) -> (x: BigUInt, v: BigUInt) {
        let inner = hash(Data("\(username):\(password)".utf8))
        let x = BigUInt(bytes: hash(salt, inner))
        return (x, group.power(generator, x))
    }

    /// Runs the client side for one private key. Returns nil when the
    /// server's values are degenerate or the result would carry a leading
    /// zero byte, which encoders disagree on; callers retry with a fresh key.
    static func compute(salt: Data, serverPublicKey: Data, username: String = username, password: String,
                        privateKey a: BigUInt) -> Result? {
        let n = prime
        let bigB = BigUInt(bytes: serverPublicKey)
        guard !group.reduce(bigB).isZero else { return nil }

        let bigA = group.power(generator, a)
        guard bigA.bytes().count == length else { return nil }

        let u = BigUInt(bytes: hash(pad(bigA), pad(bigB)))
        guard !u.isZero else { return nil }

        let (x, v) = verifier(salt: salt, username: username, password: password)
        let kv = group.multiply(multiplier, v)
        let base = bigB >= kv ? group.reduce(bigB - kv) : group.reduce(bigB + n - kv)
        let s = group.power(base, a + u * x)
        let sBytes = s.bytes()
        guard sBytes.count == length else { return nil }
        let k = hash(sBytes)

        let hn = hash(n.bytes())
        let hg = hash(generator.bytes())
        let xor = Data(zip(hn, hg).map { $0 ^ $1 })
        let m1 = hash(xor, hash(Data(username.utf8)), salt, bigA.bytes(), bigB.bytes(), k)
        let m2 = hash(bigA.bytes(), m1, k)
        return Result(publicKey: bigA.bytes(), proof: m1, sessionKey: k, expectedServerProof: m2)
    }

    static func randomPrivateKey() -> BigUInt {
        var rng = SystemRandomNumberGenerator()
        return BigUInt(bytes: (0..<32).map { _ in UInt8.random(in: 0...255, using: &rng) })
    }

    static func compute(salt: Data, serverPublicKey: Data, password: String) throws -> Result {
        for _ in 0..<16 {
            if let r = compute(salt: salt, serverPublicKey: serverPublicKey, password: password,
                               privateKey: randomPrivateKey()) {
                return r
            }
        }
        throw AppleTVError.pairingFailed("Apple TV sent an invalid SRP public key")
    }
}
