import Foundation

/// Names a sync and Compare Folders leave out, on both sides: an excluded
/// item is never copied, replaced or deleted, and nothing inside an excluded
/// folder is either.
///
/// A pattern is matched against the name of each file and folder, at any
/// depth below the folder being synced, ignoring case. `*` stands for any
/// run of characters and `?` for one. A name rather than a path, because a
/// sync between a Mac, a NAS and a PC sees the same file under three
/// different roots.
struct SyncExclusions: Hashable, Sendable {
    /// What a new installation starts with: the files Windows and Office
    /// leave beside documents, which mean nothing anywhere else. A Mac's own
    /// `.DS_Store` needs no rule: dotfiles never take part in a sync that
    /// touches this Mac.
    static let defaultPatterns = [
        "Thumbs.db",
        "desktop.ini",
        "~$*",
        "$RECYCLE.BIN",
        "System Volume Information"
    ]

    static let none = SyncExclusions(patterns: [])

    /// The patterns, trimmed, without blanks or repeats (case ignored), in
    /// the order they were given.
    let patterns: [String]
    private let compiled: [[Character]]

    init(patterns: [String]) {
        self.patterns = Self.normalized(patterns)
        self.compiled = self.patterns.map(Self.folded)
    }

    var isEmpty: Bool { patterns.isEmpty }

    /// Whether a file or folder called `name` is left out.
    func excludes(name: String) -> Bool {
        guard !compiled.isEmpty else { return false }
        let folded = Self.folded(name)
        return compiled.contains { Self.glob($0, matches: folded) }
    }

    /// Whether the item at `relativePath` ("Folder/Sub/file.txt") is left
    /// out: its own name or the name of a folder above it matches.
    func excludes(relativePath: String) -> Bool {
        guard !compiled.isEmpty else { return false }
        return relativePath.split(separator: "/").contains { excludes(name: String($0)) }
    }

    /// The patterns that leave out an item called `name`.
    func patterns(excluding name: String) -> [String] {
        let folded = Self.folded(name)
        return zip(patterns, compiled).compactMap { pattern, compiled in
            Self.glob(compiled, matches: folded) ? pattern : nil
        }
    }

    /// Trims every pattern and drops blanks, names that can't be a single
    /// file name (with a "/") and repeats that differ only in case.
    static func normalized(_ patterns: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in patterns {
            let pattern = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty, !pattern.contains("/") else { continue }
            if seen.insert(String(folded(pattern))).inserted {
                result.append(pattern)
            }
        }
        return result
    }

    /// Case and Unicode form folded away: a Mac's decomposed "Café" is a
    /// PC's precomposed one.
    private static func folded(_ text: String) -> [Character] {
        Array(text.precomposedStringWithCanonicalMapping.lowercased())
    }

    /// `*` and `?` wildcards, everything else literal. Linear: the last star
    /// is the only one ever backtracked to.
    private static func glob(_ pattern: [Character], matches name: [Character]) -> Bool {
        var p = 0, n = 0
        var star = -1, resume = 0
        while n < name.count {
            if p < pattern.count, pattern[p] == "?" || pattern[p] == name[n] {
                p += 1
                n += 1
            } else if p < pattern.count, pattern[p] == "*" {
                star = p
                resume = n
                p += 1
            } else if star >= 0 {
                p = star + 1
                resume += 1
                n = resume
            } else {
                return false
            }
        }
        while p < pattern.count, pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }
}

extension SyncExclusions {
    /// Every entry whose path isn't left out.
    func filter(_ entries: [SyncEntry]) -> [SyncEntry] {
        isEmpty ? entries : entries.filter { !excludes(relativePath: $0.relativePath) }
    }

    /// The entries that stay, and the paths of the ones that matched by
    /// their own name. What's inside an excluded folder goes with it
    /// unreported, as it does in a scan that never enters the folder.
    func split(_ entries: [SyncEntry]) -> (kept: [SyncEntry], excludedPaths: [String]) {
        guard !isEmpty else { return (entries, []) }
        var kept: [SyncEntry] = []
        var excluded: [String] = []
        for entry in entries {
            let components = entry.relativePath.split(separator: "/")
            guard let last = components.last else { continue }
            if components.dropLast().contains(where: { excludes(name: String($0)) }) { continue }
            if excludes(name: String(last)) {
                excluded.append(entry.relativePath)
            } else {
                kept.append(entry)
            }
        }
        return (kept, excluded)
    }
}
