import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// The vaults FileFluss knows follow their folder when it is renamed, moved
/// or deleted, whoever does it: a panel, a transfer or the Finder drive.
@Suite("Known vaults follow their folder")
@MainActor
struct VaultRenameTests {

    /// The settings the vaults of this test are saved in.
    private let defaults = UserDefaults.scratch()

    /// An account that moves items itself, with a vault in "/Docs" that is
    /// known and open.
    private func withVault(
        movesServerSide: Bool = true,
        _ body: (UUID, FakeProvider, CryptomatorVaultSessions, CryptomatorVaultSessions.KnownVault) async throws -> Void
    ) async throws {
        let provider = FakeProvider()
        provider.movesServerSide = movesServerSide
        provider.addFolder("/Docs")
        provider.addFolder("/Archive")
        try await withAccount(provider) { accountId in
            let sessions = CryptomatorVaultSessions(defaults: defaults)
            let vault = try await makeVault("/Docs/Vault", on: provider, accountId: accountId, sessions: sessions)
            try await body(accountId, provider, sessions, vault)
            sessions.forgetVaults(ofAccount: accountId)
            await SearchIndex.shared.dropCloudAccount(accountId: accountId)
        }
    }

    /// A new vault with a masterkey file that is quick to open, known and open.
    private func makeVault(
        _ path: String, on provider: any CloudProvider, accountId: UUID, sessions: CryptomatorVaultSessions
    ) async throws -> CryptomatorVaultSessions.KnownVault {
        _ = try await CryptomatorVaultProvider.create(inner: provider, vaultPath: path, passphrase: "correct horse", scryptCost: 1024)
        return try await sessions.unlock(accountId: accountId, path: path, passphrase: "correct horse", rememberPassword: false)
    }

    private func path(of vault: CryptomatorVaultSessions.KnownVault, in sessions: CryptomatorVaultSessions) -> String? {
        sessions.known.first { $0.id == vault.id }?.path
    }

