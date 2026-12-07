// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Models;
using FileFluss.Core.Transfers;

namespace FileFluss.Core.Tests;

/// <summary>The outcome a finished transfer reports: counts, and which items may be deleted after a move.</summary>
public sealed class TransferProgressOutcomeTests
{
    [Fact]
    public void CountsFollowTheRecordedResults()
    {
        var progress = new TransferProgress(TransferOperation.Copying, 6, PanelSide.Left);
        progress.RecordSuccess("a");
        progress.RecordSuccess("b");
        progress.RecordFailure("c", "denied");
        progress.RecordSkip("d");
        progress.RecordSkip("e");
        progress.RecordSuccess("f");

        Assert.Equal(3, progress.SuccessCount);
        Assert.Equal(1, progress.FailureCount);
        Assert.Equal(2, progress.SkippedCount);
        Assert.Equal(6, progress.Results.Count);
        Assert.True(progress.HasErrors);
    }

    [Fact]
    public void AFolderWithAFailedPartIsNotASuccess()
    {
        var progress = new TransferProgress(TransferOperation.Moving, 4, PanelSide.Left);
        progress.RecordSuccess("Folder");
        progress.RecordFailure("Folder/Locked", "denied");
        progress.RecordSuccess("Other");
        progress.RecordFailure(@"Deep\Sub\file.txt", "denied");
        progress.RecordSuccess("Deep");
        progress.RecordSuccess(@"Deep\Sub");

        // "Folder (2)" only shares a prefix with "Folder"; "Fold" is not a folder of the failure.
        progress.RecordSuccess("Folder (2)");
        progress.RecordSuccess("Fold");

        Assert.Equal(new HashSet<string> { "Other", "Folder (2)", "Fold" }, progress.SucceededNames.ToHashSet());
    }

    [Fact]
    public void ManyResultsAreCheapToSummarize()
    {
        var progress = new TransferProgress(TransferOperation.Copying, 40_000, PanelSide.Left);
        for (var i = 0; i < 20_000; i++)
        {
            progress.RecordSuccess($"ok{i}");
            progress.RecordFailure($"bad{i}/x", "denied");
        }

        Assert.Equal(20_000, progress.SucceededNames.Count);
        Assert.Equal(20_000, progress.FailureCount);
    }
}
