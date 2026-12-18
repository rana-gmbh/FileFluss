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
/// Reading only, for now: whatever would change the vault throws
/// `CryptomatorVaultError.readOnly`.
public final class CryptomatorVaultProvider: CloudProvider, @unchecked Sendable {
    public let inner: any CloudProvider
    /// The vault's folder on the account: where `vault.cryptomator` is.
    public let vaultPath: String

    let config: CryptomatorVaultConfig
    let cryptor: CryptomatorCryptor

    /// Folder ids learned so far, by cleartext path. A vault's folder ids
    /// never change while the folder exists, so they're kept until lock.
    private let dirIds = OSAllocatedUnfairLock<[String: String]>(initialState: ["/": ""])
    private let log = Logger(subsystem: "com.rana.FileFluss", category: "cryptomator")

    init(inner: any CloudProvider, vaultPath: String, config: CryptomatorVaultConfig, cryptor: CryptomatorCryptor) {
        self.inner = inner
        self.vaultPath = Self.normalized(vaultPath)
        self.config = config
        self.cryptor = cryptor
    }

    // MARK: - Unlocking

    /// Whether a folder listing looks like a vault's root.
    public static func looksLikeVault(_ items: [CloudFileItem]) -> Bool {
        let names = Set(items.filter { !$0.isDirectory }.map(\.name))
        return names.contains(CryptomatorVaultConfig.fileName)
            && items.contains { $0.isDirectory && $0.name == "d" }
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

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public func deleteItem(at path: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public func createDirectory(at path: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public func renameItem(at path: String, to newName: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        throw CryptomatorVaultError.readOnly
    }

    public var canCopyDirectoriesServerSide: Bool {
        get async { false }
    }

    // MARK: - Mapping cleartext to ciphertext

    struct CiphertextNode: Equatable {
        /// The `.c9r` file or folder, or the `.c9s` folder of a long name.
        let path: String
        let isShortened: Bool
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
            return CiphertextNode(path: Self.join(folder, CryptomatorCryptor.shortenedName(forLongName: fullName)), isShortened: true)
        }
        return CiphertextNode(path: Self.join(folder, fullName), isShortened: false)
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
