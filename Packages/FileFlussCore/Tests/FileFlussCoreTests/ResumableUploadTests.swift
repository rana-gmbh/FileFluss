import Testing
import Foundation
@testable import FileFlussCore

/// A resumable upload session as Google Drive or OneDrive runs one: it
/// keeps the bytes it's sent at the offset they're for and says how much
/// it has. Faults are scripted per chunk PUT (counted from 1).
final class ResumableSessionServer: @unchecked Sendable {
    enum Flavor { case google, oneDrive }
    enum Fault {
        /// Answer with this status, keeping nothing.
        case status(Int, retryAfter: String? = nil)
        /// Keep the bytes, then drop the connection before answering.
        case dropAfterStoring
        /// Drop the connection before keeping anything.
        case dropBeforeStoring
        /// Keep the bytes, but say (and from then on have) only this many.
        case keepOnly(Int)
    }

    let flavor: Flavor
    let total: Int
    private let lock = NSLock()
    private var received = Data()
    private var faults: [Int: Fault]
    private var chunkPUTs = 0
    private var events: [String] = []

    init(_ flavor: Flavor, total: Int, faults: [Int: Fault] = [:]) {
        self.flavor = flavor
        self.total = total
        self.faults = faults
    }

    var stored: Data { lock.withLock { received } }
    /// "PUT a-b", "ASK", in order.
    var log: [String] { lock.withLock { events } }

