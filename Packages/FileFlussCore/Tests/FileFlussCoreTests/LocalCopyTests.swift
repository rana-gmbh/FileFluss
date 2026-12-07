import Testing
import Foundation
import os
@testable import FileFlussCore

/// Copies on this Mac, made with copyfile(3): bytes are reported, a cancel
/// stops mid-file, and neither a cancel nor a failure leaves a partial item.
@Suite("Local copies report bytes and leave nothing half-copied")
struct LocalCopyTests {

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalCopyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func contents(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Bytes that aren't all zeros, so nothing can treat the file as sparse.
    private func writeFile(_ url: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { buffer in
            for index in stride(from: 0, to: buffer.count, by: 4096) { buffer[index] = UInt8(truncatingIfNeeded: index / 4096 + 1) }
        }
        try data.write(to: url)
    }

    private func makeTree(in folder: URL) throws -> (url: URL, bytes: Int64) {
        let tree = folder.appendingPathComponent("Tree", isDirectory: true)
        try writeFile(tree.appendingPathComponent("a.bin"), bytes: 3_000_000)
        try writeFile(tree.appendingPathComponent("sub/b.bin"), bytes: 12_345)
        try writeFile(tree.appendingPathComponent("sub/deeper/c.bin"), bytes: 1)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "a.bin")
        return (tree, 3_000_000 + 12_345 + 1)
    }

    private final class Counter: Sendable {
        private let total = OSAllocatedUnfairLock(initialState: Int64(0))
        var value: Int64 { total.withLock { $0 } }
        func add(_ bytes: Int64) { total.withLock { $0 += bytes } }
    }

    @Test("A folder copy reports every byte, cloned or copied", arguments: [true, false])
    func folderProgressReachesTotal(allowClone: Bool) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (tree, bytes) = try makeTree(in: folder)
        let target = folder.appendingPathComponent("Copy")
        let counter = Counter()

        try await FileSystemService.shared.copyItem(from: tree, to: target, onBytes: { counter.add($0) }, allowClone: allowClone)

