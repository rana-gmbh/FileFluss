import Foundation
import FileFlussCore
import os

private let editedCopyLog = Logger(subsystem: "com.rana.FileFluss", category: "editedCopy")

/// Sends edits of opened cloud files back to their account.
///
/// A cloud file that isn't on a mounted drive opens as a downloaded copy.
/// Saving in Word or Pages writes that copy, and nothing used to take it
/// further: the server kept the old version and the user thought their
/// work was saved. Now every copy FileFluss opens is watched while
/// FileFluss runs, and a save goes up on its own, shown in the transfer
/// list like any other upload.
///
/// - A save is uploaded once the copy has stopped changing for one pass,
///   so a save still being written never goes up half done.
/// - It replaces the file on the account only if that is still the version
///   that was opened. If someone changed it there in the meantime, or it is
///   gone, the edit goes up beside it as "Report (edited 2026-12-13
///   14.30.05).docx" and never over their change.
/// - The copy's own date is never touched: Pages and other document apps
///   would take that for a change by another app and complain on the next
///   save. What was uploaded is remembered here instead, so opening the
///   file again reuses the copy rather than setting it aside as unsaved.
@MainActor
final class EditedCopyUploader {
    static let shared = EditedCopyUploader()

    /// A copy's size and date, enough to tell one save from the next.
    struct Stamp: Equatable, Sendable {
        var modified: Date
        var size: Int64
    }

    /// What one watched copy belongs to and how far it has got.
    struct Watched {
        let accountId: UUID
        /// Where the edit goes: the file it was opened from, or the copy
        /// beside it once an edit had to go there.
        var remotePath: String
        /// The file on the account as it was opened or last uploaded.
        var remoteModified: Date
        var remoteSize: Int64
        /// The copy as it was downloaded or last uploaded.
        var settled: Stamp
        /// The copy as the last pass saw it, to wait until a save is done.
        var lastSeen: Stamp?
        var isUploading = false
        /// A save whose upload failed, and when to try it again. A new save
        /// goes up as soon as it's finished; the same one waits, longer each
        /// time, so a server that's down doesn't fill the transfer list.
        var failedStamp: Stamp?
        var failures = 0
        var retryAt: Date?
        /// Shows an upload in the transfer list.
        let report: @MainActor (TransferProgress) -> Void
        /// Called with the folder on the account an upload went into.
        let uploaded: @MainActor (String) -> Void
    }

    private(set) var watched: [URL: Watched] = [:]
    private var poller: Task<Void, Never>?
    /// How often copies are looked at. A save is uploaded on the second
    /// look that finds it unchanged.
    var interval: Duration = .seconds(2)
    /// The wait before a failed upload is tried again, doubled with each
    /// failure up to 15 minutes.
    var retryDelay: TimeInterval = 60

    // MARK: - Watching

    /// Watches `localURL`, the copy of `item` just opened, for saves. A copy
    /// already watched stays as it is, with any edit not yet uploaded.
    func watch(
        _ localURL: URL,
        accountId: UUID,
        item: CloudFileItem,
        report: @escaping @MainActor (TransferProgress) -> Void,
        uploaded: @escaping @MainActor (String) -> Void
    ) {
        let key = localURL.standardizedFileURL
        guard let stamp = Self.stamp(of: key) else { return }
        if let existing = watched[key], existing.accountId == accountId {
            // `didDownload` already moved it on if the copy was replaced.
        } else {
            watched[key] = Watched(
                accountId: accountId,
                remotePath: item.path,
                remoteModified: item.modificationDate,
                remoteSize: item.size,
                settled: stamp,
                report: report,
                uploaded: uploaded
            )
        }
        startPolling()
    }

    /// FileFluss has just written `localURL` afresh from `item`: that is the
    /// new starting point, not an edit. Without this a newer version
    /// downloaded for Quick Look would be taken for a save and sent back.
    func didDownload(_ localURL: URL, item: CloudFileItem) {
        let key = localURL.standardizedFileURL
        guard var entry = watched[key], let stamp = Self.stamp(of: key) else { return }
        entry.remotePath = item.path
        entry.remoteModified = item.modificationDate
        entry.remoteSize = item.size
        entry.settled = stamp
        entry.lastSeen = stamp
        watched[key] = entry
    }

    /// True when `localURL` holds an edit that hasn't reached the account
    /// yet: opening it again must show that edit, not download over it.
    func hasPendingEdit(_ localURL: URL) -> Bool {
        let key = localURL.standardizedFileURL
        guard let entry = watched[key], let now = Self.stamp(of: key) else { return false }
        return now != entry.settled
    }

    /// True when `localURL` is exactly what was last uploaded and `item`,
    /// the account's file as listed now, is still that upload: the copy is
    /// current although its date is later than the account's.
    func isUploadedCopy(_ localURL: URL, of item: CloudFileItem) -> Bool {
        let key = localURL.standardizedFileURL
        guard let entry = watched[key], entry.remotePath == item.path,
              let now = Self.stamp(of: key), now == entry.settled else { return false }
        return Self.sameRemote(item, modified: entry.remoteModified, size: entry.remoteSize)
    }

    /// Stops watching everything. For tests.
    func reset() {
        poller?.cancel()
        poller = nil
        watched = [:]
    }

