// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Search;
using Microsoft.Data.Sqlite;
using static FileFluss.Core.Tests.Search.SearchTestData;

namespace FileFluss.Core.Tests.Search;

public sealed class SearchIndexTests : IDisposable
{
    private readonly TempIndex _temp = new();
    private readonly Guid _account = Guid.NewGuid();

    private SearchIndex Index => _temp.Index;

    public void Dispose() => _temp.Dispose();

    // MARK: - Query building

    [Theory]
    [InlineData("store.txt", "\"store\"* \"txt\"*")]
    [InlineData("  Urlaub 2026 ", "\"Urlaub\"* \"2026\"*")]
    [InlineData("Ärger-Bericht", "\"Ärger\"* \"Bericht\"*")]
    [InlineData("...", "")]
    [InlineData("", "")]
    public void FtsQueryFollowsTheTokenizer(string raw, string expected)
        => Assert.Equal(expected, SearchIndex.MakeFtsQuery(raw));

    [Fact]
    public void OperatorWordsAreSearchedAsWords()
    {
        Index.UpsertItems([CloudItem("/OR notes.txt"), CloudItem("/order.txt")], _account);

        // "OR" bare would be an FTS5 operator and a syntax error; quoted, it is a prefix.
        Assert.Equal(2, Index.Search("OR", _account).Count);
        Assert.Equal("/OR notes.txt", Assert.Single(Index.Search("NOT", _account)).Item.Path);
    }

    // MARK: - Cloud cache

    [Fact]
    public void CloudSearchMatchesTokenPrefixes()
    {
        Index.UpsertItems(
        [
            CloudItem("/Docs", isDirectory: true),
            CloudItem("/Docs/store.txt"),
            CloudItem("/Docs/storage-plan.pdf"),
            CloudItem("/Docs/restore.txt"),
        ], _account);

        var names = Index.Search("store.txt", _account).Select(h => h.Item.Name).ToList();
        Assert.Equal(["store.txt"], names);

        var prefix = Index.Search("stor", _account).Select(h => h.Item.Name).Order().ToList();
        Assert.Equal(["storage-plan.pdf", "store.txt"], prefix);

        var hit = Index.Search("store", _account).Single();
        Assert.Equal(_account, hit.AccountId);
        Assert.Equal("/Docs/store.txt", hit.Item.Path);
        Assert.Equal(Stamp, hit.Item.ModificationDate);
        Assert.False(hit.Item.IsDirectory);
    }

    [Fact]
    public void SearchCanBeLimitedToOneAccount()
    {
        var other = Guid.NewGuid();
        Index.UpsertItems([CloudItem("/a/invoice.pdf")], _account);
        Index.UpsertItems([CloudItem("/b/invoice.pdf")], other);

        Assert.Equal(2, Index.Search("invoice", null).Count);
        Assert.Equal("/b/invoice.pdf", Index.Search("invoice", other).Single().Item.Path);
        Assert.Equal("/a/invoice.pdf", Index.SearchCloudCached("invoice", [_account]).Single().Item.Path);
        Assert.Empty(Index.SearchCloudCached("invoice", []));
    }

    /// <summary>
    /// A refreshed entry replaces its search entry. INSERT OR REPLACE would leave the old name
    /// in the external-content FTS table, so a renamed file stayed findable by its old name.
    /// </summary>
    [Fact]
    public void RefreshingAnEntryKeepsTheSearchTableInStep()
    {
        Index.UpsertItems([CloudItem("/x.txt") with { Name = "draft.txt" }], _account);
        Index.UpsertItems([CloudItem("/x.txt") with { Name = "final.txt", Size = 99 }], _account);

        Assert.Empty(Index.Search("draft", _account));
        var hit = Assert.Single(Index.Search("final", _account));
        Assert.Equal(99, hit.Item.Size);
        Assert.Equal(1, Index.CloudAccountSummary(_account)?.TotalFiles);
    }

