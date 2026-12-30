import Foundation

/// Storage usage snapshot for a single cloud account. Some providers
/// (e.g. enterprise plans that haven't been provisioned with a quota)
/// report no upper bound — `totalBytes` is nil in that case and the
/// UI renders just the used figure.
public struct CloudStorageQuota: Sendable, Equatable, Codable {
    public let usedBytes: Int64
    public let totalBytes: Int64?
    public let fetchedAt: Date

    public init(usedBytes: Int64, totalBytes: Int64?, fetchedAt: Date = Date()) {
        self.usedBytes = usedBytes
        self.totalBytes = totalBytes
        self.fetchedAt = fetchedAt
    }
}

public protocol CloudProvider: Sendable {
    var providerType: CloudProviderType { get }

    func authenticate() async throws
    func disconnect() async throws
    var isAuthenticated: Bool { get async }

    /// Maximum per-file upload size accepted by this provider, in bytes.
    /// Returning nil means "no documented limit" — uploads will still be
    /// attempted, and the server may reject them after the bytes have been
    /// transferred. Providers should override this when they have a known
    /// hard cap so the upload path can reject oversized files locally
    /// (pre-flight) instead of wasting bandwidth.
    var maxUploadFileSize: Int64? { get async }

    func listDirectory(at path: String) async throws -> [CloudFileItem]
    func downloadFile(remotePath: String, to localURL: URL) async throws
    func uploadFile(from localURL: URL, to remotePath: String) async throws

    /// Download with byte-level progress. Default implementation forwards to the
    /// non-progress variant; providers that can stream should override to emit deltas.
    func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws

    /// Upload with byte-level progress. Default implementation forwards to the
    /// non-progress variant; providers that can stream should override to emit deltas.
    func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws

    func deleteItem(at path: String) async throws
    func createDirectory(at path: String) async throws
    func renameItem(at path: String, to newName: String) async throws

    /// Server-side move on the same account: relocate `path` to `newPath`
    /// (full destination path, including the new filename). Default impl
    /// throws `.notImplemented` so callers can fall back to download+upload.
    func moveItem(at path: String, toPath newPath: String) async throws

    /// Server-side copy on the same account. Same conventions as `moveItem`.
    func copyItem(at path: String, toPath newPath: String) async throws

    /// Whether `copyItem` can copy a folder, not just a file.
    ///
    /// SFTP's server-side copy is one file per command and doesn't
    /// recurse. A batch containing a folder therefore has to fall back
    /// *before* anything is copied: deciding half way through would mean
    /// the fallback redoing the items that already succeeded.
    var canCopyDirectoriesServerSide: Bool { get async }

    func getFileMetadata(at path: String) async throws -> CloudFileItem
    func folderSize(at path: String) async throws -> Int64

    /// Search for files matching the query. Returns nil if the provider does not support search.
    func searchFiles(query: String, path: String?) async throws -> [CloudFileItem]?

    /// Sets the modification date on a remote file. Default implementation
    /// is a no-op so providers that don't expose this API still compile.
    /// Used by the transfer paths so a copy/move preserves the source file's
    /// mtime instead of stamping it with the upload time — matching Finder's
    /// behaviour across drives, local folders, and cloud accounts.
    func setModificationDate(at remotePath: String, to date: Date) async throws

    /// What this provider's public-link API can do. Defaults to
    /// `.unsupported` so providers without sharing need no changes; the
    /// context menu uses it to decide which entries to offer.
    var shareLinkCapabilities: ShareLinkCapabilities { get }

    /// Creates a public share link for an existing remote file. Default
    /// implementation throws `.notImplemented`.
    ///
    /// Implementations should return the server's own error message where
    /// they can: the common failures (admin disabled link sharing, password
    /// or expiry needs a paid plan) are only explicable server-side.
    func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink

    /// Returns the public link this file already has, or nil when it isn't
    /// shared. Only meaningful when `shareLinkCapabilities.canQueryExisting`;
    /// the default throws `.notImplemented`.
    func existingShareLink(at path: String) async throws -> CloudShareLink?

    /// Changes an existing link's settings (password, expiry, download
    /// permission) in place, keeping the same URL where the provider allows.
    func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink

    /// Withdraws the public link, making the file private again.
    func removeShareLink(at path: String) async throws

    /// Account-wide storage usage. Returning nil means the provider has no
    /// quota API or hasn't been wired to surface one — the status bar then
    /// renders no quota line for that account. The default implementation
    /// returns nil so providers compile without touching their files.
    /// Implementations should NOT cache here; the view model owns caching.
    func storageQuota() async throws -> CloudStorageQuota?

    /// What the service can hold of an item's tags itself. Defaults to
    /// `.none`: the tags are then FileFluss's own record only.
    var nativeTagSupport: NativeTagSupport { get }

    /// The service's own labels for the items of one folder, by item path.
    /// Items without a label are left out. Asked for after the listing,
    /// never as part of it, so a slow or failing answer costs no rows.
    func nativeTags(inFolder path: String) async throws -> [String: [FileTag]]

