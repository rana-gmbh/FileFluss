import Foundation
import CryptoKit
import FileFlussCore

// MARK: - Content hashes

/// A file's content hash in a form that can be compared with other files'.
///
/// Services report hashes in their own algorithms, and most of them can't be
/// compared with another service's: Google Drive gives MD5, Box SHA-1,
/// Dropbox its own block hash, OneDrive QuickXorHash. Only hashes of the same
/// algorithm say anything about two files.
struct ContentHash: Hashable, Sendable {
    enum Algorithm: Hashable, Sendable {
        case md5
        case sha1
        case sha256
        /// Dropbox's `content_hash`: SHA-256 over the SHA-256 of each 4 MiB block.
        case dropbox
        /// OneDrive for Business's QuickXorHash (base64).
        case quickXor
        /// A service's own fingerprint, comparable only with that service's.
        case service(CloudProviderType)

        /// What FileFluss can work out itself from a file's bytes, which is
        /// what lets a local file be compared with a cloud copy.
        static let computable: Set<Algorithm> = [.md5, .sha1, .sha256, .dropbox]

        var isComputable: Bool { Self.computable.contains(self) }

        /// Whether two different values prove two files differ. A service's
        /// own fingerprint can depend on how a file was uploaded (an S3
        /// multipart ETag, Seafile's chunking): equal values still mean equal
        /// content, different ones prove nothing.
        var mismatchProvesDifference: Bool {
            if case .service = self { return false }
            return true
        }
    }

    let algorithm: Algorithm
    let value: String

    /// The hashes hidden in a listing's `checksum`, as far as their meaning
    /// is known. A value of unknown meaning yields nothing rather than a
    /// guess: a wrong guess would declare different files identical, or
    /// identical ones different.
    static func parse(_ checksum: String?, provider: CloudProviderType) -> [ContentHash] {
        guard let trimmed = checksum?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return [] }
        let raw = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard !raw.isEmpty else { return [] }

        // Nextcloud and ownCloud (any WebDAV server with oc:checksums):
        // "SHA1:… MD5:… ADLER32:…".
        if raw.contains(":") {
            var result: [ContentHash] = []
            for token in raw.split(whereSeparator: { $0 == " " || $0 == "," }) {
                let parts = token.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let value = String(parts[1])
                switch parts[0].uppercased() {
                case "MD5": if let hex = hex(value, length: 32) { result.append(ContentHash(algorithm: .md5, value: hex)) }
                case "SHA1": if let hex = hex(value, length: 40) { result.append(ContentHash(algorithm: .sha1, value: hex)) }
                case "SHA256", "SHA-256": if let hex = hex(value, length: 64) { result.append(ContentHash(algorithm: .sha256, value: hex)) }
                default: continue
                }
            }
            return result
        }

        switch provider {
        case .googleDrive, .googleDrivePicker, .koofr, .jottacloud:
            return hex(raw, length: 32).map { [ContentHash(algorithm: .md5, value: $0)] } ?? []
        case .box, .cloud115:
            return hex(raw, length: 40).map { [ContentHash(algorithm: .sha1, value: $0)] } ?? []
        case .dropbox:
            return hex(raw, length: 64).map { [ContentHash(algorithm: .dropbox, value: $0)] } ?? []
        case .oneDrive:
            // Personal accounts used to report SHA-1; business ones QuickXor.
            if let sha1 = hex(raw, length: 40) { return [ContentHash(algorithm: .sha1, value: sha1)] }
            return [ContentHash(algorithm: .quickXor, value: raw)]
        case .pCloud, .seafile, .filen:
            return [ContentHash(algorithm: .service(provider), value: raw)]
        case .s3, .s3Compatible, .synologyC2:
            // One family: the same ETag rules apply whichever S3 it is.
            return [ContentHash(algorithm: .service(.s3), value: raw)]
        default:
            return []
        }
    }

    private static func hex(_ value: String, length: Int) -> String? {
        guard value.count == length, value.allSatisfy(\.isHexDigit) else { return nil }
        return value.lowercased()
    }
}

/// Works out several content hashes in one pass over a file's bytes.
struct MultiHasher {
    static let dropboxBlockSize = 4 * 1024 * 1024

