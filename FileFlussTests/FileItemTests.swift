import Testing
import Foundation
import UniformTypeIdentifiers
import FileFlussCore
@testable import FileFluss

@Suite("FileItem Tests")
struct FileItemTests {

    @Test("File item from directory URL has correct properties")
    func directoryItem() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TestDir_\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }

        let values = try url.resourceValues(forKeys: [
            .nameKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey,
            .contentModificationDateKey, .creationDateKey, .isHiddenKey,
            .isSymbolicLinkKey, .contentTypeKey
        ])
        let item = FileItem(url: url, resourceValues: values)

        #expect(item.isDirectory)
        #expect(item.icon == "folder.fill")
        #expect(item.formattedSize == "--")
        #expect(item.name == url.lastPathComponent)
        #expect(item.id == url.path())
    }

    @Test("File item from regular file has correct properties")
    func regularFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("test_\(UUID()).txt")
        let data = Data("Hello FileFluss".utf8)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let values = try url.resourceValues(forKeys: [
            .nameKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey,
            .contentModificationDateKey, .creationDateKey, .isHiddenKey,
            .isSymbolicLinkKey, .contentTypeKey
        ])
        let item = FileItem(url: url, resourceValues: values)

        #expect(!item.isDirectory)
        #expect(item.size > 0)
        #expect(item.formattedSize != "--")
        #expect(!item.formattedDate.isEmpty)
    }

    @Test("Icon returns correct SF Symbol for content types")
    func iconMapping() throws {
        let cases: [(String, String)] = [
            ("photo.png", "photo"),
            ("video.mp4", "film"),
            ("song.mp3", "music.note"),
            ("doc.pdf", "doc.richtext"),
            ("code.swift", "chevron.left.forwardslash.chevron.right"),
            ("archive.zip", "doc.zipper"),
            ("readme.txt", "doc.text"),
        ]

        for (filename, expectedIcon) in cases {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("icon_test_\(UUID())_\(filename)")
            try Data().write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let values = try url.resourceValues(forKeys: [
                .nameKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey,
                .contentModificationDateKey, .creationDateKey, .isHiddenKey,
                .isSymbolicLinkKey, .contentTypeKey
            ])
            let item = FileItem(url: url, resourceValues: values)
            #expect(item.icon == expectedIcon, "Expected \(expectedIcon) for \(filename), got \(item.icon)")
        }
    }

    @Test("An .app bundle is recognised as an application, a plain folder is not")
    func applicationBundle() throws {
        let tmp = FileManager.default.temporaryDirectory
        let app = tmp.appendingPathComponent("Test_\(UUID()).app")
        let folder = tmp.appendingPathComponent("Folder_\(UUID())")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: app)
            try? FileManager.default.removeItem(at: folder)
        }

        #expect(FileItem(url: app).isApplicationBundle)
        #expect(FileItem(url: URL(fileURLWithPath: "/System/Applications/Calculator.app")).isApplicationBundle)
        #expect(!FileItem(url: folder).isApplicationBundle)

        // A row inside an archive carries no content type, so it stays a
        // folder to step into.
        let entry = FileItem(
            url: tmp.appendingPathComponent("apps.zip/Some.app"), name: "Some.app",
            isDirectory: true, size: 0, modificationDate: .now
        )
        #expect(!entry.isApplicationBundle)
    }

    @Test("An app's own icon is drawn and then served from the cache")
    @MainActor
    func appIcon() async throws {
        let app = FileItem(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
        let cache = ThumbnailCache.shared
        let icon = await cache.appIcon(for: app.url, mtime: app.modificationDate, pointSize: 18)
        #expect(icon != nil)
        #expect(cache.cachedAppIcon(for: app.url, mtime: app.modificationDate, pointSize: 18) != nil)
        // Kept apart from the file's Quick Look thumbnail.
        #expect(cache.cached(for: app.url, mtime: app.modificationDate, size: app.size, pointSize: 18) == nil)
    }
}
