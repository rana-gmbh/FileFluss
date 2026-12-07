import Foundation

/// How often, and after how long, a failed chunk of an upload is sent again.
struct ChunkRetryPolicy: Sendable {
    /// Tries in all, the first included.
    var attempts: Int
    /// The pause after the first failure; it doubles after each one after.
    var baseDelay: TimeInterval
    /// The longest pause, whatever the server's Retry-After asks.
    var maxDelay: TimeInterval

    static let standard = ChunkRetryPolicy(attempts: 3, baseDelay: 1, maxDelay: 30)
}

/// Sending one chunk of a chunked or resumable upload again after a
/// failure that's worth another go — a dropped connection, a 5xx, a 429 —
/// rather than failing a multi-gigabyte upload and starting it over.
/// Answers that mean a real problem (other 4xx) are left to the caller.
enum ChunkRetry {
    /// Tests run with short pauses by setting this for their task.
    @TaskLocal static var policy = ChunkRetryPolicy.standard

    /// Statuses worth sending a chunk again for.
    static func isTransient(status: Int) -> Bool {
        status == 408 || status == 429 || [500, 502, 503, 504].contains(status)
    }

    /// Transport failures worth sending a chunk again for. Cancellation
    /// never is.
    static func isTransient(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return [
                .timedOut, .networkConnectionLost, .notConnectedToInternet,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                .badServerResponse, .resourceUnavailable,
            ].contains(urlError.code)
        }
        switch error as? CloudProviderError {
        case .rateLimited: return true
        case .serverError(let code): return isTransient(status: code)
        case .networkError(let inner): return isTransient(inner)
        default: return false
        }
    }

    /// The pause before the next try after `failures` failed ones. A 429 or
    /// 503 that says how long to wait is believed, up to the policy's cap.
    static func delay(afterFailures failures: Int, status: Int? = nil, retryAfter: String? = nil,
                      policy: ChunkRetryPolicy = policy) -> TimeInterval {
        if let status, status == 429 || status == 503,
           let retryAfter, let seconds = retryAfterSeconds(retryAfter) {
            return min(max(seconds, 0), policy.maxDelay)
        }
        let backoff = policy.baseDelay * pow(2, Double(max(failures - 1, 0)))
        return min(backoff, policy.maxDelay)
    }

    /// Retry-After as seconds: either a number or an HTTP date.
    static func retryAfterSeconds(_ value: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(trimmed), seconds.isFinite { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: trimmed) else { return nil }
        return date.timeIntervalSince(now)
    }

    static func pause(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Sends a chunk up to `policy.attempts` times. `send` makes one
    /// attempt (it's told which, from 1). A transient status or transport
    /// failure is retried after a pause; any other answer is returned as
    /// it came for the caller to judge — and so is the last attempt's
    /// transient answer, once the attempts are used up.
    static func send(
        isolation: isolated (any Actor)? = #isolation,
        _ send: (_ attempt: Int) async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        let policy = self.policy
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                let (data, http) = try await send(attempt)
                guard attempt < policy.attempts, isTransient(status: http.statusCode) else { return (data, http) }
                try await pause(delay(afterFailures: attempt, status: http.statusCode,
                                      retryAfter: http.value(forHTTPHeaderField: "Retry-After"), policy: policy))
            } catch where attempt < policy.attempts && isTransient(error) {
                try await pause(delay(afterFailures: attempt, policy: policy))
            }
            attempt += 1
        }
    }
}
