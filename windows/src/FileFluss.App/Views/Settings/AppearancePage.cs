// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using FileFluss.App.Services;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;
using static FileFluss.App.Views.Settings.SettingsKit;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Settings;

/// <summary>
/// Settings → Appearance: which layout the main window has, and what its sidebars show
/// (macOS <c>AppearanceSettingsView</c>).
/// </summary>
internal sealed class AppearancePage : StackPanel
{
    private readonly AppSettings _settings;
    private readonly Dictionary<MainWindowLayout, RadioButton> _choices = [];
    private readonly StackPanel _sidebars;
    private readonly TextBlock _sidebarCaption = Caption(string.Empty);

    public AppearancePage(AppSettings settings)
    {
        _settings = settings;

        var choices = new UniformGrid { Rows = 1, Margin = new Thickness(-9, 0, -9, 0) };
        foreach (var layout in Enum.GetValues<MainWindowLayout>())
        {
            choices.Children.Add(_choices[layout] = Choice(layout));
        }

        var title = Heading(L("Main window layout"));
        title.Margin = new Thickness(0, 0, 0, 8);
        Children.Add(title);
        Children.Add(choices);
        Children.Add(Caption(L("The change applies right away. Open folders and running transfers stay as they are.")));
        var switcher = Card(Toggle(
            L("Show layout switcher in the main window"),
            settings.ShowLayoutSwitcher,
            v => settings.ShowLayoutSwitcher = v,
            L("Three icons beside Back and Forward, in place of the title.")));
        switcher.Margin = new Thickness(0, 14, 0, 0);
        Children.Add(switcher);

        _sidebars = Group(L("Sidebars"),
        [
            Toggle(L("Show \"Add Cloud Account\" in sidebars"), settings.ShowSidebarAddAccount, v => settings.ShowSidebarAddAccount = v),
            Toggle(L("Show transfers in sidebars"), settings.ShowSidebarTransfers, v => settings.ShowSidebarTransfers = v),
            Toggle(L("Show calculated folder sizes in sidebars"), settings.ShowSidebarFolderSizes, v => settings.ShowSidebarFolderSizes = v),
        ]);
        _sidebars.Margin = new Thickness(0, 24, 0, 0);
        Children.Add(_sidebars);
        _sidebarCaption.Margin = new Thickness(2, 8, 2, 24);
        Children.Add(_sidebarCaption);
        ShowSidebarSettings();

        // The main window's toolbar changes the layout too, while this page is open.
        Loaded += (_, _) =>
        {
            settings.PropertyChanged += OnSettingsChanged;
            ShowLayout();
        };
        Unloaded += (_, _) => settings.PropertyChanged -= OnSettingsChanged;
    }

    private void OnSettingsChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppSettings.MainWindowLayout))
        {
            ShowLayout();
        }
    }

    private void ShowLayout()
    {
        _choices[_settings.MainWindowLayout].IsChecked = true;
        ShowSidebarSettings();
    }

    /// <summary>A layout to pick: a small picture of it, its name and what sets it apart.</summary>
    private RadioButton Choice(MainWindowLayout layout)
    {
        // The default's note goes below the name where both don't fit side by side.
        var name = new WrapPanel();
        name.Children.Add(new TextBlock { Text = L(layout.DisplayName()), FontSize = 13, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 7, 0) });
        if (layout == default)
        {
            var note = Muted(L("Default"));
            note.VerticalAlignment = VerticalAlignment.Bottom;
            name.Children.Add(note);
        }

        var summary = Muted(L(layout.Summary()));
        summary.TextWrapping = TextWrapping.Wrap;
        summary.Margin = new Thickness(0, 2, 0, 0);

        var choice = new RadioButton
        {
            GroupName = "MainWindowLayout",
            IsChecked = _settings.MainWindowLayout == layout,
            Margin = new Thickness(9, 0, 9, 0),
            VerticalAlignment = VerticalAlignment.Top,
            Tag = new LayoutPicture(layout),
            Content = new StackPanel { Children = { name, summary } },
        };
        choice.SetResourceReference(StyleProperty, "LayoutChoice");
        AutomationProperties.SetName(choice, L(layout.DisplayName()));
        AutomationProperties.SetHelpText(choice, L(layout.Summary()));
        choice.Checked += (_, _) =>
        {
            _settings.MainWindowLayout = layout;
            ShowSidebarSettings();
        };
        return choice;
    }

    private void ShowSidebarSettings()
    {
        var hasSidebars = _settings.MainWindowLayout.HasSidebars();
        _sidebars.IsEnabled = hasSidebars;
        _sidebars.Opacity = hasSidebars ? 1 : 0.5;
        _sidebarCaption.Text = hasSidebars
            ? L("Transfers are always available from the Transfers button in the toolbar.")
            : L("The Command layout has no sidebars. It always shows Add Account above the panels, and Transfers and Folder Sizes at the bottom.");
    }
}

