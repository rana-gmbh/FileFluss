// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Security.Cryptography;
using System.Text;
using FileFluss.Core.Models;

namespace FileFluss.Core.Duplicates;

/// <summary>The algorithm behind a <see cref="ContentHash"/>.</summary>
public enum HashKind
{
    Md5,
    Sha1,
    Sha256,

    /// <summary>Dropbox's <c>content_hash</c>: SHA-256 over the SHA-256 of each 4 MiB block.</summary>
    Dropbox,

    /// <summary>OneDrive for Business's QuickXorHash (base64).</summary>
    QuickXor,

    /// <summary>A service's own fingerprint, comparable only with that service's (<see cref="ContentHash.Service"/>).</summary>
    Service,
}

/// <summary>
/// A file's content hash in a form that can be compared with other files' (macOS
/// <c>ContentHash</c>). Services report hashes in their own algorithms, and most can't be
/// compared with another service's: Google Drive gives MD5, Box SHA-1, Dropbox its own block
/// hash, OneDrive QuickXorHash. Only hashes of the same algorithm say anything about two files.
/// </summary>
/// <param name="Service">For <see cref="HashKind.Service"/>: whose fingerprint it is.</param>
public sealed record ContentHash(HashKind Kind, string Value, CloudProviderType? Service = null)
{
    /// <summary>What FileFluss can work out itself from a file's bytes — what lets a local file be compared with a cloud copy.</summary>
    public static readonly IReadOnlySet<HashKind> Computable = new HashSet<HashKind> { HashKind.Md5, HashKind.Sha1, HashKind.Sha256, HashKind.Dropbox };

    public bool IsComputable => Computable.Contains(Kind);

    /// <summary>
    /// Whether two different values prove two files differ. A service's own fingerprint can
    /// depend on how a file was uploaded (an S3 multipart ETag, Seafile's chunking): equal
    /// values still mean equal content, different ones prove nothing.
    /// </summary>
    public bool MismatchProvesDifference => Kind != HashKind.Service;

    /// <summary>Same algorithm (and, for a service fingerprint, same service).</summary>
    public bool IsComparableWith(ContentHash other) => Kind == other.Kind && Service == other.Service;

    /// <summary>
    /// The hashes hidden in a listing's checksum, as far as their meaning is known. A value of
    /// unknown meaning yields nothing rather than a guess: a wrong guess would declare different
    /// files identical, or identical ones different.
    /// </summary>
    public static IReadOnlyList<ContentHash> Parse(string? checksum, CloudProviderType provider)
    {
        var raw = checksum?.Trim().Trim('"') ?? string.Empty;
        if (raw.Length == 0)
        {
            return [];
        }

        // Nextcloud and ownCloud (any WebDAV server with oc:checksums): "SHA1:… MD5:… ADLER32:…".
        if (raw.Contains(':'))
        {
            var result = new List<ContentHash>();
            foreach (var token in raw.Split([' ', ','], StringSplitOptions.RemoveEmptyEntries))
            {
                var colon = token.IndexOf(':');
                if (colon <= 0)
                {
                    continue;
                }

                var value = token[(colon + 1)..];
                var parsed = token[..colon].ToUpperInvariant() switch
                {
                    "MD5" => Hex(value, 32, HashKind.Md5),
                    "SHA1" => Hex(value, 40, HashKind.Sha1),
                    "SHA256" or "SHA-256" => Hex(value, 64, HashKind.Sha256),
                    _ => null,
                };
                if (parsed is not null)
                {
                    result.Add(parsed);
                }
            }

            return result;
        }

        ContentHash? single = provider switch
        {
            CloudProviderType.GoogleDrive or CloudProviderType.GoogleDrivePicker or CloudProviderType.Koofr or CloudProviderType.Jottacloud
                => Hex(raw, 32, HashKind.Md5),
            CloudProviderType.Box or CloudProviderType.Cloud115 => Hex(raw, 40, HashKind.Sha1),
            CloudProviderType.Dropbox => Hex(raw, 64, HashKind.Dropbox),
            // Personal accounts used to report SHA-1; business ones QuickXor.
            CloudProviderType.OneDrive => Hex(raw, 40, HashKind.Sha1) ?? new ContentHash(HashKind.QuickXor, raw),
            CloudProviderType.PCloud or CloudProviderType.Seafile or CloudProviderType.Filen => new ContentHash(HashKind.Service, raw, provider),
            // One family: the same ETag rules apply whichever S3 it is.
            CloudProviderType.S3 or CloudProviderType.S3Compatible or CloudProviderType.SynologyC2 => new ContentHash(HashKind.Service, raw, CloudProviderType.S3),
            _ => null,
        };
        return single is null ? [] : [single];
    }

