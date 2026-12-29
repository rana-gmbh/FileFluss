// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using FileFluss.App.Services;
using FileFluss.App.Views;
using FileFluss.Core.Commands;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;
using static FileFluss.Core.Localization;

namespace FileFluss.App;

/// <summary>
/// The window's three layouts (macOS <c>ContentView</c> and <c>FileToolbar</c>): Traditional has a
/// sidebar per panel; Bridge has one for both and the actions between the panels; Command has
/// none, but the sources above each panel and transfers and actions below.
/// </summary>
public partial class MainWindow
{
    private const double SearchAtEndWidth = 150;

    private MainWindowLayout WindowLayout => _services.Settings.MainWindowLayout;

    /// <summary>The layout switcher stands where the Traditional layout has the folder's title and Bridge the app's icon.</summary>
    private bool ShowsTitle => WindowLayout == MainWindowLayout.Traditional && !_services.Settings.ShowLayoutSwitcher;

    /// <summary>Shows the window in the chosen layout. Folders, selections and transfers stay as they are.</summary>
    private void ApplyLayout()
    {
        var layout = WindowLayout;
        LayoutTheme.Use(layout, this);
        LeftPanel.ApplyLayout(layout);
        RightPanel.ApplyLayout(layout);
        LeftCard.ApplyLayout(layout);
        RightCard.ApplyLayout(layout);
        LeftSidebar.ServesBothPanels = layout == MainWindowLayout.Bridge;
        Commands.Visibility = ActivityDock.Visibility = layout == MainWindowLayout.Command ? Visibility.Visible : Visibility.Collapsed;

        // Bridge has no lines between its parts; the cards stand on the window's colour.
        Toolbar.BorderThickness = layout == MainWindowLayout.Bridge ? default : new Thickness(0, 0, 0, 1);
        ApplyPaneMode();
        ApplyActivePanel();
    }

