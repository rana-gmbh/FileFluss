import Foundation
import os

/// Delegate for URLSession tasks that reports byte-level transfer progress.
///
/// Pass to `session.download(for:delegate:)` for downloads (receives `didWriteData`)
/// or `session.upload(for:from:delegate:)` for uploads (receives `didSendBodyData`).
/// The `onBytes` closure is called with the byte *delta* since the last report,
/// so callers can simply accumulate.
public final class ByteProgressDelegate: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onBytes: @Sendable (Int64) -> Void
    private var lastSent: Int64 = 0
    private var lastWritten: Int64 = 0

    public init(onBytes: @escaping @Sendable (Int64) -> Void) {
        self.onBytes = onBytes
    }

    // Upload progress
    public func urlSession(_ session: URLSession,
                           task: URLSessionTask,
                           didSendBodyData bytesSent: Int64,
                           totalBytesSent: Int64,
                           totalBytesExpectedToSend: Int64) {
        let delta = totalBytesSent - lastSent
        if delta > 0 {
            lastSent = totalBytesSent
            onBytes(delta)
        }
    }

    // Download progress
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        let delta = totalBytesWritten - lastWritten
        if delta > 0 {
            lastWritten = totalBytesWritten
            onBytes(delta)
        }
    }

    // Required by URLSessionDownloadDelegate — no-op; the async API returns the file URL directly.
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {}
}

/// Closure passed to provider downloadFile/uploadFile to report byte-level deltas.
/// `@Sendable` because URLSession delegates are invoked off the main actor.
public typealias ByteProgressHandler = @Sendable (Int64) -> Void

/// Forwards byte progress for a body that may be sent more than once (after a
/// refreshed token or session, or a retried part) without counting the resent
/// bytes twice: each attempt counts from zero, and only what goes past the
/// furthest any attempt got is passed on.
final class HighWaterProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let onBytes: ByteProgressHandler?
    private var high: Int64 = 0
    private var current: Int64 = 0

    init(_ onBytes: ByteProgressHandler?) { self.onBytes = onBytes }

    /// Starts an attempt; returns the handler to give its request, or nil
    /// when nobody is listening.
    ///
    /// For a body sent in pieces, `offset` is where this piece starts in
    /// the whole: one tracker then covers the whole upload, and a piece
    /// sent again from an earlier offset (a resumable session that kept
    /// less than was sent) counts only what goes past the furthest point.
    func nextAttempt(from offset: Int64 = 0) -> ByteProgressHandler? {
        lock.withLock { current = offset }
        guard let onBytes else { return nil }
        return { [self] delta in
            let forward: Int64 = lock.withLock {
                current += delta
                let forward = max(0, current - high)
                high = max(high, current)
                return forward
            }
            if forward > 0 { onBytes(forward) }
        }
    }
}

