import Testing
import Foundation
import SQLite3
@testable import FileFlussCore

/// Drive indexes survive a relaunch.
///
/// A user indexed 179,000 files from an SMB share; after a relaunch the
/// index was empty. Opening the index ran a migration that tagged every
/// source not starting with `vol:` as a cloud account, which caught the
/// network share (`net:/Volumes/…`); the launch cleanup then deleted it as
/// an account that no longer exists.
@Suite("Search index drive sources")
struct SearchIndexDriveSourceTests {

    private func temporaryIndexPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("index-test-\(UUID().uuidString).db")
            .path
    }

    private func files(_ count: Int, sourceId: String) -> [SearchIndex.IndexedFile] {
        (0..<count).map { i in
            SearchIndex.IndexedFile(
                sourceId: sourceId,
                path: "/dir/file-\(i).txt",
                parentPath: "/dir",
                name: "file-\(i).txt",
                isDirectory: false,
                size: 10,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
            )
        }
    }

    private func summary(_ id: UUID) -> SearchIndex.IndexedAccountSummary {
        SearchIndex.IndexedAccountSummary(id: id, lastIndexed: Date(), totalFiles: 1, totalFolders: 0, totalBytes: 10)
    }

    private static let drives: [(id: String, kind: String)] = [
        ("vol:6A1F3C2E-0000-4000-8000-000000000001", "drive-external"),
        ("vol-name:Backup", "drive-external"),
        ("net:/Volumes/Share", "drive-network"),
    ]

    @Test("Drives keep their index across a relaunch and the orphan cleanup")
    func drivesSurviveRelaunch() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let liveAccount = UUID()
        let goneAccount = UUID()

        let first = SearchIndex(path: path)
        for drive in Self.drives {
            _ = try await first.replaceFiles(sourceId: drive.id, kind: drive.kind, displayName: drive.id, files: files(5, sourceId: drive.id))
        }
        await first.recordCloudSource(accountId: liveAccount, displayName: "Live", summary: summary(liveAccount))
        await first.recordCloudSource(accountId: goneAccount, displayName: "Gone", summary: summary(goneAccount))
        await first.close()

        // What a launch does: open the index, then drop sources of removed accounts.
        let second = SearchIndex(path: path)
        await second.purgeOrphanCloudSources(keepAccountIds: [liveAccount])

        let sources = await second.listIndexedSources()
        let kinds = Dictionary(uniqueKeysWithValues: sources.map { ($0.sourceId, $0.kind) })
        for drive in Self.drives {
            #expect(kinds[drive.id] == drive.kind, "\(drive.id)")
            #expect(await second.sourceCounts(drive.id)?.files == 5, "\(drive.id)")
        }
        #expect(kinds[liveAccount.uuidString] == "cloud")
        #expect(kinds[goneAccount.uuidString] == nil)
    }

    @Test("Drives an earlier build tagged as cloud accounts get their kind back")
    func repairsRetaggedDrives() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let first = SearchIndex(path: path)
        for drive in Self.drives {
            _ = try await first.replaceFiles(sourceId: drive.id, kind: drive.kind, displayName: drive.id, files: files(3, sourceId: drive.id))
        }
        await first.close()

        // The old migration's doing.
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "UPDATE indexed_sources SET kind = 'cloud' WHERE source_id NOT LIKE 'vol:%'", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let second = SearchIndex(path: path)
        await second.purgeOrphanCloudSources(keepAccountIds: [])
        let kinds = Dictionary(uniqueKeysWithValues: await second.listIndexedSources().map { ($0.sourceId, $0.kind) })
        #expect(kinds["net:/Volumes/Share"] == "drive-network")
        #expect(kinds["vol-name:Backup"] == "drive-external")
        #expect(kinds["vol:6A1F3C2E-0000-4000-8000-000000000001"] == "drive-external")
        #expect(await second.sourceCounts("net:/Volumes/Share")?.files == 3)
    }
}
