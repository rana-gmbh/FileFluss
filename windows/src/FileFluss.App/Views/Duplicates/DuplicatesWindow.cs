// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Duplicates;
using FileFluss.Core.Formatting;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Core.Services;
using FileFluss.Core.Storage;
using FileFluss.Native;
using Microsoft.Win32;
using static FileFluss.Core.Localization;

using Glyphs = FileFluss.App.Services.Glyphs;

namespace FileFluss.App.Views.Duplicates;

/// <summary>
/// Find Duplicates (macOS <c>DuplicatesView</c>): files that are copies of each other across the
/// chosen cloud accounts and local folders, as groups the user can sort, filter by size, and
/// thin out. One window; opening it again brings it forward.
/// </summary>
public sealed class DuplicatesWindow : Window
{
    private const string VerifyFlag = "duplicatesVerifyByDownloading";

    private static DuplicatesWindow? _open;

    private readonly MainViewModel _vm;

    private readonly ProgressBar _spinner = new() { IsIndeterminate = true, Width = 64, Height = 4, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(16, 0, 0, 0) };
    private readonly TextBlock _status = new() { FontSize = 12.5, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 0, 0) };
    private readonly Button _cancel = new() { Padding = new Thickness(12, 4, 12, 5), Margin = new Thickness(12, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly StackPanel _sourceList = new() { Margin = new Thickness(8) };
    private readonly CheckBox _verify = new() { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(16, 0, 0, 0) };
    private readonly Button _addFolder = new() { Padding = new Thickness(12, 5, 12, 6), VerticalAlignment = VerticalAlignment.Center };
    private readonly Button _find = new() { MinWidth = 120, Padding = new Thickness(12, 5, 12, 6), IsDefault = true, VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox _sortPicker = new() { Width = 200, VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox _thresholdPicker = new() { Width = 150, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(12, 0, 0, 0) };
    private readonly CheckBox _showLikely = new() { IsChecked = true, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(16, 0, 0, 0) };
    private readonly FrameworkElement _filterBar;
    private readonly ContentControl _content = new() { Focusable = false, IsTabStop = false };
    private readonly FrameworkElement _placeholder;
    private readonly FrameworkElement _scanningView;
    private readonly TextBlock _scanningText = new() { FontSize = 12.5, TextAlignment = TextAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 520, Margin = new Thickness(0, 12, 0, 0) };
    private readonly FrameworkElement _messageView;
    private readonly TextBlock _messageText = new() { TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, MaxWidth = 420, Margin = new Thickness(0, 10, 0, 0) };
    private readonly FrameworkElement _results;
    private readonly StackPanel _banners = new();
    private readonly ListBox _list;
    private readonly DispatcherTimer _ticker = new() { Interval = TimeSpan.FromMilliseconds(250) };

    private readonly List<DuplicateScanSource> _extraSources = [];
    private readonly HashSet<string> _chosen = new(StringComparer.Ordinal);
    private readonly HashSet<string> _deleting = new(StringComparer.Ordinal);
    private List<DuplicateScanSource> _sources = [];

    private CancellationTokenSource? _scan;
    private DuplicateScanProgress? _progress;
    private DuplicateScanResult? _result;
    private IReadOnlyList<DuplicateGroup> _groups = [];

    /// <summary>Changes whenever <see cref="Groups"/> does: the key of <see cref="_visibleMemo"/>.</summary>
    private int _groupsVersion;
    private readonly DuplicateDetector.VisibleGroupsMemo _visibleMemo = new();

    private IReadOnlyList<DuplicateGroup> Groups
    {
        get => _groups;
        set
        {
            _groups = value;
            _groupsVersion++;
        }
    }

    private DuplicatesWindow(MainViewModel vm, Window? owner)
    {
        _vm = vm;
        Title = L("Find Duplicates");
        Width = 900;
        Height = 680;
        MinWidth = 680;
        MinHeight = 480;
        UseLayoutRounding = true;
        AutomationProperties.SetAutomationId(this, "DuplicatesWindow");
        PlaceOver(owner);

        _list = CreateList();
        _placeholder = BuildPlaceholder();
        _scanningView = BuildScanningView();
        _messageView = BuildMessageView();
        _results = BuildResults();
        _filterBar = BuildFilterBar();

        var root = new DockPanel();
        foreach (var top in new[] { BuildHeader(), Divider(), BuildSourcePanel(), Divider(), _filterBar })
        {
            DockPanel.SetDock(top, Dock.Top);
            root.Children.Add(top);
        }

        root.Children.Add(_content);
        Content = root;

        _ticker.Tick += (_, _) => UpdateStatus();
        Activated += (_, _) =>
        {
            // Accounts connect and panels move while the window sits in the background.
            if (_scan is null)
            {
                RebuildSources();
            }
        };
        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape && !_sortPicker.IsDropDownOpen && !_thresholdPicker.IsDropDownOpen)
            {
                e.Handled = true;
                Close();
            }
        };
        Closed += (_, _) =>
        {
            _scan?.Cancel();
            _ticker.Stop();
            _open = null;
        };

        // The folders the panels show are picked to begin with: "compare what I'm looking at".
        foreach (var source in PanelSources())
        {
            _chosen.Add(source.Id);
        }

        RebuildSources();
        Refresh();
    }

    /// <summary>Opens the window, or brings the open one forward.</summary>
    public static void Show(Window owner, MainViewModel vm)
    {
        if (_open is null)
        {
            _open = new DuplicatesWindow(vm, owner);
            _open.Show();
        }
        else if (_open.WindowState == WindowState.Minimized)
        {
            _open.WindowState = WindowState.Normal;
        }

        _open.Activate();
    }

    // MARK: - Layout

    /// <summary>Centred over the main window but not owned by it, so Reveal can bring the main window forward.</summary>
    private void PlaceOver(Window? owner)
    {
        if (owner is { IsLoaded: true, WindowState: WindowState.Normal })
        {
            WindowStartupLocation = WindowStartupLocation.Manual;
            Left = owner.Left + Math.Max(0, (owner.ActualWidth - Width) / 2);
            Top = owner.Top + Math.Max(0, (owner.ActualHeight - Height) / 2);
        }
        else
        {
            WindowStartupLocation = WindowStartupLocation.CenterScreen;
        }
    }

    private FrameworkElement BuildHeader()
    {
        var heading = new TextBlock { Text = L("Find Duplicates"), FontSize = 20, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level1);
        _status.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        AutomationProperties.SetAutomationId(_status, "DuplicatesStatus");
        AutomationProperties.SetLiveSetting(_status, AutomationLiveSetting.Polite);
        _cancel.Content = L("Cancel");
        AutomationProperties.SetAutomationId(_cancel, "DuplicatesCancelScan");
        _cancel.Click += (_, _) => _scan?.Cancel();

        var grid = new Grid { Margin = new Thickness(20, 14, 20, 14) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Place(grid, heading, 0);
        Place(grid, _spinner, 1);
        Place(grid, _status, 2);
        Place(grid, _cancel, 3);
        return grid;
    }

    private FrameworkElement BuildSourcePanel()
    {
        var label = new TextBlock { Text = L("Look in:"), FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 6) };
        var scroller = new ScrollViewer { Content = _sourceList, MinHeight = 60, MaxHeight = 130, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        var box = new Border { CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(1), Child = scroller };
        box.SetResourceReference(Border.BorderBrushProperty, "DividerStrokeColorDefaultBrush");
        AutomationProperties.SetName(scroller, L("Look in:"));

        _addFolder.Content = L("Add Folder…");
        AutomationProperties.SetAutomationId(_addFolder, "DuplicatesAddFolder");
        _addFolder.Click += (_, _) => ChooseLocalFolder();

        _verify.Content = L("Download files to confirm likely duplicates");
        _verify.ToolTip = L("Files whose service can't vouch for their contents are downloaded and compared byte for byte. This can take a while and uses bandwidth.");
        // Remembered between scans, as on macOS.
        _verify.IsChecked = _vm.Services.Settings.GetFlag(VerifyFlag);
        _verify.Click += (_, _) => _vm.Services.Settings.SetFlag(VerifyFlag, _verify.IsChecked == true);

        _find.Content = L("Find Duplicates");
        AutomationProperties.SetAutomationId(_find, "DuplicatesFind");
        if (Application.Current?.TryFindResource("AccentButtonStyle") is Style accent)
        {
            _find.Style = accent;
        }

        _find.Click += (_, _) => StartScan();

        var bar = new DockPanel { Margin = new Thickness(0, 8, 0, 0), LastChildFill = false };
        foreach (var (element, dock) in new (FrameworkElement, Dock)[] { (_addFolder, Dock.Left), (_verify, Dock.Left), (_find, Dock.Right) })
        {
            DockPanel.SetDock(element, dock);
            bar.Children.Add(element);
        }

        return new StackPanel { Margin = new Thickness(20, 10, 20, 10), Children = { label, box, bar } };
    }

    private FrameworkElement BuildFilterBar()
    {
        _sortPicker.ItemsSource = new[]
        {
            new Option<DuplicateSortOrder>(L("Largest first"), DuplicateSortOrder.LargestFirst),
            new Option<DuplicateSortOrder>(L("Smallest first"), DuplicateSortOrder.SmallestFirst),
            new Option<DuplicateSortOrder>(L("Most space wasted"), DuplicateSortOrder.MostWasted),
            new Option<DuplicateSortOrder>(L("Most copies"), DuplicateSortOrder.MostCopies),
        };
        _sortPicker.SelectedIndex = 0;
        AutomationProperties.SetName(_sortPicker, L("Sort"));
        AutomationProperties.SetAutomationId(_sortPicker, "DuplicatesSort");
        _sortPicker.SelectionChanged += (_, _) => UpdateList();

        _thresholdPicker.ItemsSource = StorageAnalysisSession.SizeThresholds.Select(t => new Option<long>(t.Label, t.Bytes)).ToList();
        _thresholdPicker.SelectedIndex = 0;
        AutomationProperties.SetName(_thresholdPicker, L("Show"));
        AutomationProperties.SetAutomationId(_thresholdPicker, "DuplicatesSizeFilter");
        _thresholdPicker.SelectionChanged += (_, _) => UpdateList();

        _showLikely.Content = L("Show likely duplicates");
        _showLikely.ToolTip = L("Files with the same name and size whose contents couldn't be compared");
        AutomationProperties.SetAutomationId(_showLikely, "DuplicatesShowLikely");
        _showLikely.Click += (_, _) => UpdateList();

        var bar = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(20, 8, 20, 8), Children = { _sortPicker, _thresholdPicker, _showLikely } };
        var panel = new DockPanel();
        var line = Divider();
        DockPanel.SetDock(line, Dock.Bottom);
        panel.Children.Add(line);
        panel.Children.Add(bar);
        return panel;
    }

    private FrameworkElement BuildResults()
    {
        var results = new DockPanel();
        DockPanel.SetDock(_banners, Dock.Top);
        results.Children.Add(_banners);
        results.Children.Add(_list);
        return results;
    }

    private static FrameworkElement BuildPlaceholder()
    {
        var glyph = new TextBlock { Text = Glyphs.Copy, FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 34, HorizontalAlignment = HorizontalAlignment.Center };
        glyph.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        var text = new TextBlock { Text = L("Tick the accounts and folders to compare, then choose Find Duplicates."), TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, MaxWidth = 460, Margin = new Thickness(0, 12, 0, 0) };
        text.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        var detail = new TextBlock
        {
            Text = L("Files are compared by size and by the checksums the services report. Local files are read and hashed; copies whose contents can't be compared are shown as likely duplicates when their names match."),
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            TextAlignment = TextAlignment.Center,
            MaxWidth = 460,
            Margin = new Thickness(0, 8, 0, 0),
        };
        detail.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorTertiaryBrush");
        return Centered(glyph, text, detail);
    }

    private FrameworkElement BuildScanningView()
    {
        var bar = new ProgressBar { IsIndeterminate = true, Width = 220, Height = 4 };
        _scanningText.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        return Centered(bar, _scanningText);
    }

    private FrameworkElement BuildMessageView()
    {
        _messageText.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        AutomationProperties.SetAutomationId(_messageText, "DuplicatesMessage");
        return Centered(_messageText);
    }

    private static Border Banner(string text)
    {
        var glyph = new TextBlock { Text = Glyphs.Warning, FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 13, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 8, 0) };
        var label = new TextBlock { Text = text, FontSize = 12, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        label.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
        var row = new DockPanel { Children = { glyph, label } };
        var border = new Border { Padding = new Thickness(20, 8, 20, 8), Child = row };
        border.SetResourceReference(Border.BackgroundProperty, "SubtleFillColorSecondaryBrush");
        return border;
    }

    private static StackPanel Centered(params UIElement[] children)
    {
        var panel = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        foreach (var child in children)
        {
            panel.Children.Add(child);
        }

        return panel;
    }

    private static Border Divider()
    {
        var line = new Border { Height = 1 };
        line.SetResourceReference(Border.BackgroundProperty, "DividerStrokeColorDefaultBrush");
        return line;
    }

    private static void Place(Grid grid, UIElement element, int column)
    {
        Grid.SetColumn(element, column);
        grid.Children.Add(element);
    }

    private ListBox CreateList()
    {
        var list = new RowList
        {
            BorderThickness = new Thickness(0),
            Background = Brushes.Transparent,
            Padding = new Thickness(0, 4, 0, 4),
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            ItemTemplate = new DataTemplate { VisualTree = new FrameworkElementFactory(typeof(RowView)) },
            ContextMenu = new ContextMenu(),
        };
        VirtualizingPanel.SetIsVirtualizing(list, true);
        VirtualizingPanel.SetVirtualizationMode(list, VirtualizationMode.Recycling);
        ScrollViewer.SetHorizontalScrollBarVisibility(list, ScrollBarVisibility.Disabled);
        AutomationProperties.SetName(list, L("Find Duplicates"));
        AutomationProperties.SetAutomationId(list, "DuplicatesList");
        list.ContextMenuOpening += OnContextMenuOpening;
        list.MouseDoubleClick += (_, e) =>
        {
            if (ItemAt(e.OriginalSource) is MemberItem member && !IsInsideButton(e.OriginalSource))
            {
                _ = RevealAsync(member.Entry);
            }
        };
        list.PreviewKeyDown += (_, e) =>
        {
            if (list.SelectedItem is not MemberItem member)
            {
                return;
            }

            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                _ = RevealAsync(member.Entry);
            }
            else if (e.Key == Key.Delete)
            {
                e.Handled = true;
                _ = DeleteAsync(member);
            }
        };
        list.AddHandler(ButtonBase.ClickEvent, new RoutedEventHandler(OnRowButtonClick));
        return list;
    }

    // MARK: - Sources

    /// <summary>Connected accounts, the folder each visible panel shows, and folders added here — no duplicates.</summary>
    private List<DuplicateScanSource> BuildSources()
    {
        var result = new List<DuplicateScanSource>();
        var services = _vm.Services;
        foreach (var account in services.Accounts.Accounts)
        {
            if (account.IsConnected && services.Hub.Get(account.Id) is { } provider)
            {
                result.Add(DuplicateScanSource.ForAccount(provider, account.DisplayName, account.EffectiveRootPath));
            }
        }

        result.AddRange(PanelSources());
        result.AddRange(_extraSources);
        var seen = new HashSet<string>(StringComparer.Ordinal);
        return result.Where(s => seen.Add(s.Id)).ToList();
    }

    private IEnumerable<DuplicateScanSource> PanelSources()
    {
        foreach (var panel in _vm.SinglePaneMode ? new[] { _vm.ActivePanel } : [_vm.Left, _vm.Right])
        {
            var location = panel.Location;
            if (location.IsCloud)
            {
                var id = location.AccountId!.Value;
                if (_vm.Services.Accounts.Find(id) is { IsConnected: true } account && _vm.Services.Hub.Get(id) is { } provider)
                {
                    yield return DuplicateScanSource.ForAccount(provider, account.DisplayName, location.Path.Length == 0 ? account.EffectiveRootPath : location.Path);
                }
            }
            else if (location.Kind == "local" && location.Path.Length > 0 && Directory.Exists(location.Path))
            {
                yield return DuplicateScanSource.ForLocal(location.Path);
            }
        }
    }

    private void RebuildSources()
    {
        _sources = BuildSources();
        _sourceList.Children.Clear();
        foreach (var source in _sources)
        {
            var box = new CheckBox { IsChecked = _chosen.Contains(source.Id), Margin = new Thickness(0, 2, 0, 2), Tag = source };
            var icon = source.Provider is CloudProvider cloud
                ? (UIElement?)IconCache.LogoTile(cloud.ProviderType, 16)
                : new Image { Source = IconCache.Folder(), Width = 16, Height = 16 };
            var label = new StackPanel { Orientation = Orientation.Horizontal };
            if (icon is not null)
            {
                if (icon is FrameworkElement element)
                {
                    element.Margin = new Thickness(0, 0, 6, 0);
                    element.VerticalAlignment = VerticalAlignment.Center;
                }

                label.Children.Add(icon);
            }

            label.Children.Add(new TextBlock { Text = source.Title, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
            box.Content = label;
            AutomationProperties.SetName(box, source.Title);
            box.Click += (_, _) =>
            {
                if (box.IsChecked == true)
                {
                    _chosen.Add(source.Id);
                }
                else
                {
                    _chosen.Remove(source.Id);
                }

                UpdateFindEnabled();
            };
            _sourceList.Children.Add(box);
        }

        UpdateFindEnabled();
    }

    private List<DuplicateScanSource> ChosenSources() => _sources.Where(s => _chosen.Contains(s.Id)).ToList();

    private void UpdateFindEnabled() => _find.IsEnabled = _scan is null && ChosenSources().Count > 0;

    private void ChooseLocalFolder()
    {
        var dialog = new OpenFolderDialog { Title = L("Add Folder…"), Multiselect = true };
        if (dialog.ShowDialog(this) != true)
        {
            return;
        }

        foreach (var folder in dialog.FolderNames)
        {
            var source = DuplicateScanSource.ForLocal(folder);
            if (!_extraSources.Any(s => s.Id == source.Id))
            {
                _extraSources.Add(source);
            }

            _chosen.Add(source.Id);
        }

        RebuildSources();
    }

    // MARK: - Scanning

    private async void StartScan()
    {
        var sources = ChosenSources();
        if (sources.Count == 0 || _scan is not null)
        {
            return;
        }

        var scan = new CancellationTokenSource();
        var progress = new DuplicateScanProgress();
        _scan = scan;
        _progress = progress;
        _result = null;
        Groups = [];
        SetSourcesEnabled(false);
        _ticker.Start();
        Refresh();
        try
        {
            var verify = _verify.IsChecked == true;
            _result = await Task.Run(() => DuplicateScanner.ScanAsync(sources, verify, progress, scan.Token), CancellationToken.None);
            Groups = _result.Groups;
        }
        catch (Exception e)
        {
            MessageDialog.Error(this, L("Find Duplicates"), e.Message);
        }
        finally
        {
            _ticker.Stop();
            _scan = null;
            scan.Dispose();
            SetSourcesEnabled(true);
            Refresh();
        }
    }

    private void SetSourcesEnabled(bool enabled)
    {
        _sourceList.IsEnabled = enabled;
        _addFolder.IsEnabled = enabled;
        _verify.IsEnabled = enabled;
        UpdateFindEnabled();
    }

    private void Refresh()
    {
        var scanning = _scan is not null;
        _spinner.Visibility = scanning ? Visibility.Visible : Visibility.Collapsed;
        _cancel.Visibility = scanning ? Visibility.Visible : Visibility.Collapsed;
        _filterBar.Visibility = _result is not null ? Visibility.Visible : Visibility.Collapsed;
        UpdateStatus();

        if (scanning)
        {
            _content.Content = _scanningView;
            return;
        }

        if (_result is null)
        {
            _content.Content = _placeholder;
            return;
        }

        if (_result.FailedSources.Count > 0 && _result.FailedSources.Count >= ChosenSources().Count && Groups.Count == 0)
        {
            ShowMessage(L("None of the chosen places could be read."));
            return;
        }

        _banners.Children.Clear();
        if (_result.WasCancelled)
        {
            _banners.Children.Add(Banner(L("Stopped early, so not every file was compared.")));
        }

        if (_result.FailedSources.Count > 0)
        {
            _banners.Children.Add(Banner(L("Couldn't read: {0}", string.Join(", ", _result.FailedSources))));
        }

        UpdateList();
    }

    private void ShowMessage(string text)
    {
        _messageText.Text = text;
        _content.Content = _messageView;
    }

    private void UpdateStatus()
    {
        if (_scan is not null && _progress is not null)
        {
            var text = ProgressText(_progress.Snapshot);
            _status.Text = text;
            _scanningText.Text = text;
        }
        else if (_result is not null)
        {
            var visible = VisibleGroups();
            _status.Text = L("{0} groups · {1} in extra copies", visible.Count, ByteFormatter.Format(visible.Sum(g => g.WastedBytes)));
        }
        else
        {
            _status.Text = string.Empty;
        }
    }

    private static string ProgressText(DuplicateScanSnapshot p) => p.Phase switch
    {
        DuplicateScanPhase.Hashing => L("Comparing local files: {0} of {1} ({2} of {3})", p.Done, p.Total, ByteFormatter.Format(p.BytesDone), ByteFormatter.Format(p.BytesTotal)),
        DuplicateScanPhase.Downloading => L("Downloading to compare: {0} of {1} ({2} of {3})", p.Done, p.Total, ByteFormatter.Format(p.BytesDone), ByteFormatter.Format(p.BytesTotal)),
        _ => p.Current.Length == 0 ? L("{0} files found", p.FilesSeen) : L("{0} files found · {1}", p.FilesSeen, p.Current),
    };

    /// <summary>The groups the filters let through, in the chosen order: worked out once per change of the groups or the filters.</summary>
    private IReadOnlyList<DuplicateGroup> VisibleGroups()
    {
        var order = (_sortPicker.SelectedItem as Option<DuplicateSortOrder>)?.Value ?? DuplicateSortOrder.LargestFirst;
        var minimum = (_thresholdPicker.SelectedItem as Option<long>)?.Value ?? 0;
        return _visibleMemo.Groups(Groups, _groupsVersion, minimum, _showLikely.IsChecked == true, order);
    }

    /// <param name="keepScroll">
    /// The same list with a row more or less (a copy being deleted, then gone): stay where the
    /// user was instead of jumping back to the first group.
    /// </param>
    private void UpdateList(bool keepScroll = false)
    {
        if (_result is null || _scan is not null)
        {
            return;
        }

        UpdateStatus();
        var groups = VisibleGroups();
        if (groups.Count == 0)
        {
            ShowMessage(Groups.Count == 0 ? L("No duplicates found.") : L("No duplicates match these filters."));
            return;
        }

        var rows = new List<object>();
        foreach (var group in groups)
        {
            rows.Add(new GroupItem(group));
            foreach (var member in group.Members)
            {
                rows.Add(new MemberItem(member, group.Confidence, _deleting.Contains(member.Id)));
            }
        }

        var scroll = keepScroll && ReferenceEquals(_content.Content, _results) ? ScrollPosition.Of(_list) : default;
        _list.ItemsSource = rows;
        _content.Content = _results;
        scroll.Restore();
    }

    // MARK: - Rows

    private static object? ItemAt(object source)
    {
        for (var node = source as DependencyObject; node is not null; node = node is Visual or System.Windows.Media.Media3D.Visual3D ? VisualTreeHelper.GetParent(node) : LogicalTreeHelper.GetParent(node))
        {
            if (node is ListBoxItem container)
            {
                return container.DataContext;
            }
        }

        return null;
    }

    private static bool IsInsideButton(object source)
    {
        for (var node = source as DependencyObject; node is not null and not ListBoxItem; node = node is Visual ? VisualTreeHelper.GetParent(node) : LogicalTreeHelper.GetParent(node))
        {
            if (node is ButtonBase)
            {
                return true;
            }
        }

        return false;
    }

    private void OnRowButtonClick(object sender, RoutedEventArgs e)
    {
        if (e.OriginalSource is not Button { Tag: RowAction action } button || ItemAt(button) is not MemberItem member)
        {
            return;
        }

        e.Handled = true;
        switch (action)
        {
            case RowAction.Reveal:
                _ = RevealAsync(member.Entry);
                break;
            case RowAction.Open:
                _ = OpenAsync(member.Entry);
                break;
            case RowAction.Delete:
                _ = DeleteAsync(member);
                break;
        }
    }

    private void OnContextMenuOpening(object sender, ContextMenuEventArgs e)
    {
        if (ItemAt(e.OriginalSource) is not MemberItem member)
        {
            e.Handled = true;
            return;
        }

        _list.SelectedItem = member;
        var entry = member.Entry;
        var items = new List<object>
        {
            ContextMenus.Item(L("Reveal in Panel"), Glyphs.OpenFolder, "Enter", () => _ = RevealAsync(entry)),
        };
        if (entry.IsLocal)
        {
            items.Add(ContextMenus.Item(L("Show in Explorer"), null, null, () => ShowInExplorer(entry)));
            items.Add(ContextMenus.Item(L("Open"), null, null, () => _ = OpenAsync(entry)));
        }

        items.Add(ContextMenus.Item(L("Copy Path"), Glyphs.Copy, null, () => CopyPath(entry)));
        items.Add(new Separator());
        items.Add(ContextMenus.Item(L("Delete…"), Glyphs.Delete, "Del", () => _ = DeleteAsync(member)));
        _list.ContextMenu!.ItemsSource = items;
    }

    // MARK: - Actions

    /// <summary>Opens the copy's folder in the active panel of the main window, with the file selected.</summary>
    private async Task RevealAsync(DuplicateEntry entry)
    {
        var location = entry.AccountId is { } id ? PanelLocation.Cloud(id, entry.ParentPath) : PanelLocation.Local(entry.ParentPath);
        var side = _vm.ActiveSide;
        var main = _vm.Shell.Window;
        if (main.WindowState == WindowState.Minimized)
        {
            main.WindowState = WindowState.Normal;
        }

        main.Activate();
        try
        {
            await _vm.Panel(side).NavigateAsync(location, entry.Name);
            _vm.Shell.FocusPanel(side);
        }
        catch (Exception e)
        {
            MessageDialog.Error(main, L("Find Duplicates"), e.Message);
        }
    }

    private async Task OpenAsync(DuplicateEntry entry)
    {
        try
        {
            await ShellFileOperations.OpenAsync(entry.Path);
        }
        catch (Exception e) when (e is Win32Exception or InvalidOperationException or IOException)
        {
            MessageDialog.Error(this, L("Open"), e.Message);
        }
    }

    private void ShowInExplorer(DuplicateEntry entry)
    {
        try
        {
            ShellFileOperations.RevealInExplorer([entry.Path]);
        }
        catch (Exception e) when (e is Win32Exception or InvalidOperationException or IOException)
        {
            MessageDialog.Error(this, L("Show in Explorer"), e.Message);
        }
    }

    private static void CopyPath(DuplicateEntry entry)
    {
        try
        {
            Clipboard.SetText(entry.Path);
        }
        catch (ExternalException)
        {
            // The clipboard is held by another app; nothing useful to tell the user.
        }
    }

    private async Task DeleteAsync(MemberItem member)
    {
        var entry = member.Entry;
        if (_deleting.Contains(entry.Id))
        {
            return;
        }

        var message = entry.IsLocal
            ? L("“{0}” will be moved to the Recycle Bin.", entry.Name)
            : L("“{0}” will be deleted from {1}. Some services keep deleted files in their own trash for a while.", entry.Name, entry.LocationName);
        if (member.Confidence == DuplicateConfidence.Likely)
        {
            message += "\n\n" + L("These files have the same name and size, but their contents weren't compared, so they may differ.");
        }

        if (!MessageDialog.Confirm(this, L("Delete this copy?"), message, L("Delete"), destructive: true))
        {
            return;
        }

        FileProvider? provider = entry.AccountId is { } id ? _vm.Services.Hub.Get(id) : LocalFileProvider.Shared;
        if (provider is null)
        {
            MessageDialog.Error(this, L("Couldn't delete the copy"), L("Cloud account not connected"));
            return;
        }

        _deleting.Add(entry.Id);
        UpdateList(keepScroll: true);
        try
        {
            await Task.Run(() => DuplicateScanner.DeleteAsync(entry, provider));
            if (TagScope.For(provider) is { } scope)
            {
                AppServices.Current.Tags.RemoveSubtree(scope, entry.Path);
            }

            Groups = DuplicateScanner.Without(Groups, entry);
        }
        catch (RecycleRefusedException e) when (e.Refusal.Kind == RecycleRefusalKind.Declined)
        {
            // The user said no to Windows' own "delete permanently?" warning.
        }
        catch (Exception e)
        {
            MessageDialog.Error(this, L("Couldn't delete the copy"), e.Message);
        }
        finally
        {
            _deleting.Remove(entry.Id);
            UpdateList(keepScroll: true);
        }
    }

    // MARK: - Row types

    private sealed record Option<T>(string Label, T Value)
    {
        public override string ToString() => Label;
    }

    private enum RowAction
    {
        Reveal,
        Open,
        Delete,
    }

    /// <summary>A group's title line.</summary>
    private sealed class GroupItem(DuplicateGroup group)
    {
        public DuplicateGroup Group { get; } = group;

        public override string ToString() => $"{Group.Name}, {L("{0} each · {1} copies", ByteFormatter.Format(Group.Size), Group.Members.Count)}";
    }

    /// <summary>One copy.</summary>
    private sealed class MemberItem(DuplicateEntry entry, DuplicateConfidence confidence, bool isDeleting)
    {
        public DuplicateEntry Entry { get; } = entry;

        public DuplicateConfidence Confidence { get; } = confidence;

        public bool IsDeleting { get; } = isDeleting;

        public override string ToString() => $"{Entry.LocationName}, {Entry.ParentPath}";
    }

    /// <summary>Names each row for UI Automation.</summary>
    private sealed class RowList : ListBox
    {
        protected override void PrepareContainerForItemOverride(DependencyObject element, object item)
        {
            base.PrepareContainerForItemOverride(element, item);
            if (element is ListBoxItem container)
            {
                AutomationProperties.SetName(container, item?.ToString() ?? string.Empty);
                container.Focusable = item is MemberItem;
                container.IsHitTestVisible = true;
            }
        }
    }

    /// <summary>Builds a group header or a member row for whatever item it is given; recycled by the list.</summary>
    private sealed class RowView : Border
    {
        public RowView()
        {
            DataContextChanged += (_, _) => Build();
        }

        private void Build()
        {
            Child = DataContext switch
            {
                GroupItem group => GroupRow(group.Group),
                MemberItem member => MemberRow(member),
                _ => null,
            };
        }

        private static FrameworkElement GroupRow(DuplicateGroup group)
        {
            var name = new TextBlock { Text = group.Name, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
            var detail = new TextBlock { Text = L("{0} each · {1} copies", ByteFormatter.Format(group.Size), group.Members.Count), FontSize = 12, Margin = new Thickness(8, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
            detail.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
            var identical = group.Confidence == DuplicateConfidence.Identical;
            var color = identical ? Color.FromRgb(0x10, 0x8A, 0x3E) : Color.FromRgb(0xC2, 0x6A, 0x00);
            var badge = new Border
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(6, 0, 6, 1),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Background = new SolidColorBrush(Color.FromArgb(0x26, color.R, color.G, color.B)),
                Child = new TextBlock { Text = identical ? L("Identical") : L("Likely"), FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(color) },
                ToolTip = identical ? L("Same size and same checksum") : L("Same name and size, but the contents couldn't be compared"),
            };
            var extra = new TextBlock { Text = L("{0} extra", ByteFormatter.Format(group.WastedBytes)), FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
            extra.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
            DockPanel.SetDock(extra, Dock.Right);
            var row = new DockPanel { Margin = new Thickness(12, 10, 12, 4), LastChildFill = false };
            row.Children.Add(extra);
            foreach (var element in new FrameworkElement[] { name, detail, badge })
            {
                DockPanel.SetDock(element, Dock.Left);
                row.Children.Add(element);
            }

            return row;
        }

        private static FrameworkElement MemberRow(MemberItem member)
        {
            var entry = member.Entry;
            UIElement icon = entry.ProviderType is { } type && IconCache.LogoTile(type, 18) is { } logo
                ? logo
                : new TextBlock { Text = Glyphs.Desktop, FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 16, Width = 18, VerticalAlignment = VerticalAlignment.Center };
            if (icon is FrameworkElement iconElement)
            {
                iconElement.Margin = new Thickness(0, 0, 8, 0);
                iconElement.VerticalAlignment = VerticalAlignment.Center;
            }

            var place = new TextBlock { Text = entry.LocationName };
            var folder = new TextBlock { Text = entry.ParentPath, FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis };
            folder.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
            var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { place, folder } };

            var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            if (entry.ModificationDate is { } date)
            {
                var when = new TextBlock { Text = date.ToLocalTime().ToString("g", Culture), FontSize = 12, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 8, 0) };
                when.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
                actions.Children.Add(when);
            }

            if (member.IsDeleting)
            {
                actions.Children.Add(new ProgressBar { IsIndeterminate = true, Width = 48, Height = 4, VerticalAlignment = VerticalAlignment.Center });
            }
            else
            {
                actions.Children.Add(ActionButton(Glyphs.OpenFolder, L("Reveal in Panel"), RowAction.Reveal));
                if (entry.IsLocal)
                {
                    actions.Children.Add(ActionButton(Glyphs.OpenInNew, L("Open"), RowAction.Open));
                }

                actions.Children.Add(ActionButton(Glyphs.Delete, L("Delete…"), RowAction.Delete));
            }

            DockPanel.SetDock(icon, Dock.Left);
            DockPanel.SetDock(actions, Dock.Right);
            return new DockPanel { Margin = new Thickness(30, 3, 12, 3), Children = { icon, actions, text } };
        }

        private static Button ActionButton(string glyph, string name, RowAction action)
        {
            var button = new Button
            {
                Content = new TextBlock { Text = glyph, FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 13 },
                Padding = new Thickness(6, 3, 6, 3),
                Margin = new Thickness(2, 0, 0, 0),
                Focusable = false,
                ToolTip = name,
                Tag = action,
            };
            if (Application.Current?.TryFindResource("GlyphButton") is Style glyphButton)
            {
                button.Style = glyphButton;
            }

            AutomationProperties.SetName(button, name);
            return button;
        }
    }
}
