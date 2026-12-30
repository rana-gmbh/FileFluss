import Foundation
import os

/// Local file operations, each run off the main thread.
///
/// Not an actor: an actor does one thing at a time, so a 50 GB copy or a
/// folder-size walk used to make every folder opened in either panel wait
/// for it to finish. This holds no state that needs guarding, so calls run
/// side by side, on a queue because blocking disk work doesn't belong on the
/// cooperative thread pool.
public final class FileSystemService: Sendable {
    public static let shared = FileSystemService()

    private static let queue = DispatchQueue(
        label: "com.rana.FileFluss.fileSystem",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private static let resourceKeys: Set<URLResourceKey> = [
        .nameKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey,
        .contentModificationDateKey, .creationDateKey, .isHiddenKey,
        .isSymbolicLinkKey, .contentTypeKey
    ]

    public func listDirectory(at url: URL, showHidden: Bool = false) async throws -> [FileItem] {
        try await Self.perform {
            let contents = try Foundation.FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: Array(Self.resourceKeys),
                options: showHidden ? [] : [.skipsHiddenFiles]
            )

            return try contents.map { itemURL in
                let values = try itemURL.resourceValues(forKeys: Self.resourceKeys)
                return FileItem(url: itemURL, resourceValues: values)
            }
        }
    }

