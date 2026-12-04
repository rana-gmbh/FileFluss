// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Duplicates;

/// <summary>One place a duplicate scan looks: a cloud account (or a folder in one), or a local folder.</summary>
/// <param name="DisplayName">The account's name (cloud); ignored for local folders.</param>
public sealed record DuplicateScanSource(FileProvider Provider, string RootPath, string DisplayName)
{
    public static DuplicateScanSource ForLocal(string path) => new(LocalFileProvider.Shared, path, string.Empty);

    public static DuplicateScanSource ForAccount(CloudProvider provider, string displayName, string? path = null)
        => new(provider, path ?? provider.RootPath, displayName);

    /// <summary>Distinguishes sources in the list; the same folder from both panels is one entry.</summary>
    public string Id => Provider is CloudProvider cloud ? $"cloud:{cloud.AccountId}:{RootPath}" : $"local:{RootPath.ToUpperInvariant()}";

    public string Title => Provider.IsLocal ? RootPath : Provider.IsRoot(RootPath) ? DisplayName : $"{DisplayName} — {RootPath}";

    /// <summary>What the results call the place a copy is in.</summary>
    public string LocationName => Provider.IsLocal ? L("This PC") : DisplayName;
}

public enum DuplicateScanPhase
{
    Listing,
    Hashing,
    Downloading,
}

/// <summary>Where a scan is; read a few times a second by the window.</summary>
public sealed record DuplicateScanSnapshot(
    DuplicateScanPhase Phase,
    int FilesSeen,
    string Current,
    int Done,
    int Total,
    long BytesDone,
    long BytesTotal);

/// <summary>Counters the scan's workers bump from any thread (macOS <c>DuplicateScanCounters</c>).</summary>
public sealed class DuplicateScanProgress
{
    private readonly Lock _gate = new();
    private DuplicateScanSnapshot _state = new(DuplicateScanPhase.Listing, 0, string.Empty, 0, 0, 0, 0);

    public DuplicateScanSnapshot Snapshot
    {
        get
        {
            lock (_gate)
            {
                return _state;
            }
        }
    }

    internal void Update(Func<DuplicateScanSnapshot, DuplicateScanSnapshot> change)
    {
        lock (_gate)
        {
            _state = change(_state);
        }
    }
}

/// <param name="FailedSources">Sources whose top folder couldn't be read at all.</param>
public sealed record DuplicateScanResult(IReadOnlyList<DuplicateGroup> Groups, IReadOnlyList<string> FailedSources, bool WasCancelled);

/// <summary>
/// Finds files that are copies of each other across cloud accounts and local folders (macOS
/// <c>DuplicateScanner</c>):
/// <list type="number">
/// <item>Every source is walked at once, folder by folder, collecting each file's size and
/// whatever content hash its service reports.</item>
/// <item>Only files that share a size can be copies. Local files among them are read and
/// hashed — with SHA-256, and with whatever algorithm the cloud copies of that size report that
/// FileFluss can compute too (Google Drive's MD5, Box's SHA-1, Dropbox's content hash).</item>
/// <item>Matching hashes make a group identical. Copies nothing can compare — different services,
/// or no hash at all — count as likely duplicates when they share their name too.</item>
/// <item>On request, the cloud copies in likely groups are downloaded and hashed, which turns
/// them into identical groups or splits them.</item>
/// </list>
/// Cancelling returns what was compared so far with <see cref="DuplicateScanResult.WasCancelled"/> set.
/// </summary>
public static class DuplicateScanner
{
    /// <summary>Accounts are listed a folder at a time; more than a few at once only queues requests behind each other.</summary>
    private const int ParallelSources = 4;

    public static async Task<DuplicateScanResult> ScanAsync(
        IReadOnlyList<DuplicateScanSource> sources,
        bool verifyByDownloading,
        DuplicateScanProgress progress,
        CancellationToken cancellationToken = default)
    {
        // 1. Walk.
        var entries = new List<DuplicateEntry>();
        var failed = new List<string>();
        using (var gate = new SemaphoreSlim(ParallelSources))
        {
            var walks = sources.Select(async source =>
            {
                await gate.WaitAsync(CancellationToken.None).ConfigureAwait(false);
                try
                {
                    return await Task.Run(() => WalkAsync(source, progress, cancellationToken), CancellationToken.None).ConfigureAwait(false);
                }
                finally
                {
                    gate.Release();
                }
            }).ToList();
            foreach (var (found, failure) in await Task.WhenAll(walks).ConfigureAwait(false))
            {
                entries.AddRange(found);
                if (failure is not null)
                {
                    failed.Add(failure);
                }
            }
        }

        // 2. Hash local candidates, 3. group.
        var hashed = await HashLocalCandidatesAsync(entries, progress, cancellationToken).ConfigureAwait(false);
        var groups = DuplicateDetector.FindGroups(hashed);

        // 4. Download to settle the likely ones.
        if (verifyByDownloading && !cancellationToken.IsCancellationRequested)
        {
            var providers = sources.Select(s => s.Provider).OfType<CloudProvider>()
                .GroupBy(p => p.AccountId).ToDictionary(g => g.Key, g => g.First());
            var refined = await VerifyLikelyGroupsAsync(groups, hashed, providers, progress, cancellationToken).ConfigureAwait(false);
            groups = DuplicateDetector.FindGroups(refined);
        }

        return new DuplicateScanResult(groups, failed, cancellationToken.IsCancellationRequested);
    }

