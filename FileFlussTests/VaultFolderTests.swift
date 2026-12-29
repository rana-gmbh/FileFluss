import AppKit
import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// A Cryptomator vault in a cloud panel: recognised among the folders,
/// offered to unlock from its context menu, and shown encrypted only for as
/// long as the panel stays in it.
@Suite("Vault folders in the cloud panels")
@MainActor
struct VaultFolderTests {

    /// Waits for something the view model does in the background.
    private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Waits until the index, written in the background, knows just these
    /// of the account's folders as vaults.
    private func index(_ accountId: UUID, remembers vaults: Set<String>) async -> Bool {
        for _ in 0..<200 {
            if await SearchIndex.shared.cryptomatorVaults(accountId: accountId, among: ["/Vault", "/Plain"]) == vaults { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// An account with a locked vault, "/Vault", and an ordinary folder.
    private func withLockedVault(_ body: (UUID, FakeProvider) async throws -> Void) async throws {
        let provider = FakeProvider()
        provider.put("/Plain/a.txt", "a")
        try await withAccount(provider) { accountId in
            try await SyncEngine.shared.createVault(accountId: accountId, vaultPath: "/Vault", passphrase: "correct horse")
            await SyncEngine.shared.lockVault(accountId: accountId, vaultPath: "/Vault")
            try await body(accountId, provider)
            await SearchIndex.shared.dropCloudAccount(accountId: accountId)
        }
    }

    // MARK: - Showing the encrypted files

    @Test("The encrypted files are shown for one visit; opened again, the vault asks for its password")
    func encryptedFilesForOneVisit() async throws {
        try await withLockedVault { accountId, _ in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Vault")
            #expect(vm.lockedVaultPath == "/Vault")

            vm.showVaultEncrypted()
            #expect(vm.lockedVaultPath == nil)
            #expect(vm.items.contains { $0.name == "vault.cryptomator" })

            // Still the same visit: a refresh, and the folders inside.
            await vm.refresh()
            #expect(vm.lockedVaultPath == nil)
            await vm.navigateTo("/Vault/d")
            await vm.navigateTo("/Vault")
            #expect(vm.lockedVaultPath == nil)

            await vm.navigateTo("/")
            await vm.navigateTo("/Vault")
            #expect(vm.lockedVaultPath == "/Vault")

            // The same with the Back button.
            vm.showVaultEncrypted()
            await vm.navigateTo("/Plain")
            await vm.navigateBack()
            #expect(vm.currentPath == "/Vault")
            #expect(vm.lockedVaultPath == "/Vault")
        }
    }

    @Test("A panel that turns to another source locks the vault it showed encrypted")
    func leavingTheAccount() async throws {
        try await withLockedVault { accountId, _ in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Vault")
            vm.showVaultEncrypted()

            vm.panelLeftAccount()
            // At once, not only after the next listing.
            #expect(vm.lockedVaultPath == "/Vault")
            await vm.refresh()
            #expect(vm.lockedVaultPath == "/Vault")
        }
    }

    // MARK: - Recognising vaults

    @Test("A vault seen once is recognised in its parent folder, by every panel")
    func recognisedAfterAVisit() async throws {
        try await withLockedVault { accountId, _ in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Vault")
            await vm.navigateTo("/")
            #expect(vm.recognizedVaults == ["/Vault"])

            // Another panel knows it from the index, once that is written.
            #expect(await index(accountId, remembers: ["/Vault"]))
            let other = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await other.loadDirectory(at: "/")
            #expect(await eventually { other.recognizedVaults == ["/Vault"] })
        }
    }

    @Test("A folder that is no vault any more stops being drawn as one")
    func forgottenWhenGone() async throws {
        try await withLockedVault { accountId, provider in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Vault")
            #expect(await index(accountId, remembers: ["/Vault"]))
            try await provider.deleteItem(at: "/Vault")
            provider.put("/Vault/holiday.jpg", "x")
            await vm.navigateTo("/")
            await vm.navigateTo("/Vault")
            #expect(vm.lockedVaultPath == nil)

            #expect(await index(accountId, remembers: []))
            await vm.navigateTo("/")
            #expect(vm.recognizedVaults.isEmpty)
        }
    }

    // MARK: - Icon and menu

    @Test("A vault's folder has an icon of its own, another one while it is unlocked")
    func icons() {
        let sizes: [CGFloat] = [FileTypeIcon.rasterPointSize, 96]
        for size in sizes {
            let images = [nil, VaultFolderState.locked, .unlocked].map {
                FileTypeIcon.folderIcon(pointSize: size, vault: $0).tiffRepresentation
            }
            #expect(Set(images).count == 3)
        }
        // A tag still colours the folder behind the lock.
        #expect(FileTypeIcon.folderIcon(tint: .red, vault: .locked).tiffRepresentation
            != FileTypeIcon.folderIcon(vault: .locked).tiffRepresentation)
    }

    @Test("The context menu offers to unlock a locked vault and to lock an open one")
    func contextMenu() throws {
        func folder(_ name: String, isDirectory: Bool = true) -> CloudFileItem {
            CloudFileItem(id: "/" + name, name: name, path: "/" + name, isDirectory: isDirectory, size: 0,
                          modificationDate: .distantPast, checksum: nil)
        }
        let coordinator = CloudTableCoordinator()
        coordinator.vaultFolders = ["/Locked": .locked, "/Open": .unlocked]
        var unlocked: [String] = [], locked: [String] = []
        coordinator.onUnlockVault = { unlocked.append($0.path) }
        coordinator.onLockVault = { locked.append($0.path) }

        #expect(coordinator.vaultMenuItem(for: folder("Plain")) == nil)
        #expect(coordinator.vaultMenuItem(for: folder("Locked", isDirectory: false)) == nil)

        let unlock = try #require(coordinator.vaultMenuItem(for: folder("Locked")))
        #expect(unlock.title == L10n.text("Unlock Vault…"))
        coordinator.handleUnlockVault(unlock)
        let lock = try #require(coordinator.vaultMenuItem(for: folder("Open")))
        #expect(lock.title == L10n.text("Lock Vault"))
        coordinator.handleLockVault(lock)
        #expect(unlocked == ["/Locked"])
        #expect(locked == ["/Open"])
    }
}
