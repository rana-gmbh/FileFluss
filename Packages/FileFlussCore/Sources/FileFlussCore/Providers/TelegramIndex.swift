import Foundation
import UniformTypeIdentifiers

// How FileFluss lays out a Telegram account as folders and files.
//
// - The top level lists "Saved Messages" and every broadcast channel the
//   account created; each is a folder.
// - Inside one of them, every message with a file is a file. A file FileFluss
//   uploaded carries its path inside that chat as its caption
//   ("/Projects/2026/report.pdf"), which is what makes nested folders
//   possible: renaming or moving inside a chat only edits captions.
// - Files that came from elsewhere (no path caption) sit at the chat's top
//   level under their own file name.
// - An empty folder is kept by a tiny marker file named ".filefluss-folder"
//   whose caption is the folder's path with a trailing slash.

public struct TelegramChat: Sendable, Hashable, Codable {
    public enum Kind: Sendable, Hashable, Codable {
        case saved
        case channel(id: Int64, accessHash: Int64)
    }

    public let kind: Kind
    public var title: String

    public init(kind: Kind, title: String) {
        self.kind = kind
        self.title = title
    }

    var key: String {
        switch kind {
        case .saved: return "saved"
        case .channel(let id, _): return "c\(id)"
        }
    }
}

enum TelegramFileLocation: Sendable, Equatable {
    case document(id: Int64, accessHash: Int64, fileReference: Data, dcID: Int)
    case photo(id: Int64, accessHash: Int64, fileReference: Data, dcID: Int, sizeType: String)

    var dcID: Int {
        switch self {
        case .document(_, _, _, let dc), .photo(_, _, _, let dc, _): return dc
        }
    }
}

/// One message that carries a file.
struct TelegramMediaFile: Sendable {
    let messageID: Int32
    let date: Date
    var caption: String
    /// The document's own file name, if it has one.
    let fileName: String?
    let mimeType: String
    let size: Int64
    var location: TelegramFileLocation
    let isPhoto: Bool
}

struct TelegramIndexEntry: Sendable {
    /// Path inside the chat, "/a/b/name.ext".
    let relativePath: String
    let file: TelegramMediaFile
    var name: String { TelegramPaths.lastComponent(relativePath) }
}

enum TelegramPaths {
    /// The fixed top-level name for Saved Messages, the same in every
    /// language so that paths in sync rules keep working.
    static let savedMessagesName = "Saved Messages"
    static let folderMarkerName = ".filefluss-folder"
    static let folderMarkerContent = Data("FileFluss folder\n".utf8)
    /// Telegram's caption limit for accounts without Premium.
    static let captionLimit = 1024

    /// Splits "/Chat/a/b.txt" into ("Chat", "/a/b.txt"); the root gives nil.
    static func split(_ path: String) -> (chat: String, relative: String)? {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let first = components.first else { return nil }
        let rest = components.dropFirst()
        return (first, rest.isEmpty ? "/" : "/" + rest.joined(separator: "/"))
    }

    static func lastComponent(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }

    static func parent(_ relativePath: String) -> String {
        let components = relativePath.split(separator: "/")
        guard components.count > 1 else { return "/" }
        return "/" + components.dropLast().joined(separator: "/")
    }

    static func join(_ folder: String, _ name: String) -> String {
        folder == "/" ? "/" + name : folder + "/" + name
    }

    /// The path inside a chat a caption names, or nil when the caption is
    /// ordinary text. Folder markers end in "/".
    static func captionPath(_ caption: String) -> String? {
        guard caption.hasPrefix("/"), caption.count > 1, !caption.contains("\n"), !caption.contains("//") else { return nil }
        return caption
    }

    /// The name a file without a path caption is listed under.
    static func defaultName(for file: TelegramMediaFile) -> String {
        if let name = file.fileName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return sanitize(name)
        }
        let ext: String
        if file.isPhoto {
            ext = "jpg"
        } else {
            ext = UTType(mimeType: file.mimeType)?.preferredFilenameExtension ?? "bin"
        }
        let prefix: String
        if file.isPhoto || file.mimeType.hasPrefix("image/") {
            prefix = "photo"
        } else if file.mimeType.hasPrefix("video/") {
            prefix = "video"
        } else if file.mimeType.hasPrefix("audio/") {
            prefix = "audio"
        } else {
            prefix = "file"
        }
        return "\(prefix)_\(file.messageID).\(ext)"
    }

    /// A name usable as one path component.
    static func sanitize(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "\u{2215}")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "_" : cleaned
    }

    /// "name.ext" → "name (suffix).ext".
    static func disambiguate(_ name: String, with suffix: String) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        if ext.isEmpty || base.isEmpty { return "\(name) (\(suffix))" }
        return "\(base) (\(suffix)).\(ext)"
    }

    /// Top-level folder names: Saved Messages first, then channels by title.
    /// Titles that clash get the channel's id appended.
    static func chatNames(_ chats: [TelegramChat]) -> [(name: String, chat: TelegramChat)] {
        var result: [(String, TelegramChat)] = [(savedMessagesName, TelegramChat(kind: .saved, title: savedMessagesName))]
        let channels = chats.filter { if case .channel = $0.kind { return true }; return false }
        var counts: [String: Int] = [:]
        for chat in channels { counts[sanitize(chat.title).lowercased(), default: 0] += 1 }
        var named: [(String, TelegramChat)] = []
        for chat in channels {
            var name = sanitize(chat.title)
            if counts[name.lowercased(), default: 0] > 1 || name.lowercased() == savedMessagesName.lowercased(),
               case .channel(let id, _) = chat.kind {
                name = "\(name) (\(id))"
            }
            named.append((name, chat))
        }
        named.sort { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        result.append(contentsOf: named)
        return result
    }
}

