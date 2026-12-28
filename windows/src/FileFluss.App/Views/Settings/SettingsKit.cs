// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using FileFluss.Core.IO;

namespace FileFluss.App.Views.Settings;

/// <summary>One page of the Settings window: what stands beside its title, below it, and at the foot of the window.</summary>
internal sealed record SettingsPage(string Title, FrameworkElement Content, FrameworkElement? Accessory = null, FrameworkElement? Footer = null);

/// <summary>An entry of a page list, drawn by the style "SettingsPageItem"; <paramref name="Count"/> is how many things the page has.</summary>
internal sealed record PageListItem(object Key, string Glyph, string Label, string Count = "");

/// <summary>What the pages are made of (macOS <c>SettingsKit</c>): titled groups, each a card of rows, and captions below.</summary>
internal static class SettingsKit
{
    public enum ButtonLook
    {
        Plain,
        Prominent,
        Destructive,
    }

    /// <summary>The groups of a page below each other.</summary>
    public static StackPanel Column(params IEnumerable<FrameworkElement> groups)
    {
        var column = new StackPanel();
        foreach (var group in groups)
        {
            group.Margin = new Thickness(0, 0, 0, 24);
            column.Children.Add(group);
        }

        return column;
    }

    /// <summary>A titled card of rows.</summary>
    public static StackPanel Group(string? title, IEnumerable<FrameworkElement> rows, FrameworkElement? accessory = null, params IEnumerable<string> captions)
    {
        var group = new StackPanel();
        if (title is not null)
        {
            var header = new DockPanel { Margin = new Thickness(0, 0, 0, 8) };
            if (accessory is not null)
            {
                DockPanel.SetDock(accessory, Dock.Right);
                header.Children.Add(accessory);
            }

            header.Children.Add(Heading(title));
            group.Children.Add(header);
        }

        group.Children.Add(Card(rows));
        foreach (var caption in captions)
        {
            group.Children.Add(Caption(caption));
        }

        return group;
    }

