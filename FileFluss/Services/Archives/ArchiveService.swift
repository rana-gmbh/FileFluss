import Foundation
import FileFlussCore

enum ArchiveError: LocalizedError {
    /// libarchive refused the file. Carries its own message, which names the
    /// real reason far better than anything this layer could invent.
    case unreadable(String)
    /// The entry list was readable but the data is encrypted, and FileFluss
    /// has no passphrase prompt yet.
    case encrypted
    /// `zip` or `ditto` exited non-zero.
    case toolFailed(tool: String, status: Int32, output: String)
    case toolMissing(String)
    case alreadyExists(String)
    /// An entry's path would have written outside the destination.
    case unsafeEntry(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let message):
            return L10n.format("The archive could not be read: %@", message)
        case .encrypted:
            return L10n.text("This archive is password-protected, which FileFluss cannot open yet.")
        case .toolFailed(let tool, let status, let output):
            let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? L10n.format("%@ failed with status %d.", tool, Int(status))
                : L10n.format("%@ failed: %@", tool, detail)
        case .toolMissing(let tool):
            return L10n.format("%@ is missing from this system.", tool)
        case .alreadyExists(let name):
            return L10n.format("\"%@\" already exists.", name)
        case .unsafeEntry(let name):
            return L10n.format("The archive contains an unsafe entry name (\"%@\"), so it was skipped.", name)
        }
    }
}

/// Reads archives through the system libarchive and writes zips through
/// `/usr/bin/zip`.
///
/// Free functions rather than an actor, deliberately. Every call builds its
/// own libarchive handle and shares nothing, so there is no state to protect
/// — and an actor would serialise calls, which is the wrong trade here:
/// unpacking a 3 GB archive in one panel must not stall listing a small one
/// in the other. Each `async` entry point hands its work to a detached task,
/// so no caller can put this on the main actor by accident.
enum ArchiveService {

    /// 256 KB: big enough that the per-call overhead disappears, small enough
    /// that progress keeps moving and a cancel is noticed promptly.
    private static let blockSize = 256 * 1024

    // MARK: - Listing

    /// Reads the archive's entry list. One pass over the headers: for a zip
    /// that is a seek to the central directory, for rar/7z/tar a walk through
    /// the file.
    static func list(_ url: URL, format: ArchiveFormat) async throws -> ArchiveTree {
        try await offMainActor { try listSync(url, format: format) }
    }

    static func listSync(_ url: URL, format: ArchiveFormat) throws -> ArchiveTree {
        var raw: [ArchiveEntry] = []
        var firstUnsafeEntry: String?
        try withReader(url, format: format) { handle in
            while let next = try nextEntry(handle, format: format, archiveURL: url) {
                if let entry = next.entry {
                    raw.append(entry)
                    if entry.isSymlink, firstUnsafeEntry == nil,
                       let target = archive_entry_symlink(next.pointer),
                       linkEscapes(String(cString: target)) {
                        firstUnsafeEntry = entry.path
                    }
                } else if firstUnsafeEntry == nil {
                    firstUnsafeEntry = next.refusedName
                }
                archive_read_data_skip(handle)
            }
        }
        var tree = ArchiveTree(rawEntries: raw)
        tree.firstUnsafeEntry = firstUnsafeEntry
        return tree
    }

    // MARK: - Extraction

    /// Writes the named entries into `destination`, dropping `prefix` from
    /// the front of each path — so a folder extracted out of
    /// `docs/reports/2026` arrives as `2026`, not as four nested folders.
    /// Returns the top-level items written, which is what a drag has to drop
    /// and a copy has to report.
    ///
    /// One pass over the archive however many entries were asked for:
    /// libarchive is a stream reader, and in a solid rar or 7z there is no
    /// cheaper way to reach the tenth entry than to walk the first nine.
    ///
    /// `markQuarantined` marks every file written as downloaded, whether or
    /// not the archive itself carries the mark — see `extractSync`.
    @discardableResult
    static func extract(
        entryPaths: Set<String>,
        from url: URL,
        format: ArchiveFormat,
        strippingPrefix prefix: String,
        into destination: URL,
        markQuarantined: Bool = false,
        onBytes: (@Sendable (Int64) -> Void)? = nil
    ) async throws -> [URL] {
        try await offMainActor {
            try extractSync(
                entryPaths: entryPaths, from: url, format: format,
                strippingPrefix: prefix, into: destination,
                markQuarantined: markQuarantined, onBytes: onBytes
            )
        }
    }