    private var md5: Insecure.MD5?
    private var sha1: Insecure.SHA1?
    private var sha256: SHA256?
    private var dropboxBlock: SHA256?
    private var dropboxBlockFill = 0
    private var dropboxDigests = Data()
    private let wantsDropbox: Bool

    init(algorithms: Set<ContentHash.Algorithm>) {
        md5 = algorithms.contains(.md5) ? Insecure.MD5() : nil
        sha1 = algorithms.contains(.sha1) ? Insecure.SHA1() : nil
        sha256 = algorithms.contains(.sha256) ? SHA256() : nil
        wantsDropbox = algorithms.contains(.dropbox)
        dropboxBlock = wantsDropbox ? SHA256() : nil
    }

    mutating func update(_ data: Data) {
        md5?.update(data: data)
        sha1?.update(data: data)
        sha256?.update(data: data)
        guard wantsDropbox else { return }
        var offset = data.startIndex
        while offset < data.endIndex {
            let take = min(Self.dropboxBlockSize - dropboxBlockFill, data.endIndex - offset)
            dropboxBlock?.update(data: data[offset..<(offset + take)])
            dropboxBlockFill += take
            offset += take
            if dropboxBlockFill == Self.dropboxBlockSize {
                closeDropboxBlock()
            }
        }
    }

    private mutating func closeDropboxBlock() {
        if let block = dropboxBlock {
            dropboxDigests.append(contentsOf: block.finalize())
        }
        dropboxBlock = SHA256()
        dropboxBlockFill = 0
    }

    mutating func finalize() -> [ContentHash] {
        var result: [ContentHash] = []
        if let md5 { result.append(ContentHash(algorithm: .md5, value: Self.hex(md5.finalize()))) }
        if let sha1 { result.append(ContentHash(algorithm: .sha1, value: Self.hex(sha1.finalize()))) }
        if let sha256 { result.append(ContentHash(algorithm: .sha256, value: Self.hex(sha256.finalize()))) }
        if wantsDropbox {
            if dropboxBlockFill > 0 { closeDropboxBlock() }
            result.append(ContentHash(algorithm: .dropbox, value: Self.hex(SHA256.hash(data: dropboxDigests))))
        }
        return result
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes a file on disk, reading it in blocks. Nil when `shouldStop`
    /// says so part-way.
    static func hashes(
        ofFileAt url: URL,
        algorithms: Set<ContentHash.Algorithm>,
        onBytes: (Int) -> Void = { _ in },
        shouldStop: () -> Bool = { false }
    ) throws -> [ContentHash]? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = MultiHasher(algorithms: algorithms)
        while true {
            if shouldStop() { return nil }
            let chunk = try autoreleasepool { try handle.read(upToCount: 1024 * 1024) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(chunk)
            onBytes(chunk.count)
        }
        return hasher.finalize()
    }
}

// MARK: - Entries and groups

/// Where a scanned file lives.
enum DuplicateLocation: Hashable, Sendable {
    case local
    case cloud(accountId: UUID, providerType: CloudProviderType)
}

/// One file seen by a duplicate scan.
struct DuplicateEntry: Identifiable, Hashable, Sendable {
    let location: DuplicateLocation
    /// The account's name, or "This Mac".
    let locationName: String
    let path: String
    let name: String
    let size: Int64
    let modificationDate: Date?
    var hashes: [ContentHash]
    /// A local file whose bytes are on this Mac. An iCloud or File Provider
    /// placeholder isn't: reading it would download it.
    let isReadableLocally: Bool

    var id: String {
        switch location {
        case .local: return "local:\(path)"
        case .cloud(let accountId, _): return "cloud:\(accountId.uuidString):\(path)"
        }
    }

    var isLocal: Bool { location == .local }

    var parentPath: String { (path as NSString).deletingLastPathComponent }
}

enum DuplicateConfidence: Sendable {
    /// Same size, and the same content hash.
    case identical
    /// Same size and name, but nothing could compare the contents.
    case likely
}

/// Files that are copies of each other.
struct DuplicateGroup: Identifiable, Sendable {
    let size: Int64
    let confidence: DuplicateConfidence
    var members: [DuplicateEntry]

