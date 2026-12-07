import Testing
import Foundation
@testable import FileFlussCore

/// Internxt uploads and downloads go through the fixed gateway host, so
/// these join the serialized `InternxtReplaceTests` suite.
extension InternxtReplaceTests {
    private static let streamingHost = "gateway.internxt.com"

    private static let streamingCredentials = InternxtCredentials(
        email: "test@example.invalid",
        token: "token",
        mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
        bucket: "0123456789abcdef01234567",
        rootFolderUuid: "root",
        bridgeUser: "bridge",
        userId: "user"
    )

    private static let fastRetries = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    @Test("An upload sends the file encrypted piece by piece, as one shard with its hash; a failed PUT is sent again")
    func streamedUpload() async throws {
        let data = StreamingCryptoReference.bytes(count: 2 * 1024 * 1024 + 5, seed: 11)
        let puts = CallCounter()
        let session = StubHTTP.session(host: Self.streamingHost) { request in
            let target = request.target
            if target.hasPrefix("/drive/folders/content/root/") { return .json(#"{"folders":[],"files":[]}"#) }
            if target.contains("/files/start") {
                return .json(#"{"uploads":[{"url":"https://gateway.internxt.com/put/shard","uuid":"shard1"}]}"#)
            }
            if target == "/put/shard" {
                return puts.next() == 1 ? .json("", status: 503) : .json("")
            }
            if target.hasSuffix("/files/finish") { return .json(#"{"id":"net-new"}"#) }
            if request.method == "POST" && request.url.path == "/drive/files" { return .json(#"{"uuid":"new"}"#) }
            return .json("{}")
        }
        let client = InternxtAPIClient(credentials: Self.streamingCredentials, session: session, retryDelayNanos: 1_000_000)
        let file = try StreamingCryptoReference.file(data)
        defer { try? FileManager.default.removeItem(at: file) }

        try await ChunkRetry.$policy.withValue(Self.fastRetries) {
            try await client.uploadFile(from: file, to: "/big.bin", onBytes: nil)
        }

        let requests = StubHTTP.requests(host: Self.streamingHost)
        let shardPuts = requests.filter { $0.url.path == "/put/shard" }
        #expect(shardPuts.count == 2)
        let body = try #require(shardPuts.last?.body)
        #expect(body.count == data.count)

        let start = try #require(requests.first { $0.target.contains("/files/start") })
        let startJSON = try #require(JSONSerialization.jsonObject(with: start.body) as? [String: Any])
        let uploads = try #require(startJSON["uploads"] as? [[String: Any]])
        #expect(uploads.first?["size"] as? Int == data.count)

        // The body decrypts with the key the finish step's index derives,
        // and the shard hash is that of the bytes sent.
        let finish = try #require(requests.first { $0.target.hasSuffix("/files/finish") })
        let finishJSON = try #require(JSONSerialization.jsonObject(with: finish.body) as? [String: Any])
        let indexHex = try #require(finishJSON["index"] as? String)
        let index = try #require(InternxtCrypto.hexDecode(indexHex))
        let key = try #require(InternxtCrypto.generateFileKey(mnemonic: Self.streamingCredentials.mnemonic,
                                                             bucketIdHex: Self.streamingCredentials.bucket, index: index))
        #expect(InternxtCrypto.aesCTR(body, key: key, iv: index.prefix(16)) == data)
        let shards = try #require(finishJSON["shards"] as? [[String: Any]])
        #expect(shards.first?["hash"] as? String == InternxtCrypto.shardHashHex(body))

        let registered = try #require(requests.first { $0.method == "POST" && $0.url.path == "/drive/files" })
        let entry = try #require(JSONSerialization.jsonObject(with: registered.body) as? [String: Any])
        #expect(entry["size"] as? Int == data.count)
    }

    @Test("A rejected PUT (4xx) isn't sent again")
    func rejectedPutNotRetried() async throws {
        let session = StubHTTP.session(host: Self.streamingHost) { request in
            let target = request.target
            if target.hasPrefix("/drive/folders/content/root/") { return .json(#"{"folders":[],"files":[]}"#) }
            if target.contains("/files/start") {
                return .json(#"{"uploads":[{"url":"https://gateway.internxt.com/put/shard","uuid":"shard1"}]}"#)
            }
            if target == "/put/shard" { return .json("", status: 403) }
            return .json("{}")
        }
        let client = InternxtAPIClient(credentials: Self.streamingCredentials, session: session, retryDelayNanos: 1_000_000)
        let file = try StreamingCryptoReference.file(Data("hello".utf8))
        defer { try? FileManager.default.removeItem(at: file) }

        await #expect(throws: CloudProviderError.self) {
            try await ChunkRetry.$policy.withValue(Self.fastRetries) {
                try await client.uploadFile(from: file, to: "/a.bin", onBytes: nil)
            }
        }
        #expect(StubHTTP.requests(host: Self.streamingHost).filter { $0.url.path == "/put/shard" }.count == 1)
    }

    @Test("A download decrypts its shards one after another onto disk, the keystream running on across them")
    func streamedDownload() async throws {
        let data = StreamingCryptoReference.bytes(count: 1_500_007, seed: 12)
        let index = Data((0..<32).map { UInt8($0) })
        let bucket = Self.streamingCredentials.bucket
        let key = try #require(InternxtCrypto.generateFileKey(mnemonic: Self.streamingCredentials.mnemonic, bucketIdHex: bucket, index: index))
        let cipher = try #require(InternxtCrypto.aesCTR(data, key: key, iv: index.prefix(16)))
        // Shards that don't end on an AES block.
        let cut = 700_001
        let shards = [cipher.prefix(cut), cipher.dropFirst(cut)].map { Data($0) }

        let session = StubHTTP.session(host: Self.streamingHost) { request in
            let target = request.target
            if target.hasPrefix("/drive/folders/content/root/folders/") { return .json(#"{"folders":[]}"#) }
            if target.hasPrefix("/drive/folders/content/root/files/") {
                return .json(#"{"files":[{"uuid":"f1","fileId":"n1","bucket":"\#(bucket)","plainName":"big","type":"bin","size":\#(data.count)}]}"#)
            }
            if target.hasSuffix("/files/n1/info") {
                return .json(#"{"index":"\#(InternxtCrypto.hexEncode(index))","shards":[{"index":1,"url":"https://gateway.internxt.com/shard/1"},{"index":0,"url":"https://gateway.internxt.com/shard/0"}]}"#)
            }
            if target == "/shard/0" { return StubHTTP.Reply(status: 200, headers: [:], body: shards[0]) }
            if target == "/shard/1" { return StubHTTP.Reply(status: 200, headers: [:], body: shards[1]) }
            return .json("{}", status: 404)
        }
        let client = InternxtAPIClient(credentials: Self.streamingCredentials, session: session, retryDelayNanos: 1_000_000)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("internxt-dl-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: destination) }

        try await client.downloadFile(remotePath: "/big.bin", to: destination, onBytes: nil)
        #expect(try Data(contentsOf: destination) == data)
    }
}