/// <summary>A sketch of the main window in the layout's own colours, drawn on a grid of 216 × 134 and scaled to the width there is.</summary>
internal sealed class LayoutPicture : FrameworkElement
{
    private const double GridWidth = 216;
    private const double GridHeight = 134;
    private readonly MainWindowLayout _layout;

    public LayoutPicture(MainWindowLayout layout)
    {
        _layout = layout;

        // Not a resource of the window: the picture shows a layout other than the window's own.
        Loaded += (_, _) => ThemeBrushes.Changed += OnThemeChanged;
        Unloaded += (_, _) => ThemeBrushes.Changed -= OnThemeChanged;
    }

    private void OnThemeChanged(object? sender, EventArgs e) => InvalidateVisual();

    protected override Size MeasureOverride(Size availableSize)
    {
        var width = double.IsInfinity(availableSize.Width) ? GridWidth : availableSize.Width;
        return new Size(width, width * GridHeight / GridWidth);
    }

    protected override Size ArrangeOverride(Size finalSize) => new(finalSize.Width, finalSize.Width * GridHeight / GridWidth);

    protected override void OnRender(DrawingContext drawingContext)
    {
        if (RenderSize.Width <= 0)
        {
            return;
        }

        var frame = new Rect(RenderSize);
        drawingContext.PushClip(new RectangleGeometry(frame, 9, 9));
        drawingContext.PushTransform(new ScaleTransform(RenderSize.Width / GridWidth, RenderSize.Width / GridWidth));
        Draw(new Sketch(drawingContext, LayoutPalette.For(_layout), ThemeBrushes.IsDark));
        drawingContext.Pop();
        drawingContext.Pop();

        var line = LayoutPalette.For(default(MainWindowLayout)).Line.For(ThemeBrushes.IsDark);
        frame.Inflate(-0.5, -0.5);
        drawingContext.DrawRoundedRectangle(null, new Pen(new SolidColorBrush(LayoutTheme.ToColor(line)), 1), frame, 8.5, 8.5);
    }

