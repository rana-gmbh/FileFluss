import Testing
import Foundation
@testable import FileFlussCore

@Suite("Credential headers on redirects")
struct CredentialRedirectTests {
    private func request(_ url: String) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.setValue("Basic dXNlcjpwYXNz", forHTTPHeaderField: "Authorization")
        request.setValue("sid=abc", forHTTPHeaderField: "Cookie")
        request.setValue("FileFluss", forHTTPHeaderField: "User-Agent")
        return request
    }

    @Test("Same host keeps the headers, including an upgrade and a port change")
    func sameHostKeeps() {
        let cases = [
            ("https://nas.example.com/a", "https://nas.example.com/b"),
            ("https://NAS.example.com/a", "https://nas.example.com:8443/b"),
            ("http://nas.local:5000/a", "https://nas.local:5001/b"),
            ("http://nas.local/a", "http://nas.local/b"),
        ]
        for (origin, target) in cases {
            let redirected = CredentialScope.redirectRequest(request(target), from: URL(string: origin))
            #expect(redirected.value(forHTTPHeaderField: "Authorization") != nil, "\(origin) → \(target)")
            #expect(redirected.value(forHTTPHeaderField: "Cookie") != nil, "\(origin) → \(target)")
        }
    }

    @Test("Another host or a downgrade to http strips Authorization and Cookie")
    func strips() {
        let cases = [
            ("https://nas.example.com/a", "https://evil.example.net/b"),
            ("https://cloud.example.com/a", "https://cdn.cloud.example.com/b"),
            ("https://nas.example.com/a", "http://nas.example.com/b"),
        ]
        for (origin, target) in cases {
            let redirected = CredentialScope.redirectRequest(request(target), from: URL(string: origin))
            #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil, "\(origin) → \(target)")
            #expect(redirected.value(forHTTPHeaderField: "Cookie") == nil, "\(origin) → \(target)")
            // Everything else, and the redirect itself, goes ahead.
            #expect(redirected.value(forHTTPHeaderField: "User-Agent") == "FileFluss")
            #expect(redirected.url?.absoluteString == target)
        }
    }

    @Test("The session delegates compare the next hop with the task's original request", arguments: [false, true])
    func delegateUsesOriginalRequest(withPin: Bool) async {
        // SelfSignedTrustDelegate (the NAS sessions) inherits the same handling.
        let delegate: CredentialRedirectDelegate = withPin
            ? SelfSignedTrustDelegate(trust: SelfSignedTrust(host: "nas.example.com", pin: nil))
            : CredentialRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: request("https://nas.example.com/start"))
        defer { task.cancel() }
        let response = HTTPURLResponse(url: URL(string: "https://nas.example.com/start")!, statusCode: 302,
                                       httpVersion: nil, headerFields: nil)!

        let sameHost = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                newRequest: request("https://nas.example.com/next")) { continuation.resume(returning: $0) }
        }
        #expect(sameHost?.value(forHTTPHeaderField: "Authorization") != nil)

        let otherHost = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                newRequest: request("https://elsewhere.example.org/next")) { continuation.resume(returning: $0) }
        }
        #expect(otherHost != nil)
        #expect(otherHost?.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(otherHost?.value(forHTTPHeaderField: "Cookie") == nil)
    }
}

@Suite("GoPro certificate pin")
struct GoProCertificatePinTests {
    @Test("A pin that follows the account is stored for any address")
    func pinFollowsAccount() {
        #expect(CertificatePins.recordHost("192.168.1.20", pinFollowsAccount: true) == "*")
        #expect(CertificatePins.recordHost("192.168.1.31", pinFollowsAccount: true) == "*")
        #expect(CertificatePins.recordHost("nas.local", pinFollowsAccount: false) == "nas.local")
    }

    @Test("After a new DHCP address the pinned camera is trusted, another certificate refused")
    func newAddressSamePin() {
        // The pin learned at the old address, applied to the camera's new one.
        let trust = SelfSignedTrust(host: "192.168.1.31", pin: "SHA256:camera")
        #expect(trust.accepts(targetHost: "192.168.1.31", presented: "SHA256:camera"))
        #expect(!trust.accepts(targetHost: "192.168.1.31", presented: "SHA256:impostor"))
        #expect(trust.lastRefusal == CertificateChange(host: "192.168.1.31", previous: "SHA256:camera", presented: "SHA256:impostor"))
        // Another address is never exempt.
        #expect(!trust.accepts(targetHost: "192.168.1.99", presented: "SHA256:camera"))
    }
}
