// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Concurrent;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Tests.Support;
using FileFluss.Core.Transfers;

namespace FileFluss.Core.Tests;

/// <summary>Downloads run ahead of the uploads, within limits (macOS <c>DownloadPrefetcherTests</c>).</summary>
public sealed class DownloadPrefetcherTests : IDisposable
{
    private readonly string _staging = Path.Combine(Path.GetTempPath(), "ff-prefetch-" + Guid.NewGuid().ToString("N"));

    public DownloadPrefetcherTests() => Directory.CreateDirectory(_staging);

    public void Dispose() => Directory.Delete(_staging, recursive: true);

    /// <summary>Writes "file &lt;index&gt;" after a short pause.</summary>
    private static DownloadPrefetcher.Fetch Fetcher(ISet<int>? failing = null, int? hangFrom = null) => async (index, folder, ct) =>
    {
        if (index >= hangFrom)
        {
            // Holds until cancelled, like a stalled connection.
            await Task.Delay(TimeSpan.FromSeconds(60), ct);
        }

        await Task.Delay(5, ct);
        if (failing?.Contains(index) == true)
        {
            throw CloudProviderException.ServerError(503);
        }

        var path = Path.Combine(folder, $"file-{index}.txt");
        await File.WriteAllTextAsync(path, $"file {index}", ct);
        return path;
    };

    private string[] Leftovers => Directory.GetFileSystemEntries(_staging);

    [Fact]
    public async Task FilesComeOutInOrderWithinTheLimits()
    {
        var queue = new DownloadPrefetcher(Enumerable.Repeat(10L, 12).ToList(), _staging, new(2, 3, 1_000), Fetcher());
        queue.Start();
        for (var i = 0; i < 12; i++)
        {
            var path = await queue.TakeAsync(i);
            Assert.Equal($"file {i}", await File.ReadAllTextAsync(path));
            queue.Release(i);
            Assert.False(File.Exists(path));
        }

        Assert.True(queue.PeakConcurrentDownloads <= 2);
        Assert.True(queue.PeakHeldFiles <= 3);
        await queue.DisposeAsync();
        Assert.Empty(Leftovers);
    }

    [Fact]
    public async Task TheByteAllowanceCapsWhatIsStaged()
    {
        var queue = new DownloadPrefetcher([100, 100, 100, 100, 900, 100], _staging, new(4, 10, 250), Fetcher());
        queue.Start();
        for (var i = 0; i < 6; i++)
        {
            await queue.TakeAsync(i);
            queue.Release(i);
        }

        Assert.True(queue.PeakHeldFiles <= 2);
        await queue.DisposeAsync();
    }

    [Fact]
    public async Task AFailedDownloadIsReportedForThatFileOnly()
    {
        var queue = new DownloadPrefetcher([1, 1, 1, 1], _staging, new(2, 4, 100), Fetcher(failing: new HashSet<int> { 1 }));
        queue.Start();
        await queue.TakeAsync(0);
        queue.Release(0);
        await Assert.ThrowsAsync<CloudProviderException>(() => queue.TakeAsync(1));
        Assert.Equal("file 2", await File.ReadAllTextAsync(await queue.TakeAsync(2)));
        queue.Release(2);
        await queue.DisposeAsync();
        Assert.Empty(Leftovers);
    }

    [Fact]
    public async Task AskingForALaterFileGivesUpTheSkippedOnes()
    {
        var queue = new DownloadPrefetcher(Enumerable.Repeat(1L, 6).ToList(), _staging, new(2, 3, 100), Fetcher());
        queue.Start();
        Assert.Equal("file 4", await File.ReadAllTextAsync(await queue.TakeAsync(4)));
        queue.Release(4);
        await queue.TakeAsync(5);
        queue.Release(5);
        await queue.DisposeAsync();
        Assert.Empty(Leftovers);
    }

