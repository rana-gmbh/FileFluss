import Testing
import Foundation
@testable import FileFluss

/// Closing the search window stops a running search rather than walking every
/// drive and account for nobody; reopening it runs the search again. Results
/// already complete survive the close.
@MainActor
@Suite("Search window close and reopen")
struct SearchSuspendTests {

    private func makeFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("search-suspend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("alpha.txt"))
        try Data("x".utf8).write(to: root.appendingPathComponent("beta.txt"))
        return root
    }

    private func run(_ vm: SearchViewModel, in root: URL, debounce: Bool = true) {
        vm.performSearch(
            localDirectory: nil,
            allAccounts: [],
            extraLocalRoots: [(url: root, name: "Disk")],
            debounce: debounce
        )
    }

    private func waitForCompletion(_ vm: SearchViewModel) async throws {
        for _ in 0..<500 {
            if case .complete = vm.status { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("the search never completed: \(vm.status)")
    }

    @Test("A running search stops when the window closes and runs again when it opens")
    func runningSearchStopsAndReruns() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let vm = SearchViewModel()
        vm.searchText = "alpha"

        run(vm, in: root)
        vm.suspend()
        try await Task.sleep(for: .milliseconds(400))
        #expect(vm.results.isEmpty)
        if case .complete = vm.status { Issue.record("a stopped search must not report itself complete") }

        // Asked for again while closed: it waits too.
        run(vm, in: root, debounce: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(vm.results.isEmpty)

        #expect(vm.resume())
        run(vm, in: root, debounce: false)
        try await waitForCompletion(vm)
        #expect(vm.results.map(\.name) == ["alpha.txt"])
        // Resuming consumed the rerun.
        #expect(!vm.resume())
    }

    @Test("Finished results survive closing and reopening the window")
    func finishedResultsSurvive() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let vm = SearchViewModel()
        vm.searchText = "beta"
        run(vm, in: root, debounce: false)
        try await waitForCompletion(vm)
        #expect(vm.results.map(\.name) == ["beta.txt"])

        vm.suspend()
        #expect(!vm.resume())
        #expect(vm.results.map(\.name) == ["beta.txt"])
        #expect(vm.status == .complete(resultCount: 1))
    }
}
