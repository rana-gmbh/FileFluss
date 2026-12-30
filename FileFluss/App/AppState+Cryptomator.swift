import Foundation
import FileFlussCore

/// A drop the user chose to copy encrypted: the items, and the cloud folder
/// whose Cryptomator vault they go into.
struct EncryptedCopyRequest: Identifiable {
    let id = UUID()
    let localURLs: [URL]
    /// `filefluss-cloud://<accountId>/<path>`, as the clipboard speaks it.
    let cloudURLs: [URL]
    let accountId: UUID
    let folderPath: String
    let folderName: String
    let panel: PanelSide

    var itemCount: Int { localURLs.count + cloudURLs.count }
}

/// A vault to unlock from a context menu, where its password isn't kept.
struct VaultUnlockRequest: Identifiable {
    let id = UUID()
    let accountId: UUID
    let path: String

    var name: String { (path as NSString).lastPathComponent }
}

extension AppState {
    /// Copies the request's items into the root of an unlocked vault.
    ///
    /// An unlocked vault's folder holds its cleartext (see
    /// `CryptomatorOverlayProvider`), so this is the app's one transfer
    /// routine into that folder, with its conflict questions, space check
    /// and progress; what arrives is encrypted on the way.
    func runEncryptedCopy(_ request: EncryptedCopyRequest, into vault: CryptomatorVaultSessions.KnownVault) async {
        await performTransfer(
            localURLs: request.localURLs,
            cloudURLs: request.cloudURLs,
            to: .cloud(accountId: vault.accountId, path: vault.path, panel: request.panel),
            isMove: false
        )
    }

    /// Unlocks a vault and shows its cleartext in every panel of its account.
    func unlockVault(accountId: UUID, path: String, passphrase: String, rememberPassword: Bool) async throws {
        try await cryptomatorVaults.unlock(accountId: accountId, path: path, passphrase: passphrase, rememberPassword: rememberPassword)
        await reloadCloudPanels(for: accountId)
    }

    /// Unlocks a vault with its password from the Keychain, if one is kept.
    func unlockVaultWithStoredPassword(accountId: UUID, path: String) async -> Bool {
        guard await cryptomatorVaults.unlockWithStoredPassword(accountId: accountId, path: path) else { return false }
        await reloadCloudPanels(for: accountId)
        return true
    }

    /// "Unlock Vault…" on a vault's folder or its row in the sidebar: opens
    /// it with the password from the Keychain, or asks for one. The panel
    /// stays where it is.
    func requestVaultUnlock(accountId: UUID, path: String) async {
        if await unlockVaultWithStoredPassword(accountId: accountId, path: path) { return }
        pendingVaultUnlock = VaultUnlockRequest(accountId: accountId, path: path)
    }

    /// Locks a vault: its folder shows the lock screen again everywhere.
    func lockVault(_ vault: CryptomatorVaultSessions.KnownVault) async {
        await cryptomatorVaults.lock(vault)
        await reloadCloudPanels(for: vault.accountId)
    }

    func forgetVault(_ vault: CryptomatorVaultSessions.KnownVault) async {
        await cryptomatorVaults.forget(vault)
        await reloadCloudPanels(for: vault.accountId)
    }

    /// Opens a vault's folder in a panel: its cleartext when it is
    /// unlocked, the lock screen otherwise.
    func openVault(_ vault: CryptomatorVaultSessions.KnownVault, in panel: PanelSide) {
        activePanel = panel
        setSidebarSelection(.cloudFolder(accountId: vault.accountId, path: vault.path), for: panel)
        let vm = cloudFileManager(for: vault.accountId, side: panel)
        Task { await vm.navigateTo(vault.path) }
    }
}