    var id: String { "\(size):\(members.first?.id ?? "")" }
    var name: String { members.first?.name ?? "" }
    /// What deleting all but one copy would free.
    var wastedBytes: Int64 { size * Int64(max(0, members.count - 1)) }
}

enum DuplicateSortOrder: String, CaseIterable, Sendable {
    case largestFirst
    case smallestFirst
    case mostWasted
    case mostCopies
}

enum DuplicateDetector {
    enum Relation: Equatable { case same, different, unknown }

    /// What the two files' hashes say. A strong mismatch wins over a match,
    /// since a contradiction means something is off and "different" is the
    /// safe answer.
    static func relation(_ a: DuplicateEntry, _ b: DuplicateEntry) -> Relation {
        var matched = false
        var mismatched = false
        for h in a.hashes {
            for k in b.hashes where k.algorithm == h.algorithm {
                if k.value == h.value {
                    matched = true
                } else if h.algorithm.mismatchProvesDifference {
                    mismatched = true
                }
            }
        }
        if mismatched { return .different }
        return matched ? .same : .unknown
    }

    /// Names compared as a person would: "Photo.JPG" and "photo.jpg" are the
    /// same name, and so are the decomposed form macOS stores and the
    /// composed form a web service returns.
    static func normalizedName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Groups the copies among `entries`.
    ///
    /// Files are only ever compared within one size. Matching hashes make a
    /// group *identical*; a file whose contents nothing can compare joins a
    /// group of the same name as a *likely* copy — unless a hash proves it
    /// differs from one of its members.
    static func groups(from entries: [DuplicateEntry]) -> [DuplicateGroup] {
        var seen: Set<String> = []
        let unique = entries.filter { $0.size > 0 && seen.insert($0.id).inserted }
        let buckets = Dictionary(grouping: unique, by: \.size)

        var result: [DuplicateGroup] = []
        for (size, bucket) in buckets where bucket.count > 1 {
            let members = bucket.sorted { $0.id < $1.id }
            result.append(contentsOf: groups(inBucket: members, size: size))
        }
        return sorted(result, by: .largestFirst)
    }

