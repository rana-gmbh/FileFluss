import Testing
import Foundation
@testable import FileFlussCore

extension IDriveTests {
    private static let fastRetries = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    private func uploadRequests(_ uploadAnswers: [StubHTTP.Reply], size: Int) async throws -> (error: Error?, chunks: Int) {
        let server = StubHTTP.uniqueHost("idrive-chunks")
        let calls = CallCounter()
        let session = StubHTTP.session(host: server) { request in
            if request.url.lastPathComponent == "upload_session" {
                return .json(#"{"message":"SUCCESS","upload_session_id":"U1"}"#)
            }
            if request.url.lastPathComponent == "upload" {
                let n = calls.next()
                return n <= uploadAnswers.count ? uploadAnswers[n - 1] : .json(#"{"message":"SUCCESS"}"#)
            }
            return .json(#"{"message":"SUCCESS"}"#)
        }
        StubHTTP.register(host: "www.idrive.com") { _ in .json(#"{"driveToken":"drive-1"}"#) }
        let client = IDriveAPIClient(
            credentials: IDriveCredentials(accountToken: Self.jwt(["username": "u"]), userName: "u", driveServer: server),
            session: session
        )
        let file = try StreamingCryptoReference.file(StreamingCryptoReference.bytes(count: size, seed: 71))
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try await ChunkRetry.$policy.withValue(Self.fastRetries) {
                try await client.uploadFile(from: file, to: "/a.bin", onBytes: nil)
            }
            return (nil, calls.count)
        } catch {
            return (error, calls.count)
        }
    }

    @Test("A chunk turned away with a 429 is sent again after the Retry-After")
    func rateLimitedChunkIsRetried() async throws {
        var limited = StubHTTP.Reply.json("{}", status: 429)
        limited.headers["Retry-After"] = "0"
        let result = try await uploadRequests([limited], size: 1000)
        #expect(result.error == nil)
        #expect(result.chunks == 2)
    }

    @Test("A chunk rejected with a 4xx isn't sent again")
    func rejectedChunkIsNotRetried() async throws {
        let result = try await uploadRequests([.json("{}", status: 400)], size: 1000)
        #expect(result.error != nil)
        #expect(result.chunks == 1)
    }
}
