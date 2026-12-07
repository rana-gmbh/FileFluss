import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// A copy between two folders on this Mac, as the panels run it: the bar
/// measures bytes, and a cancelled copy leaves nothing at the destination.
@MainActor
@Suite("Local copies in the panels report bytes")
struct LocalCopyProgressTests {

    private func makeTree(in folder: URL) throws -> (url: URL, bytes: Int64) {
        let tree = folder.appendingPathComponent("Photos", isDirectory: true)
        try write(String(repeating: "x", count: 1234), to: tree.appendingPathComponent("trip/b.txt"))
        try Data(repeating: 7, count: 2_000_000).write(to: tree.appendingPathComponent("a.jpg"))
        return (tree, 2_000_000 + 1234)
    }

    @Test("A folder copy's bytes reach the total, and the copy is complete")
    func folderCopyReachesTotal() async throws {
        let source = try temporaryFolder()
        let destination = try temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let (tree, bytes) = try makeTree(in: source)
        let file = source.appendingPathComponent("notes.txt")
        try write("hello", to: file)

        let vm = FileManagerViewModel()
        let progress = TransferProgress(operation: "Copying", totalItems: 2)
        await vm.performCopy(items: [FileItem(url: tree), FileItem(url: file)], to: destination, progress: progress)
        progress.flushBytes()

        #expect(progress.downloadBytes == bytes + 5)
        #expect(progress.hasByteReporting)
        #expect(progress.completedCleanly)
        #expect(progress.succeededNames == ["Photos", "notes.txt"])
        #expect(read(destination.appendingPathComponent("Photos/trip/b.txt"))?.count == 1234)
        #expect(read(destination.appendingPathComponent("notes.txt")) == "hello")
    }

    @Test("The bytes a move will copy leave out what is only renamed")
    func moveOnOneVolumeCountsNothing() throws {
        let source = try temporaryFolder()
        let destination = try temporaryFolder()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: destination)
        }
        let (tree, bytes) = try makeTree(in: source)
        #expect(FileManagerViewModel.bytesToCopy([tree], into: destination, move: false) == bytes)
        #expect(FileManagerViewModel.bytesToCopy([tree], into: destination, move: true) == 0)
    }
}
