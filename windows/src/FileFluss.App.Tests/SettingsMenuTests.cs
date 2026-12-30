// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using FileFluss.App.Services;
using FileFluss.App.Tests.Support;
using FileFluss.App.Views.Settings;

namespace FileFluss.App.Tests;

/// <summary>The menu of a "…" button in Settings can be read, though the button itself is in the icon font.</summary>
public sealed class SettingsMenuTests
{
    [Fact]
    public void TheMenuTakesTheWindowsFontNotTheButtons() => Bench.OnSta(() =>
    {
        var button = new Button { FontFamily = new FontFamily(Glyphs.FontFamily), FontSize = 15 };
        var window = new Window { Content = button, FontFamily = new FontFamily("Segoe UI"), FontSize = 13 };

        var menu = SettingsWindow.MenuBelow(button);

        Assert.Equal(window.FontFamily, menu.FontFamily);
        Assert.Equal(window.FontSize, menu.FontSize);
    });
}
