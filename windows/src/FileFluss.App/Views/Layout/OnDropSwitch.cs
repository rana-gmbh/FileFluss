// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using FileFluss.App.Services;
using FileFluss.App.ViewModels;
using FileFluss.Core.Models;
using static FileFluss.Core.Localization;

using Localization = FileFluss.Core.Localization;

namespace FileFluss.App.Views.Layout;

/// <summary>What a drop does: ask, always copy, or always move (macOS <c>OnDropSwitch</c>). For this session only.</summary>
public sealed class OnDropSwitch : StackPanel
{
    private static readonly DragDropMode[] Modes = [DragDropMode.Ask, DragDropMode.Copy, DragDropMode.Move];

    private readonly TextBlock _label = new() { VerticalAlignment = VerticalAlignment.Center };
    private readonly SegmentedSwitch _switch = new() { KeepsFocus = true, VerticalAlignment = VerticalAlignment.Center };
    private MainViewModel? _main;

    public OnDropSwitch()
    {
        _label.SetResourceReference(StyleProperty, "LayoutGroupTitle");
        _label.FontWeight = FontWeights.Normal;
        _label.FontSize = 12;
        _label.SetLocalized(TextBlock.TextProperty, "On drop");
        this.SetLocalized(ToolTipProperty, "Choose whether a drop asks first, always copies or always moves");
        Children.Add(_label);
        Children.Add(_switch);
        Axis = Orientation.Horizontal;
        _switch.Chosen += (_, _) => _main!.DragDropMode = Modes[_switch.Selected];
        SetNames();
        Localization.LanguageChanged += (_, _) => SetNames();
    }

    /// <summary>Side by side in a toolbar, one below the other between the panels of the Bridge layout.</summary>
    public Orientation Axis
    {
        get => Orientation;
        set
        {
            Orientation = _switch.Orientation = value;
            _label.Margin = value == Orientation.Horizontal ? new Thickness(0, 0, 8, 0) : new Thickness(0, 0, 0, 6);
            _label.HorizontalAlignment = HorizontalAlignment.Center;
        }
    }

    /// <summary>Without its caption where there is no room for it; the tooltip still explains the switch.</summary>
    public bool ShowsLabel
    {
        get => _label.Visibility == Visibility.Visible;
        set => _label.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    public void Attach(MainViewModel main)
    {
        _main = main;
        main.PropertyChanged += OnMainChanged;
        ShowMode();
    }

    private void OnMainChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName is null or "" or nameof(MainViewModel.DragDropMode))
        {
            ShowMode();
        }
    }

    private void ShowMode() => _switch.Selected = Array.IndexOf(Modes, _main!.DragDropMode);

    private void SetNames() => _switch.SetOptions([L("Ask"), L("Copy"), L("Move")]);
}
