import Foundation

/// An account seen through its unlocked Cryptomator vaults.
///
/// Every path keeps its meaning: a path inside an unlocked vault's folder
/// reaches the vault's cleartext, so `/Backups/Tresor/Taxes/2026.pdf` is the
/// decrypted file and listing `/Backups/Tresor` lists the vault's root.
/// Everything else goes to the account unchanged. The rest of the app —
/// panels, transfers, the Finder drive — needs no notion of vaults: what
/// it writes into a vault's folder is encrypted on the way.
///
/// The vault folder itself is an ordinary folder of the account: renaming,
/// moving or deleting it acts on the folder, ciphertext and all. The engine
/// is told, so that the vault stays open and known where it is now. For that
/// alone an account is also seen this way while its vaults are locked.
public final class CryptomatorOverlayProvider: CloudProvider, @unchecked Sendable {
    /// The account's own provider.
    public let inner: any CloudProvider
    /// Unlocked vaults by the path of their folder on the account.
    let vaults: [String: CryptomatorVaultProvider]
    /// Who is told that a folder was renamed, moved or deleted.
    private let report: (engine: SyncEngine, accountId: UUID)?

    init(inner: any CloudProvider, vaults: [String: CryptomatorVaultProvider], report: (engine: SyncEngine, accountId: UUID)? = nil) {
        self.inner = inner
        self.vaults = vaults
        self.report = report
    }

    /// The vaults where they are now. This object can be older than that: a
    /// transfer or the Finder drive goes on using the one it was given.
    /// What it writes into a vault that was renamed since is still
    /// encrypted, and nothing goes to the place the vault has left.
    private var places: [String: CryptomatorVaultProvider] {
        var places = vaults
        for vault in vaults.values {
            var next = vault.successor
            while let moved = next {
                // Another vault may have come to a place this one has left.
                if moved.isInPlace || places[moved.vaultPath]?.isInPlace != true { places[moved.vaultPath] = moved }
                next = moved.successor
            }
        }
        return places
    }

    /// The account with the vaults in `folder` closed (see `keepingVaultsEncrypted(in:)`).
    fileprivate func closed(in folder: String) -> CryptomatorOverlayProvider {
        let folder = CryptomatorVaultProvider.normalized(folder)
        let places = places
        let open = places.filter { !$0.key.isInFolder(folder) }
        return open.count == places.count ? self : CryptomatorOverlayProvider(inner: inner, vaults: open, report: report)
    }

    /// Where a path leads: a vault and the path inside it, or the account.
    enum Target {
        case account(String)
        case vault(CryptomatorVaultProvider, root: String, path: String)
    }

    /// `includingRoot`: whether the vault folder itself counts as inside
    /// the vault — it does when listing it, not when acting on it.
    func target(of path: String, includingRoot: Bool) -> Target {
        let path = CryptomatorVaultProvider.normalized(path)
        var best: (root: String, vault: CryptomatorVaultProvider)?
        for (root, vault) in places {
            let inside = path.hasPrefix(root == "/" ? "/" : root + "/") || (includingRoot && path == root)
            guard inside else { continue }
            if best == nil || root.count > best!.root.count { best = (root, vault) }
        }
        guard let best else { return .account(path) }
        let rest = path == best.root ? "" : String(path.dropFirst(best.root.count))
        return .vault(best.vault, root: best.root, path: rest.isEmpty ? "/" : rest)
    }

    /// A vault's item, renamed into the account's path space.
    static func outer(_ item: CloudFileItem, root: String) -> CloudFileItem {
        // The vault's paths start at its root, "/".
        let inside = item.path.hasPrefix("/") ? String(item.path.dropFirst()) : item.path
        let path = inside.isEmpty ? root : CryptomatorVaultProvider.join(root, inside)
        return CloudFileItem(
            id: path, name: item.name, path: path, isDirectory: item.isDirectory,
            size: item.size, modificationDate: item.modificationDate, checksum: item.checksum,
            downloadStatus: item.downloadStatus, symbolIconOverride: item.symbolIconOverride,
            role: item.role, kindOverride: item.kindOverride
        )
    }

    private static let notInVault = CloudProviderError.commandFailed(
        L10n.text("Files inside a Cryptomator vault can't be shared.")
    )

