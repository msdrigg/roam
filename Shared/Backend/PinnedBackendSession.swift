import CryptoKit
import Foundation
import OSLog
import Security

/// Pinned to `BackendPins` and used for the ECP key map request only, so a
/// stale pin costs that map and nothing else uses this session.
enum PinnedBackendSession {
    static let shared = URLSession(
        configuration: .ephemeral,
        delegate: PinningDelegate(),
        delegateQueue: nil
    )
}

/// Base64 SHA-256 of the DER `SubjectPublicKeyInfo` of the roots the
/// backend's chain can end at.
///
/// In December 2026 `backend.roam.msd3.io` (Fly.io, Let's Encrypt) served
/// leaf <- YE2 <- ISRG Root YE <- ISRG Root X2 <- ISRG Root X1. Which of those
/// roots a device anchors at depends on its OS trust store, so all three are
/// pinned. GTS Root R4 is a backup from a different CA.
///
/// If the host moves to a CA outside this list, the key map fetch fails with
/// a cancelled TLS handshake (logged as a pin failure) and TVs keep using the
/// built-in key. To fix it, run
/// `openssl s_client -connect backend.roam.msd3.io:443 -showcerts`, take the
/// root the last certificate chains to, compute
/// `openssl x509 -noout -pubkey | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64`
/// for it, and add that value here before the CA change ships, keeping the
/// old pins until no supported build needs them.
enum BackendPins {
    static let spkiSHA256: Set<String> = [
        // ISRG Root X1 (RSA 4096)
        "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=",
        // ISRG Root X2 (ECDSA P-384)
        "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=",
        // ISRG Root YE (ECDSA P-384), cross-signed by X2
        "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=",
        // Backup: GTS Root R4 (Google Trust Services, ECDSA P-384)
        "mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=",
    ]

    static func evaluate(_ trust: SecTrust, host: String) -> Bool {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            Log.backend.error("Backend TLS evaluation failed: \(String(describing: error), privacy: .public)")
            return false
        }
        let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        let matched = chain.contains { certificate in
            spkiHash(of: certificate).map(spkiSHA256.contains) ?? false
        }
        if !matched {
            Log.backend.error("Backend TLS chain of \(chain.count, privacy: .public) certificates matched no pinned key")
        }
        return matched
    }

    static func spkiHash(of certificate: SecCertificate) -> String? {
        let der = SecCertificateCopyData(certificate) as Data
        guard let spki = subjectPublicKeyInfo(fromCertificate: der) else {
            return nil
        }
        return Data(SHA256.hash(data: spki)).base64EncodedString()
    }

    /// Walks `Certificate -> TBSCertificate` and returns the complete DER
    /// encoding of `subjectPublicKeyInfo`, the seventh field when the optional
    /// `[0] version` is present (RFC 5280 section 4.1).
    static func subjectPublicKeyInfo(fromCertificate der: Data) -> Data? {
        var outer = DERReader(Array(der))
        guard let certificate = outer.next(), certificate.tag == 0x30 else {
            return nil
        }
        var certificateReader = DERReader(certificate.contents)
        guard let tbs = certificateReader.next(), tbs.tag == 0x30 else {
            return nil
        }
        var fields = DERReader(tbs.contents)
        guard let first = fields.next() else {
            return nil
        }
        // With a version present, the serial number follows it.
        if first.tag == 0xA0, fields.next() == nil {
            return nil
        }
        // signature, issuer, validity, subject
        for _ in 0..<4 {
            guard fields.next() != nil else {
                return nil
            }
        }
        guard let spki = fields.next(), spki.tag == 0x30 else {
            return nil
        }
        return Data(spki.encoded)
    }
}

/// Single-byte tags and definite lengths only, enough for X.509's outer levels.
private struct DERReader {
    struct Element {
        let tag: UInt8
        let contents: ArraySlice<UInt8>
        let encoded: ArraySlice<UInt8>
    }

    private let bytes: ArraySlice<UInt8>
    private var offset: Int

    init(_ bytes: [UInt8]) {
        self.init(bytes[...])
    }

    init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        self.offset = bytes.startIndex
    }

    mutating func next() -> Element? {
        let start = offset
        guard offset + 2 <= bytes.endIndex else {
            return nil
        }
        let tag = bytes[offset]
        var length = Int(bytes[offset + 1])
        offset += 2
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, offset + count <= bytes.endIndex else {
                return nil
            }
            length = bytes[offset..<offset + count].reduce(0) { $0 << 8 | Int($1) }
            offset += count
        }
        guard length >= 0, offset + length <= bytes.endIndex else {
            return nil
        }
        let contents = bytes[offset..<offset + length]
        offset += length
        return Element(tag: tag, contents: contents, encoded: bytes[start..<offset])
    }
}

private final class PinningDelegate: NSObject, URLSessionDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust
        else {
            return (.performDefaultHandling, nil)
        }
        guard BackendPins.evaluate(trust, host: challenge.protectionSpace.host) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
