// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Services;
using FileFluss.Core.Tests.Support;
using FileFluss.Core.Transfers;

namespace FileFluss.Core.Tests;

/// <summary>
/// Between a cloud and this PC a few files travel at once. These pin the limit, and that
/// everything the one-at-a-time engine promised still holds: parents before children,
/// failures that stay with their file, a cancel that stops everything, complete results.
/// </summary>
public sealed class TransferConcurrencyTests : IDisposable
{
    private const int Width = TransferEngine.ConcurrentFileTransfers;

    private readonly string _root = Path.Combine(Path.GetTempPath(), "ff-transfer-c-" + Guid.NewGuid().ToString("N"));
    private readonly LocalFileProvider _local = LocalFileProvider.Shared;

    public TransferConcurrencyTests()
    {
        Directory.CreateDirectory(_root);
        LocalFileProvider.RecycleHandler = null;
    }

    public void Dispose()
    {
        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch (IOException)
        {
        }
    }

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

    /// <summary>
    /// Counts the provider calls under way. Each call waits until the limit's worth are under
    /// way together (or a moment has passed, so a one-at-a-time engine fails rather than
    /// hangs), then lingers a little so that one too many would be seen.
    /// </summary>
    private sealed class Gauge(int target)
    {
        private readonly TaskCompletionSource _full = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private int _now;
        private int _peak;
        private int _calls;

        public int Peak => Volatile.Read(ref _peak);

        public int Now => Volatile.Read(ref _now);

        public int Calls => Volatile.Read(ref _calls);

        /// <summary>Runs when the limit's worth are under way, once.</summary>
        public Action? WhenFull { get; init; }

        /// <summary>Instead of lingering: what a call does once it's let through (e.g. wait for a cancel).</summary>
        public Func<CancellationToken, Task>? Hold { get; init; }

        public async Task EnterAsync(CancellationToken ct)
        {
            Interlocked.Increment(ref _calls);
            var now = Interlocked.Increment(ref _now);
            try
            {
                int peak;
                while ((peak = Volatile.Read(ref _peak)) < now && Interlocked.CompareExchange(ref _peak, now, peak) != peak)
                {
                }

                if (now >= target && _full.TrySetResult())
                {
                    WhenFull?.Invoke();
                }

                try
                {
                    await _full.Task.WaitAsync(TimeSpan.FromSeconds(2), ct);
                }
                catch (TimeoutException)
                {
                    _full.TrySetResult();
                }

                await (Hold?.Invoke(ct) ?? Task.Delay(15, ct));
            }
            finally
            {
                Interlocked.Decrement(ref _now);
            }
        }
    }

