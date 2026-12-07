import Testing
import Foundation
@testable import FileFlussCore

/// Putting a downloaded or copied file in place without losing the old one,
/// and without leaving a full-size staging file behind when it can't be.
@Suite("Placing downloads and copies")
struct FilePlacementTests {

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilePlacementTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func contents(of folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    @Test("A download that can't be placed takes its staging file with it")
    func placeDownloadRemovesStagingOnFailure() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let staging = folder.appendingPathComponent("dl-staging")
        try Data("downloaded".utf8).write(to: staging)
        // The destination's folder doesn't exist, so the move fails.
        let destination = folder.appendingPathComponent("missing/file.txt")

        #expect(throws: (any Error).self) {
            try FileSystemService.placeDownload(from: staging, at: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(contents(of: folder).isEmpty)
    }

    @Test("A placed download replaces the old file and leaves nothing beside it")
    func placeDownloadReplaces() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let staging = folder.appendingPathComponent("dl-staging")
        try Data("new".utf8).write(to: staging)
        let destination = folder.appendingPathComponent("file.txt")
        try Data("old".utf8).write(to: destination)

        try FileSystemService.placeDownload(from: staging, at: destination)

        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
        #expect(contents(of: folder) == ["file.txt"])
    }

    @Test("A copy that fails keeps the old destination and leaves no part file")
    func placeCopyKeepsOldOnFailure() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("file.txt")
        try Data("old".utf8).write(to: destination)
        let missingSource = folder.appendingPathComponent("no-such-source.txt")

        #expect(throws: (any Error).self) {
            try FileSystemService.placeCopy(of: missingSource, at: destination)
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
        #expect(contents(of: folder) == ["file.txt"])
    }

    @Test("A copy replaces the destination and keeps the source")
    func placeCopyReplaces() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.txt")
        try Data("new".utf8).write(to: source)
        let destination = folder.appendingPathComponent("file.txt")
        try Data("old".utf8).write(to: destination)

        try FileSystemService.placeCopy(of: source, at: destination)

        #expect(try String(contentsOf: destination, encoding: .utf8) == "new")
        #expect(try String(contentsOf: source, encoding: .utf8) == "new")
        #expect(contents(of: folder) == ["file.txt", "source.txt"])
    }
}
