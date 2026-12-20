import Foundation

public actor SyncEngine {
    public static let shared = SyncEngine()

    private var providers: [UUID: any CloudProvider] = [:]
    /// Unlocked Cryptomator vaults, by account and vault folder path.
    private var vaults: [UUID: [String: CryptomatorVaultProvider]] = [:]

    public func registerProvider(for accountId: UUID, provider: any CloudProvider) {
        providers[accountId] = provider
        // An account signed in again keeps its vaults open, through the
        // new provider.
        if let open = vaults[accountId] {
            vaults[accountId] = open.mapValues { $0.rebased(onto: provider) }
        }
    }

    public func removeProvider(for accountId: UUID) {
        providers.removeValue(forKey: accountId)
        vaults.removeValue(forKey: accountId)
    }

    /// The account's provider. While vaults of the account are unlocked, it
    /// shows their cleartext at their paths: see `CryptomatorOverlayProvider`.
    public func provider(for accountId: UUID) -> (any CloudProvider)? {
        guard let provider = providers[accountId] else { return nil }
        guard let open = vaults[accountId], !open.isEmpty else { return provider }
        return CryptomatorOverlayProvider(inner: provider, vaults: open)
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
        vaults[accountId]?.removeValue(forKey: CryptomatorVaultProvider.normalized(vaultPath))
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