    private static ContentHash? Hex(string value, int length, HashKind kind)
        => value.Length == length && value.All(Uri.IsHexDigit) ? new ContentHash(kind, value.ToLowerInvariant()) : null;
}

/// <summary>Works out several content hashes in one pass over a file's bytes (macOS <c>MultiHasher</c>).</summary>
public sealed class MultiHasher : IDisposable
{
    public const int DropboxBlockSize = 4 * 1024 * 1024;

    private readonly IncrementalHash? _md5;
    private readonly IncrementalHash? _sha1;
    private readonly IncrementalHash? _sha256;
    private readonly IncrementalHash? _dropboxBlock;
    private readonly MemoryStream? _dropboxDigests;
    private int _dropboxBlockFill;

    public MultiHasher(IReadOnlySet<HashKind> kinds)
    {
        _md5 = kinds.Contains(HashKind.Md5) ? IncrementalHash.CreateHash(HashAlgorithmName.MD5) : null;
        _sha1 = kinds.Contains(HashKind.Sha1) ? IncrementalHash.CreateHash(HashAlgorithmName.SHA1) : null;
        _sha256 = kinds.Contains(HashKind.Sha256) ? IncrementalHash.CreateHash(HashAlgorithmName.SHA256) : null;
        if (kinds.Contains(HashKind.Dropbox))
        {
            _dropboxBlock = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            _dropboxDigests = new MemoryStream();
        }
    }

    public void Update(ReadOnlySpan<byte> data)
    {
        _md5?.AppendData(data);
        _sha1?.AppendData(data);
        _sha256?.AppendData(data);
        if (_dropboxBlock is null)
        {
            return;
        }

        while (!data.IsEmpty)
        {
            var take = Math.Min(DropboxBlockSize - _dropboxBlockFill, data.Length);
            _dropboxBlock.AppendData(data[..take]);
            _dropboxBlockFill += take;
            data = data[take..];
            if (_dropboxBlockFill == DropboxBlockSize)
            {
                CloseDropboxBlock();
            }
        }
    }

    private void CloseDropboxBlock()
    {
        _dropboxDigests!.Write(_dropboxBlock!.GetHashAndReset());
        _dropboxBlockFill = 0;
    }

    public IReadOnlyList<ContentHash> Finish()
    {
        var result = new List<ContentHash>();
        if (_md5 is not null)
        {
            result.Add(new ContentHash(HashKind.Md5, Hex(_md5.GetHashAndReset())));
        }

        if (_sha1 is not null)
        {
            result.Add(new ContentHash(HashKind.Sha1, Hex(_sha1.GetHashAndReset())));
        }

        if (_sha256 is not null)
        {
            result.Add(new ContentHash(HashKind.Sha256, Hex(_sha256.GetHashAndReset())));
        }

        if (_dropboxBlock is not null)
        {
            if (_dropboxBlockFill > 0)
            {
                CloseDropboxBlock();
            }

            result.Add(new ContentHash(HashKind.Dropbox, Hex(SHA256.HashData(_dropboxDigests!.ToArray()))));
        }

        return result;
    }

    private static string Hex(byte[] digest) => Convert.ToHexStringLower(digest);

    /// <summary>Hashes a file on disk, reading it in blocks.</summary>
    public static async Task<IReadOnlyList<ContentHash>> HashFileAsync(
        string path,
        IReadOnlySet<HashKind> kinds,
        Action<int>? onBytes = null,
        CancellationToken cancellationToken = default)
    {
        using var hasher = new MultiHasher(kinds);
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16, FileOptions.Asynchronous | FileOptions.SequentialScan);
        var buffer = new byte[1 << 20];
        int read;
        while ((read = await stream.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            hasher.Update(buffer.AsSpan(0, read));
            onBytes?.Invoke(read);
        }

        return hasher.Finish();
    }

