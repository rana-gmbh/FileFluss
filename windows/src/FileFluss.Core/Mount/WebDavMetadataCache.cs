// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.IO;
using FileFluss.Core.Models;

namespace FileFluss.Core.Mount;

/// <summary>
/// Folder listings the server fetched in the last few seconds, so the burst of requests
/// Explorer fires around every folder view doesn't each become a cloud API call: after the
/// Depth-1 PROPFIND of a folder it asks Depth-0 about the folder again, about every file it
/// opens or shows a thumbnail for, and about names that usually don't exist
/// (<c>desktop.ini</c>, <c>autorun.inf</c>, <c>folder.jpg</c>). macOS hit the same storm
/// with Finder ("hundreds of PROPFINDs … stall Finder until it gives up with -43") and
/// answered it with the sidecar store; this cache answers the rest, including fast 404s for
/// names absent from a fresh listing.
///
/// <para>Every write through the server invalidates the folders it touched before it
/// answers, so the mount never shows its own changes late. Changes made elsewhere (in the
/// cloud's web UI) appear after <see cref="Lifetime"/>.</para>
/// </summary>
/// <param name="clock">The time source; a test seam, the system clock otherwise.</param>
internal sealed class WebDavMetadataCache(StringComparer nameComparer, TimeSpan lifetime, TimeProvider? clock = null)
{
    private readonly Lock _gate = new();
    private readonly Dictionary<string, Listing> _listings = new(StringComparer.Ordinal);
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;

    /// <summary>Counts invalidations; a listing fetched across one of its folder is stale before it lands.</summary>
    private long _generation;

    /// <summary>
    /// The generation at which each folder was last invalidated on its own (a write into it),
    /// and each subtree as a whole (a delete or move of it). Per folder, so a PUT into one
    /// folder no longer throws away a listing of another that was on its way: while Explorer
    /// copied many files onto the drive, almost nothing used to be cached.
    /// </summary>
    private readonly Dictionary<string, long> _folderInvalidated = new(StringComparer.Ordinal);

    private readonly Dictionary<string, long> _treeInvalidated = new(StringComparer.Ordinal);

    /// <summary>
    /// A listing fetched from before this generation is not stored, whatever its folder: set
    /// by <see cref="Clear"/>, and when the per-folder records are dropped to stay small.
    /// </summary>
    private long _floor;

    /// <summary>How many per-folder records are kept before they are folded into <see cref="_floor"/>.</summary>
    internal const int MaxInvalidationRecords = 4096;

    /// <summary>
    /// When <see cref="Store"/> next drops every expired listing. An expired one only went
    /// when it was looked up again, so browsing a big tree once kept every folder's listing
    /// for the life of the mount; sweeping once per lifetime keeps that to the last few seconds.
    /// </summary>
    private DateTimeOffset _nextSweep = DateTimeOffset.MinValue;

    /// <summary>How many listings are held, expired or not; for tests.</summary>
    internal int Count
    {
        get
        {
            lock (_gate)
            {
                return _listings.Count;
            }
        }
    }

    private sealed record Listing(Dictionary<string, CloudFileItem> Children, DateTimeOffset Fetched);

    public TimeSpan Lifetime { get; } = lifetime;

    /// <summary>
    /// Taken before fetching a listing and handed to <see cref="Store"/>: a PROPFIND that
    /// started before a write (an Office save while Explorer lists the folder) used to land
    /// after that write's invalidation and answer from the old view for the whole lifetime —
    /// the new file 404ed, a MOVE over it skipped the delete.
    /// </summary>
    public long Generation
    {
        get
        {
            lock (_gate)
            {
                return _generation;
            }
        }
    }

