import Testing
import Foundation
@testable import FileFlussCore
@testable import FileFluss

/// The launch cleanup deletes the index of accounts that are gone. An account
/// list that couldn't be read looks the same as one whose accounts were all
/// removed.
@Suite("Index cleanup needs the whole account list")
@MainActor
struct IndexCleanupTests {

    private let known = CloudAccount(providerType: .box, displayName: "Box")
    private let missing = CloudAccount(providerType: .dropbox, displayName: "Dropbox")

    /// What is left of an index of both accounts after a launch with `stored`
    /// as the saved account list.
    private func indexedAfterLaunch(stored: Data?) async throws -> Set<String> {
        // No suspension until the list is back as it was: the other tests on
        // the main actor use the same one.
        let defaults = SyncViewModel.defaults
        let keys = [SyncViewModel.accountsKey, SyncViewModel.sharedAccountsKey]
        let before = keys.map { defaults.data(forKey: $0) }
        keys.forEach { defaults.removeObject(forKey: $0) }
        if let stored { defaults.set(stored, forKey: SyncViewModel.accountsKey) }
        let accounts = SyncViewModel()
        for (key, value) in zip(keys, before) { defaults.set(value, forKey: key) }

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("index-cleanup-\(UUID().uuidString).db").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        for account in [known, missing] {
            await index.recordCloudSource(
                accountId: account.id, displayName: account.displayName,
                summary: .init(id: account.id, lastIndexed: Date(), totalFiles: 1, totalFolders: 0, totalBytes: 10))
        }
        await accounts.purgeOrphanIndexes(in: index)
        let left = Set(await index.listIndexedSources().map(\.sourceId))
        await index.close()
        return left
    }

    private var both: Set<String> { [known.id.uuidString, missing.id.uuidString] }

    @Test("A removed account's index goes")
    func removedAccount() async throws {
        #expect(try await indexedAfterLaunch(stored: JSONEncoder().encode([known])) == [known.id.uuidString])
    }

    @Test("With every account removed, so do their indexes")
    func emptyList() async throws {
        #expect(try await indexedAfterLaunch(stored: Data("[]".utf8)).isEmpty)
    }

    @Test("A damaged account list deletes no index")
    func damagedList() async throws {
        let whole = try JSONEncoder().encode([known, missing])
        #expect(try await indexedAfterLaunch(stored: whole.prefix(whole.count / 2)) == both)
    }

    @Test("A missing account list deletes no index")
    func noList() async throws {
        #expect(try await indexedAfterLaunch(stored: nil) == both)
    }

    @Test("An account this version can't read keeps its index")
    func unreadableAccount() async throws {
        var entries = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode([known, missing])) as? [[String: Any]])
        entries[1]["providerType"] = "someFutureCloud"
        #expect(try await indexedAfterLaunch(stored: JSONSerialization.data(withJSONObject: entries)) == both)
    }
}