    [Fact]
    public async Task DisposingPartWayStopsDownloadsAndLeavesNothing()
    {
        var queue = new DownloadPrefetcher(Enumerable.Repeat(1L, 6).ToList(), _staging, new(3, 6, 100), Fetcher(hangFrom: 2));
        queue.Start();
        await queue.TakeAsync(0);
        await Task.Delay(50);
        var waiting = queue.TakeAsync(2);
        await Task.Delay(20);
        await queue.DisposeAsync();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiting);
        await Assert.ThrowsAsync<ObjectDisposedException>(() => queue.TakeAsync(3));
        Assert.Empty(Leftovers);
    }

    [Fact]
    public async Task ACancelledConsumerStopsWaiting()
    {
        var queue = new DownloadPrefetcher([1], _staging, DownloadPrefetcher.Limits.Standard, Fetcher(hangFrom: 0));
        queue.Start();
        using var cts = new CancellationTokenSource();
        var waiting = queue.TakeAsync(0, cts.Token);
        cts.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiting);
        await queue.DisposeAsync();
        Assert.Empty(Leftovers);
    }
}

/// <summary>A transfer between two accounts uploads as files come down (macOS <c>CloudToCloudPipelineTests</c>).</summary>
public sealed class TransferPipelineTests
{
    private sealed record Outcome(TransferProgress Progress, string? Staging);

    private static async Task<Outcome> Run(TransferRequest request, DownloadPrefetcher.Limits limits, Action<TransferProgress>? started = null)
    {
        string? staging = null;
        TransferEngine.PrefetchLimitsOverride.Value = limits;
        TransferEngine.StagingStarted.Value = path => staging = path;
        try
        {
            var progress = TransferEngine.CreateProgress(request, PanelSide.Right);
            started?.Invoke(progress);
            await TransferEngine.RunAsync(request, progress);
            return new Outcome(progress, staging);
        }
        finally
        {
            TransferEngine.PrefetchLimitsOverride.Value = null;
            TransferEngine.StagingStarted.Value = null;
        }
    }

    private static async Task<IReadOnlyList<CloudFileItem>> Items(MemoryCloudProvider provider, params string[] paths)
    {
        var items = new List<CloudFileItem>();
        foreach (var path in paths)
        {
            items.Add(await provider.GetFileMetadataAsync(path));
        }

        return items;
    }

    [Fact]
    public async Task TheFirstUploadStartsBeforeTheLastDownloadHasFinished()
    {
        var log = new ConcurrentQueue<string>();
        var a = new MemoryCloudProvider { Log = log.Enqueue };
        var b = new MemoryCloudProvider { Log = log.Enqueue };
        string[] names = ["a.txt", "b.txt", "c.txt", "d.txt"];
        foreach (var name in names)
        {
            a.AddFile("/" + name, "content of " + name);
        }

        // The last download waits until something has gone up. Downloading everything first
        // would hold it the full five seconds instead.
        a.BeforeDownload = async (path, ct) =>
        {
            if (path != "/d.txt")
            {
                return;
            }

            for (var i = 0; i < 500 && !log.Any(e => e.StartsWith("up:", StringComparison.Ordinal)); i++)
            {
                await Task.Delay(10, ct);
            }
        };

        var items = await Items(a, names.Select(n => "/" + n).ToArray());
        var outcome = await Run(new TransferRequest(a, items, b, "/", IsMove: false), new(2, 2, 1_000_000));

        var entries = log.ToList();
        Assert.True(entries.IndexOf("up:/a.txt") < entries.IndexOf("downloaded:/d.txt"), string.Join(", ", entries));
        foreach (var name in names)
        {
            Assert.Equal("content of " + name, b.Read("/" + name));
        }

        var progress = outcome.Progress;
        Assert.True(progress.CompletedCleanly, progress.CompletionSummary);
        Assert.Equal(progress.ExpectedBytes, progress.MovedBytes);
        Assert.Equal(progress.DownloadBytes, progress.UploadBytes);
        Assert.Equal(4, progress.CompletedFiles);
        Assert.NotNull(outcome.Staging);
        Assert.False(Directory.Exists(outcome.Staging));
    }

