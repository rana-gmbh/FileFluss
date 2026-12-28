// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using FileFluss.App.Services;
using FileFluss.App.Views.Dialogs;
using FileFluss.App.Views.Layout;
using FileFluss.Core.Commands;
using static FileFluss.App.Views.Settings.SettingsKit;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Settings;

/// <summary>
/// Settings → Keyboard Map (macOS <c>KeyboardMapSettingsView</c>): pick a preset, Explorer or
/// Commander style, then re-record any command. A click on a shortcut records; Esc cancels,
/// Backspace clears. A shortcut already in use asks before it is moved.
/// </summary>
internal sealed class KeyboardMapPage : StackPanel
{
    private const double FieldWidth = 140;

    /// <summary>From this width on, the groups stand in two columns.</summary>
    private const double TwoColumnWidth = 600;

    private readonly AppServices _services;
    private readonly SegmentedSwitch _presets = new() { HorizontalAlignment = HorizontalAlignment.Left };
    private readonly Grid _groups = new();
    private readonly Dictionary<KeyboardCommand, Button> _fields = [];
    private readonly Button _resetAll;
    private readonly FrameworkElement _footer;
    private bool _hasTwoColumns = true;
    private Button? _recording;
    private KeyboardCommand _recordingCommand;

    public KeyboardMapPage(AppServices services)
    {
        _services = services;
        var presets = Enum.GetValues<KeyboardPreset>();
        _presets.SetOptions(presets.Select(p => L(p.DisplayName())).ToList());
        _presets.Chosen += (_, _) =>
        {
            services.Settings.KeyboardPreset = presets[_presets.Selected];
            Build();
        };
        var hint = Muted(L("Pick a preset, then customise individual commands below."));
        hint.TextWrapping = TextWrapping.Wrap;
        hint.TextAlignment = TextAlignment.Right;
        hint.VerticalAlignment = VerticalAlignment.Center;
        hint.Margin = new Thickness(14, 0, 0, 0);
        DockPanel.SetDock(_presets, Dock.Left);
        Children.Add(new DockPanel { Margin = new Thickness(0, 0, 0, 24), Children = { _presets, hint } });

        _groups.ColumnDefinitions.Add(new ColumnDefinition());
        _groups.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
        _groups.ColumnDefinitions.Add(new ColumnDefinition());
        _groups.SizeChanged += (_, e) =>
        {
            if (e.NewSize.Width >= TwoColumnWidth != _hasTwoColumns)
            {
                _hasTwoColumns = !_hasTwoColumns;
                Build();
            }
        };
        Children.Add(_groups);

        _resetAll = SettingsKit.Button(L("Reset All to Preset Defaults"), ResetAll, ButtonLook.Destructive);
        DockPanel.SetDock(_resetAll, Dock.Right);
        var recordHint = Muted(L("Click a shortcut to record. Esc cancels."));
        recordHint.VerticalAlignment = VerticalAlignment.Center;
        var footer = new Border { BorderThickness = new Thickness(0, 1, 0, 0), Padding = new Thickness(32, 10, 32, 10), Child = new DockPanel { Children = { _resetAll, recordHint } } };
        footer.SetResourceReference(Border.BorderBrushProperty, "LayoutLineBrush");
        _footer = footer;

        Build();
        PreviewKeyDown += OnPreviewKeyDown;

        // A click elsewhere ends the recording, as on macOS. Not one on the field's own clear or
        // reset button: ending it replaces the field, and with it the button being pressed.
        LostKeyboardFocus += (_, _) =>
        {
            if (_recording is { Parent: DockPanel { IsKeyboardFocusWithin: false } } && Window.GetWindow(this)?.IsActive == true)
            {
                StopRecording();
            }
        };
    }

    public SettingsPage Page => new("Keyboard Map", this, Footer: _footer);

    /// <summary>The next keys belong to the shortcut being recorded, Esc included.</summary>
    public bool IsRecording => _recording is not null;

    private void ResetAll()
    {
        var preset = L(_services.Settings.KeyboardPreset.DisplayName());
        if (MessageDialog.Confirm(Window.GetWindow(this), L("Reset every customised shortcut?"), L("All shortcuts will revert to the {0} preset.", preset), L("Reset"), destructive: true))
        {
            _services.Keyboard.ResetAll();
            Build();
        }
    }

    private void Build()
    {
        // The field that was recording goes with the others.
        _recording = null;
        _presets.Selected = Array.IndexOf(Enum.GetValues<KeyboardPreset>(), _services.Settings.KeyboardPreset);
        _resetAll.IsEnabled = _services.Settings.CustomBindings.Count > 0;
        _fields.Clear();
        _groups.Children.Clear();

        // Two columns of about the same length: each section goes into the shorter one.
        StackPanel[] columns = [new(), new()];
        int[] rows = [0, 0];
        foreach (var section in Enum.GetValues<KeyboardSection>())
        {
            var commands = Enum.GetValues<KeyboardCommand>().Where(c => c.Section() == section).ToList();
            if (commands.Count == 0)
            {
                continue;
            }

            var column = _hasTwoColumns && rows[1] < rows[0] ? 1 : 0;
            var group = Group(L(section.DisplayName()), commands.Select(CommandRow));
            group.Margin = new Thickness(0, 0, 0, 24);
            columns[column].Children.Add(group);

            // A title and the gap above it take up about two rows.
            rows[column] += commands.Count + 2;
        }

        Grid.SetColumn(columns[1], 2);
        Grid.SetColumnSpan(columns[0], _hasTwoColumns ? 1 : 3);
        _groups.Children.Add(columns[0]);
        _groups.Children.Add(columns[1]);
    }

