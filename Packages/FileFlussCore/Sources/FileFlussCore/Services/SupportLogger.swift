import Foundation

/// Always-on, in-memory ring buffer of file/cloud operation events. Cheap
/// to call from any thread; the macOS app's SupportLogService snapshots
/// entries within the recording window when the user saves a support log.
///
/// Originally lived alongside SupportLogService in the macOS app. Split
/// out in Phase 0 step 7 because FileSystemService (which moved into the
/// package) logs every operation through it. The save-to-disk side of
/// support-log capture (the SupportLogService class, NSSavePanel, etc.)
/// stays in the macOS app.
/// `@unchecked Sendable`: every stored mutable property is read and written
/// only while holding `lock`.
public final class SupportLogger: @unchecked Sendable {
    public static let shared = SupportLogger()

    public struct Entry: Sendable {
        public let date: Date
        public let level: Level
        public let category: String
        public let message: String
    }

    public enum Level: String, Sendable {
        case info, notice, error
    }

    private let lock = NSLock()
    /// Fixed-capacity ring: once full, each new entry overwrites the oldest
    /// one in place, so `log` stays O(1) no matter how busy the app is.
    private var entries: [Entry] = []
    /// Index of the oldest entry once the ring is full (where the next
    /// entry is written).
    private var head = 0
    private let maxEntries: Int

    public convenience init() {
        self.init(maxEntries: 5000)
    }

    /// `maxEntries` is exposed for tests; the app uses `shared`.
    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
        entries.reserveCapacity(self.maxEntries)
    }

    public func log(_ message: String, category: String = "general", level: Level = .info) {
        // Redact before storing, outside the lock: the saved log goes to
        // whoever the user sends it to, and an echoed token must not.
        let entry = Entry(date: Date(), level: level, category: category, message: LogRedactor.redact(message))
        lock.lock()
        if entries.count < maxEntries {
            entries.append(entry)
        } else {
            entries[head] = entry
            head = (head + 1) % maxEntries
        }
        lock.unlock()
    }

    /// Entries logged at or after `date`, oldest first.
    public func snapshot(since date: Date) -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        var result: [Entry] = []
        let count = entries.count
        for offset in 0..<count {
            let entry = entries[(head + offset) % count]
            if entry.date >= date { result.append(entry) }
        }
        return result
    }
}
