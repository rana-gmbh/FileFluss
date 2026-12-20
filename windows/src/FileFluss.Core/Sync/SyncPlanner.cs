// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Sync;

/// <summary>
/// Builds sync plans: enumerates both endpoints, then diffs the two flat lists according to
/// the chosen mode. Compare Folders uses the same enumeration.
/// </summary>
public static class SyncPlanner
{
    /// <summary>
    /// Cloud APIs truncate timestamps to whole seconds and FAT-like file systems have
    /// 2-second granularity, so dates within this window count as equal. Compare uses the same.
    /// </summary>
    public static readonly TimeSpan ModificationDateTolerance = TimeSpan.FromSeconds(2);

    // MARK: - Enumeration

    /// <summary>
    /// Everything beneath the endpoint, flattened, parents before children. Local hidden and
    /// system items are skipped (macOS skipped hidden files the same way), and a junction or
    /// symlinked folder is listed but not entered — following one can loop forever. A folder
    /// that can't be listed fails the whole enumeration: a plan built on a partial listing
    /// would delete or re-copy what it didn't see.
    /// </summary>
    /// <param name="onProgress">Called with the running entry count after each folder, from the enumerating thread.</param>
    /// <param name="hiddenPaths">
    /// Collects the relative paths of the local hidden and system items that were skipped, so a
    /// sync can leave the other side's copies of them alone too (see <see cref="Plan"/>).
    /// </param>
    /// <param name="exclusions">
    /// The user's sync exclusions: a matching item is left out, and an excluded folder isn't
    /// entered at all, so excluding a large one makes the scan faster too.
    /// </param>
    /// <param name="excludedPaths">Collects the relative paths of the items <paramref name="exclusions"/> left out (not their contents).</param>
    /// <exception cref="CloudProviderException">
    /// A cloud listing named an item that climbs out of the folder (<c>..</c>). The scan stops:
    /// skipping the entry would let Mirror delete it instead.
    /// </exception>
    /// <summary>Why a sync refuses a locked Cryptomator vault (macOS <c>SyncPlannerError.vaultLocked</c>).</summary>
    public static string VaultLockedText(string name) => L("\"{0}\" is a locked Cryptomator vault. Unlock it to sync its files.", name);

    public static async Task<IReadOnlyList<SyncEntry>> EnumerateAsync(
        SyncEndpoint endpoint,
        CancellationToken cancellationToken = default,
        Action<int>? onProgress = null,
        ICollection<string>? hiddenPaths = null,
        SyncExclusions? exclusions = null,
        ICollection<string>? excludedPaths = null)
    {
        if (!endpoint.IsUsable)
        {
            throw new InvalidOperationException("\"This PC\" can't be enumerated as a folder.");
        }

        var provider = endpoint.Provider;
        var local = provider.IsLocal;
        var results = new List<SyncEntry>();
        var pending = new Queue<(string Path, string Key)>();
        pending.Enqueue((endpoint.Path, string.Empty));
        while (pending.Count > 0)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var (path, key) = pending.Dequeue();
            var items = await provider.ListDirectoryAsync(path, cancellationToken).ConfigureAwait(false);
            if (!local && key.Length == 0 && Cryptomator.CryptomatorVaultProvider.LooksLikeVault(items))
            {
                // An unlocked vault lists its cleartext here. A locked one shows its
                // ciphertext, which no sync may touch: Mirror would damage the vault.
                throw CloudProviderException.CommandFailed(VaultLockedText(endpoint.FolderName));
            }

            foreach (var item in items)
            {
                var childKey = key.Length == 0 ? item.Name : key + "/" + item.Name;
                if (local && item.IsHidden)
                {
                    hiddenPaths?.Add(childKey);
                    continue;
                }

                if (item.Role == CloudItemRole.VirtualContainer)
                {
                    // A synthetic grouping node (Google Drive's "Shared drives"): not a folder
                    // anything can be created in or deleted from.
                    continue;
                }

                if (!local && CloudPath.IsTraversalName(item.Name))
                {
                    // The name comes from the server. A hostile one could list "../../x".
                    throw CloudProviderException.CommandFailed(
                        L("The server listed an unsafe path (“{0}”), so the sync was stopped.", item.Path));
                }

                if (exclusions is { IsEmpty: false } && exclusions.Excludes(item.Name))
                {
                    excludedPaths?.Add(childKey);
                    continue;
                }

                results.Add(new SyncEntry(
                    childKey,
                    item.IsDirectory,
                    item.IsDirectory ? 0 : item.Size,
                    item.ModificationDate,
                    item.CreationDate > CloudFileItem.UnknownDate ? item.CreationDate : null));

                if (item.IsDirectory && !(local && item.IsSymlink))
                {
                    pending.Enqueue((item.Path, childKey));
                }
            }

            onProgress?.Invoke(results.Count);
        }

