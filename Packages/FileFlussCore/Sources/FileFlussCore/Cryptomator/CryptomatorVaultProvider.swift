import Foundation
import os

/// A Cryptomator vault on any cloud account, shown decrypted.
///
/// It wraps the account's own provider: every path it is given is a
/// cleartext path inside the vault (`/` is the vault's root), and it turns
/// that into the encrypted path below `vaultPath` on the account, asks the
/// account's provider, and decrypts what comes back. Because it is itself a
/// `CloudProvider`, everything that works with a cloud account — panels,
/// transfers, sync — works with an unlocked vault.
///
/// Writing works the same way: what is uploaded is encrypted first, and new
/// folders, renames, moves and deletions keep the vault's structure as
/// Cryptomator writes it, so the vault opens in Cryptomator on any device.
public final class CryptomatorVaultProvider: CloudProvider, @unchecked Sendable {
    public let inner: any CloudProvider
    /// The vault's folder on the account: where `vault.cryptomator` is.
    public let vaultPath: String

    let config: CryptomatorVaultConfig
    let cryptor: CryptomatorCryptor

    /// Folder ids learned so far, by cleartext path. A vault's folder ids
    /// never change while the folder exists, so they're kept until lock.
    private let dirIds = OSAllocatedUnfairLock<[String: String]>(initialState: ["/": ""])
    /// Folders below `d/` known to exist, so each is created at most once.
    private let knownFolders = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private let place: Place
    private let log = Logger(subsystem: "com.rana.FileFluss", category: "cryptomator")

    init(inner: any CloudProvider, vaultPath: String, config: CryptomatorVaultConfig, cryptor: CryptomatorCryptor, place: Place = Place()) {
        self.place = place
        self.inner = inner
        self.vaultPath = Self.normalized(vaultPath)
        self.config = config
        self.cryptor = cryptor
    }

    /// The same unlocked vault, reached through another provider for its
    /// account: after the account signed in again.
    func rebased(onto inner: any CloudProvider) -> CryptomatorVaultProvider {
        CryptomatorVaultProvider(inner: inner, vaultPath: vaultPath, config: config, cryptor: cryptor, place: place)
    }

    // MARK: - When the folder goes somewhere else

    /// Whether the vault is still in `vaultPath`. Shared by all objects for
    /// the vault in this place, however old the sign-in they use.
    final class Place: Sendable {
        enum State {
            case here
            case moved(to: CryptomatorVaultProvider)
            /// Deleted, or moved to another account.
            case gone
        }
        let state = OSAllocatedUnfairLock<State>(initialState: .here)
    }

    /// The vault's folder was renamed or moved: the same unlocked vault in
    /// its new place. This object writes nothing any more. A transfer may
    /// still be using it, and some services would create the old folder
    /// again and leave the files in there. On another account the new place
    /// is none that a path of this one could lead to.
    func relocated(to vaultPath: String, inner: any CloudProvider, onSameAccount: Bool) -> CryptomatorVaultProvider {
        let moved = CryptomatorVaultProvider(inner: inner, vaultPath: vaultPath, config: config, cryptor: cryptor)
        place.state.withLock { $0 = onSameAccount ? .moved(to: moved) : .gone }
        return moved
    }

    /// The vault's folder was deleted: nothing is written into it any more.
    func close() { place.state.withLock { $0 = .gone } }

    /// The vault in the place it went to from here.
    var successor: CryptomatorVaultProvider? {
        if case .moved(let vault) = place.state.withLock({ $0 }) { vault } else { nil }
    }

    var isInPlace: Bool {
        if case .here = place.state.withLock({ $0 }) { true } else { false }
    }

    private func checkInPlace() throws {
        guard isInPlace else { throw CryptomatorVaultError.vaultGone }
    }

    // MARK: - Unlocking

    /// Whether a folder listing looks like a vault's root.
    public static func looksLikeVault(_ items: [CloudFileItem]) -> Bool {
        let names = Set(items.filter { !$0.isDirectory }.map(\.name))
        return names.contains(CryptomatorVaultConfig.fileName)
            && items.contains { $0.isDirectory && $0.name == "d" }
    }