    // MARK: - Account

    public var providerType: CloudProviderType { inner.providerType }
    public func authenticate() async throws { try await inner.authenticate() }
    public func disconnect() async throws { try await inner.disconnect() }
    public var isAuthenticated: Bool { get async { await inner.isAuthenticated } }
    public var maxUploadFileSize: Int64? { get async { await inner.maxUploadFileSize } }
    public var canCopyDirectoriesServerSide: Bool { get async { await inner.canCopyDirectoriesServerSide } }
    public func storageQuota() async throws -> CloudStorageQuota? { try await inner.storageQuota() }
    public var shareLinkCapabilities: ShareLinkCapabilities { inner.shareLinkCapabilities }
    public var nativeTagSupport: NativeTagSupport { inner.nativeTagSupport }

    // MARK: - Reading

    public func listDirectory(at path: String) async throws -> [CloudFileItem] {
        switch target(of: path, includingRoot: true) {
        case .account(let path):
            return try await inner.listDirectory(at: path)
        case .vault(let vault, let root, let path):
            return try await vault.listDirectory(at: path).map { Self.outer($0, root: root) }
        }
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        switch target(of: remotePath, includingRoot: false) {
        case .account(let path): try await inner.downloadFile(remotePath: path, to: localURL, onBytes: onBytes)
        case .vault(let vault, _, let path): try await vault.downloadFile(remotePath: path, to: localURL, onBytes: onBytes)
        }
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        switch target(of: path, includingRoot: false) {
        case .account(let path): return try await inner.getFileMetadata(at: path)
        case .vault(let vault, let root, let path): return Self.outer(try await vault.getFileMetadata(at: path), root: root)
        }
    }

