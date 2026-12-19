import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// Syncing into a Cryptomator vault goes through the account's vault
/// overlay; a vault that isn't unlocked is never synced as ciphertext.
@Suite("Syncing into Cryptomator vaults")
@MainActor
struct CryptomatorSyncTests {

    private func plan(from folder: URL, to destination: SyncEndpoint) async throws -> SyncPlan {
        let planner = SyncPlanner()
        let source = try await planner.scan(.local(folder), excluding: .none)
        let target = try await planner.scan(destination, excluding: .none)
        return await planner.plan(sourceEntries: source.entries, destEntries: target.entries,
                                  mode: .mirror, direction: .leftToRight,
                                  sourceIsCloud: false, destIsCloud: true)
    }

    @Test("A sync into an unlocked vault lands encrypted, and a second plan finds nothing to add")
    func syncIntoUnlockedVault() async throws {
        let folder = try temporaryFolder()
        try write("alpha", to: folder.appendingPathComponent("a.txt"))
        try write("beta", to: folder.appendingPathComponent("Sub/b.txt"))
        let provider = FakeProvider()

        try await withAccount(provider) { accountId in
            try await SyncEngine.shared.createVault(accountId: accountId, vaultPath: "/Vault", passphrase: "correct horse")
            defer { Task { await SyncEngine.shared.lockVault(accountId: accountId, vaultPath: "/Vault") } }
            let destination = SyncEndpoint.cloud(accountId: accountId, rootPath: "/Vault")

            let first = try await plan(from: folder, to: destination)
            #expect(first.filesToAdd == 2)
            #expect(first.foldersToAdd == 1)
            let progress = TransferProgress(operation: "Mirroring", totalItems: first.operations.count)
            await SyncExecutor.execute(plan: first, source: .local(folder), destination: destination, progress: progress)

            // The account holds only ciphertext: no cleartext name reached it.
            let stored = provider.allPaths
            #expect(stored.contains("/Vault/vault.cryptomator"))
            #expect(!stored.contains { $0.contains("a.txt") || $0.contains("b.txt") || $0.contains("Sub") })

            // Through the vault the files read back as they were.
            let vaultProvider = try #require(await SyncEngine.shared.provider(for: accountId))
            let root = try await vaultProvider.listDirectory(at: "/Vault")
            #expect(Set(root.map(\.name)) == ["a.txt", "Sub"])

            let second = try await plan(from: folder, to: destination)
            #expect(second.filesToAdd == 0)
            #expect(second.foldersToAdd == 0)
            #expect(second.filesToDelete == 0)
            #expect(second.foldersToDelete == 0)
        }
    }

    @Test("A locked vault refuses to be scanned, so Mirror can't touch its ciphertext")
    func lockedVaultIsRefused() async throws {
        let provider = FakeProvider()
        try await withAccount(provider) { accountId in
            try await SyncEngine.shared.createVault(accountId: accountId, vaultPath: "/Vault", passphrase: "correct horse")
            await SyncEngine.shared.lockVault(accountId: accountId, vaultPath: "/Vault")

            await #expect {
                _ = try await SyncPlanner().scan(.cloud(accountId: accountId, rootPath: "/Vault"), excluding: .none)
            } throws: { error in
                if case SyncPlannerError.vaultLocked("Vault") = error { return true }
                return false
            }

            // The folder around it is an ordinary folder and still scans.
            let around = try await SyncPlanner().scan(.cloud(accountId: accountId, rootPath: "/"), excluding: .none)
            #expect(around.entries.contains { $0.relativePath == "Vault" })
        }
    }
}