    /// The vaults in a folder on this Mac: "" for the folder itself,
    /// "/Sub/Vault" for one in it. Walks the disk.
    public static func vaultFolders(in folder: URL) -> [String] {
        let config = "/" + CryptomatorVaultConfig.fileName
        var vaults: [String] = []
        for case let path as String in FileManager.default.enumerator(atPath: folder.path) ?? .init() where ("/" + path).hasSuffix(config) {
            let vault = String(("/" + path).dropLast(config.count))
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path + vault + "/d", isDirectory: &isDirectory), isDirectory.boolValue {
                vaults.append(vault)
            }
        }
        return vaults
    }

    /// Reads the vault's configuration and masterkey file from the account
    /// and unlocks it with `passphrase`. scrypt is slow on purpose, so this
    /// takes a moment; it never runs on the caller's actor.
    public static func unlock(inner: any CloudProvider, vaultPath: String, passphrase: String) async throws -> CryptomatorVaultProvider {
        let root = normalized(vaultPath)
        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }

        let configURL = scratch.appendingPathComponent(CryptomatorVaultConfig.fileName)
        do {
            try await inner.downloadFile(remotePath: join(root, CryptomatorVaultConfig.fileName), to: configURL)
        } catch {
            throw CryptomatorVaultError.notAVault
        }
        guard let token = try? String(contentsOf: configURL, encoding: .utf8) else {
            throw CryptomatorVaultError.damagedConfiguration
        }
        let unverified = try CryptomatorVaultConfig.decode(token)
        let masterkeyName = try CryptomatorVaultConfig.masterkeyFileName(of: unverified)

        let masterkeyURL = scratch.appendingPathComponent("masterkey")
        do {
            try await inner.downloadFile(remotePath: join(root, masterkeyName), to: masterkeyURL)
        } catch {
            throw CryptomatorVaultError.damagedMasterkeyFile
        }
        let masterkeyFile = try CryptomatorMasterkeyFile.parse(try Data(contentsOf: masterkeyURL))

        let masterkey = try await Task.detached(priority: .userInitiated) {
            try masterkeyFile.unlock(passphrase: passphrase)
        }.value
        let config = try CryptomatorVaultConfig.verify(unverified, masterkey: masterkey)
        return CryptomatorVaultProvider(
            inner: inner,
            vaultPath: root,
            config: config,
            cryptor: CryptomatorCryptor(masterkey: masterkey, cipherCombo: config.cipherCombo)
        )
    }

    // MARK: - CloudProvider

    public var providerType: CloudProviderType { inner.providerType }

    public func authenticate() async throws {}

    /// Locking is up to whoever holds the provider: dropping it drops the keys.
    public func disconnect() async throws {
        dirIds.withLock { $0 = ["/": ""] }
        knownFolders.withLock { $0 = [] }
    }

    public var isAuthenticated: Bool {
        get async { await inner.isAuthenticated }
    }

    public func listDirectory(at path: String) async throws -> [CloudFileItem] {
        let folder = Self.normalized(path)
        let dirId = try await dirId(forFolder: folder)
        let contentPath = Self.join(vaultPath, try cryptor.directoryPath(forDirId: dirId))
        let entries = try await inner.listDirectory(at: contentPath)

        var items: [CloudFileItem] = []
        items.reserveCapacity(entries.count)
        for entry in entries {
            if let item = try await cleartextItem(for: entry, in: folder, dirId: dirId) {
                items.append(item)
            }
        }
        return items
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalized(remotePath)
        guard path != "/" else { throw CloudProviderError.notFound(path) }
        let node = try await ciphertextNode(for: path)
        let ciphertextPath = node.isShortened ? Self.join(node.path, "contents.c9r") : node.path

        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let ciphertextURL = scratch.appendingPathComponent("contents.c9r")
        try await inner.downloadFile(remotePath: ciphertextPath, to: ciphertextURL, onBytes: onBytes)

        let cryptor = self.cryptor
        let name = (path as NSString).lastPathComponent
        do {
            try await Task.detached(priority: .userInitiated) {
                try cryptor.decryptFile(from: ciphertextURL, to: localURL)
            }.value
        } catch is CryptomatorPrimitives.Failure {
            throw CryptomatorVaultError.damagedFile(name)
        }
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let path = Self.normalized(path)
        if path == "/" {
            return CloudFileItem(id: "/", name: (vaultPath as NSString).lastPathComponent, path: "/",
                                 isDirectory: true, size: 0, modificationDate: .distantPast, checksum: nil)
        }
        let parent = Self.parent(of: path)
        let name = (path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
        guard let item = try await listDirectory(at: parent).first(where: { $0.name.precomposedStringWithCanonicalMapping == name }) else {
            throw CloudProviderError.notFound(path)
        }
        return item
    }

    public func folderSize(at path: String) async throws -> Int64 {
        var total: Int64 = 0
        var pending = [Self.normalized(path)]
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            for item in try await listDirectory(at: folder) {
                if item.isDirectory { pending.append(item.path) } else { total += item.size }
            }
        }
        return total
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        try await inner.storageQuota()
    }

    /// The account's limit applies to what is sent, the encrypted file, which
    /// is a little larger than the original.
    public var maxUploadFileSize: Int64? {
        get async {
            guard let limit = await inner.maxUploadFileSize else { return nil }
            let payload = limit - Int64(cryptor.headerSize)
            guard payload > 0 else { return 0 }
            let chunk = Int64(cryptor.ciphertextChunkSize)
            let remainder = payload % chunk
            return (payload / chunk) * Int64(CryptomatorCryptor.cleartextChunkSize)
                + max(0, remainder - Int64(cryptor.chunkOverhead))
        }
    }

    public var canCopyDirectoriesServerSide: Bool {
        get async { false }
    }

    // MARK: - Writing

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    /// Encrypts the file into the scratch folder, then sends that. Progress
    /// is reported in the original's bytes, so a transfer's totals add up.
    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let path = Self.normalized(remotePath)
        guard path != "/" else { throw CloudProviderError.notFound(path) }
        try checkInPlace()
        let node = try await ciphertextNode(for: path)

        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let encryptedURL = scratch.appendingPathComponent("contents.c9r")
        let cryptor = self.cryptor
        try await Task.detached(priority: .userInitiated) {
            try cryptor.encryptFile(from: localURL, to: encryptedURL)
        }.value

        let target: String
        if node.isShortened {
            try await ensureFolder(node.path)
            try await uploadSmallFile(Array(node.fullName.utf8), to: Self.join(node.path, "name.c9s"))
            target = Self.join(node.path, "contents.c9r")
        } else {
            target = node.path
        }
        let cleartextSize = (try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let ciphertextSize = cryptor.ciphertextSize(cleartextSize: cleartextSize)
        try checkInPlace()
        try await inner.uploadFile(
            from: encryptedURL, to: target,
            onBytes: onBytes.map { ScaledProgress(forward: $0, from: ciphertextSize, to: cleartextSize).handler }
        )
        // Gone meanwhile: the file may not be in the vault, so it didn't arrive.
        try checkInPlace()
    }

    /// A new folder is three things: its own `d/` folder (with the backup
    /// of its id, `dirid.c9r`), and in its parent a node holding that id in
    /// `dir.c9r`. The `d/` folder comes first: on its own it's invisible and
    /// harmless, whereas a node pointing nowhere is a broken folder.
    public func createDirectory(at path: String) async throws {
        let path = Self.normalized(path)
        guard path != "/" else { return }
        try checkInPlace()
        let node = try await ciphertextNode(for: path)
        let dirId = UUID().uuidString.lowercased()

        let contentPath = Self.join(vaultPath, try cryptor.directoryPath(forDirId: dirId))
        try await ensureFolder(Self.parent(of: contentPath))
        try await inner.createDirectory(at: contentPath)
        try await uploadSmallFile(Array(dirId.utf8), to: Self.join(contentPath, "dirid.c9r"), encrypted: true)
        knownFolders.withLock { _ = $0.insert(contentPath) }

        try await inner.createDirectory(at: node.path)
        if node.isShortened {
            try await uploadSmallFile(Array(node.fullName.utf8), to: Self.join(node.path, "name.c9s"))
        }
        try await uploadSmallFile(Array(dirId.utf8), to: Self.join(node.path, "dir.c9r"))
        dirIds.withLock { $0[path] = dirId }
    }

    /// A folder takes everything below it along: each subfolder's own `d/`
    /// folder is removed too, or it would linger as encrypted clutter.
    public func deleteItem(at path: String) async throws {
        let path = Self.normalized(path)
        guard path != "/" else { throw CloudProviderError.commandFailed(L10n.text("The vault itself can't be deleted from inside it.")) }
        try checkInPlace()
        let item = try await getFileMetadata(at: path)
        let node = try await ciphertextNode(for: path)
        if item.isDirectory {
            let dirId = try await dirId(forFolder: path)
            try await deleteContentFolders(of: path, dirId: dirId)
        }
        try await inner.deleteItem(at: node.path)
        forgetDirIds(under: path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let path = Self.normalized(path)
        try await relocate(path, to: Self.join(Self.parent(of: path), newName))
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        let from = Self.normalized(path)
        let to = Self.normalized(newPath)
        guard to != from, !to.hasPrefix(from + "/") else {
            throw CloudProviderError.commandFailed(L10n.text("A folder can't be moved into itself."))
        }
        try await relocate(from, to: to)
    }

    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        let node = try await ciphertextNode(for: Self.normalized(remotePath))
        try await inner.setModificationDate(at: node.isShortened ? Self.join(node.path, "contents.c9r") : node.path, to: date)
    }

    /// Renames and moves. An item's encrypted name depends on its name and
    /// on the folder it's in, so either changes its node. A file's contents
    /// don't depend on either, and neither does what's inside a folder.
    private func relocate(_ from: String, to: String) async throws {
        guard from != "/", to != "/" else { throw CloudProviderError.notFound(from) }
        try checkInPlace()
        let item = try await getFileMetadata(at: from)
        let oldNode = try await ciphertextNode(for: from)
        let newNode = try await ciphertextNode(for: to)
        guard oldNode != newNode else { return }

        var done = false
        if !oldNode.isShortened, !newNode.isShortened {
            let newName = (newNode.path as NSString).lastPathComponent
            if Self.parent(of: oldNode.path) == Self.parent(of: newNode.path) {
                try await inner.renameItem(at: oldNode.path, to: newName)
                done = true
            } else {
                do {
                    try await inner.moveItem(at: oldNode.path, toPath: newNode.path)
                    done = true
                } catch CloudProviderError.notImplemented {
                    done = false
                }
            }
        }

        if !done {
            if item.isDirectory {
                let dirId = try await dirId(forFolder: from)
                try await inner.createDirectory(at: newNode.path)
                if newNode.isShortened {
                    try await uploadSmallFile(Array(newNode.fullName.utf8), to: Self.join(newNode.path, "name.c9s"))
                }
                try await uploadSmallFile(Array(dirId.utf8), to: Self.join(newNode.path, "dir.c9r"))
            } else {
                try await copyCiphertext(from: oldNode, to: newNode)
            }
            try await inner.deleteItem(at: oldNode.path)
        }

        if item.isDirectory {
            dirIds.withLock { ids in
                for (key, value) in ids where key == from || key.hasPrefix(from + "/") {
                    ids.removeValue(forKey: key)
                    ids[to + key.dropFirst(from.count)] = value
                }
            }
        }
    }

    /// Copies a file's encrypted contents to another node, unchanged.
    private func copyCiphertext(from oldNode: CiphertextNode, to newNode: CiphertextNode) async throws {
        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("contents.c9r")
        try await inner.downloadFile(remotePath: oldNode.isShortened ? Self.join(oldNode.path, "contents.c9r") : oldNode.path, to: url)
        if newNode.isShortened {
            try await inner.createDirectory(at: newNode.path)
            try await uploadSmallFile(Array(newNode.fullName.utf8), to: Self.join(newNode.path, "name.c9s"))
            try await inner.uploadFile(from: url, to: Self.join(newNode.path, "contents.c9r"))
        } else {
            try await inner.uploadFile(from: url, to: newNode.path)
        }
    }

    private func deleteContentFolders(of path: String, dirId: String) async throws {
        for child in try await listDirectory(at: path) where child.isDirectory {
            try Task.checkCancellation()
            let childId = try await self.dirId(forFolder: child.path)
            try await deleteContentFolders(of: child.path, dirId: childId)
        }
        let contentPath = Self.join(vaultPath, try cryptor.directoryPath(forDirId: dirId))
        try await inner.deleteItem(at: contentPath)
        knownFolders.withLock { _ = $0.remove(contentPath) }
    }

    private func forgetDirIds(under path: String) {
        dirIds.withLock { ids in
            for key in ids.keys where key == path || key.hasPrefix(path + "/") {
                ids.removeValue(forKey: key)
            }
        }
    }

    /// Creates a folder unless it's there already. Services differ on
    /// whether creating an existing folder is an error, so an error is only
    /// believed after a look.
    private func ensureFolder(_ path: String) async throws {
        if knownFolders.withLock({ $0.contains(path) }) { return }
        try checkInPlace()
        do {
            try await inner.createDirectory(at: path)
        } catch {
            let name = (path as NSString).lastPathComponent
            let siblings = try await inner.listDirectory(at: Self.parent(of: path))
            guard siblings.contains(where: { $0.isDirectory && $0.name == name }) else { throw error }
        }
        knownFolders.withLock { _ = $0.insert(path) }
    }

    private func uploadSmallFile(_ bytes: [UInt8], to remotePath: String, encrypted: Bool = false) async throws {
        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let clear = scratch.appendingPathComponent("clear")
        try Data(bytes).write(to: clear)
        var upload = clear
        if encrypted {
            upload = scratch.appendingPathComponent("encrypted")
            try cryptor.encryptFile(from: clear, to: upload)
        }
        try checkInPlace()
        try await inner.uploadFile(from: upload, to: remotePath)
    }

    // MARK: - Mapping cleartext to ciphertext

    struct CiphertextNode: Equatable {
        /// The `.c9r` file or folder, or the `.c9s` folder of a long name.
        let path: String
        let isShortened: Bool
        /// The full encrypted name with `.c9r`, which a `.c9s` folder keeps
        /// in its `name.c9s`.
        let fullName: String
    }

    /// Where an item with this cleartext path is stored.
    func ciphertextNode(for path: String) async throws -> CiphertextNode {
        let parentDirId = try await dirId(forFolder: Self.parent(of: path))
        return try ciphertextNode(name: (path as NSString).lastPathComponent, parentDirId: parentDirId)
    }

    func ciphertextNode(name: String, parentDirId: String) throws -> CiphertextNode {
        let folder = Self.join(vaultPath, try cryptor.directoryPath(forDirId: parentDirId))
        let fullName = try cryptor.encryptName(name, parentDirId: parentDirId) + ".c9r"
        if fullName.count > config.shorteningThreshold {
            return CiphertextNode(path: Self.join(folder, CryptomatorCryptor.shortenedName(forLongName: fullName)), isShortened: true, fullName: fullName)
        }
        return CiphertextNode(path: Self.join(folder, fullName), isShortened: false, fullName: fullName)
    }

    /// A folder's id, read from its `dir.c9r` the first time it's needed.
    func dirId(forFolder path: String) async throws -> String {
        let path = Self.normalized(path)
        if let known = dirIds.withLock({ $0[path] }) { return known }
        let parentDirId = try await dirId(forFolder: Self.parent(of: path))
        let node = try ciphertextNode(name: (path as NSString).lastPathComponent, parentDirId: parentDirId)
        let id = try await readSmallFile(at: Self.join(node.path, "dir.c9r"), missing: CloudProviderError.notFound(path))
        guard let dirId = String(bytes: id, encoding: .utf8), !dirId.isEmpty, dirId.utf8.count <= 64 else {
            throw CryptomatorVaultError.damagedFile((path as NSString).lastPathComponent)
        }
        dirIds.withLock { $0[path] = dirId }
        return dirId
    }

    /// The cleartext item for one entry of an encrypted folder, or nil for
    /// what isn't a vault item (Cryptomator's own `dirid.c9r`, files a sync
    /// client left behind, symlinks).
    private func cleartextItem(for entry: CloudFileItem, in folder: String, dirId: String) async throws -> CloudFileItem? {
        let name = entry.name
        if name == "dirid.c9r" { return nil }

        var encryptedName: String
        var isDirectory = entry.isDirectory
        var ciphertextSize = entry.size
        if name.hasSuffix(".c9r") {
            encryptedName = String(name.dropLast(4))
        } else if name.hasSuffix(".c9s"), entry.isDirectory {
            guard let long = try await resolveShortened(entry) else { return nil }
            encryptedName = long.encryptedName
            isDirectory = long.isDirectory
            ciphertextSize = long.ciphertextSize
        } else {
            return nil
        }

        let cleartextName: String
        do {
            cleartextName = try cryptor.decryptName(encryptedName, parentDirId: dirId)
        } catch {
            log.error("Skipping an entry whose name doesn't decrypt in this folder")
            return nil
        }
        let path = Self.join(folder, cleartextName)
        let size: Int64 = isDirectory ? 0 : max(0, cryptor.cleartextSize(ciphertextSize: ciphertextSize) ?? 0)
        return CloudFileItem(
            id: path,
            name: cleartextName,
            path: path,
            isDirectory: isDirectory,
            size: size,
            modificationDate: entry.modificationDate,
            checksum: nil
        )
    }

    private struct ShortenedEntry {
        let encryptedName: String
        let isDirectory: Bool
        let ciphertextSize: Int64
    }

    /// A `.c9s` folder holds the full encrypted name in `name.c9s` and the
    /// item itself as `contents.c9r` (a file) or `dir.c9r` (a folder).
    private func resolveShortened(_ entry: CloudFileItem) async throws -> ShortenedEntry? {
        let children = try await inner.listDirectory(at: entry.path)
        let isDirectory: Bool
        var size: Int64 = 0
        if let contents = children.first(where: { $0.name == "contents.c9r" && !$0.isDirectory }) {
            isDirectory = false
            size = contents.size
        } else if children.contains(where: { $0.name == "dir.c9r" }) {
            isDirectory = true
        } else {
            return nil
        }
        let nameBytes = try await readSmallFile(at: Self.join(entry.path, "name.c9s"), missing: CryptomatorVaultError.damagedFile(entry.name))
        guard let longName = String(bytes: nameBytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              longName.hasSuffix(".c9r"),
              CryptomatorCryptor.shortenedName(forLongName: longName) == entry.name else {
            return nil
        }
        return ShortenedEntry(encryptedName: String(longName.dropLast(4)), isDirectory: isDirectory, ciphertextSize: size)
    }

    private func readSmallFile(at remotePath: String, missing: any Error) async throws -> [UInt8] {
        let scratch = try Self.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let url = scratch.appendingPathComponent("small")
        do {
            try await inner.downloadFile(remotePath: remotePath, to: url)
        } catch CloudProviderError.notFound {
            throw missing
        }
        let data = try Data(contentsOf: url)
        return Array(data)
    }

    // MARK: - Paths

    static func normalized(_ path: String) -> String {
        var p = path.isEmpty ? "/" : path
        if !p.hasPrefix("/") { p = "/" + p }
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func join(_ base: String, _ component: String) -> String {
        if component.isEmpty { return base.hasSuffix("/") ? base : base + "/" }
        return base == "/" ? "/" + component : base + "/" + component
    }

    static func parent(of path: String) -> String {
        let parent = (normalized(path) as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private static func makeScratchFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFluss-Cryptomator", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Turns progress in encrypted bytes into progress in the original's bytes.
private final class ScaledProgress: @unchecked Sendable {
    private let forward: ByteProgressHandler
    private let from: Int64
    private let to: Int64
    private let lock = NSLock()
    private var sent: Int64 = 0
    private var reported: Int64 = 0

    init(forward: @escaping ByteProgressHandler, from: Int64, to: Int64) {
        self.forward = forward
        self.from = max(1, from)
        self.to = to
    }

    var handler: ByteProgressHandler {
        { [self] delta in
            let step: Int64 = lock.withLock {
                sent += delta
                let target = min(to, sent * to / from)
                let step = target - reported
                reported = target
                return step
            }
            if step > 0 { forward(step) }
        }
    }
}