    /// <summary>
    /// Only a folder with a vault configuration and a data folder counts as a Cryptomator
    /// vault, per account; one listed without them no longer does.
    /// </summary>
    [Fact]
    public void VaultsAreRecognisedByWhatIsInThem()
    {
        Index.UpsertItems(
        [
            CloudItem("/Vault", isDirectory: true), CloudItem("/Vault/vault.cryptomator"), CloudItem("/Vault/d", isDirectory: true),
            CloudItem("/It's 100%", isDirectory: true), CloudItem("/It's 100%/vault.cryptomator"), CloudItem("/It's 100%/d", isDirectory: true),
            CloudItem("/Copy", isDirectory: true), CloudItem("/Copy/vault.cryptomator"),
            CloudItem("/Odd", isDirectory: true), CloudItem("/Odd/vault.cryptomator", isDirectory: true), CloudItem("/Odd/d", isDirectory: true),
            CloudItem("/Plain", isDirectory: true), CloudItem("/Plain/d", isDirectory: true),
        ], _account);

        string[] folders = ["/Vault", "/It's 100%", "/Copy", "/Odd", "/Plain", "/Unknown"];
        Assert.Equal(["/It's 100%", "/Vault"], Index.CryptomatorVaults(_account, folders).Order(StringComparer.Ordinal));
        Assert.Empty(Index.CryptomatorVaults(Guid.NewGuid(), folders));
        Assert.Empty(Index.CryptomatorVaults(_account, []));

        Index.ApplyListing(_account, "/Vault", [CloudItem("/Vault/holiday.jpg")]);
        Assert.Equal(["/It's 100%"], Index.CryptomatorVaults(_account, folders));
    }

    /// <summary>The vaults in a renamed or moved folder are recognised where they are now, and found by a search only there.</summary>
    [Fact]
    public void VaultsAreRecognisedWhereTheirFolderWentTo()
    {
        Index.UpsertItems(
        [
            CloudItem("/It's 100%/Vault", isDirectory: true), CloudItem("/It's 100%/Vault/vault.cryptomator"), CloudItem("/It's 100%/Vault/d", isDirectory: true),
            CloudItem("/It's 100%0/Vault/vault.cryptomator"), CloudItem("/It's 100%0/Vault/d", isDirectory: true),
            // Left over from another vault that was there before.
            CloudItem("/New/Vault/vault.cryptomator"),
        ], _account);

        Index.MoveCryptomatorVaults(_account, "/It's 100%", "/New/");
        string[] folders = ["/It's 100%/Vault", "/It's 100%0/Vault", "/New/Vault", "/Safe"];
        Assert.Equal(["/It's 100%0/Vault", "/New/Vault"], Index.CryptomatorVaults(_account, folders).Order(StringComparer.Ordinal));

        Index.MoveCryptomatorVaults(_account, "/New/Vault", "/Safe");
        Assert.Equal(["/It's 100%0/Vault", "/Safe"], Index.CryptomatorVaults(_account, folders).Order(StringComparer.Ordinal));
        Assert.Equal(["/It's 100%0/Vault/vault.cryptomator", "/Safe/vault.cryptomator"], Index.Search("vault.cryptomator", _account).Select(h => h.Item.Path).Order(StringComparer.Ordinal));

        // Brought by a transfer, and never opened there.
        Index.RememberCryptomatorVaults(_account, ["/Arrived/"]);
        Assert.Equal(["/Arrived"], Index.CryptomatorVaults(_account, ["/Arrived", "/Else"]));
    }

    [Fact]
    public void CloudChildrenAreListedFolderByFolderFoldersFirst()
    {
        Index.UpsertItems(
        [
            CloudItem("/b.txt"),
            CloudItem("/Alpha", isDirectory: true),
            CloudItem("/Alpha/inner.txt"),
            CloudItem("/Alpha/Deep", isDirectory: true),
            CloudItem("/Alpha/Deep/deeper.txt"),
            CloudItem("/a.txt"),
            CloudItem("/Alphabet.txt"),
        ], _account);

        var root = Index.ListCloudChildren(_account, "/");
        Assert.Equal(["Alpha", "a.txt", "Alphabet.txt", "b.txt"], root.Select(r => r.Name));
        Assert.All(root, r => Assert.Equal("/", r.ParentPath));

        var alpha = Index.ListCloudChildren(_account, "/Alpha/");
        Assert.Equal(["Deep", "inner.txt"], alpha.Select(r => r.Name));
        Assert.Equal(["/Alpha/Deep/deeper.txt"], Index.ListCloudChildren(_account, "/Alpha/Deep").Select(r => r.Path));
        Assert.Empty(Index.ListCloudChildren(Guid.NewGuid(), "/"));
    }

