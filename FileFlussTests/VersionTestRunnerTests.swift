#if DEBUG
import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// The version test itself: a fault in it looks like one in a cloud service.
@Suite @MainActor struct VersionTestRunnerTests {
    @Test("The folders above a nested file are created from the top down, each of them once")
    func nestedFolders() async throws {
        let provider = FakeProvider()
        provider.needsParentFolder = true
        let log = EventLog()
        provider.log = log
        try await provider.createDirectory(at: "/Test")

        var created: Set<String> = []
        for file in ["a.txt", "Vault/d/5P/one.c9r", "Vault/d/5P/two.c9r", "Vault/d/67/three.c9r"] {
            try await VersionTestRunner.createFolders(above: file, in: "/Test", on: provider, created: &created)
        }

        #expect(log.all == [
            "mkdir:/Test", "mkdir:/Test/Vault", "mkdir:/Test/Vault/d", "mkdir:/Test/Vault/d/5P", "mkdir:/Test/Vault/d/67",
        ])
    }

    @Test("A folder that failed is tried again for the next file")
    func failedFolderIsRetried() async throws {
        let provider = FakeProvider()
        provider.needsParentFolder = true
        var created: Set<String> = []
        await #expect(throws: CloudProviderError.self) {
            try await VersionTestRunner.createFolders(above: "Sub/a.txt", in: "/Test", on: provider, created: &created)
        }
        #expect(created.isEmpty)

        provider.addFolder("/Test")
        try await VersionTestRunner.createFolders(above: "Sub/b.txt", in: "/Test", on: provider, created: &created)
        #expect(provider.paths.contains("/Test/Sub"))
    }

    @Test("The name check says which names are refused, which can't be opened, and that a rename may help")
    func nameCheck() async throws {
        let provider = FakeProvider()
        provider.needsParentFolder = true
        provider.refusesFolderName = { $0.hasSuffix(".c9s") }
        provider.failListing(of: "/Test/Names/With-hyphen", with: .commandFailed("INVALID SEARCH KEY"))
        try await provider.createDirectory(at: "/Test")

        let checks = await VersionTestRunner.checkNames(on: provider, in: "/Test")

        #expect(checks.map(\.name) == VersionTestRunner.namesToCheck.map(\.name))
        let plain = try #require(checks.first { $0.name == "Plain" })
        #expect(plain == .init(name: "Plain", isFolder: true, create: "OK", listed: "OK", open: "OK", fileInside: "OK"))
        let hyphen = try #require(checks.first { $0.name == "With-hyphen" })
        #expect(hyphen.create == "OK" && hyphen.listed == "OK")
        #expect(hyphen.open == "INVALID SEARCH KEY" && hyphen.fileInside == "INVALID SEARCH KEY")
        let refused = try #require(checks.first { $0.name.hasSuffix(".c9s") })
        #expect(refused.create == "INVALID FOLDER NAME" && refused.rename == "OK" && refused.open == "OK")
        let file = try #require(checks.first { $0.name == "masterkey.cryptomator" })
        #expect(file == .init(name: "masterkey.cryptomator", isFolder: false, create: "OK", listed: "OK"))

        let table = VersionTestRunner.renderNameChecks(checks)
        #expect(table.contains("| `With-hyphen` | folder | OK | – | OK | INVALID SEARCH KEY | INVALID SEARCH KEY |"))
        #expect(table.contains("| `masterkey.cryptomator` | file | OK | – | OK | – | – |"))
        #expect(VersionTestRunner.renderNameChecks([]).isEmpty)

        // All of it goes with the test folder.
        try await provider.deleteItem(at: "/Test")
        #expect(provider.paths == ["/"])
    }
}
#endif