    /// <summary>Rebuilds after a recording, with the keyboard where it was.</summary>
    private void BuildAndFocus(KeyboardCommand command)
    {
        Build();
        if (_fields.TryGetValue(command, out var field))
        {
            field.Focus();
        }
    }

    private Border CommandRow(KeyboardCommand command)
    {
        var field = ShortcutField(command);
        var name = new TextBlock { Text = L(command.DisplayName()), FontSize = 13, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        var row = Row(new DockPanel { Children = { field, name } }, minHeight: 35);
        row.Padding = new Thickness(14, 4, 8, 4);
        return row;
    }

    private Border ShortcutField(KeyboardCommand command)
    {
        var keyboard = _services.Keyboard;
        var shortcut = keyboard.BindingFor(command)?.DisplayString;
        var hasShortcut = !string.IsNullOrEmpty(shortcut);
        var isCustomised = keyboard.IsCustomised(command);

        var record = new Button { Content = hasShortcut ? shortcut : L("Record Shortcut"), ToolTip = L("Click to record a new shortcut") };
        record.SetResourceReference(StyleProperty, "ShortcutButton");
        AutomationProperties.SetName(record, L(command.DisplayName()) + ": " + (hasShortcut ? shortcut : L("None")));
        record.Click += (_, _) => StartRecording(record, command);
        _fields[command] = record;

        var content = new DockPanel();
        if (hasShortcut)
        {
            content.Children.Add(SmallButton(Glyphs.Close, L("Clear shortcut"), () => keyboard.SetBinding(command, null)));
        }
        else
        {
            record.FontSize = 12;
            record.SetResourceReference(Control.ForegroundProperty, "LayoutMutedBrush");
        }

        if (isCustomised)
        {
            content.Children.Add(SmallButton(Glyphs.Undo, L("Reset to preset default"), () => keyboard.ResetToPresetDefault(command)));
        }

        content.Children.Add(record);
        var field = new Border { Width = FieldWidth, Height = 26, CornerRadius = new CornerRadius(6), BorderThickness = new Thickness(1), Child = content };
        DockPanel.SetDock(field, Dock.Right);
        field.SetResourceReference(Border.BackgroundProperty, "LayoutControlBrush");

        // One the user set stands out from the preset's own.
        field.SetResourceReference(Border.BorderBrushProperty, isCustomised ? "LayoutAccentBrush" : "LayoutLineBrush");
        return field;

        Button SmallButton(string glyph, string tip, Action click)
        {
            var button = IconButton(glyph, tip, () =>
            {
                click();
                BuildAndFocus(command);
            });
            button.Width = 22;
            button.Height = double.NaN;
            button.FontSize = 9;
            DockPanel.SetDock(button, Dock.Right);
            return button;
        }
    }

    /// <summary>
    /// Shows the field that was recording as it was before. Only that one: a click elsewhere
    /// ends a recording, and the button it is on must still be there when the mouse comes up.
    /// </summary>
    private void StopRecording()
    {
        if (_recording is not { Parent: DockPanel { Parent: Border { Parent: DockPanel row } old } })
        {
            return;
        }

        _recording = null;
        var field = ShortcutField(_recordingCommand);
        var position = row.Children.IndexOf(old);
        row.Children.RemoveAt(position);
        row.Children.Insert(position, field);
    }

    private void StartRecording(Button button, KeyboardCommand command)
    {
        // The second click of a double-click.
        if (ReferenceEquals(_recording, button))
        {
            return;
        }

        StopRecording();
        button.Content = L("Press a key combo…");
        button.FontSize = 12;
        button.SetResourceReference(Control.ForegroundProperty, "LayoutAccentBrush");
        if (button.Parent is DockPanel { Parent: Border field })
        {
            field.SetResourceReference(Border.BorderBrushProperty, "LayoutAccentBrush");
            field.SetResourceReference(Border.BackgroundProperty, "LayoutActiveHeaderBrush");
        }

        button.Focus();
        _recording = button;
        _recordingCommand = command;
    }

    private void OnPreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_recording is null)
        {
            return;
        }

        e.Handled = true;
        var key = e.Key == Key.System ? e.SystemKey : e.Key;
        if (key is Key.LeftCtrl or Key.RightCtrl or Key.LeftShift or Key.RightShift or Key.LeftAlt or Key.RightAlt or Key.LWin or Key.RWin)
        {
            return;
        }

        var command = _recordingCommand;
        _recording = null;
        if (key == Key.Escape)
        {
            BuildAndFocus(command);
            return;
        }

        if (key == Key.Back && Keyboard.Modifiers == ModifierKeys.None)
        {
            _services.Keyboard.SetBinding(command, null);
            BuildAndFocus(command);
            return;
        }

        if (MainWindow.ShortcutFromKey(e) is not { } pressed)
        {
            BuildAndFocus(command);
            return;
        }

        var conflicts = _services.Keyboard.Conflicts(pressed, command);
        if (conflicts.Count > 0)
        {
            var names = string.Join(", ", conflicts.Select(c => L(c.DisplayName())));
            if (!MessageDialog.Confirm(Window.GetWindow(this), L("Shortcut in use"),
                    L("{0} is already used by {1}. Use it for {2} instead?", pressed.DisplayString, names, L(command.DisplayName())), L("Reassign")))
            {
                BuildAndFocus(command);
                return;
            }

            foreach (var other in conflicts)
            {
                _services.Keyboard.SetBinding(other, null);
            }
        }

        _services.Keyboard.SetBinding(command, pressed);
        BuildAndFocus(command);
    }
}