    /// <summary>
    /// A folder's direct children are read through the parent-prefix index, not by scanning its
    /// whole cached subtree under the write lock (an account root read every row).
    /// </summary>
    [Fact]
    public void CloudChildrenAreReadByIndexNotBySubtreeScan()
    {
        Index.UpsertItems([CloudItem("/a", isDirectory: true), CloudItem("/a/b.txt")], _account);

        using var connection = new SqliteConnection($"Data Source={_temp.Path};Pooling=False");
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = $"EXPLAIN QUERY PLAN SELECT path FROM {SearchIndex.CloudChildrenSource} WHERE {SearchIndex.CloudChildrenFilter}";
        command.Parameters.AddWithValue("$account", SearchIndex.SourceIdFor(_account));
        command.Parameters.AddWithValue("$low", "/");
        command.Parameters.AddWithValue("$high", "0");
        var plan = new List<string>();
        using (var reader = command.ExecuteReader())
        {
            while (reader.Read())
            {
                plan.Add(reader.GetString(3));
            }
        }

        Assert.Contains(plan, step => step.Contains("idx_cloud_files_parent", StringComparison.Ordinal));
    }

    /// <summary>The parent-prefix lookup gives exactly what the old substring test did, edge names included.</summary>
    [Fact]
    public void CloudChildrenByParentPrefixKeepTheirEdgeCases()
    {
        Index.UpsertItems(
        [
            CloudItem("/a", isDirectory: true),
            CloudItem("/a/x y.txt"),
            CloudItem("/a/Ünïcødé ✓.txt"),
            CloudItem("/a/sub", isDirectory: true),
            CloudItem("/a/sub/deep.txt"),
            CloudItem("/a b", isDirectory: true),
            CloudItem("/a b/c.txt"),
            CloudItem("/a.txt"),
            CloudItem("/ab", isDirectory: true),
            CloudItem("/ab/c.txt"),
        ], _account);

        Assert.Equal(["/a", "/a b", "/a.txt", "/ab"], Index.ListCloudChildren(_account, "/").Select(r => r.Path).Order(StringComparer.Ordinal));
        Assert.Equal(["/a/sub", "/a/x y.txt", "/a/Ünïcødé ✓.txt"], Index.ListCloudChildren(_account, "/a").Select(r => r.Path).Order(StringComparer.Ordinal));
        Assert.Equal(["/a/sub/deep.txt"], Index.ListCloudChildren(_account, "/a/sub").Select(r => r.Path));

        // A listing of /a retires only /a's own children that are gone, with their subtree.
        Assert.Equal(2, Index.ApplyListing(_account, "/a", [CloudItem("/a/x y.txt"), CloudItem("/a/Ünïcødé ✓.txt")]));
        Assert.Null(Index.CloudEntry(_account, "/a/sub/deep.txt"));
        Assert.NotNull(Index.CloudEntry(_account, "/ab/c.txt"));
        Assert.NotNull(Index.CloudEntry(_account, "/a b/c.txt"));
    }

    /// <summary>
    /// "Let a listing retire cache entries, not only add them": browsing a folder whose file
    /// was deleted elsewhere drops it — and what was beneath it — from the cache.
    /// </summary>
    [Fact]
    public void AListingDropsCachedChildrenItNoLongerContains()
    {
        Index.UpsertItems(
        [
            CloudItem("/Test", isDirectory: true),
            CloudItem("/Test/Documents", isDirectory: true),
            CloudItem("/Test/Documents/a.txt"),
            CloudItem("/Testing", isDirectory: true),
            CloudItem("/Other", isDirectory: true),
        ], _account);

        var retired = Index.ApplyListing(_account, "/", [CloudItem("/Testing", isDirectory: true), CloudItem("/Other", isDirectory: true), CloudItem("/new.txt")]);

        Assert.Equal(3, retired);
        Assert.Null(Index.CloudEntry(_account, "/Test"));
        Assert.Null(Index.CloudEntry(_account, "/Test/Documents/a.txt"));
        Assert.NotNull(Index.CloudEntry(_account, "/Testing"));
        Assert.NotNull(Index.CloudEntry(_account, "/new.txt"));
        Assert.Empty(Index.Search("Documents", _account));
    }

    [Fact]
    public void AListingSaysNothingAboutLevelsBelowIt()
    {
        Index.UpsertItems(
        [
            CloudItem("/Test", isDirectory: true),
            CloudItem("/Test/Documents", isDirectory: true),
            CloudItem("/Test/Documents/a.txt"),
            CloudItem("/Test/Immobilien", isDirectory: true),
            CloudItem("/Testing", isDirectory: true),
        ], _account);

        Index.ApplyListing(_account, "/Test", [CloudItem("/Test/Documents", isDirectory: true)]);

        Assert.NotNull(Index.CloudEntry(_account, "/Test/Documents/a.txt"));
        Assert.Null(Index.CloudEntry(_account, "/Test/Immobilien"));
        Assert.NotNull(Index.CloudEntry(_account, "/Test"));
        Assert.NotNull(Index.CloudEntry(_account, "/Testing"));
    }

