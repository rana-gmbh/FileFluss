import Foundation
import Testing
@testable import FileFlussCore

/// Writing into a vault, checked by reading it back with a freshly unlocked
/// provider — no folder ids remembered from the writing — and by looking at
/// the encrypted structure itself.
enum CryptomatorWriteScenario {
    static let longFile = String(repeating: "Ein langer Name für eine Datei ", count: 6) + "Ende.txt"
    static let longFolder = String(repeating: "Ein langer Name für einen Ordner ", count: 5) + "Ende"

    static func run(inner: any CloudProvider, vaultPath: String, passphrase: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CryptomatorWrite-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func local(_ data: Data) throws -> URL {
            let url = folder.appendingPathComponent(UUID().uuidString)
            try data.write(to: url)
            return url
        }
        func unlock() async throws -> CryptomatorVaultProvider {
            try await CryptomatorVaultProvider.unlock(inner: inner, vaultPath: vaultPath, passphrase: passphrase)
        }
        func contents(_ provider: CryptomatorVaultProvider, _ path: String) async throws -> Data {
            let url = folder.appendingPathComponent(UUID().uuidString)
            try await provider.downloadFile(remotePath: path, to: url)
            return try Data(contentsOf: url)
        }
        func names(_ provider: CryptomatorVaultProvider, _ path: String) async throws -> Set<String> {
            Set(try await provider.listDirectory(at: path).map(\.name).filter { !$0.hasPrefix(".") })
        }

        let a = Data("Inhalt A".utf8)
        let big = Data((0..<70_000).map { UInt8($0 % 249) })
        let long = Data("lang".utf8)

        // Write.
        let writer = try await unlock()
        try await writer.createDirectory(at: "/Neu")
        try await writer.createDirectory(at: "/Neu/Unterordner")
        try await writer.createDirectory(at: "/\(longFolder)")
        try await writer.uploadFile(from: try local(a), to: "/Neu/a.txt")
        try await writer.uploadFile(from: try local(Data()), to: "/Neu/leer.txt")
        let progress = ProgressSum()
        try await writer.uploadFile(from: try local(big), to: "/Neu/Unterordner/groß.bin", onBytes: progress.add)
        #expect(progress.total <= Int64(big.count))
        try await writer.uploadFile(from: try local(long), to: "/\(longFolder)/\(longFile)")

        // Read back, from scratch.
        var reader = try await unlock()
        #expect(try await names(reader, "/Neu") == ["a.txt", "leer.txt", "Unterordner"])
        #expect(try await contents(reader, "/Neu/a.txt") == a)
        #expect(try await contents(reader, "/Neu/leer.txt").isEmpty)
        #expect(try await contents(reader, "/Neu/Unterordner/groß.bin") == big)
        #expect(try await reader.getFileMetadata(at: "/Neu/Unterordner/groß.bin").size == Int64(big.count))
        #expect(try await contents(reader, "/\(longFolder)/\(longFile)") == long)

        // The structure Cryptomator expects: a long name is a .c9s folder
        // holding the full name, and every new folder backs up its id.
        let longNode = try await reader.ciphertextNode(for: "/\(longFolder)")
        #expect(longNode.isShortened)
        let neuId = try await reader.dirId(forFolder: "/Neu")
        #expect(UUID(uuidString: neuId) != nil && neuId == neuId.lowercased())
        let backup = folder.appendingPathComponent("dirid")
        try await inner.downloadFile(
            remotePath: CryptomatorVaultProvider.join(vaultPath == "/" ? "/" : vaultPath, try reader.cryptor.directoryPath(forDirId: neuId) + "/dirid.c9r"),
            to: backup
        )
        let decrypted = folder.appendingPathComponent("dirid-clear")
        try reader.cryptor.decryptFile(from: backup, to: decrypted)
        #expect(try Data(contentsOf: decrypted) == Data(neuId.utf8))

        // Rename and move: short to long, long to short, across folders.
        try await reader.renameItem(at: "/Neu/a.txt", to: "b.txt")
        try await reader.renameItem(at: "/Neu/b.txt", to: longFile)
        try await reader.moveItem(at: "/Neu/\(longFile)", toPath: "/\(longFolder)/kurz.txt")
        try await reader.renameItem(at: "/Neu/Unterordner", to: "Umbenannt")
        try await reader.moveItem(at: "/Neu/Umbenannt", toPath: "/\(longFolder)/Umbenannt")
        // The renamed folder is still found through the provider that moved it.
        #expect(try await contents(reader, "/\(longFolder)/Umbenannt/groß.bin") == big)
        await #expect(throws: CloudProviderError.self) {
            try await reader.moveItem(at: "/\(longFolder)", toPath: "/\(longFolder)/Umbenannt/innen")
        }