        return results;
    }

    // MARK: - Planning

    /// <summary>
    /// The operations that make the destination match the source under <paramref name="mode"/>.
    /// </summary>
    /// <param name="ignoreCase">
    /// Match names case-insensitively. Pass true whenever either side is the local disk: NTFS
    /// treats "Photo.JPG" and "photo.jpg" as one file, and a case-sensitive mirror would copy
    /// one onto the other and then delete the result as "extra".
    /// </param>
    /// <param name="dateTolerance">How far apart two dates may be and still mean the same moment; <see cref="DateToleranceFor"/>.</param>
    /// <param name="hiddenPaths">
    /// Local items <see cref="EnumerateAsync"/> skipped as hidden or system. When the local
    /// disk is involved their counterparts on the other side are left alone as well.
    /// </param>
    /// <param name="exclusions">The user's sync exclusions, left out on both sides.</param>
    public static SyncPlan Plan(
        IReadOnlyList<SyncEntry> sourceEntries,
        IReadOnlyList<SyncEntry> destinationEntries,
        SyncMode mode,
        PlanDirection direction,
        bool sourceIsCloud,
        bool destinationIsCloud,
        bool ignoreCase = false,
        TimeSpan? dateTolerance = null,
        IReadOnlyCollection<string>? hiddenPaths = null,
        SyncExclusions? exclusions = null)
    {
        var tolerance = dateTolerance ?? ModificationDateTolerance;
        exclusions ??= SyncExclusions.None;

        // Names match regardless of Unicode form (a Mac's NFD "Café" is the PC's NFC one), and —
        // when files from a server land on the local disk — under the name they actually get
        // there: "a:b" arrives as "a_b", and matching the raw name would make every mirror
        // download the file again and then delete the copy as "extra". A name the local disk
        // already holds is legal there and stays as it is: "fixing" it anyway (a leading space
        // trimmed, a long name cut to 200) made a local → local mirror delete the correctly
        // named copy and write a renamed one.
        var comparer = FileNames.MatchComparer(ignoreCase);
        var sanitizeSource = sourceIsCloud && !destinationIsCloud;
        string KeyOf(string sourceRelativePath) => sanitizeSource ? LocalKey(sourceRelativePath) : sourceRelativePath;
        string SourceKey(SyncEntry entry) => KeyOf(entry.RelativePath);

        // A local scan skips hidden files, so without this the cloud's ".git" and ".env" look
        // like extras and Mirror deletes them. Scanning them locally instead would upload
        // secrets nobody chose to upload, so hidden files stay out of any sync that touches
        // the local disk — dotfiles on both sides, and whatever Windows marks hidden here.
        if (!sourceIsCloud || !destinationIsCloud)
        {
            var hidden = new HashSet<string>(comparer);
            foreach (var path in hiddenPaths ?? [])
            {
                hidden.Add(path);
                hidden.Add(LocalKey(path));
            }

            bool IsHidden(SyncEntry entry)
            {
                if (entry.IsDotHidden)
                {
                    return true;
                }

                if (hidden.Count == 0)
                {
                    return false;
                }

                var parts = entry.RelativePath.Split('/');
                for (var i = 1; i <= parts.Length; i++)
                {
                    var prefix = string.Join('/', parts, 0, i);
                    if (hidden.Contains(prefix) || hidden.Contains(LocalKey(prefix)))
                    {
                        return true;
                    }
                }

                return false;
            }

            sourceEntries = sourceEntries.Where(e => !IsHidden(e)).ToList();
            destinationEntries = destinationEntries.Where(e => !IsHidden(e)).ToList();
        }

        // What the user excluded is out on both sides: neither copied nor, since the
        // destination's copy isn't seen either, deleted. A scan already leaves it out; this keeps
        // a plan honest whatever it's fed. A source name that lands under another name ("a:b"
        // as "a_b") is out when either is.
        if (!exclusions.IsEmpty)
        {
            sourceEntries = sourceEntries
                .Where(e => !exclusions.ExcludesPath(e.RelativePath) && !(sanitizeSource && exclusions.ExcludesPath(LocalKey(e.RelativePath))))
                .ToList();
            destinationEntries = exclusions.Filter(destinationEntries);
        }

        var destinationMap = new Dictionary<string, SyncEntry>(destinationEntries.Count, comparer);
        foreach (var entry in destinationEntries)
        {
            destinationMap[entry.RelativePath] = entry;
        }

        // Ordinal order puts a folder before everything inside it, so folders are created
        // before their children — and decides which of two colliding names keeps the name.
        var sorted = sourceEntries.OrderBy(e => e.RelativePath, StringComparer.Ordinal).ToList();

        // Where each source item lands (its key on the destination side), by source path. Two
        // source names can be one name on the destination: "README.md" and "Readme.md" from a
        // case-sensitive server onto NTFS, a Mac's NFD "Café" beside an NFC one, "a:b" beside
        // "a_b". Only one of them can have it; copying both there overwrote one with the other
        // and still said "Synced", and the engine's "(2)" for the other was deleted as "extra"
        // by the next mirror, which then wrote a "(3)". So the first in ordinal order keeps the
        // name and each later one gets "name (2)" — picked from the source's names alone, so
        // every run picks the same name and finds the copy already there. A renamed folder
        // takes its contents along.
        var targetOf = new Dictionary<string, string>(sorted.Count, StringComparer.Ordinal);
        var targets = new HashSet<string>(sorted.Count, comparer);
        var collisions = new HashSet<string>(StringComparer.Ordinal);
        // Every source's natural key plus every target picked so far: what a "(2)" must avoid.
        // Built at the first collision and kept up to date after it — one set for the whole
        // run, not a copy of both per collision.
        HashSet<string>? taken = null;
        foreach (var entry in sorted)
        {
            var slash = entry.RelativePath.LastIndexOf('/');
            var name = entry.RelativePath[(slash + 1)..];
            var parentTarget = slash < 0
                ? string.Empty
                : targetOf.TryGetValue(entry.RelativePath[..slash], out var parent) ? parent : KeyOf(entry.RelativePath[..slash]);
            var leaf = sanitizeSource ? SafeLocalPath.FileName(name) : name;
            var target = parentTarget.Length == 0 ? leaf : parentTarget + "/" + leaf;
            if (targets.Add(target))
            {
                taken?.Add(target);
            }
            else
            {
                if (taken is null)
                {
                    taken = new HashSet<string>(sorted.Select(SourceKey), comparer);
                    taken.UnionWith(targets);
                }

                target = UniqueName(target, taken, exclusions);
                targets.Add(target);
                taken.Add(target);
                collisions.Add(entry.RelativePath);
            }

            targetOf[entry.RelativePath] = target;
        }

        // Where a target lands: folders that already exist keep the destination's own spelling
        // (its case and Unicode form — otherwise a file would go to a folder that isn't there),
        // new components are named as the destination will name them.
        string DestinationPathFor(string target)
        {
            var parts = target.Split('/');
            var landed = string.Empty;
            for (var i = 0; i < parts.Length; i++)
            {
                if (destinationMap.TryGetValue(string.Join('/', parts, 0, i + 1), out var match))
                {
                    landed = match.RelativePath;
                    continue;
                }

                landed = landed.Length == 0 ? parts[i] : landed + "/" + parts[i];
            }

            return landed;
        }

        // Names a renamed copy must not take: anything on either side, and earlier renames.
        HashSet<string>? additiveTaken = null;

        var operations = new List<SyncOperation>();
        int adds = 0, replaces = 0, deletes = 0, folderAdds = 0, folderDeletes = 0, typeClashes = 0, folderTypeClashes = 0;
        long bytesMoved = 0;
        long netDelta = 0;

        // Source folders that can't be created because a file of that name is at the
        // destination, in a mode that never deletes: neither they nor anything in them is
        // planned (their contents would only fail, on every run).
        HashSet<string>? blockedFolders = null;

        foreach (var entry in sorted)
        {
            if (blockedFolders is not null && UnderAny(entry.RelativePath, blockedFolders))
            {
                continue;
            }

            var target = targetOf[entry.RelativePath];
            var renamed = collisions.Contains(entry.RelativePath);
            if (destinationMap.TryGetValue(target, out var existing))
            {
                // On both sides. A folder already exists; its contents are planned one by one.
                if (entry.IsDirectory)
                {
                    if (!existing.IsDirectory)
                    {
                        // A file at the destination where the source has a folder. Skipping it
                        // as "exists" planned the folder's contents beneath a file, where they
                        // failed on every run and the file was never replaced.
                        if (mode == SyncMode.Mirror)
                        {
                            // The file goes first, then the folder is created in its place
                            // (the executor clears such files before creating folders).
                            operations.Add(new SyncOperation(SyncOperationKind.Delete, existing.RelativePath, false, existing.Size) { ClearsTheWay = true });
                            deletes++;
                            netDelta -= existing.Size;
                            operations.Add(new SyncOperation(SyncOperationKind.Add, entry.RelativePath, true, 0)
                            {
                                DestinationRelativePath = existing.RelativePath,
                                SourceModificationDate = entry.ModificationDate,
                                IsCollisionRename = renamed,
                            });
                            folderAdds++;
                        }
                        else
                        {
                            (blockedFolders ??= new HashSet<string>(StringComparer.Ordinal)).Add(entry.RelativePath);
                            folderTypeClashes++;
                        }
                    }

                    continue;
                }

                switch (mode)
                {
                    case SyncMode.Mirror:
                        if (FilesLookIdentical(entry, existing, tolerance))
                        {
                            continue;
                        }

                        operations.Add(Replace(entry, existing.RelativePath, renamed));
                        replaces++;
                        bytesMoved += entry.Size;
                        netDelta += entry.Size - existing.Size;
                        break;

                    case SyncMode.Newer:
                        if (existing.IsDirectory)
                        {
                            // Replacing a folder with a file would delete the folder, and this
                            // mode promises never to delete.
                            typeClashes++;
                            continue;
                        }

                        if (entry.ModificationDate - existing.ModificationDate > tolerance)
                        {
                            operations.Add(Replace(entry, existing.RelativePath, renamed));
                            replaces++;
                            bytesMoved += entry.Size;
                            netDelta += entry.Size - existing.Size;
                        }

                        break;

                    case SyncMode.Additive:
                        if (additiveTaken is null)
                        {
                            additiveTaken = new HashSet<string>(destinationMap.Keys, comparer);
                            additiveTaken.UnionWith(targets);
                        }

                        var unique = UniqueName(DestinationPathFor(target), additiveTaken, exclusions);
                        additiveTaken.Add(unique);
                        operations.Add(new SyncOperation(SyncOperationKind.AddRenamed, entry.RelativePath, false, entry.Size)
                        {
                            DestinationRelativePath = unique,
                            SourceModificationDate = entry.ModificationDate,
                        });
                        adds++;
                        bytesMoved += entry.Size;
                        netDelta += entry.Size;
                        break;
                }
            }
            else
            {
                // A renamed file is an add under another name; a renamed folder is still just
                // created (at its new path), and its contents follow it there.
                var kind = renamed && !entry.IsDirectory ? SyncOperationKind.AddRenamed : SyncOperationKind.Add;
                operations.Add(new SyncOperation(kind, entry.RelativePath, entry.IsDirectory, entry.Size)
                {
                    DestinationRelativePath = DestinationPathFor(target),
                    SourceModificationDate = entry.ModificationDate,
                    IsCollisionRename = renamed,
                });
                if (entry.IsDirectory)
                {
                    folderAdds++;
                }
                else
                {
                    adds++;
                }

                bytesMoved += entry.Size;
                netDelta += entry.Size;
            }
        }

        if (mode == SyncMode.Mirror)
        {
            // Extra items on the destination go, deepest first so children precede their parents.
            var extra = destinationEntries
                .Where(e => !targets.Contains(e.RelativePath))
                .OrderByDescending(e => e.RelativePath.Length)
                .ThenBy(e => e.RelativePath, StringComparer.Ordinal);
            foreach (var entry in extra)
            {
                operations.Add(new SyncOperation(SyncOperationKind.Delete, entry.RelativePath, entry.IsDirectory, entry.Size));
                if (entry.IsDirectory)
                {
                    folderDeletes++;
                }
                else
                {
                    deletes++;
                }

                netDelta -= entry.Size;
            }
        }

        return new SyncPlan(
            mode,
            direction,
            operations,
            adds,
            replaces,
            deletes,
            folderAdds,
            folderDeletes,
            DownloadBytes: sourceIsCloud ? bytesMoved : 0,
            UploadBytes: destinationIsCloud ? bytesMoved : 0,
            TotalBytes: bytesMoved,
            NetDestinationDelta: netDelta)
        {
            SourceEntryCount = sourceEntries.Count,
            DestinationEntryCount = destinationEntries.Count,
            TypeClashes = typeClashes,
            FolderTypeClashes = folderTypeClashes,
        };
    }

    /// <summary>SFTP and FTP listings come from <c>ls -l</c>-style data, which shows minutes at best.</summary>
    public static readonly TimeSpan MinuteDateTolerance = TimeSpan.FromSeconds(60);

    /// <summary>How far apart two dates may be and still mean the same moment, for a sync between these two sides.</summary>
    public static TimeSpan DateToleranceFor(SyncEndpoint source, SyncEndpoint destination)
    {
        static bool UsesMinuteDates(SyncEndpoint endpoint)
            => endpoint.Provider is CloudProvider { ProviderType: CloudProviderType.Sftp or CloudProviderType.Ftp };

        return UsesMinuteDates(source) || UsesMinuteDates(destination) ? MinuteDateTolerance : ModificationDateTolerance;
    }

    /// <summary>A relative path as the local disk will spell it: each component made legal (<see cref="SafeLocalPath.FileName"/>).</summary>
    /// <summary>Whether <paramref name="relativePath"/> is inside one of <paramref name="folders"/>.</summary>
    private static bool UnderAny(string relativePath, HashSet<string> folders)
    {
        for (var slash = relativePath.LastIndexOf('/'); slash > 0; slash = relativePath.LastIndexOf('/', slash - 1))
        {
            if (folders.Contains(relativePath[..slash]))
            {
                return true;
            }
        }

        return false;
    }

    internal static string LocalKey(string relativePath)
        => string.Join('/', relativePath.Split('/').Select(SafeLocalPath.FileName));

    private static SyncOperation Replace(SyncEntry entry, string destinationRelativePath, bool collisionRename)
        => new(SyncOperationKind.Replace, entry.RelativePath, false, entry.Size)
        {
            DestinationRelativePath = destinationRelativePath,
            SourceModificationDate = entry.ModificationDate,
            IsCollisionRename = collisionRename,
        };

    /// <summary>Same size and a modification date within the tolerance: treated as the same file.</summary>
    public static bool FilesLookIdentical(SyncEntry a, SyncEntry b, TimeSpan tolerance)
        => a.Size == b.Size && (a.ModificationDate - b.ModificationDate).Duration() <= tolerance;

    /// <summary>
    /// "sub/name (2).ext" — the first free "name (n)" in the same folder. Never an excluded name:
    /// the destination's file of that name is invisible to the plan and would be overwritten, and
    /// the copy would never be seen again on a later run.
    /// </summary>
    internal static string UniqueName(string relativePath, ISet<string> taken, SyncExclusions? exclusions = null)
    {
        var slash = relativePath.LastIndexOf('/');
        var folder = slash >= 0 ? relativePath[..(slash + 1)] : string.Empty;
        var name = relativePath[(slash + 1)..];
        var dot = name.LastIndexOf('.');
        var (stem, extension) = dot > 0 ? (name[..dot], name[dot..]) : (name, string.Empty);
        for (var index = 2; ; index++)
        {
            var candidate = $"{folder}{stem} ({index}){extension}";
            if (!taken.Contains(candidate) && exclusions?.ExcludesPath(candidate) != true)
            {
                return candidate;
            }
        }
    }
}
