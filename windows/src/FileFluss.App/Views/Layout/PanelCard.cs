// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Markup;
using System.Windows.Media;
using FileFluss.App.ViewModels;
using FileFluss.Core.Models;

namespace FileFluss.App.Views.Layout;

/// <summary>
/// The frame around a file panel: a card of its own in the Bridge layout, a plain area in the
/// others, with the sources in a strip above it in the Command layout. The panel stays the same
/// one through a change of layout, and with it its scroll position and selection.
/// </summary>
[ContentProperty(nameof(Body))]
public sealed class PanelCard : Border
{
    private const double Radius = 10;

    private readonly Grid _content = new()
    {
        RowDefinitions = { new RowDefinition { Height = GridLength.Auto }, new RowDefinition() },
    };

    private readonly Border _accentLine = new() { Height = 2, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, SnapsToDevicePixels = true };
    private readonly Border _frame = new() { CornerRadius = new CornerRadius(Radius), IsHitTestVisible = false };
    private UIElement? _body;
    private MainViewModel? _main;
    private PanelSide _side;
    private SourceStrip? _strip;
    private MainWindowLayout _layout;
    private bool _isActive;
    private bool _isSingle;

    public PanelCard()
    {
        SetResourceReference(BackgroundProperty, "LayoutPanelBrush");
        _accentLine.SetResourceReference(BackgroundProperty, "LayoutAccentBrush");
        Child = new Grid { Children = { _content, _accentLine, _frame } };
        _content.SizeChanged += (_, _) => ClipToCorners();
    }

    public UIElement? Body
    {
        get => _body;
        set
        {
            if (_body is not null)
            {
                _content.Children.Remove(_body);
            }

            _body = value;
            if (value is not null)
            {
                Grid.SetRow(value, 1);
                _content.Children.Add(value);
            }
        }
    }

    public void Attach(MainViewModel main, PanelSide side)
    {
        _main = main;
        _side = side;
    }

    public void ApplyLayout(MainWindowLayout layout)
    {
        _layout = layout;
        CornerRadius = new CornerRadius(layout == MainWindowLayout.Bridge ? Radius : 0);
        ClipToCorners();

        // Made when the layout is first used: most people never see it.
        if (layout == MainWindowLayout.Command && _strip is null)
        {
            _strip = new SourceStrip(_main!, _side);
            _content.Children.Add(_strip);
        }

        if (_strip is not null)
        {
            _strip.Visibility = layout == MainWindowLayout.Command ? Visibility.Visible : Visibility.Collapsed;
        }

        ShowActive();
    }

    /// <param name="active">Whether the menus and shortcuts act on this panel.</param>
    /// <param name="single">Whether it is the only one on screen, with nothing to be told from.</param>
    public void SetActive(bool active, bool single)
    {
        _isActive = active;
        _isSingle = single;
        ShowActive();
    }

    private void ShowActive()
    {
        var bridge = _layout == MainWindowLayout.Bridge;
        var marked = _isActive && !_isSingle;
        _accentLine.Visibility = marked && !bridge ? Visibility.Visible : Visibility.Collapsed;
        _frame.Visibility = bridge ? Visibility.Visible : Visibility.Collapsed;
        _frame.BorderThickness = new Thickness(marked ? 2 : 1);
        _frame.SetResourceReference(BorderBrushProperty, marked ? "LayoutAccentBrush" : "LayoutLineBrush");
        if (_strip is not null)
        {
            _strip.IsActive = _isActive;
        }
    }

    /// <summary>A border rounds its background, not what is in it.</summary>
    private void ClipToCorners()
    {
        if (_layout != MainWindowLayout.Bridge)
        {
            _content.Clip = null;
            return;
        }

        var clip = new RectangleGeometry(new Rect(_content.RenderSize), Radius, Radius);
        clip.Freeze();
        _content.Clip = clip;
    }
}
