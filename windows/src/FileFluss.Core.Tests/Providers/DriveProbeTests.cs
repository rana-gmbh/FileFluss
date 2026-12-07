// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Diagnostics;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;

namespace FileFluss.Core.Tests.Providers;

/// <summary>
/// "This PC" asks every drive at once, and a drive that doesn't answer in time (a mapped drive
/// whose server is gone, a sleeping disk) is listed without its size instead of holding up the
/// whole listing for 20–60 s.
/// </summary>
public sealed class DriveProbeTests
{
    private static CloudFileItem Drive(string root, long used = 1) => new(root, root, root, true, used, CloudFileItem.UnknownDate);

    [Fact]
    public async Task DrivesAreAskedAtOnceAndListedInTheirOrder()
    {
        var watch = Stopwatch.StartNew();
        var items = await LocalFileProvider.ProbeDrivesAsync(
            ["C:", "D:", "E:", "F:"],
            root =>
            {
                Thread.Sleep(300);
                return root == "E:" ? null : Drive(root);
            },
            root => Drive(root, used: 0),
            TimeSpan.FromSeconds(10),
            CancellationToken.None);

        Assert.Equal(["C:", "D:", "F:"], items.Select(i => i.Path));
        Assert.All(items, i => Assert.Equal(1, i.Size));

        // Asked one after another this would take 1.2 s.
        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(1), $"took {watch.Elapsed}");
    }

    [Fact]
    public async Task ADriveThatDoesNotAnswerIsListedWithoutWaitingForIt()
    {
        using var release = new ManualResetEventSlim();
        var watch = Stopwatch.StartNew();
        var items = await LocalFileProvider.ProbeDrivesAsync(
            ["C:", "Z:"],
            root =>
            {
                if (root == "Z:")
                {
                    release.Wait(TimeSpan.FromSeconds(30));
                }

                return Drive(root, used: 5);
            },
            root => Drive(root, used: 0),
            TimeSpan.FromMilliseconds(200),
            CancellationToken.None);
        release.Set();

        Assert.True(watch.Elapsed < TimeSpan.FromSeconds(5), $"took {watch.Elapsed}");
        Assert.Equal(["C:", "Z:"], items.Select(i => i.Path));
        Assert.Equal([5L, 0L], items.Select(i => i.Size));
    }

    [Fact]
    public async Task AProbeThatFailsLeavesOnlyThatDriveOut()
    {
        var items = await LocalFileProvider.ProbeDrivesAsync(
            ["C:", "X:"],
            root => root == "X:" ? throw new UnauthorizedAccessException() : Drive(root),
            root => Drive(root, used: 0),
            TimeSpan.FromSeconds(10),
            CancellationToken.None);

        Assert.Equal(["C:"], items.Select(i => i.Path));
    }
}
