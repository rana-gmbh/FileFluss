// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Duplicates;
using FileFluss.Core.Models;
using FileFluss.Core.Tests.Support;

namespace FileFluss.Core.Tests.Duplicates;

/// <summary>The macOS <c>DuplicateDetectionTests</c> use the same vectors.</summary>
public class DuplicateDetectionTests
{
    private const string Md5A = "5d41402abc4b2a76b9719d911017c592";
    private const string Md5B = "7d793037a0760186574b0282f2f435e7";
    private const string DropboxA = "9595c9df90075148eb06860365df33584b75bff782a510c6cd4883a419833d50";
    private const string Sha1A = "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d";

    private static readonly Guid DropboxAccount = Guid.NewGuid();
    private static readonly Guid GoogleAccount = Guid.NewGuid();
    private static readonly Guid PCloudAccount = Guid.NewGuid();

    private static DuplicateEntry Local(string path, long size = 100, IReadOnlyList<ContentHash>? hashes = null, bool readable = true)
        => new(null, null, "This PC", path, path[(path.LastIndexOf('/') + 1)..], path[..Math.Max(1, path.LastIndexOf('/'))], size, null, hashes ?? [], readable);

    private static DuplicateEntry Cloud(string path, CloudProviderType provider, Guid account, long size = 100, string? checksum = null)
        => new(account, provider, provider.ToString(), path, path[(path.LastIndexOf('/') + 1)..], path[..Math.Max(1, path.LastIndexOf('/'))], size, null, ContentHash.Parse(checksum, provider), false);

    // MARK: - Parsing service checksums

    [Fact]
    public void GoogleDriveMd5IsLowercased()
        => Assert.Equal([new ContentHash(HashKind.Md5, Md5A)], ContentHash.Parse(Md5A.ToUpperInvariant(), CloudProviderType.GoogleDrive));

    [Fact]
    public void DropboxContentHash()
        => Assert.Equal([new ContentHash(HashKind.Dropbox, DropboxA)], ContentHash.Parse(DropboxA, CloudProviderType.Dropbox));

    [Fact]
    public void OneDriveSha1OrQuickXor()
    {
        Assert.Equal([new ContentHash(HashKind.Sha1, Sha1A)], ContentHash.Parse(Sha1A.ToUpperInvariant(), CloudProviderType.OneDrive));
        Assert.Equal([new ContentHash(HashKind.QuickXor, "AAAAAAAAAAAAAAAAAAAAAAAAAAA=")], ContentHash.Parse("AAAAAAAAAAAAAAAAAAAAAAAAAAA=", CloudProviderType.OneDrive));
    }

    [Fact]
    public void NextcloudChecksumList()
        => Assert.Equal(
            [new ContentHash(HashKind.Sha1, Sha1A), new ContentHash(HashKind.Md5, Md5A)],
            ContentHash.Parse($"SHA1:{Sha1A} MD5:{Md5A} ADLER32:062c0215", CloudProviderType.NextCloud));

    [Fact]
    public void S3ETagIsMatchOnlyAndUnquoted()
    {
        var hashes = ContentHash.Parse($"\"{Md5A}-3\"", CloudProviderType.S3Compatible);
        Assert.Equal([new ContentHash(HashKind.Service, $"{Md5A}-3", CloudProviderType.S3)], hashes);
        Assert.False(hashes[0].MismatchProvesDifference);
    }

    [Fact]
    public void UnknownOrMalformedChecksumsAreIgnored()
    {
        Assert.Empty(ContentHash.Parse("abc123", CloudProviderType.Drime));
        Assert.Empty(ContentHash.Parse("not-a-hash", CloudProviderType.GoogleDrive));
        Assert.Empty(ContentHash.Parse("  ", CloudProviderType.Box));
        Assert.Empty(ContentHash.Parse(null, CloudProviderType.Box));
    }

    // MARK: - Hashing

