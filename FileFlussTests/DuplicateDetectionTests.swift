import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// The Windows port's `DuplicateDetectionTests` use the same vectors.
@Suite("Duplicate detection")
struct DuplicateDetectionTests {

    // MARK: - Helpers

    private static let dropboxAccount = UUID()
    private static let googleAccount = UUID()
    private static let pCloudAccount = UUID()

    private func local(_ path: String, size: Int64 = 100, hashes: [ContentHash] = [], readable: Bool = true) -> DuplicateEntry {
        DuplicateEntry(
            location: .local, locationName: "This Mac", path: path,
            name: (path as NSString).lastPathComponent, size: size, modificationDate: nil,
            hashes: hashes, isReadableLocally: readable
        )
    }

    private func cloud(
        _ path: String,
        _ provider: CloudProviderType,
        account: UUID,
        size: Int64 = 100,
        checksum: String? = nil
    ) -> DuplicateEntry {
        DuplicateEntry(
            location: .cloud(accountId: account, providerType: provider), locationName: provider.displayName,
            path: path, name: (path as NSString).lastPathComponent, size: size, modificationDate: nil,
            hashes: ContentHash.parse(checksum, provider: provider), isReadableLocally: false
        )
    }

    private static let md5A = "5d41402abc4b2a76b9719d911017c592"
    private static let md5B = "7d793037a0760186574b0282f2f435e7"
    private static let dropboxA = "9595c9df90075148eb06860365df33584b75bff782a510c6cd4883a419833d50"

    // MARK: - Parsing service checksums

    @Test func googleDriveMD5IsLowercased() {
        let hashes = ContentHash.parse("5D41402ABC4B2A76B9719D911017C592", provider: .googleDrive)
        #expect(hashes == [ContentHash(algorithm: .md5, value: Self.md5A)])
    }

    @Test func dropboxContentHash() {
        #expect(ContentHash.parse(Self.dropboxA, provider: .dropbox) == [ContentHash(algorithm: .dropbox, value: Self.dropboxA)])
    }

    @Test func oneDriveSHA1OrQuickXor() {
        let sha1 = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"
        #expect(ContentHash.parse(sha1.uppercased(), provider: .oneDrive) == [ContentHash(algorithm: .sha1, value: sha1)])
        #expect(ContentHash.parse("AAAAAAAAAAAAAAAAAAAAAAAAAAA=", provider: .oneDrive) == [ContentHash(algorithm: .quickXor, value: "AAAAAAAAAAAAAAAAAAAAAAAAAAA=")])
    }

