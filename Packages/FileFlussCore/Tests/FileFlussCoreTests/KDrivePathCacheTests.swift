import Foundation
import Testing
@testable import FileFlussCore

/// kDrive's host is fixed, so this suite runs serialized.
@Suite("kDrive: path cache", .serialized)
struct KDrivePathCacheTests {
    /// What the root folder lists, swapped between calls.
    private final class Listing: @unchecked Sendable {
        private let lock = NSLock()
        private var json = "[]"
        var current: String { lock.withLock { json } }
        func set(_ value: String) { lock.withLock { json = value } }
    }

    private func client(root listing: Listing) -> KDriveAPIClient {
        let session = StubHTTP.session(host: "api.infomaniak.com") { request in
            if request.url.path.hasSuffix("/files/0/files") {
                return .json(#"{"result": "success", "data": \#(listing.current)}"#)
            }
            if request.url.path.hasSuffix("/files/11/files") {
                return .json(#"{"result": "success", "data": [{"id": 12, "name": "B", "type": "dir"}]}"#)
            }
            return .json(#"{"result": "error"}"#, status: 404)
        }
        let credentials = KDriveCredentials(apiToken: "test", driveId: 1, userEmail: "test@example.invalid")
        return KDriveAPIClient(credentials: credentials, session: session)
    }

    @Test func aListingCachesTheIdsOfWhatItShows() async throws {
        let listing = Listing()
        listing.set(#"[{"id": 11, "name": "A", "type": "dir"}]"#)
        let client = client(root: listing)

        _ = try await client.listFolder(path: "/")
        listing.set("[]") // a second walk from the root would no longer find it
        #expect(try await client.resolvePathToId("/A") == 11)
    }

    @Test func aFolderDeletedElsewhereLeavesTheCacheWithItsSubtree() async throws {
        let listing = Listing()
        listing.set(#"[{"id": 11, "name": "A", "type": "dir"}]"#)
        let client = client(root: listing)
        _ = try await client.listFolder(path: "/")
        _ = try await client.listFolder(path: "/A")
        #expect(try await client.resolvePathToId("/A/B") == 12)

        // Someone deletes A in the browser; FileFluss lists the root again.
        listing.set("[]")
        _ = try await client.listFolder(path: "/")

        await #expect(throws: (any Error).self) { try await client.resolvePathToId("/A") }
        await #expect(throws: (any Error).self) { try await client.resolvePathToId("/A/B") }
    }
}
