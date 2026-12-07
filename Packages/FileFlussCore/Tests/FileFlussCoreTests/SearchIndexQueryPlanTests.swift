import Testing
import Foundation
import SQLite3
@testable import FileFlussCore

/// The index reads what it needs by key: a cloud folder's children through
/// the parent-prefix index, and one drive's name rows through the rowid of
/// `indexed_files`, instead of scanning an account's or every drive's rows.
@Suite("Search index query plans")
struct SearchIndexQueryPlanTests {

    private static let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func temporaryIndexPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("query-plan-\(UUID().uuidString).db")
            .path
    }

    private func cloudItem(_ path: String, isDirectory: Bool = false) -> CloudFileItem {
        CloudFileItem(id: path, name: (path as NSString).lastPathComponent, path: path,
                      isDirectory: isDirectory, size: 1, modificationDate: Self.stamp, checksum: nil)
    }

    private func driveFile(_ sourceId: String, _ path: String) -> SearchIndex.IndexedFile {
        SearchIndex.IndexedFile(
            sourceId: sourceId, path: path, parentPath: (path as NSString).deletingLastPathComponent,
            name: (path as NSString).lastPathComponent, isDirectory: false, size: 1, modificationDate: Self.stamp
        )
    }

    // MARK: - Raw access, for what the index doesn't expose

    private func withConnection<T>(_ path: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else {
            throw SearchIndex.SearchIndexError.openFailed(path)
        }
        defer { sqlite3_close(db) }
        return try body(db)
    }

    private func exec(_ db: OpaquePointer, _ sql: String) -> Int32 {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    private func ftsDefinition(_ path: String) throws -> String? {
        try withConnection(path) { scalar($0, "SELECT sql FROM sqlite_master WHERE name = 'indexed_files_fts'") }
    }

    /// FTS5's own check that the external-content index matches `indexed_files`.
    private func ftsIntegrity(_ path: String) throws -> Bool {
        try withConnection(path) {
            exec($0, "INSERT INTO indexed_files_fts(indexed_files_fts, rank) VALUES('integrity-check', 1)") == SQLITE_OK
        }
    }

    /// Writes the self-contained drive name table earlier versions created.
    private func downgradeToOldDriveNameIndex(_ path: String) throws {
        try withConnection(path) { db in
            for sql in [
                "DROP TABLE indexed_files_fts",
                "CREATE VIRTUAL TABLE indexed_files_fts USING fts5(source_id UNINDEXED, name, path UNINDEXED, tokenize='unicode61')",
                "INSERT INTO indexed_files_fts (source_id, name, path) SELECT source_id, name, path FROM indexed_files",
            ] {
                #expect(exec(db, sql) == SQLITE_OK)
            }
        }
    }

    // MARK: - Cloud children

    @Test("A cloud folder's children are read through the parent-prefix index")
    func cloudChildrenUseTheIndex() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let account = UUID()
        let index = SearchIndex(path: path)
        try await index.upsertItems([cloudItem("/a", isDirectory: true), cloudItem("/a/b.txt")], accountId: account)
        await index.close()

        let plan: [String] = try withConnection(path) { db in
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + SearchIndex.cloudChildrenSQL, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, account.uuidString, -1, Self.transient)
            sqlite3_bind_text(stmt, 2, "/", -1, Self.transient)
            sqlite3_bind_text(stmt, 3, "/", -1, Self.transient)
            sqlite3_bind_text(stmt, 4, "0", -1, Self.transient)
            var steps: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                steps.append(String(cString: sqlite3_column_text(stmt, 3)))
            }
            return steps
        }
        #expect(plan.contains { $0.contains("idx_cloud_files_parent") }, "plan: \(plan)")
    }

    @Test("The parent-prefix lookup lists exactly a folder's direct children, edge names included")
    func cloudChildrenEdgeCases() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let account = UUID()
        let other = UUID()
        let index = SearchIndex(path: path)
        try await index.upsertItems([
            cloudItem("/a", isDirectory: true),
            cloudItem("/a/x y.txt"),
            cloudItem("/a/Ünïcødé ✓.txt"),
            cloudItem("/a/sub", isDirectory: true),
            cloudItem("/a/sub/deep.txt"),
            cloudItem("/a b", isDirectory: true),
            cloudItem("/a b/c.txt"),
            cloudItem("/a.txt"),
            cloudItem("/ab", isDirectory: true),
            cloudItem("/ab/c.txt"),
            cloudItem("/100%_done.txt"),
        ], accountId: account)
        try await index.upsertItems([cloudItem("/a/elsewhere.txt")], accountId: other)

        let root = await index.listCloudChildren(accountId: account, parentPath: "/")
        #expect(Set(root.map(\.path)) == ["/a", "/a b", "/a.txt", "/ab", "/100%_done.txt"])
        // Folders first, then by name, as before.
        #expect(root.prefix(3).allSatisfy { $0.isDirectory })

        let a = await index.listCloudChildren(accountId: account, parentPath: "/a")
        #expect(a.map(\.path) == ["/a/sub", "/a/x y.txt", "/a/Ünïcødé ✓.txt"])
        #expect(await index.listCloudChildren(accountId: account, parentPath: "/a/").map(\.path) == a.map(\.path))
        #expect(await index.listCloudChildren(accountId: account, parentPath: "/a/sub").map(\.path) == ["/a/sub/deep.txt"])
        #expect(await index.listCloudChildren(accountId: account, parentPath: "/missing").isEmpty)
        #expect(await index.listCloudChildren(accountId: other, parentPath: "/a").map(\.path) == ["/a/elsewhere.txt"])
        await index.close()
    }

    @Test("An existing cache gets the parent-prefix index when it is opened")
    func parentIndexIsAddedToAnExistingCache() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let account = UUID()
        let index = SearchIndex(path: path)
        try await index.upsertItems([cloudItem("/a", isDirectory: true), cloudItem("/a/b.txt")], accountId: account)
        await index.close()
        try withConnection(path) { #expect(exec($0, "DROP INDEX idx_cloud_files_parent") == SQLITE_OK) }

        let reopened = SearchIndex(path: path)
        #expect(await reopened.listCloudChildren(accountId: account, parentPath: "/a").map(\.path) == ["/a/b.txt"])
        await reopened.close()
        #expect(try withConnection(path) { scalar($0, "SELECT name FROM sqlite_master WHERE name = 'idx_cloud_files_parent'") } != nil)
    }

    // MARK: - Drives' name index

    @Test("Re-indexing or dropping one drive leaves the others searchable")
    func replacingOrDroppingOneDrive() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        try await index.replaceFiles(sourceId: "vol:1", kind: "drive-external", displayName: "One", files: [driveFile("vol:1", "/a/invoice.pdf")])
        try await index.replaceFiles(sourceId: "vol:2", kind: "drive-external", displayName: "Two", files: [driveFile("vol:2", "/b/invoice.pdf")])
        try await index.replaceFiles(sourceId: "vol:1", kind: "drive-external", displayName: "One", files: [driveFile("vol:1", "/a/receipt.pdf")])

        #expect(await index.searchIndexed(query: "invoice").map(\.path) == ["/b/invoice.pdf"])
        #expect(await index.searchIndexed(query: "receipt").map(\.path) == ["/a/receipt.pdf"])

        await index.dropSource(sourceId: "vol:2")
        #expect(await index.searchIndexed(query: "invoice").isEmpty)
        #expect(await index.searchIndexed(query: "receipt").count == 1)

        // The two cloud-account removals take their rows out the same way.
        let orphan = UUID()
        try await index.replaceFiles(sourceId: orphan.uuidString, kind: "cloud", displayName: "Gone", files: [driveFile(orphan.uuidString, "/c/receipt.txt")])
        #expect(await index.searchIndexed(query: "receipt").count == 2)
        await index.purgeOrphanCloudSources(keepAccountIds: [])
        #expect(await index.searchIndexed(query: "receipt").map(\.path) == ["/a/receipt.pdf"])
        let cloud = UUID()
        try await index.replaceFiles(sourceId: cloud.uuidString, kind: "cloud", displayName: "C", files: [driveFile(cloud.uuidString, "/c/receipt.txt")])
        await index.dropIndexedCloudSource(accountId: cloud)
        #expect(await index.searchIndexed(query: "receipt").map(\.path) == ["/a/receipt.pdf"])
        await index.close()
        #expect(try ftsIntegrity(path))

        let wiped = SearchIndex(path: path)
        await wiped.wipeAll()
        #expect(await wiped.searchIndexed(query: "receipt").isEmpty)
        await wiped.close()
        #expect(try ftsIntegrity(path))
    }

    @Test("A drive name index written by an earlier version is migrated on open")
    func oldDriveNameIndexIsMigrated() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        try await index.replaceFiles(sourceId: "vol:1", kind: "drive-external", displayName: "Disk", files: [driveFile("vol:1", "/old/holiday.jpg")])
        try await index.replaceFiles(sourceId: "vol:2", kind: "drive-external", displayName: "Other", files: [driveFile("vol:2", "/x/holiday plan.txt")])
        await index.close()
        try downgradeToOldDriveNameIndex(path)
        #expect(try ftsDefinition(path)?.contains("content=") == false)

        let next = SearchIndex(path: path)
        #expect(await Set(next.searchIndexed(query: "holiday").map(\.path)) == ["/old/holiday.jpg", "/x/holiday plan.txt"])
        try await next.replaceFiles(sourceId: "vol:1", kind: "drive-external", displayName: "Disk", files: [driveFile("vol:1", "/new/beach.jpg")])
        #expect(await next.searchIndexed(query: "holiday").map(\.path) == ["/x/holiday plan.txt"])
        #expect(await next.searchIndexed(query: "beach").count == 1)
        await next.close()

        #expect(try ftsDefinition(path)?.contains("content=") == true)
        #expect(try ftsIntegrity(path))
    }

    @Test("A migration that fails part way leaves the old index as it was, and runs again next time")
    func failedMigrationKeepsTheOldIndex() async throws {
        let path = temporaryIndexPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let index = SearchIndex(path: path)
        try await index.replaceFiles(sourceId: "vol:1", kind: "drive-external", displayName: "Disk", files: [driveFile("vol:1", "/old/holiday.jpg")])
        await index.close()
        try downgradeToOldDriveNameIndex(path)

        // Every step of the migration, then one that fails: as a launch cut
        // off before the commit.
        try withConnection(path) { db in
            #expect(throws: SearchIndex.SearchIndexError.self) {
                try SearchIndex.createDriveNameIndex(db, migration: SearchIndex.indexedFilesFTSMigration + ["SELECT * FROM no_such_table"])
            }
            #expect(scalar(db, "SELECT sql FROM sqlite_master WHERE name = 'indexed_files_fts'")?.contains("content=") == false)
            #expect(scalar(db, "SELECT path FROM indexed_files_fts WHERE indexed_files_fts MATCH 'holiday*'") == "/old/holiday.jpg")
        }

        let next = SearchIndex(path: path)
        #expect(await next.searchIndexed(query: "holiday").map(\.path) == ["/old/holiday.jpg"])
        await next.close()
        #expect(try ftsDefinition(path)?.contains("content=") == true)
        #expect(try ftsIntegrity(path))
    }
}