    [Fact]
    public void MultiHasherMatchesKnownDigests()
    {
        using var hasher = new MultiHasher(new HashSet<HashKind> { HashKind.Md5, HashKind.Sha1, HashKind.Sha256, HashKind.Dropbox });
        hasher.Update("hel"u8);
        hasher.Update("lo"u8);
        var hashes = hasher.Finish().ToDictionary(h => h.Kind, h => h.Value);
        Assert.Equal(Md5A, hashes[HashKind.Md5]);
        Assert.Equal(Sha1A, hashes[HashKind.Sha1]);
        Assert.Equal("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", hashes[HashKind.Sha256]);
        Assert.Equal(DropboxA, hashes[HashKind.Dropbox]);
    }

    [Fact]
    public void DropboxHashSpansBlocksWhateverTheChunking()
    {
        var data = Enumerable.Range(0, MultiHasher.DropboxBlockSize + 10).Select(i => (byte)(i % 251)).ToArray();
        using var hasher = new MultiHasher(new HashSet<HashKind> { HashKind.Dropbox });
        // Chunks that never line up with the 4 MiB blocks.
        for (var offset = 0; offset < data.Length; offset += 1_000_003)
        {
            hasher.Update(data.AsSpan(offset, Math.Min(1_000_003, data.Length - offset)));
        }

        Assert.Equal([new ContentHash(HashKind.Dropbox, "6faca9167a42713c588bf8e5919e373a24a52e72b99fe2a8763b90c81a924049")], hasher.Finish());
    }

    [Fact]
    public async Task HashesAFileOnDisk()
    {
        var path = Path.Combine(Path.GetTempPath(), $"dup-{Guid.NewGuid():N}.txt");
        await File.WriteAllTextAsync(path, "hello");
        try
        {
            Assert.Equal([new ContentHash(HashKind.Md5, Md5A)], await MultiHasher.HashFileAsync(path, new HashSet<HashKind> { HashKind.Md5 }));
        }
        finally
        {
            File.Delete(path);
        }
    }

    // MARK: - Grouping