    /// Unpacks the whole archive into `destination`, which must already exist.
    ///
    /// `listed` is the archive's listing when the caller already has one.
    /// For a tar, 7z or rar listing is a full pass through the file (for a
    /// compressed tar, a full decompression), so listing it again here would
    /// cost as much as the extraction itself.
    static func extractAll(
        from url: URL,
        format: ArchiveFormat,
        into destination: URL,
        listed: ArchiveTree? = nil,
        onBytes: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        // Listed first, whichever tool unpacks it: an encrypted archive has
        // to be reported as one. ditto's own failure on a locked zip says
        // nothing about a password, and that is the one failure a user can
        // actually do something about.
        let tree: ArchiveTree
        if let listed {
            tree = listed
        } else {
            tree = try await list(url, format: format)
        }
        guard !tree.containsEncryptedEntries else { throw ArchiveError.encrypted }

        // A zip then goes through ditto, because a zip made on a Mac carries
        // resource forks and Finder metadata in `__MACOSX` AppleDouble
        // entries and ditto is the only tool that folds them back onto the
        // files. libarchive would leave a stray `__MACOSX` folder behind and
        // lose Finder tags and custom icons on a round trip.
        if format == .zip {
            // ditto gets the file as it is, so nothing FileFluss filters out
            // of the listing is filtered out of what ditto writes. An archive
            // with anything to filter doesn't reach it.
            if let unsafe = tree.firstUnsafeEntry { throw ArchiveError.unsafeEntry(unsafe) }
            try await runTool("/usr/bin/ditto", ["-x", "-k", url.path, destination.path], currentDirectory: nil)
            return
        }
        _ = try await extract(
            entryPaths: Set(tree.entries.map(\.path)),
            from: url, format: format, strippingPrefix: "",
            into: destination, onBytes: onBytes
        )
    }

    /// The blocking form. Callers that are already on a background queue of
    /// their own — the file-promise provider, which AppKit invokes on the
    /// queue it was handed — use this and skip the detour through a task.
    static func extractSync(
        entryPaths: Set<String>,
        from url: URL,
        format: ArchiveFormat,
        strippingPrefix prefix: String,
        into destination: URL,
        markQuarantined: Bool = false,
        onBytes: (@Sendable (Int64) -> Void)?
    ) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        var written: [URL] = []
        var remaining = entryPaths
        // Whatever came from the internet still did after unpacking. ditto
        // carries the flag across by itself; this path has to do it by hand.
        // The caller's word counts as much as the archive's own mark: an
        // archive opened from a cloud account is untrusted even when its
        // cached copy lost the mark, or was cached before copies got one.
        let quarantined = markQuarantined || Quarantine.isMarked(url)
        var buffer = [UInt8](repeating: 0, count: blockSize)
        // Directory dates are applied at the end: writing into a directory
        // bumps its mtime, so one stamped at creation would be wrong again by
        // the time its contents land.
        var directoryDates: [(URL, Date)] = []

        try withReader(url, format: format) { handle in
            while let next = try nextEntry(handle, format: format, archiveURL: url) {
                try Task.checkCancellation()
                guard let entry = next.entry, remaining.contains(entry.path) else {
                    archive_read_data_skip(handle)
                    continue
                }
                remaining.remove(entry.path)
                let target = try Self.targetURL(
                    for: entry.path, strippingPrefix: prefix, in: destination
                )
                if ArchiveEntry.parentPath(of: entry.path) == prefix {
                    written.append(target)
                }

                if entry.isDirectory {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    directoryDates.append((target, entry.modificationDate))
                } else if entry.isSymlink {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try writeSymlink(for: next.pointer, at: target, entryPath: entry.path)
                } else if entry.isEncrypted {
                    throw ArchiveError.encrypted
                } else {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try writeFile(
                        from: handle, to: target, entry: entry,
                        isExecutable: archive_entry_perm(next.pointer) & 0o100 != 0,
                        buffer: &buffer, onBytes: onBytes
                    )
                    if quarantined { Quarantine.mark(target) }
                }

                archive_read_data_skip(handle)
                if remaining.isEmpty { break }
            }
        }

