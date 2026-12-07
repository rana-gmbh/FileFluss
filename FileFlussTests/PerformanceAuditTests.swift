import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

// MARK: - Archive tools (M21, M24)

@Suite("Archive tool plumbing")
struct ArchiveToolPlumbingTests {

    @Test("Only the last 2 KB of a tool's output is kept")
    func outputTailIsBounded() {
        var tail = ToolOutputTail()
        let line = Data(String(repeating: "x", count: 1023).utf8) + Data("\n".utf8)
        for _ in 0..<1_000 { tail.append(line) }
        tail.append(Data("the end\n".utf8))

        #expect(tail.heldBytes <= ToolOutputTail.shownBytes * 4)
        #expect(tail.shown.count == ToolOutputTail.shownBytes)
        #expect(String(decoding: tail.shown, as: UTF8.self).hasSuffix("the end\n"))
    }

    @Test("Short output is kept whole")
    func shortOutputIsKept() {
        var tail = ToolOutputTail()
        tail.append(Data("zip error: Nothing to do!\n".utf8))
        #expect(String(decoding: tail.shown, as: UTF8.self) == "zip error: Nothing to do!\n")
    }

    @Test("Lines are split across reads, empty ones dropped")
    func linesAcrossChunks() {
        var lines = ToolOutputLines()
        #expect(lines.feed(Data("  adding: a.txt\n  add".utf8)) == ["  adding: a.txt"])
        #expect(lines.feed(Data("ing: b.txt\n\n".utf8)) == ["  adding: b.txt"])
        #expect(lines.feed(Data("a\nb\nc".utf8)) == ["a", "b"])
        #expect(lines.feed(Data("\n".utf8)) == ["c"])
    }

    @Test("A character split between two reads arrives whole")
    func splitCharacter() {
        var lines = ToolOutputLines()
        let bytes = Array("a Übersicht.txt\n".utf8)
        // Cut inside the two bytes of "Ü".
        #expect(lines.feed(Data(bytes[0..<3])) == [])
        #expect(lines.feed(Data(bytes[3...])) == ["a Übersicht.txt"])
    }

    @Test("Output without newlines is passed on rather than held for ever")
    func noNewlines() {
        var lines = ToolOutputLines()
        let chunk = Data(repeating: UInt8(ascii: "."), count: ToolOutputLines.maxPendingBytes / 2)
        #expect(lines.feed(chunk) == [])
        #expect(lines.feed(chunk) == [])
        let flushed = lines.feed(chunk)
        #expect(flushed.count == 1)
        #expect(flushed.first?.count == chunk.count * 3)
    }

    @Test("A cancel before launch stops the tool from starting, and doesn't crash")
    func cancelBeforeLaunch() {
        let box = ArchiveService.ToolProcess()
        box.interrupt()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        #expect(throws: CancellationError.self) { try box.launch(process) }
        #expect(!process.isRunning)
    }

    @Test("A cancel after launch interrupts the tool")
    func cancelAfterLaunch() throws {
        let box = ArchiveService.ToolProcess()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["5"]
        try box.launch(process)
        box.interrupt()
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
    }

    @Test("A failed tar leaves no truncated archive behind")
    func failedArchiveIsRemoved() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussArchiveFail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        await #expect(throws: (any Error).self) {
            _ = try await ArchiveService.createArchive(
                names: ["no-such-item"],
                in: folder,
                archiveName: "Broken.tar.gz",
                format: .tarGzip
            )
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Broken.tar.gz").path))
    }
}

// MARK: - Conflict counts (M5)

@Suite("Conflict counting")
struct ConflictCountTests {

    @Test("Names are matched the way the default volume compares them")
    func foldedNames() {
        let taken: Set<String> = ["Report.PDF", "Cafe\u{301}.txt"].reduce(into: []) {
            $0.insert(FileManagerViewModel.conflictKey($1))
        }
        #expect(FileManagerViewModel.conflictCount(of: ["report.pdf", "Café.txt", "other.txt"], in: taken) == 2)
        #expect(FileManagerViewModel.conflictCount(of: [String](), in: taken) == 0)
    }

    @Test("One listing gives what's in a folder")
    func takenNames() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussConflicts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("A.txt"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Sub"), withIntermediateDirectories: true)

        let taken = await FileManagerViewModel.takenNames(in: folder)
        #expect(FileManagerViewModel.conflictCount(of: ["a.txt", "sub", "b.txt"], in: taken) == 2)
    }
}

// MARK: - Duplicates (M27)

@MainActor
@Suite("Visible duplicate groups")
struct VisibleDuplicateGroupsTests {

