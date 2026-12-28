// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// A row or column of exclusive choices, one of them raised (macOS <c>SegmentedSwitch</c>).
/// Radio buttons underneath, so the keyboard and screen readers know it as one group.
/// </summary>
public sealed class SegmentedSwitch : Border
{
    private readonly UniformGrid _segments = new();
    private readonly string _group = Guid.NewGuid().ToString("N");
    private int _selected = -1;
    private bool _updating;

    public SegmentedSwitch()
    {
        CornerRadius = new CornerRadius(7);
        Padding = new Thickness(2);
        SetResourceReference(BackgroundProperty, "LayoutSegmentBrush");
        Child = _segments;
        Orientation = Orientation.Horizontal;
    }

    /// <summary>The user chose another segment.</summary>
    public event EventHandler? Chosen;

    public Orientation Orientation
    {
        get => _segments.Rows == 1 ? Orientation.Horizontal : Orientation.Vertical;
        set => (_segments.Rows, _segments.Columns) = value == Orientation.Horizontal ? (1, 0) : (0, 1);
    }

    /// <summary>The chosen segment in the accent colour, for the switch that says which panel something acts on.</summary>
    public bool Prominent { get; set; }

    /// <summary>A click leaves the keyboard focus where it was, such as in the file list.</summary>
    public bool KeepsFocus { get; set; }

    public int Selected
    {
        get => _selected;
        set
        {
            if (_selected == value)
            {
                return;
            }

            _selected = value;
            _updating = true;
            for (var i = 0; i < _segments.Children.Count; i++)
            {
                ((RadioButton)_segments.Children[i]).IsChecked = i == value;
            }

            _updating = false;
        }
    }

    /// <summary>The choices, already translated; <paramref name="glyphs"/> stand in for the names where there is no room.</summary>
    public void SetOptions(IReadOnlyList<string> names, IReadOnlyList<string>? glyphs = null)
    {
        _updating = true;
        _segments.Children.Clear();
        for (var i = 0; i < names.Count; i++)
        {
            var index = i;
            var segment = new RadioButton { Content = glyphs?[i] ?? names[i], GroupName = _group, IsChecked = i == _selected, Focusable = !KeepsFocus };
            segment.SetResourceReference(StyleProperty, Prominent ? "ProminentSegment" : "Segment");
            if (glyphs is not null)
            {
                segment.SetResourceReference(Control.FontFamilyProperty, "IconFont");
                segment.Padding = new Thickness(0);
                segment.ToolTip = names[i];
            }

            AutomationProperties.SetName(segment, names[i]);

            // Checked, not Click: a screen reader selects without a click.
            segment.Checked += (_, _) => OnChecked(index);
            _segments.Children.Add(segment);
        }

        _updating = false;
    }

    private void OnChecked(int index)
    {
        if (_updating || index == _selected)
        {
            return;
        }

        _selected = index;
        Chosen?.Invoke(this, EventArgs.Empty);
    }
}
