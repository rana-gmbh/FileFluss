// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using FileFluss.App.Services;
using FileFluss.App.Views.Layout;
using FileFluss.Core.Models;

namespace FileFluss.App.Views;

/// <summary>
/// The toolbar's Transfers drop-down: every transfer in both panels, running first, each with
/// its live line, Details and Cancel — reachable even when the sidebars are icon-only or
/// scrolled away (macOS 1.5).
/// </summary>
public static class TransfersPopup
{
    /// <summary>The list under <paramref name="anchor"/>. The caller adds it to the window's tree, whose colours it takes.</summary>
    public static Popup Create(TransferCenter transfers, ToggleButton anchor)
    {
        var title = new TextBlock { FontSize = 14, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };
        title.SetLocalized(TextBlock.TextProperty, "Transfers");
        var clear = new Button();
        clear.SetResourceReference(FrameworkElement.StyleProperty, "LayoutTextButton");
        clear.SetLocalized(ContentControl.ContentProperty, "Clear Finished");
        clear.SetLocalized(FrameworkElement.ToolTipProperty, "Remove transfers that have finished. Running transfers are left alone.");
        clear.Click += (_, _) => transfers.ClearFinished();
        DockPanel.SetDock(clear, Dock.Right);

        var nothing = Note(13, "LayoutInkBrush", "Nothing is being transferred.");
        var hint = Note(11.5, "LayoutMutedBrush", "Copies, moves, uploads and downloads show up here.");
        hint.Margin = new Thickness(0, 3, 0, 10);
        var empty = new StackPanel { Children = { nothing, hint } };
        var list = new StackPanel();
        var body = new StackPanel
        {
            Margin = new Thickness(14, 10, 14, 4),
            Children =
            {
                new DockPanel { Margin = new Thickness(0, 0, 0, 8), Children = { clear, title } },
                empty,
                new ScrollViewer { Content = list, MaxHeight = 420, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            },
        };
        var card = new Border { Width = 360, Child = body };
        card.SetResourceReference(FrameworkElement.StyleProperty, "PopupCard");

        var popup = new Popup
        {
            Child = card,
            PlacementTarget = anchor,
            Placement = PlacementMode.Bottom,
            StaysOpen = false,
            AllowsTransparency = true,
        };

        void Rebuild()
        {
            // Which panel a transfer belongs to only matters when both have some.
            var showsPanel = transfers.For(PanelSide.Left).Any() && transfers.For(PanelSide.Right).Any();
            list.Children.Clear();
            foreach (var transfer in transfers.All)
            {
                list.Children.Add(new TransferRow { DataContext = transfer, ShowsPanel = showsPanel, Margin = new Thickness(0, 0, 0, 10) });
            }

            empty.Visibility = transfers.All.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            clear.Visibility = transfers.HasFinished ? Visibility.Visible : Visibility.Hidden;
        }

        void RebuildIfOpen()
        {
            if (popup.IsOpen)
            {
                Rebuild();
            }
        }

        transfers.All.CollectionChanged += (_, _) => RebuildIfOpen();

        // The list may be in order already, but there is something to clear now.
        transfers.TransferCompleted += (_, _) => RebuildIfOpen();
        popup.Opened += (_, _) => Rebuild();
        popup.Closed += (_, _) =>
        {
            anchor.IsChecked = false;

            // Rows listen to their transfers for as long as they are there.
            list.Children.Clear();
        };
        return popup;
    }

    private static TextBlock Note(double size, string brush, string key)
    {
        var note = new TextBlock { FontSize = size, TextWrapping = TextWrapping.Wrap };
        note.SetResourceReference(TextBlock.ForegroundProperty, brush);
        note.SetLocalized(TextBlock.TextProperty, key);
        return note;
    }
}
