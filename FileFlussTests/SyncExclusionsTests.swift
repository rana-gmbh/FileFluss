import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// Names the user left out of syncing: never copied, never replaced, never
/// deleted, on either side.
@Suite("Sync exclusions")
struct SyncExclusionsTests {

    private func file(_ path: String, mod: TimeInterval = 1_000, size: Int64 = 1) -> SyncEntry {
        SyncEntry(relativePath: path, isDirectory: false, size: size, modificationDate: Date(timeIntervalSince1970: mod))
    }

    private func folder(_ path: String) -> SyncEntry {
        SyncEntry(relativePath: path, isDirectory: true, size: 0, modificationDate: Date(timeIntervalSince1970: 1_000))
    }

    // MARK: - Matching

    @Test("Wildcards, case and Unicode form")
    func matching() {
        let rules = SyncExclusions(patterns: ["*.tmp", "~$*", "Thumbs.db", "file?.log", "Café"])
        #expect(rules.excludes(name: "report.TMP"))
        #expect(rules.excludes(name: ".tmp"))
        #expect(!rules.excludes(name: "report.tmpx"))
        #expect(rules.excludes(name: "~$Budget.xlsx"))
        #expect(rules.excludes(name: "thumbs.DB"))
        #expect(!rules.excludes(name: "Thumbs.db.bak"))
        #expect(rules.excludes(name: "file1.log"))
        #expect(!rules.excludes(name: "file12.log"))
        #expect(rules.excludes(name: "Cafe\u{301}"))
        #expect(SyncExclusions(patterns: ["*a*b*c"]).excludes(name: "xxaxxbxxbxxc"))
        #expect(!SyncExclusions(patterns: ["*a*b*c"]).excludes(name: "xxaxxbxxbxx"))
    }

    @Test("A folder's name leaves out everything inside it")
    func pathComponents() {
        let rules = SyncExclusions(patterns: ["node_modules"])
        #expect(rules.excludes(relativePath: "app/node_modules/lib/index.js"))
        #expect(!rules.excludes(relativePath: "app/node_modules_old/index.js"))
    }

    @Test("Patterns are trimmed, blanks, paths and repeats dropped")
    func normalisation() {
        let rules = SyncExclusions(patterns: [" a.txt ", "", "A.TXT", "dir/x", "b"])
        #expect(rules.patterns == ["a.txt", "b"])
    }

    @Test("Split reports the item that matched, not what's inside it")
    func split() {
        let rules = SyncExclusions(patterns: ["Cache"])
        let (kept, excluded) = rules.split([folder("Cache"), file("Cache/a"), folder("Docs"), file("Docs/Cache"), file("Docs/b")])
        #expect(kept.map(\.relativePath) == ["Docs", "Docs/b"])
        #expect(excluded == ["Cache", "Docs/Cache"])
    }

    // MARK: - Planning

    @Test("Mirror neither copies nor deletes an excluded name")
    func mirrorLeavesExcludedAlone() async {
        let rules = SyncExclusions(patterns: ["Thumbs.db", "*.tmp"])
        let plan = await SyncPlanner().plan(
            sourceEntries: [file("a.txt"), file("Thumbs.db"), file("sub/draft.tmp")],
            destEntries: [file("desktop.ini"), file("x.tmp"), folder("sub"), file("sub/Thumbs.db", mod: 5)],
            mode: .mirror, direction: .leftToRight, sourceIsCloud: true, destIsCloud: false,
            exclusions: rules
        )
        #expect(plan.operations.contains(.add(relativePath: "a.txt", isDirectory: false, bytes: 1)))
        #expect(plan.operations.contains(.delete(relativePath: "desktop.ini", isDirectory: false, bytes: 1)))
        let touched = plan.operations.map { op -> String in
            switch op {
            case .add(let path, _, _, _), .replace(let path, _, _), .delete(let path, _, _): return path
            case .addRenamed(_, let dest, _): return dest
            }
        }
        #expect(!touched.contains { $0.hasSuffix("Thumbs.db") || $0.hasSuffix(".tmp") })
    }

    @Test("A renamed copy never takes an excluded name")
    func renamedCopySkipsExcludedName() async {
        let rules = SyncExclusions(patterns: ["notes (2).txt"])
        let plan = await SyncPlanner().plan(
            sourceEntries: [file("notes.txt", mod: 9_000)],
            destEntries: [file("notes.txt"), file("notes (2).txt")],
            mode: .additive, direction: .leftToRight, sourceIsCloud: true, destIsCloud: false,
            exclusions: rules
        )
        #expect(plan.operations == [.addRenamed(sourceRelativePath: "notes.txt", destRelativePath: "notes (3).txt", bytes: 1)])
    }

    // MARK: - Scanning

    @Test("A local scan leaves excluded items out and doesn't enter excluded folders")
    func localScan() async throws {
        let root = try temporaryFolder()
        try write("a", to: root.appendingPathComponent("keep.txt"))
        try write("b", to: root.appendingPathComponent("Thumbs.db"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("build/deep"), withIntermediateDirectories: true)
        try write("c", to: root.appendingPathComponent("build/deep/out.o"))
        // Unreadable, but excluded: it must not stop the scan.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.appendingPathComponent("build").path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("build").path) }

        let scan = try await SyncPlanner().scan(.local(root), excluding: SyncExclusions(patterns: ["thumbs.db", "build"]))
        #expect(scan.entries.map(\.relativePath) == ["keep.txt"])
        #expect(Set(scan.excludedPaths) == ["Thumbs.db", "build"])
    }

    // MARK: - Store

    @MainActor
    @Test("The store starts with the defaults and keeps an emptied list empty")
    func storeDefaults() throws {
        let suite = "SyncExclusionsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SyncExclusionStore(defaults: defaults)
        #expect(store.patterns == SyncExclusions.defaultPatterns)
        for pattern in store.patterns { store.remove(pattern) }
        #expect(SyncExclusionStore(defaults: defaults).patterns.isEmpty)
        store.restoreDefaults()
        #expect(SyncExclusionStore(defaults: defaults).patterns == SyncExclusions.defaultPatterns)
    }

    @MainActor
    @Test("The context menu excludes by name and lifts only exact names")
    func storeMenu() throws {
        let suite = "SyncExclusionsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["*.tmp"], forKey: SyncExclusionStore.storageKey)
        let store = SyncExclusionStore(defaults: defaults)

        #expect(store.menuState(for: ["a.txt"]) == .canExclude)
        store.exclude(names: ["a.txt", "b.tmp"])
        #expect(store.patterns == ["*.tmp", "a.txt"])
        #expect(store.menuState(for: ["A.TXT"]) == .canInclude)
        #expect(store.menuState(for: ["b.tmp"]) == .excludedByPattern)
        #expect(store.menuState(for: ["a.txt", "c.txt"]) == .canExclude)
        store.include(names: ["a.txt"])
        #expect(store.patterns == ["*.tmp"])
    }
}