    [Fact]
    public async Task FoldersAreCreatedBeforeTheFilesInThem()
    {
        var log = new ConcurrentQueue<string>();
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider { Log = log.Enqueue };
        a.AddFolder("/tree/empty");
        a.AddFile("/tree/a.txt", "a");
        a.AddFile("/tree/sub/b.txt", "b");
        a.AddFile("/tree/sub/deeper/c.txt", "c");

        var outcome = await Run(new TransferRequest(a, await Items(a, "/tree"), b, "/", IsMove: true), new(3, 4, 1_000_000));

        var entries = log.ToList();
        Assert.True(outcome.Progress.CompletedCleanly, outcome.Progress.CompletionSummary);
        Assert.Contains("mkdir:/tree/empty", entries);
        Assert.True(entries.IndexOf("mkdir:/tree") < entries.IndexOf("up:/tree/a.txt"));
        Assert.True(entries.IndexOf("mkdir:/tree/sub") < entries.IndexOf("up:/tree/sub/b.txt"));
        Assert.True(entries.IndexOf("mkdir:/tree/sub/deeper") < entries.IndexOf("up:/tree/sub/deeper/c.txt"));
        Assert.Equal("c", b.Read("/tree/sub/deeper/c.txt"));
        Assert.False(a.Exists("/tree"));
        Assert.False(Directory.Exists(outcome.Staging));
    }

    [Fact]
    public async Task ADownloadFailingPartWayFailsItsItemAndAMoveKeepsThatSource()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        for (var i = 1; i <= 5; i++)
        {
            a.AddFile($"/photos/{i}.jpg", $"photo {i}");
        }

        a.AddFile("/z.txt", "zed");
        a.FailingDownloads.Add("/photos/3.jpg");

        var outcome = await Run(new TransferRequest(a, await Items(a, "/photos", "/z.txt"), b, "/", IsMove: true), new(2, 3, 1_000_000));

        var progress = outcome.Progress;
        Assert.Equal(new HashSet<string> { "z.txt" }, progress.SucceededNames.ToHashSet());
        Assert.Equal(1, progress.FailureCount);
        Assert.Equal("zed", b.Read("/z.txt"));
        for (var i = 1; i <= 5; i++)
        {
            Assert.Equal($"photo {i}", a.Read($"/photos/{i}.jpg"));
        }

        Assert.False(a.Exists("/z.txt"));
        Assert.False(Directory.Exists(outcome.Staging));
    }

    [Fact]
    public async Task CancellingPartWayStopsAndCleansUp()
    {
        var a = new MemoryCloudProvider();
        var b = new MemoryCloudProvider();
        var names = Enumerable.Range(1, 6).Select(i => $"f{i}.txt").ToList();
        foreach (var name in names)
        {
            a.AddFile("/" + name, name);
        }

        TransferProgress? running = null;
        // The fourth download cancels the transfer and then stalls, as a slow connection
        // would while the user presses Stop.
        a.BeforeDownload = async (path, ct) =>
        {
            if (path == "/f4.txt")
            {
                running!.Cancel();
                await Task.Delay(TimeSpan.FromSeconds(30), ct);
            }
        };

        var items = await Items(a, names.Select(n => "/" + n).ToArray());
        var outcome = await Run(new TransferRequest(a, items, b, "/", IsMove: true), new(2, 3, 1_000), p => running = p);

        var progress = outcome.Progress;
        Assert.True(progress.IsComplete);
        Assert.True(progress.IsCancelled);
        Assert.False(b.Exists("/f6.txt"));
        var moved = progress.SucceededNames;
        Assert.True(moved.Count < names.Count);
        foreach (var name in names)
        {
            if (moved.Contains(name))
            {
                Assert.Equal(name, b.Read("/" + name));
                Assert.False(a.Exists("/" + name));
            }
            else
            {
                Assert.Equal(name, a.Read("/" + name));
            }
        }

        Assert.False(Directory.Exists(outcome.Staging));
    }
}
