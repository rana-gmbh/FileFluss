// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Collections.Specialized;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Threading;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.Core.Transfers;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// Transfers and folder sizes below the panels of the Command layout (macOS <c>CommandDock</c>).
/// Always there, so nothing jumps when a transfer starts.
/// </summary>
public sealed class CommandDock : Border
{
    public const double RowHeight = 22;

    /// <summary>Rows beyond this scroll.</summary>
    private const int VisibleRows = 4;

    private readonly ItemsControl _transfers = List(typeof(DockTransferRow));
    private readonly ItemsControl _sizes = List(typeof(FolderSizeRow));
    private readonly TextBlock _noTransfers = Note("Nothing is being transferred.");
    private readonly TextBlock _noSizes = Note("No folder sizes");
    private readonly ScrollViewer _transfersScroller;
    private readonly ScrollViewer _sizesScroller;
    private readonly Button _clear = new() { VerticalAlignment = VerticalAlignment.Center };
    private MainViewModel? _main;
    private bool _queued;

    public CommandDock()
    {
        BorderThickness = new Thickness(0, 1, 0, 1);
        SetResourceReference(BorderBrushProperty, "LayoutLineBrush");
        SetResourceReference(BackgroundProperty, "LayoutToolbarBrush");

        _clear.SetResourceReference(StyleProperty, "LayoutTextButton");
        _clear.SetLocalized(ContentControl.ContentProperty, "Clear Finished");
        _clear.SetLocalized(ToolTipProperty, "Remove transfers that have finished. Running transfers are left alone.");
        _clear.Click += (_, _) => _main?.Transfers.ClearFinished();
        _transfersScroller = Scroller(_transfers, _noTransfers);
        _sizesScroller = Scroller(_sizes, _noSizes);

        var line = new Border { Width = 1 };
        line.SetResourceReference(BackgroundProperty, "LayoutLineBrush");
        var sizes = Column("Folder Sizes", null, _sizesScroller);
        sizes.Width = 230;
        var row = new Grid
        {
            ColumnDefinitions =
            {
                new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) },
                new ColumnDefinition { Width = GridLength.Auto },
                new ColumnDefinition { Width = GridLength.Auto },
            },
            Children = { Column("Transfers", _clear, _transfersScroller), line, sizes },
        };
        Grid.SetColumn(line, 1);
        Grid.SetColumn(sizes, 2);
        Child = row;
        IsVisibleChanged += (_, _) => Queue();
    }

    public void Attach(MainViewModel main)
    {
        _main = main;
        main.Transfers.All.CollectionChanged += OnListChanged;
        main.LeftSidebar.FolderSizes.CollectionChanged += OnListChanged;
        main.RightSidebar.FolderSizes.CollectionChanged += OnListChanged;

        // Whether one has finished says the center's own notice, raised after the list's.
        main.Transfers.TransferCompleted += (_, _) => Queue();
        Queue();
    }

    private void OnListChanged(object? sender, NotifyCollectionChangedEventArgs e) => Queue();

    /// <summary>Several changes in a row, such as "Clear Finished", make one update; none while another layout is on screen.</summary>
    private void Queue()
    {
        if (_queued || !IsVisible)
        {
            return;
        }

        _queued = true;
        Dispatcher.BeginInvoke(DispatcherPriority.DataBind, () =>
        {
            _queued = false;
            Update();
        });
    }

    private void Update()
    {
        if (_main is not { } main)
        {
            return;
        }

        List<TransferProgress> transfers = [.. main.Transfers.All];
        List<FolderSizeEntry> sizes = [.. main.LeftSidebar.FolderSizes, .. main.RightSidebar.FolderSizes];
        Show(_transfers, _noTransfers, transfers);
        Show(_sizes, _noSizes, sizes);
        _clear.Visibility = main.Transfers.HasFinished ? Visibility.Visible : Visibility.Hidden;

        // Both columns as high as the longer list.
        _transfersScroller.Height = _sizesScroller.Height = Math.Clamp(Math.Max(transfers.Count, sizes.Count), 1, VisibleRows) * RowHeight;

        static void Show<T>(ItemsControl list, TextBlock note, List<T> items)
        {
            if (list.ItemsSource is not List<T> shown || !shown.SequenceEqual(items))
            {
                list.ItemsSource = items;
            }

            note.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    // MARK: - Pieces

    private static StackPanel Column(string title, Button? action, ScrollViewer content)
    {
        var caption = new TextBlock { VerticalAlignment = VerticalAlignment.Center };
        caption.SetResourceReference(StyleProperty, "LayoutGroupTitle");
        caption.SetLocalized(TextBlock.TextProperty, title);
        var header = new DockPanel { Height = 18, Margin = new Thickness(0, 0, 0, 2) };
        if (action is not null)
        {
            DockPanel.SetDock(action, Dock.Right);
            header.Children.Add(action);
        }

        header.Children.Add(caption);
        return new StackPanel { Margin = new Thickness(12, 7, 12, 5), Children = { header, content } };
    }

    private static ScrollViewer Scroller(ItemsControl list, TextBlock note) => new()
    {
        Height = RowHeight,
        Focusable = false,
        VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
        HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        Content = new StackPanel { Children = { note, list } },
    };

    private static ItemsControl List(Type row) => new()
    {
        Focusable = false,
        ItemTemplate = new DataTemplate { VisualTree = new FrameworkElementFactory(row) },
    };

    private static TextBlock Note(string key)
    {
        var note = new TextBlock { FontSize = 12, Height = RowHeight, Padding = new Thickness(0, 3, 0, 0), TextTrimming = TextTrimming.CharacterEllipsis };
        note.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
        note.SetLocalized(TextBlock.TextProperty, key);
        return note;
    }
}