    // MARK: - Walking

    internal static async Task<(List<DuplicateEntry> Entries, string? Failed)> WalkAsync(
        DuplicateScanSource source,
        DuplicateScanProgress progress,
        CancellationToken cancellationToken)
    {
        var provider = source.Provider;
        var local = provider.IsLocal;
        var cloud = provider as CloudProvider;
        var entries = new List<DuplicateEntry>();
        var pending = new List<string> { source.RootPath };
        var next = 0;
        while (next < pending.Count && !cancellationToken.IsCancellationRequested)
        {
            var path = pending[next++];
            IReadOnlyList<CloudFileItem> items;
            try
            {
                items = await provider.ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception e)
            {
                // An unreadable subfolder must not end the scan; an unreadable root is worth telling the user about.
                SupportLogger.Shared.Log($"Duplicate scan skipped {path}: {e.Message}", "Duplicates");
                if (next == 1)
                {
                    return ([], source.Title);
                }

                continue;
            }

            var files = 0;
            foreach (var item in items)
            {
                if (local && (item.IsHidden || item.IsSymlink))
                {
                    // Hidden and system items are skipped, as on macOS; a junction would be walked twice, or forever.
                    continue;
                }

                if (item.IsDirectory)
                {
                    pending.Add(item.Path);
                    continue;
                }

                if (item.Role != CloudItemRole.Normal || item.Size <= 0)
                {
                    continue;
                }

                files++;
                entries.Add(new DuplicateEntry(
                    cloud?.AccountId,
                    cloud?.ProviderType,
                    source.LocationName,
                    item.Path,
                    item.Name,
                    provider.GetParentPath(item.Path),
                    item.Size,
                    item.HasKnownModificationDate ? item.ModificationDate : null,
                    cloud is null ? [] : ContentHash.Parse(item.Checksum, cloud.ProviderType),
                    local && item.DownloadStatus == CloudDownloadStatus.Local));
            }

            var current = local ? path : $"{source.DisplayName} — {path}";
            progress.Update(s => s with { FilesSeen = s.FilesSeen + files, Current = current });
        }

        return (entries, null);
    }

    // MARK: - Hashing

    /// <summary>Hashes the local files that share their size with another file.</summary>
    internal static async Task<List<DuplicateEntry>> HashLocalCandidatesAsync(
        List<DuplicateEntry> entries,
        DuplicateScanProgress progress,
        CancellationToken cancellationToken)
    {
        var result = entries.ToList();
        var work = new List<(int Index, IReadOnlySet<HashKind> Kinds)>();
        foreach (var bucket in Enumerable.Range(0, result.Count).GroupBy(i => result[i].Size))
        {
            var indices = bucket.ToList();
            if (indices.Count < 2)
            {
                continue;
            }

            var kinds = DuplicateDetector.KindsToCompute(indices.Select(i => result[i]));
            work.AddRange(indices.Where(i => result[i].IsLocal && result[i].IsReadableLocally).Select(i => (i, kinds)));
        }

        var totalBytes = work.Sum(w => result[w.Index].Size);
        progress.Update(s => s with { Phase = DuplicateScanPhase.Hashing, Done = 0, Total = work.Count, BytesDone = 0, BytesTotal = totalBytes });
        foreach (var (index, kinds) in work)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                break;
            }

            var entry = result[index];
            progress.Update(s => s with { Current = entry.Path });
            try
            {
                var hashes = await Task.Run(
                    () => MultiHasher.HashFileAsync(entry.Path, kinds, read => progress.Update(s => s with { BytesDone = s.BytesDone + read }), cancellationToken),
                    CancellationToken.None).ConfigureAwait(false);
                result[index] = entry with { Hashes = hashes };
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                break;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                SupportLogger.Shared.Log($"Duplicate scan couldn't read {entry.Path}: {e.Message}", "Duplicates");
            }