    [Fact]
    public void AnEmptyListingEmptiesThatLevel()
    {
        Index.UpsertItems([CloudItem("/Test", isDirectory: true), CloudItem("/Test/a.txt"), CloudItem("/Test/b", isDirectory: true), CloudItem("/Test/b/c.txt")], _account);

        Index.ApplyListing(_account, "/Test", []);

        Assert.Empty(Index.ListCloudChildren(_account, "/Test"));
        Assert.Null(Index.CloudEntry(_account, "/Test/b/c.txt"));
        Assert.NotNull(Index.CloudEntry(_account, "/Test"));
    }

    [Fact]
    public void RemovingAFolderTakesItsSubtree()
    {
        Index.UpsertItems([CloudItem("/A", isDirectory: true), CloudItem("/A/x.txt"), CloudItem("/AB.txt")], _account);

        Index.RemoveItems(_account, ["/A"]);

        Assert.Null(Index.CloudEntry(_account, "/A/x.txt"));
        Assert.NotNull(Index.CloudEntry(_account, "/AB.txt"));
    }

    [Fact]
    public void SummariesCountFilesFoldersAndBytes()
    {
        Index.UpsertItems([CloudItem("/F", isDirectory: true), CloudItem("/F/a.bin", size: 100), CloudItem("/F/b.bin", size: 250)], _account);

        var summary = Index.CloudAccountSummary(_account);
        Assert.NotNull(summary);
        Assert.Equal(2, summary.TotalFiles);
        Assert.Equal(1, summary.TotalFolders);
        Assert.Equal(350, summary.TotalBytes);
        Assert.Null(Index.CloudAccountSummary(Guid.NewGuid()));
        Assert.Equal(350, Index.CloudSizeUnder(_account, "/F"));
        Assert.Equal(100, Index.CloudSizeUnder(_account, "/F/a.bin"));
    }

    /// <summary>
    /// Browsing upserts entries for incremental search, but a few browsed folders are not an
    /// index: only a recorded full run makes an account "indexed".
    /// </summary>
    [Fact]
    public void OnlyARecordedFullRunCountsAsIndexed()
    {
        Index.ApplyListing(_account, "/", [CloudItem("/browsed.txt")]);
        Assert.Null(Index.FullCloudIndexInfo(_account));
        Assert.Empty(Index.GetIndexStatus());

        Index.RecordCloudSource(_account, "Dropbox (Robert)", Index.CloudAccountSummary(_account)!);

        var info = Index.FullCloudIndexInfo(_account);
        Assert.NotNull(info);
        Assert.Equal(1, info.TotalFiles);
        var status = Assert.Single(Index.GetIndexStatus());
        Assert.True(status.IsCloud);
        Assert.Equal(_account, status.AccountId);
        Assert.Equal("Dropbox (Robert)", status.DisplayName);
        Assert.Equal(1, status.TotalFiles);
        Assert.NotNull(status.LastIndexed);
    }

    [Fact]
    public void IndexStatusListsDrivesWithTheirCounts()
    {
        Index.ReplaceFiles("vol:1", DriveKind.External.IndexKind(), "Backup", [
            new IndexedFile("vol:1", "/a", "/", "a", true, 0, Stamp),
            new IndexedFile("vol:1", "/a/b.bin", "/a", "b.bin", false, 500, Stamp),
        ]);

        var row = Assert.Single(Index.GetIndexStatus());
        Assert.False(row.IsCloud);
        Assert.Equal(DriveKind.External, row.DriveKind);
        Assert.Equal(1, row.TotalFiles);
        Assert.Equal(1, row.TotalFolders);
        Assert.Equal(500, row.TotalBytes);
    }

    // MARK: - Drives

    /// <summary>An empty source list means "no drives", not "every drive" — online drives must not appear among offline results.</summary>
    [Fact]
    public void AnEmptySourceListSearchesNothing()
    {
        Index.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/photo.jpg", "/", "photo.jpg", false, 1, Stamp)]);

        Assert.Empty(Index.SearchIndexed("photo", []));
        Assert.Single(Index.SearchIndexed("photo"));
        Assert.Single(Index.SearchIndexed("photo", ["vol:1"]));
        Assert.Empty(Index.SearchIndexed("photo", ["vol:2"]));
    }