    /// <summary>The figures are the Mac app's (<c>LayoutPicture</c>); the window's buttons are Windows' own, at the right.</summary>
    private void Draw(Sketch s)
    {
        var p = s.Palette;
        s.Fill(0, 0, 216, 134, p.Window);
        s.Fill(0, 0, 216, 18, p.Toolbar);
        for (var button = 0; button < 3; button++)
        {
            s.Fill(193.5 + (button * 6.4), 7, 3.6, 3.6, p.Muted, 0.8);
        }

        switch (_layout)
        {
            case MainWindowLayout.Bridge:
                s.Bar(140, 6, 45, height: 6);
                s.Fill(6, 22, 30, 6.4, p.Segment, 1.8);
                s.Fill(6, 22, 15, 6.4, p.Button, 1.8);
                double[] entries = [35, 42.5, 50, 57.5, 72.5, 80, 87.5, 102.5, 110];
                for (var row = 0; row < entries.Length; row++)
                {
                    s.Bar(6.5, entries[row], row % 3 == 2 ? 19 : 26, height: 2.4);
                }

                s.Fill(41, 21, 69, 107, p.Panel, 4);
                s.Fill(137, 21, 73, 107, p.Panel, 4);
                s.Bar(47, 25.5, 32, height: 4);
                s.Bar(143, 25.5, 26, height: 4);
                s.Files(48.5, 39.5, 60, 9, selected: 2);
                s.Files(144, 39.5, 65, 7);
                for (var row = 0; row < 5; row++)
                {
                    s.Fill(115, 30 + (row * 18), 17, 13.4, row == 0 ? p.Button : p.Panel, 3);
                }

                break;
            case MainWindowLayout.Command:
                s.Bar(140, 6, 45, height: 6);
                s.Fill(0, 18, 216, 15.5, p.Toolbar);
                s.Fill(0, 33.5, 216, 81, p.Panel);
                foreach (var (start, chosen) in new[] { (6.5, 1), (114.0, 2) })
                {
                    for (var tile = 0; tile < 6; tile++)
                    {
                        s.Fill(start + (tile * 14), 20.5, 10.6, 10.6, tile == chosen ? p.Button : p.Track, 2.6);
                    }
                }

                s.Fill(107.4, 18, 0.7, 96.5, p.Line);
                s.Files(9, 42, 97, 7, selected: 2);
                s.Files(116.5, 42, 97, 6);
                for (var button = 0; button < 6; button++)
                {
                    s.Fill(7 + (button * 34.2), 119.5, 29, 8.6, button == 1 ? p.Button : p.Panel, 1.8);
                }

                break;
            default:
                s.Bar(82, 6, 17, height: 6);
                s.Bar(102.5, 6, 17, height: 6);
                s.Bar(140, 6, 45, height: 6);
                s.Fill(0, 18, 33, 116, p.Sidebar);
                s.Fill(183, 18, 33, 116, p.Sidebar);
                s.Sidebar(6.5, chosen: 2);
                s.Sidebar(189);
                s.Fill(33, 18, 0.7, 116, p.Line);
                s.Fill(108, 18, 0.7, 116, p.Line);
                s.Fill(182.6, 18, 0.7, 116, p.Line);
                s.Fill(0, 17.5, 216, 0.7, p.Line);
                s.Bar(39.5, 23, 32, height: 4);
                s.Bar(115, 23, 26, height: 4);
                s.Files(40.5, 37.5, 67, 9, selected: 2);
                s.Files(115.5, 37.5, 65, 7);
                break;
        }
    }

    private sealed class Sketch(DrawingContext context, LayoutPalette palette, bool dark)
    {
        private readonly Dictionary<uint, SolidColorBrush> _brushes = [];

        public LayoutPalette Palette => palette;

        public void Fill(double x, double y, double width, double height, ColorPair color, double radius = 0)
        {
            var rgb = color.For(dark);
            if (!_brushes.TryGetValue(rgb, out var brush))
            {
                _brushes[rgb] = brush = new SolidColorBrush(LayoutTheme.ToColor(rgb));
                brush.Freeze();
            }

            context.DrawRoundedRectangle(brush, null, new Rect(x, y, width, height), radius, radius);
        }

        /// <summary>A name, a line of text, a button: a bar.</summary>
        public void Bar(double x, double y, double width, ColorPair? color = null, double height = 3) => Fill(x, y, width, height, color ?? palette.Track, 1.5);

        public void Files(double x, double y, double width, int count, int? selected = null)
        {
            double[] lengths = [0.55, 0.75, 0.72, 0.55, 0.75, 0.75, 0.55, 0.75, 0.72];
            for (var row = 0; row < count; row++)
            {
                var top = y + (row * 9.6);
                var isSelected = row == selected;
                if (isSelected)
                {
                    Fill(x - 3, top - 2.8, width, 8.8, palette.Button, 1.5);
                }

                Fill(x, top - 0.3, 4.2, 3.8, isSelected ? palette.OnButton : palette.Accent, 0.8);
                Bar(x + 7.6, top, (width - 14) * lengths[row], isSelected ? palette.OnButton : null, 2.6);
            }
        }

        public void Sidebar(double x, int? chosen = null)
        {
            double[] entries = [24, 31.5, 39, 46.5, 61.5, 69, 76.5, 91.5, 99, 106.5];
            for (var row = 0; row < entries.Length; row++)
            {
                Bar(x, entries[row], row % 3 == 1 ? 14 : 19, row == chosen ? palette.Accent : null, 2.4);
            }
        }
    }
}
