import Foundation
import Testing
@testable import FileFlussCore

/// A vault made by the Cryptomator 1.20 desktop app on macOS (FUSE-T), with
/// the files of `Testfiles/Cryptomator-Testinhalt` copied in through Finder.
/// It's the one test here whose ciphertext FileFluss didn't write itself.
///
/// Finder left `.DS_Store` and its `._` AppleDouble files in the vault too
/// (the long `._` names even as shortened `.c9s` entries); they are real
/// vault entries and are listed, so the test only insists on the expected
/// items and that anything else is one of those dot files.
@Suite("Cryptomator 1.20 vault")
struct CryptomatorFixtureTests {

    /// A throwaway password, made up for this test vault only.
    static let passphrase = "anonym2000"

    static let vaultFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/Cryptomator-120")

    static let longFile = String(String(repeating: "Ein sehr langer Dateiname ", count: 7).dropLast()) + ".txt"
    static let longFolder = String(String(repeating: "Ein Ordner mit einem sehr langen Namen ", count: 4).dropLast())

    /// Cleartext path → expected contents.
    static let files: [String: Data] = [
        "/Bericht.txt": Data("Quarterly figures\n".utf8),
        "/März Übersicht.txt": Data("Umlaute: äöüß\n".utf8),
        "/Leer.txt": Data(),
        "/Daten.bin": Data((0..<100_000).map { UInt8($0 % 251) }),
        "/Rechnungen/2026/Rechnung 1.txt": Data("Rechnung 1\n".utf8),
        "/\(longFile)": Data("lang\n".utf8),
        "/\(longFolder)/innen.txt": Data("innen\n".utf8),
    ]

    @Test("FileFluss reads every file Cryptomator 1.20 wrote")
    func readsCryptomatorVault() async throws {
        let provider = try await CryptomatorVaultProvider.unlock(
            inner: LocalFolderCloud(root: Self.vaultFolder), vaultPath: "/", passphrase: Self.passphrase
        )
        #expect(provider.config == CryptomatorVaultConfig(format: 8, shorteningThreshold: 220, cipherCombo: .sivGcm, masterkeyFileName: "masterkey.cryptomator"))

        let root = try await provider.listDirectory(at: "/")
        let byName = Dictionary(root.map { ($0.name.precomposedStringWithCanonicalMapping, $0) }, uniquingKeysWith: { a, _ in a })
        // WELCOME.rtf is what Cryptomator puts into every new vault.
        let expectedRoot: Set<String> = ["WELCOME.rtf", "Bericht.txt", "März Übersicht.txt", "Leer.txt", "Daten.bin", "Rechnungen", Self.longFile, Self.longFolder]
        #expect(expectedRoot.isSubset(of: Set(byName.keys)), "listed: \(byName.keys.sorted())")
        #expect(Set(byName.keys).subtracting(expectedRoot).allSatisfy { $0.hasPrefix(".") }, "extra: \(Set(byName.keys).subtracting(expectedRoot).sorted())")
        #expect(byName["Rechnungen"]?.isDirectory == true)
        #expect(byName[Self.longFolder]?.isDirectory == true)
        #expect(byName["Daten.bin"]?.size == 100_000)
        #expect(byName["Leer.txt"]?.size == 0)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CryptomatorFixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (path, expected) in Self.files {
            let target = folder.appendingPathComponent(UUID().uuidString)
            try await provider.downloadFile(remotePath: path, to: target)
            #expect(try Data(contentsOf: target) == expected, "\(path)")
            #expect(try await provider.getFileMetadata(at: path).size == Int64(expected.count), "\(path)")
        }
    }

    @Test("A wrong password is refused")
    func wrongPassword() async throws {
        await #expect(throws: CryptomatorVaultError.wrongPassphrase) {
            _ = try await CryptomatorVaultProvider.unlock(
                inner: LocalFolderCloud(root: Self.vaultFolder), vaultPath: "/", passphrase: Self.passphrase + "x"
            )
        }
    }
}

/// A local folder as a read-only cloud account.
private final class LocalFolderCloud: CloudProvider, @unchecked Sendable {
    let root: URL
    init(root: URL) { self.root = root }

    var providerType: CloudProviderType { .webDAV }

    private func url(_ path: String) -> URL {
        path == "/" ? root : root.appendingPathComponent(String(path.dropFirst()))
    }

    func authenticate() async throws {}
    func disconnect() async throws {}
    var isAuthenticated: Bool { get async { true } }

    func listDirectory(at path: String) async throws -> [CloudFileItem] {
        let folder = url(path)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            throw CloudProviderError.notFound(path)
        }
        return try names.map { name in
            let childPath = path == "/" ? "/" + name : path + "/" + name
            let values = try folder.appendingPathComponent(name).resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
            return CloudFileItem(id: childPath, name: name, path: childPath, isDirectory: values.isDirectory ?? false,
                                 size: Int64(values.fileSize ?? 0), modificationDate: values.contentModificationDate ?? .distantPast, checksum: nil)
        }
    }

    func downloadFile(remotePath: String, to localURL: URL) async throws {
        guard let data = FileManager.default.contents(atPath: url(remotePath).path) else {
            throw CloudProviderError.notFound(remotePath)
        }
        try data.write(to: localURL)
    }

    func uploadFile(from localURL: URL, to remotePath: String) async throws { throw CloudProviderError.notImplemented }
    func deleteItem(at path: String) async throws { throw CloudProviderError.notImplemented }
    func createDirectory(at path: String) async throws { throw CloudProviderError.notImplemented }
    func renameItem(at path: String, to newName: String) async throws { throw CloudProviderError.notImplemented }
    func getFileMetadata(at path: String) async throws -> CloudFileItem { throw CloudProviderError.notImplemented }
    func folderSize(at path: String) async throws -> Int64 { 0 }
}