    [Fact]
    public void MatchingHashesAcrossServicesAreIdentical()
    {
        var groups = DuplicateDetector.FindGroups([
            Local("/Users/me/a.jpg", hashes: [new ContentHash(HashKind.Md5, Md5A)]),
            Cloud("/Photos/renamed.jpg", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
        ]);
        var group = Assert.Single(groups);
        Assert.Equal(DuplicateConfidence.Identical, group.Confidence);
        Assert.Equal(2, group.Members.Count);
        Assert.True(group.Members[0].IsLocal);
    }

    [Fact]
    public void SameNameWithoutComparableHashIsLikely()
    {
        var groups = DuplicateDetector.FindGroups([
            Cloud("/a/Report.PDF", CloudProviderType.Dropbox, DropboxAccount, checksum: DropboxA),
            Cloud("/b/report.pdf", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
        ]);
        Assert.Equal(DuplicateConfidence.Likely, Assert.Single(groups).Confidence);
    }

    [Fact]
    public void DifferentNamesWithoutComparableHashAreNotGrouped()
        => Assert.Empty(DuplicateDetector.FindGroups([
            Cloud("/a/one.pdf", CloudProviderType.Dropbox, DropboxAccount, checksum: DropboxA),
            Cloud("/b/two.pdf", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
        ]));

    [Fact]
    public void DifferentHashesBlockANameMatch()
        => Assert.Empty(DuplicateDetector.FindGroups([
            Cloud("/a/same.pdf", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
            Local("/Users/me/same.pdf", hashes: [new ContentHash(HashKind.Md5, Md5B)]),
        ]));

    [Fact]
    public void DifferentServiceFingerprintsProveNothing()
    {
        var groups = DuplicateDetector.FindGroups([
            Cloud("/a/same.bin", CloudProviderType.PCloud, PCloudAccount, checksum: "123"),
            Cloud("/b/same.bin", CloudProviderType.PCloud, Guid.NewGuid(), checksum: "456"),
        ]);
        Assert.Equal(DuplicateConfidence.Likely, Assert.Single(groups).Confidence);
    }

    [Fact]
    public void DifferentSizesAreNeverCopies()
        => Assert.Empty(DuplicateDetector.FindGroups([
            Local("/x/a.txt", size: 10, hashes: [new ContentHash(HashKind.Sha256, "aa")]),
            Local("/y/a.txt", size: 11, hashes: [new ContentHash(HashKind.Sha256, "aa")]),
        ]));

    [Fact]
    public void EmptyFilesAndRepeatedEntriesAreIgnored()
    {
        var c = Local("/z/c.txt", hashes: [new ContentHash(HashKind.Sha256, "aa")]);
        Assert.Empty(DuplicateDetector.FindGroups([Local("/x/a.txt", size: 0), Local("/y/a.txt", size: 0), c, c]));
    }

    [Fact]
    public void DecomposedAndComposedNamesMatch()
        => Assert.Single(DuplicateDetector.FindGroups([
            Local("/x/Café.txt", readable: false),
            Cloud("/Café.txt", CloudProviderType.Mega, Guid.NewGuid()),
        ]));

    [Fact]
    public void AVerifiedPairAndAMatchingNameFormOneLikelyGroup()
    {
        var groups = DuplicateDetector.FindGroups([
            Local("/x/a.jpg", hashes: [new ContentHash(HashKind.Md5, Md5A)]),
            Cloud("/a.jpg", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
            Cloud("/backup/a.jpg", CloudProviderType.Mega, Guid.NewGuid()),
        ]);
        var group = Assert.Single(groups);
        Assert.Equal(3, group.Members.Count);
        Assert.Equal(DuplicateConfidence.Likely, group.Confidence);
        Assert.Equal(200, group.WastedBytes);
    }

    // MARK: - Planning

    [Fact]
    public void LocalFilesAreHashedWithWhatTheCloudCopiesReport()
        => Assert.Equal(
            new HashSet<HashKind> { HashKind.Sha256, HashKind.Md5, HashKind.Dropbox },
            DuplicateDetector.KindsToCompute([
                Local("/x/a"),
                Cloud("/a", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A),
                Cloud("/b", CloudProviderType.Dropbox, DropboxAccount, checksum: DropboxA),
                Cloud("/c", CloudProviderType.OneDrive, Guid.NewGuid(), checksum: "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
            ]));

    [Fact]
    public void DownloadsOnlyWhatCannotBeCompared()
    {
        var google = Cloud("/a/r.pdf", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A);
        var dropbox = Cloud("/b/r.pdf", CloudProviderType.Dropbox, DropboxAccount, checksum: DropboxA);
        var group = new DuplicateGroup(100, DuplicateConfidence.Likely, [google, dropbox]);
        Assert.Equal([dropbox.Id], DuplicateDetector.DownloadsNeeded(group).Select(e => e.Id));
    }

    [Fact]
    public void ALocalCopyNeedsOnlyTheUncomparableCloudCopies()
    {
        var local = Local("/x/r.pdf", hashes: [new ContentHash(HashKind.Sha256, "aa"), new ContentHash(HashKind.Md5, Md5B)]);
        var google = Cloud("/a/r.pdf", CloudProviderType.GoogleDrive, GoogleAccount, checksum: Md5A);
        var pCloud = Cloud("/b/r.pdf", CloudProviderType.PCloud, PCloudAccount, checksum: "123");
        var group = new DuplicateGroup(100, DuplicateConfidence.Likely, [pCloud, google, local]);
        Assert.Equal([pCloud.Id], DuplicateDetector.DownloadsNeeded(group).Select(e => e.Id));
    }

    [Fact]
    public void IdenticalGroupsNeedNoDownloads()
        => Assert.Empty(DuplicateDetector.DownloadsNeeded(new DuplicateGroup(100, DuplicateConfidence.Identical, [
            Cloud("/a", CloudProviderType.Mega, Guid.NewGuid()), Cloud("/b", CloudProviderType.Mega, Guid.NewGuid()),
        ])));

    // MARK: - Showing

    [Fact]
    public void FiltersAndSorts()
    {
        var small = new DuplicateGroup(10, DuplicateConfidence.Identical, [Local("/a/s", 10), Local("/b/s", 10), Local("/c/s", 10)]);
        var big = new DuplicateGroup(5_000_000, DuplicateConfidence.Identical, [Local("/a/b", 5_000_000), Local("/b/b", 5_000_000)]);
        var likely = new DuplicateGroup(2_000_000, DuplicateConfidence.Likely, [Local("/a/l", 2_000_000), Local("/b/l", 2_000_000)]);
        DuplicateGroup[] all = [small, big, likely];

        Assert.Equal([5_000_000L, 2_000_000, 10], DuplicateDetector.Visible(all, 0, true, DuplicateSortOrder.LargestFirst).Select(g => g.Size));
        Assert.Equal([10L, 2_000_000, 5_000_000], DuplicateDetector.Visible(all, 0, true, DuplicateSortOrder.SmallestFirst).Select(g => g.Size));
        Assert.Equal([5_000_000L, 2_000_000], DuplicateDetector.Visible(all, 1_000_000, true, DuplicateSortOrder.LargestFirst).Select(g => g.Size));
        Assert.Equal([5_000_000L, 10], DuplicateDetector.Visible(all, 0, false, DuplicateSortOrder.LargestFirst).Select(g => g.Size));
        Assert.Equal(10, DuplicateDetector.Visible(all, 0, true, DuplicateSortOrder.MostCopies)[0].Size);
        Assert.Equal(5_000_000, DuplicateDetector.Visible(all, 0, true, DuplicateSortOrder.MostWasted)[0].Size);
    }

    [Fact]
    public void VisibleGroupsAreWorkedOutOncePerChangeOfWhatTheyDependOn()
    {
        var memo = new DuplicateDetector.VisibleGroupsMemo();
        var big = new DuplicateGroup(5_000, DuplicateConfidence.Identical, [Local("/a/big", 5_000), Local("/b/big", 5_000)]);
        var small = new DuplicateGroup(10, DuplicateConfidence.Identical, [Local("/a/small", 10), Local("/b/small", 10)]);
        var maybe = new DuplicateGroup(900, DuplicateConfidence.Likely, [Local("/a/maybe", 900), Local("/b/maybe", 900)]);
        DuplicateGroup[] groups = [big, small, maybe];

        var first = memo.Groups(groups, 1, 0, true, DuplicateSortOrder.LargestFirst);
        var again = memo.Groups(groups, 1, 0, true, DuplicateSortOrder.LargestFirst);
        Assert.Equal(1, memo.Computations);
        Assert.Same(first, again);
        Assert.Equal(["big", "maybe", "small"], first.Select(g => g.Name));

        var filtered = memo.Groups(groups, 1, 100, false, DuplicateSortOrder.LargestFirst);
        Assert.Equal(2, memo.Computations);
        Assert.Equal(["big"], filtered.Select(g => g.Name));

        Assert.Equal(["small", "maybe", "big"], memo.Groups(groups, 1, 0, true, DuplicateSortOrder.SmallestFirst).Select(g => g.Name));
        Assert.Equal(3, memo.Computations);

        var changed = memo.Groups([new DuplicateGroup(1, DuplicateConfidence.Identical, [Local("/a/new", 1), Local("/b/new", 1)])], 2, 0, true, DuplicateSortOrder.SmallestFirst);
        Assert.Equal(4, memo.Computations);
        Assert.Equal(["new"], changed.Select(g => g.Name));
    }

    // MARK: - Scanning

    [Fact]
    public async Task ScansAccountsAndGroupsSameNamedCopies()
    {
        var first = new MemoryCloudProvider();
        first.AddFolder("/Photos");
        first.AddFile("/Photos/beach.jpg", "same bytes");
        first.AddFile("/Photos/other.jpg", "different!");
        var second = new MemoryCloudProvider();
        second.AddFile("/beach.jpg", "same bytes");

        var result = await DuplicateScanner.ScanAsync(
            [DuplicateScanSource.ForAccount(first, "First"), DuplicateScanSource.ForAccount(second, "Second")],
            verifyByDownloading: false,
            new DuplicateScanProgress());

        var group = Assert.Single(result.Groups);
        Assert.Equal(DuplicateConfidence.Likely, group.Confidence);
        Assert.Equal(["First", "Second"], group.Members.Select(m => m.LocationName));
        Assert.False(result.WasCancelled);
    }

    [Fact]
    public async Task DownloadingSettlesLikelyCopies()
    {
        var first = new MemoryCloudProvider();
        first.AddFile("/same.txt", "same bytes");
        first.AddFile("/lookalike.txt", "aaaaaaaaaa");
        var second = new MemoryCloudProvider();
        second.AddFile("/same.txt", "same bytes");
        second.AddFile("/lookalike.txt", "bbbbbbbbbb");

        var result = await DuplicateScanner.ScanAsync(
            [DuplicateScanSource.ForAccount(first, "First"), DuplicateScanSource.ForAccount(second, "Second")],
            verifyByDownloading: true,
            new DuplicateScanProgress());

        var group = Assert.Single(result.Groups);
        Assert.Equal("same.txt", group.Name);
        Assert.Equal(DuplicateConfidence.Identical, group.Confidence);
    }

    [Fact]
    public async Task AnUnreadableAccountIsReportedNotFatal()
    {
        var broken = new MemoryCloudProvider();
        broken.UnlistableFolders.Add("/");
        var fine = new MemoryCloudProvider();
        fine.AddFile("/a.txt", "x");

        var result = await DuplicateScanner.ScanAsync(
            [DuplicateScanSource.ForAccount(broken, "Broken"), DuplicateScanSource.ForAccount(fine, "Fine")],
            verifyByDownloading: false,
            new DuplicateScanProgress());

        Assert.Equal(["Broken"], result.FailedSources);
        Assert.Empty(result.Groups);
    }

    [Fact]
    public async Task CancellingKeepsWhatWasFound()
    {
        var provider = new MemoryCloudProvider();
        provider.AddFile("/a.txt", "x");
        using var cancel = new CancellationTokenSource();
        await cancel.CancelAsync();

        var result = await DuplicateScanner.ScanAsync([DuplicateScanSource.ForAccount(provider, "A")], false, new DuplicateScanProgress(), cancel.Token);

        Assert.True(result.WasCancelled);
        Assert.Empty(result.Groups);
    }

    // MARK: - Deleting

    [Fact]
    public async Task DeletesACopyThatIsUnchanged()
    {
        var provider = new MemoryCloudProvider();
        provider.AddFile("/a.txt", "12345");
        var entry = new DuplicateEntry(provider.AccountId, provider.ProviderType, "A", "/a.txt", "a.txt", "/", 5, null, [], false);

        await DuplicateScanner.DeleteAsync(entry, provider);

        Assert.False(provider.Exists("/a.txt"));
    }

    [Fact]
    public async Task RefusesToDeleteACopyThatChanged()
    {
        var provider = new MemoryCloudProvider();
        provider.AddFile("/a.txt", "123456");
        var entry = new DuplicateEntry(provider.AccountId, provider.ProviderType, "A", "/a.txt", "a.txt", "/", 5, null, [], false);

        await Assert.ThrowsAsync<FileFluss.Core.Providers.CloudProviderException>(() => DuplicateScanner.DeleteAsync(entry, provider));
        Assert.True(provider.Exists("/a.txt"));
    }

    [Fact]
    public void AGroupLeftWithOneCopyDisappears()
    {
        var a = Local("/x/a", hashes: [new ContentHash(HashKind.Sha256, "aa")]);
        var b = Local("/y/a", hashes: [new ContentHash(HashKind.Sha256, "aa")]);
        var c = Local("/z/a", hashes: [new ContentHash(HashKind.Sha256, "aa")]);
        var groups = DuplicateDetector.FindGroups([a, b, c]);

        var afterOne = DuplicateScanner.Without(groups, a);
        Assert.Equal(2, Assert.Single(afterOne).Members.Count);
        Assert.Empty(DuplicateScanner.Without(afterOne, b));
    }

    // MARK: - Local hashing with a prefix prefilter

    /// <summary>
    /// Comparing beginnings first skips reading files that can't be copies, and the groups come
    /// out exactly as they do when every file is hashed in full: same-named files that differ
    /// (at the start or only at the end) stay apart, copies are identical.
    /// </summary>
    [Fact]
    public async Task ThePrefixPrefilterGivesTheGroupsFullHashingGives()
    {
        var folder = Path.Combine(Path.GetTempPath(), $"dup-prefix-{Guid.NewGuid():N}");
        Directory.CreateDirectory(folder);
        try
        {
            const int size = DuplicateScanner.PrefixBytes * 3;
            byte[] Bytes(byte fill, byte? last = null)
            {
                var bytes = Enumerable.Repeat(fill, size).ToArray();
                if (last is { } l)
                {
                    bytes[^1] = l;
                }

                return bytes;
            }

            var files = new (string Name, byte[] Content)[]
            {
                ("photo.jpg", Bytes(1)),
                ("photo.jpg", Bytes(1)),          // a copy
                ("photo.jpg", Bytes(2)),          // same name, different from the first byte
                ("photo.jpg", Bytes(1, last: 9)), // same name, differs only at the very end
                ("other.bin", Bytes(3)),          // unique beginning, different name
            };
            var entries = new List<DuplicateEntry>();
            for (var i = 0; i < files.Length; i++)
            {
                var sub = Path.Combine(folder, i.ToString(System.Globalization.CultureInfo.InvariantCulture));
                Directory.CreateDirectory(sub);
                var path = Path.Combine(sub, files[i].Name);
                await File.WriteAllBytesAsync(path, files[i].Content);
                entries.Add(new DuplicateEntry(null, null, "This PC", path, files[i].Name, sub, size, null, [], true));
            }

            var prefiltered = await DuplicateScanner.HashLocalCandidatesAsync(entries, new DuplicateScanProgress(), CancellationToken.None);
            var full = new List<DuplicateEntry>();
            foreach (var entry in entries)
            {
                full.Add(entry with { Hashes = await MultiHasher.HashFileAsync(entry.Path, new HashSet<HashKind> { HashKind.Sha256 }) });
            }

            static string[][] Shape(IEnumerable<DuplicateGroup> groups)
                => groups.Select(g => g.Members.Select(m => m.Path).Order(StringComparer.Ordinal).Prepend(g.Confidence.ToString()).ToArray()).OrderBy(g => g[1], StringComparer.Ordinal).ToArray();

            var expected = Shape(DuplicateDetector.FindGroups(full));
            Assert.Equal(expected, Shape(DuplicateDetector.FindGroups(prefiltered)));
            var group = Assert.Single(expected);
            Assert.Equal([nameof(DuplicateConfidence.Identical), entries[0].Path, entries[1].Path], group);

            // The files whose beginning matched no other's weren't read in full.
            Assert.DoesNotContain(prefiltered, e => e.Path == entries[2].Path || e.Path == entries[4].Path);
            Assert.All(prefiltered, e => Assert.NotEmpty(e.Hashes));
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    /// <summary>A size with a cloud copy among it hashes every local file in full: the cloud's hash compares whole files.</summary>
    [Fact]
    public async Task ASizeWithACloudCopyIsHashedInFull()
    {
        var folder = Path.Combine(Path.GetTempPath(), $"dup-prefix-{Guid.NewGuid():N}");
        Directory.CreateDirectory(folder);
        try
        {
            const int size = DuplicateScanner.PrefixBytes * 2;
            var path = Path.Combine(folder, "a.bin");
            await File.WriteAllBytesAsync(path, Enumerable.Repeat((byte)7, size).ToArray());
            var entries = new List<DuplicateEntry>
            {
                new(null, null, "This PC", path, "a.bin", folder, size, null, [], true),
                Cloud("/a.bin", CloudProviderType.GoogleDrive, GoogleAccount, size, Md5A),
            };

            var hashed = await DuplicateScanner.HashLocalCandidatesAsync(entries, new DuplicateScanProgress(), CancellationToken.None);

            Assert.Equal(2, hashed.Count);
            Assert.Contains(hashed[0].Hashes, h => h.Kind == HashKind.Md5);
        }
        finally
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    [Fact]
    public void LocationNamesAreLocalized()
        => Assert.False(string.IsNullOrEmpty(DuplicateScanSource.ForLocal(Path.GetTempPath()).LocationName));
}