    public func createDirectory(at url: URL) async throws {
        try await Self.perform {
            do {
                try Foundation.FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: true
                )
                SupportLogger.shared.log("createDirectory: \(url.path)", category: "fs")
            } catch {
                SupportLogger.shared.log("createDirectory FAILED: \(url.path) — \(error.localizedDescription)", category: "fs", level: .error)
                throw error
            }
        }
    }

    public func deleteItem(at url: URL) async throws {
        try await Self.perform {
            do {
                try Foundation.FileManager.default.removeItem(at: url)
                SupportLogger.shared.log("deleteItem: \(url.path)", category: "fs")
            } catch {
                SupportLogger.shared.log("deleteItem FAILED: \(url.path) — \(error.localizedDescription) [\(Self.errorChain(error))]", category: "fs", level: .error)
                throw error
            }
        }
    }

    public func trashItem(at url: URL) async throws {
        try await Self.perform {
            do {
                try Foundation.FileManager.default.trashItem(at: url, resultingItemURL: nil)
                SupportLogger.shared.log("trashItem: \(url.path)", category: "fs")
            } catch {
                SupportLogger.shared.log("trashItem FAILED: \(url.path) — \(error.localizedDescription) [\(Self.errorChain(error))]", category: "fs", level: .error)
                throw error
            }
        }
    }

    /// Whether a `trashItem` failure is because the item's volume has no Trash
    /// (some external/USB and read-only volumes). macOS reports this as
    /// `NSFeatureUnsupportedError`, regardless of the file name — callers then
    /// offer an immediate permanent delete instead, like Finder. Detecting it by
    /// error code (rather than probing for a `.Trashes` folder) is filename- and
    /// state-independent: the earlier probe wrongly reported "Trash supported"
    /// once a volume already had a `.Trashes`, or for names beginning with `~`.
    public static func isNoTrashOnVolumeError(_ error: Error) -> Bool {
        (error as? CocoaError)?.code == .featureUnsupported
    }

    /// True when the file system refused the operation for want of
    /// permission — macOS withholding a protected folder such as Documents
    /// or Desktop, or the item's own ownership.
    ///
    /// Worth telling apart from every other failure, because the remedy is
    /// a setting the user can change rather than something the app can
    /// retry. A customer whose support log showed three of these in a row
    /// was told only "failed", which left him with nothing to do about it.
    public static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileWriteNoPermissionError || ns.code == NSFileReadNoPermissionError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain,
           ns.code == Int(EPERM) || ns.code == Int(EACCES) {
            return true
        }
        // Cocoa usually wraps the POSIX error that actually happened.
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionError(underlying)
        }
        return false
    }

    /// The domains and codes of an error and everything wrapped inside it,
    /// e.g. "NSCocoaErrorDomain 513 ← NSPOSIXErrorDomain 13". A localized
    /// message alone can't tell a support log reader which call failed or why.
    public static func errorChain(_ error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        while let ns = current, parts.count < 6 {
            parts.append("\(ns.domain) \(ns.code)")
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " ← ")
    }

    /// What a folder involved in a refused Trash looks like to this user.
    public struct FolderFacts: Equatable, Sendable {
        public var path: String
        public var ownerUID: uid_t
        public var isWritable: Bool

        public init(path: String, ownerUID: uid_t, isWritable: Bool) {
            self.path = path
            self.ownerUID = ownerUID
            self.isWritable = isWritable
        }

        /// stat and access only: both work on the Trash folder without Full
        /// Disk Access, unlike listing it. access() takes ACLs into account.
        public static func read(_ url: URL) -> FolderFacts? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return FolderFacts(path: url.path, ownerUID: info.st_uid,
                               isWritable: access(url.path, W_OK) == 0)
        }
    }

    /// Why macOS refused to move an item to the Trash, as far as it can be
    /// told from outside. Full Disk Access was the only answer offered
    /// before, but a process without it trashes files normally; a customer
    /// who had granted it, and could delete the same file outright, was
    /// still sent to that setting.
    public enum TrashRefusal: Equatable, Sendable {
        /// The Trash folder itself can't take the item: it belongs to
        /// someone else, or its permissions shut this user out. Finder
        /// fails the same way.
        case trashFolderUnwritable(trashPath: String, ownerUID: uid_t)
        /// The folder the item is in can't be changed by this user, so it
        /// can neither be trashed nor deleted.
        case folderNotWritable(folderPath: String)
        /// The item is in iCloud Drive, which is where Desktop and Documents
        /// live when they're synced with iCloud. It goes to iCloud Drive's
        /// own Trash, and macOS didn't let FileFluss use it. Both customer
        /// reports of a refused Trash were about files in those two folders.
        case iCloudDrive
        /// Nothing visible explains it.
        case unknown
    }

    public static func classifyTrashRefusal(trash: FolderFacts?, parent: FolderFacts?,
                                            userID: uid_t, inICloudDrive: Bool = false) -> TrashRefusal {
        // An iCloud Drive item doesn't go to the user's own Trash folder, so
        // what that folder looks like says nothing about it.
        if inICloudDrive {
            if let parent, !parent.isWritable {
                return .folderNotWritable(folderPath: parent.path)
            }
            return .iCloudDrive
        }
        if let trash, trash.ownerUID != userID || !trash.isWritable {
            return .trashFolderUnwritable(trashPath: trash.path, ownerUID: trash.ownerUID)
        }
        if let parent, !parent.isWritable {
            return .folderNotWritable(folderPath: parent.path)
        }
        return .unknown
    }

    /// Looks at the Trash this item would go to and at the folder it's in.
    public func diagnoseTrashRefusal(for url: URL) async -> TrashRefusal {
        (try? await Self.perform {
            var lookup = "ok"
            var trashURL: URL?
            do {
                trashURL = try Foundation.FileManager.default.url(
                    for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)
            } catch {
                lookup = Self.errorChain(error)
            }
            let trash = trashURL.flatMap(FolderFacts.read)
            let parent = FolderFacts.read(url.deletingLastPathComponent())
            let iCloud = Self.isInICloudDrive(url)
            let verdict = Self.classifyTrashRefusal(trash: trash, parent: parent, userID: getuid(), inICloudDrive: iCloud)
            SupportLogger.shared.log(
                "trash refusal: trash=\(Self.describe(trash)) (lookup \(lookup)) parent=\(Self.describe(parent)) "
                    + "icloud=\(iCloud ? "yes" : "no") uid=\(getuid()) → \(verdict)",
                category: "fs", level: .error)
            return verdict
        }) ?? .unknown
    }

    /// Whether an item lives in iCloud Drive. With "Desktop & Documents
    /// Folders" turned on in iCloud settings, the Desktop and Documents
    /// folders are part of it although their paths don't say so; iCloud
    /// marks them, and everything else it manages, with its file provider
    /// domain.
    public static func isInICloudDrive(
        _ url: URL,
        home: String = NSHomeDirectory(),
        fileProviderDomain: (String) -> String? = FileSystemService.fileProviderDomain(ofPath:)
    ) -> Bool {
        let path = url.standardizedFileURL.path
        if path.hasPrefix(home + "/Library/Mobile Documents/") { return true }
        var current = path
        while current.hasPrefix(home + "/"), current != home {
            if fileProviderDomain(current)?.hasPrefix("com.apple.CloudDocs") == true { return true }
            current = (current as NSString).deletingLastPathComponent
        }
        return false
    }

    /// The file provider domain macOS records on an item it syncs, e.g.
    /// `com.apple.CloudDocs.iCloudDriveFileProvider/…` for iCloud Drive.
    public static func fileProviderDomain(ofPath path: String) -> String? {
        extendedAttribute("com.apple.file-provider-domain-id", ofPath: path)
    }

    static func extendedAttribute(_ name: String, ofPath path: String) -> String? {
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, name, &buffer, size, 0, XATTR_NOFOLLOW)
        guard read > 0 else { return nil }
        return String(decoding: buffer.prefix(read), as: UTF8.self)
    }

    /// Reads the iCloud Drive folder once. If macOS hasn't asked yet
    /// whether FileFluss may use iCloud Drive, this is what makes it ask,
    /// in the moment the user wants something from it. True when FileFluss
    /// can read it.
    public func openICloudDrive() async -> Bool {
        (try? await Self.perform {
            let folder = NSHomeDirectory() + "/Library/Mobile Documents"
            let readable = (try? Foundation.FileManager.default.contentsOfDirectory(atPath: folder)) != nil
            SupportLogger.shared.log("iCloud Drive readable: \(readable ? "yes" : "no")", category: "fs")
            return readable
        }) ?? false
    }

    private static func describe(_ facts: FolderFacts?) -> String {
        guard let facts else { return "unreadable" }
        return "\(facts.path) owner \(facts.ownerUID) \(facts.isWritable ? "writable" : "not writable")"
    }

    /// A Terminal command that gives the Trash folder back to this user.
    /// Asks for an administrator password, which is why FileFluss hands it
    /// over rather than running it.
    public static func trashRepairCommand(trashPath: String) -> String {
        let quoted = "'" + trashPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "sudo chown \"$(id -u)\" \(quoted) && sudo chmod u+rwx \(quoted)"
    }

    /// Moves an item. On one volume that is a rename, as it always was. To
    /// another volume it is a copy, which is the part that takes time and can
    /// fail: it goes through `copyItem`'s staging, so it reports its bytes,
    /// stops when the task is cancelled, and never leaves a half-copied item
    /// under the real name. The source goes only once the copy is in place.
    public func moveItem(from source: URL, to destination: URL, onBytes: CopyProgress? = nil) async throws {
        try await moveItem(from: source, to: destination, onBytes: onBytes, allowClone: true)
    }

    func moveItem(from source: URL, to destination: URL, onBytes: CopyProgress?, allowClone: Bool) async throws {
        let context = CopyContext(onBytes: onBytes)
        try await Self.cancellable(context) {
            do {
                if Self.isOnSameVolume(source, asFolderOf: destination) {
                    try Foundation.FileManager.default.moveItem(at: source, to: destination)
                } else {
                    try Self.stagedCopy(of: source, to: destination, context: context, allowClone: allowClone) { temporary in
                        try Self.placeNew(temporary, at: destination)
                    }
                    try Self.removeSourceAfterMove(source)
                }
                SupportLogger.shared.log("moveItem: \(source.path) → \(destination.path)", category: "fs")
            } catch {
                SupportLogger.shared.log("moveItem FAILED: \(source.path) → \(destination.path) — \(error.localizedDescription)", category: "fs", level: .error)
                throw error
            }
        }
    }

    /// Copies an item to `destination`, which must not exist yet.
    ///
    /// The copy is made with `copyfile(3)`, as `FileManager` does: metadata,
    /// extended attributes, ACLs and resource forks go along, and on APFS
    /// files are cloned rather than copied. It is made beside the
    /// destination under a temporary name and renamed into place only when
    /// complete, so a cancel or a failure (disk full, an unreadable file)
    /// leaves nothing behind — a folder used to stay half-copied under its
    /// real name, looking complete. `onBytes` is told how many bytes moved,
    /// per chunk, from the copying thread. Cancelling the calling task stops
    /// the copy mid-file.
    public func copyItem(from source: URL, to destination: URL, onBytes: CopyProgress? = nil) async throws {
        try await copyItem(from: source, to: destination, onBytes: onBytes, allowClone: true)
    }

    /// `allowClone: false` forces a byte-by-byte copy even on APFS, where a
    /// clone would finish before a test could cancel it.
    func copyItem(from source: URL, to destination: URL, onBytes: CopyProgress?, allowClone: Bool) async throws {
        let context = CopyContext(onBytes: onBytes)
        try await Self.cancellable(context) {
            do {
                try Self.stagedCopy(of: source, to: destination, context: context, allowClone: allowClone) { temporary in
                    try Self.placeNew(temporary, at: destination)
                }
                SupportLogger.shared.log("copyItem: \(source.path) → \(destination.path)", category: "fs")
            } catch {
                SupportLogger.shared.log("copyItem FAILED: \(source.path) → \(destination.path) — \(error.localizedDescription)", category: "fs", level: .error)
                throw error
            }
        }
    }

    // MARK: - Replacing

    /// A name for the new copy while it's being written next to the item it
    /// will replace. Visible on purpose: if the app dies part way, whatever
    /// is left can be seen and deleted. The extension stays last because some
    /// servers judge an upload by it. A name without one, as most folders
    /// have, gets no full stop either: IDrive refuses a folder with one, so
    /// no folder could be replaced there.
    public static func temporaryReplacementName(for name: String) -> String {
        let ns = name as NSString
        let tag = UUID().uuidString.prefix(8).lowercased()
        // Leaves room in the 255 bytes most file systems allow for a name.
        let base = String(ns.deletingPathExtension.prefix(150))
        return ns.pathExtension.isEmpty
            ? "\(base)-filefluss-part-\(tag)"
            : "\(base).filefluss-part-\(tag).\(ns.pathExtension)"
    }

    /// Replaces `destination` with `source`, removing `source`. The old item
    /// stays until the new one is ready, so a failure loses neither.
    public func replaceItem(at destination: URL, withMoved source: URL, onBytes: CopyProgress? = nil) async throws {
        try await replaceItem(at: destination, withMoved: source, onBytes: onBytes, allowClone: true)
    }

    func replaceItem(at destination: URL, withMoved source: URL, onBytes: CopyProgress?, allowClone: Bool) async throws {
        let context = CopyContext(onBytes: onBytes)
        try await Self.cancellable(context) {
            let fm = Foundation.FileManager.default
            guard Self.isOnSameVolume(source, asFolderOf: destination) else {
                // A move across volumes is a copy, which is the slow part
                // that can fail. Doing it first leaves the swap as a single
                // rename, and the source goes only once the new copy is in.
                try Self.stagedCopy(of: source, to: destination, context: context, allowClone: allowClone) { temporary in
                    try Self.install(temporary, at: destination)
                }
                try Self.removeSourceAfterMove(source)
                return
            }
            let temporary = Self.temporarySibling(of: destination)
            try fm.moveItem(at: source, to: temporary)
            do {
                try Self.install(temporary, at: destination)
            } catch {
                try? fm.moveItem(at: temporary, to: source)
                throw error
            }
        }
    }

    /// Replaces `destination` with a copy of `source`. As above: the old item
    /// stays until the copy is complete, and a cancelled or failed copy
    /// leaves it untouched. Bytes and cancelling work as in `copyItem`.
    public func replaceItem(at destination: URL, withCopyOf source: URL, onBytes: CopyProgress? = nil) async throws {
        try await replaceItem(at: destination, withCopyOf: source, onBytes: onBytes, allowClone: true)
    }

    func replaceItem(at destination: URL, withCopyOf source: URL, onBytes: CopyProgress?, allowClone: Bool) async throws {
        let context = CopyContext(onBytes: onBytes)
        try await Self.cancellable(context) {
            try Self.stagedCopy(of: source, to: destination, context: context, allowClone: allowClone) { temporary in
                try Self.install(temporary, at: destination)
            }
        }
    }

    /// Synchronous form of `replaceItem(at:withCopyOf:)`, for callers that are
    /// already off the main thread (providers). The copy goes beside
    /// `destination` first, so a failed copy leaves the old item untouched.
    public static func placeCopy(of source: URL, at destination: URL) throws {
        let temporary = temporarySibling(of: destination)
        let fm = Foundation.FileManager.default
        do {
            try fm.copyItem(at: source, to: temporary)
            try install(temporary, at: destination)
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// Moves a finished download to where it belongs. The new file goes beside
    /// the old one first, because a move to another volume is really a copy
    /// and can fail part way, and removing the old file up front would then
    /// lose both. A crash can't leave a short file under the real name either.
    public static func placeDownload(from temporary: URL, at destination: URL) throws {
        let fm = Foundation.FileManager.default
        let sibling = temporarySibling(of: destination)
        do {
            try fm.moveItem(at: temporary, to: sibling)
            try install(sibling, at: destination)
        } catch {
            try? fm.removeItem(at: sibling)
            // The staging file is no use once the download can't be placed,
            // and it is as big as the download.
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// Swaps a finished copy into place. `temporary` has to be on the same
    /// volume as `destination`, which is what makes this a rename.
    public func installReplacement(_ temporary: URL, at destination: URL) async throws {
        try await Self.perform { try Self.install(temporary, at: destination) }
    }

    private static func install(_ temporary: URL, at destination: URL) throws {
        let fm = Foundation.FileManager.default
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: destination)
            }
            SupportLogger.shared.log("replaced: \(destination.path)", category: "fs")
        } catch {
            SupportLogger.shared.log("replace FAILED: \(destination.path) — \(error.localizedDescription)", category: "fs", level: .error)
            throw error
        }
    }

    private static func temporarySibling(of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(temporaryReplacementName(for: url.lastPathComponent))
    }

    // MARK: - Copying with copyfile

    /// Told how many bytes a copy has just moved. Called on the copying
    /// thread, once per chunk, so it has to be cheap and may not touch actor
    /// state: post to a lock-protected counter such as a transfer's inbox.
    public typealias CopyProgress = @Sendable (Int64) -> Void

    /// What one copy shares between copyfile's callback, which runs on the
    /// copying thread, and the task that may cancel it. Everything that
    /// changes is behind the lock.
    final class CopyContext: Sendable {
        struct State: Sendable {
            var cancelled = false
            /// Bytes reported so far for the file being copied now.
            var fileReported: Int64 = 0
            /// The error copyfile reported from inside the copy, if any.
            var failure: Int32 = 0
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let onBytes: CopyProgress?

        init(onBytes: CopyProgress?) {
            self.onBytes = onBytes
        }

        var isCancelled: Bool { state.withLock { $0.cancelled } }
        var failure: Int32 { state.withLock { $0.failure } }

        func cancel() { state.withLock { $0.cancelled = true } }

        func startFile() { state.withLock { $0.fileReported = 0 } }

        func fail(_ code: Int32) {
            state.withLock { if $0.failure == 0 { $0.failure = code } }
        }

        /// Brings the current file's count up to `total`, reporting the
        /// difference. Called with copyfile's running count, and with the
        /// file's size once it's done — a clone reports no data at all.
        func reportFile(upTo total: Int64) {
            let delta = state.withLock { state -> Int64 in
                let delta = total - state.fileReported
                if delta > 0 { state.fileReported = total }
                return delta
            }
            if delta > 0 { onBytes?(delta) }
        }
    }

    /// Runs a copy off the main thread and turns cancelling the calling task
    /// into a flag the copy checks between chunks.
    private static func cancellable(_ context: CopyContext, _ work: @escaping @Sendable () throws -> Void) async throws {
        try await withTaskCancellationHandler {
            try await perform(work)
        } onCancel: {
            context.cancel()
        }
    }

    /// Copies `source` beside `destination` under a temporary name, then
    /// lets `place` put it where it belongs. Whatever goes wrong — a cancel,
    /// a full disk, an unreadable file inside a folder — the temporary copy
    /// goes, and nothing else is touched: it is the only thing this created.
    static func stagedCopy(
        of source: URL,
        to destination: URL,
        context: CopyContext,
        allowClone: Bool,
        place: (_ temporary: URL) throws -> Void
    ) throws {
        let temporary = temporarySibling(of: destination)
        do {
            try copyWithCopyfile(source, to: temporary, context: context, allowClone: allowClone)
            if context.isCancelled { throw CancellationError() }
            try place(temporary)
        } catch {
            removeLeftover(temporary)
            throw error
        }
    }

    /// One `copyfile(3)` call, with a status callback for bytes and cancel.
    ///
    /// `COPYFILE_ALL` carries data, metadata, extended attributes, ACLs and
    /// resource forks, as `FileManager.copyItem` does; `COPYFILE_CLONE`
    /// clones on APFS and falls back to copying elsewhere. A folder is
    /// copied with `COPYFILE_RECURSIVE`; a symbolic link is copied as a link.
    static func copyWithCopyfile(_ source: URL, to destination: URL, context: CopyContext, allowClone: Bool) throws {
        if context.isCancelled { throw CancellationError() }
        var info = stat()
        guard lstat(source.path, &info) == 0 else { throw fileError(errno, at: source) }
        let kind = info.st_mode & S_IFMT
        var flags = copyfile_flags_t(COPYFILE_ALL) | copyfile_flags_t(COPYFILE_NOFOLLOW_SRC) | copyfile_flags_t(COPYFILE_EXCL)
        if kind == S_IFDIR { flags |= copyfile_flags_t(COPYFILE_RECURSIVE) }
        if allowClone { flags |= copyfile_flags_t(COPYFILE_CLONE) }

        // Runs on this thread, inside copyfile. It reaches the context only
        // through the pointer handed over below, and the context keeps all
        // of its state behind a lock.
        let callback: copyfile_callback_t = { what, stage, state, source, _, rawContext in
            guard let rawContext else { return COPYFILE_CONTINUE }
            let context = Unmanaged<CopyContext>.fromOpaque(rawContext).takeUnretainedValue()
            if stage == COPYFILE_ERR || what == COPYFILE_RECURSE_ERROR {
                // Stop, as FileManager does: half a folder is no copy.
                context.fail(errno)
                return COPYFILE_QUIT
            }
            switch (what, stage) {
            case (COPYFILE_RECURSE_FILE, COPYFILE_START):
                context.startFile()
            case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
                var copied: off_t = 0
                if let state, copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                    context.reportFile(upTo: Int64(copied))
                }
            case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
                // A cloned file moves no data; it counts once it is there.
                var fileInfo = stat()
                if let source, lstat(source, &fileInfo) == 0, fileInfo.st_mode & S_IFMT == S_IFREG {
                    context.reportFile(upTo: Int64(fileInfo.st_size))
                }
            default:
                break
            }
            return context.isCancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }

        guard let state = copyfile_state_alloc() else { throw fileError(ENOMEM, at: source) }
        defer { copyfile_state_free(state) }
        // Retained for the length of the call, so the callback's pointer can't dangle.
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), retained.toOpaque())

        context.startFile()
        let result = copyfile(source.path, destination.path, state, flags)
        let code = errno
        if context.isCancelled { throw CancellationError() }
        if result != 0 {
            let failure = context.failure
            throw fileError(failure != 0 ? failure : code, at: source)
        }
        // A single file reports no start or finish of its own, and a clone
        // no data: it counts in full once it is there.
        if kind == S_IFREG { context.reportFile(upTo: Int64(info.st_size)) }
    }

    /// Renames a finished copy to its real name, which must still be free:
    /// something that appeared there meanwhile is never replaced.
    static func placeNew(_ temporary: URL, at destination: URL) throws {
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { throw fileError(code, at: destination) }
        // A file system without exclusive rename. FileManager refuses an
        // existing destination too, only without the atomic check.
        try Foundation.FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// The last step of a move to another volume, once the copy is in place.
    private static func removeSourceAfterMove(_ source: URL) throws {
        do {
            try Foundation.FileManager.default.removeItem(at: source)
        } catch {
            SupportLogger.shared.log("move: copied, but the original couldn't be removed: \(source.path) — \(error.localizedDescription)", category: "fs", level: .error)
            throw error
        }
    }

    private static func removeLeftover(_ temporary: URL) {
        let fm = Foundation.FileManager.default
        var info = stat()
        guard lstat(temporary.path, &info) == 0 else { return }
        do {
            try fm.removeItem(at: temporary)
        } catch {
            SupportLogger.shared.log("couldn't remove the unfinished copy \(temporary.path): \(error.localizedDescription)", category: "fs", level: .error)
        }
    }

    /// Whether `source` and the folder `destination` goes into are on one
    /// volume, which makes a move a rename. When either can't be read, the
    /// rename is tried and reports the problem.
    public static func isOnSameVolume(_ source: URL, asFolderOf destination: URL) -> Bool {
        var sourceInfo = stat()
        var folderInfo = stat()
        guard lstat(source.path, &sourceInfo) == 0,
              stat(destination.deletingLastPathComponent().path, &folderInfo) == 0 else { return true }
        return sourceInfo.st_dev == folderInfo.st_dev
    }

    /// A POSIX error from a copy, as the Cocoa error FileManager would have
    /// thrown, so messages and `isPermissionError` read the same as before.
    static func fileError(_ code: Int32, at url: URL) -> Error {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        let cocoa: CocoaError.Code
        switch code {
        case ENOSPC, EDQUOT: cocoa = .fileWriteOutOfSpace
        case EACCES, EPERM: cocoa = .fileWriteNoPermission
        case ENOENT: cocoa = .fileNoSuchFile
        case EEXIST: cocoa = .fileWriteFileExists
        case EROFS: cocoa = .fileWriteVolumeReadOnly
        case ENAMETOOLONG: cocoa = .fileWriteInvalidFileName
        default: cocoa = .fileWriteUnknown
        }
        return CocoaError(cocoa, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: posix])
    }

    public func itemExists(at url: URL) async -> Bool {
        // `path`, not `path()`: the latter is percent-encoded, so a folder
        // like "Backup Übersicht" read as missing and Mirror's deletes there
        // did nothing while reporting success.
        (try? await Self.perform { Foundation.FileManager.default.fileExists(atPath: url.path) }) ?? false
    }

    /// Adds up a folder. Stops when the calling task is cancelled, so a size
    /// nobody is waiting for any more doesn't keep walking a huge tree.
    public func directorySize(at url: URL) async throws -> Int64 {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await Self.perform {
                let enumerator = Foundation.FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
                var totalSize: Int64 = 0
                while let fileURL = enumerator?.nextObject() as? URL {
                    if cancelled.withLock({ $0 }) { throw CancellationError() }
                    let values = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                    if values.isDirectory != true {
                        totalSize += Int64(values.fileSize ?? 0)
                    }
                }
                return totalSize
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
