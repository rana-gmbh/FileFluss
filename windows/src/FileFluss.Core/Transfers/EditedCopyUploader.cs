// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Transfers;

/// <summary>
/// Sends edits of opened cloud files back to their account (macOS <c>EditedCopyUploader</c>).
/// A cloud file of an account that isn't mapped as a drive opens as a downloaded copy; saving
/// in Word wrote that copy and nothing more, so the server kept the old version. Every copy
/// FileFluss opens is now watched while it runs, and a save goes up on its own, shown in the
/// transfers list like any other upload.
/// <list type="bullet">
/// <item>A save is uploaded once the copy has stopped changing for one pass, so a save still
/// being written never goes up half done.</item>
/// <item>It replaces the file on the account only if that is still the version that was
/// opened. Changed there in the meantime, or gone, the edit goes up beside it as
/// "Report (edited 2026-12-13 14.30.05).docx", never over someone else's change.</item>
/// <item>The copy's own dates are left alone; what was uploaded is remembered here, so opening
/// the file again reuses the copy rather than setting it aside as unsaved work.</item>
/// </list>
/// </summary>
public sealed class EditedCopyUploader
{
    public static EditedCopyUploader Shared { get; } = new();

    /// <summary>A copy's size and date, enough to tell one save from the next.</summary>
    public readonly record struct Stamp(DateTime ModifiedUtc, long Size);

    private sealed class Watched
    {
        public required FileProvider Provider { get; init; }

        public required PanelSide Panel { get; init; }

        /// <summary>Where the edit goes: the file opened, or the copy beside it once an edit had to go there.</summary>
        public required string RemotePath { get; set; }

        public required DateTimeOffset RemoteModified { get; set; }

        public required long RemoteSize { get; set; }

        /// <summary>The copy as downloaded or last uploaded.</summary>
        public required Stamp Settled { get; set; }

        /// <summary>The copy as the last pass saw it, to wait until a save is done.</summary>
        public Stamp? LastSeen { get; set; }

        public bool IsUploading { get; set; }

        /// <summary>
        /// A save whose upload failed, and when to try it again. A new save goes up as soon as
        /// it's finished; the same one waits, longer each time, so a server that's down doesn't
        /// fill the transfers list.
        /// </summary>
        public Stamp? FailedStamp { get; set; }

        public int Failures { get; set; }

        public DateTime RetryAtUtc { get; set; }

        public required Action<TransferProgress> Report { get; init; }

        public required Action<string> Uploaded { get; init; }
    }

    private readonly Lock _gate = new();
    private readonly Dictionary<string, Watched> _watched = new(StringComparer.OrdinalIgnoreCase);
    private Timer? _timer;
    private int _checking;

    /// <summary>How often copies are looked at. A save is uploaded on the second look that finds it unchanged.</summary>
    public TimeSpan Interval { get; set; } = TimeSpan.FromSeconds(2);

    /// <summary>The wait before a failed upload is tried again, doubled with each failure up to 15 minutes.</summary>
    public TimeSpan RetryDelay { get; set; } = TimeSpan.FromMinutes(1);

    public int WatchedCount
    {
        get
        {
            lock (_gate)
            {
                return _watched.Count;
            }
        }
    }

    /// <summary>
    /// Watches <paramref name="localPath"/>, the copy of <paramref name="item"/> just opened,
    /// for saves. A copy already watched stays as it is, with any edit not yet uploaded.
    /// <paramref name="report"/> shows an upload in the transfers list; <paramref name="uploaded"/>
    /// gets the folder on the account an upload went into.
    /// </summary>
    public void Watch(string localPath, FileProvider provider, PanelSide panel, CloudFileItem item, Action<TransferProgress> report, Action<string> uploaded)
    {
        if (StampOf(localPath) is not { } stamp)
        {
            return;
        }

        lock (_gate)
        {
            if (!_watched.ContainsKey(localPath))
            {
                _watched[localPath] = new Watched
                {
                    Provider = provider,
                    Panel = panel,
                    RemotePath = item.Path,
                    RemoteModified = item.ModificationDate,
                    RemoteSize = item.Size,
                    Settled = stamp,
                    Report = report,
                    Uploaded = uploaded,
                };
            }

            _timer ??= new Timer(_ => _ = CheckAsync(), null, Interval, Interval);
        }
    }

