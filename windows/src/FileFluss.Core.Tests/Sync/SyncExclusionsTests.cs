// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Providers;
using FileFluss.Core.Settings;
using FileFluss.Core.Sync;

namespace FileFluss.Core.Tests.Sync;

/// <summary>Port of the macOS SyncExclusionsTests: names left out of syncing are never copied, replaced or deleted.</summary>
public sealed class SyncExclusionsTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "ff-exclusions-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(_root))
        {
            Directory.Delete(_root, recursive: true);
        }
    }

    private static DateTimeOffset T(long seconds) => DateTimeOffset.FromUnixTimeSeconds(seconds);

    private static SyncEntry File(string path, long modified = 1_000) => new(path, false, 1, T(modified));

    private static SyncEntry Folder(string path) => new(path, true, 0, T(1_000));

    // MARK: - Matching

    [Fact]
    public void WildcardsCaseAndUnicodeForm()
    {
        var rules = new SyncExclusions(["*.tmp", "~$*", "Thumbs.db", "file?.log", "Café"]);
        Assert.True(rules.Excludes("report.TMP"));
        Assert.True(rules.Excludes(".tmp"));
        Assert.False(rules.Excludes("report.tmpx"));
        Assert.True(rules.Excludes("~$Budget.xlsx"));
        Assert.True(rules.Excludes("thumbs.DB"));
        Assert.False(rules.Excludes("Thumbs.db.bak"));
        Assert.True(rules.Excludes("file1.log"));
        Assert.False(rules.Excludes("file12.log"));
        Assert.True(rules.Excludes("Café"));
        Assert.True(new SyncExclusions(["*a*b*c"]).Excludes("xxaxxbxxbxxc"));
        Assert.False(new SyncExclusions(["*a*b*c"]).Excludes("xxaxxbxxbxx"));
    }

    [Fact]
    public void AFoldersNameLeavesOutEverythingInsideIt()
    {
        var rules = new SyncExclusions(["node_modules"]);
        Assert.True(rules.ExcludesPath("app/node_modules/lib/index.js"));
        Assert.False(rules.ExcludesPath("app/node_modules_old/index.js"));
    }

    [Fact]
    public void PatternsAreTrimmedAndBlanksPathsAndRepeatsDropped()
        => Assert.Equal(["a.txt", "b"], new SyncExclusions([" a.txt ", "", "A.TXT", "dir/x", "dir\\x", "b"]).Patterns);

    [Fact]
    public void SplitReportsTheItemThatMatchedNotWhatsInsideIt()
    {
        var (kept, excluded) = new SyncExclusions(["Cache"]).Split(
            [Folder("Cache"), File("Cache/a"), Folder("Docs"), File("Docs/Cache"), File("Docs/b")]);
        Assert.Equal(["Docs", "Docs/b"], kept.Select(e => e.RelativePath));
        Assert.Equal(["Cache", "Docs/Cache"], excluded);
    }

    // MARK: - Planning

    [Fact]
    public void MirrorNeitherCopiesNorDeletesAnExcludedName()
    {
        var plan = SyncPlanner.Plan(
            [File("a.txt"), File("Thumbs.db"), File("sub/draft.tmp")],
            [File("desktop.ini"), File("x.tmp"), Folder("sub"), File("sub/Thumbs.db", 5)],
            SyncMode.Mirror, PlanDirection.LeftToRight, sourceIsCloud: true, destinationIsCloud: false,
            ignoreCase: true, exclusions: new SyncExclusions(["Thumbs.db", "*.tmp"]));

        Assert.Contains(plan.Operations, op => op.Kind == SyncOperationKind.Add && op.RelativePath == "a.txt");
        Assert.Contains(plan.Operations, op => op.Kind == SyncOperationKind.Delete && op.RelativePath == "desktop.ini");
        Assert.DoesNotContain(plan.Operations, op =>
            op.RelativePath.EndsWith("Thumbs.db", StringComparison.Ordinal) || op.RelativePath.EndsWith(".tmp", StringComparison.Ordinal) ||
            op.DestinationRelativePath.EndsWith("Thumbs.db", StringComparison.Ordinal) || op.DestinationRelativePath.EndsWith(".tmp", StringComparison.Ordinal));
    }

    [Fact]
    public void ARenamedCopyNeverTakesAnExcludedName()
    {
        var plan = SyncPlanner.Plan(
            [File("notes.txt", 9_000)],
            [File("notes.txt"), File("notes (2).txt")],
            SyncMode.Additive, PlanDirection.LeftToRight, sourceIsCloud: true, destinationIsCloud: false,
            ignoreCase: true, exclusions: new SyncExclusions(["notes (2).txt"]));

        var op = Assert.Single(plan.Operations);
        Assert.Equal(SyncOperationKind.AddRenamed, op.Kind);
        Assert.Equal("notes (3).txt", op.DestinationRelativePath);
    }

    // MARK: - Scanning

    [Fact]
    public async Task AScanLeavesExcludedItemsOutAndDoesNotEnterExcludedFolders()
    {
        Directory.CreateDirectory(Path.Combine(_root, "build", "deep"));
        System.IO.File.WriteAllText(Path.Combine(_root, "keep.txt"), "a");
        System.IO.File.WriteAllText(Path.Combine(_root, "Thumbs.db"), "b");
        System.IO.File.WriteAllText(Path.Combine(_root, "build", "deep", "out.o"), "c");

        var excluded = new List<string>();
        var entries = await SyncPlanner.EnumerateAsync(
            new SyncEndpoint(LocalFileProvider.Shared, _root),
            exclusions: new SyncExclusions(["thumbs.db", "build"]),
            excludedPaths: excluded);

        Assert.Equal(["keep.txt"], entries.Select(e => e.RelativePath));
        Assert.Equal(["Thumbs.db", "build"], excluded.Order(StringComparer.Ordinal));
    }

    // MARK: - The list in Settings

    [Fact]
    public void AnUnchangedListHoldsTheDefaultsAndAnEmptiedOneStaysEmpty()
    {
        var settings = new AppSettings();
        Assert.Equal(SyncExclusions.DefaultPatterns, settings.CurrentSyncExclusions().Patterns);
        settings.SetSyncExclusionPatterns([]);
        Assert.True(settings.CurrentSyncExclusions().IsEmpty);
    }

    [Fact]
    public void TheContextMenuExcludesByNameAndLiftsOnlyExactNames()
    {
        var rules = new SyncExclusions(["*.tmp"]);
        Assert.Equal(SyncExclusions.MenuState.CanExclude, rules.StateFor(["a.txt"]));

        rules = new SyncExclusions(rules.Excluding(["a.txt", "b.tmp"]));
        Assert.Equal(["*.tmp", "a.txt"], rules.Patterns);
        Assert.Equal(SyncExclusions.MenuState.CanInclude, rules.StateFor(["A.TXT"]));
        Assert.Equal(SyncExclusions.MenuState.ExcludedByPattern, rules.StateFor(["b.tmp"]));
        Assert.Equal(SyncExclusions.MenuState.CanExclude, rules.StateFor(["a.txt", "c.txt"]));
        Assert.Equal(["*.tmp"], rules.Including(["a.txt"]));
    }

    [Fact]
    public async Task CompareLeavesExcludedItemsOutAndCountsThem()
    {
        Directory.CreateDirectory(Path.Combine(_root, "L"));
        Directory.CreateDirectory(Path.Combine(_root, "R"));
        System.IO.File.WriteAllText(Path.Combine(_root, "L", "a.txt"), "a");
        System.IO.File.WriteAllText(Path.Combine(_root, "L", "Thumbs.db"), "b");
        System.IO.File.WriteAllText(Path.Combine(_root, "R", "thumbs.db"), "c");
        System.IO.File.WriteAllText(Path.Combine(_root, "R", "notes.tmp"), "d");

        var session = new FileFluss.Core.Compare.CompareSession { Exclusions = () => new SyncExclusions(["Thumbs.db"]) };
        await session.CompareAsync(new SyncEndpoint(LocalFileProvider.Shared, Path.Combine(_root, "L")), new SyncEndpoint(LocalFileProvider.Shared, Path.Combine(_root, "R")));
        Assert.Equal(["a.txt", "notes.tmp"], session.Result!.Entries.Select(e => e.RelativePath).Order(StringComparer.Ordinal));
        Assert.Contains("1", session.ExcludedText);

        session.ApplyExclusions(new SyncExclusions(["Thumbs.db", "*.tmp"]));
        await session.Rediffing;
        Assert.Equal(["a.txt"], session.Result!.Entries.Select(e => e.RelativePath));
        Assert.Contains("2", session.ExcludedText);
    }
}
