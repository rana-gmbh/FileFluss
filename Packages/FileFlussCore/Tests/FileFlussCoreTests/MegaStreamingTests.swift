import Testing
import Foundation
import CommonCrypto
@testable import FileFlussCore

/// A MEGA upload and download end to end against a scripted server: the
/// file goes up encrypted from a staging copy, comes back down, and is
/// decrypted to disk a piece at a time.
@Suite("MEGA streaming upload and download")
struct MegaStreamingTests {
    static let masterKey: [UInt32] = [0x0102_0304, 0x0506_0708, 0x090A_0B0C, 0x0D0E_0F10]
    static let fastRetries = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    /// Shared state the scripted server reads and writes.
    final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var uploaded = Data()
        private var postFailures = 0
        init(postFailures: Int) { self.postFailures = postFailures }

        func reply(_ request: StubHTTP.Recorded, host: String) -> StubHTTP.Reply {
            switch request.url.path {
            case "/cs":
                let command = ((try? JSONSerialization.jsonObject(with: request.body)) as? [[String: Any]])?.first ?? [:]
                switch command["a"] as? String {
                case "f": return .json(#"[{"f":[{"h":"ROOT","p":"","u":"OWNUSER0001","t":2,"a":"","k":"","ts":0}]}]"#)
                case "u": return .json(#"[{"p":"https://\#(host)/ul/slot"}]"#)
                case "p": return .json(#"[{"f":[{"h":"NEWFILE","p":"ROOT","t":0}]}]"#)
                case "g": return .json(#"[{"g":"https://\#(host)/dl/NEWFILE","s":\#(lock.withLock { uploaded.count })}]"#)
                default: return .json("[0]")
                }
            case "/ul/slot":
                let fail = lock.withLock { () -> Bool in
                    if postFailures > 0 { postFailures -= 1; return true }
                    uploaded = request.body
                    return false
                }
                return fail ? .json("", status: 503) : StubHTTP.Reply(status: 200, headers: [:], body: Data("UPLOADHANDLE".utf8))
            case "/dl/NEWFILE":
                return StubHTTP.Reply(status: 200, headers: [:], body: lock.withLock { uploaded })
            default:
                return .json("", status: 404)
            }
        }
    }

    static func words(_ bytes: [UInt8]) -> [UInt32] {
        stride(from: 0, to: bytes.count - bytes.count % 4, by: 4).map {
            UInt32(bytes[$0]) << 24 | UInt32(bytes[$0 + 1]) << 16 | UInt32(bytes[$0 + 2]) << 8 | UInt32(bytes[$0 + 3])
        }
    }

    static func bytes(_ words: [UInt32]) -> [UInt8] {
        words.flatMap { [UInt8($0 >> 24 & 0xFF), UInt8($0 >> 16 & 0xFF), UInt8($0 >> 8 & 0xFF), UInt8($0 & 0xFF)] }
    }

    /// The node key a `p` command carries, unwrapped with the master key.
    static func nodeKey(in body: Data) throws -> [UInt32] {
        let command = try #require((try JSONSerialization.jsonObject(with: body) as? [[String: Any]])?.first)
        let node = try #require((command["n"] as? [[String: Any]])?.first)
        var b64 = try #require(node["k"] as? String).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        let wrapped = [UInt8](try #require(Data(base64Encoded: b64)))
        let key = bytes(masterKey)
        var out = [UInt8](repeating: 0, count: wrapped.count)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, wrapped, wrapped.count, &out, out.count, &moved)
        #expect(status == kCCSuccess)
        return words(out)
    }

    @Test("An upload goes up encrypted as before with its MAC, a failed POST is sent again, and it downloads back intact",
          arguments: [0, 1, 4_718_593])
    func roundTrip(size: Int) async throws {
        let host = StubHTTP.uniqueHost("mega-stream")
        let server = Server(postFailures: 1)
        let session = StubHTTP.session(host: host) { server.reply($0, host: host) }
        let client = MegaAPIClient(
            credentials: MegaCredentials(sessionId: "sid", masterKey: Self.masterKey, email: "u@example.com"),
            session: session,
            apiURL: "https://\(host)/cs",
            nodeTreeMaxAge: 3600
        )
        let data = StreamingCryptoReference.bytes(count: size, seed: 31)
        let file = try StreamingCryptoReference.file(data)
        let back = FileManager.default.temporaryDirectory.appendingPathComponent("mega-back-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: back)
        }

        let progress = ProgressTally()
        try await ChunkRetry.$policy.withValue(Self.fastRetries) {
            try await client.uploadFile(from: file, toFolder: "/", fileName: "big.bin", onBytes: { progress.add($0) })
        }

        let requests = StubHTTP.requests(host: host)
        let posts = requests.filter { $0.url.path == "/ul/slot" }
        #expect(posts.count == 2)
        let sent = try #require(posts.last?.body)
        #expect(sent.count == size)
        #expect(progress.total <= Int64(size))

        let slot = try #require(requests.first {
            ((try? JSONSerialization.jsonObject(with: $0.body)) as? [[String: Any]])?.first?["a"] as? String == "u"
        })
        #expect((((try JSONSerialization.jsonObject(with: slot.body)) as? [[String: Any]])?.first?["s"] as? Int) == size)

        // [k0^n0, k1^n1, k2^m0, k3^m1, n0, n1, m0, m1]: the content key, the
        // nonce and the file's meta-MAC, as MEGA's own apps send them.
        let put = try #require(requests.first {
            ((try? JSONSerialization.jsonObject(with: $0.body)) as? [[String: Any]])?.first?["a"] as? String == "p"
        })
        let composite = try Self.nodeKey(in: put.body)
        #expect(composite.count == 8)
        let key = [composite[0] ^ composite[4], composite[1] ^ composite[5], composite[2] ^ composite[6], composite[3] ^ composite[7]]
        let nonce = [composite[4], composite[5]]
        #expect(sent == (try MegaAPIClient.aesCTR(data: data, key: key, iv: nonce)))
        #expect([composite[6], composite[7]] == (try MegaFileMAC.metaMAC(of: data, key: key, nonce: nonce)))
        if size > 0 { #expect(composite[6] != 0 || composite[7] != 0) }

        // The download checks the MAC now that there is one.
        try await client.downloadFile(remotePath: "/big.bin", to: back, onBytes: nil)
        #expect(try Data(contentsOf: back) == data)
    }
}