        #expect(counter.value == bytes)
        let copied = try FileManager.default.subpathsOfDirectory(atPath: target.path).sorted()
        #expect(copied == ["a.bin", "empty", "link", "sub", "sub/b.bin", "sub/deeper", "sub/deeper/c.bin"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.appendingPathComponent("link").path) == "a.bin")
        #expect(FileManager.default.contentsEqual(atPath: tree.appendingPathComponent("a.bin").path, andPath: target.appendingPathComponent("a.bin").path))
        #expect(contents(of: folder) == ["Copy", "Tree"])
    }

    @Test("A single file copy reports its size, cloned or copied", arguments: [true, false])
    func fileProgressReachesSize(allowClone: Bool) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("big.bin")
        try writeFile(source, bytes: 5_000_000)
        let counter = Counter()

        try await FileSystemService.shared.copyItem(from: source, to: folder.appendingPathComponent("copy.bin"), onBytes: { counter.add($0) }, allowClone: allowClone)

        #expect(counter.value == 5_000_000)
        #expect(contents(of: folder) == ["big.bin", "copy.bin"])
    }

    @Test("Extended attributes and the modification date go along")
    func extendedAttributesSurvive() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (tree, _) = try makeTree(in: folder)
        let file = tree.appendingPathComponent("sub/b.bin")
        #expect(setxattr(file.path, "com.rana.test", "tagged", 6, 0, 0) == 0)
        #expect(setxattr(tree.path, "com.rana.folder", "yes", 3, 0, 0) == 0)
        let date = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)

        for allowClone in [true, false] {
            let target = folder.appendingPathComponent("Copy-\(allowClone)")
            try await FileSystemService.shared.copyItem(from: tree, to: target, onBytes: nil, allowClone: allowClone)
            let copiedFile = target.appendingPathComponent("sub/b.bin")
            #expect(FileSystemService.extendedAttribute("com.rana.test", ofPath: copiedFile.path) == "tagged")
            #expect(FileSystemService.extendedAttribute("com.rana.folder", ofPath: target.path) == "yes")
            let copiedDate = try FileManager.default.attributesOfItem(atPath: copiedFile.path)[.modificationDate] as? Date
            #expect(copiedDate == date)
        }
    }

    /// Holds the copy at its first chunk until the test has cancelled it,
    /// so "mid-file" is certain rather than a race against a fast disk.
    private final class Gate: Sendable {
        private let first = OSAllocatedUnfairLock(initialState: true)
        let started = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        private let reported = OSAllocatedUnfairLock(initialState: Int64(0))
        var bytes: Int64 { reported.withLock { $0 } }

        func onBytes(_ delta: Int64) {
            reported.withLock { $0 += delta }
            if first.withLock({ isFirst in defer { isFirst = false }; return isFirst }) {
                started.signal()
                proceed.wait()
            }
        }

        func waitUntilStarted() async {
            let started = self.started
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    started.wait()
                    continuation.resume()
                }
            }
        }
    }

    @Test("Cancelling mid-file leaves no partial file")
    func cancelMidFile() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("big.bin")
        try writeFile(source, bytes: 16_000_000)
        let target = folder.appendingPathComponent("copy.bin")
        let gate = Gate()

        let task = Task {
            try await FileSystemService.shared.copyItem(from: source, to: target, onBytes: { gate.onBytes($0) }, allowClone: false)
        }
        await gate.waitUntilStarted()
        task.cancel()
        gate.proceed.signal()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(gate.bytes > 0 && gate.bytes < 16_000_000)
        #expect(contents(of: folder) == ["big.bin"])
    }

    @Test("Cancelling a folder copy mid-file removes the whole partial folder")
    func cancelMidFolder() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tree = folder.appendingPathComponent("Tree", isDirectory: true)
        try writeFile(tree.appendingPathComponent("first/small.bin"), bytes: 10)
        try writeFile(tree.appendingPathComponent("second/big.bin"), bytes: 16_000_000)
        let gate = Gate()

        let task = Task {
            try await FileSystemService.shared.copyItem(from: tree, to: folder.appendingPathComponent("Copy"), onBytes: { gate.onBytes($0) }, allowClone: false)
        }
        await gate.waitUntilStarted()
        task.cancel()
        gate.proceed.signal()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(contents(of: folder) == ["Tree"])
    }

    @Test("Cancelling a Replace mid-file keeps the file that was there")
    func cancelledReplaceKeepsOriginal() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source/report.bin")
        try writeFile(source, bytes: 16_000_000)
        let existing = folder.appendingPathComponent("report.bin")
        try Data("the original".utf8).write(to: existing)
        let gate = Gate()

        let task = Task {
            try await FileSystemService.shared.replaceItem(at: existing, withCopyOf: source, onBytes: { gate.onBytes($0) }, allowClone: false)
        }
        await gate.waitUntilStarted()
        task.cancel()
        gate.proceed.signal()

        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "the original")
        #expect(contents(of: folder) == ["report.bin", "source"])
    }

    @Test("A folder that fails part way leaves nothing behind")
    func failedFolderCopyLeavesNothing() async throws {
        let folder = try makeFolder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.appendingPathComponent("Tree/z-locked.bin").path)
            try? FileManager.default.removeItem(at: folder)
        }
        let tree = folder.appendingPathComponent("Tree", isDirectory: true)
        try writeFile(tree.appendingPathComponent("a-fine.bin"), bytes: 1000)
        let locked = tree.appendingPathComponent("z-locked.bin")
        try writeFile(locked, bytes: 1000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        try #require(!FileManager.default.isReadableFile(atPath: locked.path), "the test can't run as root")

        await #expect(throws: (any Error).self) {
            try await FileSystemService.shared.copyItem(from: tree, to: folder.appendingPathComponent("Copy"), onBytes: nil, allowClone: false)
        }
        #expect(contents(of: folder) == ["Tree"])
    }

    @Test("A copy never replaces something already at the destination")
    func copyRefusesExistingDestination() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a.txt")
        try Data("new".utf8).write(to: source)
        let existing = folder.appendingPathComponent("b.txt")
        try Data("keep me".utf8).write(to: existing)

        await #expect(throws: (any Error).self) {
            try await FileSystemService.shared.copyItem(from: source, to: existing)
        }
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep me")
        #expect(contents(of: folder) == ["a.txt", "b.txt"])
    }

    @Test("A Replace by copy reports its bytes and swaps the file in")
    func replaceReportsBytes() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source/report.bin")
        try writeFile(source, bytes: 2_000_000)
        let existing = folder.appendingPathComponent("report.bin")
        try Data("old".utf8).write(to: existing)
        let counter = Counter()

        try await FileSystemService.shared.replaceItem(at: existing, withCopyOf: source, onBytes: { counter.add($0) })

        #expect(counter.value == 2_000_000)
        #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: existing.path))
        #expect(contents(of: folder) == ["report.bin", "source"])
    }

    @Test("A move within one volume is still a rename")
    func sameVolumeMoveIsRename() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (tree, _) = try makeTree(in: folder)
        let inode = try FileManager.default.attributesOfItem(atPath: tree.appendingPathComponent("a.bin").path)[.systemFileNumber] as? Int
        let target = folder.appendingPathComponent("Moved")
        #expect(FileSystemService.isOnSameVolume(tree, asFolderOf: target))

        try await FileSystemService.shared.moveItem(from: tree, to: target)

        let movedInode = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent("a.bin").path)[.systemFileNumber] as? Int
        #expect(inode == movedInode)
        #expect(contents(of: folder) == ["Moved"])
    }

    @Test("Copy errors read as the Cocoa errors FileManager threw")
    func errorsAreCocoaErrors() {
        let url = URL(fileURLWithPath: "/tmp/x")
        #expect((FileSystemService.fileError(ENOSPC, at: url) as? CocoaError)?.code == .fileWriteOutOfSpace)
        #expect(FileSystemService.isPermissionError(FileSystemService.fileError(EACCES, at: url)))
        #expect((FileSystemService.fileError(EIO, at: url) as? CocoaError)?.code == .fileWriteUnknown)
    }
}
