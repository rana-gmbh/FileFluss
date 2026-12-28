// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Threading;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Accounts;
using FileFluss.Core.Models;
using FileFluss.Native;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// The sources above a panel of the Command layout (macOS <c>SourceStrip</c>): favourites, drives
/// and vaults drop down, the cloud accounts stand side by side.
/// </summary>
public sealed class SourceStrip : Border
{
    /// <summary>As wide as an account's logo with its padding; the tile style in SidebarView.xaml goes with it.</summary>
    private const double TileWidth = 31;

    /// <summary>Below this the drop-downs' titles make way for the accounts.</summary>
    private const double CompactWidth = 520;

    private readonly MainViewModel _main;
    private readonly SidebarViewModel _sources;
    private readonly SidebarView _tiles = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly Grid _tileArea = new() { ClipToBounds = true };
    private readonly SourceDropDown _favorites;
    private readonly SourceDropDown _drives;
    private readonly SourceDropDown _allAccounts;
    private readonly SourceDropDown _vaults;
    private readonly Border _vaultsLine = Line();
    private bool _isActive;
    private bool _queued;

    public SourceStrip(MainViewModel main, PanelSide side)
    {
        _main = main;
        _sources = main.Sidebar(side);
        Height = 40;
        Padding = new Thickness(8, 0, 8, 0);
        BorderThickness = new Thickness(0, 0, 0, 1);
        SetResourceReference(BackgroundProperty, "LayoutToolbarBrush");
        SetResourceReference(BorderBrushProperty, "LayoutLineBrush");

        _favorites = new SourceDropDown(main, _sources, "favorites", "Favorites", Glyphs.Star);
        _drives = new SourceDropDown(main, _sources, "drives", "Drives", Glyphs.HardDrive);
        _allAccounts = new SourceDropDown(main, _sources, "cloud", "All cloud accounts", Glyphs.More) { IsIconOnly = true, Width = TileWidth };
        _vaults = new SourceDropDown(main, _sources, "vaults", "Vaults", Glyphs.Lock);

        _tiles.DataContext = _sources;
        _tiles.Attach(main, SidebarMode.Tiles);
        var add = new Button { Content = Glyphs.Add, Width = TileWidth };
        add.SetResourceReference(StyleProperty, "LayoutIconButton");
        add.SetLocalized(ToolTipProperty, "Add Cloud Account…");
        add.SetLocalized(AutomationProperties.NameProperty, "Add Cloud Account…");
        add.Click += (_, _) => AccountDialog.Add(Window.GetWindow(this), main.Services);
        _tileArea.Children.Add(new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Children = { _tiles, _allAccounts, add },
        });

        var row = new Grid();
        Add(_favorites, GridLength.Auto);
        Add(_drives, GridLength.Auto);
        Add(Line(), GridLength.Auto);
        Add(_tileArea, new GridLength(1, GridUnitType.Star));
        Add(_vaultsLine, GridLength.Auto);
        Add(_vaults, GridLength.Auto);
        Child = row;

        _sources.Accounts.CollectionChanged += (_, _) => Queue();
        _sources.Drives.CollectionChanged += (_, _) => Queue();
        _sources.Vaults.CollectionChanged += (_, _) => Queue();
        _sources.SelectionUpdated += (_, _) => Queue();
        Localization.LanguageChanged += (_, _) => Queue();
        IsVisibleChanged += (_, _) => Queue();
        SizeChanged += (_, _) => Queue();
        _tileArea.SizeChanged += (_, _) => Queue();