    @Test func nextcloudChecksumList() {
        let hashes = ContentHash.parse("SHA1:aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d MD5:\(Self.md5A) ADLER32:062c0215", provider: .nextCloud)
        #expect(hashes == [
            ContentHash(algorithm: .sha1, value: "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d"),
            ContentHash(algorithm: .md5, value: Self.md5A),
        ])
    }

    @Test func s3ETagIsMatchOnlyAndUnquoted() {
        let hashes = ContentHash.parse("\"\(Self.md5A)-3\"", provider: .s3Compatible)
        #expect(hashes == [ContentHash(algorithm: .service(.s3), value: "\(Self.md5A)-3")])
        #expect(hashes[0].algorithm.mismatchProvesDifference == false)
    }

    @Test func unknownOrMalformedChecksumsAreIgnored() {
        #expect(ContentHash.parse("abc123", provider: .drime).isEmpty)
        #expect(ContentHash.parse("not-a-hash", provider: .googleDrive).isEmpty)
        #expect(ContentHash.parse("  ", provider: .box).isEmpty)
        #expect(ContentHash.parse(nil, provider: .box).isEmpty)
    }

    // MARK: - Hashing

    @Test func multiHasherMatchesKnownDigests() {
        var hasher = MultiHasher(algorithms: [.md5, .sha1, .sha256, .dropbox])
        hasher.update(Data("hel".utf8))
        hasher.update(Data("lo".utf8))
        let hashes = Dictionary(uniqueKeysWithValues: hasher.finalize().map { ($0.algorithm, $0.value) })
        #expect(hashes[.md5] == Self.md5A)
        #expect(hashes[.sha1] == "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d")
        #expect(hashes[.sha256] == "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
        #expect(hashes[.dropbox] == Self.dropboxA)
    }

    @Test func dropboxHashSpansBlocksWhateverTheChunking() {
        let data = Data((0..<(MultiHasher.dropboxBlockSize + 10)).map { UInt8($0 % 251) })
        var hasher = MultiHasher(algorithms: [.dropbox])
        var offset = 0
        // Chunks that never line up with the 4 MiB blocks.
        while offset < data.count {
            let end = min(offset + 1_000_003, data.count)
            hasher.update(data[offset..<end])
            offset = end
        }
        #expect(hasher.finalize() == [ContentHash(algorithm: .dropbox, value: "6faca9167a42713c588bf8e5919e373a24a52e72b99fe2a8763b90c81a924049")])
    }

    @Test func hashesAFileOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dup-\(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let hashes = try MultiHasher.hashes(ofFileAt: url, algorithms: [.md5])
        #expect(hashes == [ContentHash(algorithm: .md5, value: Self.md5A)])
    }

    // MARK: - Grouping

    @Test func matchingHashesAcrossServicesAreIdentical() {
        let groups = DuplicateDetector.groups(from: [
            local("/Users/me/a.jpg", hashes: [ContentHash(algorithm: .md5, value: Self.md5A)]),
            cloud("/Photos/renamed.jpg", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
        ])
        #expect(groups.count == 1)
        #expect(groups[0].confidence == .identical)
        #expect(groups[0].members.count == 2)
        #expect(groups[0].members[0].isLocal)
    }

    @Test func sameNameWithoutComparableHashIsLikely() {
        let groups = DuplicateDetector.groups(from: [
            cloud("/a/Report.PDF", .dropbox, account: Self.dropboxAccount, checksum: Self.dropboxA),
            cloud("/b/report.pdf", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
        ])
        #expect(groups.count == 1)
        #expect(groups[0].confidence == .likely)
    }

    @Test func differentNamesWithoutComparableHashAreNotGrouped() {
        let groups = DuplicateDetector.groups(from: [
            cloud("/a/one.pdf", .dropbox, account: Self.dropboxAccount, checksum: Self.dropboxA),
            cloud("/b/two.pdf", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
        ])
        #expect(groups.isEmpty)
    }

    @Test func differentHashesBlockANameMatch() {
        let groups = DuplicateDetector.groups(from: [
            cloud("/a/same.pdf", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
            local("/Users/me/same.pdf", hashes: [ContentHash(algorithm: .md5, value: Self.md5B)]),
        ])
        #expect(groups.isEmpty)
    }

    @Test func differentServiceFingerprintsProveNothing() {
        let other = UUID()
        let groups = DuplicateDetector.groups(from: [
            cloud("/a/same.bin", .pCloud, account: Self.pCloudAccount, checksum: "123"),
            cloud("/b/same.bin", .pCloud, account: other, checksum: "456"),
        ])
        #expect(groups.count == 1)
        #expect(groups[0].confidence == .likely)
    }

    @Test func differentSizesAreNeverCopies() {
        let groups = DuplicateDetector.groups(from: [
            local("/x/a.txt", size: 10, hashes: [ContentHash(algorithm: .sha256, value: "aa")]),
            local("/y/a.txt", size: 11, hashes: [ContentHash(algorithm: .sha256, value: "aa")]),
        ])
        #expect(groups.isEmpty)
    }

    @Test func emptyFilesAndRepeatedEntriesAreIgnored() {
        let a = local("/x/a.txt", size: 0)
        let b = local("/y/a.txt", size: 0)
        let c = local("/z/c.txt", hashes: [ContentHash(algorithm: .sha256, value: "aa")])
        #expect(DuplicateDetector.groups(from: [a, b, c, c]).isEmpty)
    }

    @Test func decomposedAndComposedNamesMatch() {
        let decomposed = "Cafe\u{301}.txt"
        let composed = "Caf\u{E9}.txt"
        let groups = DuplicateDetector.groups(from: [
            local("/x/\(decomposed)", readable: false),
            cloud("/\(composed)", .mega, account: UUID()),
        ])
        #expect(groups.count == 1)
    }

    @Test func aVerifiedPairAndAMatchingNameFormOneLikelyGroup() {
        let groups = DuplicateDetector.groups(from: [
            local("/x/a.jpg", hashes: [ContentHash(algorithm: .md5, value: Self.md5A)]),
            cloud("/a.jpg", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
            cloud("/backup/a.jpg", .mega, account: UUID()),
        ])
        #expect(groups.count == 1)
        #expect(groups[0].members.count == 3)
        #expect(groups[0].confidence == .likely)
        #expect(groups[0].wastedBytes == 200)
    }

    // MARK: - Planning

    @Test func localFilesAreHashedWithWhatTheCloudCopiesReport() {
        let bucket = [
            local("/x/a"),
            cloud("/a", .googleDrive, account: Self.googleAccount, checksum: Self.md5A),
            cloud("/b", .dropbox, account: Self.dropboxAccount, checksum: Self.dropboxA),
            cloud("/c", .oneDrive, account: UUID(), checksum: "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
        ]
        #expect(DuplicateDetector.algorithmsToCompute(forBucket: bucket) == [.sha256, .md5, .dropbox])
    }

    @Test func downloadsOnlyWhatCannotBeCompared() {
        let google = cloud("/a/r.pdf", .googleDrive, account: Self.googleAccount, checksum: Self.md5A)
        let dropbox = cloud("/b/r.pdf", .dropbox, account: Self.dropboxAccount, checksum: Self.dropboxA)
        let group = DuplicateGroup(size: 100, confidence: .likely, members: [google, dropbox])
        #expect(DuplicateDetector.downloadsNeeded(in: group).map(\.id) == [dropbox.id])
    }

    @Test func aLocalCopyNeedsOnlyTheUncomparableCloudCopies() {
        let localCopy = local("/x/r.pdf", hashes: [ContentHash(algorithm: .sha256, value: "aa"), ContentHash(algorithm: .md5, value: Self.md5B)])
        let google = cloud("/a/r.pdf", .googleDrive, account: Self.googleAccount, checksum: Self.md5A)
        let pCloud = cloud("/b/r.pdf", .pCloud, account: Self.pCloudAccount, checksum: "123")
        let group = DuplicateGroup(size: 100, confidence: .likely, members: [pCloud, google, localCopy])
        #expect(DuplicateDetector.downloadsNeeded(in: group).map(\.id) == [pCloud.id])
    }

    @Test func identicalGroupsNeedNoDownloads() {
        let group = DuplicateGroup(size: 100, confidence: .identical, members: [
            cloud("/a", .mega, account: UUID()), cloud("/b", .mega, account: UUID()),
        ])
        #expect(DuplicateDetector.downloadsNeeded(in: group).isEmpty)
    }

    // MARK: - Showing

    @Test func filtersAndSorts() {
        let small = DuplicateGroup(size: 10, confidence: .identical, members: [local("/a/s", size: 10), local("/b/s", size: 10), local("/c/s", size: 10)])
        let big = DuplicateGroup(size: 5_000_000, confidence: .identical, members: [local("/a/b", size: 5_000_000), local("/b/b", size: 5_000_000)])
        let likely = DuplicateGroup(size: 2_000_000, confidence: .likely, members: [local("/a/l", size: 2_000_000), local("/b/l", size: 2_000_000)])
        let all = [small, big, likely]

        #expect(DuplicateDetector.visible(all, minimumSize: 0, includeLikely: true, order: .largestFirst).map(\.size) == [5_000_000, 2_000_000, 10])
        #expect(DuplicateDetector.visible(all, minimumSize: 0, includeLikely: true, order: .smallestFirst).map(\.size) == [10, 2_000_000, 5_000_000])
        #expect(DuplicateDetector.visible(all, minimumSize: 1_000_000, includeLikely: true, order: .largestFirst).map(\.size) == [5_000_000, 2_000_000])
        #expect(DuplicateDetector.visible(all, minimumSize: 0, includeLikely: false, order: .largestFirst).map(\.size) == [5_000_000, 10])
        #expect(DuplicateDetector.visible(all, minimumSize: 0, includeLikely: true, order: .mostCopies).first?.size == 10)
        #expect(DuplicateDetector.visible(all, minimumSize: 0, includeLikely: true, order: .mostWasted).first?.size == 5_000_000)
    }
}
