// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using FileFluss.App.Tests.Support;
using FileFluss.App.Views.Layout;
using FileFluss.App.Views.Settings;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;
using static FileFluss.Core.Localization;

namespace FileFluss.App.Tests;

/// <summary>The icons in the toolbar and the choice in Settings → Appearance are two controls for one setting.</summary>
public sealed class LayoutSwitcherTests
{
    private static readonly MainWindowLayout[] Layouts = Enum.GetValues<MainWindowLayout>();

    [Fact]
    public void ThereIsANamedIconForEachLayout() => Bench.OnSta(() =>
    {
        var icons = Icons(Switcher(new AppSettings()));
        Assert.Equal(Layouts.Select(l => L(l.DisplayName())), icons.Select(AutomationProperties.GetName));
        Assert.Equal(Layouts.Select(l => L(l.Summary())), icons.Select(AutomationProperties.GetHelpText));
        Assert.All(icons, icon =>
        {
            Assert.IsType<LayoutIcon>(icon.Content);
            Assert.StartsWith(AutomationProperties.GetName(icon), (string)icon.ToolTip, StringComparison.Ordinal);

            // The file list keeps the keyboard.
            Assert.False(icon.Focusable);
        });
    });

    [Fact]
    public void AnIconChangesTheLayoutAndFollowsIt() => Bench.OnSta(() =>
    {
        var settings = new AppSettings { MainWindowLayout = MainWindowLayout.Bridge };
        var icons = Icons(Switcher(settings));
        Assert.Equal([false, true, false], icons.Select(i => i.IsChecked == true));

        icons[2].IsChecked = true;
        Assert.Equal(MainWindowLayout.Command, settings.MainWindowLayout);

        settings.MainWindowLayout = MainWindowLayout.Traditional;
        Assert.Equal([true, false, false], icons.Select(i => i.IsChecked == true));
    });

    [Fact]
    public void TheSettingsPageFollowsTheIcons() => Bench.OnSta(() =>
    {
        var settings = new AppSettings();
        var icons = Icons(Switcher(settings));
        var page = new AppearancePage(settings);
        page.RaiseEvent(new RoutedEventArgs(FrameworkElement.LoadedEvent));
        var choices = Descendants<RadioButton>(page).ToList();

        icons[1].IsChecked = true;
        Assert.Equal([false, true, false], choices.Select(c => c.IsChecked == true));

        choices[2].IsChecked = true;
        Assert.Equal([false, false, true], icons.Select(i => i.IsChecked == true));
    });

    private static LayoutSwitcher Switcher(AppSettings settings)
    {
        var switcher = new LayoutSwitcher();
        switcher.Attach(settings);
        return switcher;
    }

    private static List<RadioButton> Icons(LayoutSwitcher switcher) => Descendants<RadioButton>(switcher).ToList();

    private static IEnumerable<T> Descendants<T>(DependencyObject parent)
        where T : DependencyObject
        => LogicalTreeHelper.GetChildren(parent).OfType<DependencyObject>()
            .SelectMany(child => (child is T match ? [match] : Array.Empty<T>()).Concat(Descendants<T>(child)));
}
