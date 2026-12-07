import Foundation

public extension URLSessionConfiguration {

    /// Configuration for a session that moves files.
    ///
    /// The two URLSession timeouts are easy to confuse, and getting them the
    /// wrong way round is what made large transfers fail:
    ///
    /// - `timeoutIntervalForRequest` is an **inactivity** guard — it fires
    ///   when no data has arrived for that long. This is the one worth
    ///   setting: it catches a connection that has genuinely stalled.
    /// - `timeoutIntervalForResource` is a **wall-clock cap on the whole
    ///   request**, however well it is going. Every provider here set one,
    ///   between five and thirty minutes, so a transfer bigger than the link
    ///   could carry in that time was killed in the middle — at roughly the
    ///   same percentage every attempt. A user reported a 1.5 GB upload to
    ///   Nextcloud stopping at about half, every time, while the same file
    ///   through Finder was fine. Five minutes at his upload speed is about
    ///   half the file.
    ///
    /// So this leaves the resource timeout at the system default (seven
    /// days) and keeps the inactivity guard. A long transfer is not a
    /// failing one; a silent one is.
    ///
    /// The inactivity guard itself has to be generous, and thirty seconds
    /// was not. Uploading a 3.7 GB file to Nextcloud sent every byte — the
    /// bar reached 100% — and then failed with "the request timed out",
    /// because once the body is sent the client is waiting for the server
    /// to answer, and a server finishing with several gigabytes can take
    /// longer than half a minute to do it. Five minutes of genuine silence
    /// still fails, which is what the guard is for; a host that is simply
    /// gone is refused or unreachable long before that.
    static func fileTransfer(inactivityTimeout: TimeInterval = 300) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = inactivityTimeout
        // No HTTP cache: provider responses are listings and file contents
        // that are never asked for twice by the same URL, and some services
        // (pCloud) put the access token in the URL, which the default disk
        // cache then kept in Caches/…/Cache.db.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
    }
}
