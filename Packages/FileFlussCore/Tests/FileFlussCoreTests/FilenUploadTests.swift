import Testing
import Foundation
import CryptoKit
@testable import FileFlussCore

/// Filen's hosts are fixed, so these join the serialized
/// `FilenFolderCacheTests` suite.
extension FilenFolderCacheTests {
    private static let ingestHost = "ingest.filen.io"
    private static let uploadMasterKey = String(repeating: "ab", count: 32)
    private static let fastRetries = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    private func uploadClient(ingest: @escaping StubHTTP.Handler) -> FilenAPIClient {
        let session = StubHTTP.session(host: "gateway.filen.io") { _ in .json(#"{"status": true, "data": {}}"#) }
        // Registers the ingest host's answers and starts its log afresh.
        _ = StubHTTP.session(host: Self.ingestHost, handler: ingest)
        let credentials = FilenCredentials(email: "user@example.test", apiKey: "key", masterKeys: [Self.uploadMasterKey], rootFolderUuid: "root-uuid")
        return FilenAPIClient(credentials: credentials, session: session)
    }

    @Test("An upload reads the file a chunk at a time; a chunk that fails with a 503 is sent again")
    func chunkedUploadRetriesAChunk() async throws {
        let data = StreamingCryptoReference.bytes(count: 2 * FilenAPIClient.plaintextChunkSize + 4321, seed: 21)
        let failures = CallCounter()
        let client = uploadClient { request in
            if request.query("index") == "1", failures.next() == 1 { return .json(#"{"status": false}"#, status: 503) }
            return .json(#"{"status": true, "data": {}}"#)
        }
        let file = try StreamingCryptoReference.file(data)
        defer { try? FileManager.default.removeItem(at: file) }

        let progress = ProgressTally()
        try await ChunkRetry.$policy.withValue(Self.fastRetries) {
            try await client.uploadFile(from: file, to: "/big.bin", onBytes: { progress.add($0) })
        }

        let chunks = StubHTTP.requests(host: Self.ingestHost)
        #expect(chunks.compactMap { $0.query("index") } == ["0", "1", "1", "2"])
        #expect(progress.total == Int64(data.count))

        // Every chunk the server kept carries the hash of its own bytes,
        // and together they decrypt to the file under the key the
        // metadata names.
        let kept = [chunks[0], chunks[2], chunks[3]]
        for chunk in kept {
            let hash = Data(SHA512.hash(data: chunk.body)).map { String(format: "%02x", $0) }.joined()
            #expect(chunk.query("hash") == hash)
        }
        let done = try #require(StubHTTP.requests(host: "gateway.filen.io").first { $0.url.path == "/v3/upload/done" })
        let doneJSON = try #require(JSONSerialization.jsonObject(with: done.body) as? [String: Any])
        #expect(doneJSON["chunks"] as? Int == 3)
        let metadata = try FilenCrypto.decryptMetadata(try #require(doneJSON["metadata"] as? String),
                                                       aesKey: FilenCrypto.aesKeyFromV2MasterKey(Self.uploadMasterKey))
        let meta = try #require(JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any])
        #expect(meta["size"] as? Int == data.count)
        let fileKey = SymmetricKey(data: Data(try #require(meta["key"] as? String).utf8))
        var plain = Data()
        for chunk in kept { plain.append(try FilenCrypto.decryptFileChunk(chunk.body, aesKey: fileKey)) }
        #expect(plain == data)
    }

    @Test("A chunk the server rejects with a 4xx fails the upload at once")
    func rejectedChunkIsNotRetried() async throws {
        let client = uploadClient { _ in .json(#"{"status": false}"#, status: 400) }
        let file = try StreamingCryptoReference.file(StreamingCryptoReference.bytes(count: 10, seed: 22))
        defer { try? FileManager.default.removeItem(at: file) }

        await #expect(throws: CloudProviderError.self) {
            try await ChunkRetry.$policy.withValue(Self.fastRetries) {
                try await client.uploadFile(from: file, to: "/a.bin", onBytes: nil)
            }
        }
        #expect(StubHTTP.requests(host: Self.ingestHost).count == 1)
        #expect(!StubHTTP.requests(host: "gateway.filen.io").contains { $0.url.path == "/v3/upload/done" })
    }

    @Test("A chunk that keeps failing gives up after three tries")
    func persistentFailureGivesUp() async throws {
        let client = uploadClient { _ in .json(#"{"status": false}"#, status: 502) }
        let file = try StreamingCryptoReference.file(StreamingCryptoReference.bytes(count: 10, seed: 23))
        defer { try? FileManager.default.removeItem(at: file) }

        await #expect(throws: CloudProviderError.self) {
            try await ChunkRetry.$policy.withValue(Self.fastRetries) {
                try await client.uploadFile(from: file, to: "/a.bin", onBytes: nil)
            }
        }
        #expect(StubHTTP.requests(host: Self.ingestHost).count == 3)
    }
}

/// A thread-safe sum of reported byte deltas.
final class ProgressTally: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func add(_ delta: Int64) { lock.withLock { value += delta } }
    var total: Int64 { lock.withLock { value } }
}
