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
}