    public void Dispose()
    {
        _md5?.Dispose();
        _sha1?.Dispose();
        _sha256?.Dispose();
        _dropboxBlock?.Dispose();
        _dropboxDigests?.Dispose();
    }
}

/// <summary>
/// One file seen by a duplicate scan (macOS <c>DuplicateEntry</c>).
/// </summary>
/// <param name="AccountId">The cloud account; null for a file on this PC.</param>
/// <param name="ProviderType">The account's service; null for a file on this PC.</param>
/// <param name="LocationName">The account's name, or "This PC".</param>
/// <param name="ParentPath">The containing folder, as the provider writes paths.</param>
/// <param name="IsReadableLocally">
/// A local file whose bytes are on this PC. A OneDrive or other cloud placeholder isn't:
/// reading it would download it.
/// </param>
public sealed record DuplicateEntry(
    Guid? AccountId,
    CloudProviderType? ProviderType,
    string LocationName,
    string Path,
    string Name,
    string ParentPath,
    long Size,
    DateTimeOffset? ModificationDate,
    IReadOnlyList<ContentHash> Hashes,
    bool IsReadableLocally)
{
    public bool IsLocal => AccountId is null;

    /// <summary>Unique across every source: local paths compare without case, cloud paths with it.</summary>
    public string Id => AccountId is { } id ? $"cloud:{id}:{Path}" : $"local:{Path.ToUpperInvariant()}";
}

public enum DuplicateConfidence
{
    /// <summary>Same size, and the same content hash.</summary>
    Identical,

    /// <summary>Same size and name, but nothing could compare the contents.</summary>
    Likely,
}

/// <summary>Files that are copies of each other.</summary>
public sealed record DuplicateGroup(long Size, DuplicateConfidence Confidence, IReadOnlyList<DuplicateEntry> Members)
{
    public string Id => $"{Size}:{(Members.Count > 0 ? Members[0].Id : string.Empty)}";

    public string Name => Members.Count > 0 ? Members[0].Name : string.Empty;

    /// <summary>What deleting all but one copy would free.</summary>
    public long WastedBytes => Size * Math.Max(0, Members.Count - 1);
}

public enum DuplicateSortOrder
{
    LargestFirst,
    SmallestFirst,
    MostWasted,
    MostCopies,
}

/// <summary>Groups files into copies of each other (macOS <c>DuplicateDetector</c>).</summary>
public static class DuplicateDetector
{
    public enum Relation
    {
        Same,
        Different,
        Unknown,
    }

    /// <summary>
    /// What the two files' hashes say. A strong mismatch wins over a match, since a
    /// contradiction means something is off and "different" is the safe answer.
    /// </summary>
    public static Relation Compare(DuplicateEntry a, DuplicateEntry b)
    {
        var matched = false;
        var mismatched = false;
        foreach (var h in a.Hashes)
        {
            foreach (var k in b.Hashes)
            {
                if (!h.IsComparableWith(k))
                {
                    continue;
                }

                if (string.Equals(h.Value, k.Value, StringComparison.Ordinal))
                {
                    matched = true;
                }
                else if (h.MismatchProvesDifference)
                {
                    mismatched = true;
                }
            }
        }

        return mismatched ? Relation.Different : matched ? Relation.Same : Relation.Unknown;
    }

    /// <summary>
    /// Names compared as a person would: "Photo.JPG" and "photo.jpg" are the same name, and so
    /// are the decomposed form macOS writes and the composed form most services return.
    /// </summary>
    public static string NormalizedName(string name) => name.Normalize(NormalizationForm.FormC).ToLowerInvariant();

    /// <summary>
    /// Groups the copies among <paramref name="entries"/>. Files are only ever compared within
    /// one size. Matching hashes make a group identical; a file whose contents nothing can
    /// compare joins a group of the same name as a likely copy — unless a hash proves it differs
    /// from one of its members.
    /// </summary>
    public static IReadOnlyList<DuplicateGroup> FindGroups(IEnumerable<DuplicateEntry> entries)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var unique = entries.Where(e => e.Size > 0 && seen.Add(e.Id));
        var result = new List<DuplicateGroup>();
        foreach (var bucket in unique.GroupBy(e => e.Size))
        {
            var members = bucket.OrderBy(e => e.Id, StringComparer.Ordinal).ToList();
            if (members.Count > 1)
            {
                result.AddRange(GroupsInBucket(members, bucket.Key));
            }
        }

