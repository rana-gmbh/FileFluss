import Foundation

public actor SyncEngine {
    public static let shared = SyncEngine()

    private var providers: [UUID: any CloudProvider] = [:]
    /// Unlocked Cryptomator vaults, by account and vault folder path.
    private var vaults: [UUID: [String: CryptomatorVaultProvider]] = [:]

    /// Vaults locked since, as long as a transfer or a Finder drive that was
    /// there before still uses them.
    private struct LockedVault { weak var vault: CryptomatorVaultProvider? }
    private var lockedVaults: [UUID: [LockedVault]] = [:]

    public func registerProvider(for accountId: UUID, provider: any CloudProvider) {
        providers[accountId] = provider
        // An account signed in again keeps its vaults open, through the
        // new provider.
        if let open = vaults[accountId] {
            var places: [String: CryptomatorVaultProvider] = [:]
            for (path, vault) in Self.outerFirst(open) {
                places[path] = vault.rebased(onto: Self.surroundings(of: path, on: provider, vaults: places))
            }
            vaults[accountId] = places
        }
    }

    public func removeProvider(for accountId: UUID) {
        providers.removeValue(forKey: accountId)
        vaults.removeValue(forKey: accountId)
    }

    /// The account's provider. While vaults of the account are unlocked, it
    /// shows their cleartext at their paths: see `CryptomatorOverlayProvider`.
    /// With vaults that are known but locked it shows the account as it is,
    /// and reports when their folders are renamed, moved or deleted.
    public func provider(for accountId: UUID) -> (any CloudProvider)? {
        guard let provider = providers[accountId] else { return nil }
        let open = vaults[accountId] ?? [:]
        guard !open.isEmpty || CryptomatorVaultRegistry.hasVaults(accountId: accountId) else { return provider }
        return CryptomatorOverlayProvider(inner: provider, vaults: open, report: (self, accountId))
    }

    // MARK: - Cryptomator vaults

    /// Unlocks a vault on an account: from now on its folder shows its
    /// cleartext, and what is written into it is encrypted.
    public func unlockVault(accountId: UUID, vaultPath: String, passphrase: String) async throws {
        guard let provider = provider(for: accountId) else { throw CloudProviderError.notAuthenticated }
        let vault = try await CryptomatorVaultProvider.unlock(inner: provider, vaultPath: vaultPath, passphrase: passphrase)
        vaults[accountId, default: [:]][vault.vaultPath] = vault
    }

    /// Creates a new vault on an account, unlocked.
    public func createVault(accountId: UUID, vaultPath: String, passphrase: String) async throws {
        guard let provider = provider(for: accountId) else { throw CloudProviderError.notAuthenticated }
        let vault = try await CryptomatorVaultProvider.create(inner: provider, vaultPath: vaultPath, passphrase: passphrase)
        vaults[accountId, default: [:]][vault.vaultPath] = vault
    }

    /// Locks a vault: its keys are dropped and its folder shows ciphertext.
    public func lockVault(accountId: UUID, vaultPath: String) {
        guard let vault = vaults[accountId]?.removeValue(forKey: CryptomatorVaultProvider.normalized(vaultPath)) else { return }
        lockedVaults[accountId, default: []].removeAll { $0.vault == nil }
        lockedVaults[accountId, default: []].append(LockedVault(vault: vault))
    }

    /// The folder is no longer there: nothing more is written into it, also
    /// not by those who use a vault in it that is locked by now.
    private func closeLockedVaults(accountId: UUID, in folder: String) {
        for locked in lockedVaults[accountId] ?? [] {
            if let vault = locked.vault, vault.vaultPath.isInFolder(folder) { vault.close() }
        }
        lockedVaults[accountId]?.removeAll { $0.vault?.isInPlace != true }
    }

    /// A vault can lie in another one, and reaches its files through that.
    private static func outerFirst(_ vaults: [String: CryptomatorVaultProvider]) -> [(key: String, value: CryptomatorVaultProvider)] {
        vaults.sorted { $0.key.count < $1.key.count }
    }

    /// The account as a vault in `path` sees it: through the vaults around it.
    private static func surroundings(
        of path: String, on provider: any CloudProvider, vaults: [String: CryptomatorVaultProvider]
    ) -> any CloudProvider {
        let around = vaults.filter { $0.key != path && path.isInFolder($0.key) }
        return around.isEmpty ? provider : CryptomatorOverlayProvider(inner: provider, vaults: around)
    }

    /// `from` was renamed or moved to `to`; the account's provider says so.
    /// An unlocked vault in there stays unlocked in its new place.
    func vaultFolderMoved(accountId: UUID, from: String, to: String) async {
        let from = CryptomatorVaultProvider.normalized(from)
        let to = CryptomatorVaultProvider.normalized(to)
        guard from != to else { return }

        closeLockedVaults(accountId: accountId, in: from)
        if let provider = providers[accountId], let open = vaults[accountId] {
            var places = open
            for (path, vault) in Self.outerFirst(open) {
                guard let newPath = path.cloudPath(movedFrom: from, to: to) else { continue }
                places.removeValue(forKey: path)
                places[newPath] = vault.relocated(
                    to: newPath, inner: Self.surroundings(of: newPath, on: provider, vaults: places)
                )
            }
            vaults[accountId] = places
        }
        for list in CryptomatorVaultRegistry.lists(accountId: accountId, at: from) {
            await list.vaultFolderMoved(accountId: accountId, from: from, to: to)
        }
    }

    /// A folder was copied, by downloading and uploading it, to a place on
    /// this or another account, and the original is about to be deleted:
    /// how a transfer moves it when the service can't.
    public func folderCopiedToMove(accountId: UUID, from: String, toAccount: UUID, to: String) async {
        let from = CryptomatorVaultProvider.normalized(from)
        for list in CryptomatorVaultRegistry.lists(accountId: accountId, at: from) {
            await list.vaultFolderCopied(accountId: accountId, from: from, toAccount: toAccount, to: CryptomatorVaultProvider.normalized(to))
        }
    }

    /// The account for a Finder drive, which keeps the provider it is given:
    /// also reports what happens to vaults that become known later.
    public func driveProvider(for accountId: UUID) -> (any CloudProvider)? {
        guard let provider = providers[accountId] else { return nil }
        return CryptomatorOverlayProvider(inner: provider, vaults: vaults[accountId] ?? [:], report: (self, accountId))
    }

    /// A folder of the account was deleted: vaults in it are closed.
    func vaultFolderDeleted(accountId: UUID, path: String) async {
        let path = CryptomatorVaultProvider.normalized(path)
        closeLockedVaults(accountId: accountId, in: path)
        for root in (vaults[accountId] ?? [:]).keys where root.isInFolder(path) {
            vaults[accountId]?.removeValue(forKey: root)?.close()
        }
        for list in CryptomatorVaultRegistry.lists(accountId: accountId, at: path) {
            await list.vaultFolderDeleted(accountId: accountId, path: path)
        }
    }

    public func isVaultUnlocked(accountId: UUID, vaultPath: String) -> Bool {
        vaults[accountId]?[CryptomatorVaultProvider.normalized(vaultPath)] != nil
    }

    /// The folder of the unlocked vault that `path` lies in, if any.
    public func unlockedVault(accountId: UUID, containing path: String) -> String? {
        guard let open = vaults[accountId], let provider = providers[accountId] else { return nil }
        if case .vault(_, let root, _) = CryptomatorOverlayProvider(inner: provider, vaults: open).target(of: path, includingRoot: true) {
            return root
        }
        return nil
    }
}
