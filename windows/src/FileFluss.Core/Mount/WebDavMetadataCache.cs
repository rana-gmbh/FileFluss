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

    /// <summary>Counts invalidations; a listing fetched across one is stale before it lands.</summary>
    private long _generation;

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

    /// <summary>Remembers a listing — unless something was invalidated since <paramref name="generation"/> was taken.</summary>
    public void Store(string folder, IEnumerable<CloudFileItem> children, long generation)
    {
        var map = new Dictionary<string, CloudFileItem>(nameComparer);
        foreach (var child in children)
        {
            map.TryAdd(child.Name, child);
        }

        lock (_gate)
        {
            if (generation != _generation)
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
            _listings.Remove(CloudPath.Parent(path));
        }
    }

    /// <summary>Forgets <paramref name="path"/>'s own listing, everything beneath it and its parent's.</summary>
    public void InvalidateTree(string path)
    {
        lock (_gate)
        {
            _generation++;
            _listings.Remove(CloudPath.Parent(path));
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
            _listings.Clear();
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
