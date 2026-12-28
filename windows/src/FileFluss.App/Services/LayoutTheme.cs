// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;

namespace FileFluss.App.Services;

/// <summary>
/// The colours of the main window's layout as brushes. The layout's own keys ("LayoutLineBrush",
/// "LayoutButtonBrush", …) are application resources; the main window additionally gets its own
/// versions of the theme's brushes, so everything in it — rows, captions, banners — takes the
/// layout's colours while other windows keep the Fluent theme's. Rebuilt when the layout or
/// Windows' theme changes. In high contrast the system's colours stay as they are.
/// </summary>
public static class LayoutTheme
{
    private static FrameworkElement? _mainWindow;
    private static ResourceDictionary? _themed;

    public static MainWindowLayout Layout { get; private set; }

    public static LayoutPalette Palette => LayoutPalette.For(Layout);

    /// <summary>The colour plain folders get, or null where they keep the one Windows gives them.</summary>
    public static Color? FolderTint { get; private set; }

    /// <summary>The colours changed: what draws with them outside of resource lookups has to follow.</summary>
    public static event EventHandler? Changed;

    /// <summary>Uses <paramref name="layout"/>'s colours in <paramref name="mainWindow"/> from now on.</summary>
    public static void Use(MainWindowLayout layout, FrameworkElement mainWindow)
    {
        if (_mainWindow is null)
        {
            ThemeBrushes.Changed += (_, _) => Apply();
        }

        _mainWindow = mainWindow;
        Layout = layout;
        Apply();
    }

    private static void Apply()
    {
        if (_mainWindow is not { } window || Application.Current is not { } application)
        {
            return;
        }

        var highContrast = SystemParameters.HighContrast;
        var dark = ThemeBrushes.IsDark;
        var palette = Palette;
        FolderTint = !highContrast && palette.FolderTint is { } tint ? ToColor(tint.For(dark)) : null;

        foreach (var (key, brush) in highContrast ? HighContrastBrushes() : LayoutBrushes(palette, dark))
        {
            application.Resources[key] = brush;
        }

        application.Resources["FigureText"] = FigureText(monospaced: Layout == MainWindowLayout.Command);

        _themed = Replace(window, _themed, highContrast ? [] : ThemeOverrides(palette, dark));
        Changed?.Invoke(null, EventArgs.Empty);
    }

    /// <summary>
    /// Gives a window of its own, Settings, the default layout's colours whatever the main
    /// window has: it would otherwise change its look while the user tries out the layouts in it.
    /// </summary>
    public static void UseDefaultIn(Window window)
    {
        ResourceDictionary? current = null;
        void Fill(object? sender, EventArgs e)
        {
            var dark = ThemeBrushes.IsDark;
            var palette = LayoutPalette.For(default);
            current = Replace(window, current, SystemParameters.HighContrast
                ? HighContrastBrushes()
                : LayoutBrushes(palette, dark).Concat(ThemeOverrides(palette, dark)));
        }

        Fill(null, EventArgs.Empty);
        Changed += Fill;
        window.Closed += (_, _) => Changed -= Fill;
    }

    /// <summary>One merged dictionary, swapped as a whole: a single resource change instead of thirty.</summary>
    private static ResourceDictionary Replace(FrameworkElement window, ResourceDictionary? old, IEnumerable<(string Key, SolidColorBrush Brush)> brushes)
    {
        var added = new ResourceDictionary();
        foreach (var (key, brush) in brushes)
        {
            added[key] = brush;
        }

        if (old is not null)
        {
            window.Resources.MergedDictionaries.Remove(old);
        }

        window.Resources.MergedDictionaries.Add(added);
        return added;
    }

    /// <summary>Every "Layout…Brush" key.</summary>
    private static IEnumerable<(string Key, SolidColorBrush Brush)> LayoutBrushes(LayoutPalette palette, bool dark)
    {
        (string, SolidColorBrush) Pair(string name, ColorPair color) => ($"Layout{name}Brush", Frozen(ToColor(color.For(dark))));
        yield return Pair("Window", palette.Window);
        yield return Pair("Toolbar", palette.Toolbar);
        yield return Pair("Sidebar", palette.Sidebar);
        yield return Pair("Panel", palette.Panel);
        yield return Pair("Header", palette.Header);
        yield return Pair("ActiveHeader", palette.ActiveHeader);
        yield return Pair("ColumnHeader", palette.ColumnHeader);
        yield return Pair("Line", palette.Line);
        yield return Pair("Ink", palette.Ink);
        yield return Pair("Muted", palette.Muted);
        yield return Pair("Accent", palette.Accent);
        yield return Pair("Button", palette.Button);
        yield return Pair("OnButton", palette.OnButton);
        yield return Pair("SidebarSelection", palette.SidebarSelection);
        yield return Pair("SidebarInactiveSelection", palette.SidebarInactiveSelection);
        yield return Pair("Control", palette.Control);
        yield return Pair("Segment", palette.Segment);
        yield return Pair("SegmentOn", palette.SegmentOn);
        yield return Pair("Progress", palette.Progress);
        yield return Pair("Track", palette.Track);
        yield return Pair("Good", palette.Good);
        yield return Pair("Warning", palette.Warning);
        yield return Pair("Danger", LayoutPalette.Danger);
        yield return ("LayoutHoverBrush", Shade(palette.Ink.For(dark), 0x12));
        yield return ("LayoutPressedBrush", Shade(palette.Ink.For(dark), 0x24));
        yield return ("LayoutDropBrush", Shade(palette.Accent.For(dark), 0x33));
    }