/// The folders and files of one chat, built from its file messages.
struct TelegramChatIndex: Sendable {
    private(set) var files: [String: TelegramIndexEntry] = [:]
    /// Folder paths without a trailing slash; "/" is the chat itself.
    private(set) var folders: Set<String> = ["/"]
    /// Marker messages by the folder path they keep.
    private(set) var markers: [String: [Int32]] = [:]
    /// Newest message date under each folder, for the folders' dates.
    private(set) var folderDates: [String: Date] = [:]
    /// Each folder's direct children, sorted, built with the index: the
    /// index is listed folder by folder, and scanning every file and folder
    /// for each listing made a walk of a big chat quadratic.
    private var childrenByFolder: [String: (folders: [String], files: [TelegramIndexEntry])] = [:]

    init(messages: [TelegramMediaFile]) {
        var byPath: [String: [TelegramMediaFile]] = [:]
        for file in messages {
            if let path = TelegramPaths.captionPath(file.caption) {
                if path.hasSuffix("/") {
                    if file.fileName == TelegramPaths.folderMarkerName {
                        let folder = String(path.dropLast())
                        markers[folder, default: []].append(file.messageID)
                        addFolder(folder, date: file.date)
                        continue
                    }
                    byPath["/" + TelegramPaths.defaultName(for: file), default: []].append(file)
                    continue
                }
                byPath[path, default: []].append(file)
            } else {
                byPath["/" + TelegramPaths.defaultName(for: file), default: []].append(file)
            }
        }
        for (path, group) in byPath {
            let sorted = group.sorted { $0.messageID > $1.messageID }
            for (i, file) in sorted.enumerated() {
                var finalPath = path
                if i > 0 {
                    finalPath = TelegramPaths.join(TelegramPaths.parent(path),
                                                   TelegramPaths.disambiguate(TelegramPaths.lastComponent(path), with: String(file.messageID)))
                }
                files[finalPath] = TelegramIndexEntry(relativePath: finalPath, file: file)
                addFolder(TelegramPaths.parent(finalPath), date: file.date)
            }
        }
        // A file and a folder of the same name: the folder wins the plain name.
        for path in files.keys where folders.contains(path) {
            guard let entry = files.removeValue(forKey: path) else { continue }
            let renamed = TelegramPaths.join(TelegramPaths.parent(path),
                                             TelegramPaths.disambiguate(entry.name, with: String(entry.file.messageID)))
            files[renamed] = TelegramIndexEntry(relativePath: renamed, file: entry.file)
        }

        var children: [String: (folders: [String], files: [TelegramIndexEntry])] = [:]
        for folder in folders where folder != "/" {
            children[TelegramPaths.parent(folder), default: ([], [])].folders.append(TelegramPaths.lastComponent(folder))
        }
        for entry in files.values {
            children[TelegramPaths.parent(entry.relativePath), default: ([], [])].files.append(entry)
        }
        for key in children.keys {
            children[key]?.folders.sort()
            children[key]?.files.sort { $0.relativePath < $1.relativePath }
        }
        childrenByFolder = children
    }

    private mutating func addFolder(_ folder: String, date: Date) {
        var current = folder
        while true {
            folders.insert(current)
            if let existing = folderDates[current], existing >= date {} else { folderDates[current] = date }
            if current == "/" { break }
            current = TelegramPaths.parent(current)
        }
    }

    /// The direct children of a folder: subfolder names and files.
    func children(of folder: String) -> (folders: [String], files: [TelegramIndexEntry]) {
        childrenByFolder[folder] ?? ([], [])
    }

    /// Everything inside a folder, at any depth.
    func entries(under folder: String) -> [TelegramIndexEntry] {
        if folder == "/" { return Array(files.values) }
        let prefix = folder + "/"
        return files.values.filter { $0.relativePath.hasPrefix(prefix) }
    }

    /// Marker messages inside a folder (its own and its subfolders').
    func markerIDs(under folder: String) -> [(folder: String, id: Int32)] {
        markers.flatMap { path, ids -> [(String, Int32)] in
            guard folder == "/" || path == folder || path.hasPrefix(folder + "/") else { return [] }
            return ids.map { (path, $0) }
        }
    }
}
