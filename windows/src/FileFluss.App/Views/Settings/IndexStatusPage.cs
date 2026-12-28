// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using FileFluss.App.Services;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Models;
using FileFluss.Core.Search;
using static FileFluss.App.Views.Settings.SettingsKit;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Settings;

/// <summary>
/// Settings → Index Status (macOS <c>IndexStatusSettingsView</c>): every indexed drive and
/// account with when it was indexed and how much, a re-index button per source, Refresh All
/// and Erase All Indexes. Updates itself while indexing runs.
/// </summary>
internal sealed class IndexStatusPage : ContentControl
{
    private readonly AppServices _services;
    private readonly ContentControl _list = new() { Focusable = false, Margin = new Thickness(0, 0, 0, 24) };
    private readonly Button _refreshAll;
    private readonly Button _eraseAll;

    /// <summary>The running jobs' rows listen to them; every reload (and leaving the page) lets go.</summary>
    private readonly List<Action> _jobSubscriptions = [];

    /// <summary>A status query is running; a <see cref="Load"/> meanwhile only asks for one more.</summary>
    private bool _loading;
    private bool _loadPending;

    public IndexStatusPage(AppServices services)
    {
        _services = services;
        _refreshAll = SettingsKit.Button(L("Refresh All"), RefreshAll, glyph: Glyphs.Refresh);
        _eraseAll = SettingsKit.Button(L("Erase All Indexes…"), EraseAll, ButtonLook.Destructive);

        // Enabled once the first status arrives, as the rows decide.
        _refreshAll.IsEnabled = false;
        _eraseAll.IsEnabled = false;
        Focusable = false;
        Content = new StackPanel
        {
            Children =
            {
                _list,
                Card(SettingsKit.Row(L("Erase All Indexes"), _eraseAll,
                    L("This removes the offline search index for every drive and cloud account. Indexing can be redone later."))),
                new Border { Height = 24 },
            },
        };

        var indexing = services.Search.Indexing;
        EventHandler<IndexingFinishedEventArgs> finished = (_, _) => Load();
        System.Collections.Specialized.NotifyCollectionChangedEventHandler jobs = (_, _) => Load();
        Loaded += (_, _) =>
        {
            indexing.IndexingFinished += finished;
            indexing.Jobs.CollectionChanged += jobs;
            Load();
        };
        Unloaded += (_, _) =>
        {
            indexing.IndexingFinished -= finished;
            indexing.Jobs.CollectionChanged -= jobs;
            ReleaseJobs();
        };
    }

    public SettingsPage Page => new("Index Status", this, Accessory: _refreshAll);

    private void ReleaseJobs()
    {
        foreach (var unsubscribe in _jobSubscriptions)
        {
            unsubscribe();
        }

        _jobSubscriptions.Clear();
    }

    /// <summary>
    /// Re-reads the status and rebuilds the rows. The query sums every source's rows, which
    /// takes seconds on a big index and waits behind any index write, so it runs off the UI
    /// thread; a burst of job changes meanwhile costs one more query, not one each.
    /// </summary>
    private void Load() => LoadAsync().Forget("Index Status");

    private async Task LoadAsync()
    {
        if (_loading)
        {
            _loadPending = true;
            return;
        }

        _loading = true;
        try
        {
            do
            {
                _loadPending = false;
                var entries = await ReadStatusAsync();
                if (!IsLoaded)
                {
                    // Left the page; coming back loads afresh.
                    return;
                }

                if (!_loadPending)
                {
                    Show(entries);
                }
            }
            while (_loadPending);
        }
        finally
        {
            _loading = false;
        }
    }

    private Task<IReadOnlyList<IndexStatusEntry>> ReadStatusAsync()
    {
        var search = _services.Search;
        return Task.Run<IReadOnlyList<IndexStatusEntry>>(() => search.Safe(search.Index.GetIndexStatus) ?? []);
    }

    private void Show(IReadOnlyList<IndexStatusEntry> entries)
    {
        ReleaseJobs();
        var hint = L("Index a drive or cloud account from its sidebar context menu to make its contents searchable while offline.");
        _list.Content = entries.Count == 0
            ? Empty(Glyphs.Search, L("No Indexed Sources"), hint)
            : Group(null, [ColumnTitles(), .. entries.Select(SourceRow)], null, hint);

        _refreshAll.IsEnabled = entries.Any(CanRefresh);
        _eraseAll.IsEnabled = entries.Count > 0;
    }

    // MARK: - Table

    /// <summary>A row of the table: the source, then when it was indexed, files, folders and the re-index button.</summary>
    private static Grid Columns(params UIElement[] cells)
    {
        var row = new Grid();
        foreach (var width in new[] { new GridLength(1, GridUnitType.Star), new GridLength(150), new GridLength(84), new GridLength(84), new GridLength(38) })
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        }

        for (var i = 0; i < cells.Length; i++)
        {
            Grid.SetColumn(cells[i], i);
            row.Children.Add(cells[i]);
        }