        return Sort(result, DuplicateSortOrder.LargestFirst);
    }

    private static List<DuplicateGroup> GroupsInBucket(List<DuplicateEntry> members, long size)
    {
        // Union-find over matching hashes.
        var parent = Enumerable.Range(0, members.Count).ToArray();
        int Root(int i)
        {
            while (parent[i] != i)
            {
                parent[i] = parent[parent[i]];
                i = parent[i];
            }

            return i;
        }

        for (var i = 0; i < members.Count; i++)
        {
            for (var j = i + 1; j < members.Count; j++)
            {
                if (Compare(members[i], members[j]) == Relation.Same)
                {
                    parent[Root(j)] = Root(i);
                }
            }
        }

        var clusters = new List<List<int>>();
        var clusterOf = new Dictionary<int, int>();
        for (var i = 0; i < members.Count; i++)
        {
            var root = Root(i);
            if (clusterOf.TryGetValue(root, out var c))
            {
                clusters[c].Add(i);
            }
            else
            {
                clusterOf[root] = clusters.Count;
                clusters.Add([i]);
            }
        }

        // Join clusters by name where no hash can decide either way.
        var merged = new bool[clusters.Count];
        var likely = new bool[clusters.Count];
        var names = members.Select(m => NormalizedName(m.Name)).ToArray();
        for (var i = 0; i < clusters.Count; i++)
        {
            if (merged[i])
            {
                continue;
            }

            for (var j = i + 1; j < clusters.Count; j++)
            {
                if (merged[j])
                {
                    continue;
                }

                var nameLink = false;
                var blocked = false;
                foreach (var a in clusters[i])
                {
                    foreach (var b in clusters[j])
                    {
                        switch (Compare(members[a], members[b]))
                        {
                            case Relation.Different:
                                blocked = true;
                                break;
                            case Relation.Unknown when names[a] == names[b]:
                                nameLink = true;
                                break;
                        }
                    }
                }

                if (nameLink && !blocked)
                {
                    clusters[i].AddRange(clusters[j]);
                    merged[j] = true;
                    likely[i] = true;
                }
            }
        }

        var result = new List<DuplicateGroup>();
        for (var i = 0; i < clusters.Count; i++)
        {
            if (!merged[i] && clusters[i].Count > 1)
            {
                var groupMembers = clusters[i].Select(index => members[index]).Order(MemberOrder.Instance).ToList();
                result.Add(new DuplicateGroup(size, likely[i] ? DuplicateConfidence.Likely : DuplicateConfidence.Identical, groupMembers));
            }
        }

        return result;
    }

    /// <summary>Local copies first, then by place and path.</summary>
    private sealed class MemberOrder : IComparer<DuplicateEntry>
    {
        public static readonly MemberOrder Instance = new();

        public int Compare(DuplicateEntry? a, DuplicateEntry? b)
        {
            if (a is null || b is null)
            {
                return a is null ? (b is null ? 0 : -1) : 1;
            }

            if (a.IsLocal != b.IsLocal)
            {
                return a.IsLocal ? -1 : 1;
            }

            var byPlace = StringComparer.CurrentCultureIgnoreCase.Compare(a.LocationName, b.LocationName);
            return byPlace != 0 ? byPlace : StringComparer.CurrentCultureIgnoreCase.Compare(a.Path, b.Path);
        }
    }

    public static IReadOnlyList<DuplicateGroup> Sort(IEnumerable<DuplicateGroup> groups, DuplicateSortOrder order)
    {
        var list = groups.ToList();
        list.Sort((a, b) =>
        {
            var primary = order switch
            {
                DuplicateSortOrder.LargestFirst => b.Size.CompareTo(a.Size),
                DuplicateSortOrder.SmallestFirst => a.Size.CompareTo(b.Size),
                DuplicateSortOrder.MostWasted => b.WastedBytes.CompareTo(a.WastedBytes),
                _ => b.Members.Count.CompareTo(a.Members.Count),
            };
            if (primary != 0)
            {
                return primary;
            }

            var byName = StringComparer.CurrentCultureIgnoreCase.Compare(a.Name, b.Name);
            return byName != 0 ? byName : string.CompareOrdinal(a.Id, b.Id);
        });
        return list;
    }

    /// <summary>The groups to show: at least <paramref name="minimumSize"/>, likely ones only if asked.</summary>
    public static IReadOnlyList<DuplicateGroup> Visible(IEnumerable<DuplicateGroup> groups, long minimumSize, bool includeLikely, DuplicateSortOrder order)
        => Sort(groups.Where(g => g.Size >= minimumSize && (includeLikely || g.Confidence == DuplicateConfidence.Identical)), order);

    /// <summary>
    /// <see cref="Visible"/>, kept until one of its inputs changes. The results window needs it
    /// for the list and for the summary above it, and redraws whenever a delete starts or ends:
    /// a filter and a culture-aware sort over every group each time. Not thread-safe (UI thread).
    /// </summary>
    public sealed class VisibleGroupsMemo
    {
        private (int Version, long MinimumSize, bool IncludeLikely, DuplicateSortOrder Order)? _key;
        private IReadOnlyList<DuplicateGroup> _value = [];

        /// <summary>How often the groups were actually worked out (for tests).</summary>
        public int Computations { get; private set; }

        /// <param name="version">Has to change whenever <paramref name="groups"/> does.</param>
        public IReadOnlyList<DuplicateGroup> Groups(IReadOnlyList<DuplicateGroup> groups, int version, long minimumSize, bool includeLikely, DuplicateSortOrder order)
        {
            var key = (version, minimumSize, includeLikely, order);
            if (_key == key)
            {
                return _value;
            }

            _value = Visible(groups, minimumSize, includeLikely, order);
            _key = key;
            Computations++;
            return _value;
        }
    }

    // MARK: - Hash planning

    /// <summary>
    /// What a local file in this size bucket has to be hashed with: SHA-256 for other local
    /// files, plus whatever the cloud copies of that size report that FileFluss can work out too.
    /// </summary>
    public static IReadOnlySet<HashKind> KindsToCompute(IEnumerable<DuplicateEntry> bucket)
    {
        var kinds = new HashSet<HashKind> { HashKind.Sha256 };
        foreach (var entry in bucket)
        {
            foreach (var hash in entry.Hashes)
            {
                if (hash.IsComputable)
                {
                    kinds.Add(hash.Kind);
                }
            }
        }

        return kinds;
    }

    /// <summary>
    /// The cloud copies of a likely group that have to be downloaded so every pair in it can be
    /// compared by content. A downloaded file gets every hash the group needs. A copy keeps its
    /// service's hash when that hash can be compared with each copy already accepted; any other
    /// has to come down.
    /// </summary>
    public static IReadOnlyList<DuplicateEntry> DownloadsNeeded(DuplicateGroup group)
    {
        if (group.Confidence != DuplicateConfidence.Likely)
        {
            return [];
        }

        var target = KindsToCompute(group.Members);
        bool HasTarget(DuplicateEntry entry) => entry.Hashes.Any(h => target.Contains(h.Kind));
        int Rank(DuplicateEntry entry) => entry.IsReadableLocally ? 0 : HasTarget(entry) ? 1 : 2;

        var ordered = group.Members.Select((entry, index) => (entry, index))
            .OrderBy(x => Rank(x.entry)).ThenBy(x => x.index).Select(x => x.entry);
        var accepted = new List<DuplicateEntry>();
        var needed = new List<DuplicateEntry>();
        foreach (var entry in ordered)
        {
            if (entry.IsLocal)
            {
                // Already hashed, or a placeholder that can't be read without downloading —
                // which this scan doesn't do for local files.
                if (entry.IsReadableLocally)
                {
                    accepted.Add(entry);
                }

                continue;
            }

            if (!HasTarget(entry) || accepted.Any(other => Compare(entry, other) == Relation.Unknown))
            {
                needed.Add(entry);
            }
            else
            {
                accepted.Add(entry);
            }
        }

        return needed;
    }
}
