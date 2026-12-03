import Testing
import Foundation
@testable import FileFlussCore

/// "Google Drive" with the user's own Google OAuth client: the client is kept
/// with the tokens, every refresh uses it, and a sign-in that Drive itself
/// would refuse is turned away with what to fix.
@Suite("Google Drive own OAuth client")
struct GoogleOwnOAuthClientTests {

    private static let ownClient = GoogleOAuthClientConfig(
        clientId: "123456-own" + GoogleOAuthClientConfig.clientIdSuffix,
        clientSecret: "GOCSPX-own+secret&="
    )

    private func credentials(expired: Bool, client: GoogleOAuthClientConfig?) -> GoogleDriveCredentials {
        GoogleDriveCredentials(
            accessToken: "access-1", refreshToken: "1//refresh-1",
            expiresAt: Date().addingTimeInterval(expired ? -300 : 3600),
            userEmail: "me@example.com", displayName: "Me",
            oauthClient: client
        )
    }

    /// The form body of a recorded request, decoded as Google decodes it.
    private static func form(_ body: Data?) -> [String: String] {
        let text = String(data: body ?? Data(), encoding: .utf8) ?? ""
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let value = String(parts[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
            result[String(parts[0])] = value
        }
        return result
    }

    // MARK: - The client itself

    @Test("Pasted values are trimmed, and a client ID must look like one")
    func clientIdShape() {
        let pasted = GoogleOAuthClientConfig(clientId: "  123-abc" + GoogleOAuthClientConfig.clientIdSuffix + "\n", clientSecret: " GOCSPX-x \n")
        #expect(pasted.clientId == "123-abc" + GoogleOAuthClientConfig.clientIdSuffix)
        #expect(pasted.clientSecret == "GOCSPX-x")
        #expect(pasted.isComplete)

        #expect(!GoogleOAuthClientConfig.looksLikeClientId("my-project-123"))
        #expect(!GoogleOAuthClientConfig.looksLikeClientId("GOCSPX-abcdef"))
        #expect(!GoogleOAuthClientConfig.looksLikeClientId(GoogleOAuthClientConfig.clientIdSuffix))
        #expect(!GoogleOAuthClientConfig.looksLikeClientId("123 456" + GoogleOAuthClientConfig.clientIdSuffix))
        #expect(!GoogleOAuthClientConfig(clientId: "123-abc" + GoogleOAuthClientConfig.clientIdSuffix, clientSecret: "  ").isComplete)
    }

    @Test("Credentials saved before own clients existed still decode, and own ones round-trip")
    func credentialsCompatibility() throws {
        let old = #"{"accessToken":"a","refreshToken":"r","expiresAt":0,"userEmail":"me@example.com","displayName":"Me"}"#
        let decoded = try JSONDecoder().decode(GoogleDriveCredentials.self, from: Data(old.utf8))
        #expect(decoded.oauthClient == nil)
        #expect(decoded.refreshToken == "r")

        let own = credentials(expired: false, client: Self.ownClient)
        let roundTripped = try JSONDecoder().decode(GoogleDriveCredentials.self, from: JSONEncoder().encode(own))
        #expect(roundTripped.oauthClient == Self.ownClient)
    }

    // MARK: - Refresh

    /// A refresh token only works with the client that issued it, and the
    /// client has to survive the refresh or the next one uses FileFluss's.
    @Test("A refresh uses the own client, form-encoded, and keeps it")
    func refreshUsesOwnClient() async throws {
        let host = "gd-own-refresh.test"
        let client = GoogleDriveAPIClient(
            credentials: credentials(expired: true, client: Self.ownClient),
            session: ProviderStubURLProtocol.session(host: host) { _, _ in
                .json(#"{"access_token":"access-2","expires_in":3600,"token_type":"Bearer"}"#)
            },
            apiHost: host,
            tokenHost: host
        )

        let refreshed = try await client.refreshTokenIfNeeded()

        let form = Self.form(ProviderStubURLProtocol.requests(for: host).first?.body)
        #expect(form["client_id"] == Self.ownClient.clientId)
        #expect(form["client_secret"] == Self.ownClient.clientSecret)
        #expect(form["refresh_token"] == "1//refresh-1")
        #expect(form["grant_type"] == "refresh_token")
        #expect(refreshed.accessToken == "access-2")
        #expect(refreshed.oauthClient == Self.ownClient)
        #expect(await client.credentials.oauthClient == Self.ownClient)
    }

    @Test("An account on FileFluss's client keeps refreshing with FileFluss's")
    func refreshWithoutOwnClient() async throws {
        let host = "gd-builtin-refresh.test"
        let client = GoogleDriveAPIClient(
            credentials: credentials(expired: true, client: nil),
            session: ProviderStubURLProtocol.session(host: host) { _, _ in
                .json(#"{"access_token":"access-2","expires_in":3600,"token_type":"Bearer"}"#)
            },
            apiHost: host,
            tokenHost: host
        )

        let refreshed = try await client.refreshTokenIfNeeded()

        let form = Self.form(ProviderStubURLProtocol.requests(for: host).first?.body)
        #expect(form["client_id"] == GoogleDriveAPIClient.clientId)
        #expect(form["client_secret"] == GoogleDriveAPIClient.clientSecret)
        #expect(refreshed.oauthClient == nil)
    }

    // MARK: - The check after signing in

    @Test("Drive answering lets the sign-in through")
    func driveAnswers() async throws {
        let host = "gd-own-verify-ok.test"
        let session = ProviderStubURLProtocol.session(host: host) { _, _ in .json(#"{"user":{}}"#) }

        try await GoogleDriveAPIClient.verifyDriveAccess(accessToken: "tok", session: session, apiHost: host)

        let request = try #require(ProviderStubURLProtocol.requests(for: host).first)
        #expect(request.url.path == "/drive/v3/about")
    }

    @Test("A project without the Drive API is told to enable it")
    func driveApiDisabled() async {
        let host = "gd-own-verify-disabled.test"
        let body = #"{"error":{"code":403,"message":"Google Drive API has not been used in project 123456 before or it is disabled.","errors":[{"domain":"usageLimits","reason":"accessNotConfigured"}],"status":"PERMISSION_DENIED"}}"#
        let session = ProviderStubURLProtocol.session(host: host) { _, _ in .json(body, status: 403) }

        await #expect {
            try await GoogleDriveAPIClient.verifyDriveAccess(accessToken: "tok", session: session, apiHost: host)
        } throws: { error in
            (error as? CloudProviderError)?.errorDescription?.contains("Google Drive API isn't enabled") == true
        }
    }

    @Test("Drive left unticked on Google's page is told to allow it")
    func driveNotGranted() async {
        let host = "gd-own-verify-scope.test"
        let body = #"{"error":{"code":403,"message":"Request had insufficient authentication scopes.","errors":[{"reason":"insufficientPermissions"}]}}"#
        let session = ProviderStubURLProtocol.session(host: host) { _, _ in .json(body, status: 403) }

        await #expect {
            try await GoogleDriveAPIClient.verifyDriveAccess(accessToken: "tok", session: session, apiHost: host)
        } throws: { error in
            (error as? CloudProviderError)?.errorDescription?.contains("allow access to Drive") == true
        }
    }

    @Test("An OAuth error body yields its code")
    func oauthErrorCode() {
        #expect(GoogleDriveAPIClient.oauthErrorCode(in: Data(#"{"error":"invalid_client","error_description":"Unauthorized"}"#.utf8)) == "invalid_client")
        #expect(GoogleDriveAPIClient.oauthErrorCode(in: Data("<html>".utf8)) == nil)
    }
}
