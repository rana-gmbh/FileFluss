// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Formatting;
using FileFluss.Core.Models;
using FileFluss.Core.Settings;

namespace FileFluss.Core.Tests;

/// <summary>The three main window layouts: the setting, its texts and colours (macOS <c>MainWindowLayoutTests</c>).</summary>
[Collection("Localization")]
public sealed class MainWindowLayoutTests : IDisposable
{
    private readonly string _folder = Directory.CreateTempSubdirectory("FileFluss-layout-").FullName;

    private string SettingsPath => Path.Combine(_folder, "settings.json");

    public static TheoryData<MainWindowLayout> Layouts => new(Enum.GetValues<MainWindowLayout>());

    public void Dispose()
    {
        try
        {
            Directory.Delete(_folder, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    [Fact]
    public void TraditionalIsTheDefault()
        => Assert.Equal(MainWindowLayout.Traditional, new SettingsStore(SettingsPath).Settings.MainWindowLayout);

    [Theory]
    [MemberData(nameof(Layouts))]
    public void ASavedLayoutIsLoadedAgain(MainWindowLayout layout)
    {
        var store = new SettingsStore(SettingsPath);
        store.Settings.MainWindowLayout = layout;
        store.Flush();
        Assert.Equal(layout, new SettingsStore(SettingsPath).Settings.MainWindowLayout);
    }

    [Fact]
    public void AnUnknownLayoutReadsAsTheDefaultAndKeepsTheOtherSettings()
    {
        File.WriteAllText(SettingsPath, """{ "mainWindowLayout": "a later version's layout", "sidebarWidth.left": 321 }""");
        var settings = new SettingsStore(SettingsPath).Settings;
        Assert.Equal(MainWindowLayout.Traditional, settings.MainWindowLayout);
        Assert.Equal(321, settings.LeftSidebarWidth);
    }

    [Fact]
    public void TheLayoutSwitcherIsShownUnlessTurnedOff()
    {
        // A file from before there was one.
        File.WriteAllText(SettingsPath, """{ "mainWindowLayout": "Bridge" }""");
        var store = new SettingsStore(SettingsPath);
        Assert.True(store.Settings.ShowLayoutSwitcher);

        store.Settings.ShowLayoutSwitcher = false;
        store.Flush();
        var reloaded = new SettingsStore(SettingsPath).Settings;
        Assert.False(reloaded.ShowLayoutSwitcher);
        Assert.Equal(MainWindowLayout.Bridge, reloaded.MainWindowLayout);
    }

    [Fact]
    public void AChangeOfTheLayoutOrTheSwitcherIsToldToTheWindow()
    {
        var store = new SettingsStore(SettingsPath);
        var told = new List<string?>();
        store.Changed += (_, name) => told.Add(name);
        store.Settings.MainWindowLayout = MainWindowLayout.Command;
        store.Settings.MainWindowLayout = MainWindowLayout.Command;
        store.Settings.ShowLayoutSwitcher = false;
        Assert.Equal([nameof(AppSettings.MainWindowLayout), nameof(AppSettings.ShowLayoutSwitcher)], told);
    }

    [Theory]
    [MemberData(nameof(Layouts))]
    public void NameAndDescriptionAreTranslated(MainWindowLayout layout)
    {
        // Looked up through a variable, so the scan of the sources can't see these keys.
        Localization.Use(AppLanguage.German);
        try
        {
            Assert.NotEqual(layout.Summary(), Localization.L(layout.Summary()));
            Assert.NotEmpty(Localization.L(layout.DisplayName()));
        }
        finally
        {
            Localization.Use(AppLanguage.English);
        }
    }

    [Theory]
    [MemberData(nameof(Layouts))]
    public void TextIsReadableOnEverySurfaceOfTheLayout(MainWindowLayout layout)
    {
        var palette = LayoutPalette.For(layout);
        foreach (var dark in new[] { false, true })
        {
            foreach (var (name, surface) in new[]
            {
                (nameof(palette.Window), palette.Window), (nameof(palette.Toolbar), palette.Toolbar), (nameof(palette.Sidebar), palette.Sidebar),
                (nameof(palette.Panel), palette.Panel), (nameof(palette.Header), palette.Header), (nameof(palette.ActiveHeader), palette.ActiveHeader),
                (nameof(palette.ColumnHeader), palette.ColumnHeader), (nameof(palette.Selection), palette.Selection),
                (nameof(palette.InactiveSelection), palette.InactiveSelection), (nameof(palette.SidebarSelection), palette.SidebarSelection),
                (nameof(palette.SidebarInactiveSelection), palette.SidebarInactiveSelection), (nameof(palette.Control), palette.Control),
                (nameof(palette.Segment), palette.Segment), (nameof(palette.SegmentOn), palette.SegmentOn),
            })
            {
                var ink = Contrast(palette.Ink.For(dark), surface.For(dark));
                Assert.True(ink >= 7, $"{layout} {(dark ? "dark" : "light")}: text on {name} has only {ink:0.0}:1");
                if (name == nameof(palette.SegmentOn))
                {
                    // The chosen segment is never muted.
                    continue;
                }

                var muted = Contrast(palette.Muted.For(dark), surface.For(dark));
                Assert.True(muted >= 4.5, $"{layout} {(dark ? "dark" : "light")}: muted text on {name} has only {muted:0.0}:1");
            }

            foreach (var surface in new[] { palette.Panel, palette.Sidebar })
            {
                Assert.True(Contrast(palette.Warning.For(dark), surface.For(dark)) >= 4.5, $"{layout}: warning");
                Assert.True(Contrast(palette.Accent.For(dark), surface.For(dark)) >= 4.5, $"{layout}: accent");
            }

            // White on a button is large and semibold; dark mode's blue needs no more than 3:1.
            Assert.True(Contrast(palette.OnButton.For(dark), palette.Button.For(dark)) >= 3.9, $"{layout}: button");
        }
    }

    [Fact]
    public void OnlyTheTwoColouredLayoutsTintFolders()
    {
        Assert.Null(LayoutPalette.Traditional.FolderTint);
        Assert.NotNull(LayoutPalette.Bridge.FolderTint);
        Assert.NotNull(LayoutPalette.Command.FolderTint);
    }

    [Fact]
    public void AFolderTakesTheLayoutsColourAndKeepsItsShading()
    {
        // A Windows folder's yellow, a darker shade of it and a hole.
        byte[] pixels = [0x4A, 0xC8, 0xF4, 0xFF, 0x2E, 0x8C, 0xB0, 0xFF, 0, 0, 0, 0];
        TagTint.Recolour(pixels, 0x3F, 0x9A, 0x72);
        Assert.True(pixels[1] > pixels[2] && pixels[1] > pixels[0], "green leads");
        Assert.True(pixels[4] + pixels[5] + pixels[6] < pixels[0] + pixels[1] + pixels[2], "the darker pixel stays the darker one");
        Assert.Equal([0, 0, 0, 0], pixels[8..12]);
    }

    [Fact]
    public void TheStatusBarsQuotaLeavesOutNameAndPercentage()
    {
        Localization.Use(AppLanguage.English);
        const long gb = 1L << 30;
        Assert.Equal("4.00 GB of 16.0 GB", CloudQuotaFormatter.Short(new CloudStorageQuota(4 * gb, 16 * gb)));
        Assert.Equal("4.00 GB used", CloudQuotaFormatter.Short(new CloudStorageQuota(4 * gb, null)));
        Assert.Equal(0.25, CloudQuotaFormatter.Fraction(new CloudStorageQuota(4, 16)));
        Assert.Equal(1, CloudQuotaFormatter.Fraction(new CloudStorageQuota(20, 16)));
        Assert.Null(CloudQuotaFormatter.Fraction(new CloudStorageQuota(4, null)));
        Assert.Null(CloudQuotaFormatter.Fraction(new CloudStorageQuota(4, 0)));
    }

    /// <summary>The WCAG contrast of two colours, 1 to 21.</summary>
    private static double Contrast(uint a, uint b)
    {
        var (x, y) = (Luminance(a), Luminance(b));
        return (Math.Max(x, y) + 0.05) / (Math.Min(x, y) + 0.05);
    }

    private static double Luminance(uint rgb)
    {
        static double Linear(uint channel)
        {
            var c = (channel & 0xFF) / 255.0;
            return c <= 0.03928 ? c / 12.92 : Math.Pow((c + 0.055) / 1.055, 2.4);
        }

        return (0.2126 * Linear(rgb >> 16)) + (0.7152 * Linear(rgb >> 8)) + (0.0722 * Linear(rgb));
    }
}

/// <summary>The account tiles above a panel of the Command layout (macOS <c>AccountTileFitTests</c>).</summary>
public sealed class AccountTileFitTests
{
    private readonly List<Guid> _ids = Enumerable.Range(0, 6).Select(_ => Guid.NewGuid()).ToList();

    private HashSet<Guid> Shown(double available, Guid? selected = null) => AccountTileFit.Shown(_ids, selected, selectedNameWidth: 80, tileWidth: 30, available);

    [Fact]
    public void AllAreShownWhenThereIsRoomForThemAndTheAddButton()
    {
        Assert.Equal(_ids.ToHashSet(), Shown(210));
        Assert.Equal(_ids.ToHashSet(), Shown(290, _ids[3]));
    }

    [Fact]
    public void TheFirstOnesAreShownWhenThereIsnt()
        // 200: the add button, the button for the rest, and four accounts.
        => Assert.Equal(_ids.Take(4).ToHashSet(), Shown(200));

    [Fact]
    public void TheSelectedAccountIsAlwaysShown()
    {
        Assert.Equal(new HashSet<Guid> { _ids[0], _ids[1], _ids[5] }, Shown(230, _ids[5]));
        Assert.Equal([_ids[5]], Shown(10, _ids[5]));
        Assert.Empty(Shown(10));
    }

    [Fact]
    public void ASelectionFromElsewhereTakesNoRoom()
        => Assert.Equal(_ids.ToHashSet(), Shown(210, Guid.NewGuid()));

    [Fact]
    public void NeverMoreThanThereIsRoomFor()
    {
        for (var width = 0; width <= 400; width += 7)
        {
            foreach (var selected in new Guid?[] { null, _ids[0], _ids[4] })
            {
                var count = Shown(width, selected).Count;
                var needed = (count * 30) + (selected is null ? 0 : 80) + 30 + (count < _ids.Count ? 30 : 0);
                Assert.True(needed <= width || count <= (selected is null ? 0 : 1), $"{count} tiles in {width}");
            }
        }
    }
}