        return row;
    }

    private static TextBlock Cell(string text, bool isMuted = false, bool isFigure = false)
    {
        var cell = isMuted ? Muted(text, 13) : new TextBlock { Text = text, FontSize = 13 };
        cell.VerticalAlignment = VerticalAlignment.Center;
        cell.TextTrimming = TextTrimming.CharacterEllipsis;
        if (isFigure)
        {
            cell.TextAlignment = TextAlignment.Right;
            System.Windows.Documents.Typography.SetNumeralAlignment(cell, FontNumeralAlignment.Tabular);
        }

        return cell;
    }

    private static Border ColumnTitles()
    {
        TextBlock[] titles = [Cell(L("Source"), true), Cell(L("Last indexed"), true), Cell(L("Files"), true, true), Cell(L("Folders"), true, true)];
        foreach (var title in titles)
        {
            title.FontWeight = FontWeights.Medium;
        }

        return SettingsKit.Row(Columns(titles), minHeight: 32);
    }

    private Border SourceRow(IndexStatusEntry entry)
    {
        var account = entry.AccountId is { } id ? _services.Accounts.Find(id) : null;

        // A renamed account shows its current name; a removed one keeps the name it was indexed under.
        var name = account?.DisplayName ?? entry.DisplayName;
        var kind = entry.IsCloud
            ? account?.ProviderType.DisplayName() ?? L("Cloud")
            : (entry.DriveKind ?? DriveKind.External).DisplayName();

        FrameworkElement? icon = account is null ? null : IconCache.LogoTile(account.ProviderType, 26);
        if (icon is null)
        {
            var symbol = Glyph(entry.IsCloud ? Glyphs.Cloud : entry.DriveKind == DriveKind.Network ? Glyphs.NetworkDrive : Glyphs.HardDrive, 18);
            symbol.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
            symbol.HorizontalAlignment = HorizontalAlignment.Center;
            icon = symbol;
        }

        var title = Cell(name);
        title.FontWeight = FontWeights.Medium;
        title.ToolTip = name;
        var source = new DockPanel { Margin = new Thickness(0, 0, 10, 0) };
        source.Children.Add(new Border { Width = 26, Margin = new Thickness(0, 0, 12, 0), Child = icon });
        source.Children.Add(new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { title, Muted(kind) } });

        FrameworkElement when;
        UIElement action;
        if (_services.Search.Indexing.ActiveJob(entry.SourceId) is { } job)
        {
            var processed = Muted(string.Empty);
            void ShowProgress() => processed.Text = L("{0} files", job.FilesProcessed.ToString("N0", Culture));
            ShowProgress();
            System.ComponentModel.PropertyChangedEventHandler changed = (_, _) => ShowProgress();
            job.PropertyChanged += changed;
            _jobSubscriptions.Add(() => job.PropertyChanged -= changed);
            when = new StackPanel
            {
                VerticalAlignment = VerticalAlignment.Center,
                Children = { new ProgressBar { IsIndeterminate = true, Height = 4, Margin = new Thickness(0, 2, 12, 4) }, processed },
            };
            action = new Border();
        }
        else
        {
            when = Cell(entry.LastIndexed is { } date ? date.LocalDateTime.ToString("g", Culture) : L("Never indexed"), isMuted: true);
            var refresh = IconButton(Glyphs.Refresh, L("Re-index this source"), () => Refresh(entry));
            refresh.HorizontalAlignment = HorizontalAlignment.Right;
            refresh.IsEnabled = CanRefresh(entry);
            AutomationProperties.SetName(refresh, L("Re-index this source") + " — " + name);
            action = refresh;
        }

        return SettingsKit.Row(Columns(
            source,
            when,
            Cell(entry.TotalFiles.ToString("N0", Culture), isFigure: true),
            Cell(entry.TotalFolders.ToString("N0", Culture), isMuted: true, isFigure: true),
            action), minHeight: 54);
    }

    // MARK: - Actions

    private bool CanRefresh(IndexStatusEntry entry)
    {
        if (entry.AccountId is { } id)
        {
            return _services.Accounts.Find(id) is { IsConnected: true, IsOfflineMode: false } && _services.Hub.Get(id) is not null;
        }

        return _services.Search.Drives.IsOnline(entry.SourceId);
    }

    private void Refresh(IndexStatusEntry entry)
    {
        var indexing = _services.Search.Indexing;
        if (entry.AccountId is { } id && _services.Accounts.Find(id) is { } account)
        {
            indexing.IndexCloudAccount(account);
        }
        else
        {
            indexing.IndexDrive(entry.SourceId);
        }
    }

    private void RefreshAll() => RefreshAllAsync().Forget("Refresh All");

    private async Task RefreshAllAsync()
    {
        foreach (var entry in (await ReadStatusAsync()).Where(CanRefresh))
        {
            Refresh(entry);
        }
    }

    private void EraseAll() => EraseAllAsync().Forget("Erase All Indexes");

    private async Task EraseAllAsync()
    {
        if (!MessageDialog.Confirm(Window.GetWindow(this), L("Erase all offline indexes?"),
                L("This removes the offline search index for every drive and cloud account. Indexing can be redone later."),
                L("Erase Everything"), destructive: true))
        {
            return;
        }

        var search = _services.Search;
        foreach (var job in search.Indexing.Jobs.Where(j => !j.IsComplete).ToList())
        {
            job.Cancel();
        }

        // Deleting every row takes a while, and waits for the cancelled walks to let go of the
        // index; the window stays responsive meanwhile.
        _refreshAll.IsEnabled = false;
        _eraseAll.IsEnabled = false;
        await Task.Run(() => search.Safe(() =>
        {
            search.Index.WipeAll();
            search.Drives.ClearIndexedState();
        }));

        // Accounts browsed offline have nothing left to show.
        foreach (var account in _services.Accounts.Accounts.Where(a => a.IsOfflineMode).ToList())
        {
            _services.Accounts.SetOfflineMode(account.Id, false);
        }

        Load();
    }
}