    /// <summary>
    /// FileFluss has just written <paramref name="localPath"/> afresh from <paramref name="item"/>:
    /// the new starting point, not an edit. Without this a newer version downloaded for Quick
    /// Look would be taken for a save and sent back.
    /// </summary>
    public void DidDownload(string localPath, CloudFileItem item)
    {
        if (StampOf(localPath) is not { } stamp)
        {
            return;
        }

        lock (_gate)
        {
            if (_watched.TryGetValue(localPath, out var entry))
            {
                entry.RemotePath = item.Path;
                entry.RemoteModified = item.ModificationDate;
                entry.RemoteSize = item.Size;
                entry.Settled = stamp;
                entry.LastSeen = stamp;
            }
        }
    }

    /// <summary>True when the copy holds an edit that hasn't reached the account yet: opening it again must show that edit, not download over it.</summary>
    public bool HasPendingEdit(string localPath)
    {
        Stamp settled;
        lock (_gate)
        {
            if (!_watched.TryGetValue(localPath, out var entry))
            {
                return false;
            }

            settled = entry.Settled;
        }

        return StampOf(localPath) is { } now && now != settled;
    }

    /// <summary>
    /// True when the copy is exactly what was last uploaded and <paramref name="item"/>, the
    /// account's file as listed now, is still that upload: current, although its date is later.
    /// </summary>
    public bool IsUploadedCopy(string localPath, CloudFileItem item)
    {
        Watched? entry;
        lock (_gate)
        {
            _watched.TryGetValue(localPath, out entry);
        }

        return entry is not null
            && entry.RemotePath == item.Path
            && StampOf(localPath) == entry.Settled
            && SameRemote(item, entry.RemoteModified, entry.RemoteSize);
    }

    /// <summary>Stops watching everything. For tests.</summary>
    public void Reset()
    {
        lock (_gate)
        {
            _timer?.Dispose();
            _timer = null;
            _watched.Clear();
        }
    }

    /// <summary>Looks at every watched copy once and uploads the saves that have finished. The timer calls it; tests call it directly.</summary>
    public async Task CheckAsync()
    {
        if (Interlocked.Exchange(ref _checking, 1) == 1)
        {
            return;
        }

        try
        {
            List<(string Path, Watched Entry)> entries;
            lock (_gate)
            {
                entries = [.. _watched.Select(pair => (pair.Key, pair.Value))];
            }

            foreach (var (path, entry) in entries)
            {
                var stamp = StampOf(path);
                Stamp settledNow;
                lock (_gate)
                {
                    if (entry.IsUploading)
                    {
                        continue;
                    }

                    if (stamp is null)
                    {
                        // The copy is gone: the cache was cleared, or the user deleted it.
                        _watched.Remove(path);
                        continue;
                    }

                    if (stamp == entry.Settled || entry.LastSeen != stamp)
                    {
                        // Unchanged, or still being written: one more pass.
                        entry.LastSeen = stamp;
                        continue;
                    }

                    if (entry.FailedStamp == stamp && DateTime.UtcNow < entry.RetryAtUtc)
                    {
                        continue;
                    }

                    entry.IsUploading = true;
                    settledNow = stamp.Value;
                }

                try
                {
                    await UploadAsync(path, entry, settledNow).ConfigureAwait(false);
                }
                finally
                {
                    lock (_gate)
                    {
                        entry.IsUploading = false;
                    }
                }
            }

            lock (_gate)
            {
                if (_watched.Count == 0)
                {
                    _timer?.Dispose();
                    _timer = null;
                }
            }
        }
        finally
        {
            Volatile.Write(ref _checking, 0);
        }
    }

