import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// Pins the parts of the Drime account that fail silently: how a listing
/// page becomes panel rows, how a big upload is cut into parts, which
/// server message reaches the user, and the redirect URI Drime compares
/// against its registration.
@Suite("Drime account")
struct DrimeProviderTests {

    // MARK: - Listing

    /// Shaped like the documented root listing, with the variations real
    /// responses carry: ids and sizes as strings, a null size on a folder,
    /// and a client modification time in milliseconds.
    private let listingPage = Data("""
    {
      "data": [
        {"id": 485529677, "name": "My Documents", "type": "folder", "hash": "NDg1NTI5Njc3fA",
         "file_size": null, "parent_id": null,
         "created_at": "2024-01-15T10:30:00.000000Z", "updated_at": "2024-01-15T10:30:00.000000Z"},
        {"id": "485529678", "name": "photo.jpg", "type": "image", "hash": "NDg1NTI5Njc4fA",
         "file_size": "2048576", "parent_id": null, "mime": "image/jpeg",
         "file_hash": "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
         "created_at": "2024-01-14T08:20:00.000000Z", "updated_at": "2024-01-20T15:30:00.000000Z",
         "client_last_modified": 1712345678000},
        {"id": 485529679, "name": "notes.txt", "type": "text", "file_size": 12,
         "updated_at": "2024-01-20T15:30:00Z", "client_last_modified": null, "file_hash": ""}
      ],
      "folder": null, "current_page": 1, "last_page": 1, "per_page": 1000, "total": 3
    }
    """.utf8)

    @Test("A listing page becomes rows under the folder that was listed")
    func listingRows() throws {
        let items = try DrimeAPIClient.items(fromListingPage: listingPage, parentPath: "/Work/")
        #expect(items.map(\.path) == ["/Work/My Documents", "/Work/photo.jpg", "/Work/notes.txt"])
        #expect(items.map(\.isDirectory) == [true, false, false])
        // Only "folder" is a folder: Drime types files by content
        // ("image", "text"), and none of those may be browsed into.
        #expect(items[1].size == 2_048_576)
        #expect(items[0].size == 0)
    }

    /// The original mtime is what a sync compares, so it must win over the
    /// server's own `updated_at` — and an empty one must not read as 1970.
    @Test("The client's modification time wins over the server's")
    func modificationDates() throws {
        let items = try DrimeAPIClient.items(fromListingPage: listingPage, parentPath: "/")
        #expect(items[1].modificationDate == Date(timeIntervalSince1970: 1_712_345_678))
        let updated = ISO8601DateFormatter().date(from: "2024-01-20T15:30:00Z")
        #expect(items[2].modificationDate == updated)
    }

    @Test("The content hash comes through, an empty one doesn't")
    func checksums() throws {
        let items = try DrimeAPIClient.items(fromListingPage: listingPage, parentPath: "/")
        #expect(items[1].checksum == "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
        #expect(items[2].checksum == nil)
    }

    // MARK: - Uploads

    @Test("Parts are 16 MiB until the 10,000-part limit forces them larger")
    func partSizes() {
        let mib: Int64 = 1024 * 1024
        #expect(DrimeAPIClient.partSize(forFileSize: 6 * mib) == 16 * mib)
        #expect(DrimeAPIClient.partSize(forFileSize: 100 * 1024 * mib) == 16 * mib)

        // 500 GiB / 10,000 parts needs more than 16 MiB per part.
        let huge: Int64 = 500 * 1024 * mib
        let part = DrimeAPIClient.partSize(forFileSize: huge)
        #expect(part % mib == 0)
        #expect((huge + part - 1) / part <= 10_000)
        #expect(part - mib < (huge + 9_999) / 10_000)
    }

    // MARK: - Errors

    /// Drime answers 500, not 401, to a token that isn't shaped like its
    /// own ("123|…").
    @Test("A server error means a bad token only when the token isn't one of Drime's")
    func badTokenShape() {
        let refused = L10n.text("Drime didn't accept this token. Check that it was copied completely and hasn't been deleted.")
        #expect(DrimeAPIClient.personalTokenError(.serverError(500), token: "half-a-token").localizedDescription == refused)
        #expect(DrimeAPIClient.personalTokenError(.notAuthenticated, token: "12|abc").localizedDescription == refused)
        guard case .serverError(500) = DrimeAPIClient.personalTokenError(.serverError(500), token: "12|abc") else {
            Issue.record("A real server error must be reported as one")
            return
        }
    }

    /// A token without the right permission is the likeliest failure with
    /// personal tokens, and Drime names the missing scope — that has to
    /// reach the user rather than a generic "unauthorized".
    @Test("A missing scope is reported in Drime's words")
    func missingScope() {
        let body = Data(#"{"message": "This API key is missing the required scope: files.write"}"#.utf8)
        guard case .commandFailed(let message) = DrimeAPIClient.mapHTTPError(statusCode: 403, body: body) else {
            Issue.record("Expected the server message to be passed through")
            return
        }
        #expect(message.contains("files.write"))
    }

    @Test("A validation error shows the field message, not Laravel's summary")
    func validationMessage() {
        let body = Data(#"{"status": "error", "message": "The given data was invalid.", "errors": {"name": ["The name has already been taken."]}}"#.utf8)
        #expect(DrimeAPIClient.serverMessage(in: body) == "The name has already been taken.")
    }

    @Test("An unexplained 403 and a 401 keep their usual meaning")
    func plainStatuses() {
        let forbidden = Data(#"{"message": "This action is unauthorized."}"#.utf8)
        guard case .unauthorized = DrimeAPIClient.mapHTTPError(statusCode: 403, body: forbidden) else {
            Issue.record("Expected .unauthorized")
            return
        }
        guard case .notAuthenticated = DrimeAPIClient.mapHTTPError(statusCode: 401, body: nil) else {
            Issue.record("Expected .notAuthenticated")
            return
        }
    }

    // MARK: - Wire formats

    @Test("Expiry dates are written the way Drime writes them")
    func timestampFormat() {
        let date = Date(timeIntervalSince1970: 1_615_052_040) // 2021-03-06 17:34:00 UTC
        #expect(DrimeAPIClient.formatTimestamp(date) == "2021-03-06T17:34:00.000000Z")
    }

    /// Drime ignores the port only for the IP literal, so a random port
    /// with `localhost` would never match the registered redirect URL.
    @Test("Drime's redirect is the IP literal with a /callback path")
    func redirectURI() {
        #expect(LoopbackOAuthAuthenticator.redirectURI(port: 53682, loopback: .ipLiteralCallback) == "http://127.0.0.1:53682/callback")
        #expect(LoopbackOAuthAuthenticator.redirectURI(port: 53682, loopback: .localhost) == "http://localhost:53682")
    }

    /// pCloud matches the redirect exactly, port included; port 80 has to
    /// read as plain http://localhost to match what is registered.
    @Test("pCloud's fixed redirect writes port 80 without a port")
    func fixedRedirectURI() {
        let fixed = OAuthLoopbackRedirect.fixedLocalhost(ports: [80, 53682])
        #expect(LoopbackOAuthAuthenticator.redirectURI(port: 80, loopback: fixed) == "http://localhost")
        #expect(LoopbackOAuthAuthenticator.redirectURI(port: 53682, loopback: fixed) == "http://localhost:53682")
    }

    @Test("A port that is already listened on is not free")
    func busyPort() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(bound == 0 && listen(fd, 1) == 0)
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: actual.sin_port)

        #expect(!LoopbackOAuthAuthenticator.isPortFree(port))
    }
}
