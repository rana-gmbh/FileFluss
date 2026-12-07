import CryptoKit
import Foundation
import Security
import os

private let trustLog = Logger(subsystem: "com.rana.FileFluss", category: "tls")

/// "Allow self-signed certificate", as trust on first use — the Windows app's
/// `SelfSignedTrust`. A certificate that validates normally is always
/// accepted. One that doesn't is accepted only from the host the user typed,
/// and only while it is the certificate seen the first time: its public key
/// is pinned then (SHA-256 of the SubjectPublicKeyInfo, so a NAS renewing its
/// certificate with the same key stays trusted) and a different one is
/// refused.
///
/// Accepting any certificate for that host, as before, let anyone on the
/// network path to a NAS reached by its public name present their own and
/// read the password. SFTP host keys are handled the same way.
///
/// Thread-safe: every connection of a URLSession asks.
public final class SelfSignedTrust: @unchecked Sendable {
    public let host: String
    private let lock = NSLock()
    private let onPinned: (@Sendable (String) -> Void)?
    private var currentPin: String?
    private var refusal: CertificateChange?
    private var refusalCount = 0

    /// - Parameters:
    ///   - host: the host the exemption applies to; any other host must validate normally.
    ///   - pin: the fingerprint trusted so far (`SHA256:…`); nil trusts the first certificate seen.
    ///   - onPinned: called once with the fingerprint when the first certificate is pinned, to store it.
    public init(host: String, pin: String?, onPinned: (@Sendable (String) -> Void)? = nil) {
        self.host = host
        self.currentPin = (pin?.isEmpty ?? true) ? nil : pin
        self.onPinned = onPinned
    }

    /// The fingerprint trusted now: the stored one, or the first one seen.
    public var pin: String? {
        lock.withLock { currentPin }
    }

    /// The last certificate refused as changed, with the one trusted before.
    public var lastRefusal: CertificateChange? {
        lock.withLock { refusal }
    }

    /// How many times a changed certificate was refused, so a caller can tell
    /// whether its own request was.
    public var refusals: Int {
        lock.withLock { refusalCount }
    }

    public enum Decision: Equatable, Sendable {
        case accept
        /// Accept, and remember this certificate as the one to trust.
        case acceptAndPin
        case refuse
        /// The host's certificate isn't the one trusted before.
        case changed
    }

    /// What to do with a certificate (pure: the decision only).
    public static func decide(isValid: Bool, isTrustedHost: Bool, pin: String?, presented: String?) -> Decision {
        if isValid { return .accept }
        guard isTrustedHost, let presented else { return .refuse }
        guard let pin else { return .acceptAndPin }
        return pin == presented ? .accept : .changed
    }

    /// Whether to accept a certificate whose fingerprint is `presented`, for
    /// a connection to `targetHost` that didn't validate normally. Pins the
    /// first one, and records a changed one as refused.
    public func accepts(targetHost: String?, presented: String?, isValid: Bool = false) -> Bool {
        let isTrustedHost = targetHost.map { $0.caseInsensitiveCompare(host) == .orderedSame } ?? false
        var pinnedNow: String?
        let decision: Decision = lock.withLock {
            let decision = Self.decide(isValid: isValid, isTrustedHost: isTrustedHost, pin: currentPin, presented: presented)
            switch decision {
            case .acceptAndPin:
                currentPin = presented
                pinnedNow = presented
            case .changed:
                refusal = CertificateChange(host: host, previous: currentPin ?? "", presented: presented ?? "")
                refusalCount += 1
            case .accept, .refuse:
                break
            }
            return decision
        }

        if let pinnedNow {
            trustLog.info("Trusting the self-signed certificate of \(self.host, privacy: .public) from now on: \(pinnedNow, privacy: .public)")
            SupportLogger.shared.log("Trusting the self-signed certificate of \(host) from now on: \(pinnedNow)", category: "TLS")
            onPinned?(pinnedNow)
        }
        if decision == .changed, let change = lastRefusal {
            trustLog.error("Refused the certificate of \(self.host, privacy: .public): it changed from \(change.previous, privacy: .public) to \(change.presented, privacy: .public)")
            SupportLogger.shared.log("Refused the certificate of \(host): it changed from \(change.previous) to \(change.presented)", category: "TLS", level: .error)
        }
        return decision == .accept || decision == .acceptAndPin
    }

