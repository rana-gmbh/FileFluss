// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Commands;
using FileFluss.Core.Settings;
using static FileFluss.Core.Localization;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// An action the Bridge and Command layouts offer as a button (macOS <c>PanelAction</c>). Each is
/// the menu command of the same name: same shortcut, same rule for when it is available, same
/// code behind it.
/// </summary>
/// <param name="Title">English key of the short name on the button.</param>
/// <param name="Help">English key of the tooltip.</param>
internal sealed record PanelAction(KeyboardCommand Command, string Title, string Help, string Glyph)
{
    public static readonly PanelAction Rename = new(KeyboardCommand.Rename, "Rename", "Rename", Glyphs.Rename);
    public static readonly PanelAction Copy = new(KeyboardCommand.CopyToOtherPanel, "Copy", "Copy to Other Panel", Glyphs.Copy);
    public static readonly PanelAction Move = new(KeyboardCommand.MoveToOtherPanel, "Move", "Move to Other Panel", Glyphs.Forward);
    public static readonly PanelAction NewFolder = new(KeyboardCommand.NewFolder, "New Folder", "New Folder", Glyphs.NewFolder);
    public static readonly PanelAction Trash = new(KeyboardCommand.DeleteToTrash, "Trash", "Move to Trash", Glyphs.Delete);
    public static readonly PanelAction Sync = new(KeyboardCommand.SyncPanels, "Sync", "Sync left and right panels", Glyphs.Sync);
    public static readonly PanelAction Compare = new(KeyboardCommand.CompareFolders, "Compare", "Compare the two folders side by side", Glyphs.Compare);
    public static readonly PanelAction Swap = new(KeyboardCommand.SwapPanels, "Swap", "Swap Panels", Glyphs.Swap);

    /// <summary>The tooltip, with the shortcut where one is set.</summary>
    public string HelpText(MainViewModel main)
    {
        if (this == Sync && (main.Left.IsOffline || main.Right.IsOffline))
        {
            return L("It's not possible to sync with an offline folder.");
        }

        return Shortcut(main) is { } shortcut ? $"{L(Help)} ({shortcut})" : L(Help);
    }

    public string? Shortcut(MainViewModel main) => main.Services.Keyboard.BindingFor(Command)?.DisplayString;

    /// <summary>A button for the action. It leaves the keyboard focus in the file list, whose selection it acts on.</summary>
    public Button CreateButton(MainViewModel main)
    {
        var button = new Button { Focusable = false };
        ToolTipService.SetShowOnDisabled(button, true);
        button.Click += async (_, _) =>
        {
            try
            {
                await main.ExecuteAsync(Command);
            }
            catch (Exception failure)
            {
                TaskFailures.ShowFailure(failure, L(Command.DisplayName()), Window.GetWindow(button));
            }
        };
        return button;
    }

    /// <summary>Whether the action is available now, and what its tooltip says.</summary>
    public void Update(Button button, MainViewModel main)
    {
        button.IsEnabled = main.IsCommandEnabled(Command);
        button.ToolTip = HelpText(main);
        AutomationProperties.SetName(button, L(Title));
    }
}

/// <summary>
/// Runs an update whenever what the actions depend on may have changed: the selection, the
/// folders on screen, the active panel, the keyboard map or the language. Several changes in a
/// row make one update, and none is made while the element is not on screen.
/// </summary>
internal sealed class PanelActionWatcher
{
    private readonly FrameworkElement _element;
    private readonly Action _update;
    private bool _queued;

    public PanelActionWatcher(FrameworkElement element, MainViewModel main, Action update)
    {
        _element = element;
        _update = update;
        main.PropertyChanged += OnMainChanged;
        main.Left.PropertyChanged += OnPanelChanged;
        main.Right.PropertyChanged += OnPanelChanged;
        main.Services.SettingsStore.Changed += (_, name) =>
        {
            if (name is null or nameof(AppSettings.CustomBindings) or nameof(AppSettings.KeyboardPreset))
            {
                Queue();
            }
        };
        Localization.LanguageChanged += (_, _) => Queue();
        element.IsVisibleChanged += (_, _) => Queue();
    }

