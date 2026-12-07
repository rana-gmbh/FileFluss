import Testing
import Foundation
@testable import FileFlussCore

/// Offline search: the index answers for the sources it's asked about, and
/// answers at all when nothing else has opened it yet.
@Suite("Offline search")
struct SearchIndexOfflineSearchTests {

    private func temporaryIndexPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-search-\(UUID().uuidString).db")
            .path
    }

    private func report(_ sourceId: String) -> [SearchIndex.IndexedFile] {
        [SearchIndex.IndexedFile(
            sourceId: sourceId, path: "/docs/report.pdf", parentPath: "/docs", name: "report.pdf",
            isDirectory: false, size: 10, modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
        )]
    }

    @Test("An empty list of drives finds nothing, rather than every drive")
    func emptyDriveListFindsNothing() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        for drive in ["vol:mounted", "vol:offline"] {
            _ = try await index.replaceFiles(sourceId: drive, kind: "drive-external", displayName: drive, files: report(drive))
        }

        #expect(await index.searchIndexed(query: "report", sourceIds: []).isEmpty)
        #expect(await index.searchIndexed(query: "report", sourceIds: ["vol:offline"]).map(\.sourceId) == ["vol:offline"])
        #expect(await Set(index.searchIndexed(query: "report").map(\.sourceId)) == ["vol:mounted", "vol:offline"])
        await index.close()
    }

    @Test("Offline cloud results come back even when nothing else opened the index")
    func cloudSearchOpensTheIndex() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let account = UUID()

        let writer = SearchIndex(path: path)
        try await writer.upsertItems([
            CloudFileItem(id: "/docs/report.pdf", name: "report.pdf", path: "/docs/report.pdf", isDirectory: false,
                          size: 10, modificationDate: Date(timeIntervalSince1970: 1_700_000_000), checksum: nil)
        ], accountId: account)
        await writer.close()

        // A fresh instance, as after a launch where offline search is the
        // first thing to touch the index.
        let reader = SearchIndex(path: path)
        let results = await reader.searchCloudCached(query: "report", accountIds: [account])
        #expect(results.map(\.item.path) == ["/docs/report.pdf"])
        #expect(await reader.searchCloudCached(query: "report", accountIds: []).isEmpty)
        await reader.close()
    }
}
