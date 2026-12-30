// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Media;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Accounts;
using FileFluss.App.Views.Dialogs;
using FileFluss.App.Views.Layout;
using FileFluss.Core;
using FileFluss.Core.Commands;
using FileFluss.Core.Diagnostics;
using FileFluss.Core.Formatting;
using FileFluss.Core.IO;
using FileFluss.Core.Models;
using FileFluss.Core.Sync;
using FileFluss.Native;
using Microsoft.Win32;
using static FileFluss.App.Views.Settings.SettingsKit;
using static FileFluss.Core.Localization;

using Glyphs = FileFluss.App.Services.Glyphs;
using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Settings;

/// <summary>
/// Settings (macOS <c>SettingsView</c>): the list of pages, and the chosen page beside it. The
/// window has the default layout's colours whatever layout the main window has. Changes apply
/// and persist immediately; there is no OK button.
/// </summary>
public sealed class SettingsWindow : Window
{
    private static SettingsWindow? _open;
    private readonly MainViewModel _main;
    private readonly AppServices _services;
    private readonly ListBox _pages = new();
    private readonly TextBlock _title = new() { FontSize = 20, FontWeight = FontWeights.Bold, VerticalAlignment = VerticalAlignment.Center };
    private readonly ContentControl _accessory = new() { Focusable = false };
    private readonly ContentControl _page = new() { Focusable = false };
    private readonly ContentControl _footer = new() { Focusable = false };
    private readonly ScrollViewer _scroller;
    private string _current = "general";
    private bool _focusExclusionField;
    private bool _cloudPageIsStale;

    private static readonly (string Key, string Glyph, string Label)[] Pages =
    [
        ("general", Glyphs.Settings, "General"),
        ("appearance", Glyphs.Personalize, "Appearance"),
        ("cloud", Glyphs.Cloud, "Cloud Accounts"),
        ("sync", Glyphs.Sync, "Sync"),
        ("storage", Glyphs.HardDrive, "Storage"),
        ("index", Glyphs.Search, "Index Status"),
        ("keyboard", Glyphs.Keyboard, "Keyboard Map"),
    ];

    private SettingsWindow(MainViewModel main)
    {
        _main = main;
        _services = main.Services;
        Title = L("FileFluss Settings");
        Width = 980;
        Height = 760;
        MinWidth = 860;
        MinHeight = 480;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        LayoutTheme.UseDefaultIn(this);

        _pages.BorderThickness = new Thickness(0);
        _pages.Background = Brushes.Transparent;
        _pages.Padding = new Thickness(0);
        _pages.SetResourceReference(ItemsControl.ItemContainerStyleProperty, "SettingsPageItem");
        System.Windows.Automation.AutomationProperties.SetName(_pages, L("FileFluss Settings"));
        _pages.SelectionChanged += (_, _) =>
        {
            if (_pages.SelectedItem is PageListItem { Key: string page } && page != _current)
            {
                ShowPage(page);
            }
        };
        ListPages();

        var sidebar = new Border { Width = 212, BorderThickness = new Thickness(0, 0, 1, 0), Padding = new Thickness(10, 16, 10, 10), Child = _pages };
        sidebar.SetResourceReference(Border.BackgroundProperty, "LayoutSidebarBrush");
        sidebar.SetResourceReference(Border.BorderBrushProperty, "LayoutLineBrush");

        System.Windows.Automation.AutomationProperties.SetHeadingLevel(_title, System.Windows.Automation.AutomationHeadingLevel.Level1);
        var header = new DockPanel { MinHeight = 28, Margin = new Thickness(0, 0, 0, 24) };
        DockPanel.SetDock(_accessory, Dock.Right);
        header.Children.Add(_accessory);
        header.Children.Add(_title);

        // Beyond this width, lines get too long to read and controls too far from their names.
        var column = new Grid { Margin = new Thickness(32, 18, 32, 8) };
        column.ColumnDefinitions.Add(new ColumnDefinition { MaxWidth = 760 });
        column.Children.Add(new StackPanel { Children = { header, _page } });
        _scroller = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
            Content = column,
        };

        var right = new DockPanel();
        DockPanel.SetDock(_footer, Dock.Bottom);
        right.Children.Add(_footer);
        right.Children.Add(_scroller);