    public static TextBlock Heading(string text)
    {
        var heading = new TextBlock { Text = text, FontSize = 13, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        return heading;
    }

    /// <summary>The border around rows, with a line between them.</summary>
    public static Border Card(params IEnumerable<FrameworkElement> rows)
    {
        var stack = new StackPanel();
        foreach (var row in rows)
        {
            if (stack.Children.Count > 0)
            {
                var line = new Border { Height = 1 };
                line.SetResourceReference(Border.BackgroundProperty, "LayoutLineBrush");
                stack.Children.Add(line);
            }

            stack.Children.Add(row);
        }

        var card = new Border { CornerRadius = new CornerRadius(10), BorderThickness = new Thickness(1), Child = stack };
        card.SetResourceReference(Border.BorderBrushProperty, "LayoutLineBrush");
        return card;
    }

    /// <summary>One row of a card, with content of its own.</summary>
    public static Border Row(FrameworkElement content, double minHeight = 44)
    {
        content.VerticalAlignment = VerticalAlignment.Center;
        return new Border { MinHeight = minHeight, Padding = new Thickness(14, 8, 14, 8), Background = Brushes.Transparent, Child = content };
    }

    /// <summary>A setting's name, what it means, and its control at the far end.</summary>
    public static Border Row(string title, FrameworkElement? control, string? detail = null)
    {
        var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(new TextBlock { Text = title, FontSize = 13, TextWrapping = TextWrapping.Wrap });
        if (!string.IsNullOrEmpty(detail))
        {
            var caption = Muted(detail);
            caption.TextWrapping = TextWrapping.Wrap;
            caption.Margin = new Thickness(0, 2, 0, 0);
            text.Children.Add(caption);
        }

        var row = new DockPanel();
        if (control is not null)
        {
            if (string.IsNullOrEmpty(AutomationProperties.GetName(control)) && control is not (Panel or ButtonBase))
            {
                AutomationProperties.SetName(control, title);
            }

            control.VerticalAlignment = VerticalAlignment.Center;
            control.Margin = new Thickness(20, 0, 0, 0);
            DockPanel.SetDock(control, Dock.Right);
            row.Children.Add(control);
        }

        row.Children.Add(text);
        return Row(row);
    }

    /// <summary>An on/off setting. A click on its name switches it too.</summary>
    public static Border Toggle(string title, bool isOn, Action<bool> set, string? detail = null)
    {
        var toggle = new CheckBox { IsChecked = isOn };
        toggle.Checked += (_, _) => set(true);
        toggle.Unchecked += (_, _) => set(false);
        return Toggle(title, toggle, detail);
    }

    /// <summary>The same around a check box the caller keeps, such as a sign-in form's.</summary>
    public static Border Toggle(string title, CheckBox toggle, string? detail = null)
    {
        toggle.SetResourceReference(FrameworkElement.StyleProperty, "SwitchStyle");
        AutomationProperties.SetName(toggle, title);
        var row = Row(title, toggle, detail);
        row.MouseLeftButtonUp += (_, e) =>
        {
            if (!e.Handled && !toggle.IsMouseOver)
            {
                toggle.IsChecked = toggle.IsChecked != true;
            }
        };
        return row;
    }

    /// <summary>A path between a name and its buttons.</summary>
    public static Border PathRow(string title, string path, params IEnumerable<Button> buttons)
    {
        var name = new TextBlock { Text = title, FontSize = 13, MinWidth = 110, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        var value = Muted(path, 13);
        value.TextTrimming = TextTrimming.CharacterEllipsis;
        value.VerticalAlignment = VerticalAlignment.Center;
        value.ToolTip = path;
        var end = Buttons(buttons);
        DockPanel.SetDock(end, Dock.Right);
        return Row(new DockPanel { Children = { end, name, value } });
    }

    /// <summary>
    /// A size limit: a slider in steps of 50 MB beside a field in MB. <paramref name="commit"/>
    /// gets the value once the user has settled on it, not while the slider moves.
    /// </summary>
    public static Border SizeRow(string title, string unit, int value, int minimum, int maximum, Action<int> commit)
    {
        var current = value;
        var field = new TextBox { Text = Text(value), Width = 76, TextAlignment = TextAlignment.Right, VerticalContentAlignment = VerticalAlignment.Center, Margin = new Thickness(14, 0, 6, 0) };
        var slider = new Slider
        {
            Minimum = minimum, Maximum = maximum, Value = value, SmallChange = 50, LargeChange = 500, TickFrequency = 50, IsSnapToTickEnabled = true,
            VerticalAlignment = VerticalAlignment.Center,
        };
        AutomationProperties.SetName(field, title);
        AutomationProperties.SetName(slider, title);
        var committing = false;
        int Snapped() => CacheManager.SnapSliderMB(slider.Value, minimum, maximum);
        int Typed() => CacheManager.ParseFieldMB(field.Text, current, minimum, maximum);
        void Commit(int mb)
        {
            committing = true;
            slider.Value = mb;
            field.Text = Text(mb);
            committing = false;
            if (mb != current)
            {
                current = mb;
                commit(mb);
            }
        }

        // Only a value the user moved to: letting go of an untouched slider must not round the stored one.
        void CommitSlider()
        {
            if (Typed() != current)
            {
                Commit(Snapped());
            }
        }

        slider.ValueChanged += (_, _) =>
        {
            if (!committing)
            {
                field.Text = Text(Snapped());
            }
        };
        slider.PreviewMouseUp += (_, _) => CommitSlider();
        slider.PreviewKeyUp += (_, _) => CommitSlider();
        field.KeyDown += (_, e) =>
        {
            if (e.Key == Key.Enter)
            {
                Commit(Typed());
                e.Handled = true;
            }
        };
        field.LostKeyboardFocus += (_, _) => Commit(Typed());

        var name = new TextBlock { Text = title, FontSize = 13, Width = 170, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
        var end = new StackPanel { Orientation = Orientation.Horizontal, Children = { field, Muted(unit, 13) } };
        ((TextBlock)end.Children[1]).VerticalAlignment = VerticalAlignment.Center;
        DockPanel.SetDock(end, Dock.Right);
        return Row(new DockPanel { Children = { end, name, slider } });

        static string Text(int mb) => mb.ToString(Core.Localization.Culture);
    }

    public static ComboBox Choice<T>(IReadOnlyList<(T Value, string Label)> options, T current, Action<T> set, double width = 200)
    {
        var combo = new ComboBox { MinWidth = width, DisplayMemberPath = "Label", SelectedValuePath = "Value" };
        combo.ItemsSource = options.Select(o => new ChoiceItem(o.Value!, o.Label)).ToList();
        combo.SelectedValue = current;
        combo.SelectionChanged += (_, _) =>
        {
            if (combo.SelectedValue is T value)
            {
                set(value);
            }
        };
        return combo;
    }

    public sealed record ChoiceItem(object Value, string Label);

    public static Button Button(string caption, Action click, ButtonLook look = ButtonLook.Plain, string? glyph = null)
    {
        var button = new Button { Content = caption };
        button.SetResourceReference(FrameworkElement.StyleProperty, look == ButtonLook.Prominent ? "LayoutProminentButton" : "LayoutButton");
        if (look == ButtonLook.Destructive)
        {
            button.SetResourceReference(Control.ForegroundProperty, "LayoutDangerBrush");
        }

        if (glyph is not null)
        {
            var icon = Glyph(glyph, 13);
            icon.Margin = new Thickness(0, 0, 7, 0);
            button.Content = new StackPanel { Orientation = Orientation.Horizontal, Children = { icon, new TextBlock { Text = caption, VerticalAlignment = VerticalAlignment.Center } } };
            AutomationProperties.SetName(button, caption);
        }

        OnClick(button, caption, click);
        return button;
    }

    /// <summary>A button that is only an icon; its name is the tooltip.</summary>
    public static Button IconButton(string glyph, string name, Action click)
    {
        var button = new Button { Content = glyph, ToolTip = name, Width = 28 };
        button.SetResourceReference(FrameworkElement.StyleProperty, "LayoutIconButton");
        AutomationProperties.SetName(button, name);
        OnClick(button, name, click);
        return button;
    }

    private static void OnClick(Button button, string caption, Action click) => button.Click += (_, _) =>
    {
        try
        {
            click();
        }
        catch (Exception e)
        {
            Services.TaskFailures.ShowFailure(e, caption, Window.GetWindow(button));
        }
    };

    /// <summary>Buttons side by side, for the end of a row.</summary>
    public static StackPanel Buttons(params IEnumerable<UIElement> buttons)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var button in buttons)
        {
            if (row.Children.Count > 0)
            {
                ((FrameworkElement)button).Margin = new Thickness(8, 0, 0, 0);
            }

            row.Children.Add(button);
        }

        return row;
    }

    /// <summary>An explanation below a card.</summary>
    public static TextBlock Caption(string text)
    {
        var caption = Muted(text);
        caption.TextWrapping = TextWrapping.Wrap;
        caption.Margin = new Thickness(2, 8, 2, 0);
        return caption;
    }

    public static TextBlock Muted(string text, double size = 12)
    {
        var block = new TextBlock { Text = text, FontSize = size };
        block.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
        return block;
    }

    public static TextBlock Glyph(string glyph, double size = 16) => new()
    {
        Text = glyph,
        FontFamily = new FontFamily(Services.Glyphs.FontFamily),
        FontSize = size,
        VerticalAlignment = VerticalAlignment.Center,
    };

    /// <summary>What a page shows while it has nothing to list.</summary>
    public static StackPanel Empty(string glyph, string title, string text)
    {
        var icon = Glyph(glyph, 34);
        icon.HorizontalAlignment = HorizontalAlignment.Center;
        icon.Margin = new Thickness(0, 0, 0, 12);
        icon.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
        var caption = Muted(text, 13);
        caption.TextWrapping = TextWrapping.Wrap;
        caption.TextAlignment = TextAlignment.Center;
        caption.Margin = new Thickness(0, 6, 0, 0);
        return new StackPanel
        {
            MaxWidth = 400,
            HorizontalAlignment = HorizontalAlignment.Center,
            Children =
            {
                new Border { Height = 80 },
                icon,
                new TextBlock { Text = title, FontSize = 16, FontWeight = FontWeights.SemiBold, TextAlignment = TextAlignment.Center },
                caption,
                new Border { Height = 80 },
            },
        };
    }
}
