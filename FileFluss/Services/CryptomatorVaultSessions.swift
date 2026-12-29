import Foundation
import FileFlussCore

/// How the folder of a Cryptomator vault is drawn in a list.
enum VaultFolderState {
    case locked, unlocked
}

/// The Cryptomator vaults FileFluss knows, and which of them are unlocked.
///
/// A vault opened once stays in the list, also after a restart, so the
/// sidebar can offer it again. Unlocking hands the keys to `SyncEngine`,
/// whose provider for the account then shows the vault folder's cleartext
/// (see `CryptomatorOverlayProvider`); the keys live in memory only. A
/// password is kept in the Keychain only when the user asks for it.
///
/// A vault stays known when its folder, or one around it, is renamed or
/// moved in FileFluss. One that is deleted goes off the list, but not at
/// once for good: most services keep deleted folders in a trash of their
/// own, and a restored vault should open as before.
@MainActor
@Observable
final class CryptomatorVaultSessions: CryptomatorVaultList {
    struct KnownVault: Codable, Identifiable, Hashable, Sendable {
        let id: UUID
        var accountId: UUID
        /// The vault's folder on the account.
        var path: String
        /// Whether its password is in the Keychain. Kept here so the
        /// Keychain is only asked when there is something to get.
        var passwordStored = false
        /// When its folder was deleted in FileFluss. Opened again, because
        /// the service still had it, it is a vault like the others.
        var deletedOn: Date?

        var name: String {
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? path : name
        }

        var keychainKey: String { "cryptomator-vault-\(id.uuidString)" }
    }

    private static let defaultsKey = "cryptomatorVaults"

    /// How long a deleted vault and its password can come back.
    static let deletedVaultsAreKeptFor: TimeInterval = 90 * 24 * 60 * 60

    private(set) var known: [KnownVault] = []
    private(set) var unlocked: Set<UUID> = []

