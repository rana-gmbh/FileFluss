import Testing
import Foundation
@testable import FileFlussCore

/// Dropbox signs in with PKCE, which needs no client secret.
@Suite("Dropbox OAuth")
struct DropboxOAuthTests {
    private static func form(_ body: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            fields[String(parts[0])] = String(parts[1]).removingPercentEncoding
        }
        return fields
    }

    @Test("The code exchange sends the verifier and the app key, no secret")
    func codeExchange() {
        let fields = Self.form(DropboxAPIClient.tokenExchangeBody(
            code: "the+code", codeVerifier: "verifier-1", redirectURI: "http://localhost:53682"
        ))
        #expect(fields == [
            "code": "the+code",
            "grant_type": "authorization_code",
            "client_id": DropboxAPIClient.appKey,
            "redirect_uri": "http://localhost:53682",
            "code_verifier": "verifier-1",
        ])
    }

    @Test("A refresh sends the refresh token and the app key, no secret")
    func refresh() {
        let fields = Self.form(DropboxAPIClient.refreshBody(refreshToken: "refresh/1+x"))
        #expect(fields == [
            "grant_type": "refresh_token",
            "refresh_token": "refresh/1+x",
            "client_id": DropboxAPIClient.appKey,
        ])
    }
}