            progress.Update(s => s with { Done = s.Done + 1 });
        }

        return result;
    }

    /// <summary>Downloads the cloud copies in likely groups that nothing else can compare, hashes them, and deletes the download again.</summary>
    internal static async Task<List<DuplicateEntry>> VerifyLikelyGroupsAsync(
        IReadOnlyList<DuplicateGroup> groups,
        List<DuplicateEntry> entries,
        IReadOnlyDictionary<Guid, CloudProvider> providers,
        DuplicateScanProgress progress,
        CancellationToken cancellationToken)
    {
        var work = new List<(DuplicateEntry Entry, IReadOnlySet<HashKind> Kinds)>();
        foreach (var group in groups.Where(g => g.Confidence == DuplicateConfidence.Likely))
        {
            var kinds = DuplicateDetector.KindsToCompute(group.Members);
            work.AddRange(DuplicateDetector.DownloadsNeeded(group).Select(entry => (entry, kinds)));
        }

        if (work.Count == 0)
        {
            return entries;
        }

        var totalBytes = work.Sum(w => w.Entry.Size);
        progress.Update(s => s with { Phase = DuplicateScanPhase.Downloading, Done = 0, Total = work.Count, BytesDone = 0, BytesTotal = totalBytes });
        var updated = new Dictionary<string, IReadOnlyList<ContentHash>>(StringComparer.Ordinal);
        var folder = Path.Combine(Path.GetTempPath(), "FileFluss-duplicates-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            foreach (var (entry, kinds) in work)
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    break;
                }

                if (entry.AccountId is not { } accountId || !providers.TryGetValue(accountId, out var provider))
                {
                    continue;
                }

                progress.Update(s => s with { Current = $"{entry.LocationName} — {entry.Path}" });
                var local = Path.Combine(folder, Guid.NewGuid().ToString("N"));
                try
                {
                    await provider.DownloadFileAsync(entry.Path, local, delta => progress.Update(s => s with { BytesDone = s.BytesDone + delta }), cancellationToken).ConfigureAwait(false);
                    var hashes = await MultiHasher.HashFileAsync(local, kinds, cancellationToken: cancellationToken).ConfigureAwait(false);
                    // Keep the service's own hash beside the computed ones.
                    updated[entry.Id] = [.. entry.Hashes.Where(own => !hashes.Any(h => h.Kind == own.Kind)), .. hashes];
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception e)
                {
                    SupportLogger.Shared.Log($"Duplicate scan couldn't download {entry.Path}: {e.Message}", "Duplicates");
                }
                finally
                {
                    TryDelete(local);
                }

                progress.Update(s => s with { Done = s.Done + 1 });
            }
        }
        finally
        {
            try
            {
                Directory.Delete(folder, recursive: true);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // Left in the temp folder for Windows to clear.
            }
        }

        return entries.Select(e => updated.TryGetValue(e.Id, out var hashes) ? e with { Hashes = hashes } : e).ToList();
    }

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Removed with its folder.
        }
    }

    // MARK: - Deleting a copy

    /// <summary>
    /// Deletes one copy through its provider: a local file goes to the Recycle Bin, a cloud file
    /// is deleted on its service. Refuses when the file has changed since the scan — it may no
    /// longer be the copy the user looked at.
    /// </summary>
    public static async Task DeleteAsync(DuplicateEntry entry, FileProvider provider, CancellationToken cancellationToken = default)
    {
        var current = await provider.GetFileMetadataAsync(entry.Path, cancellationToken).ConfigureAwait(false);
        var currentHashes = provider is CloudProvider cloud ? ContentHash.Parse(current.Checksum, cloud.ProviderType) : [];
        var hashChanged = currentHashes.Any(now => entry.Hashes.Any(h => h.IsComparableWith(now) && h.Value != now.Value));
        if (current.IsDirectory || current.Size != entry.Size || hashChanged)
        {
            throw CloudProviderException.CommandFailed(L("“{0}” has changed since the scan, so it wasn't deleted. Scan again to compare it.", entry.Name));
        }

        await provider.DeleteItemAsync(entry.Path, cancellationToken).ConfigureAwait(false);
        SupportLogger.Shared.Log($"Duplicates: deleted {entry.Path}", "Duplicates");
    }

    /// <summary>The groups after a copy was deleted; a group left with one file is no longer a group.</summary>
    public static IReadOnlyList<DuplicateGroup> Without(IReadOnlyList<DuplicateGroup> groups, DuplicateEntry entry)
    {
        var result = new List<DuplicateGroup>();
        foreach (var group in groups)
        {
            if (!group.Members.Any(m => m.Id == entry.Id))
            {
                result.Add(group);
                continue;
            }

            var members = group.Members.Where(m => m.Id != entry.Id).ToList();
            if (members.Count > 1)
            {
                result.Add(group with { Members = members });
            }
        }

        return result;
    }
}
