// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Commands;
using FileFluss.Core.Models;
using FileFluss.Core.Providers;
using FileFluss.Native;
using static FileFluss.Core.Localization;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views;

/// <summary>
/// What is being dragged out of a panel, for drops inside FileFluss. Local items travel with a
/// FileDrop for Explorer; cloud items with virtual files (<see cref="CloudFileExport"/>).
/// </summary>
public sealed record DragPayload(PanelViewModel? SourcePanel, FileProvider Provider, PanelLocation SourceFolder, IReadOnlyList<CloudFileItem> Items)
{
    public const string Format = "FileFluss.DragPayload";

    /// <summary>
    /// The payload of the cloud drag FileFluss is running right now. A cloud drag hands OLE a
    /// shell data object rather than a WPF one, so drop targets in this window find the payload
    /// here instead of in the drag data; OLE drags are modal, so there is at most one.
    /// </summary>
    public static DragPayload? Outgoing { get; set; }

    /// <summary>The FileFluss items in <paramref name="data"/>, if the drag came from a panel.</summary>
    public static DragPayload? From(IDataObject data)
        => Outgoing ?? (data.GetDataPresent(Format) ? data.GetData(Format) as DragPayload : null);
}

public partial class PanelView : UserControl
{
    private readonly DispatcherTimer _springTimer;
    private Point _dragStart;
    private FileRowViewModel? _dragCandidate;
    private FileRowViewModel? _springRow;
    private FileRowViewModel? _hoverRow;
    private bool _committingRename;

    public static readonly DependencyProperty LayoutProperty = DependencyProperty.Register(
        nameof(Layout), typeof(MainWindowLayout), typeof(PanelView), new PropertyMetadata(MainWindowLayout.Traditional));