    /// <summary>
    /// The search hit limit counts hits inside the folder searched, not hits anywhere: with the
    /// folder filtered afterwards, a folder's matches were crowded out by the source's others.
    /// </summary>
    [Fact]
    public void SearchingInsideAFolderLimitsWithinIt()
    {
        var elsewhere = Enumerable.Range(0, 30).Select(i => CloudItem($"/Other/report {i}.txt")).ToList();
        Index.UpsertItems([.. elsewhere, CloudItem("/Work", isDirectory: true), CloudItem("/Work/report.txt"), CloudItem("/Work/report", isDirectory: true), CloudItem("/Workshop/report.txt")], _account);

        var hits = Index.Search("report", _account, limit: 5, under: "/Work");
        Assert.Equal(["/Work/report", "/Work/report.txt"], hits.Select(h => h.Item.Path).Order(StringComparer.Ordinal));
        Assert.Empty(Index.Search("Work", _account, under: "/Work"));
        Assert.Equal(5, Index.Search("report", _account, limit: 5).Count);

        Index.ReplaceFiles("vol:1", "drive-external", "Disk",
        [
            .. Enumerable.Range(0, 30).Select(i => new IndexedFile("vol:1", $"/x/photo {i}.jpg", "/x", $"photo {i}.jpg", false, 1, Stamp)),
            new IndexedFile("vol:1", "/y", "/", "y", true, 0, Stamp),
            new IndexedFile("vol:1", "/y/photo.jpg", "/y", "photo.jpg", false, 1, Stamp),
        ]);
        Assert.Equal("/y/photo.jpg", Assert.Single(Index.SearchIndexed("photo", ["vol:1"], limit: 5, under: "/y")).Path);
    }

    /// <summary>
    /// The drives' name index is keyed by indexed_files' rowid, so re-indexing or removing one
    /// drive touches only that drive's rows, and the others stay searchable.
    /// </summary>
    [Fact]
    public void ReplacingOrDroppingOneDriveLeavesTheOthersSearchable()
    {
        Index.ReplaceFiles("vol:1", "drive-external", "One", [new IndexedFile("vol:1", "/a/invoice.pdf", "/a", "invoice.pdf", false, 1, Stamp)]);
        Index.ReplaceFiles("vol:2", "drive-external", "Two", [new IndexedFile("vol:2", "/b/invoice.pdf", "/b", "invoice.pdf", false, 1, Stamp)]);

        Index.ReplaceFiles("vol:1", "drive-external", "One", [new IndexedFile("vol:1", "/a/receipt.pdf", "/a", "receipt.pdf", false, 1, Stamp)]);

        Assert.Equal("/b/invoice.pdf", Assert.Single(Index.SearchIndexed("invoice")).Path);
        Assert.Equal("/a/receipt.pdf", Assert.Single(Index.SearchIndexed("receipt")).Path);

        Index.DropSource("vol:2");
        Assert.Empty(Index.SearchIndexed("invoice"));
        Assert.Single(Index.SearchIndexed("receipt"));
        Assert.Equal("ok", FtsIntegrity());
    }

    /// <summary>
    /// An index written by an earlier version — a self-contained FTS table filtered on its
    /// unindexed source_id — is migrated on open, its drives still found afterwards.
    /// </summary>
    [Fact]
    public void AnOldDriveNameIndexIsMigratedOnOpen()
    {
        Index.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/old/holiday.jpg", "/old", "holiday.jpg", false, 1, Stamp)]);
        Index.Close();
        using (var connection = new SqliteConnection($"Data Source={_temp.Path};Pooling=False"))
        {
            connection.Open();
            foreach (var sql in new[]
            {
                "DROP TABLE indexed_files_fts",
                "CREATE VIRTUAL TABLE indexed_files_fts USING fts5(source_id UNINDEXED, name, path UNINDEXED, tokenize='unicode61')",
                "INSERT INTO indexed_files_fts (source_id, name, path) SELECT source_id, name, path FROM indexed_files",
            })
            {
                using var command = connection.CreateCommand();
                command.CommandText = sql;
                command.ExecuteNonQuery();
            }
        }

        Assert.DoesNotContain("content=", FtsDefinition(), StringComparison.Ordinal);
        using var next = _temp.Reopen();

        Assert.Equal("/old/holiday.jpg", Assert.Single(next.SearchIndexed("holiday")).Path);
        next.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/new/beach.jpg", "/new", "beach.jpg", false, 1, Stamp)]);
        Assert.Empty(next.SearchIndexed("holiday"));
        Assert.Single(next.SearchIndexed("beach"));
        next.Close();
        Assert.Contains("content=", FtsDefinition(), StringComparison.Ordinal);
        Assert.Equal("ok", FtsIntegrity());
    }

