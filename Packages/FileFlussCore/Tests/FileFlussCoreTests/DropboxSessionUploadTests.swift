import Testing
import Foundation
@testable import FileFlussCore

/// Dropbox upload sessions: a chunk that fails is sent again, and when
/// Dropbox says the session is at another offset the upload goes on from
/// there.
@Suite("Dropbox upload sessions")
struct DropboxSessionUploadTests {
    static let fast = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    /// An upload session as Dropbox runs one. Faults are scripted per
    /// append/finish call, counted from 1.
    final class Server: @unchecked Sendable {
        enum Fault {
            case status(Int, retryAfter: String? = nil)
            /// Keep the bytes, then drop the connection before answering.
            case dropAfterStoring
        }
        private let lock = NSLock()
        private var received = Data()
        private var faults: [Int: Fault]
        private var calls = 0
        private var events: [String] = []
        private(set) var finishedPath: String?

        init(faults: [Int: Fault] = [:]) { self.faults = faults }

        var stored: Data { lock.withLock { received } }
        var log: [String] { lock.withLock { events } }

        func reply(_ request: StubHTTP.Recorded) -> StubHTTP.Reply {
            lock.withLock {
                let endpoint = request.url.lastPathComponent
                if endpoint == "start" { return .json(#"{"session_id":"S1"}"#) }
                guard let argText = request.header("Dropbox-API-Arg"),
                      let arg = try? JSONSerialization.jsonObject(with: Data(argText.utf8)) as? [String: Any],
                      let cursor = arg["cursor"] as? [String: Any],
                      let offset = (cursor["offset"] as? NSNumber)?.intValue else { return .json("{}", status: 400) }
                calls += 1
                events.append("\(endpoint == "finish" ? "finish" : "append") \(offset)")
                let fault = faults.removeValue(forKey: calls)
                if case .status(let status, let retryAfter) = fault {
                    var reply = StubHTTP.Reply.json(#"{"error_summary":"too_many_write_operations/"}"#, status: status)
                    if let retryAfter { reply.headers["Retry-After"] = retryAfter }
                    return reply
                }
                guard offset == received.count else {
                    let error = #"{".tag":"incorrect_offset","correct_offset":\#(received.count)}"#
                    let body = endpoint == "finish"
                        ? #"{"error_summary":"lookup_failed/incorrect_offset/","error":{".tag":"lookup_failed","lookup_failed":\#(error)}}"#
                        : #"{"error_summary":"incorrect_offset/","error":\#(error)}"#
                    return .json(body, status: 409)
                }
                received.append(request.body)
                if case .dropAfterStoring = fault { return .dropped }
                if endpoint == "finish" {
                    finishedPath = ((arg["commit"] as? [String: Any])?["path"] as? String)
                    return .json(#"{"name":"big.bin","id":"id:1"}"#)
                }
                return .json("null")
            }
        }
    }

    private func upload(_ data: Data, server: Server) async throws {
        let host = StubHTTP.uniqueHost("dropbox-session")
        let session = StubHTTP.session(host: host) { server.reply($0) }
        let client = DropboxAPIClient(
            credentials: DropboxCredentials(accessToken: "token", refreshToken: "refresh",
                                            expiresAt: Date().addingTimeInterval(3600), accountId: "a", displayName: "U"),
            session: session, contentHost: host, simpleUploadLimit: 10, sessionChunkSize: 1000)
        let file = try StreamingCryptoReference.file(data)
        defer { try? FileManager.default.removeItem(at: file) }
        try await ChunkRetry.$policy.withValue(Self.fast) {
            try await client.uploadFile(from: file, to: "/big.bin", onBytes: nil)
        }
    }

    @Test("A chunk turned away with a 429 is sent again")
    func rateLimitedChunkIsRetried() async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 61)
        let server = Server(faults: [2: .status(429, retryAfter: "0")])
        try await upload(data, server: server)
        #expect(server.stored == data)
        #expect(server.log == ["append 0", "append 1000", "append 1000", "finish 2000"])
        #expect(server.finishedPath == "/big.bin")
    }

    @Test("A chunk whose answer was lost goes on from the offset Dropbox reports")
    func lostAnswerFollowsCorrectOffset() async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 62)
        let server = Server(faults: [1: .dropAfterStoring])
        try await upload(data, server: server)
        #expect(server.stored == data)
        #expect(server.log == ["append 0", "append 0", "append 1000", "finish 2000"])
    }

    @Test("A finish whose offset is behind follows lookup_failed's correct offset")
    func finishFollowsCorrectOffset() async throws {
        let data = StreamingCryptoReference.bytes(count: 1500, seed: 63)
        // The first append lands but its answer is lost; the retry is told
        // the session is at 1000 and goes on to finish from there.
        let server = Server(faults: [1: .dropAfterStoring, 3: .status(503)])
        try await upload(data, server: server)
        #expect(server.stored == data)
        #expect(server.log == ["append 0", "append 0", "finish 1000", "finish 1000"])
    }

    @Test("A 4xx that isn't about the offset ends the upload at once")
    func clientErrorIsNotRetried() async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 64)
        let server = Server(faults: [2: .status(400)])
        await #expect(throws: CloudProviderError.self) { try await upload(data, server: server) }
        #expect(server.log == ["append 0", "append 1000"])
    }

    @Test("The correct offset is read from append and finish errors")
    func correctOffsetParsing() {
        let append = #"{"error_summary":"incorrect_offset/","error":{".tag":"incorrect_offset","correct_offset":4194304}}"#
        let finish = #"{"error":{".tag":"lookup_failed","lookup_failed":{".tag":"incorrect_offset","correct_offset":12}}}"#
        let other = #"{"error":{".tag":"lookup_failed","lookup_failed":{".tag":"not_found"}}}"#
        #expect(DropboxAPIClient.correctOffset(in: Data(append.utf8)) == 4_194_304)
        #expect(DropboxAPIClient.correctOffset(in: Data(finish.utf8)) == 12)
        #expect(DropboxAPIClient.correctOffset(in: Data(other.utf8)) == nil)
    }
}
