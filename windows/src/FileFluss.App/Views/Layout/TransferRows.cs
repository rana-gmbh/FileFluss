// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.App.Views.Dialogs;
using FileFluss.Core.Models;
using FileFluss.Core.Transfers;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// A transfer on screen: what it does, how far it is, and what can be done about it. The same
/// row appears in a sidebar, in the toolbar's drop-down and below the panels of the Command
/// layout. Its data context is the <see cref="TransferProgress"/>; it listens to it only while
/// it is on screen.
/// </summary>
public abstract class TransferRowBase : Border
{
    private TransferProgress? _observed;
    private int _queued;

    protected TransferRowBase()
    {
        Bar = new MeterBar();
        Details = TextButton();
        Details.SetLocalized(ContentControl.ContentProperty, "Details");
        Details.SetLocalized(ToolTipProperty, "Show the current file, speed and per-file progress");
        Details.Click += (_, _) => ShowDetails();
        End = TextButton();
        End.Click += (_, _) => EndOrRemove();
        Loaded += (_, _) =>
        {
            Observe(DataContext as TransferProgress);

            // A finished transfer reports nothing more that would renew its texts.
            LanguageChanged -= OnLanguageChanged;
            LanguageChanged += OnLanguageChanged;
        };
        Unloaded += (_, _) =>
        {
            Observe(null);
            LanguageChanged -= OnLanguageChanged;
        };
        DataContextChanged += (_, _) =>
        {
            if (IsLoaded)
            {
                Observe(DataContext as TransferProgress);
            }
        };
    }

    protected MeterBar Bar { get; }

    protected Button Details { get; }

    /// <summary>Cancels a running transfer, after a question, or takes a finished one off the list.</summary>
    protected Button End { get; }

    protected static TextBlock Text(double size, bool muted = false)
    {
        var text = new TextBlock { FontSize = size, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        System.Windows.Documents.Typography.SetNumeralAlignment(text, FontNumeralAlignment.Tabular);
        text.SetResourceReference(TextBlock.ForegroundProperty, muted ? "LayoutMutedBrush" : "LayoutInkBrush");
        return text;
    }

    private static Button TextButton()
    {
        var button = new Button { VerticalAlignment = VerticalAlignment.Center };
        button.SetResourceReference(StyleProperty, "LayoutTextButton");
        return button;
    }

    protected abstract void Show(TransferProgress transfer);

    protected void ShowDetails()
    {
        if (DataContext is TransferProgress transfer)
        {
            TransferDetailsWindow.Show(Window.GetWindow(this), transfer);
        }
    }

    private void EndOrRemove()
    {
        if (DataContext is not TransferProgress transfer)
        {
            return;
        }

        if (!transfer.IsRunning)
        {
            AppServices.Current.Transfers.Remove(transfer);
        }
        else if (MessageDialog.Confirm(Window.GetWindow(this), L("Cancel Transfer"),
                     L("Files already transferred will remain. Any partial file currently in flight will be discarded."), L("Cancel Transfer"), destructive: true))
        {
            transfer.Cancel();
        }
    }

    private void OnLanguageChanged(object? sender, EventArgs e) => Update();

    private void Observe(TransferProgress? transfer)
    {
        if (_observed is not null)
        {
            _observed.PropertyChanged -= OnTransferChanged;
        }

        _observed = transfer;
        if (transfer is not null)
        {
            transfer.PropertyChanged += OnTransferChanged;
            Update();
        }
    }

    // Raised on the transfer's thread too (it completes there): updates are queued, and one
    // already queued covers the rest.
    private void OnTransferChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (Interlocked.Exchange(ref _queued, 1) == 0)
        {
            Dispatcher.BeginInvoke(() =>
            {
                Interlocked.Exchange(ref _queued, 0);
                Update();
            });
        }
    }

    private void Update()
    {
        if (_observed is not { } transfer)
        {
            return;
        }

        Bar.Fraction = transfer.Fraction;

        // How a finished transfer went, at a glance: part of it got through, or nothing did.
        Bar.SetResourceReference(MeterBar.FillProperty,
            !transfer.IsComplete ? "LayoutProgressBrush"
            : !transfer.HasErrors ? "LayoutGoodBrush"
            : transfer.HasPartialSuccess ? "LayoutWarningBrush" : "LayoutDangerBrush");
        End.Content = transfer.IsRunning ? L("Cancel") : L("Remove");
        End.ToolTip = transfer.IsRunning ? L("Cancel this transfer") : L("Remove from List");
        End.Visibility = transfer is { IsRunning: true, IsCancelled: true } ? Visibility.Hidden : Visibility.Visible;
        Show(transfer);
    }
}

/// <summary>The row of a sidebar and of the toolbar's drop-down.</summary>
public sealed class TransferRow : TransferRowBase
{
    private readonly TextBlock _status = Text(12);
    private readonly TextBlock _percent = Text(12);
    private readonly TextBlock _file = Text(11, muted: true);
    private readonly TextBlock _detail = Text(11, muted: true);
    private readonly TextBlock _panel = Text(11, muted: true);

    public TransferRow()
    {
        DockPanel.SetDock(_percent, Dock.Right);
        _percent.Margin = new Thickness(6, 0, 0, 0);
        _panel.Visibility = Visibility.Collapsed;
        _file.Margin = _detail.Margin = new Thickness(0, 2, 0, 0);
        Bar.Margin = new Thickness(0, 5, 0, 3);
        DockPanel.SetDock(End, Dock.Right);
        Details.HorizontalAlignment = HorizontalAlignment.Left;
        Child = new StackPanel
        {
            Children =
            {
                _panel,
                new DockPanel { Children = { _percent, _status } },
                Bar,
                _file,
                _detail,
                new DockPanel { Margin = new Thickness(0, 1, 0, 0), Children = { End, Details } },
            },
        };
    }