    private func upload(_ text: String, to path: String, on provider: any CloudProvider) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file.txt")
        try write(text, to: file)
        try await provider.uploadFile(from: file, to: path)
    }

    private func text(at path: String, on provider: any CloudProvider) async throws -> String? {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file.txt")
        try await provider.downloadFile(remotePath: path, to: file)
        return read(file)
    }

    private func account(_ id: UUID) async throws -> any CloudProvider {
        try #require(await SyncEngine.shared.provider(for: id))
    }

    // MARK: - Locked vaults

    @Test("Renamed in a panel, a locked vault keeps its entry, its password and its icon")
    func renamedInAPanel() async throws {
        try await withVault { accountId, _, sessions, vault in
            await sessions.lock(vault)
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Docs")
            let folder = try #require(vm.items.first { $0.name == "Vault" })
            await vm.renameItem(folder, to: "Private")

            let known = try #require(sessions.known.first { $0.id == vault.id })
            #expect(known.path == "/Docs/Private")
            // The password is kept under this key.
            #expect(known.keychainKey == vault.keychainKey)
            #expect(sessions.folderStates(accountId: accountId, recognized: vm.recognizedVaults) == ["/Docs/Private": .locked])

            // Saved too, not only on screen.
            #expect(path(of: vault, in: CryptomatorVaultSessions(defaults: defaults)) == "/Docs/Private")

            try await sessions.unlock(accountId: accountId, path: "/Docs/Private", passphrase: "correct horse", rememberPassword: false)
            #expect(sessions.known.filter { $0.accountId == accountId }.count == 1)
        }
    }

    @Test("A vault follows when a folder around it is renamed or moved")
    func parentRenamedAndMoved() async throws {
        try await withVault { accountId, _, sessions, vault in
            await sessions.lock(vault)
            let account = try await account(accountId)
            try await account.renameItem(at: "/Docs", to: "Papers")
            #expect(path(of: vault, in: sessions) == "/Papers/Vault")
            try await account.moveItem(at: "/Papers", toPath: "/Archive/Papers")
            #expect(path(of: vault, in: sessions) == "/Archive/Papers/Vault")
            // A folder whose name only begins the same is another one.
            try await account.createDirectory(at: "/Arch")
            try await account.renameItem(at: "/Arch", to: "Attic")
            #expect(path(of: vault, in: sessions) == "/Archive/Papers/Vault")
        }
    }

    @Test("A vault that was only recognised, never opened here, keeps its icon")
    func recognizedVaultRenamed() async throws {
        try await withVault { accountId, _, sessions, vault in
            await sessions.forget(vault)
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Docs/Vault")
            await vm.navigateTo("/Docs")
            #expect(vm.recognizedVaults == ["/Docs/Vault"])
            await vm.renameItem(try #require(vm.items.first { $0.name == "Vault" }), to: "Private")
            #expect(vm.recognizedVaults == ["/Docs/Private"])
        }
    }

    // MARK: - Open vaults

    @Test("An open vault stays open, and what is written into it stays encrypted")
    func openVaultRenamed() async throws {
        try await withVault { accountId, cloud, sessions, vault in
            let before = try await account(accountId)
            try await upload("one", to: "/Docs/Vault/one.txt", on: before)
            // A Finder drive keeps the provider it got when it was mounted.
            let drive = try #require(await SyncEngine.shared.driveProvider(for: accountId))

            try await before.renameItem(at: "/Docs/Vault", to: "Private")
            #expect(path(of: vault, in: sessions) == "/Docs/Private")
            #expect(sessions.folderStates(accountId: accountId, recognized: []) == ["/Docs/Private": .unlocked])

            for provider in [try await account(accountId), before, drive] {
                #expect(try await text(at: "/Docs/Private/one.txt", on: provider) == "one")
                try await upload("two", to: "/Docs/Private/two.txt", on: provider)
                #expect(cloud.text("/Docs/Private/two.txt") == nil)
                #expect(try await provider.listDirectory(at: "/Docs/Private").map(\.name).sorted() == ["one.txt", "two.txt"])
            }
            // Nothing goes to the place the vault has left, encrypted or not.
            for provider in [before, drive] {
                await #expect(throws: CryptomatorVaultError.vaultGone) {
                    try await upload("three", to: "/Docs/Vault/three.txt", on: provider)
                }
            }
            #expect(cloud.paths.allSatisfy { !$0.hasPrefix("/Docs/Vault/") })
        }
    }

    @Test("A vault that is locked and then renamed is left alone by a drive that still had it open")
    func lockedThenRenamed() async throws {
        try await withVault { accountId, cloud, sessions, vault in
            let drive = try #require(await SyncEngine.shared.driveProvider(for: accountId))
            await sessions.lock(vault)
            try await account(accountId).renameItem(at: "/Docs/Vault", to: "Private")
            await #expect(throws: CryptomatorVaultError.vaultGone) {
                try await upload("late", to: "/Docs/Vault/late.txt", on: drive)
            }
            #expect(cloud.paths.allSatisfy { !$0.hasPrefix("/Docs/Vault") })
        }
    }

    @Test("Renamed and renamed back, an open vault works for who has used it all along")
    func renamedBack() async throws {
        try await withVault { accountId, cloud, sessions, vault in
            let drive = try #require(await SyncEngine.shared.driveProvider(for: accountId))
            try await drive.renameItem(at: "/Docs/Vault", to: "Private")
            try await drive.renameItem(at: "/Docs/Private", to: "Vault")
            #expect(path(of: vault, in: sessions) == "/Docs/Vault")
            try await upload("one", to: "/Docs/Vault/one.txt", on: drive)
            #expect(cloud.text("/Docs/Vault/one.txt") == nil)
            #expect(try await text(at: "/Docs/Vault/one.txt", on: try await account(accountId)) == "one")
        }
    }

    @Test("A vault in an open vault follows both its own folder and the outer one, also after signing in again")
    func nestedVaults() async throws {
        try await withVault { accountId, cloud, sessions, outer in
            let inner = try await makeVault("/Docs/Vault/Inner", on: try await account(accountId), accountId: accountId, sessions: sessions)
            try await upload("deep", to: "/Docs/Vault/Inner/deep.txt", on: try await account(accountId))
            await SyncEngine.shared.registerProvider(for: accountId, provider: cloud)
            #expect(try await text(at: "/Docs/Vault/Inner/deep.txt", on: try await account(accountId)) == "deep")

            try await account(accountId).renameItem(at: "/Docs/Vault/Inner", to: "Core")
            try await account(accountId).renameItem(at: "/Docs", to: "Papers")
            #expect(path(of: outer, in: sessions) == "/Papers/Vault")
            #expect(path(of: inner, in: sessions) == "/Papers/Vault/Core")
            #expect(try await text(at: "/Papers/Vault/Core/deep.txt", on: try await account(accountId)) == "deep")
        }
    }

    // MARK: - Moved by copying

    @Test("Moved through this Mac, a vault is still one, known in its new place, and open if it was", arguments: [true, false])
    func movedByCopying(isLocked: Bool) async throws {
        try await withVault(movesServerSide: false) { accountId, cloud, sessions, vault in
            let drive = try #require(await SyncEngine.shared.driveProvider(for: accountId))
            try await upload("one", to: "/Docs/Vault/one.txt", on: drive)
            if isLocked { await sessions.lock(vault) }
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Docs")
            let folder = try #require(vm.items.first { $0.name == "Vault" })
            await vm.transferItemsToSubfolder([folder], targetPath: "/Archive", deleteFromSource: true, progress: nil)
            #expect(cloud.paths.contains("/Archive/Vault/vault.cryptomator"))
            #expect(cloud.paths.allSatisfy { !$0.hasSuffix(".txt") && !$0.hasPrefix("/Docs/Vault") })
            let known = try #require(sessions.listed.first { $0.id == vault.id })
            #expect(known.path == "/Archive/Vault")
            #expect(sessions.isUnlocked(known) == !isLocked)
            if isLocked {
                try await sessions.unlock(accountId: accountId, path: "/Archive/Vault", passphrase: "correct horse", rememberPassword: false)
            } else {
                // Who had it open all along finds it in its new place.
                try await upload("two", to: "/Archive/Vault/two.txt", on: drive)
                #expect(cloud.text("/Archive/Vault/two.txt") == nil)
            }
            #expect(try await text(at: "/Archive/Vault/one.txt", on: try await account(accountId)) == "one")
        }
    }

    @Test("A copy of an open vault on the same account is a vault, drawn as one", arguments: [true, false])
    func copied(serverSide: Bool) async throws {
        try await withVault(movesServerSide: serverSide) { accountId, cloud, sessions, vault in
            try await upload("one", to: "/Docs/Vault/one.txt", on: try await account(accountId))
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: nil)
            await vm.navigateTo("/Docs")
            let folder = try #require(vm.items.first { $0.name == "Vault" })
            await vm.transferItemsToSubfolder([folder], targetPath: "/Archive", deleteFromSource: false, progress: nil)
            #expect(cloud.paths.contains("/Archive/Vault/vault.cryptomator"))
            #expect(cloud.paths.allSatisfy { !$0.hasSuffix(".txt") })
            #expect(path(of: vault, in: sessions) == "/Docs/Vault")
            #expect(sessions.isUnlocked(vault))

            await vm.navigateTo("/Archive")
            for _ in 0..<100 where vm.recognizedVaults.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(vm.recognizedVaults == ["/Archive/Vault"])
            try await sessions.unlock(accountId: accountId, path: "/Archive/Vault", passphrase: "correct horse", rememberPassword: false)
            #expect(try await text(at: "/Archive/Vault/one.txt", on: try await account(accountId)) == "one")
        }
    }

    // MARK: - Deleted vaults

    @Test("A deleted vault goes off the list, and is back once it is opened again")
    func deletedAndRestored() async throws {
        try await withVault { accountId, cloud, sessions, vault in
            await sessions.lock(vault)
            // "Trash" stands in for the service's own.
            let account = try await account(accountId)
            try await cloud.renameItem(at: "/Docs/Vault", to: "Trash")
            cloud.addFolder("/Docs/Vault")
            try await account.deleteItem(at: "/Docs/Vault")
            #expect(sessions.listed.allSatisfy { $0.id != vault.id })
            #expect(sessions.folderStates(accountId: accountId, recognized: []).isEmpty)
            #expect(sessions.known.contains { $0.id == vault.id })
            try await cloud.renameItem(at: "/Docs/Trash", to: "Vault")
            let restored = try await sessions.unlock(accountId: accountId, path: "/Docs/Vault", passphrase: "correct horse", rememberPassword: false)
            #expect(restored.id == vault.id)
            #expect(sessions.listed.contains { $0.id == vault.id })
        }
    }

    @Test("An open vault that is deleted is closed, and forgotten for good after three months")
    func deletedWhileOpen() async throws {
        try await withVault { accountId, cloud, sessions, vault in
            let drive = try #require(await SyncEngine.shared.driveProvider(for: accountId))
            try await account(accountId).deleteItem(at: "/Docs/Vault")
            #expect(!sessions.isUnlocked(vault))
            #expect(await !SyncEngine.shared.isVaultUnlocked(accountId: accountId, vaultPath: "/Docs/Vault"))
            await #expect(throws: CryptomatorVaultError.vaultGone) {
                try await upload("late", to: "/Docs/Vault/late.txt", on: drive)
            }
            #expect(cloud.paths.allSatisfy { !$0.hasPrefix("/Docs/Vault") })

            #expect(CryptomatorVaultSessions(defaults: defaults, now: Date().addingTimeInterval(89 * 86_400)).known.contains { $0.id == vault.id })
            #expect(!CryptomatorVaultSessions(defaults: defaults, now: Date().addingTimeInterval(91 * 86_400)).known.contains { $0.id == vault.id })
        }
    }

    @Test("Vaults saved by an earlier version are still read")
    func savedByAnEarlierVersion() throws {
        let saved = #"[{"id":"6F1C1C52-7D0E-4C7E-9F5B-0A6B3E1D2C4A","accountId":"0B7E2A54-0D0B-4C54-8E43-8B1F2F7C9A10","path":"/Vault","passwordStored":true}]"#
        let vault = try #require(try JSONDecoder().decode([CryptomatorVaultSessions.KnownVault].self, from: Data(saved.utf8)).first)
        #expect(vault.path == "/Vault")
        #expect(vault.passwordStored)
        #expect(vault.deletedOn == nil)
    }
}