    /// The vaults to show in the sidebar: all but the deleted ones.
    var listed: [KnownVault] { known.filter { $0.deletedOn == nil } }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, now: Date = Date()) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([KnownVault].self, from: data) {
            known = saved
        }
        CryptomatorVaultRegistry.update(self, paths: paths)
        let expired = known.filter { vault in
            vault.deletedOn.map { now.timeIntervalSince($0) > Self.deletedVaultsAreKeptFor } ?? false
        }
        if !expired.isEmpty { drop(expired) }
    }

    // MARK: - Looking up

    func vault(accountId: UUID, path: String) -> KnownVault? {
        let path = Self.normalized(path)
        return known.first { $0.accountId == accountId && $0.path == path }
    }

    func isUnlocked(_ vault: KnownVault) -> Bool { unlocked.contains(vault.id) }

    /// The account's folders to draw as vaults, by path: those FileFluss
    /// knows, and those `recognized` in a listing but never unlocked here.
    func folderStates(accountId: UUID, recognized: Set<String>) -> [String: VaultFolderState] {
        var states = Dictionary(recognized.map { ($0, VaultFolderState.locked) }, uniquingKeysWith: { first, _ in first })
        for vault in listed where vault.accountId == accountId {
            states[vault.path] = isUnlocked(vault) ? .unlocked : .locked
        }
        return states
    }

    func hasStoredPassword(_ vault: KnownVault) -> Bool {
        known.first { $0.id == vault.id }?.passwordStored ?? false
    }

    // MARK: - Unlocking and locking

    /// Unlocks the vault in `path`, remembering it, and its password when
    /// `rememberPassword` is set.
    @discardableResult
    func unlock(accountId: UUID, path: String, passphrase: String, rememberPassword: Bool) async throws -> KnownVault {
        let path = Self.normalized(path)
        try await SyncEngine.shared.unlockVault(accountId: accountId, vaultPath: path, passphrase: passphrase)
        return opened(accountId: accountId, path: path, passphrase: passphrase, rememberPassword: rememberPassword)
    }

    /// Creates a vault named `name` in `parentPath` and keeps it unlocked.
    @discardableResult
    func create(accountId: UUID, parentPath: String, name: String, passphrase: String, rememberPassword: Bool) async throws -> KnownVault {
        let parent = Self.normalized(parentPath)
        let path = parent == "/" ? "/" + name : parent + "/" + name
        try await SyncEngine.shared.createVault(accountId: accountId, vaultPath: path, passphrase: passphrase)
        // A deleted vault that was here is another one, with another password.
        if let previous = vault(accountId: accountId, path: path) { drop([previous]) }
        SupportLogger.shared.log("Cryptomator vault created on an account", category: "cryptomator")
        return opened(accountId: accountId, path: path, passphrase: passphrase, rememberPassword: rememberPassword)
    }

    /// Unlocks the vault with the password kept in the Keychain. False when
    /// there is none, or it no longer fits (then it is forgotten).
    func unlockWithStoredPassword(accountId: UUID, path: String) async -> Bool {
        guard let vault = vault(accountId: accountId, path: path) else { return false }
        if isUnlocked(vault) { return true }
        guard vault.passwordStored else { return false }
        guard let data = KeychainService.load(key: vault.keychainKey),
              let passphrase = String(data: data, encoding: .utf8) else {
            setPasswordStored(false, for: vault)
            return false
        }
        do {
            try await SyncEngine.shared.unlockVault(accountId: accountId, vaultPath: vault.path, passphrase: passphrase)
            unlocked.insert(vault.id)
            markPresent(vault)
            return true
        } catch CryptomatorVaultError.wrongPassphrase {
            // Changed in Cryptomator since: ask again.
            forgetPassword(vault)
            return false
        } catch {
            SupportLogger.shared.log("Unlocking a Cryptomator vault failed: \(error.localizedDescription)", category: "cryptomator", level: .notice)
            return false
        }
    }

    func lock(_ vault: KnownVault) async {
        await SyncEngine.shared.lockVault(accountId: vault.accountId, vaultPath: vault.path)
        unlocked.remove(vault.id)
    }

    /// Locks the vault, forgets its password and takes it off the list.
    /// The vault itself stays where it is.
    func forget(_ vault: KnownVault) async {
        await lock(vault)
        drop([vault])
    }

    private func drop(_ vaults: [KnownVault]) {
        for vault in vaults {
            if vault.passwordStored { try? KeychainService.delete(key: vault.keychainKey) }
            unlocked.remove(vault.id)
        }
        let ids = Set(vaults.map(\.id))
        known.removeAll { ids.contains($0.id) }
        save()
    }

    private func markPresent(_ vault: KnownVault) {
        guard let index = known.firstIndex(where: { $0.id == vault.id }), known[index].deletedOn != nil else { return }
        known[index].deletedOn = nil
        save()
    }

    func forgetPassword(_ vault: KnownVault) {
        try? KeychainService.delete(key: vault.keychainKey)
        setPasswordStored(false, for: vault)
    }

    private func setPasswordStored(_ stored: Bool, for vault: KnownVault) {
        guard let index = known.firstIndex(where: { $0.id == vault.id }), known[index].passwordStored != stored else { return }
        known[index].passwordStored = stored
        save()
    }

    // MARK: - Private

    private func opened(accountId: UUID, path: String, passphrase: String, rememberPassword: Bool) -> KnownVault {
        var vault: KnownVault
        if let existing = self.vault(accountId: accountId, path: path) {
            markPresent(existing)
            vault = existing
            vault.deletedOn = nil
        } else {
            vault = KnownVault(id: UUID(), accountId: accountId, path: path)
            known.append(vault)
            save()
        }
        unlocked.insert(vault.id)
        if rememberPassword {
            do {
                try KeychainService.save(key: vault.keychainKey, data: Data(passphrase.utf8))
                setPasswordStored(true, for: vault)
                vault.passwordStored = true
            } catch {
                SupportLogger.shared.log("Keeping a vault password in the Keychain failed: \(error.localizedDescription)", category: "cryptomator", level: .notice)
            }
        }
        return vault
    }

    /// An account is removed: its vaults go off the list, and their
    /// passwords out of the Keychain. `SyncEngine` drops the keys.
    func forgetVaults(ofAccount accountId: UUID) {
        drop(known.filter { $0.accountId == accountId })
    }

    // MARK: - Following the folders

    func vaultFolderMoved(accountId: UUID, from: String, to: String) {
        follow(accountId: accountId, from: from, toAccount: accountId, to: to) { _ in true }
    }

    func vaultFolderCopied(accountId: UUID, from: String, toAccount: UUID, to: String) {
        // An open vault was read through: what arrived is an ordinary folder.
        follow(accountId: accountId, from: from, toAccount: toAccount, to: to) { !self.isUnlocked($0) }
    }

    private func follow(accountId: UUID, from: String, toAccount: UUID, to: String, where isStillAVault: (KnownVault) -> Bool) {
        var arrived: [KnownVault] = []
        for index in known.indices where known[index].accountId == accountId && known[index].deletedOn == nil {
            guard let path = known[index].path.cloudPath(movedFrom: from, to: to), isStillAVault(known[index]) else { continue }
            known[index].accountId = toAccount
            known[index].path = path
            arrived.append(known[index])
        }
        guard !arrived.isEmpty else { return }
        // Whatever was known in a place that a vault has come to is gone.
        drop(known.filter { vault in
            arrived.contains { $0.accountId == vault.accountId && $0.path == vault.path && $0.id != vault.id }
        })
        SupportLogger.shared.log("\(arrived.count) Cryptomator vault(s) followed a renamed or moved folder", category: "cryptomator")
    }

    func vaultFolderDeleted(accountId: UUID, path: String) {
        var changed = false
        for index in known.indices where known[index].accountId == accountId && known[index].deletedOn == nil {
            guard known[index].path.cloudPath(movedFrom: path, to: path) != nil else { continue }
            unlocked.remove(known[index].id)
            known[index].deletedOn = Date()
            changed = true
        }
        if changed { save() }
    }

    /// Where the vaults are, by account. A deleted one is nowhere.
    private var paths: [UUID: Set<String>] {
        Dictionary(grouping: listed, by: \.accountId).mapValues { Set($0.map(\.path)) }
    }

    private func save() {
        CryptomatorVaultRegistry.update(self, paths: paths)
        if let data = try? JSONEncoder().encode(known) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    nonisolated static func normalized(_ path: String) -> String {
        var path = path.isEmpty ? "/" : path
        if !path.hasPrefix("/") { path = "/" + path }
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    // MARK: - Finding vaults

    /// How many subfolders are looked into for a vault. A vault is a folder
    /// like any other, so finding one inside a folder means listing its
    /// subfolders; past this many, the folder is taken to hold none.
    nonisolated static let subfolderLimit = 50

    /// The vaults a drop into `folderPath` means: the folder itself when it
    /// is one, otherwise the vaults directly inside it.
    nonisolated static func vaults(in folderPath: String, accountId: UUID) async throws -> [String] {
        let folderPath = normalized(folderPath)
        // An unlocked vault lists its cleartext, so it is known by its path.
        if await SyncEngine.shared.unlockedVault(accountId: accountId, containing: folderPath) == folderPath {
            return [folderPath]
        }
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            throw CloudProviderError.notAuthenticated
        }
        let items = try await provider.listDirectory(at: folderPath)
        if CryptomatorVaultProvider.looksLikeVault(items) { return [folderPath] }

        let folders = items.filter { $0.isDirectory && $0.role == .normal }
        guard folders.count <= subfolderLimit else { return [] }
        var found: [String] = []
        // A few at a time: each is a request to the service.
        for batch in stride(from: 0, to: folders.count, by: 8).map({ Array(folders[$0..<min($0 + 8, folders.count)]) }) {
            let paths = await withTaskGroup(of: String?.self) { group in
                for folder in batch {
                    group.addTask {
                        let path = normalized(folder.path)
                        if await SyncEngine.shared.isVaultUnlocked(accountId: accountId, vaultPath: path) {
                            return path
                        }
                        let listing = try? await provider.listDirectory(at: path)
                        let isVault = listing.map(CryptomatorVaultProvider.looksLikeVault) ?? false
                        return isVault ? path : nil
                    }
                }
                var paths: [String] = []
                for await path in group {
                    if let path { paths.append(path) }
                }
                return paths
            }
            found += paths
        }
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