    /// <summary>One panel or two, and which parts of the layout go with them.</summary>
    private void ApplyPaneMode()
    {
        var single = _vm.SinglePaneMode;
        var layout = WindowLayout;
        var bridge = layout == MainWindowLayout.Bridge;
        var showLeft = !single || _vm.ActiveSide == PanelSide.Left;
        var showRight = !single || _vm.ActiveSide == PanelSide.Right;
        var leftSidebar = bridge || (layout == MainWindowLayout.Traditional && showLeft);
        var rightSidebar = layout == MainWindowLayout.Traditional && showRight;

        // Bridge's one sidebar is on the left. The splitter beside it sizes the columns next to
        // it, so a right panel that is alone stands there.
        var rightPanelInFirstColumn = bridge && single;
        Grid.SetColumn(RightCard, rightPanelInFirstColumn ? 2 : 4);

        ShowColumn(LeftSidebarColumn, leftSidebar, new GridLength(_services.Settings.LeftSidebarWidth), 44);
        ShowColumn(LeftPanelColumn, showLeft || rightPanelInFirstColumn, new GridLength(1, GridUnitType.Star), 200);
        ShowColumn(RightPanelColumn, showRight && !rightPanelInFirstColumn, new GridLength(1, GridUnitType.Star), 200);
        ShowColumn(RightSidebarColumn, rightSidebar, new GridLength(_services.Settings.RightSidebarWidth), 44);

        LeftSidebar.Visibility = LeftSplitter.Visibility = Shown(leftSidebar);
        LeftLine.Visibility = Shown(leftSidebar && !bridge);
        LeftCard.Visibility = Shown(showLeft);
        MiddleLine.Visibility = Shown(!single && !bridge);
        Bridge.Visibility = Shown(!single && bridge);
        MiddleSplitter.Visibility = Shown(!single);
        MiddleSplitter.HorizontalAlignment = bridge ? HorizontalAlignment.Left : HorizontalAlignment.Center;
        RightCard.Visibility = Shown(showRight);
        RightSidebar.Visibility = RightSplitter.Visibility = RightLine.Visibility = Shown(rightSidebar);

        LeftCard.Margin = bridge ? new Thickness(0, 8, single ? 10 : 0, 8) : default;
        RightCard.Margin = bridge ? new Thickness(0, 8, 10, 8) : default;
        PanesButton.IsChecked = single;
        ArrangeToolbar();
        UpdateToolbar();

        static Visibility Shown(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;

        static void ShowColumn(ColumnDefinition column, bool shown, GridLength width, double minWidth)
        {
            column.Width = shown ? width : new GridLength(0);
            column.MinWidth = shown ? minWidth : 0;
        }
    }

    private void ApplyActivePanel()
    {
        var single = _vm.SinglePaneMode;
        var left = _vm.ActiveSide == PanelSide.Left;
        LeftPanel.SetActive(left, single);
        RightPanel.SetActive(!left, single);
        LeftCard.SetActive(left, single);
        RightCard.SetActive(!left, single);

        // Bridge's sidebar goes with the active panel.
        var bridge = WindowLayout == MainWindowLayout.Bridge;
        var sidebar = bridge ? _vm.Sidebar(_vm.ActiveSide) : _vm.LeftSidebar;
        if (!ReferenceEquals(LeftSidebar.DataContext, sidebar))
        {
            LeftSidebar.DataContext = sidebar;
        }

        LeftSidebar.IsPanelActive = bridge || left;
        RightSidebar.IsPanelActive = !left;
        UpdateToolbar();
    }

    // MARK: - Toolbar

    /// <summary>What the layout has in its toolbar, in its order.</summary>
    private void ArrangeToolbar()
    {
        var single = _vm.SinglePaneMode;
        var layout = WindowLayout;
        FrameworkElement[] tools = layout switch
        {
            // With one pane, Bridge has no middle column to hold the switch.
            MainWindowLayout.Bridge => single
                ? [DropSwitch, TransfersButton, CloudButton, HiddenButton, RefreshButton, PanesButton]
                : [TransfersButton, CloudButton, HiddenButton, RefreshButton, PanesButton],

            // Command has the transfers below the panels.
            MainWindowLayout.Command => [DropSwitch, PanesButton, HiddenButton, RefreshButton, CloudButton],
            _ => single
                ? [DropSwitch, PanesButton, HiddenButton, RefreshButton, CloudButton, TransfersButton, SearchButton]
                : [SyncButton, CompareButton, DropSwitch, PanesButton, HiddenButton, RefreshButton, CloudButton, TransfersButton, SearchButton],
        };
        if (!ToolGroup.Children.Cast<FrameworkElement>().SequenceEqual(tools))
        {
            // Out of the toolbar first, wherever the button stands now.
            ToolbarRow.Children.Remove(SearchButton);
            ToolGroup.Children.Clear();
            foreach (var tool in tools)
            {
                ToolGroup.Children.Add(tool);
            }

            if (!tools.Contains(SearchButton))
            {
                ToolbarRow.Children.Add(SearchButton);
            }
        }

        var traditional = layout == MainWindowLayout.Traditional;
        var switcher = _services.Settings.ShowLayoutSwitcher;
        Switcher.Visibility = switcher ? Visibility.Visible : Visibility.Collapsed;
        var icon = layout == MainWindowLayout.Bridge && !switcher;
        AppIcon.Visibility = icon ? Visibility.Visible : Visibility.Collapsed;
        if (icon)
        {
            ShowAppIcon();
        }

        SearchButton.Margin = traditional ? new Thickness(6, 0, 0, 0) : new Thickness(12, 0, 12, 0);
        SearchButton.HorizontalAlignment = HorizontalAlignment.Stretch;
        LabelToolbar();
    }

    private void ShowAppIcon()
    {
        if (AppIcon.Source is not null)
        {
            return;
        }

        try
        {
            AppIcon.Source = new BitmapImage(new Uri(Path.Combine(AppContext.BaseDirectory, "Assets", "FileFluss.png")));
        }
        catch (Exception e) when (e is IOException or NotSupportedException or System.Runtime.InteropServices.COMException)
        {
            // Only decoration.
            AppIcon.Visibility = Visibility.Collapsed;
        }
    }

    /// <summary>The texts that aren't plain bindings: they depend on the layout or the keyboard map.</summary>
    private void LabelToolbar()
    {
        SearchText.Text = WindowLayout == MainWindowLayout.Traditional ? L("Search") : L("Search all sources");
        SearchShortcut.Text = _services.Keyboard.BindingFor(KeyboardCommand.OpenSearch)?.DisplayString ?? string.Empty;
        FitToolbar();
    }

    /// <summary>
    /// Takes texts away, the least needed first, until the toolbar fits the window: the caption of
    /// "On drop", then Sync and Compare, then the search field's, and last the folder's title. The
    /// layout switcher is wider than what it replaces and always stays; for it, buttons go too
    /// that have a menu command: Settings, Refresh and Single Pane.
    /// </summary>
    private void FitToolbar()
    {
        var traditional = WindowLayout == MainWindowLayout.Traditional;
        var room = Toolbar.ActualWidth - Toolbar.Padding.Left - Toolbar.Padding.Right;
        if (room <= 0)
        {
            return;
        }

        var unlimited = new Size(double.PositiveInfinity, double.PositiveInfinity);
        NavigationGroup.Measure(unlimited);
        PanelTitle.Visibility = ShowsTitle ? Visibility.Visible : Visibility.Collapsed;
        PanelTitle.Measure(unlimited);
        var titleWidth = ShowsTitle ? Math.Min(PanelTitle.DesiredSize.Width, 160) : 0;
        UIElement[] spare = [CloudButton, RefreshButton, PanesButton];
        var lastLevel = _services.Settings.ShowLayoutSwitcher ? 4 + spare.Length : 4;
        for (var level = 0; level <= lastLevel; level++)
        {
            DropSwitch.ShowsLabel = level < 1;
            SyncText.Visibility = CompareText.Visibility = level < 2 ? Visibility.Visible : Visibility.Collapsed;
            var searchIconOnly = level >= 3;
            SearchText.Visibility = SearchShortcut.Visibility = searchIconOnly ? Visibility.Collapsed : Visibility.Visible;
            SearchButton.Width = searchIconOnly ? 34 : traditional ? SearchAtEndWidth : double.NaN;
            SearchButton.MaxWidth = traditional || searchIconOnly ? double.PositiveInfinity
                : WindowLayout == MainWindowLayout.Bridge && !_vm.SinglePaneMode ? 420 : 300;
            PanelTitle.Visibility = ShowsTitle && level < 4 ? Visibility.Visible : Visibility.Collapsed;
            for (var i = 0; i < spare.Length; i++)
            {
                spare[i].Visibility = level <= 4 + i ? Visibility.Visible : Visibility.Collapsed;
            }

            var middle = traditional ? (level < 4 ? titleWidth : 0) : searchIconOnly ? 58 : 200;
            Remeasure(DropSwitch, SyncText, CompareText, SearchText, TransfersText);
            if (NavigationGroup.DesiredSize.Width + middle + ToolGroup.DesiredSize.Width <= room)
            {
                break;
            }
        }

        ToolbarRow.InvalidateMeasure();

        // A text that comes or goes makes only its own parent measure again, until the next layout
        // pass; for a width right now, everything up to the group has to.
        void Remeasure(params UIElement[] changed)
        {
            foreach (var element in changed)
            {
                for (DependencyObject? parent = element; parent is UIElement visual && visual != ToolGroup; parent = VisualTreeHelper.GetParent(parent))
                {
                    visual.InvalidateMeasure();
                }
            }

            ToolGroup.InvalidateMeasure();
            ToolGroup.Measure(unlimited);
        }
    }

    private void UpdateTransfersButton()
    {
        var transfers = _services.Transfers;
        var fraction = transfers.RunningFraction;
        TransfersButton.ToolTip = transfers.ToolbarText;

        // A sliver even at zero, so a transfer that has only just started looks like it has.
        TransfersRing.Fraction = fraction is { } running ? Math.Max(0.03, running) : null;
        TransfersIcon.FontSize = fraction is null ? 14 : 10;

        // Bridge has room for the name; elsewhere the percentage stands there while something runs.
        var text = WindowLayout == MainWindowLayout.Bridge ? L("Transfers")
            : fraction is { } shown ? $"{(int)Math.Round(shown * 100)}%"
            : string.Empty;
        TransfersText.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (TransfersText.Text == text)
        {
            return;
        }

        // Only a text of another length can need other room: figures all have the same width.
        var refit = TransfersText.Text.Length != text.Length;
        TransfersText.Text = text;
        if (refit)
        {
            FitToolbar();
        }
    }

    // MARK: - Transfers drop-down

    /// <summary>How long after the list closed a click on its button counts as the click that closed it.</summary>
    private static readonly TimeSpan TransfersReopenGuard = TimeSpan.FromMilliseconds(300);

    private Popup? _transfersPopup;
    private DateTime _transfersClosedAt;

    private void OnTransfers(object sender, RoutedEventArgs e)
    {
        var open = TransfersButton.IsChecked == true;
        if (_transfersPopup is null && !open)
        {
            return;
        }

        // The list closes as the mouse goes down outside of it, on its own button too; the click
        // that follows must not open it again.
        if (open && DateTime.UtcNow - _transfersClosedAt < TransfersReopenGuard)
        {
            TransfersButton.IsChecked = false;
            return;
        }

        if (_transfersPopup is null)
        {
            _transfersPopup = TransfersPopup.Create(_services.Transfers, TransfersButton);
            _transfersPopup.Closed += (_, _) => _transfersClosedAt = DateTime.UtcNow;

            // In the window's tree, so the list has the layout's colours.
            ToolbarRow.Children.Add(_transfersPopup);
        }

        if (_transfersPopup.IsOpen != open)
        {
            _transfersPopup.IsOpen = open;
        }
    }
}
