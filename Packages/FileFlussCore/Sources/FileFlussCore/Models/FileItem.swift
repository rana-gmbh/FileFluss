import Foundation
import UniformTypeIdentifiers

public struct FileItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let modificationDate: Date
    public let creationDate: Date
    public let isHidden: Bool
    public let isSymlink: Bool
    public let contentType: UTType?

    public init(url: URL) {
        let keys: Set<URLResourceKey> = [
            .nameKey, .isDirectoryKey, .fileSizeKey, .totalFileSizeKey,
            .contentModificationDateKey, .creationDateKey, .isHiddenKey,
            .isSymbolicLinkKey, .contentTypeKey
        ]
        let values = (try? url.resourceValues(forKeys: keys)) ?? URLResourceValues()
        self.init(url: url, resourceValues: values)
    }

    public init(url: URL, resourceValues: URLResourceValues) {
        self.id = url.path()
        self.url = url
        self.name = resourceValues.name ?? url.lastPathComponent
        self.isDirectory = resourceValues.isDirectory ?? false
        self.size = Int64(resourceValues.totalFileSize ?? resourceValues.fileSize ?? 0)
        self.modificationDate = resourceValues.contentModificationDate ?? .distantPast
        self.creationDate = resourceValues.creationDate ?? .distantPast
        self.isHidden = resourceValues.isHidden ?? false
        self.isSymlink = resourceValues.isSymbolicLink ?? false
        self.contentType = resourceValues.contentType
    }

    /// Builds an item whose metadata comes from somewhere other than the
    /// file system.
    ///
    /// Used for the rows inside an archive: those have a name, a size and a
    /// date, but no file on disk until the user asks for one, so there are no
    /// `URLResourceValues` to read. `url` is the path the item *would* have —
    /// `…/photos.zip/holiday/beach.jpg` — which is what makes the breadcrumb,
    /// the history and the selection work unchanged. Nothing may assume such
    /// a URL exists; the panel materialises the entry before acting on it.
    public init(
        url: URL,
        name: String,
        isDirectory: Bool,
        size: Int64,
        modificationDate: Date,
        creationDate: Date = .distantPast,
        isHidden: Bool = false,
        isSymlink: Bool = false,
        contentType: UTType? = nil
    ) {
        self.id = url.path()
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modificationDate = modificationDate
        self.creationDate = creationDate
        self.isHidden = isHidden
        self.isSymlink = isSymlink
        self.contentType = contentType
    }

    /// An application bundle (`.app`): a folder on disk, but a program to the
    /// user. Opening one launches it, as in Finder; its contents are reached
    /// with Show Package Contents. Read from the content type the listing
    /// already fetched, so it costs no extra disk access. Rows inside an
    /// archive have no content type and so are never applications.
    public var isApplicationBundle: Bool {
        isDirectory && contentType?.conforms(to: .applicationBundle) == true
    }

    public var icon: String {
        if isDirectory {
            return "folder.fill"
        }
        guard let contentType else { return "doc" }
        if contentType.conforms(to: .image) { return "photo" }
        if contentType.conforms(to: .movie) { return "film" }
        if contentType.conforms(to: .audio) { return "music.note" }
        if contentType.conforms(to: .pdf) { return "doc.richtext" }
        if contentType.conforms(to: .sourceCode) { return "chevron.left.forwardslash.chevron.right" }
        if contentType.conforms(to: .archive) { return "doc.zipper" }
        if contentType.conforms(to: .text) { return "doc.text" }
        return "doc"
    }

    public var formattedSize: String {
        if isDirectory { return "--" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    public var formattedDate: String {
        Self.dateFormatter.string(from: modificationDate)
    }

    public var formattedCreationDate: String {
        if creationDate == .distantPast { return "--" }
        return Self.dateFormatter.string(from: creationDate)
    }

    public var kind: String {
        if isDirectory { return L10n.text("Folder") }
        if let contentType, let description = contentType.localizedDescription {
            return description
        }
        let ext = url.pathExtension
        return ext.isEmpty ? L10n.text("Document") : ext.uppercased()
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
}