    /// <summary>Says which panel the transfer belongs to, where both panels' stand in one list.</summary>
    public bool ShowsPanel
    {
        get => _panel.Visibility == Visibility.Visible;
        set => _panel.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    protected override void Show(TransferProgress transfer)
    {
        _panel.Text = transfer.Panel == PanelSide.Left ? L("Left panel") : L("Right panel");
        _status.Text = transfer.StatusText;
        _status.ToolTip = transfer.StatusText;
        _percent.Text = transfer.PercentText;
        Line(_file, transfer.IsComplete ? null : transfer.CurrentFileName);
        Line(_detail, transfer.LiveDetailLine);

        static void Line(TextBlock line, string? text)
        {
            line.Text = text;
            line.ToolTip = text;
            line.Visibility = string.IsNullOrEmpty(text) ? Visibility.Collapsed : Visibility.Visible;
        }
    }
}

/// <summary>A transfer on one line, below the panels of the Command layout.</summary>
public sealed class DockTransferRow : TransferRowBase
{
    private const double DetailWidth = 224;
    private static readonly System.Windows.Media.FontFamily Figures = new System.Windows.Media.FontFamily("Cascadia Mono, Consolas");

    private readonly TextBlock _status = Text(12);
    private readonly TextBlock _panel = Text(12, muted: true);
    private readonly TextBlock _percent = Text(11.5);
    private readonly TextBlock _detail = Text(11.5, muted: true);

    public DockTransferRow()
    {
        Height = CommandDock.RowHeight;
        _percent.FontFamily = _detail.FontFamily = Figures;
        _percent.TextAlignment = TextAlignment.Right;
        _panel.Margin = new Thickness(5, 0, 0, 0);
        Bar.MaxWidth = 260;
        End.MinWidth = 56;
        End.HorizontalContentAlignment = HorizontalAlignment.Left;

        // The status as wide as it needs, the panel's name always whole beside it.
        var name = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            ColumnDefinitions = { new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) }, new ColumnDefinition { Width = GridLength.Auto } },
            Children = { _status, _panel },
        };
        Grid.SetColumn(_panel, 1);

        var row = new Grid();
        Add(name, new GridLength(3, GridUnitType.Star), 0);
        Add(Bar, new GridLength(2, GridUnitType.Star), 14);
        Add(_percent, new GridLength(44), 14);
        Add(_detail, new GridLength(DetailWidth), 14);
        Add(Details, GridLength.Auto, 14);
        Add(End, GridLength.Auto, 14);
        Child = row;

        // Speed and time left are the first to go where there isn't room for everything.
        var detail = row.ColumnDefinitions[Grid.GetColumn(_detail)];
        SizeChanged += (_, e) => detail.Width = new GridLength(e.NewSize.Width < 640 ? 0 : DetailWidth);

        void Add(FrameworkElement element, GridLength width, double gap)
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(gap) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
            Grid.SetColumn(element, row.ColumnDefinitions.Count - 1);
            row.Children.Add(element);
        }
    }

    protected override void Show(TransferProgress transfer)
    {
        _status.Text = transfer.StatusText;
        _panel.Text = $"→ {(transfer.Panel == PanelSide.Left ? L("Left panel") : L("Right panel"))}";
        ToolTip = string.IsNullOrEmpty(transfer.CurrentFileName) ? transfer.StatusText : transfer.CurrentFileName;
        _percent.Text = transfer.PercentText;
        _detail.Text = transfer.LiveDetailLine ?? transfer.MovedOfExpectedText ?? string.Empty;
    }
}

/// <summary>One calculated folder: name, size, and a way to take it off the list. Its data context is the <see cref="FolderSizeEntry"/>.</summary>
public sealed class FolderSizeRow : Border
{
    public FolderSizeRow()
    {
        Height = CommandDock.RowHeight;
        var glyph = new TextBlock { Text = Glyphs.Folder, FontSize = 12, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 7, 0) };
        glyph.SetResourceReference(TextBlock.FontFamilyProperty, "IconFont");
        glyph.SetResourceReference(TextBlock.ForegroundProperty, "LayoutMutedBrush");
        var remove = new Button { Content = Glyphs.Cancel, Width = 18, Height = 18, FontSize = 9, Margin = new Thickness(4, 0, 0, 0) };
        remove.SetResourceReference(StyleProperty, "LayoutIconButton");
        remove.SetLocalized(ToolTipProperty, "Remove from List");
        remove.SetLocalized(System.Windows.Automation.AutomationProperties.NameProperty, "Remove from List");
        remove.Click += (_, _) => (DataContext as FolderSizeEntry)?.Remove();
        var size = Label("LayoutMutedBrush", nameof(FolderSizeEntry.SizeText));
        size.Margin = new Thickness(6, 0, 0, 0);
        var name = Label("LayoutInkBrush", nameof(FolderSizeEntry.Name));
        name.SetBinding(ToolTipProperty, nameof(FolderSizeEntry.Name));
        DockPanel.SetDock(remove, Dock.Right);
        DockPanel.SetDock(size, Dock.Right);
        Child = new DockPanel { Children = { remove, size, glyph, name } };

        static TextBlock Label(string brush, string path)
        {
            var label = new TextBlock { FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
            label.SetResourceReference(TextBlock.ForegroundProperty, brush);
            label.SetBinding(TextBlock.TextProperty, path);
            return label;
        }
    }
}