        for (directory, date) in directoryDates {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: directory.path)
        }
        return written
    }

    private static func writeFile(
        from handle: OpaquePointer,
        to target: URL,
        entry: ArchiveEntry,
        isExecutable: Bool,
        buffer: inout [UInt8],
        onBytes: (@Sendable (Int64) -> Void)?
    ) throws {
        let fm = FileManager.default
        // Replace rather than append: extracting twice into the same staging
        // folder must not double a file's contents.
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        guard fm.createFile(atPath: target.path, contents: nil) else {
            throw ArchiveError.unreadable(
                L10n.format("Could not create \"%@\".", target.lastPathComponent)
            )
        }
        let fileHandle = try FileHandle(forWritingTo: target)
        defer { try? fileHandle.close() }

        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes {
                archive_read_data(handle, $0.baseAddress, size_t($0.count))
            }
            if count == 0 { break }
            guard count > 0 else { throw ArchiveError.unreadable(errorMessage(handle)) }
            let chunk = buffer.withUnsafeBytes { Data($0[0..<count]) }
            try fileHandle.write(contentsOf: chunk)
            onBytes?(Int64(count))
        }
        try? fileHandle.close()
        // The executable bit is the one permission worth keeping: without it
        // an unpacked tool or script won't run, which is what stopped the rar
        // install. Set as a fixed mode so setuid bits and odd owner
        // permissions from an archive never reach the disk.
        var attributes: [FileAttributeKey: Any] = [.modificationDate: entry.modificationDate]
        if isExecutable { attributes[.posixPermissions] = 0o755 }
        try? fm.setAttributes(attributes, ofItemAtPath: target.path)
    }

    /// Where `entryPath` lands under `root`.
    ///
    /// `ArchiveEntry.normalise` has already refused any `..`, so this is the
    /// second of two independent checks — the same belt-and-braces rule
    /// `SafeLocalPath` applies to names that arrive over a network.
    static func targetURL(
        for entryPath: String, strippingPrefix prefix: String, in root: URL
    ) throws -> URL {
        let relative: String
        if prefix.isEmpty {
            relative = entryPath
        } else if entryPath.hasPrefix(prefix + "/") {
            relative = String(entryPath.dropFirst(prefix.count + 1))
        } else {
            // Not under the prefix at all. Keep its own name rather than
            // write it somewhere it was never meant to go.
            relative = String(entryPath.split(separator: "/").last ?? "")
        }
        var url = root
        for component in relative.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        let rootPath = root.standardizedFileURL.path
        let resolved = url.standardizedFileURL.path
        guard resolved.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else {
            throw ArchiveError.unsafeEntry(entryPath)
        }
        return url
    }

    private static func linkEscapes(_ target: String) -> Bool {
        target.isEmpty || target.hasPrefix("/") || target.split(separator: "/").contains("..")
    }

    /// Recreates a symlink entry.
    ///
    /// Absolute targets, and targets containing `..`, are refused. A symlink
    /// is otherwise a two-step escape from the destination — write
    /// `link -> /etc`, then write `link/passwd` — and nothing FileFluss
    /// offers needs a link that points out of the archive.
    private static func writeSymlink(
        for pointer: OpaquePointer, at target: URL, entryPath: String
    ) throws {
        guard let raw = archive_entry_symlink(pointer) else { return }
        let linkTarget = String(cString: raw)
        guard !linkEscapes(linkTarget) else {
            throw ArchiveError.unsafeEntry(entryPath)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
        try fm.createSymbolicLink(atPath: target.path, withDestinationPath: linkTarget)
    }

    // MARK: - Creation

    /// Packs `names` (plain file names, relative to `directory`) into a new
    /// archive in the same folder, and returns it.
    ///
    /// A name inside the working directory, written so that a command-line
    /// tool can only read it as a path.
    static func commandLinePath(_ name: String) -> String {
        "./" + name
    }

    /// ZIP uses `/usr/bin/zip` rather than `ditto`: ditto takes a single
    /// source, so a multi-row selection would need a second code path.
    /// Info-ZIP takes the whole selection, recurses with `-r`, stores
    /// symlinks as symlinks with `-y` instead of following them out of the
    /// folder, and writes macOS metadata the same way Finder does. 7-Zip and
    /// the tarballs go through `bsdtar`, the libarchive front end that ships
    /// with macOS. RAR needs RARLAB's own tool (see `ArchiveCreationFormat`).
    ///
    /// Every tool runs verbose, because the one line per file it prints is
    /// the only progress there is to show.
    static func createArchive(
        names: [String],
        in directory: URL,
        archiveName: String,
        format: ArchiveCreationFormat,
        onFileAdded: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        let archiveURL = directory.appendingPathComponent(archiveName)
        // zip and rar *append* to an archive that already exists, which
        // would silently merge this selection into an older file.
        guard !FileManager.default.fileExists(atPath: archiveURL.path) else {
            throw ArchiveError.alreadyExists(archiveName)
        }

        // A file can be named anything, including `-TTsh evil.sh #`, which
        // `zip` would obey as an option. With `./` in front, no name can be
        // read as an option, nor as one of rar's `@listfile` arguments.
        let safeName = commandLinePath(archiveName)
        let safeNames = names.map(commandLinePath)

        let executable: String
        let arguments: [String]
        switch format {
        case .zip:
            executable = "/usr/bin/zip"
            arguments = ["-r", "-y", safeName] + safeNames
        case .sevenZip:
            executable = "/usr/bin/bsdtar"
            arguments = ["-c", "-v", "--format", "7zip", "-f", archiveName, "--"] + names
        case .tarGzip, .tarBzip2, .tarXZ:
            let filter = format == .tarGzip ? "-z" : format == .tarBzip2 ? "-j" : "-J"
            executable = "/usr/bin/bsdtar"
            arguments = ["-c", "-v", filter, "-f", archiveName, "--"] + names
        case .rar:
            guard let tool = ArchiveCreationFormat.rarTool else {
                throw ArchiveError.toolMissing("rar")
            }
            executable = tool
            // -r recurses, -ol stores symlinks as links, -y answers any
            // prompt with yes so the tool never waits on a terminal that
            // isn't there.
            arguments = ["a", "-r", "-ol", "-y", safeName, "--"] + safeNames
        }

        do {
            try await runTool(
                executable,
                arguments,
                currentDirectory: directory,
                onOutput: { line in
                    if let name = addedFileName(from: line) {
                        onFileAdded?(name)
                    } else {
                        SupportLogger.shared.log(
                            "\((executable as NSString).lastPathComponent): \(line)", category: "archive"
                        )
                    }
                }
            )
        } catch {
            // bsdtar and rar write straight to the final name, so a failure
            // or a cancel would otherwise leave a truncated archive that
            // looks like a finished one. The name was free when we started,
            // so whatever is there now is ours.
            try? FileManager.default.removeItem(at: archiveURL)
            throw error
        }
        return archiveURL
    }

    /// The ZIP case of `createArchive`.
    static func createZip(
        names: [String],
        in directory: URL,
        archiveName: String,
        onFileAdded: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        try await createArchive(
            names: names, in: directory, archiveName: archiveName,
            format: .zip, onFileAdded: onFileAdded
        )
    }

    /// The file name out of a tool's progress line, or nil for anything
    /// else it has to say. zip prints `  adding: sub/file.txt (deflated 62%)`,
    /// bsdtar `a sub/file.txt`, and rar `Adding    sub/file.txt    OK`.
    static func addedFileName(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for prefix in ["adding: ", "updating: "] where trimmed.hasPrefix(prefix) {
            var name = String(trimmed.dropFirst(prefix.count))
            if let paren = name.range(of: " (", options: .backwards) {
                name = String(name[name.startIndex..<paren.lowerBound])
            }
            return name.isEmpty ? nil : name
        }
        if trimmed.hasPrefix("a "), trimmed.count > 2 {
            return String(trimmed.dropFirst(2))
        }
        if trimmed.hasPrefix("Adding ") {
            var name = String(trimmed.dropFirst("Adding ".count))
                .trimmingCharacters(in: .whitespaces)
            // rar pads the name and appends a percentage and "OK".
            if name.hasSuffix("OK") { name = String(name.dropLast(2)) }
            name = name.trimmingCharacters(in: .whitespaces)
            while let last = name.last, last == "%" || last.isNumber || last == "\u{8}" {
                name.removeLast()
            }
            name = name.trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        return nil
    }

    // MARK: - libarchive plumbing

    /// Opens `url`, runs `body`, and frees the handle whichever way `body`
    /// leaves.
    private static func withReader(
        _ url: URL, format: ArchiveFormat, _ body: (OpaquePointer) throws -> Void
    ) throws {
        guard let handle = archive_read_new() else {
            throw ArchiveError.unreadable(L10n.text("Out of memory."))
        }
        defer { archive_read_free(handle) }

        archive_read_support_filter_all(handle)
        archive_read_support_format_all(handle)
        // `.gz`, `.bz2` and `.xz` hold one compressed stream and no entry
        // list, which only libarchive's "raw" reader accepts. It is enabled
        // for those extensions alone: raw bids on *any* file, so enabling it
        // everywhere would make every double-clicked document look like a
        // one-entry archive.
        if format.isSingleStream {
            archive_read_support_format_raw(handle)
        }

        guard archive_read_open_filename(handle, url.path, size_t(blockSize)) == FF_ARCHIVE_OK else {
            throw ArchiveError.unreadable(errorMessage(handle))
        }
        try body(handle)
    }

    /// One header from the archive. `entry` is nil for a header that exists
    /// but should not be shown — AppleDouble metadata, or a path refused as
    /// unsafe.
    private struct RawEntry {
        let pointer: OpaquePointer
        let entry: ArchiveEntry?
        /// The name of an entry left out for being unsafe.
        var refusedName: String? = nil
    }

    private static func nextEntry(
        _ handle: OpaquePointer, format: ArchiveFormat, archiveURL: URL
    ) throws -> RawEntry? {
        var raw: OpaquePointer?
        let status = archive_read_next_header(handle, &raw)
        if status == FF_ARCHIVE_EOF { return nil }
        // A warning means the header was understood but something about it
        // wasn't; carrying on is what bsdtar does and loses nothing.
        if status < FF_ARCHIVE_WARN {
            throw ArchiveError.unreadable(errorMessage(handle))
        }
        guard let pointer = raw else { return nil }

        let declared = (archive_entry_pathname_utf8(pointer) ?? archive_entry_pathname(pointer))
            .map { String(cString: $0) }
        // The raw reader has no name to give — a `.gz` is a single nameless
        // stream, which libarchive calls "data" — so the archive's own name
        // minus its extension stands in.
        //
        // Checked against what was declared rather than against the
        // extension alone: a tarball misnamed `backup.gz` still reads as a
        // tar through the gzip filter, and naming all of its entries after
        // the archive would collapse them into one row.
        let isNameless = (declared?.isEmpty ?? true) || declared == "data"
        let rawName: String
        if format.isSingleStream, isNameless {
            rawName = ArchiveFormat.baseName(ofArchive: archiveURL.lastPathComponent)
        } else if let declared, !declared.isEmpty {
            rawName = declared
        } else {
            return RawEntry(pointer: pointer, entry: nil)
        }

        guard let path = ArchiveEntry.normalise(path: rawName) else {
            SupportLogger.shared.log(
                "skipped unsafe archive entry \"\(rawName)\" in \(archiveURL.lastPathComponent)",
                category: "archive", level: .error
            )
            return RawEntry(pointer: pointer, entry: nil, refusedName: rawName)
        }
        // `__MACOSX/…` and `._name` hold the resource forks and Finder
        // metadata a Mac-made zip carries beside each file. They are not
        // files the user put there, and Finder doesn't show them either.
        if path == "__MACOSX" || path.hasPrefix("__MACOSX/") {
            return RawEntry(pointer: pointer, entry: nil)
        }
        if lastComponent(of: path).hasPrefix("._") {
            return RawEntry(pointer: pointer, entry: nil)
        }

        let fileType = archive_entry_filetype(pointer)
        let mask = mode_t(FF_AE_IFMT)
        let isDirectory = (fileType & mask) == mode_t(FF_AE_IFDIR)
        let isSymlink = (fileType & mask) == mode_t(FF_AE_IFLNK)
        let size = archive_entry_size_is_set(pointer) != 0 ? archive_entry_size(pointer) : 0
        let mtime = archive_entry_mtime(pointer)

        return RawEntry(pointer: pointer, entry: ArchiveEntry(
            path: path,
            isDirectory: isDirectory,
            isSymlink: isSymlink,
            size: isDirectory ? 0 : size,
            // An archive with no stored date reads as `distantPast`, which
            // the panel already renders as "--".
            modificationDate: mtime == 0 ? .distantPast : Date(timeIntervalSince1970: Double(mtime)),
            isEncrypted: archive_entry_is_encrypted(pointer) != 0
        ))
    }

    private static func lastComponent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    private static func errorMessage(_ handle: OpaquePointer) -> String {
        if let raw = archive_error_string(handle) {
            let message = String(cString: raw)
            if !message.isEmpty { return message }
        }
        return L10n.format("Error %d.", Int(archive_errno(handle)))
    }

    // MARK: - Executor plumbing

    /// Runs blocking work off the main actor, and passes a cancel on.
    ///
    /// `Task.detached` on its own would leave the work running after the
    /// user hit Cancel — a detached task inherits nothing from its parent,
    /// cancellation included — so the handler forwards it explicitly.
    private static func offMainActor<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Holds a running helper tool so the cancellation handler can reach it.
    /// `Process` is not `Sendable` and the handler runs on whichever thread
    /// cancelled; only `interrupt()` is called across that boundary, which
    /// Foundation permits.
    final class ToolProcess: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var interrupted = false

        /// Launches `process` unless a cancel came first. Launching and
        /// recording it happen under the lock, so `interrupt()` never reaches
        /// a process that hasn't been launched yet: `-interrupt` on one
        /// raises an Objective-C exception and takes the app down.
        func launch(_ process: Process) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !interrupted else { throw CancellationError() }
            try process.run()
            self.process = process
        }

        /// SIGINT rather than SIGTERM: zip handles an interrupt by deleting
        /// the archive it was part-way through writing, where a terminate
        /// would leave both that and its `ziXXXXXX` temp file behind.
        func interrupt() {
            lock.lock()
            interrupted = true
            let running = process
            lock.unlock()
            running?.interrupt()
        }
    }

    private static func runTool(
        _ executable: String,
        _ arguments: [String],
        currentDirectory: URL?,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ArchiveError.toolMissing((executable as NSString).lastPathComponent)
        }
        let box = ToolProcess()
        try await withTaskCancellationHandler {
            try await offMainActor {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                if let currentDirectory { process.currentDirectoryURL = currentDirectory }

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                try box.launch(process)

                // Drained while the tool runs: the pipe buffer fills on a large
                // archive and the tool then blocks on write for good.
                var tail = ToolOutputTail()
                var lines = ToolOutputLines()
                while true {
                    let chunk = pipe.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    tail.append(chunk)
                    guard let onOutput else { continue }
                    for line in lines.feed(chunk) { onOutput(line) }
                }
                process.waitUntilExit()
                try Task.checkCancellation()

                guard process.terminationStatus == 0 else {
                    throw ArchiveError.toolFailed(
                        tool: (executable as NSString).lastPathComponent,
                        status: process.terminationStatus,
                        output: String(decoding: tail.shown, as: UTF8.self)
                    )
                }
            }
        } onCancel: {
            box.interrupt()
        }
    }
}