    private void OnMainChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is null or "" or nameof(MainViewModel.ActiveSide) or nameof(MainViewModel.SinglePaneMode))
        {
            Queue();
        }
    }

    private void OnPanelChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is null or "" or nameof(PanelViewModel.Selection) or nameof(PanelViewModel.Location) or nameof(PanelViewModel.Provider)
            or nameof(PanelViewModel.IsReadOnly) or nameof(PanelViewModel.IsOffline) or nameof(PanelViewModel.CanCreateFolders))
        {
            Queue();
        }
    }

    private void Queue()
    {
        if (_queued || !_element.IsVisible)
        {
            return;
        }

        _queued = true;
        _element.Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
        {
            _queued = false;
            _update();
        });
    }
}

/// <summary>The column between the panels of the Bridge layout: what goes from one to the other, and what a drop does.</summary>
public sealed class BridgeColumn : Border
{
    private const double ButtonHeight = 54;
    private const double LowButtonHeight = 32;

    private readonly StackPanel _buttons = new();
    private readonly OnDropSwitch _onDrop = new() { Axis = Orientation.Vertical, Margin = new Thickness(0, 12, 0, 16) };
    private readonly List<(PanelAction Action, Button Button, TextBlock Icon, TextBlock Title)> _actions = [];
    private MainViewModel? _main;

    public BridgeColumn()
    {
        Padding = new Thickness(7, 0, 7, 0);
        SetResourceReference(BackgroundProperty, "LayoutWindowBrush");
        DockPanel.SetDock(_onDrop, Dock.Bottom);

        // Scrolls in a window too low for all of it, without a scroll bar in the way.
        Child = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Hidden,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
            Content = new DockPanel { LastChildFill = false, Children = { _onDrop, Docked(_buttons) } },
        };
        SizeChanged += (_, e) =>
        {
            if (e.HeightChanged)
            {
                Fit();
            }
        };

        static StackPanel Docked(StackPanel buttons)
        {
            DockPanel.SetDock(buttons, Dock.Top);
            return buttons;
        }
    }

    public void Attach(MainViewModel main)
    {
        _main = main;
        _onDrop.Attach(main);
        Add(PanelAction.Copy, gap: 0);
        Add(PanelAction.Move, gap: 6);
        Add(PanelAction.Sync, gap: 22);
        Add(PanelAction.Compare, gap: 6);
        Add(PanelAction.Swap, gap: 6);
        _ = new PanelActionWatcher(this, main, Update);
    }

    private void Add(PanelAction action, double gap)
    {
        var icon = new TextBlock
        {
            Text = action.Glyph,
            FontSize = 16,
            Height = 18,
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 4),
            RenderTransformOrigin = new Point(0.5, 0.5),
        };
        icon.SetResourceReference(TextBlock.FontFamilyProperty, "IconFont");
        var title = new TextBlock { FontSize = 12, FontWeight = FontWeights.SemiBold, HorizontalAlignment = HorizontalAlignment.Center };
        var button = action.CreateButton(_main!);
        button.SetResourceReference(StyleProperty, action == PanelAction.Copy ? "BridgeProminentButton" : "BridgeButton");
        button.Content = new StackPanel { Children = { icon, title } };
        button.Margin = new Thickness(0, gap, 0, 0);
        _buttons.Children.Add(button);
        _actions.Add((action, button, icon, title));
    }

    private void Update()
    {
        foreach (var (action, button, icon, title) in _actions)
        {
            action.Update(button, _main!);
            title.Text = L(action.Title);

            // The arrow points at the other panel.
            icon.RenderTransform = action == PanelAction.Move && _main!.IsRightActive ? new ScaleTransform(-1, 1) : Transform.Identity;
        }
    }

    /// <summary>The buttons begin level with the first files; a low window takes that space first, then the icons.</summary>
    private void Fit()
    {
        const double gaps = 6 + 22 + 6 + 6;
        _onDrop.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        var room = ActualHeight - _onDrop.DesiredSize.Height;
        var low = room < (_actions.Count * ButtonHeight) + gaps + 8;
        var height = low ? LowButtonHeight : ButtonHeight;
        foreach (var (_, button, icon, _) in _actions)
        {
            button.Height = height;
            icon.Visibility = low ? Visibility.Collapsed : Visibility.Visible;
        }

        _buttons.Margin = new Thickness(0, Math.Clamp(room - (_actions.Count * height) - gaps, 8, 68), 0, 0);
    }
}