    /// The answer to a URLSession authentication challenge. Anything but a
    /// server-trust challenge for this host gets default handling, and so
    /// does a refused certificate — URLSession then fails the request as
    /// untrusted, and `withCertificateCheck` names the change.
    public func disposition(
        for challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust
        else { return (.performDefaultHandling, nil) }

        let targetHost = challenge.protectionSpace.host
        guard targetHost.caseInsensitiveCompare(host) == .orderedSame else {
            return (.performDefaultHandling, nil)
        }
        if SecTrustEvaluateWithError(serverTrust, nil) {
            return (.performDefaultHandling, nil)
        }
        let leaf = (SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate])?.first
        let presented = leaf.flatMap(Self.fingerprint(of:))
        if accepts(targetHost: targetHost, presented: presented) {
            return (.useCredential, URLCredential(trust: serverTrust))
        }
        return (.performDefaultHandling, nil)
    }

    // MARK: - Fingerprints

    /// A certificate's public-key fingerprint, `SHA256:` + Base64 without
    /// padding, as SSH shows host keys and the Windows app shows certificates.
    public static func fingerprint(of certificate: SecCertificate) -> String? {
        subjectPublicKeyInfo(inCertificate: SecCertificateCopyData(certificate) as Data)
            .map(fingerprint(ofSubjectPublicKeyInfo:))
    }

    static func fingerprint(ofSubjectPublicKeyInfo spki: Data) -> String {
        let digest = Data(SHA256.hash(data: spki))
        return "SHA256:" + digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// The fingerprint as curl's `--pinnedpubkey` wants it.
    static func curlPin(_ fingerprint: String) -> String? {
        guard fingerprint.hasPrefix("SHA256:") else { return nil }
        var base64 = String(fingerprint.dropFirst("SHA256:".count))
        while base64.count % 4 != 0 { base64 += "=" }
        return "sha256//" + base64
    }

    /// curl's `public key hash: sha256//…` line, as a fingerprint.
    static func fingerprint(fromCurlOutput output: String) -> String? {
        guard let range = output.range(of: "public key hash: sha256//") else { return nil }
        let hash = output[range.upperBound...].prefix { !$0.isWhitespace }
        guard !hash.isEmpty else { return nil }
        return "SHA256:" + hash.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    /// The DER bytes of `tbsCertificate.subjectPublicKeyInfo`, element header
    /// included: the seventh field of the TBS sequence when it starts with
    /// the explicit `[0]` version, the sixth otherwise.
    static func subjectPublicKeyInfo(inCertificate der: Data) -> Data? {
        let bytes = [UInt8](der)
        guard let certificate = element(in: bytes, at: 0), certificate.tag == 0x30,
              let tbs = element(in: bytes, at: certificate.contentStart), tbs.tag == 0x30
        else { return nil }
        var offset = tbs.contentStart
        var index = 0
        let target = bytes[offset] == 0xA0 ? 6 : 5
        while offset < tbs.end, let field = element(in: bytes, at: offset) {
            if index == target {
                return field.tag == 0x30 ? Data(bytes[offset..<field.end]) : nil
            }
            offset = field.end
            index += 1
        }
        return nil
    }

    private static func element(in bytes: [UInt8], at offset: Int) -> (tag: UInt8, contentStart: Int, end: Int)? {
        guard offset + 2 <= bytes.count else { return nil }
        let tag = bytes[offset]
        let first = Int(bytes[offset + 1])
        var length = 0
        var contentStart = offset + 2
        if first < 0x80 {
            length = first
        } else {
            let count = first & 0x7F
            guard count > 0, count <= 4, offset + 2 + count <= bytes.count else { return nil }
            for i in 0..<count { length = (length << 8) | Int(bytes[offset + 2 + i]) }
            contentStart += count
        }
        let end = contentStart + length
        guard end <= bytes.count else { return nil }
        return (tag, contentStart, end)
    }
}

/// A server presented another untrusted certificate than the one pinned for it.
public struct CertificateChange: Sendable, Equatable {
    public let host: String
    public let previous: String
    public let presented: String

    public init(host: String, previous: String, presented: String) {
        self.host = host
        self.previous = previous
        self.presented = presented
    }
}

/// The connection was refused because the server's certificate changed.
public struct CertificateChangedError: LocalizedError, Equatable {
    public let change: CertificateChange

    public init(_ change: CertificateChange) {
        self.change = change
    }

    public var errorDescription: String? {
        L10n.text("Certificate verification failed — the server's certificate changed. If you expected this, edit the account and connect again to accept the new certificate.")
    }
}

/// Runs `body` (requests through a session that uses `trust`) and names a
/// refused certificate change in its failure, which URLSession reports only
/// as an untrusted certificate. Runs on the caller's actor.
public func withCertificateCheck<T>(
    _ trust: SelfSignedTrust?,
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async throws -> T {
    guard let trust else { return try await body() }
    let before = trust.refusals
    do {
        return try await body()
    } catch {
        if !(error is CertificateChangedError), trust.refusals != before, let change = trust.lastRefusal {
            throw CertificateChangedError(change)
        }
        throw error
    }
}

/// URLSession delegate that asks a `SelfSignedTrust` about server
/// certificates, and (from `CredentialRedirectDelegate`) keeps credential
/// headers from following a redirect to another host or down to plain HTTP.
public final class SelfSignedTrustDelegate: CredentialRedirectDelegate, @unchecked Sendable {
    public let trust: SelfSignedTrust

    public init(trust: SelfSignedTrust) {
        self.trust = trust
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = trust.disposition(for: challenge)
        completionHandler(disposition, credential)
    }
}

extension URLSession {
    /// A session for a self-hosted server: trusting `trust`'s certificate
    /// when there is one, the system's alone otherwise. Either way, credential
    /// headers don't follow a redirect to another host or down to plain HTTP.
    static func trusting(_ trust: SelfSignedTrust?, configuration: URLSessionConfiguration) -> URLSession {
        guard let trust else { return .credentialSafe(configuration: configuration) }
        return URLSession(configuration: configuration, delegate: SelfSignedTrustDelegate(trust: trust), delegateQueue: nil)
    }
}

// MARK: - Pins kept with the account

/// Where an account's pinned server certificate is kept: beside its
/// credentials, under a key of its own, so saving the credentials again can
/// never drop it — the same layout as on Windows.
public enum CertificatePins {
    private struct Record: Codable {
        let host: String
        let fingerprint: String
    }

    public static func key(for credentialKey: String) -> String {
        "\(credentialKey).certificate"
    }

    /// The host recorded with a pin that belongs to the account rather than
    /// to one address: a device whose address changes with DHCP (a GoPro on
    /// the home network) keeps its key, so its pin follows it.
    static let anyHost = "*"

    static func recordHost(_ host: String, pinFollowsAccount: Bool) -> String {
        pinFollowsAccount ? anyHost : host
    }

    /// The fingerprint pinned for `host`, or nil (none, or pinned for another
    /// host). With `pinFollowsAccount` the pin applies whatever the address.
    public static func stored(credentialKey: String, host: String, pinFollowsAccount: Bool = false) -> String? {
        guard let record = KeychainService.load(key: key(for: credentialKey), as: Record.self),
              record.host.caseInsensitiveCompare(recordHost(host, pinFollowsAccount: pinFollowsAccount)) == .orderedSame
        else { return nil }
        return record.fingerprint
    }

    /// Remembers `fingerprint` for `host` (for the account, with
    /// `pinFollowsAccount`); nil forgets it.
    public static func save(credentialKey: String, host: String, fingerprint: String?, pinFollowsAccount: Bool = false) {
        do {
            if let fingerprint {
                let record = Record(host: recordHost(host, pinFollowsAccount: pinFollowsAccount), fingerprint: fingerprint)
                try KeychainService.save(key: key(for: credentialKey), value: record)
            } else {
                try KeychainService.delete(key: key(for: credentialKey))
            }
        } catch {
            // The connection goes on; the next launch pins again.
            SupportLogger.shared.log("The certificate of \(host) could not be remembered: \(error.localizedDescription)", category: "TLS", level: .error)
        }
    }

    public static func forget(credentialKey: String) {
        try? KeychainService.delete(key: key(for: credentialKey))
    }

    /// The trust a stored account's client uses: nil without the option;
    /// otherwise the pinned certificate, and — for an account pinned nothing
    /// yet (set up before pinning existed, so it already trusted whatever its
    /// server showed) — the first one seen, remembered at once. Only while
    /// the account is still stored: a pin learned just after it was removed
    /// must not bring an item of it back.
    public static func trust(
        credentialKey: String, host: String?, allowSelfSigned: Bool, pinFollowsAccount: Bool = false
    ) -> SelfSignedTrust? {
        guard allowSelfSigned, let host, !host.isEmpty else { return nil }
        let pin = stored(credentialKey: credentialKey, host: host, pinFollowsAccount: pinFollowsAccount)
        return SelfSignedTrust(host: host, pin: pin) { fingerprint in
            guard KeychainService.load(key: credentialKey) != nil else { return }
            save(credentialKey: credentialKey, host: host, fingerprint: fingerprint, pinFollowsAccount: pinFollowsAccount)
        }
    }

    /// Runs a sign-in `attempt` with the certificate trust the form asked
    /// for. The pin stored for the same host carries over. A certificate that
    /// changed since is shown with both fingerprints and accepted only on an
    /// explicit yes (then the attempt runs once more, trusting exactly the
    /// certificate the user saw), the way a changed SSH host key is. The pin
    /// is stored only once the attempt succeeded, so a failed sign-in changes
    /// nothing; turning the option off forgets it.
    public static func connect<T>(
        credentialKey: String,
        host: String?,
        allowSelfSigned: Bool,
        pinFollowsAccount: Bool = false,
        confirmChange: @Sendable (CertificateChange) async -> Bool,
        isolation: isolated (any Actor)? = #isolation,
        attempt: (SelfSignedTrust?) async throws -> T
    ) async throws -> T {
        guard allowSelfSigned, let host, !host.isEmpty else {
            let result = try await attempt(nil)
            forget(credentialKey: credentialKey)
            return result
        }

        var trust = SelfSignedTrust(
            host: host, pin: stored(credentialKey: credentialKey, host: host, pinFollowsAccount: pinFollowsAccount)
        )
        let result: T
        do {
            result = try await attempt(trust)
        } catch {
            guard !(error is CancellationError),
                  let change = (error as? CertificateChangedError)?.change ?? trust.lastRefusal
            else { throw error }
            guard await confirmChange(change) else { throw CertificateChangedError(change) }
            trust = SelfSignedTrust(host: host, pin: change.presented)
            result = try await attempt(trust)
        }

        // Nil when the server's certificate validated normally: nothing to
        // pin, and a pin kept from before stays (trust started from it).
        if let pin = trust.pin {
            save(credentialKey: credentialKey, host: host, fingerprint: pin, pinFollowsAccount: pinFollowsAccount)
        }
        return result
    }
}
