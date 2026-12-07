import Testing
import Foundation
import Security
@testable import FileFlussCore

/// "Allow self-signed certificate" as trust on first use, as on Windows.
@Suite("Self-signed certificate trust")
struct SelfSignedTrustTests {

    /// A self-signed P-256 certificate for nas.local. Its public-key
    /// fingerprint was computed with `openssl x509 -pubkey | openssl pkey
    /// -pubin -outform der | openssl dgst -sha256`.
    static let certificateDER = Data(base64Encoded: "MIIBFzCBvgIJAP0eRumgJg86MAoGCCqGSM49BAMCMBQxEjAQBgNVBAMMCW5hcy5sb2NhbDAeFw0yNjEyMDYyMjQxMzdaFw0zNjEyMDMyMjQxMzdaMBQxEjAQBgNVBAMMCW5hcy5sb2NhbDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABKYfmYIbnS16N2DmPz/xeDSQg2wXV3xz6/v1d4HZefIW614uL3vZdzlxB5YYr5srJpAag+ICefdkfNoM3FcOF7QwCgYIKoZIzj0EAwIDSAAwRQIgWFQFFd4/02roxQLP7G5576TjTL2TIpCbyk8QGbBdnb8CIQCkxeTczSNbFDf9m5C/tRb39kGN3b/vB3zsNRPnGA1oqA==")!
    static let expectedFingerprint = "SHA256:rWWE3NQL3MEa/IDJPkzcdUXwzG15iTue/mW5LwStvZU"

    @Test("The fingerprint is SHA-256 of the SubjectPublicKeyInfo, as on Windows")
    func fingerprintMatchesOpenSSL() throws {
        let certificate = try #require(SecCertificateCreateWithData(nil, Self.certificateDER as CFData))
        #expect(SelfSignedTrust.fingerprint(of: certificate) == Self.expectedFingerprint)
    }

    @Test("Garbage is no certificate")
    func garbageHasNoPublicKey() {
        #expect(SelfSignedTrust.subjectPublicKeyInfo(inCertificate: Data([0x30, 0x03, 0x02, 0x01, 0x01])) == nil)
        #expect(SelfSignedTrust.subjectPublicKeyInfo(inCertificate: Data()) == nil)
    }

    @Test("Decisions: valid always, first one pinned, the same accepted, another refused")
    func decisions() {
        #expect(SelfSignedTrust.decide(isValid: true, isTrustedHost: false, pin: nil, presented: nil) == .accept)
        #expect(SelfSignedTrust.decide(isValid: false, isTrustedHost: false, pin: nil, presented: "SHA256:a") == .refuse)
        #expect(SelfSignedTrust.decide(isValid: false, isTrustedHost: true, pin: nil, presented: nil) == .refuse)
        #expect(SelfSignedTrust.decide(isValid: false, isTrustedHost: true, pin: nil, presented: "SHA256:a") == .acceptAndPin)
        #expect(SelfSignedTrust.decide(isValid: false, isTrustedHost: true, pin: "SHA256:a", presented: "SHA256:a") == .accept)
        #expect(SelfSignedTrust.decide(isValid: false, isTrustedHost: true, pin: "SHA256:a", presented: "SHA256:b") == .changed)
    }

    @Test("The first certificate is pinned and reported once; a changed one is refused and recorded")
    func pinsOnFirstUse() {
        let pinned = Pinned()
        let trust = SelfSignedTrust(host: "NAS.local", pin: nil) { pinned.add($0) }
        #expect(trust.accepts(targetHost: "nas.local", presented: "SHA256:a"))
        #expect(trust.accepts(targetHost: "nas.local", presented: "SHA256:a"))
        #expect(pinned.values == ["SHA256:a"])
        #expect(trust.pin == "SHA256:a")

        #expect(!trust.accepts(targetHost: "other.local", presented: "SHA256:a"))
        #expect(trust.refusals == 0)

        #expect(!trust.accepts(targetHost: "nas.local", presented: "SHA256:b"))
        #expect(trust.refusals == 1)
        #expect(trust.lastRefusal == CertificateChange(host: "NAS.local", previous: "SHA256:a", presented: "SHA256:b"))
        #expect(trust.pin == "SHA256:a")
    }

    @Test("A refused change during a request becomes CertificateChangedError")
    func requestFailureNamesTheChange() async {
        let trust = SelfSignedTrust(host: "nas.local", pin: "SHA256:a")
        await #expect(throws: CertificateChangedError(CertificateChange(host: "nas.local", previous: "SHA256:a", presented: "SHA256:b"))) {
            try await withCertificateCheck(trust) {
                _ = trust.accepts(targetHost: "nas.local", presented: "SHA256:b")
                throw URLError(.serverCertificateUntrusted)
            }
        }
        // Another failure, with no refusal during it, stays what it was.
        await #expect(throws: URLError.self) {
            try await withCertificateCheck(trust) { throw URLError(.timedOut) }
        }
    }

    @Test("curl's pin format and its public key hash line")
    func curlFormats() {
        #expect(SelfSignedTrust.curlPin(Self.expectedFingerprint) == "sha256//rWWE3NQL3MEa/IDJPkzcdUXwzG15iTue/mW5LwStvZU=")
        #expect(SelfSignedTrust.curlPin("MD5:abc") == nil)
        let output = """
            * SSL connection using TLSv1.3
            *  public key hash: sha256//rWWE3NQL3MEa/IDJPkzcdUXwzG15iTue/mW5LwStvZU=
            * SSL: public key does not match pinned public key
            """
        #expect(SelfSignedTrust.fingerprint(fromCurlOutput: output) == Self.expectedFingerprint)
        #expect(SelfSignedTrust.fingerprint(fromCurlOutput: "curl: (7) Failed to connect") == nil)
    }

    private final class Pinned: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ value: String) { lock.withLock { stored.append(value) } }
        var values: [String] { lock.withLock { stored } }
    }
}