    public PanelView()
    {
        InitializeComponent();
        ViewSwitch.Chosen += (_, _) => SwitchViewMode(ViewSwitch.Selected == 1 ? FileListViewMode.Gallery : FileListViewMode.List);
        LabelViewSwitch();
        Localization.LanguageChanged += (_, _) => LabelViewSwitch();
        LayoutTheme.Changed += (_, _) =>
        {
            ShowSourceIcon();
            Vm?.OnFolderColorChanged();
        };
        _springTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(900) };
        _springTimer.Tick += OnSpringTimer;
        DataContextChanged += OnDataContextChanged;
        Localization.LanguageChanged += (_, _) => UpdateHeaders();
        Loaded += (_, _) => UpdateHeaders();
        List.SizeChanged += (_, _) => FitNameColumn();
        List.PreviewKeyDown += OnMarkingKeyDown;
        Gallery.PreviewKeyDown += OnMarkingKeyDown;
        InitializeColumns();
    }

    public MainViewModel Main { get; set; } = null!;

    private PanelViewModel? Vm => DataContext as PanelViewModel;

    /// <summary>
    /// Whichever of the list and the gallery is on screen. ListView is a ListBox, so selection,
    /// focus, hit testing, scrolling and drag and drop work the same on both; only the column
    /// code (PanelView.Columns.cs) addresses the list's GridView directly.
    /// </summary>
    private ListBox Shown => Vm?.IsGallery == true ? Gallery : List;

    private void OnDataContextChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (e.OldValue is PanelViewModel old)
        {
            old.Loaded -= OnVmLoaded;
            old.PropertyChanged -= OnVmPropertyChanged;
        }

        if (e.NewValue is PanelViewModel vm)
        {
            vm.Loaded += OnVmLoaded;
            vm.PropertyChanged += OnVmPropertyChanged;
        }

        ApplyViewMode();
        ShowSourceIcon();
        ShowPath();
        ShowHeaderButtons();
    }

    private void OnVmPropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        switch (e.PropertyName)
        {
            case nameof(PanelViewModel.SortField):
            case nameof(PanelViewModel.SortAscending):
                UpdateHeaders();
                break;
            case nameof(PanelViewModel.Error):
                ErrorPanel.Visibility = Vm?.Error is null ? Visibility.Collapsed : Visibility.Visible;
                break;
            case nameof(PanelViewModel.IsVaultLocked):
                // The vault's ciphertext is under the lock screen: keys go to the password, not to its rows.
                if (Vm?.IsVaultLocked == true)
                {
                    Dispatcher.BeginInvoke(() => VaultPassword.Focus(), DispatcherPriority.Loaded);
                }

                break;
            case nameof(PanelViewModel.Account):
                ShowSourceIcon();
                break;
            case nameof(PanelViewModel.Breadcrumbs):
                ShowPath();
                Dispatcher.BeginInvoke(() => CrumbScroller.ScrollToRightEnd(), DispatcherPriority.Loaded);
                break;
            case nameof(PanelViewModel.IsOffline):
                ShowHeaderButtons();
                break;
            case nameof(PanelViewModel.IsFilterVisible):
                FilterButton.IsChecked = Vm?.IsFilterVisible == true;
                if (Vm?.IsFilterVisible == true)
                {
                    Dispatcher.BeginInvoke(() => FilterBox.Focus(), DispatcherPriority.Input);
                }

                break;
            case nameof(PanelViewModel.Rows):
                // Layout hasn't run yet: this is still where the previous list was scrolled to.
                _offsetBeforeRows = (_scroller ??= FindChild<ScrollViewer>(Shown))?.VerticalOffset;

                // After OnVmLoaded has put the selection back (Loaded runs before Background).
                Dispatcher.BeginInvoke(RowsReplaced, DispatcherPriority.Background);
                break;
            case nameof(PanelViewModel.IsGallery):
                ApplyViewMode();
                break;
        }
    }

    // MARK: - List or gallery

    /// <summary>
    /// Shows the list or the gallery, as the panel's view model says. The one that appears takes
    /// over the selection, so the menus, Quick Look and the status line keep working on the same
    /// items, and the first selected item is scrolled into view.
    /// </summary>
    private void ApplyViewMode()
    {
        var gallery = Vm?.IsGallery == true;
        ViewSwitch.Selected = gallery ? 1 : 0;
        var shown = Shown;
        var hidden = gallery ? (ListBox)List : Gallery;
        if (shown.Visibility == Visibility.Visible && hidden.Visibility != Visibility.Visible)
        {
            return;
        }

        hidden.Visibility = Visibility.Collapsed;
        shown.Visibility = Visibility.Visible;
        _scroller = null;
        _marking.End();
        if (Vm is not { } vm)
        {
            return;
        }

        var selection = vm.Selection.ToList();
        SelectRows(selection);
        if (selection.FirstOrDefault() is { } first)
        {
            Dispatcher.BeginInvoke(() => shown.ScrollIntoView(first), DispatcherPriority.Loaded);
        }
    }

    private void SwitchViewMode(FileListViewMode mode)
    {
        if (Vm is { } vm)
        {
            Main.SetViewMode(vm, mode);
        }
    }

    private void LabelViewSwitch() => ViewSwitch.SetOptions([L("List"), L("Gallery")], [Glyphs.List, Glyphs.Gallery]);

    private ScrollViewer? _scroller;
    private double? _offsetBeforeRows;

    // MARK: - Header

    /// <summary>The main window's layout; what the header and the footer show depends on it.</summary>
    public MainWindowLayout Layout
    {
        get => (MainWindowLayout)GetValue(LayoutProperty);
        set => SetValue(LayoutProperty, value);
    }

    public void ApplyLayout(MainWindowLayout layout)
    {
        Layout = layout;
        var bridge = layout == MainWindowLayout.Bridge;
        Header.Height = bridge ? 56 : 40;
        HeaderTitle.Visibility = bridge ? Visibility.Visible : Visibility.Collapsed;
        SourceIcon.Visibility = layout == MainWindowLayout.Command ? Visibility.Collapsed : Visibility.Visible;
        SourceIcon.Width = SourceIcon.Height = bridge ? 28 : 17;

        // The first crumb's own padding stands in for the gap to the edge.
        PathRow.Margin = new Thickness(layout == MainWindowLayout.Command ? -6 : bridge ? 2 : 0, 0, 0, 0);
        ShowSourceIcon();
        ShowPath();
    }

    /// <summary>Marks the panel the menus and shortcuts act on; <paramref name="single"/> when there is no other to tell it from.</summary>
    public void SetActive(bool active, bool single)
    {
        Header.SetResourceReference(Border.BackgroundProperty, active && !single ? "LayoutActiveHeaderBrush" : "LayoutHeaderBrush");
        HeaderTitle.SetResourceReference(TextBlock.ForegroundProperty, active || single ? "LayoutInkBrush" : "LayoutMutedBrush");
    }

    /// <summary>At the root of an account or drive the Bridge layout's title says it all.</summary>
    private void ShowPath()
        => PathRow.Visibility = Layout != MainWindowLayout.Bridge || Vm?.Breadcrumbs.Count > 1 ? Visibility.Visible : Visibility.Collapsed;

    /// <summary>The account's logo, or a folder in the layout's colour.</summary>
    private async void ShowSourceIcon()
    {
        if (Vm is not { } vm || Layout == MainWindowLayout.Command)
        {
            return;
        }

        if (vm.Account is { } account)
        {
            var asset = account.ProviderType.LogoAssetName();
            if (!IconCache.TryGetLogo(asset, out var logo))
            {
                SourceIcon.Source = null;
                logo = await IconCache.LogoAsync(asset);
                if (Vm?.Account?.Id != account.Id)
                {
                    return;
                }
            }

            SourceIcon.Source = logo;
            return;
        }

        var folder = IconCache.Folder(SourceIcon.Width);
        SourceIcon.Source = folder is not null && LayoutTheme.FolderTint is { } tint ? TagIconTint.Apply(folder, tint) : folder;
    }

    /// <summary>The offline view lists the index, which Quick Filter doesn't reach (macOS too).</summary>
    private void ShowHeaderButtons() => FilterButton.Visibility = Vm?.IsOffline == true ? Visibility.Collapsed : Visibility.Visible;

    private void OnFilterToggled(object sender, RoutedEventArgs e)
    {
        var show = FilterButton.IsChecked == true;
        if (Vm is not { } vm || vm.IsFilterVisible == show)
        {
            return;
        }

        Main.ActiveSide = vm.Side;
        if (show)
        {
            vm.IsFilterVisible = true;
        }
        else
        {
            OnCloseFilter(sender, e);
        }
    }

    // MARK: - Selection and focus

    private void OnVmLoaded(object? sender, IReadOnlyCollection<string> names)
    {
        // A refresh of the folder on screen (a copy landing in it, F5) keeps the scroll position
        // and doesn't select or scroll to anything: the user may be reading further down.
        var keepOffset = Vm is { IsRefreshLoad: true } ? _offsetBeforeRows : null;
        var refresh = Vm?.IsRefreshLoad == true;
        Dispatcher.BeginInvoke(() =>
        {
            if (Vm is not { } vm)
            {
                return;
            }

            // Another folder ends marking items from the keyboard; a refresh of this one doesn't.
            if (!refresh)
            {
                _marking.End();
            }

            var wanted = names.ToHashSet(StringComparer.OrdinalIgnoreCase);
            var rows = wanted.Count == 0 ? [] : vm.Rows.Where(r => wanted.Contains(r.Name)).ToList();
            FromOutside(() => SelectRows(rows));
            if (keepOffset is { } offset)
            {
                _scroller?.ScrollToVerticalOffset(offset);
                if (Keyboard.FocusedElement is not TextBoxBase && (IsKeyboardFocusWithin || Main.ActiveSide == vm.Side))
                {
                    Shown.UpdateLayout();
                    if ((MarkingCursorRow() ?? rows.FirstOrDefault()) is { } first && Shown.ItemContainerGenerator.ContainerFromItem(first) is ListBoxItem container)
                    {
                        container.Focus();
                    }
                    else if (!IsKeyboardFocusWithin)
                    {
                        Shown.Focus();
                    }
                }

                return;
            }

            var anchor = rows.FirstOrDefault() ?? (IsKeyboardFocusWithin ? vm.Rows.FirstOrDefault() : null);
            if (anchor is not null)
            {
                if (rows.Count == 0)
                {
                    Shown.SelectedItem = anchor;
                }

                Shown.ScrollIntoView(anchor);
                if (IsKeyboardFocusWithin || Main.ActiveSide == vm.Side)
                {
                    FocusRow(anchor);
                }
            }
        }, DispatcherPriority.Loaded);
    }

    private void OnSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        // The hidden view's selection changes too when the rows are replaced; it speaks for nothing.
        if (Vm is { } vm && ReferenceEquals(sender, Shown))
        {
            vm.Selection = Shown.SelectedItems.Cast<FileRowViewModel>().ToList();
            MarkingSelectionChanged();
        }
    }

    private void OnListFocused(object sender, KeyboardFocusChangedEventArgs e)
    {
        if (Vm is { } vm)
        {
            Main.ActiveSide = vm.Side;
        }
    }

    /// <summary>Puts keyboard focus on the selected row (or the list), so arrows work straight away.</summary>
    public void FocusList()
    {
        // While marking, the cursor is where the user left it, not on the first marked item.
        var row = MarkingCursorRow() ?? Shown.SelectedItem as FileRowViewModel ?? Vm?.Rows.FirstOrDefault();
        if (row is null)
        {
            Shown.Focus();
            return;
        }

        if (Shown.SelectedItems.Count == 0)
        {
            Shown.SelectedItem = row;
        }

        FocusRow(row);
    }

    private void FocusRow(FileRowViewModel row)
    {
        Shown.UpdateLayout();
        if (Shown.ItemContainerGenerator.ContainerFromItem(row) is ListBoxItem container)
        {
            container.Focus();
        }
        else
        {
            Shown.ScrollIntoView(row);
            Dispatcher.BeginInvoke(() =>
            {
                if (Shown.ItemContainerGenerator.ContainerFromItem(row) is ListBoxItem later)
                {
                    later.Focus();
                }
                else
                {
                    Shown.Focus();
                }
            }, DispatcherPriority.Loaded);
        }
    }

    public void SelectByName(string name)
    {
        Dispatcher.BeginInvoke(() =>
        {
            if (Vm?.Rows.FirstOrDefault(r => string.Equals(r.Name, name, StringComparison.OrdinalIgnoreCase)) is { } row)
            {
                Shown.SelectedItems.Clear();
                Shown.SelectedItem = row;
                Shown.ScrollIntoView(row);
                FocusRow(row);
            }
        }, DispatcherPriority.Loaded);
    }

    public void ApplySelection(SelectionAction action)
    {
        switch (action)
        {
            case SelectionAction.SelectAll:
                FromOutside(Shown.SelectAll);
                break;
            case SelectionAction.DeselectAll:
                FromOutside(Shown.UnselectAll);
                break;
            case SelectionAction.Invert:
                var selected = Shown.SelectedItems.Cast<object>().ToHashSet();
                FromOutside(() => SelectRows(Shown.Items.Cast<object>().Where(row => !selected.Contains(row)).ToList()));
                break;
            case SelectionAction.ToggleAtCursor:
                ToggleAtCursor();
                break;
        }
    }

    // MARK: - Marking from the keyboard (issue #81)

    /// <summary>
    /// Toggle Selection selects or deselects one item and keeps the rest, as Insert and Space do
    /// in Total Commander. The rules are <see cref="KeyboardMarking"/>'s, the same as the Mac's.
    /// The cursor is the row with keyboard focus, which the list already draws with a border and
    /// which Ctrl+arrows move without selecting; while marking, the plain cursor keys move only
    /// the focus too.
    /// </summary>
    private readonly KeyboardMarking _marking = new();

    /// <summary>A toggle is changing the selection: marking goes on, nothing to note.</summary>
    private bool _applyingMarking;

    /// <summary>
    /// Above zero while the selection is set from outside the view — Select All, Invert, Deselect
    /// All, a refresh putting it back. Marking goes on then, unless nothing is selected any more.
    /// </summary>
    private int _selectionFromOutside;

    /// <summary>
    /// The rows the shown view had at its last selection change. A new listing clears the
    /// selection itself; that is not the user's doing, and <see cref="RowsReplaced"/> decides.
    /// </summary>
    private object? _rowsSeen;

    private void FromOutside(Action change)
    {
        _selectionFromOutside++;
        try
        {
            change();
        }
        finally
        {
            _selectionFromOutside--;
        }
    }

    private void ToggleAtCursor()
    {
        var rows = Shown.Items.Cast<FileRowViewModel>().ToList();
        var ids = rows.Select(r => r.Item.Id).ToList();
        var focused = FocusedRow();
        if (_marking.IsMarking && focused is not null)
        {
            // Ctrl+arrows move the focus without the marking hearing of it: the focus is the cursor.
            _marking.MoveCursor(rows.IndexOf(focused), ids);
        }

        var selection = Shown.SelectedItems.Cast<FileRowViewModel>().Select(r => r.Item.Id).ToHashSet(StringComparer.Ordinal);
        if (_marking.Toggle(ids, selection, focused?.Item.Id) is not { } step)
        {
            return;
        }

        _rowsSeen = Shown.ItemsSource;
        _applyingMarking = true;
        try
        {
            SelectRows(rows.Where(r => step.Selection.Contains(r.Item.Id)).ToList());
        }
        finally
        {
            _applyingMarking = false;
        }

        ShowCursor(rows[step.Cursor]);
    }

    /// <summary>While marking: the cursor keys move the focus and leave the selection; Esc stops.</summary>
    private void OnMarkingKeyDown(object sender, KeyEventArgs e)
    {
        if (!_marking.IsMarking || !ReferenceEquals(sender, Shown) || e.OriginalSource is TextBoxBase || Keyboard.Modifiers != ModifierKeys.None)
        {
            return;
        }

        if (e.Key == Key.Escape)
        {
            _marking.End();
            e.Handled = true;
            return;
        }

        CursorKey? key = e.Key switch
        {
            Key.Up => CursorKey.Up,
            Key.Down => CursorKey.Down,
            Key.Left => CursorKey.Left,
            Key.Right => CursorKey.Right,
            Key.PageUp => CursorKey.PageUp,
            Key.PageDown => CursorKey.PageDown,
            Key.Home => CursorKey.Home,
            Key.End => CursorKey.End,
            _ => null,
        };
        if (key is not { } pressed)
        {
            return;
        }

        var rows = Shown.Items.Cast<FileRowViewModel>().ToList();
        var ids = rows.Select(r => r.Item.Id).ToList();
        var index = FocusedRow() is { } focused ? rows.IndexOf(focused) : -1;
        if (index < 0 && _marking.CursorIndex(ids) is { } cursor)
        {
            index = cursor;
        }

        if (index < 0)
        {
            _marking.End();
            return;
        }

        var target = Vm?.IsGallery == true && FindChild<VirtualizingTilePanel>(Gallery) is { } tiles
            ? KeyboardMarking.GridTarget(pressed, index, rows.Count, tiles.GridShape.Columns, tiles.GridShape.Rows)
            : KeyboardMarking.ListTarget(pressed, index, rows.Count, ListPage(index));
        if (target is not { } next)
        {
            return;
        }

        e.Handled = true;
        _marking.MoveCursor(next, ids);
        ShowCursor(rows[next]);
    }

    /// <summary>Rows a page key moves in the list: those on screen, less one to keep the context.</summary>
    private int ListPage(int index)
    {
        var rowHeight = (Shown.ItemContainerGenerator.ContainerFromIndex(index) as FrameworkElement)?.ActualHeight ?? 0;
        var viewport = (_scroller ??= FindChild<ScrollViewer>(Shown))?.ViewportHeight ?? 0;
        return Math.Max(1, KeyboardMarking.RowsFitting(viewport, rowHeight) - 1);
    }

    private void ShowCursor(FileRowViewModel row)
    {
        Shown.ScrollIntoView(row);
        FocusRow(row);
    }

    /// <summary>The shown view's row with keyboard focus, or the one it gets back after a menu.</summary>
    private FileRowViewModel? FocusedRow()
    {
        var element = Keyboard.FocusedElement as DependencyObject;
        if (element is not ListBoxItem && Window.GetWindow(this) is { } window)
        {
            // From the Edit menu, the menu has keyboard focus; the window remembers the row.
            element = FocusManager.GetFocusedElement(window) as DependencyObject;
        }

        return element is ListBoxItem item && ReferenceEquals(ItemsControl.ItemsControlFromItemContainer(item), Shown)
            ? item.DataContext as FileRowViewModel
            : null;
    }

    private FileRowViewModel? MarkingCursorRow()
        => _marking.CursorId is { } id ? Vm?.Rows.FirstOrDefault(r => string.Equals(r.Item.Id, id, StringComparison.Ordinal)) : null;

    /// <summary>
    /// The shown view's selection changed. A change the view made itself — a click, Shift+arrows —
    /// ends marking; one from outside ends it only when nothing is left selected.
    /// </summary>
    private void MarkingSelectionChanged()
    {
        if (!ReferenceEquals(Shown.ItemsSource, _rowsSeen))
        {
            _rowsSeen = Shown.ItemsSource;
            return;
        }

        if (_applyingMarking)
        {
            return;
        }

        if (_marking.IsMarking && (_selectionFromOutside == 0 || Shown.SelectedItems.Count == 0))
        {
            _marking.End();
        }

        if (!_marking.IsMarking && Shown.SelectedItems.Count == 1 && Shown.SelectedItem is FileRowViewModel row)
        {
            _marking.NoteSelection([row.Item.Id]);
        }
    }

    /// <summary>A new listing or sort order: marking goes on while its cursor and a selection are still there.</summary>
    private void RowsReplaced()
    {
        _rowsSeen = Shown.ItemsSource;
        if (_marking.IsMarking && (Shown.SelectedItems.Count == 0 || MarkingCursorRow() is null))
        {
            _marking.End();
        }
    }

    private static readonly System.Reflection.MethodInfo? SetSelectedItems =
        typeof(ListBox).GetMethod("SetSelectedItems", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);

    /// <summary>
    /// Replaces the selection in one change — one SelectionChanged, one status-line update —
    /// instead of one per row: restoring 20,000 selected rows after a refresh was quadratic.
    /// </summary>
    private void SelectRows(System.Collections.IList rows)
    {
        if (SetSelectedItems is not null && rows.Count > 1)
        {
            SetSelectedItems.Invoke(Shown, [rows]);
            return;
        }

        Shown.SelectedItems.Clear();
        foreach (var row in rows)
        {
            Shown.SelectedItems.Add(row);
        }
    }

    // MARK: - Opening

    private async void OnDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Left || RowAt(e.GetPosition(Shown)) is not { } row || Vm is not { } vm)
        {
            return;
        }

        e.Handled = true;
        await Main.OpenAsync(vm, row);
    }

    private FileRowViewModel? RowAt(Point point)
    {
        var hit = Shown.InputHitTest(point) as DependencyObject;
        while (hit is not null and not ListBoxItem)
        {
            if (hit is GridViewColumnHeader or ScrollBar)
            {
                return null;
            }

            hit = VisualTreeHelper.GetParent(hit);
        }

        return (hit as ListBoxItem)?.DataContext as FileRowViewModel;
    }

    // MARK: - Sorting

    private void OnHeaderClick(object sender, RoutedEventArgs e)
    {
        if (sender is GridViewColumnHeader { Tag: string tag } && Enum.TryParse<SortField>(tag, out var field))
        {
            Vm?.SortBy(field);
        }
    }

    private void UpdateHeaders()
    {
        foreach (var column in Grid.Columns)
        {
            if (column.Header is not GridViewColumnHeader { Tag: string tag } header)
            {
                continue;
            }

            var title = tag switch
            {
                "Date" => L("Date Modified"),
                "DateCreated" => L("Date Created"),
                _ => L(tag),
            };
            var arrow = Vm is { } vm && vm.SortField.ToString() == tag ? (vm.SortAscending ? " " : " ") : string.Empty;
            var panel = new StackPanel { Orientation = Orientation.Horizontal };
            panel.Children.Add(new TextBlock { Text = title });
            if (arrow.Length > 0)
            {
                panel.Children.Add(new TextBlock { Text = arrow, FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 9, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 1, 0, 0) });
            }

            header.Content = panel;
            System.Windows.Automation.AutomationProperties.SetName(header, title);
            header.HorizontalContentAlignment = tag == "Size" ? HorizontalAlignment.Right : HorizontalAlignment.Left;
        }
    }

    // MARK: - Inline rename

    public void BeginRename()
    {
        if (Shown.SelectedItem is not FileRowViewModel row || Vm is not { } vm || vm.IsReadOnly)
        {
            return;
        }

        foreach (var other in vm.Rows.Where(r => r.IsRenaming))
        {
            other.IsRenaming = false;
        }

        row.EditName = row.Name;
        row.IsRenaming = true;
        Shown.ScrollIntoView(row);
    }

    private void OnRenameVisible(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (sender is TextBox { IsVisible: true } box)
        {
            Dispatcher.BeginInvoke(() =>
            {
                box.Focus();
                var dot = box.Text.LastIndexOf('.');
                if (dot > 0 && box.DataContext is FileRowViewModel { IsDirectory: false })
                {
                    box.Select(0, dot);
                }
                else
                {
                    box.SelectAll();
                }
            }, DispatcherPriority.Input);
        }
    }

    private async void OnRenameKeyDown(object sender, KeyEventArgs e)
    {
        if (sender is not TextBox { DataContext: FileRowViewModel row })
        {
            return;
        }

        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            await CommitRenameAsync(row);
        }
        else if (e.Key == Key.Escape)
        {
            e.Handled = true;
            row.IsRenaming = false;
            FocusRow(row);
        }
    }

    private async void OnRenameLostFocus(object sender, KeyboardFocusChangedEventArgs e)
    {
        if (sender is TextBox { DataContext: FileRowViewModel { IsRenaming: true } row })
        {
            await CommitRenameAsync(row);
        }
    }

    private async Task CommitRenameAsync(FileRowViewModel row)
    {
        if (_committingRename || Vm is not { } vm)
        {
            return;
        }

        _committingRename = true;
        try
        {
            var name = row.EditName;
            row.IsRenaming = false;
            if (!string.Equals(name.Trim(), row.Name, StringComparison.Ordinal))
            {
                await Main.RenameAsync(vm, row, name);
            }
            else
            {
                FocusRow(row);
            }
        }
        finally
        {
            _committingRename = false;
        }
    }

    // MARK: - Path bar

    private async void OnCrumbClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: BreadcrumbSegment segment } && Vm is { } vm)
        {
            Main.ActiveSide = vm.Side;
            if (segment.IsLast)
            {
                BeginEditPath();
                return;
            }

            await vm.NavigateAsync(segment.Location);
            FocusList();
        }
    }

    /// <summary>Turns the crumbs into a text box holding the full path (Explorer's address bar).</summary>
    public void BeginEditPath()
    {
        if (Vm is not { } vm)
        {
            return;
        }

        PathEditor.Text = vm.IsCloud ? vm.CurrentPath : vm.CurrentPath;
        PathEditor.Visibility = Visibility.Visible;
        HeaderTexts.Visibility = Visibility.Hidden;
        PathEditor.Focus();
        PathEditor.SelectAll();
    }

    private void EndEditPath()
    {
        PathEditor.Visibility = Visibility.Collapsed;
        HeaderTexts.Visibility = Visibility.Visible;
    }

    private async void OnPathEditorKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            e.Handled = true;
            EndEditPath();
            FocusList();
        }
        else if (e.Key == Key.Enter && Vm is { } vm)
        {
            e.Handled = true;
            var text = PathEditor.Text.Trim();
            EndEditPath();
            await GoToTypedPathAsync(vm, text);
        }
    }

    private void OnPathEditorLostFocus(object sender, KeyboardFocusChangedEventArgs e) => EndEditPath();

    /// <summary>Counts "Go to Folder" requests, so a slow answer for an older one is dropped.</summary>
    private int _goToAttempt;

    /// <summary>
    /// "Go to Folder": a path naming this PC ("C:\…", "\\server\share", %VARIABLES%, "~") goes
    /// there from any panel; anything else stays in a cloud panel's account or an archive
    /// (absolute, or relative to the current folder). Local panels resolve relative paths. A
    /// file path opens its folder with the file selected.
    /// </summary>
    public async Task GoToTypedPathAsync(PanelViewModel vm, string text)
    {
        if (text.Length == 0)
        {
            return;
        }

        if (!vm.IsLocal && !TypedPath.NamesThisPc(text))
        {
            var target = text.StartsWith('/') ? text : Core.IO.CloudPath.Combine(vm.CurrentPath, text);
            await vm.NavigateAsync(vm.Location with { Path = Core.IO.CloudPath.Normalize(target) });
            FocusList();
            return;
        }

        var attempt = ++_goToAttempt;
        var from = vm.Location;
        var path = TypedPath.ResolveLocal(text, vm.IsLocal ? vm.CurrentPath : string.Empty);

        // Whether it exists is asked off the UI thread: an offline "\\server\share" takes the
        // SMB timeout (20–60 s) to answer, which froze the whole app.
        var kind = path is null ? TypedPathKind.None : await Task.Run(() => TypedPath.Probe(path));

        // Another path typed, or the panel moved on, while the disk was answering.
        if (attempt != _goToAttempt || vm.Location != from)
        {
            return;
        }

        switch (kind)
        {
            case TypedPathKind.Folder:
                await vm.NavigateAsync(PanelLocation.Local(path!));
                FocusList();
                break;
            case TypedPathKind.File:
                await vm.NavigateAsync(PanelLocation.Local(Path.GetDirectoryName(path!)!), Path.GetFileName(path!));
                break;
            default:
                MessageDialog.Error(Window.GetWindow(this), L("Go to Folder…"), L("The folder \"{0}\" can't be found.", text));
                break;
        }
    }

    private void OnFilterKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape && Vm is { } vm)
        {
            vm.IsFilterVisible = false;
            FocusList();
            e.Handled = true;
        }
        else if (e.Key is Key.Down or Key.Enter)
        {
            FocusList();
            e.Handled = true;
        }
    }

    /// <summary>
    /// The banner's main button: whatever gets this kind of account signed in again (macOS
    /// reconnectControls) — the provider's page in the browser, the account's form, iCloud for
    /// Windows, or Settings for an account that has to be added again.
    /// </summary>
    private void OnReconnect(object sender, RoutedEventArgs e)
    {
        if (Vm?.Account is { } account)
        {
            Reauthentication.Reconnect(Window.GetWindow(this), Main, account.Id);
        }
    }

    /// <summary>
    /// Stops the browser sign-in instead of waiting out its five-minute timeout — in both panels
    /// when both show the account, since they share it (macOS 1.6: any sign-in can be cancelled).
    /// </summary>
    private void OnCancelReconnect(object sender, RoutedEventArgs e) => Main.Services.Accounts.CancelBrowserReconnect();

    private async void OnRetry(object sender, RoutedEventArgs e)
    {
        if (Vm is { } vm)
        {
            await vm.RetryAsync();
        }
    }

    // MARK: - Context menu

    private void OnListRightButtonDown(object sender, MouseButtonEventArgs e)
    {
        Main.ActiveSide = Vm?.Side ?? Main.ActiveSide;
        if (e.OriginalSource is DependencyObject source && FindAncestor<GridViewColumnHeader>(source) is not null)
        {
            return; // The header has its own menu and leaves the selection alone.
        }

        var row = RowAt(e.GetPosition(Shown));
        if (row is null)
        {
            Shown.UnselectAll();
        }
        else if (!Shown.SelectedItems.Contains(row))
        {
            Shown.SelectedItems.Clear();
            Shown.SelectedItem = row;
        }
    }

    private void OnContextMenuOpening(object sender, ContextMenuEventArgs e)
    {
        if (Vm is not { } vm)
        {
            e.Handled = true;
            return;
        }

        if (e.OriginalSource is DependencyObject source && FindAncestor<GridViewColumnHeader>(source) is { } header)
        {
            BuildHeaderMenu(header);
            return;
        }

        var menu = ReferenceEquals(sender, Gallery) ? GalleryMenu : RowMenu;
        menu.Items.Clear();
        foreach (var item in ContextMenus.ForPanel(Main, vm, this))
        {
            menu.Items.Add(item);
        }

        if (menu.Items.Count == 0)
        {
            e.Handled = true;
        }
    }

    // MARK: - Drag source

    private void OnListMouseDown(object sender, MouseButtonEventArgs e)
    {
        _marking.End();
        Main.ActiveSide = Vm?.Side ?? Main.ActiveSide;
        _dragStart = e.GetPosition(Shown);
        _dragCandidate = RowAt(_dragStart);
        if (_dragCandidate is null)
        {
            // A click on empty space clears the selection, as in Explorer.
            var hit = Shown.InputHitTest(_dragStart) as DependencyObject;
            if (hit is not null && FindAncestor<ScrollBar>(hit) is null && FindAncestor<GridViewColumnHeader>(hit) is null)
            {
                Shown.UnselectAll();
                Shown.Focus();
            }
        }
    }

    private void OnListMouseMove(object sender, MouseEventArgs e)
    {
        if (e.LeftButton != MouseButtonState.Pressed || _dragCandidate is null || Vm is not { Provider: { } provider } vm)
        {
            return;
        }

        var position = e.GetPosition(Shown);
        if (Math.Abs(position.X - _dragStart.X) < SystemParameters.MinimumHorizontalDragDistance &&
            Math.Abs(position.Y - _dragStart.Y) < SystemParameters.MinimumVerticalDragDistance)
        {
            return;
        }

        var rows = Shown.SelectedItems.Cast<FileRowViewModel>().ToList();
        if (!rows.Contains(_dragCandidate))
        {
            rows = [_dragCandidate];
        }

        _dragCandidate = null;
        var items = rows.Where(r => r.Item.Role != CloudItemRole.VirtualContainer).Select(r => r.Item).ToList();
        if (items.Count == 0)
        {
            return;
        }

        var payload = new DragPayload(vm, provider, vm.Location, items);
        if (CloudFileExport.CanExport(vm))
        {
            // Cloud items also go out to Explorer and other apps, as virtual files.
            Main.Services.Export.Drag(Window.GetWindow(this), vm, items, payload);
            ClearDropHighlight();
            return;
        }

        var data = new DataObject();
        data.SetData(DragPayload.Format, payload);
        if (vm.IsLocal)
        {
            var paths = new System.Collections.Specialized.StringCollection();
            paths.AddRange(items.Select(i => i.Path).ToArray());
            data.SetFileDropList(paths);
        }

        DragDrop.DoDragDrop(Shown, data, DragDropEffects.Copy | DragDropEffects.Move);
        ClearDropHighlight();
    }

    // MARK: - Drop target

    /// <summary>Where a drop at the pointer would land: a folder row under it, or the folder on screen.</summary>
    private (PanelLocation Location, string Name, FileRowViewModel? Row)? DropTargetAt(DragEventArgs e)
    {
        if (Vm is not { } vm || vm.IsReadOnly)
        {
            return null;
        }

        var row = RowAt(e.GetPosition(Shown));
        if (row is { AcceptsDrops: true })
        {
            if (DragData(e) is { } payload && payload.Items.Any(i => i.Path == row.Path))
            {
                return null;
            }

            return (vm.Location with { Path = row.Path }, row.Name, row);
        }

        if (vm.IsLocal && vm.CurrentPath.Length == 0)
        {
            return null;
        }

        return (vm.Location, vm.Title, null);
    }

    private static DragPayload? DragData(DragEventArgs e) => DragPayload.From(e.Data);

    private void OnListDragOver(object sender, DragEventArgs e)
    {
        e.Handled = true;
        var target = DropTargetAt(e);
        var payload = DragData(e);
        var accepts = target is not null && (payload is not null || e.Data.GetDataPresent(DataFormats.FileDrop));

        // Dropping onto the folder the items already sit in is a no-op.
        if (accepts && payload is not null && target!.Value.Row is null && payload.SourceFolder == target.Value.Location)
        {
            accepts = false;
        }

        e.Effects = accepts ? DropEffect(e) : DragDropEffects.None;
        HighlightRow(accepts ? target!.Value.Row : null);

        // Spring-loaded folders: rest on a folder and it opens.
        if (accepts && target!.Value.Row is { } row)
        {
            if (!ReferenceEquals(row, _springRow))
            {
                _springRow = row;
                _springTimer.Stop();
                _springTimer.Start();
            }
        }
        else
        {
            _springRow = null;
            _springTimer.Stop();
        }

        AutoScroll(e.GetPosition(Shown));
    }

    private void OnListDragLeave(object sender, DragEventArgs e)
    {
        ClearDropHighlight();
    }

    private async void OnSpringTimer(object? sender, EventArgs e)
    {
        _springTimer.Stop();
        if (_springRow is { } row && Vm is { } vm)
        {
            _springRow = null;
            ClearDropHighlight();
            await vm.NavigateAsync(vm.Location with { Path = row.Path });
        }
    }

    private void HighlightRow(FileRowViewModel? row)
    {
        if (ReferenceEquals(row, _hoverRow))
        {
            return;
        }

        if (_hoverRow is not null)
        {
            _hoverRow.IsDropTarget = false;
        }

        _hoverRow = row;
        if (row is not null)
        {
            row.IsDropTarget = true;
        }
    }

    private void ClearDropHighlight()
    {
        HighlightRow(null);
        _springTimer.Stop();
        _springRow = null;
    }

    private void AutoScroll(Point position)
    {
        if (FindChild<ScrollViewer>(Shown) is not { } scroller)
        {
            return;
        }

        const double edge = 24;
        if (position.Y < edge + 24)
        {
            scroller.ScrollToVerticalOffset(scroller.VerticalOffset - 8);
        }
        else if (position.Y > Shown.ActualHeight - edge)
        {
            scroller.ScrollToVerticalOffset(scroller.VerticalOffset + 8);
        }
    }

    /// <summary>Explorer's modifiers: Shift moves, Ctrl copies; otherwise the toolbar mode or the prompt decides.</summary>
    private static DragDropEffects DropEffect(DragEventArgs e)
    {
        if ((e.KeyStates & DragDropKeyStates.ShiftKey) != 0 && (e.AllowedEffects & DragDropEffects.Move) != 0)
        {
            return DragDropEffects.Move;
        }

        return (e.AllowedEffects & DragDropEffects.Copy) != 0 ? DragDropEffects.Copy : DragDropEffects.Move;
    }

    private static bool? ForcedVerb(DragEventArgs e)
    {
        if ((e.KeyStates & DragDropKeyStates.ShiftKey) != 0)
        {
            return true;
        }

        if ((e.KeyStates & DragDropKeyStates.ControlKey) != 0)
        {
            return false;
        }

        return null;
    }

    private async void OnListDrop(object sender, DragEventArgs e)
    {
        e.Handled = true;
        var target = DropTargetAt(e);
        ClearDropHighlight();
        if (target is not { } destination || Vm is not { } vm)
        {
            return;
        }

        await DropOntoAsync(e, destination.Location, destination.Name, vm.Side);
    }

    /// <summary>Shared by rows, the list background and breadcrumbs. A drop that fails says so instead of vanishing.</summary>
    private async Task DropOntoAsync(DragEventArgs e, PanelLocation destination, string destinationName, PanelSide side)
    {
        try
        {
            await DropCoreAsync(e, destination, destinationName, side);
        }
        catch (Exception failure) when (failure is not OperationCanceledException)
        {
            // Another app's drag data that can't be read, a source that went away mid-drop.
            TaskFailures.ShowFailure(failure, L("Transfer"), Window.GetWindow(this));
        }
    }

    private async Task DropCoreAsync(DragEventArgs e, PanelLocation destination, string destinationName, PanelSide side)
    {
        var forced = ForcedVerb(e);
        if (DragData(e) is { } payload)
        {
            if (payload.SourceFolder == destination)
            {
                return;
            }

            await Main.DropAsync(payload.Provider, payload.Items, destination, destinationName, forced, side);
            return;
        }

        if (e.Data.GetData(DataFormats.FileDrop) is string[] paths && paths.Length > 0)
        {
            var items = new List<CloudFileItem>();
            foreach (var path in paths)
            {
                try
                {
                    items.Add(await LocalFileProvider.Shared.GetFileMetadataAsync(path));
                }
                catch (Exception failure) when (failure is CloudProviderException or IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException)
                {
                }
            }

            await Main.DropAsync(LocalFileProvider.Shared, items, destination, destinationName, forced, side);
        }
    }

    // MARK: - Cryptomator vaults

    private void OnUnlockVault(object sender, RoutedEventArgs e) => UnlockVault();

    private void OnVaultPasswordKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            UnlockVault();
        }
    }

    private void UnlockVault()
    {
        if (Vm is not { IsUnlockingVault: false } vm || VaultPassword.Password.Length == 0)
        {
            return;
        }

        var passphrase = VaultPassword.Password;
        VaultPassword.Clear();
        vm.UnlockVaultAsync(passphrase, VaultRemember.IsChecked == true).Forget("unlocking a vault");
    }

    private void OnShowVaultEncrypted(object sender, RoutedEventArgs e)
    {
        VaultPassword.Clear();
        Vm?.ShowVaultEncrypted();
    }

    private void OnLockVault(object sender, RoutedEventArgs e) => Vm?.LockVaultAsync().Forget("locking a vault");

    // MARK: - Drops onto breadcrumbs

    private void OnCrumbDragOver(object sender, DragEventArgs e)
    {
        e.Handled = true;
        var ok = sender is FrameworkElement { Tag: BreadcrumbSegment segment } &&
                 !(Vm?.IsReadOnly ?? true) &&
                 !(segment.Location.Path.Length == 0 && !segment.Location.IsCloud) &&
                 (DragData(e) is { } payload ? payload.SourceFolder != segment.Location : e.Data.GetDataPresent(DataFormats.FileDrop));
        e.Effects = ok ? DropEffect(e) : DragDropEffects.None;
        if (sender is Button button)
        {
            button.Background = ok ? (Brush)FindResource("RowSelectedBrush") : Brushes.Transparent;
        }
    }

    private void OnCrumbDragLeave(object sender, DragEventArgs e)
    {
        if (sender is Button button)
        {
            button.ClearValue(BackgroundProperty);
        }
    }

    private async void OnCrumbDrop(object sender, DragEventArgs e)
    {
        e.Handled = true;
        if (sender is Button button)
        {
            button.ClearValue(BackgroundProperty);
        }

        if (sender is FrameworkElement { Tag: BreadcrumbSegment segment } && Vm is { } vm)
        {
            await DropOntoAsync(e, segment.Location, segment.Title, vm.Side);
        }
    }

    // MARK: - Helpers

    private static T? FindAncestor<T>(DependencyObject start)
        where T : DependencyObject
    {
        for (var current = start; current is not null; current = VisualTreeHelper.GetParent(current))
        {
            if (current is T match)
            {
                return match;
            }
        }

        return null;
    }

    private static T? FindChild<T>(DependencyObject parent)
        where T : DependencyObject
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is T match)
            {
                return match;
            }

            if (FindChild<T>(child) is { } nested)
            {
                return nested;
            }
        }

        return null;
    }

    public string ShortcutText(KeyboardCommand command) => Main.Services.Keyboard.BindingFor(command)?.DisplayString ?? string.Empty;
}