        void Add(UIElement element, GridLength width)
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
            Grid.SetColumn(element, row.ColumnDefinitions.Count - 1);
            row.Children.Add(element);
        }
    }

    /// <summary>Whether the strip's panel is the active one: what it shows stands out more then.</summary>
    public bool IsActive
    {
        get => _isActive;
        set
        {
            _isActive = value;
            _tiles.IsPanelActive = value;
            foreach (var dropDown in new[] { _favorites, _drives, _allAccounts, _vaults })
            {
                dropDown.IsPanelActive = value;
            }
        }
    }

    private static Border Line()
    {
        var line = new Border { Width = 1, Height = 18, Margin = new Thickness(7, 0, 7, 0) };
        line.SetResourceReference(BackgroundProperty, "LayoutLineBrush");
        return line;
    }

    /// <summary>Accounts, vaults and selection change in bursts; the strip follows once, before the next frame.</summary>
    private void Queue()
    {
        if (_queued || !IsVisible)
        {
            return;
        }

        _queued = true;
        Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
        {
            _queued = false;
            Update();
        });
    }

    private void Update()
    {
        var compact = ActualWidth < CompactWidth;
        _favorites.IsIconOnly = _drives.IsIconOnly = _vaults.IsIconOnly = compact;
        _drives.Visibility = _sources.Drives.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        _vaults.Visibility = _vaultsLine.Visibility = _sources.ShowVaults ? Visibility.Visible : Visibility.Collapsed;

        // Whether the panel shows something chosen from the list. An account has its tile for that.
        _favorites.IsCurrent = _sources.Favorites.Any(e => e is { IsSelected: true, Location: { IsCloud: false } });
        _drives.IsCurrent = _sources.Drives.Any(e => e.IsSelected);

        var accounts = _sources.Accounts.Where(e => e.Account is not null).ToList();
        var selected = accounts.Find(e => e.IsPanelAccount);
        var shown = AccountTileFit.Shown(
            accounts.ConvertAll(e => e.Account!.Id), selected?.Account!.Id, selected is null ? 0 : NameWidth(selected.Title), TileWidth, _tileArea.ActualWidth);
        foreach (var entry in accounts)
        {
            entry.IsTileVisible = shown.Contains(entry.Account!.Id);
        }

        _allAccounts.Visibility = shown.Count < accounts.Count ? Visibility.Visible : Visibility.Collapsed;
    }

    /// <summary>What the name beside the selected account's logo takes, with the space around it.</summary>
    private double NameWidth(string name)
    {
        var typeface = new Typeface(TextElementFont(), FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal);
        var text = new FormattedText(name, CultureInfo.CurrentUICulture, FlowDirection.LeftToRight, typeface, System.Windows.Documents.TextElement.GetFontSize(this),
            Brushes.Black, VisualTreeHelper.GetDpi(this).PixelsPerDip);
        return Math.Min(140, Math.Ceiling(text.Width)) + 14;
    }

    private FontFamily TextElementFont() => System.Windows.Documents.TextElement.GetFontFamily(this);
}

/// <summary>
/// A button of the strip with a list under it. A drag resting on the button opens the list, so
/// files can be dropped on one of its rows; it closes when the drag is over.
/// </summary>
internal sealed class SourceDropDown : Grid
{
    /// <summary>How long after the list closed a click on the button counts as the click that closed it.</summary>
    private static readonly TimeSpan ReopenGuard = TimeSpan.FromMilliseconds(300);

