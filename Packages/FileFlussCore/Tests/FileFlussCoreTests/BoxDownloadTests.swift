import Testing
import Foundation
@testable import FileFlussCore

/// Box answers 202 while a file isn't ready to download. That body is a
/// placeholder and must never be saved as the file.
///
/// Box's API host is fixed, so these run one at a time.
@Suite("Box downloads", .serialized)
struct BoxDownloadTests {
    private static let host = "api.box.com"

    private func makeClient(content: @escaping @Sendable (Int) -> StubHTTP.Reply) -> (BoxAPIClient, CallCounter) {
        let counter = CallCounter()
        let session = StubHTTP.session(host: Self.host) { request in
            if request.url.path.hasSuffix("/folders/0/items") {
                return .json(#"{"entries": [{"id": "42", "type": "file", "name": "report.pdf"}], "total_count": 1}"#)
            }
            if request.url.path.hasSuffix("/files/42/content") {
                return content(counter.next())
            }
            return .json("{}", status: 404)
        }
        let credentials = BoxCredentials(
            accessToken: "token",
            refreshToken: "refresh",
            expiresAt: Date().addingTimeInterval(3600),
            userLogin: "user@example.test",
            displayName: "User"
        )
        return (BoxAPIClient(credentials: credentials, session: session), counter)
    }

    private static func notReady() -> StubHTTP.Reply {
        StubHTTP.Reply(status: 202, headers: ["Retry-After": "0", "Content-Type": "text/plain"], body: Data("placeholder".utf8))
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("BoxDownloadTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A 202 is waited out and the real body is placed")
    func notReadyThenReady() async throws {
        let (client, counter) = makeClient { call in
            call == 1
                ? Self.notReady()
                : StubHTTP.Reply(status: 200, headers: ["Content-Type": "application/pdf"], body: Data("the real file".utf8))
        }
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("report.pdf")

        try await client.downloadFile(remotePath: "/report.pdf", to: destination)

        #expect(counter.count == 2)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "the real file")
    }

    @Test("A file that never gets ready throws and leaves the old file alone")
    func alwaysNotReady() async throws {
        let (client, counter) = makeClient { _ in Self.notReady() }
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("report.pdf")
        try Data("old copy".utf8).write(to: destination)

        await #expect(throws: CloudProviderError.self) {
            try await client.downloadFile(remotePath: "/report.pdf", to: destination)
        }

        #expect(counter.count == BoxAPIClient.downloadAttempts)
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old copy")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["report.pdf"])
    }

    @Test("Retry-After is read in seconds and clamped to 0–10")
    func retryDelay() {
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: nil) == 1_000_000_000)
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: "soon") == 1_000_000_000)
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: "0") == 0)
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: " 3 ") == 3_000_000_000)
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: "120") == 10_000_000_000)
        #expect(BoxAPIClient.retryDelayNanos(retryAfter: "-5") == 0)
    }

    // MARK: - Listing by marker

    /// A Box folder tree served as Box answers marker paging: no
    /// total_count, and a next_marker until the last page.
    private func makeTreeClient(_ tree: [String: [(id: String, type: String, name: String)]]) -> BoxAPIClient {
        let session = StubHTTP.session(host: Self.host) { request in
            let parts = request.url.path.split(separator: "/")
            guard parts.count >= 3, parts[parts.count - 1] == "items", parts[parts.count - 3] == "folders",
                  let children = tree[String(parts[parts.count - 2])] else {
                return .json("{}", status: 404)
            }
            let limit = Int(request.query("limit") ?? "100") ?? 100
            let start: Int
            if request.query("usemarker") == "true" {
                start = request.query("marker").flatMap { Int($0.dropFirst()) } ?? 0
            } else {
                start = Int(request.query("offset") ?? "0") ?? 0
            }
            let page = children.dropFirst(start).prefix(limit).map { child in
                #"{"id": "\#(child.id)", "type": "\#(child.type)", "name": "\#(child.name)", "size": 1}"#
            }
            let next = start + limit < children.count ? #", "next_marker": "m\#(start + limit)""# : #", "next_marker": null"#
            return .json(#"{"entries": [\#(page.joined(separator: ","))], "limit": \#(limit)\#(next)}"#)
        }
        let credentials = BoxCredentials(
            accessToken: "token",
            refreshToken: "refresh",
            expiresAt: Date().addingTimeInterval(3600),
            userLogin: "user@example.test",
            displayName: "User"
        )
        return BoxAPIClient(credentials: credentials, session: session)
    }

    private func listings() -> [StubHTTP.Recorded] {
        StubHTTP.requests(host: Self.host).filter { $0.url.path.hasSuffix("/items") }
    }

    @Test("A large root folder is listed by marker, unsorted")
    func rootListsByMarker() async throws {
        let client = makeTreeClient(["0": (0..<1500).map { (id: "f\($0)", type: "file", name: String(format: "file%04d.txt", $0)) }])

        let items = try await client.listFolder(path: "/")

        #expect(items.count == 1500)
        #expect(Set(items.map(\.name)).count == 1500)
        let requests = listings()
        #expect(requests.map { $0.query("marker") } == [nil, "m1000"])
        #expect(requests.allSatisfy { $0.query("usemarker") == "true" && $0.query("offset") == nil })
        #expect(requests.allSatisfy { $0.query("limit") == "1000" })
        // Box can't sort a marker-paged listing of the root folder.
        #expect(requests.allSatisfy { $0.query("sort") == nil })
    }

    @Test("A name beyond the first page is found by following the marker, and other folders are sorted")
    func findingANameFollowsTheMarker() async throws {
        let client = makeTreeClient([
            "0": (0..<2500).map { (id: "d\($0)", type: "folder", name: String(format: "dir%04d", $0)) },
            "d2400": [(id: "x", type: "file", name: "inside.txt")],
        ])

        let items = try await client.listFolder(path: "/dir2400")

        #expect(items.map(\.path) == ["/dir2400/inside.txt"])
        let requests = listings()
        // The lookup stops at the page that has the name.
        #expect(requests.filter { $0.url.path.hasSuffix("/folders/0/items") }.map { $0.query("marker") } == [nil, "m1000", "m2000"])
        let inner = try #require(requests.last)
        #expect(inner.url.path.hasSuffix("/folders/d2400/items"))
        #expect(inner.query("sort") == "name")
        #expect(inner.query("direction") == "ASC")
        #expect(inner.query("usemarker") == "true")
    }
}