/// URLSessionDataDelegate that streams a download straight to a staging file in
/// `StagingLocation`, reporting bytes and resuming a continuation on completion.
///
/// A data task (rather than a download task) is used deliberately: a download
/// task always buffers the whole response in URLSession's own temp on the
/// internal disk before handing it over, which defeats a user-chosen cache
/// folder on an external drive. Writing each chunk to our own file as it
/// arrives keeps memory flat and puts the bytes exactly where the user asked.
private final class DownloadProgressHandler: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onBytes: (@Sendable (Int64) -> Void)?
    private var completion: ((Result<(URL, URLResponse), Error>) -> Void)?
    private let destURL: URL
    private var handle: FileHandle?
    private var response: URLResponse?
    private var failure: Error?
    private var bytesWritten: Int64 = 0
    var ownedSession: URLSession?
    /// The delegate of the session the caller asked to download with. This
    /// handler runs on a session of its own, so without it a session that
    /// trusts a NAS's self-signed certificate would lose that trust for
    /// downloads — and every download from such a NAS would fail.
    var trustDelegate: URLSessionDelegate?

    init(onBytes: (@Sendable (Int64) -> Void)?,
         completion: @escaping (Result<(URL, URLResponse), Error>) -> Void) {
        self.onBytes = onBytes
        self.completion = completion
        self.destURL = StagingLocation.downloadStagingFile()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trustDelegate,
              trustDelegate.responds(to: #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:)))
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        trustDelegate.urlSession?(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response
        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: destURL)
        if handle == nil {
            failure = CocoaError(.fileWriteUnknown)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        do {
            try handle.write(contentsOf: data)
            bytesWritten += Int64(data.count)
            onBytes?(Int64(data.count))
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    /// Whether fewer bytes arrived than the server promised. Skipped for a
    /// compressed response, whose promise is about the bytes on the wire, and
    /// for a failed one, whose body isn't the file anyway.
    static func isTruncated(_ response: URLResponse, bytesWritten: Int64) -> Bool {
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.expectedContentLength > 0,
              http.value(forHTTPHeaderField: "Content-Encoding") == nil else { return false }
        return bytesWritten < http.expectedContentLength
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let completion else { return }
        self.completion = nil
        try? handle?.close()
        handle = nil
        defer { ownedSession?.finishTasksAndInvalidate() }

        if let err = error ?? failure {
            try? FileManager.default.removeItem(at: destURL)
            completion(.failure(err))
            return
        }
        guard let response else {
            try? FileManager.default.removeItem(at: destURL)
            completion(.failure(URLError(.cannotLoadFromNetwork)))
            return
        }
        if Self.isTruncated(response, bytesWritten: bytesWritten) {
            try? FileManager.default.removeItem(at: destURL)
            completion(.failure(URLError(.networkConnectionLost)))
            return
        }
        completion(.success((destURL, response)))
    }
}

extension URLSession {
    /// Download the request to a temp URL; reports byte progress if `onBytes` is non-nil.
    /// Returns (tempFileURL, URLResponse) like `session.download(for:)`.
    public func downloadReportingProgress(for request: URLRequest, onBytes: ByteProgressHandler?) async throws -> (URL, URLResponse) {
        // The continuation knows nothing of task cancellation by itself, which
        // left Cancel waiting for the current file to finish on its own.
        let running = OSAllocatedUnfairLock<(task: URLSessionDataTask?, cancelled: Bool)>(initialState: (nil, false))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let handler = DownloadProgressHandler(onBytes: onBytes) { result in
                    switch result {
                    case .success(let value): continuation.resume(returning: value)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
                // Dedicated session so the delegate is strongly retained and reliably
                // receives the streaming `didReceive` callbacks (a per-task delegate
                // on the async `data(for:delegate:)` doesn't always deliver them).
                handler.trustDelegate = delegate
                let session = URLSession(configuration: configuration, delegate: handler, delegateQueue: nil)
                handler.ownedSession = session
                let task = session.dataTask(with: request)
                let alreadyCancelled = running.withLock { state in
                    state.task = task
                    return state.cancelled
                }
                task.resume()
                if alreadyCancelled { task.cancel() }
            }
        } onCancel: {
            let task = running.withLock { state in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    /// Upload the contents of `fileURL` and return (responseData,
    /// URLResponse), reporting byte progress if `onBytes` is non-nil.
    ///
    /// Streams from disk: URLSession reads the file as it sends it, so a
    /// 10 GB upload costs no more memory than a 10 KB one. The `body: Data`
    /// variant below reads the whole file first, which for a 1.5 GB video
    /// means a 1.5 GB allocation before a single byte goes out — and
    /// URLSession may hold its own copy on top of that.
    public func uploadReportingProgress(for request: URLRequest, fromFile fileURL: URL, onBytes: ByteProgressHandler?) async throws -> (Data, URLResponse) {
        if let onBytes {
            let delegate = ByteProgressDelegate(onBytes: onBytes)
            return try await upload(for: request, fromFile: fileURL, delegate: delegate)
        }
        return try await upload(for: request, fromFile: fileURL)
    }

    /// Upload `body` and return (responseData, URLResponse). Reports byte progress if `onBytes` is non-nil.
    ///
    /// Prefer `uploadReportingProgress(for:fromFile:onBytes:)` when the body
    /// is a file on disk — this one holds all of it in memory.
    public func uploadReportingProgress(for request: URLRequest, body: Data, onBytes: ByteProgressHandler?) async throws -> (Data, URLResponse) {
        if let onBytes {
            let delegate = ByteProgressDelegate(onBytes: onBytes)
            return try await upload(for: request, from: body, delegate: delegate)
        }
        var req = request
        req.httpBody = body
        return try await data(for: req)
    }
}