    private func group(_ name: String, size: Int64, confidence: DuplicateConfidence = .identical) -> DuplicateGroup {
        let entry = { (path: String) in
            DuplicateEntry(
                location: .local, locationName: "This Mac", path: path,
                name: name, size: size, modificationDate: nil,
                hashes: [], isReadableLocally: true
            )
        }
        return DuplicateGroup(size: size, confidence: confidence, members: [entry("/a/\(name)"), entry("/b/\(name)")])
    }

    @Test("Worked out once per change of what it depends on")
    func memoised() {
        let memo = DuplicateDetector.VisibleGroupsMemo()
        let groups = [group("big", size: 5_000), group("small", size: 10), group("maybe", size: 900, confidence: .likely)]

        let first = memo.groups(groups, version: 1, minimumSize: 0, includeLikely: true, order: .largestFirst)
        _ = memo.groups(groups, version: 1, minimumSize: 0, includeLikely: true, order: .largestFirst)
        #expect(memo.computations == 1)
        #expect(first.map(\.name) == ["big", "maybe", "small"])

        let filtered = memo.groups(groups, version: 1, minimumSize: 100, includeLikely: false, order: .largestFirst)
        #expect(memo.computations == 2)
        #expect(filtered.map(\.name) == ["big"])

        let changed = memo.groups([group("new", size: 1)], version: 2, minimumSize: 0, includeLikely: false, order: .largestFirst)
        #expect(memo.computations == 3)
        #expect(changed.map(\.name) == ["new"])
    }
}

// MARK: - Search popup (H8)

@MainActor
@Suite("Search result grouping")
struct SearchResultGroupingTests {

    private func local(_ name: String) -> SearchResultItem {
        .local(FileItem(
            url: URL(fileURLWithPath: "/tmp/search-test/\(name)"), name: name,
            isDirectory: false, size: 1, modificationDate: .distantPast
        ))
    }

    @Test("Groups and filters follow the results as they stream in")
    func cachesFollowResults() {
        let vm = SearchViewModel()
        let account = UUID()
        vm.results = [local("a.txt")]
        #expect(vm.groupedResults.map(\.items.count) == [1])
        #expect(vm.availableSources.count == 2)

        let cloudItem = CloudFileItem(id: "/b.txt", name: "b.txt", path: "/b.txt", isDirectory: false, size: 1, modificationDate: .distantPast, checksum: nil)
        vm.results.append(contentsOf: [local("c.txt"), .cloud(cloudItem, accountId: account, accountName: "Drive")])
        #expect(vm.groupedResults.map(\.items.count) == [2, 1])
        #expect(vm.availableSources.count == 3)
        #expect(vm.filteredResults.count == 3)

        vm.sourceFilter = .cloud(account)
        #expect(vm.filteredResults.count == 1)
        #expect(vm.groupedResults.map(\.source) == ["Drive"])

        vm.results = []
        #expect(vm.groupedResults.isEmpty)
        #expect(vm.availableSources.count == 1)
    }
}

// MARK: - Storage scan (H7)

@MainActor
@Suite("Storage scan")
struct StorageScanSupersedeTests {

    @Test("A slow rebuild pushes the next one back by four times its duration")
    func slowRebuildBacksOff() {
        let builtAt = Date(timeIntervalSinceReferenceDate: 10)

        // A quick build keeps the fixed interval, counted from when it finished.
        #expect(StorageScanner.nextPartialDue(builtAt: builtAt, buildDuration: 0.1)
            == Date(timeIntervalSinceReferenceDate: 10.75))

        // A 2 s build (a big source) waits 8 s, not 0.75 s: the walk keeps
        // four fifths of the time.
        #expect(StorageScanner.nextPartialDue(builtAt: builtAt, buildDuration: 2)
            == Date(timeIntervalSinceReferenceDate: 18))
    }

    @Test("A scan that has been superseded doesn't overwrite the new one")
    func supersededScan() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileFlussScan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("First", isDirectory: true)
        let second = base.appendingPathComponent("Second", isDirectory: true)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for index in 0..<2_000 {
            try Data(count: 10).write(to: first.appendingPathComponent("f\(index).bin"))
        }
        try Data(count: 7).write(to: second.appendingPathComponent("only.bin"))

        let scanner = StorageScanner()
        scanner.scan(.local(url: first))
        scanner.scan(.local(url: second))

        for _ in 0..<500 where scanner.isScanning || scanner.report == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Give the first walk time to finish too, had it gone on.
        try await Task.sleep(for: .milliseconds(200))

        #expect(!scanner.isScanning)
        #expect(scanner.report?.root.name == "Second")
        #expect(scanner.report?.fileCount == 1)
        #expect(scanner.report?.wasCancelled == false)
    }
}
