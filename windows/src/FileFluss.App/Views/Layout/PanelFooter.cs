// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// Lays out a file panel's status line (macOS <c>PanelFooter</c>): listing, separator and selection
/// at the left, then the usage meter and its text at the right. In a narrow panel the counts
/// matter more: the usage text goes first, then the listing is shortened. The meter stays; the
/// whole line is in the tooltip. Expects exactly these five children, in this order.
/// </summary>
public sealed class PanelFooter : Panel
{
    private const double Gap = 14;
    private const double MeterGap = 8;

    private bool _showsUsageText;

    public PanelFooter() => ClipToBounds = true;

    protected override Size MeasureOverride(Size availableSize)
    {
        var unlimited = new Size(double.PositiveInfinity, availableSize.Height);
        foreach (UIElement child in InternalChildren)
        {
            child.Measure(unlimited);
        }

        var counts = WidthOf(0) + WidthOf(1) + WidthOf(2);
        var meter = WidthOf(3);
        var text = WidthOf(4);
        var usage = meter + (meter > 0 && text > 0 ? MeterGap : 0) + text;
        var total = counts + (usage > 0 ? Gap + usage : 0);
        _showsUsageText = total <= availableSize.Width;
        if (!_showsUsageText)
        {
            var room = Math.Max(0, availableSize.Width - (meter > 0 ? Gap + meter : 0));

            // All the room, not just the width it takes now: WPF measures a changed text with the
            // same limit again, and one that has grown would stay cut off.
            InternalChildren[2].Measure(new Size(room, availableSize.Height));
            InternalChildren[0].Measure(new Size(Math.Max(0, room - WidthOf(2) - WidthOf(1)), availableSize.Height));
        }

        var height = InternalChildren.Cast<UIElement>().Max(c => c.DesiredSize.Height);
        return new Size(double.IsInfinity(availableSize.Width) ? total : availableSize.Width, height);
    }

    protected override Size ArrangeOverride(Size finalSize)
    {
        var x = 0.0;
        for (var i = 0; i < 3; i++)
        {
            Place(i, x);
            x += WidthOf(i);
        }

        var right = finalSize.Width;
        if (_showsUsageText)
        {
            right -= WidthOf(4);
            Place(4, right);
            right -= WidthOf(3) > 0 ? MeterGap : 0;
        }
        else
        {
            // Out of the clipped area rather than collapsed: visibility can't change during layout.
            Place(4, finalSize.Width + 1);
        }

        Place(3, right - WidthOf(3));
        return finalSize;

        void Place(int index, double left)
        {
            var child = InternalChildren[index];
            child.Arrange(new Rect(left, (finalSize.Height - child.DesiredSize.Height) / 2, child.DesiredSize.Width, child.DesiredSize.Height));
        }
    }

    private double WidthOf(int index) => InternalChildren[index].DesiredSize.Width;
}