    /// <summary>The theme's and FileFluss's general brushes in the layout's colours, for the main window alone.</summary>
    private static IEnumerable<(string Key, SolidColorBrush Brush)> ThemeOverrides(LayoutPalette palette, bool dark)
    {
        SolidColorBrush Of(ColorPair color) => Frozen(ToColor(color.For(dark)));
        yield return ("TextFillColorPrimaryBrush", Of(palette.Ink));
        yield return ("TextFillColorSecondaryBrush", Of(palette.Muted));
        yield return ("TextFillColorTertiaryBrush", Of(palette.Muted));
        yield return ("SolidBackgroundFillColorBaseBrush", Of(palette.Panel));
        yield return ("LayerFillColorDefaultBrush", Of(palette.Panel));
        yield return ("CardStrokeColorDefaultBrush", Of(palette.Line));
        yield return ("DividerStrokeColorDefaultBrush", Of(palette.Line));
        yield return ("SubtleFillColorSecondaryBrush", Shade(palette.Ink.For(dark), 0x12));
        yield return ("SubtleFillColorTertiaryBrush", Shade(palette.Ink.For(dark), 0x1E));
        yield return ("ListHeaderBrush", Of(palette.ColumnHeader));
        yield return ("RowSelectedBrush", Of(palette.Selection));
        yield return ("RowSelectedInactiveBrush", Of(palette.InactiveSelection));
        yield return ("RowFocusBrush", Shade(palette.Accent.For(dark), 0x80));
        yield return ("AccentTextBrush", Of(palette.Accent));
        yield return ("ActivePanelBrush", Of(palette.Accent));
        yield return ("DangerBrush", Of(LayoutPalette.Danger));

        // The prominent buttons of a panel's banners (Unlock, Sign In Again).
        yield return ("AccentFillColorDefaultBrush", Of(palette.Button));
        yield return ("AccentFillColorSecondaryBrush", Of(palette.Button));
        yield return ("AccentFillColorTertiaryBrush", Of(palette.Button));
        yield return ("TextOnAccentFillColorPrimaryBrush", Of(palette.OnButton));
        yield return ("AccentButtonBackground", Of(palette.Button));
        yield return ("AccentButtonBackgroundPointerOver", Of(palette.Button));
        yield return ("AccentButtonBackgroundPressed", Of(palette.Button));
        yield return ("AccentButtonForeground", Of(palette.OnButton));
        yield return ("AccentButtonForegroundPointerOver", Of(palette.OnButton));
        yield return ("AccentButtonForegroundPressed", Of(palette.OnButton));
        yield return ("ProgressBarForeground", Of(palette.Progress));
    }

    /// <summary>High contrast: the user's chosen system colours, and nothing told apart by a shade alone.</summary>
    private static IEnumerable<(string Key, SolidColorBrush Brush)> HighContrastBrushes()
    {
        var window = SystemColors.WindowColor;
        var text = SystemColors.WindowTextColor;
        var highlight = SystemColors.HighlightColor;
        foreach (var name in new[] { "Window", "Toolbar", "Sidebar", "Panel", "Header", "ActiveHeader", "ColumnHeader", "Control", "Segment", "Track" })
        {
            yield return ($"Layout{name}Brush", Frozen(window));
        }

        foreach (var name in new[] { "Line", "Ink", "Muted", "Good", "Warning", "Danger" })
        {
            yield return ($"Layout{name}Brush", Frozen(text));
        }

        foreach (var name in new[] { "Accent", "Button", "Progress" })
        {
            yield return ($"Layout{name}Brush", Frozen(highlight));
        }

        yield return ("LayoutOnButtonBrush", Frozen(SystemColors.HighlightTextColor));
        foreach (var name in new[] { "SidebarSelection", "SidebarInactiveSelection", "SegmentOn", "Drop", "Pressed" })
        {
            yield return ($"Layout{name}Brush", Frozen(Color.FromArgb(0x55, highlight.R, highlight.G, highlight.B)));
        }

        yield return ("LayoutHoverBrush", Frozen(Color.FromArgb(0x30, highlight.R, highlight.G, highlight.B)));
    }

    /// <summary>Dates and sizes line up in the Command layout, as in a terminal's file manager.</summary>
    private static Style FigureText(bool monospaced)
    {
        var style = new Style(typeof(TextBlock));
        style.Setters.Add(new Setter(TextBlock.ForegroundProperty, new DynamicResourceExtension("TextFillColorSecondaryBrush")));
        if (monospaced)
        {
            style.Setters.Add(new Setter(TextBlock.FontFamilyProperty, new FontFamily("Cascadia Mono, Consolas")));
            style.Setters.Add(new Setter(TextBlock.FontSizeProperty, 12.0));
        }

        style.Seal();
        return style;
    }

    public static Color ToColor(uint rgb) => Color.FromRgb((byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);

    private static SolidColorBrush Shade(uint rgb, byte alpha)
        => Frozen(Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));

    private static SolidColorBrush Frozen(Color color)
    {
        var brush = new SolidColorBrush(color);
        brush.Freeze();
        return brush;
    }
}