        reader = try await unlock()
        #expect(try await names(reader, "/Neu") == ["leer.txt"])
        #expect(try await names(reader, "/\(longFolder)") == [longFile, "kurz.txt", "Umbenannt"])
        #expect(try await contents(reader, "/\(longFolder)/kurz.txt") == a)
        #expect(try await contents(reader, "/\(longFolder)/Umbenannt/groß.bin") == big)

        // Delete a folder with a folder in it: its d/ folders go too.
        let umbenanntId = try await reader.dirId(forFolder: "/\(longFolder)/Umbenannt")
        let longFolderId = try await reader.dirId(forFolder: "/\(longFolder)")
        try await reader.deleteItem(at: "/\(longFolder)")
        try await reader.deleteItem(at: "/Neu/leer.txt")
        for id in [umbenanntId, longFolderId] {
            let path = CryptomatorVaultProvider.join(vaultPath, try reader.cryptor.directoryPath(forDirId: id))
            await #expect(throws: (any Error).self) { _ = try await inner.listDirectory(at: path) }
        }

        reader = try await unlock()
        #expect(try await names(reader, "/Neu").isEmpty)
        #expect(!(try await names(reader, "/")).contains(longFolder))
        try await reader.deleteItem(at: "/Neu")
        #expect(!(try await names(reader, "/")).contains("Neu"))
    }
}

private final class ProgressSum: @unchecked Sendable {
    private let lock = NSLock()
    private var sum: Int64 = 0
    var total: Int64 { lock.withLock { sum } }
    var add: ByteProgressHandler { { [self] delta in lock.withLock { sum += delta } } }
}

@Suite("Cryptomator vault writing")
struct CryptomatorWriteTests {
    @Test("Files, folders, long names, renames, moves and deletes, on a service without a move call")
    func writesVault() async throws {
        let cloud = MemoryCloud()
        _ = try TestVault(cloud: cloud, root: "/Tresor", passphrase: "schreiben")
        try await CryptomatorWriteScenario.run(inner: cloud, vaultPath: "/Tresor", passphrase: "schreiben")
    }
}

@Suite("Cryptomator vault creation")
struct CryptomatorCreationTests {
    @Test("A new vault opens, holds what is written, and never replaces a folder")
    func createsVault() async throws {
        let cloud = MemoryCloud()
        cloud.makeFolder("/Backups")
        let created = try await CryptomatorVaultProvider.create(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "neu und geheim", scryptCost: 1024)
        #expect(try await created.listDirectory(at: "/").isEmpty)
        #expect(CryptomatorVaultProvider.looksLikeVault(try await cloud.listDirectory(at: "/Backups/Tresor")))

        // The files Cryptomator reads, in its own shapes.
        let masterkey = try CryptomatorMasterkeyFile.parse(try #require(cloud.data(at: "/Backups/Tresor/masterkey.cryptomator")))
        #expect(masterkey.version == 999 && masterkey.scryptBlockSize == 8 && masterkey.scryptCostParam == 1024)
        let token = String(decoding: try #require(cloud.data(at: "/Backups/Tresor/vault.cryptomator")), as: UTF8.self)
        let unverified = try CryptomatorVaultConfig.decode(token)
        #expect(unverified.algorithm == "HS256" && unverified.keyId == "masterkeyfile:masterkey.cryptomator")
        #expect(unverified.payload["jti"] as? String != nil)

        try await CryptomatorWriteScenario.run(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "neu und geheim")

        await #expect(throws: (any Error).self) {
            _ = try await CryptomatorVaultProvider.create(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "anders", scryptCost: 1024)
        }
        // The vault that was there is untouched.
        _ = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "neu und geheim")
    }

    @Test("A vault isn't made at the account's root")
    func refusesRoot() async throws {
        await #expect(throws: CloudProviderError.self) {
            _ = try await CryptomatorVaultProvider.create(inner: MemoryCloud(), vaultPath: "/", passphrase: "x", scryptCost: 1024)
        }
    }
}