    private async Task UploadAsync(string localPath, Watched entry, Stamp stamp)
    {
        var provider = entry.Provider;
        string remotePath;
        DateTimeOffset remoteModified;
        long remoteSize;
        lock (_gate)
        {
            (remotePath, remoteModified, remoteSize) = (entry.RemotePath, entry.RemoteModified, entry.RemoteSize);
        }

        var name = provider.GetName(remotePath);
        var folder = provider.GetParentPath(remotePath);
        var progress = new TransferProgress(TransferOperation.Uploading, 1, entry.Panel);
        var item = new CloudFileItem(remotePath, name, remotePath, false, stamp.Size, new DateTimeOffset(stamp.ModifiedUtc));
        progress.SetItems([item]);
        progress.SetPlan(1, stamp.Size);
        progress.SetPhase(TransferPhase.Uploading);
        entry.Report(progress);
        try
        {
            progress.BeginFile(name, stamp.Size);
            var siblings = await provider.ListDirectoryAsync(folder).ConfigureAwait(false);
            var current = siblings.FirstOrDefault(s => !s.IsDirectory && s.Name == name);
            var target = remotePath;
            if (current is not null && SameRemote(current, remoteModified, remoteSize))
            {
                target = await TransferEngine.ReplaceAsync(provider, current.Path, name, async temporary =>
                {
                    await provider.UploadFileAsync(localPath, temporary, progress.AddUploadBytes).ConfigureAwait(false);
                    return temporary;
                }, CancellationToken.None).ConfigureAwait(false);
            }
            else
            {
                // Changed or gone on the account since it was opened: the edit goes up beside
                // it, never over someone else's change.
                var taken = siblings.Select(s => s.Name).ToHashSet(StringComparer.Ordinal);
                var sideName = CachedCopy.PreservedName(name, stamp.ModifiedUtc.ToLocalTime());
                if (taken.Contains(sideName))
                {
                    sideName = TransferEngine.UniqueName(sideName, taken);
                }

                target = provider.CombinePath(folder, sideName);
                await provider.UploadFileAsync(localPath, target, progress.AddUploadBytes).ConfigureAwait(false);
                progress.RecordNote(L("“{0}” was changed on the account after you opened it, so your changes were uploaded beside it as “{1}”.", name, sideName));
            }

            try
            {
                await provider.SetModificationDateAsync(target, new DateTimeOffset(stamp.ModifiedUtc)).ConfigureAwait(false);
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
                // The date is a nicety; the edit is there.
            }

            // What the account holds now is the new starting point.
            CloudFileItem? arrived = null;
            try
            {
                var after = await provider.ListDirectoryAsync(folder).ConfigureAwait(false);
                arrived = after.FirstOrDefault(s => s.Path == target || s.Name == provider.GetName(target));
            }
            catch (Exception e) when (e is not OutOfMemoryException)
            {
            }

            lock (_gate)
            {
                entry.RemotePath = target;
                entry.RemoteModified = arrived?.ModificationDate ?? new DateTimeOffset(stamp.ModifiedUtc);
                entry.RemoteSize = arrived?.Size ?? stamp.Size;
                entry.Settled = stamp;
                entry.LastSeen = stamp;
                entry.FailedStamp = null;
                entry.Failures = 0;
            }

            progress.FileFinished();
            progress.RecordSuccess(name);
            SupportLogger.Shared.Log($"edited copy of {name} uploaded to {target}", "Open");
            entry.Uploaded(folder);
        }
        catch (Exception e) when (e is not OutOfMemoryException)
        {
            // The copy keeps the edit; the next save tries again, and opening the file again
            // shows the copy rather than downloading over it.
            progress.RecordFailure(name, e.Message);
            lock (_gate)
            {
                entry.Failures = entry.FailedStamp == stamp ? entry.Failures + 1 : 1;
                entry.FailedStamp = stamp;
                var wait = Math.Min(RetryDelay.TotalSeconds * Math.Pow(2, entry.Failures - 1), 15 * 60);
                entry.RetryAtUtc = DateTime.UtcNow.AddSeconds(wait);
            }

            SupportLogger.Shared.Log($"edited copy of {name} couldn't be uploaded: {e.Message}", "Open", LogLevel.Error);
        }
        finally
        {
            progress.Complete();
        }
    }

    public static Stamp? StampOf(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return info.Exists ? new Stamp(info.LastWriteTimeUtc, info.Length) : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
        {
            return null;
        }
    }

    /// <summary>Whether <paramref name="item"/> is still the file opened or last uploaded. Some accounts list no size; the date decides then.</summary>
    public static bool SameRemote(CloudFileItem item, DateTimeOffset modified, long size)
    {
        var sameDate = (item.ModificationDate - modified).Duration() <= CachedCopy.DateTolerance;
        var sameSize = item.Size == 0 || size == 0 || item.Size == size;
        return sameDate && sameSize;
    }
}