/// <summary>The row of actions at the foot of the Command layout, each with its shortcut.</summary>
public sealed class CommandBar : Border
{
    private readonly Grid _row = new();
    private readonly List<(PanelAction Action, Button Button, ShortcutLabel Label)> _actions = [];
    private MainViewModel? _main;

    public CommandBar()
    {
        Padding = new Thickness(10, 7, 10, 7);
        SetResourceReference(BackgroundProperty, "LayoutWindowBrush");
        Child = _row;
    }

    public void Attach(MainViewModel main)
    {
        _main = main;
        foreach (var action in new[] { PanelAction.Rename, PanelAction.Copy, PanelAction.Move, PanelAction.NewFolder, PanelAction.Trash })
        {
            Add(action, gap: 6);
        }

        Add(PanelAction.Sync, gap: 22);
        Add(PanelAction.Compare, gap: 6);
        Add(PanelAction.Swap, gap: 6);
        _ = new PanelActionWatcher(this, main, Update);
    }

    private void Add(PanelAction action, double gap)
    {
        if (_actions.Count > 0)
        {
            _row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(gap) });
        }

        var label = new ShortcutLabel();
        var button = action.CreateButton(_main!);
        button.SetResourceReference(StyleProperty, action == PanelAction.Copy ? "LayoutProminentButton" : "LayoutButton");
        button.Height = 30;
        button.Padding = new Thickness(6, 0, 6, 0);
        button.Content = label;
        _row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(button, _row.ColumnDefinitions.Count - 1);
        _row.Children.Add(button);
        _actions.Add((action, button, label));
    }

    private void Update()
    {
        foreach (var (action, button, label) in _actions)
        {
            action.Update(button, _main!);
            label.Set(L(action.Title), action.Shortcut(_main!));
        }
    }
}

/// <summary>A shortcut and the name of what it does; in a narrow button the name alone.</summary>
internal sealed class ShortcutLabel : Panel
{
    private const double Gap = 8;

    private readonly TextBlock _shortcut = new()
    {
        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
        FontSize = 11,
        FontWeight = FontWeights.Normal,
        Opacity = 0.75,
    };

    private readonly TextBlock _title = new() { TextTrimming = TextTrimming.CharacterEllipsis };

    private bool _showsShortcut;

    public ShortcutLabel()
    {
        ClipToBounds = true;
        Children.Add(_shortcut);
        Children.Add(_title);
    }

    public void Set(string title, string? shortcut)
    {
        _title.Text = title;
        _shortcut.Text = shortcut ?? string.Empty;
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        var unlimited = new Size(double.PositiveInfinity, availableSize.Height);
        _shortcut.Measure(unlimited);
        _title.Measure(unlimited);
        var full = _shortcut.DesiredSize.Width + Gap + _title.DesiredSize.Width;
        _showsShortcut = _shortcut.Text.Length > 0 && full <= availableSize.Width;
        if (_showsShortcut)
        {
            return new Size(full, Math.Max(_shortcut.DesiredSize.Height, _title.DesiredSize.Height));
        }

        _title.Measure(availableSize);
        return _title.DesiredSize;
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var left = _showsShortcut ? _shortcut.DesiredSize.Width + Gap : 0;

        // Out of the clipped area rather than collapsed: visibility can't change during layout.
        Place(_shortcut, _showsShortcut ? 0 : finalSize.Width + 1);
        Place(_title, left);
        return finalSize;

        void Place(TextBlock text, double x)
            => text.Arrange(new Rect(x, (finalSize.Height - text.DesiredSize.Height) / 2, text.DesiredSize.Width, text.DesiredSize.Height));
    }
}
