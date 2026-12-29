import Testing
import Foundation
@testable import FileFlussCore

/// The index tells which folders are Cryptomator vaults, so that a list can
/// draw them as such without asking the service.
@Suite("Vaults in the search index")
struct SearchIndexVaultTests {

    private func item(_ path: String, isDirectory: Bool = false) -> CloudFileItem {
        CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path, isDirectory: isDirectory,
                      size: 1, modificationDate: Date(timeIntervalSince1970: 1_700_000_000), checksum: nil)
    }

    @Test("Only a folder with a vault configuration and a data folder counts, per account")
    func findsVaults() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("index-test-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        let account = UUID()
        try await index.upsertItems([
            item("/Vault", isDirectory: true), item("/Vault/vault.cryptomator"), item("/Vault/d", isDirectory: true),
            item("/It's 100%", isDirectory: true), item("/It's 100%/vault.cryptomator"), item("/It's 100%/d", isDirectory: true),
            item("/Copy", isDirectory: true), item("/Copy/vault.cryptomator"),
            item("/Odd", isDirectory: true), item("/Odd/vault.cryptomator", isDirectory: true), item("/Odd/d", isDirectory: true),
            item("/Plain", isDirectory: true), item("/Plain/d", isDirectory: true),
        ], accountId: account)

        let folders = ["/Vault", "/It's 100%", "/Copy", "/Odd", "/Plain", "/Unknown"]
        #expect(await index.cryptomatorVaults(accountId: account, among: folders) == ["/Vault", "/It's 100%"])
        #expect(await index.cryptomatorVaults(accountId: UUID(), among: folders).isEmpty)
        #expect(await index.cryptomatorVaults(accountId: account, among: []).isEmpty)

        await index.forgetCryptomatorVault(accountId: account, folder: "/Vault")
        #expect(await index.cryptomatorVaults(accountId: account, among: folders) == ["/It's 100%"])
    }
}