    private readonly MainViewModel _main;
    private readonly SidebarViewModel _sources;
    private readonly string _section;
    private readonly Button _button = new();
    private readonly TextBlock _title = new() { FontSize = 13, Margin = new Thickness(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _chevron;
    private readonly DispatcherTimer _spring = new() { Interval = TimeSpan.FromMilliseconds(900) };
    private DispatcherTimer? _dragWatch;
    private Popup? _popup;
    private SidebarView? _list;
    private DateTime _closedAt;
    private bool _isIconOnly;
    private bool _isCurrent;
    private bool _isPanelActive;

    public SourceDropDown(MainViewModel main, SidebarViewModel sources, string section, string title, string glyph)
    {
        _main = main;
        _sources = sources;
        _section = section;
        VerticalAlignment = VerticalAlignment.Center;
        _title.SetLocalized(TextBlock.TextProperty, title);
        _chevron = Icon(Glyphs.ChevronDown, 8);
        _chevron.Margin = new Thickness(6, 1, 0, 0);
        _chevron.Opacity = 0.7;
        _button.Content = new StackPanel { Orientation = Orientation.Horizontal, Children = { Icon(glyph, 14), _title, _chevron } };
        _button.SetResourceReference(StyleProperty, "LayoutPlainButton");
        _button.SetLocalized(ToolTipProperty, title);
        _button.SetLocalized(AutomationProperties.NameProperty, title);
        _button.Click += (_, _) =>
        {
            if (DateTime.UtcNow - _closedAt >= ReopenGuard)
            {
                Open(staysOpen: false);
            }
        };
        _button.AllowDrop = true;
        _button.DragEnter += OnDragOver;
        _button.DragOver += OnDragOver;
        _button.DragLeave += (_, _) => _spring.Stop();
        _spring.Tick += (_, _) =>
        {
            _spring.Stop();
            Open(staysOpen: true);
            WatchDrag();
        };
        Children.Add(_button);
    }

    /// <summary>Without title and, for the button that only says "more", without the arrow.</summary>
    public bool IsIconOnly
    {
        get => _isIconOnly;
        set
        {
            _isIconOnly = value;
            _title.Visibility = value ? Visibility.Collapsed : Visibility.Visible;
            _chevron.Visibility = value && _section == "cloud" ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    /// <summary>The panel shows something chosen from this list.</summary>
    public bool IsCurrent
    {
        get => _isCurrent;
        set
        {
            _isCurrent = value;
            ShowCurrent();
        }
    }

    public bool IsPanelActive
    {
        get => _isPanelActive;
        set
        {
            _isPanelActive = value;
            if (_list is not null)
            {
                _list.IsPanelActive = value;
            }

            ShowCurrent();
        }
    }

    private void ShowCurrent()
    {
        if (_isCurrent)
        {
            _button.SetResourceReference(Control.BackgroundProperty, _isPanelActive ? "LayoutSidebarSelectionBrush" : "LayoutSidebarInactiveSelectionBrush");
        }
        else
        {
            _button.ClearValue(Control.BackgroundProperty);
        }
    }

    private static TextBlock Icon(string glyph, double size)
    {
        var icon = new TextBlock { Text = glyph, FontSize = size, VerticalAlignment = VerticalAlignment.Center };
        icon.SetResourceReference(TextBlock.FontFamilyProperty, "IconFont");
        return icon;
    }

    private void OnDragOver(object sender, DragEventArgs e)
    {
        // Nothing can be dropped on the button itself.
        e.Effects = DragDropEffects.None;
        e.Handled = true;
        if (!_spring.IsEnabled && _popup is not { IsOpen: true })
        {
            _spring.Start();
        }
    }

    private void Open(bool staysOpen)
    {
        var popup = _popup ??= CreatePopup();
        popup.StaysOpen = staysOpen;
        popup.IsOpen = true;
    }

    /// <summary>Made when first opened. It is part of the window's tree, which has the layout's colours and owns the dialogs its rows open.</summary>
    private Popup CreatePopup()
    {
        _list = new SidebarView { DataContext = _sources, IsPanelActive = _isPanelActive };
        _list.Attach(_main, SidebarMode.Section, _section);
        var card = new Border { Width = 240, MaxHeight = 460, Child = _list };
        card.SetResourceReference(StyleProperty, "PopupCard");
        var popup = new Popup
        {
            PlacementTarget = _button,
            Placement = PlacementMode.Bottom,

            // The card's shadow needs room around it, which must not push the list off the button.
            HorizontalOffset = -card.Margin.Left,
            AllowsTransparency = true,
            Child = card,
        };
        popup.Closed += (_, _) =>
        {
            _closedAt = DateTime.UtcNow;
            _dragWatch?.Stop();
        };
        _list.Chosen += (_, _) => popup.IsOpen = false;
        _list.RowDragChanged += (_, dragging) => popup.StaysOpen = dragging;
        Children.Add(popup);
        return popup;
    }

    /// <summary>Nothing says that a drag from another app has ended elsewhere, so the mouse buttons are asked.</summary>
    private void WatchDrag()
    {
        if (_dragWatch is null)
        {
            _dragWatch = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(200) };
            _dragWatch.Tick += (_, _) =>
            {
                if (!MouseButtons.AnyDown)
                {
                    _dragWatch.Stop();
                    _popup!.IsOpen = false;
                }
            };
        }

        _dragWatch.Start();
    }
}
