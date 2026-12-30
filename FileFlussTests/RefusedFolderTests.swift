import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// A service that refuses a folder: IDrive takes no full stop in a folder's
/// name. What belongs in such a folder isn't sent, and originals stay.
@MainActor
@Suite("Nothing is sent into a folder the service refused")
struct RefusedFolderTests {

    /// Refuses folders as IDrive does.
    private func strictProvider(type: CloudProviderType = .webDAV) -> FakeProvider {
        let provider = FakeProvider(type: type)
        provider.refusesFolderName = { $0.contains(".") }
        return provider
    }

    private func refusal(_ name: String, _ reason: String = "INVALID FOLDER NAME") -> String {
        L10n.format("The folder “%@” couldn't be created, so nothing in it was copied: %@", name, reason)
    }

    // MARK: - The check itself

    @Test("A folder that is there already is used, whatever the service answers")
    func existingFolder() async throws {
        let provider = FakeProvider()
        provider.refusesExistingFolders = true
        provider.addFolder("/Photos")
        provider.addFolder("/Photos/2026")
        try await provider.createDirectoryIfNeeded(at: "/Photos")
        try await provider.createDirectoryIfNeeded(at: "/Photos/2026")
        // Many services don't tell the two apart.
        try await provider.createDirectoryIfNeeded(at: "/photos")
        // A new one is created.
        try await provider.createDirectoryIfNeeded(at: "/Music")
        #expect(provider.paths == ["/", "/Photos", "/Photos/2026", "/Music"])
    }

    @Test("A refused folder is an error that names it")
    func refusedFolder() async throws {
        let provider = strictProvider()
        let error = await #expect(throws: CloudProviderError.self) {
            try await provider.createDirectoryIfNeeded(at: "/v1.0")
        }
        #expect(error?.localizedDescription == refusal("v1.0"))
        #expect(provider.paths == ["/"])
    }

    @Test("A file of that name is no folder, and a list that can't be read proves nothing")
    func notThere() async throws {
        let provider = FakeProvider()
        provider.refusesExistingFolders = true
        provider.put("/Report", "a file")
        await #expect(throws: CloudProviderError.self) { try await provider.createDirectoryIfNeeded(at: "/Report") }

        provider.addFolder("/Photos")
        provider.failListing(of: "/")
        await #expect(throws: CloudProviderError.self) { try await provider.createDirectoryIfNeeded(at: "/Photos") }
    }

    @Test("WordPress has no folders: files go there without them")
    func serviceWithoutFolders() async throws {
        let provider = strictProvider(type: .wordpress)
        try await provider.createDirectoryIfNeeded(at: "/v1.0")
        #expect(provider.paths == ["/"])
    }

    // MARK: - Transfers

    @Test("An upload leaves out the refused folder, says so, and doesn't count as arrived")
    func upload() async throws {
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Project", isDirectory: true)
        try write("a", to: root.appendingPathComponent("a.txt"))
        try write("b", to: root.appendingPathComponent("v1.0/b.txt"))
        try write("c", to: root.appendingPathComponent("v1.0/Deep/c.txt"))
        let whole = source.appendingPathComponent("v2.0", isDirectory: true)
        try write("d", to: whole.appendingPathComponent("d.txt"))

        let provider = strictProvider()
        try await withAccount(provider) { accountId in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: .webDAV)
            let progress = TransferProgress(operation: "Moving", totalItems: 2)
            await vm.uploadFiles(from: [root, whole], toPath: "/", progress: progress, skipConflictCheck: true)

            #expect(progress.succeededNames.isEmpty, "a move deletes only what succeeded")
            let project = try #require(progress.itemResults.first { $0.name == "Project" })
            #expect(project.status == .partial)
            #expect(project.errorMessage?.contains("v1.0") == true)
            #expect(project.errorMessage?.hasSuffix(refusal("v1.0")) == true)
            let version = try #require(progress.itemResults.first { $0.name == "v2.0" })
            #expect(version.status == .failed && version.errorMessage == refusal("v2.0"))
        }
        #expect(provider.paths == ["/", "/Project", "/Project/a.txt"])
    }

    @Test("A folder can be replaced on a service that takes no full stop in a folder's name")
    func replaceFolder() async throws {
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        let root = source.appendingPathComponent("Desk", isDirectory: true)
        try write("new", to: root.appendingPathComponent("new.txt"))

        let provider = strictProvider()
        provider.addFolder("/Desk")
        provider.put("/Desk/old.txt", "old")
        let existing = CloudFileItem(id: "/Desk", name: "Desk", path: "/Desk", isDirectory: true, size: 0, modificationDate: Date(), checksum: nil)
        try await withAccount(provider) { accountId in
            let vm = CloudFileManagerViewModel(accountId: accountId, providerType: .webDAV)
            let progress = TransferProgress(operation: "Copying", totalItems: 1)
            await vm.uploadFiles(from: [root], toPath: "/", progress: progress, skipConflictCheck: true, replacing: ["Desk": existing])
            #expect(progress.succeededNames == ["Desk"])
        }
        #expect(provider.paths == ["/", "/Desk", "/Desk/new.txt"])
    }

    @Test("A sync doesn't send files into a refused folder or count them as synced")
    func sync() async throws {
        let source = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: source) }
        try write("a", to: source.appendingPathComponent("Docs/a.txt"))
        try write("b", to: source.appendingPathComponent("v1.0/b.txt"))

        let provider = strictProvider()
        provider.refusesExistingFolders = true
        provider.addFolder("/backup")
        let operations: [SyncOperation] = [
            .add(relativePath: "Docs", isDirectory: true, bytes: 0),
            .add(relativePath: "Docs/a.txt", isDirectory: false, bytes: 1),
            .add(relativePath: "v1.0", isDirectory: true, bytes: 0),
            .add(relativePath: "v1.0/b.txt", isDirectory: false, bytes: 1),
        ]
        try await withAccount(provider) { accountId in
            let progress = TransferProgress(operation: "Syncing", totalItems: operations.count)
            await SyncExecutor.execute(
                plan: SyncPlan(mode: .mirror, direction: .leftToRight, operations: operations,
                               filesToAdd: 2, filesToReplace: 0, filesToDelete: 0, foldersToAdd: 2, foldersToDelete: 0,
                               downloadBytes: 0, uploadBytes: 2, totalBytes: 2, netDestinationDelta: 2,
                               sourceEntryCount: 4, destinationEntryCount: 0),
                source: .local(source),
                destination: .cloud(accountId: accountId, rootPath: "/backup"),
                progress: progress
            )
            #expect(progress.transferredFileNames == ["Docs/a.txt"])
            #expect(progress.failureCount == 2)
            #expect(progress.itemResults.first { $0.name == "v1.0/b.txt" }?.errorMessage == refusal("v1.0"))
        }
        #expect(provider.paths == ["/", "/backup", "/backup/Docs", "/backup/Docs/a.txt"])
    }

    // MARK: - Vaults

    @Test("No vault is created on IDrive, and nothing is left there")
    func vaultOnIDrive() async throws {
        let provider = strictProvider(type: .idrive)
        provider.addFolder("/Backups")
        await #expect(throws: CryptomatorVaultError.serviceCannotHoldVaults("IDrive")) {
            _ = try await CryptomatorVaultProvider.create(inner: provider, vaultPath: "/Backups/Vault", passphrase: "correct horse", scryptCost: 1024)
        }
        #expect(provider.paths == ["/", "/Backups"])
        #expect(CloudProviderType.allCases.filter { !$0.canHoldVaults } == [.idrive])
    }
}
