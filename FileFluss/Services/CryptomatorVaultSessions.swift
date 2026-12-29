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
@MainActor
@Observable
final class CryptomatorVaultSessions {
    struct KnownVault: Codable, Identifiable, Hashable, Sendable {
        let id: UUID
        let accountId: UUID
        /// The vault's folder on the account.
        let path: String
        /// Whether its password is in the Keychain. Kept here so the
        /// Keychain is only asked when there is something to get.
        var passwordStored = false

        var name: String {
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? path : name
        }

        var keychainKey: String { "cryptomator-vault-\(id.uuidString)" }
    }

    private static let defaultsKey = "cryptomatorVaults"

    private(set) var known: [KnownVault] = []
    private(set) var unlocked: Set<UUID> = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([KnownVault].self, from: data) {
            known = saved
        }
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
        for vault in known where vault.accountId == accountId {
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
        if vault.passwordStored { try? KeychainService.delete(key: vault.keychainKey) }
        known.removeAll { $0.id == vault.id }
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
            vault = existing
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
        for vault in known where vault.accountId == accountId {
            if vault.passwordStored { try? KeychainService.delete(key: vault.keychainKey) }
            unlocked.remove(vault.id)
        }
        known.removeAll { $0.accountId == accountId }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(known) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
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
