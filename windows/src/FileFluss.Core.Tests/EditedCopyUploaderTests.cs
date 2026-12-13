// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Tests.Support;
using FileFluss.Core.Transfers;
using static FileFluss.Core.Localization;

namespace FileFluss.Core.Tests;

/// <summary>Saves of an opened cloud file go back to the account (macOS EditedCopyUploaderTests).</summary>
public sealed class EditedCopyUploaderTests : IDisposable
{
    private static readonly DateTimeOffset Opened = new(2026, 1, 1, 12, 0, 0, TimeSpan.Zero);
    private readonly string _folder = Path.Combine(Path.GetTempPath(), "ff-edited-" + Guid.NewGuid().ToString("N")[..8]);
    private readonly MemoryCloudProvider _provider = new();
    private readonly List<TransferProgress> _transfers = [];
    private readonly List<string> _folders = [];
    private readonly string _copy;
    private readonly CloudFileItem _item;
    private readonly EditedCopyUploader _uploader = EditedCopyUploader.Shared;

    public EditedCopyUploaderTests()
    {
        _uploader.Reset();
        // Passes run when the test says so, not on the timer.
        _uploader.Interval = TimeSpan.FromHours(1);
        Directory.CreateDirectory(_folder);
        _provider.AddFolder("/Docs");
        _provider.AddFile("/Docs/Report.docx", "v1", Opened);
        _copy = Path.Combine(_folder, "Report.docx");
        File.WriteAllText(_copy, "v1");
        File.SetLastWriteTimeUtc(_copy, Opened.UtcDateTime);
        _item = new CloudFileItem("/Docs/Report.docx", "Report.docx", "/Docs/Report.docx", false, 2, Opened);
        _uploader.Watch(_copy, _provider, PanelSide.Left, _item, _transfers.Add, _folders.Add);
    }

    public void Dispose()
    {
        _uploader.Reset();
        _uploader.Interval = TimeSpan.FromSeconds(2);
        _uploader.RetryDelay = TimeSpan.FromMinutes(1);
        try
        {
            Directory.Delete(_folder, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    /// <summary>Saves <paramref name="text"/> into the copy, as an app would.</summary>
    private void Save(string text, int minutesLater = 5)
    {
        File.WriteAllText(_copy, text);
        File.SetLastWriteTimeUtc(_copy, Opened.UtcDateTime.AddMinutes(minutesLater));
    }

    [Fact]
    public async Task AFinishedSaveReplacesTheFileOnTheAccountOnce()
    {
        await _uploader.CheckAsync();
        Assert.Empty(_transfers);

        Save("v2 edited");
        Assert.True(_uploader.HasPendingEdit(_copy));
        // The first pass sees the save, the second finds it finished.
        await _uploader.CheckAsync();
        Assert.Empty(_transfers);
        await _uploader.CheckAsync();

        Assert.Equal("v2 edited", _provider.Read("/Docs/Report.docx"));
        var transfer = Assert.Single(_transfers);
        Assert.Equal(1, transfer.SuccessCount);
        Assert.True(transfer.IsComplete);
        Assert.Equal(["/Docs"], _folders);
        Assert.False(_uploader.HasPendingEdit(_copy));
        Assert.Equal(["/", "/Docs", "/Docs/Report.docx"], _provider.AllPaths);

        // Nothing new, nothing sent.
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Single(_transfers);

        // Opening it again reuses the copy rather than setting it aside.
        var listed = (await _provider.ListDirectoryAsync("/Docs")).Single();
        Assert.True(_uploader.IsUploadedCopy(_copy, listed));
        Assert.False(_uploader.IsUploadedCopy(_copy, _item));

        Save("v3", minutesLater: 10);
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Equal("v3", _provider.Read("/Docs/Report.docx"));
        Assert.Equal(2, _transfers.Count);
    }

    [Fact]
    public async Task AFileChangedOnTheAccountIsNeverWrittenOver()
    {
        _provider.AddFile("/Docs/Report.docx", "someone else's version", Opened.AddHours(1));
        Save("mine");
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();

        Assert.Equal("someone else's version", _provider.Read("/Docs/Report.docx"));
        var beside = CachedCopy.PreservedName("Report.docx", Opened.UtcDateTime.AddMinutes(5).ToLocalTime());
        Assert.Equal("mine", _provider.Read("/Docs/" + beside));
        var transfer = Assert.Single(_transfers);
        Assert.Equal(1, transfer.SuccessCount);
        Assert.Equal(
            [L("“{0}” was changed on the account after you opened it, so your changes were uploaded beside it as “{1}”.", "Report.docx", beside)],
            transfer.Notes);

        // Later saves go to the copy beside it, not over the other version.
        Save("mine, again", minutesLater: 10);
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Equal("mine, again", _provider.Read("/Docs/" + beside));
        Assert.Equal("someone else's version", _provider.Read("/Docs/Report.docx"));
    }

    [Fact]
    public async Task ACopyFileFlussDownloadsAgainIsNoEdit()
    {
        var newer = Opened.AddHours(1);
        _provider.AddFile("/Docs/Report.docx", "newer on the account", newer);
        File.WriteAllText(_copy, "newer on the account");
        File.SetLastWriteTimeUtc(_copy, newer.UtcDateTime);
        _uploader.DidDownload(_copy, new CloudFileItem("/Docs/Report.docx", "Report.docx", "/Docs/Report.docx", false, 20, newer));

        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Empty(_transfers);
        Assert.False(_uploader.HasPendingEdit(_copy));
    }

    [Fact]
    public async Task AFailedUploadKeepsTheEditPendingAndWaitsBeforeTryingAgain()
    {
        _provider.BeforeUpload = (_, _) => throw CloudProviderException.ServerError(500);
        Save("offline edit");
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();

        Assert.Equal(1, Assert.Single(_transfers).FailureCount);
        Assert.True(_uploader.HasPendingEdit(_copy));
        Assert.Equal("v1", _provider.Read("/Docs/Report.docx"));

        // Waits rather than filling the transfers list.
        _provider.BeforeUpload = null;
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Single(_transfers);
        Assert.Equal("v1", _provider.Read("/Docs/Report.docx"));
    }

    [Fact]
    public async Task AFailedUploadIsRetriedOnceItsWaitIsOver()
    {
        _uploader.RetryDelay = TimeSpan.Zero;
        _provider.BeforeUpload = (_, _) => throw CloudProviderException.ServerError(500);
        Save("offline edit");
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Equal(1, Assert.Single(_transfers).FailureCount);

        _provider.BeforeUpload = null;
        await _uploader.CheckAsync();
        Assert.Equal(2, _transfers.Count);
        Assert.Equal("offline edit", _provider.Read("/Docs/Report.docx"));
    }

    [Fact]
    public async Task ANewSaveAfterAFailedUploadGoesUpRightAway()
    {
        _provider.BeforeUpload = (_, _) => throw CloudProviderException.ServerError(500);
        Save("offline edit");
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();

        _provider.BeforeUpload = null;
        Save("edited again", minutesLater: 10);
        await _uploader.CheckAsync();
        await _uploader.CheckAsync();
        Assert.Equal(2, _transfers.Count);
        Assert.Equal("edited again", _provider.Read("/Docs/Report.docx"));
        Assert.False(_uploader.HasPendingEdit(_copy));
    }

    [Fact]
    public async Task ADeletedCopyIsNoLongerWatched()
    {
        File.Delete(_copy);
        await _uploader.CheckAsync();
        Assert.Equal(0, _uploader.WatchedCount);
    }
}
