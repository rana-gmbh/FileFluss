// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;
using static FileFluss.Core.Localization;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// Switches the main window between its layouts (macOS <c>LayoutSwitcher</c>). Stands in the
/// toolbar beside the navigation buttons, unless turned off in Settings → Appearance.
/// </summary>
public sealed class LayoutSwitcher : Decorator
{
    private static readonly MainWindowLayout[] Layouts = Enum.GetValues<MainWindowLayout>();

    private readonly SegmentedSwitch _switch = new() { KeepsFocus = true };
    private AppSettings? _settings;

    public LayoutSwitcher()
    {
        Child = _switch;
        _switch.Chosen += (_, _) => _settings!.MainWindowLayout = Layouts[_switch.Selected];
        SetNames();
        Localization.LanguageChanged += (_, _) => SetNames();
    }

    public void Attach(AppSettings settings)
    {
        _settings = settings;
        settings.PropertyChanged += OnSettingsChanged;
        ShowLayout();
    }

    private void OnSettingsChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is nameof(AppSettings.MainWindowLayout))
        {
            ShowLayout();
        }
    }

    private void ShowLayout() => _switch.Selected = Array.IndexOf(Layouts, _settings!.MainWindowLayout);

    private void SetNames() => _switch.SetOptions(
        [.. Layouts.Select(l => L(l.DisplayName()))],
        [.. Layouts.Select(l => new LayoutIcon(l))],
        [.. Layouts.Select(l => L(l.Summary()))]);
}

/// <summary>
/// The window in outline, with the parts filled in that set its layout apart: the sidebars, the
/// buttons between the panels, the bar below. The figures are the Mac app's. Takes the colour of
/// the text around it.
/// </summary>
public sealed class LayoutIcon : FrameworkElement
{
    public static readonly DependencyProperty ForegroundProperty = TextElement.ForegroundProperty.AddOwner(
        typeof(LayoutIcon),
        new FrameworkPropertyMetadata(Brushes.Black, FrameworkPropertyMetadataOptions.AffectsRender | FrameworkPropertyMetadataOptions.Inherits));

    private readonly Rect[] _parts;

    public LayoutIcon(MainWindowLayout layout)
    {
        Width = 18;
        Height = 14;
        IsHitTestVisible = false;
        _parts = layout switch
        {
            MainWindowLayout.Bridge => [new(0, 0, 4, 14), new(9.7, 3, 2, 2), new(9.7, 6, 2, 2), new(9.7, 9, 2, 2)],
            MainWindowLayout.Command => [new(8.4, 0, 1.2, 10), new(0, 10, 18, 4)],
            _ => [new(0, 0, 4, 14), new(14, 0, 4, 14), new(8.4, 0, 1.2, 14)],
        };
    }

    public Brush Foreground
    {
        get => (Brush)GetValue(ForegroundProperty);
        set => SetValue(ForegroundProperty, value);
    }

    protected override void OnRender(DrawingContext drawingContext)
    {
        // Nothing beyond the window's round corners.
        drawingContext.PushClip(new RectangleGeometry(new Rect(0, 0, 18, 14), 3, 3));
        drawingContext.DrawRoundedRectangle(null, new Pen(Foreground, 1.2), new Rect(0.6, 0.6, 16.8, 12.8), 2.4, 2.4);
        foreach (var part in _parts)
        {
            drawingContext.DrawRectangle(Foreground, null, part);
        }

        drawingContext.Pop();
    }
}
