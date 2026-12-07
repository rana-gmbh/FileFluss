import Foundation
import os

private let resumableLog = Logger(subsystem: "com.rana.FileFluss", category: "resumable-upload")

/// What one request to a resumable session came to.
private enum SessionAnswer {
    /// The session is complete; the body describes the file.
    case finished(Data)
    /// The server has everything before this offset and wants the rest.
    case committed(Int)
    /// Worth another go after a pause — a dropped connection, a 5xx, a 429 —
    /// once the server has said how much it kept.
    case transient(status: Int?, retryAfter: String?, error: Error?)
}

/// One chunk of a resumable session, and its answer read by `classify`.
/// A transport failure that's worth retrying comes back as `.transient`;
/// any other error is thrown.
private func sendChunk(
    isolation: isolated (any Actor)? = #isolation,
    session: URLSession,
    to uploadURL: URL,
    offset: Int,
    fileSize: Int,
    chunk: Data,
    progress: HighWaterProgress,
    classify: (_ http: HTTPURLResponse, _ body: Data, _ sentUpTo: Int) throws -> SessionAnswer
) async throws -> SessionAnswer {
    var request = URLRequest(url: uploadURL)
    request.httpMethod = "PUT"
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue("bytes \(offset)-\(offset + chunk.count - 1)/\(fileSize)", forHTTPHeaderField: "Content-Range")
    request.setValue("\(chunk.count)", forHTTPHeaderField: "Content-Length")
    let sent: (Data, URLResponse)
    do {
        sent = try await session.uploadReportingProgress(for: request, body: chunk, onBytes: progress.nextAttempt(from: Int64(offset)))
    } catch where ChunkRetry.isTransient(error) {
        return .transient(status: nil, retryAfter: nil, error: error)
    }
    guard let http = sent.1 as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
    return try classify(http, sent.0, offset + chunk.count)
}

/// Sends a file through a resumable session: each chunk starts where the
/// server says it has data up to, not where the last one ended. After a
/// chunk fails (dropped connection, 5xx, 429) `ask` finds out what the
/// server kept, and the upload goes on from there, with up to
/// `ChunkRetry.policy.attempts` tries in a row without progress. Any other
/// answer ends the upload. Returns the final answer's body.
private func runResumableSession(
    isolation: isolated (any Actor)? = #isolation,
    service: String,
    session: URLSession,
    uploadURL: URL,
    fileSize: Int,
    chunkSize: Int,
    readChunk: (_ offset: Int, _ length: Int) throws -> Data,
    onBytes: ByteProgressHandler?,
    mapError: (_ status: Int) -> Error,
    classify: (_ http: HTTPURLResponse, _ body: Data, _ sentUpTo: Int) throws -> SessionAnswer,
    ask: () async throws -> SessionAnswer
) async throws -> Data {
    let policy = ChunkRetry.policy
    let progress = HighWaterProgress(onBytes)
    var offset = 0
    var failures = 0

    while true {
        try Task.checkCancellation()
        let answer: SessionAnswer
        if offset >= fileSize {
            // The server has every byte yet hasn't said the file is done: ask.
            answer = .transient(status: nil, retryAfter: nil, error: nil)
        } else {
            let length = min(chunkSize, fileSize - offset)
            let chunk = try readChunk(offset, length)
            answer = try await sendChunk(session: session, to: uploadURL, offset: offset, fileSize: fileSize,
                                         chunk: chunk, progress: progress, classify: classify)
        }

        switch answer {
        case .finished(let data):
            return data
        case .committed(let committed):
            if committed > offset {
                failures = 0
            } else {
                // An answer that kept nothing new is as good as a failure.
                failures += 1
                guard failures < policy.attempts else { throw CloudProviderError.invalidResponse }
            }
            offset = committed
        case .transient(let status, let retryAfter, let error):
            failures += 1
            guard failures < policy.attempts else { throw error ?? mapError(status ?? 0) }
            resumableLog.info("[\(service, privacy: .public)] chunk at \(offset) failed (HTTP \(status ?? 0)); asking what the session kept")
            try await ChunkRetry.pause(ChunkRetry.delay(afterFailures: failures, status: status, retryAfter: retryAfter, policy: policy))
            switch try await ask() {
            case .finished(let data): return data
            case .committed(let committed): offset = committed
            case .transient: break // The question failed too; the next round asks again.
            }
        }
    }
}

/// Google Drive's resumable upload, shared by both Google Drive clients:
/// each chunk is answered 308 with a `Range` of what Drive has kept, the
/// last one 200/201 with the file. After a failure Drive is asked with an
/// empty PUT carrying `Content-Range: bytes */total`.
enum GoogleResumableUpload {
    static let chunkSize = 10 * 1024 * 1024