    [Fact]
    public async Task ADownloadOfManyFilesMovesSeveralAtOnceButNoMoreThanTheLimit()
    {
        var cloud = new MemoryCloudProvider();
        var date = new DateTimeOffset(2020, 1, 2, 3, 4, 5, TimeSpan.Zero);
        long bytes = 0;
        for (var i = 0; i < 24; i++)
        {
            var content = new string('x', i + 1);
            bytes += content.Length;
            cloud.AddFile($"/Photos/{i:00}.jpg", content, date.AddMinutes(i));
        }

        var gauge = new Gauge(Width);
        cloud.BeforeDownload = (_, ct) => gauge.EnterAsync(ct);
        var target = LocalDir("down");

        var progress = await Run(new TransferRequest(cloud, [await cloud.GetFileMetadataAsync("/Photos")], _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal(Width, gauge.Peak);
        Assert.Equal(24, gauge.Calls);

        // Every file, its own date, and the byte and file counts adding up to the whole.
        for (var i = 0; i < 24; i++)
        {
            var file = Path.Combine(target, "Photos", $"{i:00}.jpg");
            Assert.Equal(new string('x', i + 1), await File.ReadAllTextAsync(file));
            Assert.Equal(date.AddMinutes(i).UtcDateTime, File.GetLastWriteTimeUtc(file));
        }

        Assert.Equal(24, progress.CompletedFiles);
        Assert.Equal(24, progress.TotalFiles);
        Assert.Equal(bytes, progress.DownloadBytes);
        Assert.Equal(bytes, progress.ExpectedBytes);
        Assert.Equal(1.0, progress.Fraction);
        Assert.Equal("Photos", Assert.Single(progress.Results).Name);
    }

    [Fact]
    public async Task AnUploadOfManySelectedFilesMovesSeveralAtOnceButNoMoreThanTheLimit()
    {
        var source = LocalDir("up");
        var items = new List<CloudFileItem>();
        for (var i = 0; i < 20; i++)
        {
            var file = Path.Combine(source, $"{i:00}.txt");
            await File.WriteAllTextAsync(file, $"file {i}");
            File.SetLastWriteTimeUtc(file, new DateTime(2019, 5, 6, 7, 8, i, DateTimeKind.Utc));
            items.Add(await _local.GetFileMetadataAsync(file));
        }

        var cloud = new MemoryCloudProvider();
        cloud.AddFolder("/Inbox");
        var gauge = new Gauge(Width);
        cloud.BeforeUpload = (_, ct) => gauge.EnterAsync(ct);

        var progress = await Run(new TransferRequest(_local, items, cloud, "/Inbox", IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal(Width, gauge.Peak);
        Assert.Equal(20, progress.Results.Count);
        Assert.Equal(items.Select(i => i.Name).Order(), progress.Results.Select(r => r.Name).Order());
        Assert.Equal(20, progress.CompletedFiles);
        for (var i = 0; i < 20; i++)
        {
            Assert.Equal($"file {i}", cloud.Read($"/Inbox/{i:00}.txt"));
            Assert.Equal(new DateTimeOffset(2019, 5, 6, 7, 8, i, TimeSpan.Zero), cloud.ModifiedAt($"/Inbox/{i:00}.txt"));
        }
    }

    /// <summary>
    /// A folder's files go across in Explorer's order — "2" before "10" — whatever order the
    /// volume lists them in, so the names under the bar follow the album (macOS: the Finder's).
    /// </summary>
    [Fact]
    public async Task AFoldersFilesGoInExplorersOrder()
    {
        var album = Path.Combine(LocalDir("music"), "Album");
        Directory.CreateDirectory(album);
        foreach (var name in new[] { "10 - Finale.mp3", "2 - Adagio.mp3", "1 - Allegro.mp3", "B.txt", "a.txt" })
        {
            await File.WriteAllTextAsync(Path.Combine(album, name), name);
        }

        var entries = await TransferEngine.WalkAsync(_local, await _local.GetFileMetadataAsync(album), [], CancellationToken.None);

        Assert.Equal(["1 - Allegro.mp3", "2 - Adagio.mp3", "10 - Finale.mp3", "a.txt", "B.txt"], entries.Select(e => e.Item.Name));
    }

    [Fact]
    public async Task FoldersAreCreatedBeforeTheFilesInsideThem()
    {
        var source = LocalDir("tree");
        var project = Path.Combine(source, "Project");
        foreach (var folder in new[] { "", "a", Path.Combine("a", "b"), Path.Combine("a", "b", "c"), "d" })
        {
            Directory.CreateDirectory(Path.Combine(project, folder));
            for (var i = 0; i < 5; i++)
            {
                await File.WriteAllTextAsync(Path.Combine(project, folder, $"f{i}.txt"), folder + i);
            }
        }

        var cloud = new MemoryCloudProvider();
        var log = new ConcurrentQueue<string>();
        cloud.Log = log.Enqueue;
        var gauge = new Gauge(Width);
        cloud.BeforeUpload = (_, ct) => gauge.EnterAsync(ct);

        var progress = await Run(new TransferRequest(_local, [await _local.GetFileMetadataAsync(project)], cloud, "/", IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.True(gauge.Peak > 1, "the files of a tree should travel together");
        Assert.True(gauge.Peak <= Width);

        var entries = log.ToList();
        var uploads = entries.Where(e => e.StartsWith("up:", StringComparison.Ordinal)).ToList();
        Assert.Equal(25, uploads.Count);
        foreach (var upload in uploads)
        {
            var parent = CloudPath.Parent(upload["up:".Length..]);
            var created = entries.IndexOf("mkdir:" + parent);
            Assert.True(created >= 0 && created < entries.IndexOf(upload), $"{parent} must exist before {upload}");
        }
    }

    [Fact]
    public async Task DownloadedFilesFindTheirFolderAlreadyThere()
    {
        var cloud = new MemoryCloudProvider();
        foreach (var folder in new[] { "/T", "/T/a", "/T/a/b", "/T/c" })
        {
            for (var i = 0; i < 4; i++)
            {
                cloud.AddFile($"{folder}/f{i}.txt", folder + i);
            }
        }

        var target = LocalDir("down-tree");
        var missing = new ConcurrentBag<string>();
        var gauge = new Gauge(Width);
        cloud.BeforeDownload = async (path, ct) =>
        {
            var parent = Path.Combine([target, .. CloudPath.Parent(path).Split('/', StringSplitOptions.RemoveEmptyEntries)]);
            if (!Directory.Exists(parent))
            {
                missing.Add(path);
            }

            await gauge.EnterAsync(ct);
        };

        var progress = await Run(new TransferRequest(cloud, [await cloud.GetFileMetadataAsync("/T")], _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Empty(missing);
        Assert.True(gauge.Peak > 1);
        Assert.Equal("/T/a/b3", await File.ReadAllTextAsync(Path.Combine(target, "T", "a", "b", "f3.txt")));
    }

    [Fact]
    public async Task OneFailedFileFailsOnlyItsOwnFolderAndTheRestArrives()
    {
        var cloud = new MemoryCloudProvider();
        for (var i = 0; i < 10; i++)
        {
            cloud.AddFile($"/Docs/{i}.txt", i.ToString(System.Globalization.CultureInfo.InvariantCulture));
            cloud.AddFile($"/Other/{i}.txt", "other");
        }

        cloud.FailingDownloads.Add("/Docs/3.txt");
        var gauge = new Gauge(Width);
        cloud.BeforeDownload = (_, ct) => gauge.EnterAsync(ct);
        var target = LocalDir("partial");

        var progress = await Run(new TransferRequest(cloud, await cloud.ListDirectoryAsync("/"), _local, target, IsMove: true));

        Assert.False(progress.IsCancelled);
        // The folder arrived without one file: incomplete, not failed, and not a success.
        Assert.Equal(0, progress.FailureCount);
        Assert.Equal(1, progress.PartialCount);
        Assert.Equal(1, progress.SuccessCount);
        Assert.Equal(TransferItemStatus.Partial, progress.Results.Single(r => r.Name == "Docs").Status);
        Assert.DoesNotContain("Docs", progress.SucceededNames);
        // The file's name on the first line, the reason on its own below it, as on the Mac.
        var docs = progress.Results.Single(r => r.Name == "Docs");
        Assert.StartsWith("1 of 10 files failed: “3.txt”\n", docs.ErrorMessage);
        Assert.Equal((1, 10), (docs.FailedFiles, docs.FileCount));
        Assert.Contains("1 of", progress.CompletionSummary);
        Assert.Equal(TransferItemStatus.Succeeded, progress.Results.Single(r => r.Name == "Other").Status);
        Assert.True(gauge.Peak > 1);

        // The other files of the failed folder still came down; its source stays whole.
        Assert.Equal(9, Directory.GetFiles(Path.Combine(target, "Docs")).Length);
        Assert.False(File.Exists(Path.Combine(target, "Docs", "3.txt")));
        Assert.True(cloud.Exists("/Docs/3.txt"));
        Assert.True(cloud.Exists("/Docs/4.txt"));

        // The folder that arrived whole was moved.
        Assert.Equal(10, Directory.GetFiles(Path.Combine(target, "Other")).Length);
        Assert.False(cloud.Exists("/Other"));
    }

    [Fact]
    public async Task AMoveOfManyFilesKeepsOnlyTheSourceOfTheOneThatFailed()
    {
        var source = LocalDir("move");
        var items = new List<CloudFileItem>();
        for (var i = 0; i < 9; i++)
        {
            var file = Path.Combine(source, $"m{i}.txt");
            await File.WriteAllTextAsync(file, "m");
            items.Add(await _local.GetFileMetadataAsync(file));
        }

        var cloud = new MemoryCloudProvider();
        cloud.FailingUploads.Add("m5.txt");
        var gauge = new Gauge(Width);
        cloud.BeforeUpload = (_, ct) => gauge.EnterAsync(ct);

        var progress = await Run(new TransferRequest(_local, items, cloud, "/", IsMove: true));

        Assert.Equal(1, progress.FailureCount);
        Assert.Equal(8, progress.SuccessCount);
        Assert.Equal("m5.txt", progress.Results.Single(r => r.Status == TransferItemStatus.Failed).Name);
        Assert.Equal(["m5.txt"], Directory.GetFiles(source).Select(Path.GetFileName));
        Assert.False(cloud.Exists("/m5.txt"));
        Assert.Equal(8, cloud.AllPaths.Count(p => p.StartsWith("/m", StringComparison.Ordinal)));
        Assert.Equal(8, progress.CompletedFiles);
    }

    [Fact]
    public async Task CancelStopsEveryFileInFlightAndStartsNoOther()
    {
        var source = LocalDir("cancel");
        var folder = Path.Combine(source, "Big");
        Directory.CreateDirectory(folder);
        for (var i = 0; i < 30; i++)
        {
            await File.WriteAllTextAsync(Path.Combine(folder, $"{i:00}.bin"), "data");
        }

        var cloud = new MemoryCloudProvider();
        var request = new TransferRequest(_local, [await _local.GetFileMetadataAsync(folder)], cloud, "/", IsMove: true);
        var progress = TransferEngine.CreateProgress(request, PanelSide.Right);
        var gauge = new Gauge(Width)
        {
            // The limit's worth are under way and held there: then the user cancels.
            WhenFull = progress.Cancel,
            Hold = ct => Task.Delay(Timeout.Infinite, ct),
        };
        cloud.BeforeUpload = (_, ct) => gauge.EnterAsync(ct);

        var run = TransferEngine.RunAsync(request, progress);
        Assert.Same(run, await Task.WhenAny(run, Task.Delay(TimeSpan.FromSeconds(10))));

        Assert.True(progress.IsCancelled);
        Assert.True(progress.IsComplete);

        // Nothing was left running past the end, and nothing started after the cancel.
        Assert.Equal(0, gauge.Now);
        Assert.Equal(Width, gauge.Calls);
        await Task.Delay(50);
        Assert.Equal(Width, gauge.Calls);

        // A cancelled move deletes nothing, and no file counts as done.
        Assert.Equal(30, Directory.GetFiles(folder).Length);
        Assert.Equal(0, progress.CompletedFiles);
        Assert.DoesNotContain(cloud.AllPaths, p => p.EndsWith(".bin", StringComparison.Ordinal));
    }

    [Fact]
    public async Task TagsOfEveryFileTravelWithThem()
    {
        var source = LocalDir("tagged");
        var folder = Path.Combine(source, "Album");
        Directory.CreateDirectory(folder);
        var red = new FileTag("Red", TagColor.Red);
        using var store = new TagStore(LocalDir("store"));
        var items = new List<CloudFileItem>();
        for (var i = 0; i < 12; i++)
        {
            var inside = Path.Combine(folder, $"p{i}.jpg");
            await File.WriteAllTextAsync(inside, "jpg");
            store.SetTags(TagScope.Local, inside, [red]);
            var loose = Path.Combine(source, $"l{i}.txt");
            await File.WriteAllTextAsync(loose, "txt");
            store.SetTags(TagScope.Local, loose, [red]);
            items.Add(await _local.GetFileMetadataAsync(loose));
        }

        items.Add(await _local.GetFileMetadataAsync(folder));
        var cloud = new MemoryCloudProvider();
        var gauge = new Gauge(Width);
        cloud.BeforeUpload = (_, ct) => gauge.EnterAsync(ct);

        var progress = await Run(new TransferRequest(_local, items, cloud, "/", IsMove: false) { Tags = store });

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        var scope = TagScope.For(cloud)!;
        for (var i = 0; i < 12; i++)
        {
            Assert.Equal([red], store.Tags(scope, $"/Album/p{i}.jpg"));
            Assert.Equal([red], store.Tags(scope, $"/l{i}.txt"));
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ALargeFileTravelsAloneAndSmallOnesStillGoTogetherAroundIt(bool inAFolder)
    {
        // Small files on both sides of the large one: in a folder, those of a subfolder come
        // after it (the tree is gone through folder by folder); a selection keeps its order.
        var cloud = new MemoryCloudProvider();
        var folder = inAFolder ? "/Mix" : "/";
        for (var i = 0; i < 16; i++)
        {
            cloud.AddFile(CloudPath.Combine(inAFolder && i >= 4 ? "/Mix/sub" : folder, $"s{i:00}.txt"), "small");
        }

        var big = CloudPath.Combine(folder, "big.bin");
        cloud.AddFile(big, "stands in for 64 MB");
        cloud.ListedSizes[big] = TransferEngine.LargeFileBytes;

        var gate = new object();
        var active = new HashSet<string>(StringComparer.Ordinal);
        var overlapped = new List<string>();
        var smallPeak = 0;
        cloud.BeforeDownload = async (path, ct) =>
        {
            var isBig = path == big;
            lock (gate)
            {
                if (isBig ? active.Count > 0 : active.Contains(big))
                {
                    overlapped.Add(path);
                }

                active.Add(path);
                if (!isBig)
                {
                    smallPeak = Math.Max(smallPeak, active.Count);
                }
            }

            try
            {
                await Task.Delay(isBig ? 120 : 30, ct);
            }
            finally
            {
                lock (gate)
                {
                    active.Remove(path);
                }
            }
        };

        List<CloudFileItem> items;
        if (inAFolder)
        {
            items = [await cloud.GetFileMetadataAsync("/Mix")];
        }
        else
        {
            var listed = await cloud.ListDirectoryAsync("/");
            items = [.. listed.Where(i => i.Path != big).OrderBy(i => i.Name, StringComparer.Ordinal)];
            items.Insert(8, listed.Single(i => i.Path == big));
        }

        var target = LocalDir("mixed");
        var progress = await Run(new TransferRequest(cloud, items, _local, target, IsMove: false));

        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Empty(overlapped);
        Assert.Equal(Width, smallPeak);
        Assert.Equal(17, progress.CompletedFiles);
        Assert.True(File.Exists(Path.Combine(target, inAFolder ? "Mix" : string.Empty, "big.bin")));
    }

    [Fact]
    public void EachFileInFlightKeepsItsOwnBytes()
    {
        var progress = new TransferProgress(TransferOperation.Downloading, 1, PanelSide.Left);
        var first = progress.StartFile("first", 100);
        var second = progress.StartFile("second", 50);
        progress.AddDownloadBytes(first, 60);
        progress.AddDownloadBytes(second, 10);

        // The latest file is shown, with its own bytes only; the totals have everything.
        Assert.Equal("second", progress.CurrentFileName);
        Assert.Equal(10, progress.CurrentFileBytes);
        Assert.Equal(0.2, progress.CurrentFileFraction);
        Assert.Equal(70, progress.DownloadBytes);

        // When it finishes, the one still on its way is shown again.
        progress.FinishFile(second, completed: true);
        Assert.Equal("first", progress.CurrentFileName);
        Assert.Equal(60, progress.CurrentFileBytes);
        Assert.Equal(1, progress.CompletedFiles);

        // A file that failed doesn't count as done.
        progress.FinishFile(first, completed: false);
        Assert.Equal(1, progress.CompletedFiles);
    }
}