    public func folderSize(at path: String) async throws -> Int64 {
        switch target(of: path, includingRoot: false) {
        case .account(let path): return try await inner.folderSize(at: path)
        case .vault(let vault, _, let path): return try await vault.folderSize(at: path)
        }
    }

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem]? {
        guard let path else { return try await inner.searchFiles(query: query, path: nil) }
        switch target(of: path, includingRoot: true) {
        case .account(let path): return try await inner.searchFiles(query: query, path: path)
        // The service only knows the encrypted names.
        case .vault: return nil
        }
    }

    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        switch target(of: item.path, includingRoot: false) {
        case .account: return try await inner.thumbnail(for: item, maxPixelSize: maxPixelSize)
        case .vault: return nil
        }
    }

    public func nativeTags(inFolder path: String) async throws -> [String: [FileTag]] {
        switch target(of: path, includingRoot: true) {
        case .account(let path): return try await inner.nativeTags(inFolder: path)
        case .vault: return [:]
        }
    }

    // MARK: - Writing

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        switch target(of: remotePath, includingRoot: false) {
        case .account(let path): try await inner.uploadFile(from: localURL, to: path, onBytes: onBytes)
        case .vault(let vault, _, let path): try await vault.uploadFile(from: localURL, to: path, onBytes: onBytes)
        }
    }

    public func deleteItem(at path: String) async throws {
        try await remove(path)
        if let report { await report.engine.vaultFolderDeleted(accountId: report.accountId, path: path) }
    }

    private func remove(_ path: String) async throws {
        switch target(of: path, includingRoot: false) {
        case .account(let path): try await inner.deleteItem(at: path)
        case .vault(let vault, _, let path): try await vault.deleteItem(at: path)
        }
    }

    private func reportMove(from path: String, to newPath: String) async {
        guard let report else { return }
        await report.engine.folderMoved(accountId: report.accountId, from: path, toAccount: report.accountId, to: newPath)
    }

    public func createDirectory(at path: String) async throws {
        switch target(of: path, includingRoot: false) {
        case .account(let path): try await inner.createDirectory(at: path)
        case .vault(let vault, _, let path): try await vault.createDirectory(at: path)
        }
    }

    public func renameItem(at path: String, to newName: String) async throws {
        switch target(of: path, includingRoot: false) {
        case .account(let path): try await inner.renameItem(at: path, to: newName)
        case .vault(let vault, _, let path): try await vault.renameItem(at: path, to: newName)
        }
        await reportMove(from: path, to: CryptomatorVaultProvider.join(CryptomatorVaultProvider.parent(of: path), newName))
    }

    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        switch target(of: remotePath, includingRoot: false) {
        case .account(let path): try await inner.setModificationDate(at: path, to: date)
        case .vault(let vault, _, let path): try await vault.setModificationDate(at: path, to: date)
        }
    }

    public func setNativeTags(_ tags: [FileTag], at path: String) async throws {
        switch target(of: path, includingRoot: false) {
        case .account(let path): try await inner.setNativeTags(tags, at: path)
        case .vault: throw CloudProviderError.notImplemented
        }
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let source = target(of: path, includingRoot: false)
        let destination = target(of: newPath, includingRoot: false)
        switch (source, destination) {
        case (.account(let from), .account(let to)):
            try await inner.moveItem(at: from, toPath: to)
        case (.vault(let a, let rootA, let from), .vault(_, let rootB, let to)) where rootA == rootB:
            try await a.moveItem(at: from, toPath: to)
        default:
            // Into, out of or between vaults the bytes change, so the item
            // is copied across and only then removed where it was.
            try await copyAcross(source, to: destination)
            try await remove(path)
        }
        await reportMove(from: path, to: newPath)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        let source = target(of: path, includingRoot: false)
        let destination = target(of: newPath, includingRoot: false)
        if case .account(let from) = source, case .account(let to) = destination {
            try await inner.copyItem(at: from, toPath: to)
        } else {
            try await copyAcross(source, to: destination)
        }
    }

    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard case .account(let path) = target(of: path, includingRoot: false) else { throw Self.notInVault }
        return try await inner.createShareLink(at: path, options: options)
    }

    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        guard case .account(let path) = target(of: path, includingRoot: false) else { return nil }
        return try await inner.existingShareLink(at: path)
    }

    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard case .account(let path) = target(of: path, includingRoot: false) else { throw Self.notInVault }
        return try await inner.updateShareLink(at: path, options: options)
    }

    public func removeShareLink(at path: String) async throws {
        guard case .account(let path) = target(of: path, includingRoot: false) else { throw Self.notInVault }
        try await inner.removeShareLink(at: path)
    }

    // MARK: - Copying across a vault's edge

    private func provider(of target: Target) -> (any CloudProvider, String) {
        switch target {
        case .account(let path): return (inner, path)
        case .vault(let vault, _, let path): return (vault, path)
        }
    }

    /// Copies an item, folders with everything in them, by downloading and
    /// uploading it: the only way into or out of a vault.
    private func copyAcross(_ source: Target, to destination: Target) async throws {
        let (from, fromPath) = provider(of: source)
        let (to, toPath) = provider(of: destination)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFluss-Cryptomator", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let item = try await from.getFileMetadata(at: fromPath)
        try await Self.copyTree(item, at: fromPath, from: from, to: toPath, on: to, scratch: scratch)
    }

    private static func copyTree(
        _ item: CloudFileItem, at path: String, from source: any CloudProvider,
        to destinationPath: String, on destination: any CloudProvider, scratch: URL
    ) async throws {
        try Task.checkCancellation()
        if item.isDirectory {
            try await destination.createDirectory(at: destinationPath)
            for child in try await source.listDirectory(at: path) {
                try await copyTree(
                    child, at: child.path, from: source,
                    to: CryptomatorVaultProvider.join(destinationPath, child.name), on: destination, scratch: scratch
                )
            }
        } else {
            let local = scratch.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: local) }
            try await source.downloadFile(remotePath: path, to: local)
            try await destination.uploadFile(from: local, to: destinationPath)
        }
    }
}

extension CloudProvider {
    /// The account for a transfer that moves or copies `folder` as a whole.
    ///
    /// Vaults that are this folder, or lie in it, show their encrypted files
    /// even while they are unlocked: a vault that is moved or copied stays
    /// one. Read through, it would arrive as an ordinary folder with
    /// everything in it decrypted, and a move would then delete the only
    /// encrypted copy. A folder inside an unlocked vault is not affected:
    /// taking files out of a vault decrypts them.
    public func keepingVaultsEncrypted(in folder: String) -> any CloudProvider {
        (self as? CryptomatorOverlayProvider)?.closed(in: folder) ?? self
    }
}