@Suite("Cryptomator vaults seen through their account")
struct CryptomatorOverlayTests {
    @Test("A vault's folder shows cleartext; edges are crossed by copying")
    func overlay() async throws {
        let cloud = MemoryCloud()
        cloud.makeFolder("/Backups")
        let vault = try await CryptomatorVaultProvider.create(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "geheim123", scryptCost: 1024)
        let account = CryptomatorOverlayProvider(inner: cloud, vaults: [vault.vaultPath: vault])
        let scratch = try temporaryFolder()
        let note = scratch.appendingPathComponent("note.txt")
        try Data("Hallo".utf8).write(to: note)

        // Writing into the vault folder encrypts; the account folder above is untouched.
        try await account.createDirectory(at: "/Backups/Tresor/Steuern")
        try await account.uploadFile(from: note, to: "/Backups/Tresor/Steuern/note.txt")
        let listed = try await account.listDirectory(at: "/Backups/Tresor/Steuern")
        #expect(listed.map(\.path) == ["/Backups/Tresor/Steuern/note.txt"])
        #expect(try await account.listDirectory(at: "/Backups/Tresor").map(\.name) == ["Steuern"])
        #expect(Set(try await cloud.listDirectory(at: "/Backups").map(\.name)) == ["Tresor"])
        #expect(try await account.getFileMetadata(at: "/Backups/Tresor").isDirectory)

        // Out of the vault: decrypted. Into it: encrypted. Within: a move in the vault.
        try await account.copyItem(at: "/Backups/Tresor/Steuern", toPath: "/Backups/Klartext")
        let back = scratch.appendingPathComponent("back.txt")
        try await cloud.downloadFile(remotePath: "/Backups/Klartext/note.txt", to: back)
        #expect(try Data(contentsOf: back) == Data("Hallo".utf8))
        try await cloud.uploadFile(from: note, to: "/Backups/offen.txt")
        try await account.moveItem(at: "/Backups/offen.txt", toPath: "/Backups/Tresor/offen.txt")
        #expect(try await cloud.listDirectory(at: "/Backups").map(\.name).sorted() == ["Klartext", "Tresor"])
        try await account.moveItem(at: "/Backups/Tresor/offen.txt", toPath: "/Backups/Tresor/Steuern/offen.txt")
        #expect(Set(try await account.listDirectory(at: "/Backups/Tresor/Steuern").map(\.name)) == ["note.txt", "offen.txt"])
        await #expect(throws: CloudProviderError.self) {
            _ = try await account.createShareLink(at: "/Backups/Tresor/Steuern/note.txt", options: ShareLinkOptions())
        }

        // A fresh unlock reads what went in through the account.
        let again = try await CryptomatorVaultProvider.unlock(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "geheim123")
        let reread = scratch.appendingPathComponent("reread.txt")
        try await again.downloadFile(remotePath: "/Steuern/offen.txt", to: reread)
        #expect(try Data(contentsOf: reread) == Data("Hallo".utf8))
    }

    @Test("The engine shows a vault only while it is unlocked")
    func engine() async throws {
        let engine = SyncEngine()
        let cloud = MemoryCloud()
        cloud.makeFolder("/Backups")
        let id = UUID()
        await engine.registerProvider(for: id, provider: cloud)
        _ = try await CryptomatorVaultProvider.create(inner: cloud, vaultPath: "/Backups/Tresor", passphrase: "geheim123", scryptCost: 1024)
        #expect(try await engine.provider(for: id)!.listDirectory(at: "/Backups/Tresor").contains { $0.name == "vault.cryptomator" })
        await #expect(throws: CryptomatorVaultError.wrongPassphrase) {
            try await engine.unlockVault(accountId: id, vaultPath: "/Backups/Tresor", passphrase: "falsch")
        }
        try await engine.unlockVault(accountId: id, vaultPath: "/Backups/Tresor/", passphrase: "geheim123")
        #expect(try await engine.provider(for: id)!.listDirectory(at: "/Backups/Tresor").isEmpty)
        #expect(await engine.unlockedVault(accountId: id, containing: "/Backups/Tresor/a/b") == "/Backups/Tresor")
        #expect(await engine.unlockedVault(accountId: id, containing: "/Backups/Tresorraum") == nil)
        await engine.registerProvider(for: id, provider: cloud)
        #expect(await engine.isVaultUnlocked(accountId: id, vaultPath: "/Backups/Tresor"))
        await engine.lockVault(accountId: id, vaultPath: "/Backups/Tresor")
        #expect(try await engine.provider(for: id)!.listDirectory(at: "/Backups/Tresor").contains { $0.name == "vault.cryptomator" })
    }
}