    private string FtsDefinition()
    {
        using var connection = new SqliteConnection($"Data Source={_temp.Path};Pooling=False");
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = "SELECT sql FROM sqlite_master WHERE name = 'indexed_files_fts'";
        return (string)command.ExecuteScalar()!;
    }

    /// <summary>FTS5's own check that the external-content index matches indexed_files.</summary>
    private string FtsIntegrity()
    {
        using var connection = new SqliteConnection($"Data Source={_temp.Path};Pooling=False");
        connection.Open();
        using var command = connection.CreateCommand();
        command.CommandText = "INSERT INTO indexed_files_fts(indexed_files_fts, rank) VALUES('integrity-check', 1)";
        try
        {
            command.ExecuteNonQuery();
            return "ok";
        }
        catch (SqliteException e)
        {
            return e.Message;
        }
    }

    // MARK: - Maintenance

    [Fact]
    public void RemovingAnAccountTakesEverythingItLeftBehind()
    {
        Index.UpsertItems([CloudItem("/a.txt")], _account);
        Index.RecordCloudSource(_account, "Box", Index.CloudAccountSummary(_account)!);

        Index.DropIndexedCloudSource(_account);

        Assert.Null(Index.GetSource(SearchIndex.SourceIdFor(_account)));
        Assert.Null(Index.CloudAccountSummary(_account));
        Assert.Empty(Index.Search("a", _account));
    }

    [Fact]
    public void LaunchPurgesSourcesOfAccountsThatNoLongerExist()
    {
        var kept = Guid.NewGuid();
        foreach (var id in new[] { _account, kept })
        {
            Index.UpsertItems([CloudItem("/f.txt")], id);
            Index.RecordCloudSource(id, "Account", Index.CloudAccountSummary(id)!);
        }

        Index.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/f.txt", "/", "f.txt", false, 1, Stamp)]);

        Index.PurgeOrphanCloudSources(new HashSet<Guid> { kept });

        Assert.Null(Index.GetSource(SearchIndex.SourceIdFor(_account)));
        Assert.Null(Index.CloudAccountSummary(_account));
        Assert.NotNull(Index.GetSource(SearchIndex.SourceIdFor(kept)));
        Assert.NotNull(Index.GetSource("vol:1"));
    }

    [Fact]
    public void RenamingASourceChangesOnlyItsName()
    {
        Index.UpsertItems([CloudItem("/f.txt")], _account);
        Index.RecordCloudSource(_account, "Old", Index.CloudAccountSummary(_account)!);

        Index.RenameIndexedSource(SearchIndex.SourceIdFor(_account), "New");

        var source = Index.GetSource(SearchIndex.SourceIdFor(_account));
        Assert.Equal("New", source?.DisplayName);
        Assert.Equal(SearchIndex.CloudKind, source?.Kind);
    }

    [Fact]
    public void EraseAllEmptiesEveryStore()
    {
        Index.UpsertItems([CloudItem("/f.txt")], _account);
        Index.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/f.txt", "/", "f.txt", false, 1, Stamp)]);

        Index.WipeAll();

        Assert.Empty(Index.ListIndexedSources());
        Assert.Empty(Index.Search("f", null));
        Assert.Empty(Index.SearchIndexed("f"));
        Assert.Null(Index.CloudAccountSummary(_account));
        Assert.Equal("ok", FtsIntegrity());

        // The emptied index takes a new drive as before.
        Index.ReplaceFiles("vol:1", "drive-external", "Disk", [new IndexedFile("vol:1", "/g.txt", "/", "g.txt", false, 1, Stamp)]);
        Assert.Single(Index.SearchIndexed("g"));
    }

    [Fact]
    public void KnownDrivesPersist()
    {
        var drive = new KnownDrive
        {
            Id = "vol:ABCD-1234",
            VolumeId = "ABCD-1234",
            Label = "Archive",
            Kind = DriveKind.Network,
            LastRootPath = @"Z:\",
            LastIndexed = Stamp,
            TotalFiles = 12,
            TotalBytes = 3456,
        };
        Index.SaveKnownDrives([drive]);
        Index.Close();

        using var next = _temp.Reopen();
        var loaded = Assert.Single(next.LoadKnownDrives());
        Assert.Equal(drive, loaded);
    }
}