        var root = new DockPanel();
        root.SetResourceReference(Panel.BackgroundProperty, "LayoutPanelBrush");
        root.SetResourceReference(TextElement.ForegroundProperty, "LayoutInkBrush");
        DockPanel.SetDock(sidebar, Dock.Left);
        root.Children.Add(sidebar);
        root.Children.Add(right);
        Content = root;

        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == Key.Escape && Keyboard.FocusedElement is not TextBox && _page.Content is not KeyboardMapPage { IsRecording: true })
            {
                Close();
            }
        };
        _services.Accounts.Accounts.CollectionChanged += OnAccountsChanged;
        _services.Accounts.AccountChanged += OnAccountChanged;
        _services.Mount.Changed += OnMountChanged;
        Localization.LanguageChanged += OnLanguageChanged;
        Closed += (_, _) =>
        {
            // These outlive the window: left subscribed, they would keep every closed Settings
            // window (and its pages) alive and rebuilding.
            _services.Accounts.Accounts.CollectionChanged -= OnAccountsChanged;
            _services.Accounts.AccountChanged -= OnAccountChanged;
            _services.Mount.Changed -= OnMountChanged;
            Localization.LanguageChanged -= OnLanguageChanged;
            _open = null;
        };
    }

    private void OnLanguageChanged(object? sender, EventArgs e)
    {
        if (IsLoaded)
        {
            Title = L("FileFluss Settings");
            ListPages();
            ShowPage(_current);
        }
    }

    private void ListPages()
    {
        var items = Pages.Select(p => new PageListItem(p.Key, p.Glyph, L(p.Label))).ToList();
        _pages.ItemsSource = items;
        _pages.SelectedItem = items.First(i => _current.Equals(i.Key));
    }

    private void OnAccountsChanged(object? sender, System.Collections.Specialized.NotifyCollectionChangedEventArgs e) => RefreshCloudPage();

    private void OnAccountChanged(object? sender, Guid id) => RefreshCloudPage();

    private void OnMountChanged(object? sender, EventArgs e) => RefreshCloudPage();

    /// <summary>Shows the accounts as they are now. A burst of changes costs one rebuild; a drive's may come from another thread.</summary>
    private void RefreshCloudPage()
    {
        if (_cloudPageIsStale)
        {
            return;
        }

        _cloudPageIsStale = true;
        Dispatcher.BeginInvoke(() =>
        {
            _cloudPageIsStale = false;
            if (_current == "cloud" && IsLoaded)
            {
                ShowPage("cloud");
            }
        });
    }

    public static void ShowPage(Window owner, MainViewModel main, string? page)
    {
        _open ??= new SettingsWindow(main) { Owner = owner };
        _open.Show();
        _open.Activate();
        _open.ShowPage(page ?? _open._current);
    }

    public void ShowPage(string key)
    {
        var isAnother = key != _current;
        _current = key;
        _pages.SelectedItem = _pages.Items.Cast<PageListItem>().First(i => key.Equals(i.Key));

        var page = key switch
        {
            "appearance" => new SettingsPage("Appearance", new AppearancePage(_services.Settings)),
            "cloud" => CloudPage(),
            "sync" => SyncPage(),
            "storage" => StoragePage(),
            "index" => new IndexStatusPage(_services).Page,
            "keyboard" => new KeyboardMapPage(_services).Page,
            _ => GeneralPage(),
        };
        _title.Text = L(page.Title);
        _accessory.Content = page.Accessory;
        _page.Content = page.Content;
        _footer.Content = page.Footer;

        // A page that is only rebuilt, after a change on it, stays where it is.
        if (isAnother)
        {
            _scroller.ScrollToTop();
        }
    }

    // MARK: - General

    private SettingsPage GeneralPage()
    {
        var s = _services.Settings;
        var languages = Enum.GetValues<AppLanguage>().Select(l => (l, Localization.DisplayName(l))).ToList();
        var language = Group(L("Language"),
        [
            Row(L("Language"), Choice(languages, s.Language, value =>
            {
                s.Language = value;
                Localization.Use(value);
            }), L("System Default follows the language selected in macOS.")),
        ]);

        var modes = new List<(PanelStartupMode, string)>
        {
            (PanelStartupMode.Home, L("Home folder")),
            (PanelStartupMode.LastSession, L("The folders from last time")),
            (PanelStartupMode.Specific, L("Specific folders")),
        };
        var opening = new List<FrameworkElement>
        {
            Row(L("Show in the panels"), Choice(modes, s.PanelStartupMode, value =>
            {
                s.PanelStartupMode = value;
                ShowPage("general");
            })),
        };
        if (s.PanelStartupMode == PanelStartupMode.Specific)
        {
            opening.Add(StartupFolderRow(L("Left panel"), s.SpecificLeft, v => s.SpecificLeft = v));
            opening.Add(StartupFolderRow(L("Right panel"), s.SpecificRight, v => s.SpecificRight = v));
        }

        return new SettingsPage("General", Column(
            language,
            Group(L("When FileFluss opens"), opening, null,
                L("A folder that no longer exists — a deleted folder, an unplugged drive, a disconnected cloud account — opens at your home folder instead.")),
            Group(L("Files and folders"),
            [
                Toggle(L("Show hidden files by default"), s.ShowHiddenFiles, v => s.ShowHiddenFiles = v),
                Toggle(L("Confirm before deleting"), s.ConfirmDelete, v => s.ConfirmDelete = v),
                Toggle(L("Check available space before copy or move"), s.CheckSpaceBeforeTransfer, v => s.CheckSpaceBeforeTransfer = v,
                    L("Warns before a transfer that would exceed the destination's storage quota or free disk space. Calculating sizes can add a noticeable delay, so this is off by default for faster file operations.")),
                Toggle(L("Copy direct download links when available"), s.ShareLinkPreferDirectDownload, v => s.ShareLinkPreferDirectDownload = v,
                    L("\"Copy Share Link\" then copies a link that downloads the file straight away, instead of the provider's preview page. Providers that offer no direct link always give their own page.")),
                Row(L("Open in Terminal uses"), TerminalChoice()),
            ]),
            Group(L("Updates and welcome"),
            [
                Toggle(L("Check for updates automatically"), s.AutomaticUpdateChecks, v => s.AutomaticUpdateChecks = v,
                    L("FileFluss checks daily and asks before installing.")),
                Row(L("Welcome screen"), Button(L("Show Welcome Screen Again"), () =>
                {
                    s.HasCompletedWelcome = false;
                    WelcomeRequested?.Invoke(this, EventArgs.Empty);
                })),
            ])));
    }

    /// <summary>Raised by "Show Welcome Screen Again".</summary>
    public static event EventHandler? WelcomeRequested;

    private ComboBox TerminalChoice()
    {
        var s = _services.Settings;
        var terminals = TerminalLauncher.InstalledTerminals().Select(t => (t.Id, t.Name)).ToList();
        if (!string.IsNullOrEmpty(s.Terminal) && terminals.All(t => t.Id != s.Terminal))
        {
            terminals.Add((s.Terminal, Path.GetFileNameWithoutExtension(s.Terminal)));
        }

        terminals.Add(("choose", L("Choose…")));
        var current = string.IsNullOrEmpty(s.Terminal) ? terminals.FirstOrDefault().Id ?? "choose" : s.Terminal;
        return Choice(terminals, current, value =>
        {
            if (value == "choose")
            {
                var dialog = new OpenFileDialog { Filter = L("Programs") + "|*.exe", InitialDirectory = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles) };
                if (dialog.ShowDialog(this) == true)
                {
                    s.Terminal = dialog.FileName;
                }

                ShowPage("general");
                return;
            }

            s.Terminal = value;
        });
    }

    private Border StartupFolderRow(string title, PanelLocation? folder, Action<PanelLocation?> set)
    {
        var buttons = new List<Button>();
        if (!string.IsNullOrEmpty(folder?.Path))
        {
            buttons.Add(Button(L("Reset"), () =>
            {
                set(null);
                ShowPage("general");
            }));
        }

        buttons.Add(Button(L("Choose…"), () =>
        {
            var dialog = new OpenFolderDialog();
            if (dialog.ShowDialog(this) == true)
            {
                set(PanelLocation.Local(dialog.FolderName));
                ShowPage("general");
            }
        }));
        return PathRow(title, string.IsNullOrEmpty(folder?.Path) ? L("Home folder") : folder.Path, buttons);
    }

    // MARK: - Cloud accounts

    private SettingsPage CloudPage()
    {
        var s = _services.Settings;
        var accounts = _services.Accounts.Accounts;
        return new SettingsPage("Cloud Accounts",
            Column(
                accounts.Count == 0
                    ? Empty(Glyphs.Cloud, L("No Cloud Accounts"), L("Add a cloud account to get started."))
                    : Card(accounts.Select(AccountRow)),
                Card(Toggle(L("Allow removing cloud accounts from sidebar context menu"), s.AllowSidebarRemoveAccount, v => s.AllowSidebarRemoveAccount = v))),
            Accessory: Button(L("Add Account…"), () => AccountDialog.Add(this, _services), ButtonLook.Prominent, Glyphs.Add));
    }

    /// <summary>One account: its state, the button used most for it, and the rest in a menu.</summary>
    private FrameworkElement AccountRow(CloudAccount account)
    {
        var signedIn = _services.Accounts.IsSignedIn(account);
        var mount = _services.Mount.MountFor(account.Id);

        // iCloud signs in through iCloud for Windows; nothing about it can be edited here.
        var isEditable = account.ProviderType != CloudProviderType.ICloud;

        var name = new TextBlock { Text = account.DisplayName, FontSize = 13, FontWeight = FontWeights.Medium, TextTrimming = TextTrimming.CharacterEllipsis };
        var status = Muted(account.IsOfflineMode ? L("Offline")
            : !signedIn ? L("Not connected")
            : mount is null ? L("Connected")
            : L("Connected, mounted in Finder"));
        status.TextTrimming = TextTrimming.CharacterEllipsis;
        status.Margin = new Thickness(0, 1, 0, 0);
        if (!signedIn && !account.IsOfflineMode)
        {
            status.SetResourceReference(TextBlock.ForegroundProperty, "LayoutWarningBrush");
        }

        void Edit() => AccountDialog.Edit(this, _services, account.Id);

        var buttons = new List<UIElement>();
        if (signedIn && mount is not null)
        {
            buttons.Add(IconButton(Glyphs.OpenFolder, L("Reveal “{0}” in Finder", account.DisplayName), () => _services.Mount.OpenInExplorer(account.Id)));
            var disconnect = Button(L("Unmount"), () => _services.Mount.UnmountAsync(account.Id).ReportFailure(L("Unmount"), this));
            disconnect.ToolTip = L("Eject this drive from Finder");
            buttons.Add(disconnect);
        }
        else if (signedIn)
        {
            Button map = null!;
            map = Button(L("Mount in Finder"), async () =>
            {
                map.IsEnabled = false;
                try
                {
                    await _main.MountAccountAsync(account, this);
                }
                finally
                {
                    map.IsEnabled = true;
                }
            });
            map.ToolTip = L("Open this account as a drive in Finder");
            buttons.Add(map);
        }
        else if (isEditable && !account.IsOfflineMode)
        {
            buttons.Add(Button(L("Edit…"), Edit));
        }

        buttons.Add(MoreButton(account.DisplayName, menu =>
        {
            if (isEditable)
            {
                menu.Items.Add(ContextMenus.Item(L("Edit…"), Glyphs.Settings, null, Edit));
            }

            menu.Items.Add(ContextMenus.Item(L("Rename…"), Glyphs.Rename, null, () =>
            {
                if (MessageDialog.Prompt(this, L("Rename Account"), string.Empty, account.DisplayName, L("Rename")) is { } newName)
                {
                    _services.Accounts.Rename(account.Id, newName);
                    ShowPage("cloud");
                }
            }));
            menu.Items.Add(new Separator());
            var remove = ContextMenus.Item(L("Remove"), Glyphs.Delete, null, () =>
            {
                if (MessageDialog.Confirm(this, L("Remove Account"), L("Remove \"{0}\" from FileFluss? Files in the account are not touched.", account.DisplayName), L("Remove"), destructive: true))
                {
                    _services.Accounts.RemoveAsync(account.Id).ReportFailure(L("Remove Account"), this);
                }
            });
            remove.SetResourceReference(ForegroundProperty, "DangerBrush");
            menu.Items.Add(remove);
        }));

        var row = new DockPanel();
        var end = Buttons(buttons);
        end.Margin = new Thickness(12, 0, 0, 0);
        DockPanel.SetDock(end, Dock.Right);
        row.Children.Add(end);
        row.Children.Add(new Border { Width = 26, Margin = new Thickness(0, 0, 12, 0), Child = IconCache.LogoTile(account.ProviderType, 26) });
        row.Children.Add(new StackPanel { VerticalAlignment = VerticalAlignment.Center, Children = { name, status } });
        return Row(row, minHeight: 54);
    }

    /// <summary>"…": a menu for what is needed less often. Filled when it opens.</summary>
    private static Button MoreButton(string name, Action<ContextMenu> fill)
    {
        Button button = null!;
        button = IconButton(Glyphs.More, name, () =>
        {
            var menu = MenuBelow(button);
            fill(menu);
            menu.IsOpen = true;
        });
        button.ToolTip = null;
        return button;
    }

    /// <summary>
    /// An empty menu under <paramref name="button"/> in the window's font. Left alone it takes the
    /// font of the button it opens from, and in an icon button's font every letter is an empty box.
    /// </summary>
    internal static ContextMenu MenuBelow(Button button)
    {
        var window = GetWindow(button);
        return new ContextMenu
        {
            PlacementTarget = button,
            Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom,
            FontFamily = window?.FontFamily ?? SystemFonts.MessageFontFamily,
            FontSize = window?.FontSize ?? SystemFonts.MessageFontSize,
        };
    }

    // MARK: - Sync

    /// <summary>The names every sync and Compare Folders leave out (macOS <c>SyncSettingsView</c>).</summary>
    private SettingsPage SyncPage()
    {
        var s = _services.Settings;
        var exclusions = s.CurrentSyncExclusions();
        var field = new TextBox { VerticalContentAlignment = VerticalAlignment.Center };
        System.Windows.Automation.AutomationProperties.SetName(field, L("Name or pattern, e.g. *.tmp"));
        var hint = Muted(L("Name or pattern, e.g. *.tmp"), 13);
        hint.IsHitTestVisible = false;
        hint.VerticalAlignment = VerticalAlignment.Center;
        hint.Margin = new Thickness(12, 0, 0, 0);

        IReadOnlyList<string> Added() => SyncExclusions.Normalized([.. s.CurrentSyncExclusions().Patterns, field.Text]);
        bool CanAdd() => Added().Count > s.CurrentSyncExclusions().Patterns.Count;
        void Change(IEnumerable<string> patterns)
        {
            s.SetSyncExclusionPatterns(patterns);
            _focusExclusionField = true;
            ShowPage("sync");
        }

        void Add()
        {
            if (CanAdd())
            {
                Change(Added());
            }
        }

        var add = Button(L("Add"), Add);
        add.Margin = new Thickness(10, 0, 0, 0);
        add.IsEnabled = false;
        field.TextChanged += (_, _) =>
        {
            hint.Visibility = field.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            add.IsEnabled = CanAdd();
        };
        field.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                Add();
                e.Handled = true;
            }
        };
        DockPanel.SetDock(add, Dock.Right);

        var rows = new List<FrameworkElement> { Row(new DockPanel { Children = { add, new Grid { Children = { field, hint } } } }) };
        if (exclusions.IsEmpty)
        {
            rows.Add(Row(Muted(L("No names are excluded."), 13), minHeight: 38));
        }

        foreach (var pattern in exclusions.Patterns)
        {
            var remove = IconButton(Glyphs.Close, L("Remove"), () => Change(s.CurrentSyncExclusions().Patterns.Where(p => p != pattern)));
            remove.Height = 22;
            remove.FontSize = 11;
            System.Windows.Automation.AutomationProperties.SetName(remove, L("Remove") + " " + pattern);
            DockPanel.SetDock(remove, Dock.Right);
            var name = new TextBlock { Text = pattern, FontSize = 12.5, FontFamily = new FontFamily("Cascadia Mono, Consolas"), TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
            rows.Add(Row(new DockPanel { Children = { remove, name } }, minHeight: 38));
        }

        var restore = Button(L("Restore Defaults"), () =>
        {
            s.SetSyncExclusionPatterns(SyncExclusions.DefaultPatterns);
            ShowPage("sync");
        });
        restore.IsEnabled = !exclusions.Patterns.SequenceEqual(SyncExclusions.DefaultPatterns);

        // After an add or a remove the page is rebuilt, and the field is where typing goes next.
        // Not on arriving at the page, which would pull focus out of the list of pages.
        if (_focusExclusionField)
        {
            _focusExclusionField = false;
            Dispatcher.BeginInvoke(() => field.Focus(), System.Windows.Threading.DispatcherPriority.Input);
        }

        return new SettingsPage("Sync", Column(Group(L("Excluded from Sync"), rows, restore,
            L("Files and folders with these names are left out of every sync and of Compare Folders, on both sides: they are neither copied nor deleted. * stands for any characters and ? for a single one. Capitalization doesn't matter."),
            L("To exclude a file or folder by its name, right-click it and choose Exclude from Sync."))));
    }

    // MARK: - Storage

    private SettingsPage StoragePage()
    {
        var s = _services.Settings;
        var size = Muted(L("Calculating…"), 13);
        size.VerticalAlignment = VerticalAlignment.Center;
        var meter = new MeterBar { Height = 6, Margin = new Thickness(0, 10, 0, 2) };
        meter.SetResourceReference(MeterBar.FillProperty, "LayoutProgressBrush");
        long? used = null;
        Button clear = null!;
        clear = Button(L("Clear Cache…"), async () =>
        {
            if (!MessageDialog.Confirm(this, L("Clear the cache?"),
                    L("This removes all cached cloud previews and downloaded files. Files will be re-downloaded on next preview."),
                    L("Clear Cache"), destructive: true))
            {
                return;
            }

            clear.IsEnabled = false;
            size.Text = L("Calculating…");
            try
            {
                await CacheManager.ClearAsync();
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                // Files in use stay; the size below shows what is left.
                TaskFailures.ShowFailure(e, L("Clear Cache"), this);
            }

            await RefreshSizeAsync();
        }, ButtonLook.Destructive);
        clear.IsEnabled = false;

        void ShowSize()
        {
            if (used is { } bytes)
            {
                var limit = s.CacheMaxSizeMB * 1024L * 1024L;
                size.Text = L("{0} of {1}", ByteFormatter.Format(bytes), ByteFormatter.Format(limit));
                meter.Fraction = (double)bytes / limit;
            }
        }

        async Task RefreshSizeAsync()
        {
            try
            {
                used = await CacheManager.SizeAsync();
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                // Never leave "Calculating…" and a disabled button behind.
                SupportLogger.Shared.Log($"Measuring the cache failed: {e.Message}", "Settings", LogLevel.Notice);
                size.Text = string.Empty;
                clear.IsEnabled = true;
                return;
            }

            ShowSize();

            // Nothing to clear, nothing to confirm (macOS disables the button at zero).
            clear.IsEnabled = used > 0;
        }

        var end = Buttons(size, clear);
        clear.Margin = new Thickness(12, 0, 0, 0);
        DockPanel.SetDock(end, Dock.Right);
        var usage = new StackPanel
        {
            Children =
            {
                new DockPanel { Children = { end, new TextBlock { Text = L("Current cache size"), FontSize = 13, VerticalAlignment = VerticalAlignment.Center } } },
                meter,
            },
        };

        var days = new List<(int, string)> { (1, L("1 day")), (3, L("3 days")), (7, L("1 week")), (14, L("2 weeks")), (30, L("1 month")), (90, L("3 months")) };
        if (days.All(d => d.Item1 != s.CacheAutoDeleteDays))
        {
            days.Add((s.CacheAutoDeleteDays, L("{0} days", s.CacheAutoDeleteDays)));
        }

        var deleteAfter = Choice(days, s.CacheAutoDeleteDays, v => s.CacheAutoDeleteDays = v, 160);
        deleteAfter.IsEnabled = s.CacheAutoManage;

        async Task EnforceAsync(int mb)
        {
            try
            {
                await CacheManager.EnforceMaxSizeAsync(mb);
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                SupportLogger.Shared.Log($"Trimming the cache failed: {e.Message}", "Settings", LogLevel.Notice);
            }

            await RefreshSizeAsync();
        }

        _ = RefreshSizeAsync();
        var cache = Group(L("Cache Usage"),
        [
            Row(usage),
            Toggle(L("Automatically manage cache"), s.CacheAutoManage, v =>
            {
                s.CacheAutoManage = v;
                deleteAfter.IsEnabled = v;
            }, L("On launch, FileFluss removes cached previews older than the selected age and trims the cache to the size limit below.")),
            Row(L("Delete files older than"), deleteAfter),
            SizeRow(L("Cache Size Limit"), L("MB"), s.CacheMaxSizeMB, CacheManager.MinSizeMB, CacheManager.MaxSizeMB, mb =>
            {
                // Trims to the new limit straight away rather than at the next launch.
                s.CacheMaxSizeMB = mb;
                ShowSize();
                _ = EnforceAsync(mb);
            }),
        ], null, L("When the cache exceeds this size, the oldest files are removed first. Applied on launch and when this value changes."));

        var locationButtons = new List<Button>();
        if (!string.IsNullOrEmpty(s.CustomCacheFolder))
        {
            locationButtons.Add(Button(L("Reset to Default"), () =>
            {
                s.CustomCacheFolder = null;
                ShowPage("storage");
            }));
        }

        locationButtons.Add(Button(L("Choose…"), () =>
        {
            var dialog = new OpenFolderDialog();
            if (dialog.ShowDialog(this) == true)
            {
                s.CustomCacheFolder = dialog.FolderName;
                ShowPage("storage");
            }
        }));
        var open = Button(L("Open"), () =>
        {
            try
            {
                var folder = StagingLocation.Base();
                Directory.CreateDirectory(folder);
                Process.Start(new ProcessStartInfo(folder) { UseShellExecute = true })?.Dispose();
            }
            catch (Exception e) when (e is System.ComponentModel.Win32Exception or IOException or UnauthorizedAccessException or InvalidOperationException)
            {
                MessageDialog.Error(this, L("Open Cache Folder"), e.Message);
            }
        });
        open.ToolTip = L("Open Cache Folder");
        System.Windows.Automation.AutomationProperties.SetName(open, L("Open Cache Folder"));
        locationButtons.Add(open);
        var location = Group(L("Cache Location"),
            [PathRow(L("Location"), string.IsNullOrEmpty(s.CustomCacheFolder) ? L("Default (system folder)") : s.CustomCacheFolder, locationButtons)],
            null,
            L("Where downloads are staged and previews are cached. Choose a folder on an external drive to copy large files from a cloud account without filling your internal disk. If the folder is unavailable, the system folder is used."));

        return new SettingsPage("Storage", Column(cache, location, ReadCacheGroup()));
    }

    /// <summary>What accounts mapped as network drives keep locally (macOS "Finder-Mount Read Cache").</summary>
    private StackPanel ReadCacheGroup()
    {
        var s = _services.Settings;
        var used = Muted("…", 13);
        MeasureAsync().Forget("Settings");
        return Group(L("Finder-Mount Read Cache"),
        [
            Row(L("Currently used"), used),
            SizeRow(L("Limit per account"), L("MB"), s.MountReadCacheMaxMB, 100, Math.Max(5000, s.MountReadCacheMaxMB), mb => s.MountReadCacheMaxMB = mb),
        ], null, L("Each cloud account you mount in Finder keeps recently-downloaded files locally up to this size, so re-opening the same file is instant. New value applies to the next mount."));

        async Task MeasureAsync()
        {
            var bytes = await Task.Run(() =>
            {
                var folder = new DirectoryInfo(MountService.ReadCacheBase);
                return folder.Exists
                    ? folder.EnumerateFiles("*", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true }).Sum(f => f.Length)
                    : 0;
            });
            used.Text = ByteFormatter.Format(bytes);
        }
    }
}