    /// <summary>
    /// Remembers a listing — unless <paramref name="folder"/> (or a subtree holding it) was
    /// invalidated since <paramref name="generation"/> was taken.
    /// </summary>
    public void Store(string folder, IEnumerable<CloudFileItem> children, long generation)
    {
        var map = new Dictionary<string, CloudFileItem>(nameComparer);
        foreach (var child in children)
        {
            map.TryAdd(child.Name, child);
        }

        lock (_gate)
        {
            if (InvalidatedSince(folder, generation))
            {
                return;
            }

            var now = _clock.GetUtcNow();
            if (now >= _nextSweep)
            {
                _nextSweep = now + Lifetime;
                foreach (var key in _listings.Where(pair => IsExpired(pair.Value, now)).Select(pair => pair.Key).ToList())
                {
                    _listings.Remove(key);
                }
            }

            _listings[folder] = new Listing(map, now);
        }
    }

    /// <summary>A fresh listing of <paramref name="folder"/>, or null.</summary>
    public IReadOnlyCollection<CloudFileItem>? Children(string folder)
    {
        lock (_gate)
        {
            return Fresh(folder) is { } listing ? listing.Children.Values.ToList() : null;
        }
    }

    /// <summary>
    /// True when a fresh listing of the parent answers the question: <paramref name="item"/>
    /// is then the entry, or null when the name is known to be absent.
    /// </summary>
    public bool TryGet(string path, out CloudFileItem? item)
    {
        item = null;
        if (CloudPath.IsRoot(path))
        {
            return false;
        }

        lock (_gate)
        {
            if (Fresh(CloudPath.Parent(path)) is not { } listing)
            {
                return false;
            }

            item = listing.Children.GetValueOrDefault(CloudPath.Name(path));
            return true;
        }
    }

    /// <summary>Forgets the folder that contains <paramref name="path"/>.</summary>
    public void InvalidateParentOf(string path)
    {
        lock (_gate)
        {
            _generation++;
            var parent = CloudPath.Parent(path);
            Record(_folderInvalidated, parent);
            _listings.Remove(parent);
        }
    }

    /// <summary>Forgets <paramref name="path"/>'s own listing, everything beneath it and its parent's.</summary>
    public void InvalidateTree(string path)
    {
        lock (_gate)
        {
            _generation++;
            var parent = CloudPath.Parent(path);
            Record(_folderInvalidated, parent);
            Record(_treeInvalidated, CloudPath.Normalize(path));
            _listings.Remove(parent);
            foreach (var key in _listings.Keys.Where(k => CloudPath.IsWithin(k, path)).ToList())
            {
                _listings.Remove(key);
            }
        }
    }

    public void Clear()
    {
        lock (_gate)
        {
            _generation++;
            _floor = _generation;
            _folderInvalidated.Clear();
            _treeInvalidated.Clear();
            _listings.Clear();
        }
    }

    private void Record(Dictionary<string, long> records, string folder)
    {
        if (_folderInvalidated.Count + _treeInvalidated.Count >= MaxInvalidationRecords)
        {
            // Folding every record into the floor errs on the safe side: a listing on its way
            // from before now is not stored, wherever it is from. It only costs a refetch.
            _floor = _generation;
            _folderInvalidated.Clear();
            _treeInvalidated.Clear();
        }

        records[folder] = _generation;
    }

    /// <summary>True when a listing of <paramref name="folder"/> fetched from <paramref name="generation"/> on may predate a write.</summary>
    private bool InvalidatedSince(string folder, long generation)
    {
        if (generation < _floor)
        {
            return true;
        }

        folder = CloudPath.Normalize(folder);
        if (_folderInvalidated.TryGetValue(folder, out var stamp) && stamp > generation)
        {
            return true;
        }

        // The folder itself or any folder above it removed or moved as a whole.
        if (_treeInvalidated.Count == 0)
        {
            return false;
        }

        for (var current = folder; ; current = CloudPath.Parent(current))
        {
            if (_treeInvalidated.TryGetValue(current, out stamp) && stamp > generation)
            {
                return true;
            }

            if (current == "/")
            {
                return false;
            }
        }
    }

    private Listing? Fresh(string folder)
    {
        if (!_listings.TryGetValue(folder, out var listing))
        {
            return null;
        }

        if (IsExpired(listing, _clock.GetUtcNow()))
        {
            _listings.Remove(folder);
            return null;
        }

        return listing;
    }

    private bool IsExpired(Listing listing, DateTimeOffset now) => now - listing.Fetched > Lifetime;
}