/// The last few KB of a helper tool's output, for the error message. Only
/// the end is ever shown, so a chatty tool packing 100,000 files doesn't
/// hold all of its output in memory until it exits.
struct ToolOutputTail {
    static let shownBytes = 2048
    private var data = Data()

    mutating func append(_ chunk: Data) {
        data.append(chunk)
        // Trimmed in batches rather than on every chunk, so the copy is rare.
        if data.count > Self.shownBytes * 4 {
            data = Data(data.suffix(Self.shownBytes))
        }
    }

    /// What is shown: the last `shownBytes` at most.
    var shown: Data { Data(data.suffix(Self.shownBytes)) }

    /// What is held, which stays bounded however much the tool writes.
    var heldBytes: Int { data.count }
}

/// Splits a helper tool's output into lines as it arrives. Each chunk is
/// split once (the old loop copied the rest of the buffer for every line),
/// and bytes wait until their line is complete, so a character split
/// between two reads isn't garbled.
struct ToolOutputLines {
    /// A tool that never writes a newline still has its output passed on,
    /// in pieces of about this size, rather than buffered without end.
    static let maxPendingBytes = 64 * 1024
    private var pending = Data()

    /// The complete, non-empty lines that `chunk` finishes.
    mutating func feed(_ chunk: Data) -> [String] {
        pending.append(chunk)
        guard let lastNewline = pending.lastIndex(of: UInt8(ascii: "\n")) else {
            guard pending.count > Self.maxPendingBytes else { return [] }
            let line = String(decoding: pending, as: UTF8.self)
            pending = Data()
            return [line]
        }
        let lines = pending[pending.startIndex..<lastNewline]
            .split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        pending = Data(pending[pending.index(after: lastNewline)...])
        return lines
    }
}
