// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

namespace FileFluss.Core.IO;

/// <summary>
/// The cloud file cache under <see cref="StagingLocation"/>: its size for Settings → Storage,
/// Clear, and the launch-time auto-maintenance (prune entries older than N days, then
/// enforce a size cap oldest-first) — macOS <c>CacheManager</c>.
///
/// <para>Age is when a file was cached (its creation time), not its modification time:
/// cached copies carry the cloud file's own date, which may be years old.</para>
/// </summary>
public static class CacheManager
{
    public const int MinSizeMB = 100;
    public const int MaxSizeMB = 10_000;

    private static IEnumerable<string> CacheFiles()
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var root in StagingLocation.CacheScanRoots())
        {
            if (!Directory.Exists(root))
            {
                continue;
            }

            IEnumerable<string> files;
            try
            {
                files = Directory.EnumerateFiles(root, "*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }).ToList();
            }
            catch (IOException)
            {
                continue;
            }

            foreach (var file in files)
            {
                if (seen.Add(file))
                {
                    yield return file;
                }
            }
        }
    }

    public static Task<long> SizeAsync(CancellationToken cancellationToken = default)
        => Task.Run(() =>
        {
            long total = 0;
            foreach (var file in CacheFiles())
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    total += new FileInfo(file).Length;
                }
                catch (IOException)
                {
                }
            }

            return total;
        }, cancellationToken);

    /// <summary>
    /// Deletes everything cached. Files in use (an open document) are left alone, and so are
    /// opened copies the user has edited (<see cref="HoldsUserEdits"/>): they are not cache.
    /// </summary>
    public static Task ClearAsync()
        => Task.Run(() =>
        {
            foreach (var file in CacheFiles())
            {
                if (!HoldsUserEdits(file))
                {
                    TryDelete(file);
                }
            }

            foreach (var root in StagingLocation.CacheScanRoots())
            {
                RemoveEmptyDirectories(root);
            }
        });

    public static Task RunAutoMaintenanceAsync(int maxAgeDays, int maxSizeMB)
        => Task.Run(() => Maintain(DateTime.UtcNow.AddDays(-maxAgeDays), maxSizeMB));

    /// <summary>
    /// Trims the cache to <paramref name="maxSizeMB"/>, oldest first — run when the limit is
    /// changed in Settings, so a lower limit takes effect at once rather than at the next launch
    /// (macOS <c>enforceMaxSize</c>).
    /// </summary>
    public static Task EnforceMaxSizeAsync(int maxSizeMB)
        => Task.Run(() => Maintain(null, maxSizeMB));

    /// <summary>The slider's value as stored: whole 50 MB steps inside the allowed range (macOS <c>commitSliderValue</c>).</summary>
    public static int SnapSliderMB(double value, int minimum = MinSizeMB, int maximum = MaxSizeMB)
        => Math.Clamp((int)Math.Round(value / 50, MidpointRounding.AwayFromZero) * 50, minimum, maximum);

    /// <summary>
    /// The MB field's text as stored: a number clamped to the allowed range, or
    /// <paramref name="current"/> when it isn't one (macOS <c>commitFieldValue</c>).
    /// </summary>
    public static int ParseFieldMB(string text, int current, int minimum = MinSizeMB, int maximum = MaxSizeMB)
    {
        var parsed = int.TryParse(text.Trim(), System.Globalization.NumberStyles.Integer | System.Globalization.NumberStyles.AllowThousands, System.Globalization.CultureInfo.CurrentCulture, out var value)
            ? value
            : current;
        return Math.Clamp(parsed, minimum, maximum);
    }

    /// <summary>
    /// Deletes cached files, oldest first, until <paramref name="entries"/> fit in
    /// <paramref name="limitBytes"/>. A file <paramref name="tryDelete"/> can't remove (an open
    /// document) still counts, so the next-oldest goes instead. Returns what was deleted.
    /// </summary>
    public static IReadOnlyList<string> TrimToLimit(IEnumerable<(string Path, long Size, DateTime Cached)> entries, long limitBytes, Func<string, bool> tryDelete)
    {
        var list = entries.ToList();
        var total = list.Sum(e => e.Size);
        var deleted = new List<string>();
        foreach (var entry in list.OrderBy(e => e.Cached))
        {
            if (total <= limitBytes)
            {
                break;
            }

            if (tryDelete(entry.Path))
            {
                deleted.Add(entry.Path);
                total -= entry.Size;
            }
        }

        return deleted;
    }

    private static void Maintain(DateTime? cutoff, int maxSizeMB)
    {
        var entries = new List<(string Path, long Size, DateTime Cached)>();
        foreach (var file in CacheFiles())
        {
            try
            {
                var info = new FileInfo(file);
                var cached = info.CreationTimeUtc;
                if (HoldsUserEdits(file, cached, info.LastWriteTimeUtc))
                {
                    // Neither aged out nor counted against the limit: it's the user's work,
                    // and counting it would only evict everything else in its place.
                    continue;
                }

                if (cutoff is { } oldest && cached < oldest)
                {
                    TryDelete(file);
                    continue;
                }

                entries.Add((file, info.Length, cached));
            }
            catch (IOException)
            {
            }
        }

        TrimToLimit(entries, (long)maxSizeMB * 1024 * 1024, TryDelete);
        foreach (var root in StagingLocation.CacheScanRoots())
        {
            RemoveEmptyDirectories(root);
        }
    }

    /// <summary>
    /// A file a running transfer may still need: the staging copy of a cloud ↔ cloud transfer
    /// (between its download and its upload nothing holds it open, so Windows would let it be
    /// deleted) or a download in progress. Leftovers of a crashed run are fair game after a day.
    /// </summary>
    internal static bool MayBeInUse(string path, DateTime lastWriteUtc, DateTime nowUtc)
    {
        if (nowUtc - lastWriteUtc > TimeSpan.FromDays(1))
        {
            return false;
        }

        var name = Path.GetFileName(path);
        var folder = Path.GetFileName(Path.GetDirectoryName(path) ?? string.Empty);
        return name.EndsWith(".fileflusspart", StringComparison.OrdinalIgnoreCase) ||
               name.StartsWith("dl-", StringComparison.Ordinal) ||
               folder.StartsWith("transfer-", StringComparison.Ordinal);
    }

    /// <summary>
    /// A copy opened from a cloud panel that an app has saved over since (see
    /// <see cref="CachedCopy"/>), or one already kept aside as "(edited …)": FileFluss doesn't
    /// upload such changes yet, so this copy may be the only one of the user's work. Only the
    /// open cache is judged this way — transfer staging is never handed to an app.
    /// </summary>
    internal static bool HoldsUserEdits(string path, DateTime createdUtc, DateTime modifiedUtc)
        => path.Replace('/', '\\').Contains(@"\FileFluss-Cache\open\", StringComparison.OrdinalIgnoreCase) &&CachedCopy.HoldsEdits(createdUtc, modifiedUtc);

    private static bool HoldsUserEdits(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return HoldsUserEdits(path, info.CreationTimeUtc, info.LastWriteTimeUtc);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            // Unreadable dates: spare it — deleting is the step that can't be undone.
            return true;
        }
    }

    private static bool TryDelete(string path)
    {
        try
        {
            if (MayBeInUse(path, File.GetLastWriteTimeUtc(path), DateTime.UtcNow))
            {
                return false;
            }

            File.Delete(path);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    private static void RemoveEmptyDirectories(string root)
    {
        if (!Directory.Exists(root))
        {
            return;
        }

        foreach (var directory in Directory.EnumerateDirectories(root, "*", SearchOption.AllDirectories).OrderByDescending(d => d.Length).ToList())
        {
            try
            {
                if (!Directory.EnumerateFileSystemEntries(directory).Any())
                {
                    Directory.Delete(directory);
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
            }
        }
    }
}