    static func send(
        isolation: isolated (any Actor)? = #isolation,
        session: URLSession,
        to uploadURL: URL,
        fileSize: Int,
        chunkSize: Int = chunkSize,
        readChunk: (_ offset: Int, _ length: Int) throws -> Data,
        onBytes: ByteProgressHandler?,
        mapError: (_ status: Int) -> Error
    ) async throws -> Data {
        func classify(_ http: HTTPURLResponse, _ data: Data, _: Int) throws -> SessionAnswer {
            try answer(http, data: data, mapError: mapError)
        }
        return try await runResumableSession(
            service: "Google", session: session, uploadURL: uploadURL, fileSize: fileSize, chunkSize: chunkSize,
            readChunk: readChunk, onBytes: onBytes, mapError: mapError, classify: classify,
            ask: {
                var request = URLRequest(url: uploadURL)
                request.httpMethod = "PUT"
                request.setValue("bytes */\(fileSize)", forHTTPHeaderField: "Content-Range")
                request.setValue("0", forHTTPHeaderField: "Content-Length")
                request.httpBody = Data()
                let sent: (Data, URLResponse)
                do {
                    sent = try await session.data(for: request)
                } catch where ChunkRetry.isTransient(error) {
                    return .transient(status: nil, retryAfter: nil, error: error)
                }
                guard let http = sent.1 as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                return try classify(http, sent.0, 0)
            }
        )
    }

    private static func answer(_ http: HTTPURLResponse, data: Data, mapError: (Int) -> Error) throws -> SessionAnswer {
        switch http.statusCode {
        case 200...299:
            return .finished(data)
        case 308:
            return .committed(committedOffset(range: http.value(forHTTPHeaderField: "Range")))
        case let status where ChunkRetry.isTransient(status: status):
            return .transient(status: status, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), error: nil)
        case 403 where isRateLimited(data):
            // Google's "slow down" comes as a 403; it's retried like a 429.
            return .transient(status: 403, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), error: nil)
        default:
            throw mapError(http.statusCode)
        }
    }

    /// Whether a 403's body names one of Google's rate-limit reasons. Every
    /// other 403 — no permission, a full Drive, a daily quota — is a real
    /// failure.
    static func isRateLimited(_ body: Data) -> Bool {
        let text = String(decoding: body, as: UTF8.self)
        return text.contains("\"rateLimitExceeded\"") || text.contains("\"userRateLimitExceeded\"")
    }

    /// Drive's `Range: bytes=0-N` means it has the first N+1 bytes; no
    /// `Range` means it has none.
    static func committedOffset(range: String?) -> Int {
        guard let range, let dash = range.lastIndex(of: "-"),
              let last = Int(range[range.index(after: dash)...].trimmingCharacters(in: .whitespaces)) else { return 0 }
        return last + 1
    }
}

/// OneDrive's upload session: each chunk is answered 202 with the
/// `nextExpectedRanges` the session wants next, the last one 200/201 with
/// the item. After a failure the session is asked with a GET on its upload
/// URL.
///
/// A session that completed is gone: asking it then gets a 404. That
/// happens when the answer to the last chunk was lost, so `sessionGone`
/// is asked whether the file arrived after all; if it says no, the 404
/// fails the upload as before.
enum OneDriveResumableUpload {
    static let chunkSize = 10 * 1024 * 1024

    static func send(
        isolation: isolated (any Actor)? = #isolation,
        session: URLSession,
        to uploadURL: URL,
        fileSize: Int,
        chunkSize: Int = chunkSize,
        readChunk: (_ offset: Int, _ length: Int) throws -> Data,
        onBytes: ByteProgressHandler?,
        mapError: (_ status: Int) -> Error,
        sessionGone: () async throws -> Bool = { false }
    ) async throws {
        _ = try await runResumableSession(
            service: "OneDrive", session: session, uploadURL: uploadURL, fileSize: fileSize, chunkSize: chunkSize,
            readChunk: readChunk, onBytes: onBytes, mapError: mapError,
            classify: { http, data, sentUpTo in
                switch http.statusCode {
                case 200, 201:
                    return .finished(data)
                case 202:
                    // Without a readable range, the end of what was sent.
                    return .committed(nextExpected(in: data) ?? sentUpTo)
                case 416:
                    // Bytes it already has: ask what it wants instead.
                    return .transient(status: 416, retryAfter: nil, error: nil)
                case let status where ChunkRetry.isTransient(status: status):
                    return .transient(status: status, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), error: nil)
                default:
                    throw mapError(http.statusCode)
                }
            },
            ask: {
                let sent: (Data, URLResponse)
                do {
                    sent = try await session.data(for: URLRequest(url: uploadURL))
                } catch where ChunkRetry.isTransient(error) {
                    return .transient(status: nil, retryAfter: nil, error: error)
                }
                guard let http = sent.1 as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
                if (200...299).contains(http.statusCode), let next = nextExpected(in: sent.0) { return .committed(next) }
                if ChunkRetry.isTransient(status: http.statusCode) || (200...299).contains(http.statusCode) {
                    return .transient(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), error: nil)
                }
                if http.statusCode == 404, try await sessionGone() {
                    resumableLog.info("[OneDrive] the upload session is gone and the file is in place: its last answer was lost")
                    return .finished(Data())
                }
                throw mapError(http.statusCode)
            }
        )
    }

    /// The start of the first of `nextExpectedRanges` ("12345-" or
    /// "12345-67890").
    static func nextExpected(in data: Data) -> Int? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (json["nextExpectedRanges"] as? [String])?.first,
              let start = first.split(separator: "-", omittingEmptySubsequences: false).first else { return nil }
        return Int(start)
    }
}