    /// Replaces the service's labels on one item with these (already in
    /// the form the service can hold, see `NativeTagSync.nativeForm`).
    func setNativeTags(_ tags: [FileTag], at path: String) async throws

    /// A small preview of a file, made by the service itself, as image bytes
    /// (JPEG or PNG) whose longer edge is about `maxPixelSize`. The gallery
    /// shows it instead of the type's icon.
    ///
    /// Nil means the service has no preview for this file — or no preview
    /// API at all, which is what the default says. The gallery then falls
    /// back to downloading small images and drawing them itself, so a
    /// provider only implements this to save that download.
    func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data?
}

extension CloudProvider {
    /// Creates the folder `path` for what a transfer is about to put into
    /// it, unless it is there already.
    ///
    /// Services differ on whether creating an existing folder is an error,
    /// so an error is believed only after a look into its parent. If the
    /// folder isn't there, the service refused it (IDrive takes no full stop
    /// in a folder's name) and this throws: nothing may be sent into it, or
    /// a move would delete originals that never arrived.
    public func createDirectoryIfNeeded(at path: String) async throws {
        do {
            try await createDirectory(at: path)
        } catch let error as CloudProviderError {
            // Files go to such an account without their folders.
            guard providerType.canCreateFolders else { return }
            switch error {
            case .notAuthenticated, .unauthorized, .invalidCredentials, .quotaExceeded:
                throw error // The rest of the transfer would fail the same way.
            default:
                break
            }
            let name = (path as NSString).lastPathComponent
            let parent = (path as NSString).deletingLastPathComponent
            // Many services don't tell "Photos" from "photos".
            let isThere = (try? await listDirectory(at: parent.isEmpty ? "/" : parent))?.contains {
                $0.isDirectory && $0.name.compare(name, options: .caseInsensitive) == .orderedSame
            } ?? false
            if isThere { return }
            try Task.checkCancellation()
            SupportLogger.shared.log("create folder \(path) FAILED: \(error.localizedDescription)", category: "transfer", level: .error)
            throw CloudProviderError.commandFailed(
                L10n.format("The folder “%@” couldn't be created, so nothing in it was copied: %@", name, error.localizedDescription)
            )
        }
    }

    /// Replaces the item at `path` with one `write` creates, without ever
    /// leaving neither.
    ///
    /// `write` gets a temporary path beside the old item. Only when it has
    /// finished does the old item go and the new one take its place, so a
    /// failed upload, a full account or a cancel leaves things as they were.
    /// `finalName` is for a replacement with a different name, as when a
    /// Google Doc arrives as a `.docx`.
    public func replacingItem(
        at path: String,
        finalName: String? = nil,
        isolation: isolated (any Actor)? = #isolation,
        using write: (_ temporaryPath: String) async throws -> Void
    ) async throws {
        let ns = path as NSString
        let name = finalName ?? ns.lastPathComponent
        let temporaryName = FileSystemService.temporaryReplacementName(for: name)
        let temporaryPath = ns.deletingLastPathComponent == "/"
            ? "/\(temporaryName)"
            : "\(ns.deletingLastPathComponent)/\(temporaryName)"
        do {
            try await write(temporaryPath)
            try await deleteItem(at: path)
        } catch {
            // Whichever step failed, the old item is still there.
            try? await deleteItem(at: temporaryPath)
            throw error
        }
        do {
            try await renameItem(at: temporaryPath, to: name)
        } catch {
            throw CloudProviderError.commandFailed(
                L10n.format("The new copy of “%@” was uploaded, but it couldn't be renamed and is still called “%@”.", name, temporaryName)
            )
        }
    }

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem]? {
        nil
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        try await uploadFile(from: localURL, to: remotePath)
    }

    public var maxUploadFileSize: Int64? {
        get async { nil }
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        throw CloudProviderError.notImplemented
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        throw CloudProviderError.notImplemented
    }

    /// True by default: a provider whose copy is a server-side API call
    /// copies a folder as readily as a file.
    public var canCopyDirectoriesServerSide: Bool {
        get async { true }
    }

    /// Default no-op — providers without an API to set mtime simply skip
    /// the call. Each transfer path uses `try?` so an unsupported provider
    /// never blocks the operation; the file will land with the server's
    /// upload time, which is the existing pre-fix behaviour.
    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        throw CloudProviderError.notImplemented
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        nil
    }

    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        nil
    }

    public var shareLinkCapabilities: ShareLinkCapabilities { .unsupported }

    public var nativeTagSupport: NativeTagSupport { .none }

    public func nativeTags(inFolder path: String) async throws -> [String: [FileTag]] {
        [:]
    }

    public func setNativeTags(_ tags: [FileTag], at path: String) async throws {
        throw CloudProviderError.notImplemented
    }

    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        throw CloudProviderError.notImplemented
    }

    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        throw CloudProviderError.notImplemented
    }

    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        throw CloudProviderError.notImplemented
    }

    public func removeShareLink(at path: String) async throws {
        throw CloudProviderError.notImplemented
    }
}
