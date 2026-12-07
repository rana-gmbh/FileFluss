// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Tests.Support;
using FileFluss.Core.Transfers;

namespace FileFluss.Core.Tests;

public sealed class TransferEngineTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "ff-transfer-" + Guid.NewGuid().ToString("N"));
    private readonly LocalFileProvider _local = LocalFileProvider.Shared;

    public TransferEngineTests()
    {
        Directory.CreateDirectory(_root);
        LocalFileProvider.RecycleHandler = null;
    }

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string LocalDir(string name)
    {
        var path = Path.Combine(_root, name);
        Directory.CreateDirectory(path);
        return path;
    }

    private static async Task<TransferProgress> Run(TransferRequest request)
    {
        var progress = TransferEngine.CreateProgress(request, PanelSide.Right);
        await TransferEngine.RunAsync(request, progress);
        return progress;
    }

    private static ConflictResolver Always(ConflictChoice choice, bool applyToAll = false)
        => (_, _) => Task.FromResult(new ConflictResolution(choice, applyToAll));

    [Fact]
    public async Task AFailedItemIsNamedInTheSupportLogWithItsReason()
    {
        var source = LocalDir("loop-" + Guid.NewGuid().ToString("N")[..8]);
        var inside = Path.Combine(source, "inside");
        Directory.CreateDirectory(inside);
        var since = DateTimeOffset.Now.AddSeconds(-1);

        // A folder copied into itself fails with a reason, and nothing is copied.
        var item = await _local.GetFileMetadataAsync(source);
        var progress = await Run(new TransferRequest(_local, [item], _local, inside, IsMove: false));

        Assert.Equal(1, progress.FailureCount);
        var lines = SupportLogger.Shared.Snapshot(since).Select(e => e.Message).ToList();
        Assert.Contains(lines, m => m.StartsWith("Transfer item failed: " + item.Name + " — ", StringComparison.Ordinal) && m.Length > ("Transfer item failed: " + item.Name + " — ").Length);
    }

    [Fact]
    public void FailedItemsInTheLogAreCapped()
    {
        var marker = "cap-" + Guid.NewGuid().ToString("N")[..8];
        var request = new TransferRequest(_local, [], _local, _root, IsMove: false);
        var progress = TransferEngine.CreateProgress(request, PanelSide.Right);
        for (var i = 0; i < TransferEngine.LoggedFailureLimit + 25; i++)
        {
            progress.RecordFailure($"{marker}-{i}.txt", "disk full");
        }

        var since = DateTimeOffset.Now.AddSeconds(-1);
        TransferEngine.LogFailures(progress);

        var lines = SupportLogger.Shared.Snapshot(since).Select(e => e.Message).Where(m => m.StartsWith("Transfer item failed: ", StringComparison.Ordinal)).ToList();
        Assert.Equal(TransferEngine.LoggedFailureLimit, lines.Count(m => m.Contains(marker, StringComparison.Ordinal)));
        Assert.Contains("Transfer item failed: +25 more", lines);
    }

    [Fact]
    public async Task LocalToLocalCopiesTreesAndKeepsDates()
    {
        var source = LocalDir("src");
        var target = LocalDir("dst");
        Directory.CreateDirectory(Path.Combine(source, "folder", "inner"));
        await File.WriteAllTextAsync(Path.Combine(source, "folder", "inner", "a.txt"), "aaa");
        var stamp = new DateTime(2024, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        File.SetLastWriteTimeUtc(Path.Combine(source, "folder", "inner", "a.txt"), stamp);

        var item = await _local.GetFileMetadataAsync(Path.Combine(source, "folder"));
        var progress = await Run(new TransferRequest(_local, [item], _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        var copied = Path.Combine(target, "folder", "inner", "a.txt");
        Assert.Equal("aaa", await File.ReadAllTextAsync(copied));
        Assert.Equal(stamp, File.GetLastWriteTimeUtc(copied));
        Assert.Equal(1, progress.TotalFiles);
        Assert.Equal(1.0, progress.Fraction);
        Assert.True(Directory.Exists(Path.Combine(source, "folder")));
    }

    [Fact]
    public async Task UploadAndDownloadCountBytes()
    {
        var source = LocalDir("up");
        await File.WriteAllTextAsync(Path.Combine(source, "x.bin"), new string('x', 1000));
        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/Docs");

        var item = await _local.GetFileMetadataAsync(Path.Combine(source, "x.bin"));
        var up = await Run(new TransferRequest(_local, [item], cloud, "/Docs", IsMove: false));
        Assert.True(up.CompletedCleanly, up.CompletionSummary);
        Assert.Equal(TransferOperation.Uploading, up.Operation);
        Assert.Equal(1000, up.UploadBytes);
        Assert.Equal(1000, cloud.Read("/Docs/x.bin").Length);

        var target = LocalDir("down");
        var remote = await cloud.GetFileMetadataAsync("/Docs/x.bin");
        var down = await Run(new TransferRequest(cloud, [remote], _local, target, IsMove: false));
        Assert.True(down.CompletedCleanly, down.CompletionSummary);
        Assert.Equal(TransferOperation.Downloading, down.Operation);
        Assert.True(File.Exists(Path.Combine(target, "x.bin")));
    }

    [Fact]
    public async Task CloudToCloudStagesAndCountsBothPhases()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        a.AddFile("/Folder/one.txt", "12345");
        a.AddFile("/Folder/Sub/two.txt", "123");
        var folder = await a.GetFileMetadataAsync("/Folder");

        var progress = await Run(new TransferRequest(a, [folder], b, "/", IsMove: true));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.True(progress.IsCloudToCloud);
        Assert.Equal("12345", b.Read("/Folder/one.txt"));
        Assert.Equal("123", b.Read("/Folder/Sub/two.txt"));
        Assert.Equal(16, progress.ExpectedBytes);
        Assert.Equal(16, progress.MovedBytes);
        Assert.False(a.Exists("/Folder"));
    }

    /// <summary>
    /// Preparing a cloud folder lists a few of its folders at once instead of one round trip
    /// after another; the tree still comes out parent before child, and an unreadable folder
    /// is still left out with a failure of its own.
    /// </summary>
    [Fact]
    public async Task APlanListsSeveralFoldersAtOnceAndKeepsParentsFirst()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        for (var i = 0; i < 6; i++)
        {
            a.AddFile($"/Tree/d{i}/f.txt", "x");
            a.AddFile($"/Tree/d{i}/deeper/g.txt", "yy");
        }

        a.AddFolder("/Tree/locked");
        a.UnlistableFolders.Add("/Tree/locked");
        var running = 0;
        var most = 0;
        a.BeforeList = async (_, ct) =>
        {
            var now = Interlocked.Increment(ref running);
            InterlockedMax(ref most, now);
            await Task.Delay(40, ct);
            Interlocked.Decrement(ref running);
        };
        var made = new List<string>();
        b.Log = entry =>
        {
            if (entry.StartsWith("mkdir:", StringComparison.Ordinal))
            {
                lock (made)
                {
                    made.Add(entry["mkdir:".Length..]);
                }
            }
        };

        var progress = await Run(new TransferRequest(a, [await a.GetFileMetadataAsync("/Tree")], b, "/", IsMove: false));

        Assert.InRange(most, 2, 4);
        for (var i = 0; i < 6; i++)
        {
            Assert.Equal("x", b.Read($"/Tree/d{i}/f.txt"));
            Assert.Equal("yy", b.Read($"/Tree/d{i}/deeper/g.txt"));
        }

        Assert.False(b.Exists("/Tree/locked"));
        Assert.Contains(progress.Results, r => r.Name.EndsWith("locked", StringComparison.Ordinal) && r.Status == TransferItemStatus.Failed);
        Assert.All(made, folder => Assert.True(FileFluss.Core.IO.CloudPath.IsRoot(FileFluss.Core.IO.CloudPath.Parent(folder)) || made.IndexOf(FileFluss.Core.IO.CloudPath.Parent(folder)) < made.IndexOf(folder)));
        Assert.True(made.IndexOf("/Tree/d0") < made.IndexOf("/Tree/d0/deeper"));
    }

    private static void InterlockedMax(ref int target, int value)
    {
        int current;
        while ((current = Volatile.Read(ref target)) < value && Interlocked.CompareExchange(ref target, value, current) != current)
        {
        }
    }

    [Fact]
    public async Task SameAccountMovesServerSide()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFile("/a/file.txt", "x");
        cloud.AddFolder("/b");
        var file = await cloud.GetFileMetadataAsync("/a/file.txt");

        var progress = await Run(new TransferRequest(cloud, [file], cloud, "/b", IsMove: true));

        Assert.True(progress.CompletedCleanly);
        Assert.Equal(1, cloud.ServerSideCalls);
        Assert.True(cloud.Exists("/b/file.txt"));
        Assert.False(cloud.Exists("/a/file.txt"));
    }

    [Fact]
    public async Task SameAccountFallsBackWhenServerCannot()
    {
        var cloud = new MemoryCloudProvider { SupportsServerSide = false };
        cloud.AddFile("/a/file.txt", "payload");
        cloud.AddFolder("/b");
        var file = await cloud.GetFileMetadataAsync("/a/file.txt");

        var progress = await Run(new TransferRequest(cloud, [file], cloud, "/b", IsMove: true));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal("payload", cloud.Read("/b/file.txt"));
        Assert.False(cloud.Exists("/a/file.txt"));
    }

    [Fact]
    public async Task KeepBothUsesExplorerNumbering()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        a.AddFile("/report.pdf", "new");
        b.AddFile("/report.pdf", "old");
        b.AddFile("/report (2).pdf", "older");
        var item = await a.GetFileMetadataAsync("/report.pdf");

        var progress = await Run(new TransferRequest(a, [item], b, "/", IsMove: false) { ResolveConflict = Always(ConflictChoice.KeepBoth) });

        Assert.True(progress.CompletedCleanly);
        Assert.Equal("old", b.Read("/report.pdf"));
        Assert.Equal("new", b.Read("/report (3).pdf"));
    }

    [Fact]
    public async Task ReplaceOverwritesAndSkipLeavesAlone()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        a.AddFile("/x.txt", "new");
        a.AddFile("/y.txt", "new");
        b.AddFile("/x.txt", "old");
        b.AddFile("/y.txt", "old");
        var items = new[] { await a.GetFileMetadataAsync("/x.txt"), await a.GetFileMetadataAsync("/y.txt") };
        var answers = new Queue<ConflictChoice>([ConflictChoice.Replace, ConflictChoice.Skip]);

        var progress = await Run(new TransferRequest(a, items, b, "/", IsMove: true)
        {
            ResolveConflict = (_, _) => Task.FromResult(new ConflictResolution(answers.Dequeue(), false)),
        });

        Assert.Equal("new", b.Read("/x.txt"));
        Assert.Equal("old", b.Read("/y.txt"));
        Assert.False(a.Exists("/x.txt"));
        Assert.True(a.Exists("/y.txt"), "a skipped item must never be deleted by a move");
        Assert.Equal(1, progress.SkippedCount);
        Assert.False(progress.CompletedCleanly);
    }

    [Fact]
    public async Task StopSkipsEverythingLeft()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        foreach (var name in new[] { "1.txt", "2.txt", "3.txt" })
        {
            a.AddFile("/" + name, "a");
            b.AddFile("/" + name, "b");
        }

        var items = await a.ListDirectoryAsync("/");
        var progress = await Run(new TransferRequest(a, items, b, "/", IsMove: false) { ResolveConflict = Always(ConflictChoice.Stop) });

        Assert.Equal(3, progress.SkippedCount);
        Assert.All(new[] { "/1.txt", "/2.txt", "/3.txt" }, p => Assert.Equal("b", b.Read(p)));
    }

    [Fact]
    public async Task FailedUploadKeepsTheSourceOfAMove()
    {
        var source = LocalDir("mv");
        await File.WriteAllTextAsync(Path.Combine(source, "keep.txt"), "important");
        await File.WriteAllTextAsync(Path.Combine(source, "go.txt"), "fine");
        var cloud = new MemoryCloudProvider();
        cloud.FailingUploads.Add("keep.txt");
        var items = await _local.ListDirectoryAsync(source);

        var progress = await Run(new TransferRequest(_local, items, cloud, "/", IsMove: true));

        Assert.Equal(1, progress.FailureCount);
        Assert.True(File.Exists(Path.Combine(source, "keep.txt")));
        Assert.False(File.Exists(Path.Combine(source, "go.txt")));
        Assert.Contains("1 of 2", progress.CompletionSummary.Replace("Moved", string.Empty, StringComparison.Ordinal));
    }

    [Fact]
    public async Task FolderCannotGoIntoItself()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/a/b");
        var folder = await cloud.GetFileMetadataAsync("/a");

        var progress = await Run(new TransferRequest(cloud, [folder], cloud, "/a/b", IsMove: true));

        Assert.Equal(1, progress.FailureCount);
        Assert.True(cloud.Exists("/a/b"));
    }

    [Fact]
    public async Task CopyIntoSameFolderMakesANumberedCopy()
    {
        var folder = LocalDir("dup");
        await File.WriteAllTextAsync(Path.Combine(folder, "a.txt"), "x");
        var item = await _local.GetFileMetadataAsync(Path.Combine(folder, "a.txt"));

        var progress = await Run(new TransferRequest(_local, [item], _local, folder, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.True(File.Exists(Path.Combine(folder, "a (2).txt")));
    }

    [Fact]
    public async Task CancelledTransferStaysWhereItStopped()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        a.AddFile("/f.txt", "x");
        var item = await a.GetFileMetadataAsync("/f.txt");
        var request = new TransferRequest(a, [item], b, "/", IsMove: true);
        var progress = TransferEngine.CreateProgress(request, PanelSide.Left);
        progress.Cancel();

        await TransferEngine.RunAsync(request, progress);

        Assert.True(progress.IsComplete);
        Assert.True(progress.IsCancelled);
        Assert.True(a.Exists("/f.txt"));
        Assert.StartsWith("Cancelled", progress.CompletionSummary, StringComparison.Ordinal);
    }

    [Fact]
    public async Task UnsafeRemoteNamesAreSanitisedOnTheWayDown()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFile("/what?.txt", "x");
        var item = await cloud.GetFileMetadataAsync("/what?.txt");
        var target = LocalDir("safe");

        var progress = await Run(new TransferRequest(cloud, [item], _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.True(File.Exists(Path.Combine(target, "what_.txt")));
    }

    [Fact]
    public void UniqueNameCounts()
    {
        var taken = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "a.txt", "A (2).txt" };
        Assert.Equal("a (3).txt", TransferEngine.UniqueName("a.txt", taken));
        Assert.Equal("folder", TransferEngine.UniqueName("folder", taken));
    }

    [Fact]
    public async Task LocalCopiesKeepNamesTheDiskAlreadyHolds()
    {
        // A leading space and a 234-character name are legal on NTFS; copying a file, or a
        // folder holding them, used to trim and cut them as if they came off a server.
        var longName = new string('x', 230) + ".txt";
        var source = LocalDir("legal-src");
        var target = LocalDir("legal-dst");
        await File.WriteAllTextAsync(Path.Combine(source, " notes.txt"), "notes");
        Directory.CreateDirectory(Path.Combine(source, " folder"));
        await File.WriteAllTextAsync(Path.Combine(source, " folder", longName), "long");

        var items = new[]
        {
            await _local.GetFileMetadataAsync(Path.Combine(source, " notes.txt")),
            await _local.GetFileMetadataAsync(Path.Combine(source, " folder")),
        };
        var progress = await Run(new TransferRequest(_local, items, _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal("notes", await File.ReadAllTextAsync(Path.Combine(target, " notes.txt")));
        Assert.Equal("long", await File.ReadAllTextAsync(Path.Combine(target, " folder", longName)));
    }

    [Fact]
    public async Task DownloadsStillGetNamesTheLocalDiskCanHold()
    {
        var cloud = new MemoryCloudProvider();
        cloud.AddFile("/Docs/ a:b.txt", "x", DateTimeOffset.FromUnixTimeSeconds(1_700_000_000));
        var target = LocalDir("download-legal");
        var item = await cloud.GetFileMetadataAsync("/Docs/ a:b.txt");

        var progress = await Run(new TransferRequest(cloud, [item], _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal("x", await File.ReadAllTextAsync(Path.Combine(target, "a_b.txt")));
    }
}
