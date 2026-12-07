// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Models;
using FileFluss.Core.Mount;

namespace FileFluss.Core.Tests.Mount;

/// <summary>
/// A listing that was on its way while a write landed must not be remembered: it shows the
/// folder as it was before the write.
/// </summary>
public sealed class WebDavMetadataCacheTests
{
    private static CloudFileItem File(string name) => new("/f/" + name, name, "/f/" + name, false, 1, DateTimeOffset.UnixEpoch);

    [Fact]
    public void AListingFetchedAcrossAWriteIsNotStored()
    {
        var cache = new WebDavMetadataCache(StringComparer.Ordinal, TimeSpan.FromMinutes(1));

        // The PROPFIND starts, then a PUT of "/f/new.txt" lands and invalidates the folder,
        // then the (old) listing arrives.
        var generation = cache.Generation;
        cache.InvalidateParentOf("/f/new.txt");
        cache.Store("/f", [File("old.txt")], generation);

        Assert.Null(cache.Children("/f"));
        Assert.False(cache.TryGet("/f/new.txt", out _));
    }

    [Fact]
    public void AListingWithNoWriteInBetweenIsStored()
    {
        var cache = new WebDavMetadataCache(StringComparer.Ordinal, TimeSpan.FromMinutes(1));

        cache.Store("/f", [File("old.txt")], cache.Generation);

        Assert.NotNull(cache.Children("/f"));
        Assert.True(cache.TryGet("/f/missing.txt", out var item));
        Assert.Null(item);
    }

    [Fact]
    public void TreeInvalidationAndClearAlsoMakeAPendingListingStale()
    {
        var cache = new WebDavMetadataCache(StringComparer.Ordinal, TimeSpan.FromMinutes(1));

        var beforeTree = cache.Generation;
        cache.InvalidateTree("/f/sub");
        cache.Store("/f", [File("a.txt")], beforeTree);
        Assert.Null(cache.Children("/f"));

        var beforeClear = cache.Generation;
        cache.Clear();
        cache.Store("/f", [File("a.txt")], beforeClear);
        Assert.Null(cache.Children("/f"));
    }

    [Fact]
    public void ExpiredListingsAreDroppedEvenIfNobodyLooksThemUpAgain()
    {
        var clock = new ManualClock();
        var cache = new WebDavMetadataCache(StringComparer.Ordinal, TimeSpan.FromSeconds(10), clock);

        // Browsing a tree once: a thousand folders, never asked about again.
        for (var i = 0; i < 1_000; i++)
        {
            cache.Store($"/tree/{i}", [File("a.txt")], cache.Generation);
        }

        Assert.Equal(1_000, cache.Count);

        // Once they have all expired, the next listing stored sweeps them out.
        clock.Advance(TimeSpan.FromSeconds(11));
        cache.Store("/other", [File("b.txt")], cache.Generation);

        Assert.Equal(1, cache.Count);
        Assert.NotNull(cache.Children("/other"));
    }

    [Fact]
    public void FreshListingsSurviveTheSweep()
    {
        var clock = new ManualClock();
        var cache = new WebDavMetadataCache(StringComparer.Ordinal, TimeSpan.FromSeconds(10), clock);

        cache.Store("/old", [File("a.txt")], cache.Generation);
        clock.Advance(TimeSpan.FromSeconds(8));
        cache.Store("/recent", [File("a.txt")], cache.Generation);
        clock.Advance(TimeSpan.FromSeconds(4));
        cache.Store("/new", [File("a.txt")], cache.Generation);

        Assert.Equal(2, cache.Count);
        Assert.Null(cache.Children("/old"));
        Assert.NotNull(cache.Children("/recent"));
        Assert.NotNull(cache.Children("/new"));
    }

    private sealed class ManualClock : TimeProvider
    {
        private DateTimeOffset _now = new(2026, 12, 1, 0, 0, 0, TimeSpan.Zero);

        public void Advance(TimeSpan by) => _now += by;

        public override DateTimeOffset GetUtcNow() => _now;
    }
}