    private static func groups(inBucket members: [DuplicateEntry], size: Int64) -> [DuplicateGroup] {
        // Union-find over matching hashes.
        var parent = Array(members.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for i in members.indices {
            for j in members.indices where j > i && relation(members[i], members[j]) == .same {
                parent[root(j)] = root(i)
            }
        }
        var clusters: [[Int]] = []
        var clusterOf: [Int: Int] = [:]
        for i in members.indices {
            let r = root(i)
            if let c = clusterOf[r] {
                clusters[c].append(i)
            } else {
                clusterOf[r] = clusters.count
                clusters.append([i])
            }
        }

        // Join clusters by name where no hash can decide either way.
        var merged = Array(repeating: false, count: clusters.count)
        var isLikely = Array(repeating: false, count: clusters.count)
        let names = members.map { normalizedName($0.name) }
        for i in clusters.indices where !merged[i] {
            for j in clusters.indices where j > i && !merged[j] {
                var nameLink = false
                var blocked = false
                for a in clusters[i] {
                    for b in clusters[j] {
                        switch relation(members[a], members[b]) {
                        case .different: blocked = true
                        case .unknown: if names[a] == names[b] { nameLink = true }
                        case .same: break
                        }
                    }
                }
                if nameLink && !blocked {
                    clusters[i].append(contentsOf: clusters[j])
                    merged[j] = true
                    isLikely[i] = true
                }
            }
        }

        var result: [DuplicateGroup] = []
        for i in clusters.indices where !merged[i] && clusters[i].count > 1 {
            let groupMembers = clusters[i].map { members[$0] }.sorted(by: memberOrder)
            result.append(DuplicateGroup(size: size, confidence: isLikely[i] ? .likely : .identical, members: groupMembers))
        }
        return result
    }

    /// Local copies first, then by place and path.
    static func memberOrder(_ a: DuplicateEntry, _ b: DuplicateEntry) -> Bool {
        if a.isLocal != b.isLocal { return a.isLocal }
        if a.locationName != b.locationName {
            return a.locationName.localizedStandardCompare(b.locationName) == .orderedAscending
        }
        return a.path.localizedStandardCompare(b.path) == .orderedAscending
    }

    static func sorted(_ groups: [DuplicateGroup], by order: DuplicateSortOrder) -> [DuplicateGroup] {
        groups.sorted { a, b in
            switch order {
            case .largestFirst where a.size != b.size: return a.size > b.size
            case .smallestFirst where a.size != b.size: return a.size < b.size
            case .mostWasted where a.wastedBytes != b.wastedBytes: return a.wastedBytes > b.wastedBytes
            case .mostCopies where a.members.count != b.members.count: return a.members.count > b.members.count
            default:
                let byName = a.name.localizedStandardCompare(b.name)
                return byName == .orderedSame ? a.id < b.id : byName == .orderedAscending
            }
        }
    }

    /// The groups to show: at least `minimumSize`, likely ones only if asked.
    static func visible(
        _ groups: [DuplicateGroup],
        minimumSize: Int64,
        includeLikely: Bool,
        order: DuplicateSortOrder
    ) -> [DuplicateGroup] {
        sorted(groups.filter { $0.size >= minimumSize && (includeLikely || $0.confidence == .identical) }, by: order)
    }

    /// `visible`, kept until one of its inputs changes. The results window
    /// needs it twice per redraw (the list and the summary above it), and
    /// redraws whenever a delete starts or ends: a filter and a localised
    /// sort over every group each time.
    @MainActor
    final class VisibleGroupsMemo {
        private struct Key: Equatable {
            let version: Int
            let minimumSize: Int64
            let includeLikely: Bool
            let order: DuplicateSortOrder
        }
        private var key: Key?
        private var value: [DuplicateGroup] = []
        private(set) var computations = 0

        /// `version` has to change whenever `groups` does.
        func groups(
            _ groups: [DuplicateGroup],
            version: Int,
            minimumSize: Int64,
            includeLikely: Bool,
            order: DuplicateSortOrder
        ) -> [DuplicateGroup] {
            let key = Key(version: version, minimumSize: minimumSize, includeLikely: includeLikely, order: order)
            if key == self.key { return value }
            value = DuplicateDetector.visible(groups, minimumSize: minimumSize, includeLikely: includeLikely, order: order)
            self.key = key
            computations += 1
            return value
        }
    }

    // MARK: Hash planning

    /// What a local file in this size bucket has to be hashed with: SHA-256
    /// for other local files, plus whatever the cloud copies of that size
    /// report that FileFluss can work out too.
    static func algorithmsToCompute(forBucket bucket: [DuplicateEntry]) -> Set<ContentHash.Algorithm> {
        var algorithms: Set<ContentHash.Algorithm> = [.sha256]
        for entry in bucket {
            for hash in entry.hashes where hash.algorithm.isComputable {
                algorithms.insert(hash.algorithm)
            }
        }
        return algorithms
    }

    /// The cloud copies of a likely group that have to be downloaded so every
    /// pair in it can be compared by content.
    ///
    /// A downloaded file gets every hash the group needs. A copy keeps its
    /// service's hash when that hash can be compared with each copy already
    /// accepted; any other has to come down.
    static func downloadsNeeded(in group: DuplicateGroup) -> [DuplicateEntry] {
        guard group.confidence == .likely else { return [] }
        let target = algorithmsToCompute(forBucket: group.members)
        func hasTarget(_ entry: DuplicateEntry) -> Bool { entry.hashes.contains { target.contains($0.algorithm) } }

        let ordered = group.members.enumerated().sorted { a, b in
            let ra = a.element.isReadableLocally ? 0 : hasTarget(a.element) ? 1 : 2
            let rb = b.element.isReadableLocally ? 0 : hasTarget(b.element) ? 1 : 2
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)

        var accepted: [DuplicateEntry] = []
        var needed: [DuplicateEntry] = []
        for entry in ordered {
            if entry.isLocal {
                // Already hashed, or a placeholder that can't be read without
                // downloading — which this scan doesn't do for local files.
                if entry.isReadableLocally { accepted.append(entry) }
                continue
            }
            if !hasTarget(entry) || accepted.contains(where: { relation(entry, $0) == .unknown }) {
                needed.append(entry)
            } else {
                accepted.append(entry)
            }
        }
        return needed
    }
}
