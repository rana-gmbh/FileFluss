import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// The prefix prefilter and parallel hashing find exactly the groups that
/// hashing every candidate in full did.
@Suite("Duplicate hashing")
struct DuplicateHashingTests {

    private static let googleAccount = UUID()

    /// What the scan did before the prefilter: every readable local file of a
    /// shared size hashed in full, one after another.
    private func hashEverything(_ entries: [DuplicateEntry]) throws -> [DuplicateEntry] {
        var result = entries
        let buckets = Dictionary(grouping: result.indices, by: { result[$0].size })
        for (_, indices) in buckets where indices.count > 1 {
            let algorithms = DuplicateDetector.algorithmsToCompute(forBucket: indices.map { result[$0] })
            for i in indices where result[i].isLocal && result[i].isReadableLocally {
                if let hashes = try? MultiHasher.hashes(ofFileAt: URL(fileURLWithPath: result[i].path), algorithms: algorithms) {
                    result[i].hashes = hashes
                }
            }
        }
        return result
    }

    private func signature(_ groups: [DuplicateGroup]) -> Set<String> {
        Set(groups.map { group in
            "\(group.confidence == .identical ? "identical" : "likely"):" + group.members.map(\.id).sorted().joined(separator: "|")
        })
    }

    private func bytes(_ count: Int, seed: UInt8, tail: UInt8? = nil) -> Data {
        var data = Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) &+ seed })
        if let tail { data[count - 1] = tail }
        return data
    }

    private func write(_ data: Data, _ relative: String, in root: URL) throws -> DuplicateEntry {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return DuplicateEntry(
            location: .local, locationName: "This Mac", path: url.path, name: url.lastPathComponent,
            size: Int64(data.count), modificationDate: nil, hashes: [], isReadableLocally: true
        )
    }

    @Test("Groups are the same as hashing every candidate in full")
    func prefilterMatchesFullHashing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dup-hash-\(UUID().uuidString)")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("locked/same.bin").path)
            try? FileManager.default.removeItem(at: root)
        }
        let big = DuplicateScanWork.prefixBytes * 2 + 17
        var entries: [DuplicateEntry] = []

        // Identical pair, a same-beginning file with a different end, and one
        // whose beginning matches nothing.
        entries.append(try write(bytes(big, seed: 1), "a/copy.bin", in: root))
        entries.append(try write(bytes(big, seed: 1), "b/copy.bin", in: root))
        entries.append(try write(bytes(big, seed: 1, tail: 0xEE), "c/copy.bin", in: root))
        entries.append(try write(bytes(big, seed: 9), "d/copy.bin", in: root))

        // A size where every beginning differs: nothing is read in full.
        let other = DuplicateScanWork.prefixBytes + 5
        entries.append(try write(bytes(other, seed: 2), "e/x.bin", in: root))
        entries.append(try write(bytes(other, seed: 3), "f/x.bin", in: root))

        // Files exactly 64 KB and smaller are hashed as before.
        let edge = DuplicateScanWork.prefixBytes
        entries.append(try write(bytes(edge, seed: 4), "g/edge.bin", in: root))
        entries.append(try write(bytes(edge, seed: 4), "h/edge.bin", in: root))
        entries.append(try write(bytes(100, seed: 5), "i/small.txt", in: root))
        entries.append(try write(bytes(100, seed: 5), "j/small.txt", in: root))

        // A size with a cloud copy is hashed in full: the cloud copy's MD5
        // has to be compared with the local ones.
        let withCloud = DuplicateScanWork.prefixBytes * 3
        let cloudData = bytes(withCloud, seed: 6)
        entries.append(try write(cloudData, "k/shared.bin", in: root))
        entries.append(try write(bytes(withCloud, seed: 7), "l/shared.bin", in: root))
        var md5 = MultiHasher(algorithms: [.md5])
        md5.update(cloudData)
        let cloudMD5 = md5.finalize().first!.value
        entries.append(DuplicateEntry(
            location: .cloud(accountId: Self.googleAccount, providerType: .googleDrive), locationName: "Google Drive",
            path: "/shared.bin", name: "shared.bin", size: Int64(withCloud), modificationDate: nil,
            hashes: ContentHash.parse(cloudMD5, provider: .googleDrive), isReadableLocally: false
        ))

        // An unreadable beginning: that size is hashed in full, so the
        // unreadable file still joins its namesake as a likely copy.
        let lockedSize = DuplicateScanWork.prefixBytes + 999
        entries.append(try write(bytes(lockedSize, seed: 8), "m/same.bin", in: root))
        let locked = try write(bytes(lockedSize, seed: 10), "locked/same.bin", in: root)
        entries.append(locked)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)

        let expected = DuplicateDetector.groups(from: try hashEverything(entries))
        let counters = DuplicateScanCounters()
        let hashed = await DuplicateScanWork.hashLocalCandidates(entries, counters: counters)
        let actual = DuplicateDetector.groups(from: hashed)

        #expect(signature(actual) == signature(expected))
        #expect(!expected.isEmpty)
        // The lone beginnings were not read in full, and nothing else went.
        let leftOut = Set(entries.map(\.path)).subtracting(hashed.map(\.path))
        #expect(leftOut == [root.appendingPathComponent("d/copy.bin").path,
                            root.appendingPathComponent("e/x.bin").path,
                            root.appendingPathComponent("f/x.bin").path])
        let progress = counters.snapshot
        #expect(progress.done == progress.total)
        // The unreadable file's bytes are never counted, as before.
        #expect(progress.bytesDone <= progress.bytesTotal)
    }

    @Test("The prefix digest reads only the first 64 KB")
    func prefixDigestReadsTheBeginning() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dup-prefix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let size = DuplicateScanWork.prefixBytes + 10
        let a = try write(bytes(size, seed: 1), "a.bin", in: root)
        let b = try write(bytes(size, seed: 1, tail: 0x01), "b.bin", in: root)
        #expect(DuplicateScanWork.prefixDigest(ofFileAt: a.path) != nil)
        #expect(DuplicateScanWork.prefixDigest(ofFileAt: a.path) == DuplicateScanWork.prefixDigest(ofFileAt: b.path))
        #expect(DuplicateScanWork.prefixDigest(ofFileAt: root.appendingPathComponent("missing").path) == nil)
    }
}
