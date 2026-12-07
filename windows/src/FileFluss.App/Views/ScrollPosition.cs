// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Threading;

namespace FileFluss.App.Views;

/// <summary>
/// A list's vertical scroll position, taken before its items are swapped and put back after:
/// a new <c>ItemsSource</c> otherwise sends the list back to the top while the user reads.
/// </summary>
internal readonly struct ScrollPosition
{
    private readonly ScrollViewer? _scroller;
    private readonly double _offset;

    private ScrollPosition(ScrollViewer? scroller, double offset)
    {
        _scroller = scroller;
        _offset = offset;
    }

    /// <summary>Where <paramref name="list"/> is scrolled to now.</summary>
    public static ScrollPosition Of(ItemsControl list)
    {
        var scroller = FindDescendant<ScrollViewer>(list);
        return new ScrollPosition(scroller, scroller?.VerticalOffset ?? 0);
    }

    /// <summary>Scrolls back once the new items are laid out (offsets past the end clamp to it).</summary>
    public void Restore()
    {
        if (_scroller is not { } scroller || _offset <= 0)
        {
            return;
        }

        var offset = _offset;
        scroller.Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () => scroller.ScrollToVerticalOffset(offset));
    }

    private static T? FindDescendant<T>(DependencyObject root)
        where T : DependencyObject
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T match)
            {
                return match;
            }

            if (FindDescendant<T>(child) is { } nested)
            {
                return nested;
            }
        }

        return null;
    }
}