    private var finished: StubHTTP.Reply {
        .json(#"{"id":"FILE1","name":"big.bin","mimeType":"application/octet-stream"}"#, status: flavor == .google ? 200 : 201)
    }

    private var progressReply: StubHTTP.Reply {
        switch flavor {
        case .google:
            var reply = StubHTTP.Reply(status: 308, headers: [:])
            if !received.isEmpty { reply.headers["Range"] = "bytes=0-\(received.count - 1)" }
            return reply
        case .oneDrive:
            return .json(#"{"nextExpectedRanges":["\#(received.count)-"]}"#, status: 202)
        }
    }

    func reply(_ request: StubHTTP.Recorded) -> StubHTTP.Reply {
        lock.withLock {
            // OneDrive's status question is a GET; Google's an empty PUT.
            if request.method == "GET" || request.header("Content-Range")?.hasPrefix("bytes */") == true {
                events.append("ASK")
                if received.count == total { return flavor == .google ? finished : .json("{}", status: 404) }
                return flavor == .google ? progressReply : .json(#"{"nextExpectedRanges":["\#(received.count)-"]}"#)
            }
            guard let range = request.header("Content-Range"),
                  let start = Int(range.dropFirst("bytes ".count).split(separator: "-").first ?? "") else {
                return .json("{}", status: 400)
            }
            chunkPUTs += 1
            events.append("PUT \(start)-\(start + request.body.count - 1)")
            let fault = faults.removeValue(forKey: chunkPUTs)
            switch fault {
            case .status(let status, let retryAfter):
                var reply = StubHTTP.Reply.json("{}", status: status)
                if let retryAfter { reply.headers["Retry-After"] = retryAfter }
                return reply
            case .dropBeforeStoring:
                return .dropped
            default:
                break
            }
            // Bytes for an offset the session has already passed are
            // rejected; overlapping bytes overwrite what's there.
            guard start <= received.count else { return .json("{}", status: 416) }
            received = received.prefix(start) + request.body
            if case .keepOnly(let count) = fault { received = received.prefix(count) }
            if case .dropAfterStoring = fault { return .dropped }
            return received.count == total ? finished : progressReply
        }
    }
}

@Suite("Resumable uploads: retry a chunk and go on from the server's offset")
struct ResumableUploadTests {
    static let fast = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)
    static let chunk = 1000

    /// Runs the Google or OneDrive session sender against `server`.
    /// (The stub server can't report upload progress — URLSession only
    /// does for real sockets — so progress across resends is covered by
    /// `HighWaterProgressTests`.)
    private func run(_ server: ResumableSessionServer, data: Data) async throws {
        let host = StubHTTP.uniqueHost("resumable")
        let session = StubHTTP.session(host: host) { server.reply($0) }
        let url = URL(string: "https://\(host)/session/1")!
        try await ChunkRetry.$policy.withValue(Self.fast) {
            switch server.flavor {
            case .google:
                let final = try await GoogleResumableUpload.send(
                    session: session, to: url, fileSize: data.count, chunkSize: Self.chunk,
                    readChunk: { data.subdata(in: $0..<($0 + $1)) }, onBytes: nil,
                    mapError: { CloudProviderError.serverError($0) })
                #expect(String(data: final, encoding: .utf8)?.contains("FILE1") == true)
            case .oneDrive:
                try await OneDriveResumableUpload.send(
                    session: session, to: url, fileSize: data.count, chunkSize: Self.chunk,
                    readChunk: { data.subdata(in: $0..<($0 + $1)) }, onBytes: nil,
                    mapError: { CloudProviderError.serverError($0) })
            }
        }
    }

    @Test("A chunk that fails once (503) is sent again after asking the server", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func failedChunkIsRetried(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 3500, seed: 41)
        let server = ResumableSessionServer(flavor, total: data.count, faults: [2: .status(503, retryAfter: "0")])
        try await run(server, data: data)
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-999", "PUT 1000-1999", "ASK", "PUT 1000-1999", "PUT 2000-2999", "PUT 3000-3499"])
    }

    @Test("A dropped connection after the server kept the chunk goes on after it, not from it", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func droppedAnswerIsNotResentBlindly(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 42)
        let server = ResumableSessionServer(flavor, total: data.count, faults: [1: .dropAfterStoring])
        try await run(server, data: data)
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-999", "ASK", "PUT 1000-1999", "PUT 2000-2499"])
    }

    @Test("A dropped connection before the server kept anything resends the chunk", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func droppedBeforeStoringIsResent(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 1500, seed: 43)
        let server = ResumableSessionServer(flavor, total: data.count, faults: [2: .dropBeforeStoring])
        try await run(server, data: data)
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-999", "PUT 1000-1499", "ASK", "PUT 1000-1499"])
    }

    @Test("When the server reports fewer bytes than were sent, the upload resumes from its offset", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func resumesFromSmallerCommittedOffset(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 44)
        let server = ResumableSessionServer(flavor, total: data.count, faults: [1: .keepOnly(600)])
        try await run(server, data: data)
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-999", "PUT 600-1599", "PUT 1600-2499"])
    }

    @Test("A 4xx ends the upload at once", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func clientErrorIsNotRetried(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 45)
        let server = ResumableSessionServer(flavor, total: data.count, faults: [2: .status(403)])
        await expectServerError(403) { try await run(server, data: data) }
        #expect(server.log == ["PUT 0-999", "PUT 1000-1999"])
    }

    @Test("A chunk that keeps failing gives up after three tries", arguments: [ResumableSessionServer.Flavor.google, .oneDrive])
    func persistentFailureGivesUp(flavor: ResumableSessionServer.Flavor) async throws {
        let data = StreamingCryptoReference.bytes(count: 2500, seed: 46)
        let server = ResumableSessionServer(flavor, total: data.count,
                                            faults: [2: .status(502), 3: .status(502), 4: .status(502)])
        await expectServerError(502) { try await run(server, data: data) }
        #expect(server.log == ["PUT 0-999", "PUT 1000-1999", "ASK", "PUT 1000-1999", "ASK", "PUT 1000-1999"])
    }

    private func expectServerError(_ status: Int, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected HTTP \(status) to end the upload")
        } catch CloudProviderError.serverError(let code) {
            #expect(code == status)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("Google's Range header gives the committed offset; none means nothing kept")
    func googleRangeParsing() {
        #expect(GoogleResumableUpload.committedOffset(range: "bytes=0-524287") == 524_288)
        #expect(GoogleResumableUpload.committedOffset(range: nil) == 0)
        #expect(GoogleResumableUpload.committedOffset(range: "garbage") == 0)
        #expect(OneDriveResumableUpload.nextExpected(in: Data(#"{"nextExpectedRanges":["26-"]}"#.utf8)) == 26)
        #expect(OneDriveResumableUpload.nextExpected(in: Data(#"{"nextExpectedRanges":["12-55","77-"]}"#.utf8)) == 12)
        #expect(OneDriveResumableUpload.nextExpected(in: Data("{}".utf8)) == nil)
    }

    @Test("Retry-After is believed for 429 and 503, capped; otherwise the pause doubles")
    func retryDelays() {
        let policy = ChunkRetryPolicy(attempts: 3, baseDelay: 1, maxDelay: 30)
        #expect(ChunkRetry.delay(afterFailures: 1, status: 429, retryAfter: "7", policy: policy) == 7)
        #expect(ChunkRetry.delay(afterFailures: 1, status: 503, retryAfter: "120", policy: policy) == 30)
        #expect(ChunkRetry.delay(afterFailures: 1, status: 500, retryAfter: "7", policy: policy) == 1)
        #expect(ChunkRetry.delay(afterFailures: 2, status: nil, retryAfter: nil, policy: policy) == 2)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(ChunkRetry.retryAfterSeconds("Tue, 14 Nov 2023 22:13:25 GMT", now: now) == 5)
        #expect(ChunkRetry.isTransient(status: 429) && ChunkRetry.isTransient(status: 503))
        #expect(!ChunkRetry.isTransient(status: 400) && !ChunkRetry.isTransient(status: 401) && !ChunkRetry.isTransient(status: 404))
        #expect(ChunkRetry.isTransient(URLError(.networkConnectionLost)))
        #expect(!ChunkRetry.isTransient(URLError(.cancelled)))
    }
}

/// The two Google Drive clients and OneDrive's client go through the shared
/// session senders; one upload through each wired-up client shows it.
@Suite("Resumable uploads through the clients")
struct ResumableClientTests {
    static let fast = ChunkRetryPolicy(attempts: 3, baseDelay: 0.001, maxDelay: 0.01)

    @Test("Google Drive: a resumable upload survives a failed chunk")
    func googleDriveClient() async throws {
        let host = StubHTTP.uniqueHost("gdrive-resume")
        let data = StreamingCryptoReference.bytes(count: 12 * 1024 * 1024 + 3, seed: 51)
        let server = ResumableSessionServer(.google, total: data.count, faults: [2: .status(500)])
        let session = StubHTTP.session(host: host) { request in
            if request.url.path == "/upload/session/1" { return server.reply(request) }
            if request.url.path == "/upload/drive/v3/files" {
                return StubHTTP.Reply(status: 200, headers: ["Location": "https://\(host)/upload/session/1"])
            }
            return .json(#"{"files":[]}"#)
        }
        let client = GoogleDriveAPIClient(
            credentials: GoogleDriveCredentials(accessToken: "token", refreshToken: "refresh",
                                               expiresAt: Date().addingTimeInterval(3600), userEmail: "u@example.com", displayName: "U"),
            session: session, apiHost: host)
        let file = try StreamingCryptoReference.file(data)
        defer { try? FileManager.default.removeItem(at: file) }

        try await ChunkRetry.$policy.withValue(Self.fast) {
            try await client.uploadFile(from: file, to: "/big.bin", onBytes: nil)
        }
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-10485759", "PUT 10485760-12582914", "ASK", "PUT 10485760-12582914"])
    }

    @Test("OneDrive: an upload session goes on from nextExpectedRanges after a dropped chunk")
    func oneDriveClient() async throws {
        let host = StubHTTP.uniqueHost("onedrive-resume")
        let data = StreamingCryptoReference.bytes(count: 11 * 1024 * 1024, seed: 52)
        let server = ResumableSessionServer(.oneDrive, total: data.count, faults: [1: .dropAfterStoring])
        let session = StubHTTP.session(host: host) { request in
            if request.url.path == "/upload/session/1" { return server.reply(request) }
            if request.url.path.hasSuffix(":/createUploadSession") {
                return .json(#"{"uploadUrl":"https://\#(host)/upload/session/1"}"#)
            }
            return .json("{}")
        }
        let client = OneDriveAPIClient(
            credentials: OneDriveCredentials(accessToken: "token", refreshToken: "refresh",
                                             expiresAt: Date().addingTimeInterval(3600), userEmail: "u@example.com"),
            session: session, graphHost: host)
        let file = try StreamingCryptoReference.file(data)
        defer { try? FileManager.default.removeItem(at: file) }

        try await ChunkRetry.$policy.withValue(Self.fast) {
            try await client.uploadFile(from: file, to: "/big.bin", onBytes: nil)
        }
        #expect(server.stored == data)
        #expect(server.log == ["PUT 0-10485759", "ASK", "PUT 10485760-11534335"])
    }
}