    private func startPolling() {
        guard poller == nil else { return }
        // A strong capture: the uploader lives as long as the app, and a weak
        // one crossing into the task is what Swift 6.3 (the release build)
        // refuses.
        poller = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: self.interval)
                guard !Task.isCancelled else { return }
                await self.check()
            }
        }
    }

    // MARK: - One pass

    /// Looks at every watched copy once and uploads the saves that have
    /// finished. The timer calls it; tests call it directly.
    func check() async {
        let keys = Array(watched.keys)
        let stamps = await Task.detached(priority: .utility) {
            keys.map { ($0, Self.stamp(of: $0)) }
        }.value

        for (key, stamp) in stamps {
            guard var entry = watched[key], !entry.isUploading else { continue }
            guard let stamp else {
                // The copy is gone: the cache was cleared, or the user
                // deleted it. Nothing left to upload.
                watched[key] = nil
                continue
            }
            if stamp == entry.settled {
                entry.lastSeen = stamp
                watched[key] = entry
                continue
            }
            // Still being written, or only just finished: one more pass.
            guard entry.lastSeen == stamp else {
                entry.lastSeen = stamp
                watched[key] = entry
                continue
            }
            if entry.failedStamp == stamp, let retryAt = entry.retryAt, retryAt > Date() {
                continue
            }
            entry.isUploading = true
            watched[key] = entry
            await upload(key, stamp: stamp)
        }

        if watched.isEmpty {
            poller?.cancel()
            poller = nil
        }
    }

    // MARK: - Uploading

    private func upload(_ key: URL, stamp: Stamp) async {
        guard var entry = watched[key] else { return }
        defer {
            if var done = watched[key] {
                done.isUploading = false
                watched[key] = done
            }
        }
        let name = (entry.remotePath as NSString).lastPathComponent
        let parent = (entry.remotePath as NSString).deletingLastPathComponent
        let folder = parent.isEmpty ? "/" : parent

        let progress = TransferProgress(operation: "Uploading", totalItems: 1)
        let inbox = progress.byteInbox
        progress.transferredFileNames = [name]
        progress.totalFiles = 1
        progress.isCloudUpload = true
        progress.expectedBytesSingle = stamp.size
        entry.report(progress)
        defer {
            progress.completedItems = 1
            progress.endTime = Date()
            progress.isComplete = true
        }

        guard let provider = await SyncEngine.shared.provider(for: entry.accountId) else {
            progress.recordFailure(name, error: L10n.text("Cloud account not connected"))
            return
        }

        do {
            let siblings = try await provider.listDirectory(at: folder)
            let current = siblings.first { $0.name == name && !$0.isDirectory }
            var target = entry.remotePath
            if let current, Self.sameRemote(current, modified: entry.remoteModified, size: entry.remoteSize) {
                try await provider.replacingItem(at: current.path) { temporaryPath in
                    try await provider.uploadFile(from: key, to: temporaryPath, onBytes: { bytes in
                        inbox.addUpload(bytes)
                    })
                }
            } else {
                // Changed or gone on the account since it was opened: the
                // edit goes up beside it, never over someone else's change.
                let taken = Set(siblings.map(\.name))
                var sideName = CachedCopyDecision.preservedName(name, edited: stamp.modified)
                if taken.contains(sideName) {
                    sideName = CloudFileManagerViewModel.uniqueCloudName(for: sideName, existing: taken)
                }
                target = folder == "/" ? "/\(sideName)" : "\(folder)/\(sideName)"
                try await provider.uploadFile(from: key, to: target, onBytes: { bytes in
                    inbox.addUpload(bytes)
                })
                progress.recordNote(L10n.format(
                    "“%@” was changed on the account after you opened it, so your changes were uploaded beside it as “%@”.",
                    name, sideName
                ))
            }
            try? await provider.setModificationDate(at: target, to: stamp.modified)
            _ = progress.flushBytes()
            progress.totalBytes = stamp.size

            // What the account holds now is the new starting point.
            let after = try? await provider.listDirectory(at: folder)
            let arrived = after?.first { $0.path == target || $0.name == (target as NSString).lastPathComponent }
            entry = watched[key] ?? entry
            entry.remotePath = target
            entry.remoteModified = arrived?.modificationDate ?? stamp.modified
            entry.remoteSize = arrived?.size ?? stamp.size
            entry.settled = stamp
            entry.lastSeen = stamp
            entry.failedStamp = nil
            entry.failures = 0
            entry.retryAt = nil
            watched[key] = entry

            progress.recordSuccess(name)
            SupportLogger.shared.log("edited copy of \(name) uploaded to \(target)", category: "cloud")
            editedCopyLog.info("Uploaded edited copy \(target, privacy: .public)")
            entry.uploaded(folder)
        } catch {
            // The copy keeps the edit; the next save tries again, and opening
            // the file again shows the copy rather than downloading over it.
            progress.recordFailure(name, error: error.localizedDescription)
            if var failed = watched[key] {
                failed.failures = failed.failedStamp == stamp ? failed.failures + 1 : 1
                failed.failedStamp = stamp
                let wait = min(retryDelay * pow(2, Double(failed.failures - 1)), 15 * 60)
                failed.retryAt = Date().addingTimeInterval(wait)
                watched[key] = failed
            }
            SupportLogger.shared.log("edited copy of \(name) couldn't be uploaded: \(error.localizedDescription)", category: "cloud", level: .error)
        }
    }

    // MARK: - Helpers

    nonisolated static func stamp(of url: URL) -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Stamp(modified: modified, size: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
    }

    /// Whether `item` is still the file that was opened or last uploaded.
    /// Some accounts list no size for a file; the date decides then.
    nonisolated static func sameRemote(_ item: CloudFileItem, modified: Date, size: Int64) -> Bool {
        let sameDate = abs(item.modificationDate.timeIntervalSince(modified)) <= CachedCopyDecision.dateTolerance
        let sameSize = item.size == 0 || size == 0 || item.size == size
        return sameDate && sameSize
    }
}
