// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Models;

namespace FileFluss.Core.Settings;

/// <summary>One colour for light and dark mode, as 0xRRGGBB.</summary>
public readonly record struct ColorPair(uint Light, uint Dark)
{
    public uint For(bool dark) => dark ? Dark : Light;
}

/// <summary>
/// The colours of one main window layout, each for light and dark (macOS <c>LayoutPalette</c>;
/// the values are the Mac's, so both apps look the same). The app turns them into brushes.
/// </summary>
public sealed record LayoutPalette
{
    /// <summary>Behind everything: the gaps between panels, the bottom bar.</summary>
    public required ColorPair Window { get; init; }

    public required ColorPair Toolbar { get; init; }

    public required ColorPair Sidebar { get; init; }

    /// <summary>The file list itself.</summary>
    public required ColorPair Panel { get; init; }

    public required ColorPair Header { get; init; }

    /// <summary>The header of the active panel.</summary>
    public required ColorPair ActiveHeader { get; init; }

    public required ColorPair ColumnHeader { get; init; }

    public required ColorPair Line { get; init; }

    public required ColorPair Ink { get; init; }

    public required ColorPair Muted { get; init; }

    public required ColorPair Accent { get; init; }

    /// <summary>Fill and text of the one prominent button.</summary>
    public required ColorPair Button { get; init; }

    public required ColorPair OnButton { get; init; }

    /// <summary>Selected rows of the panel that has the keyboard, and of any other.</summary>
    public required ColorPair Selection { get; init; }

    public required ColorPair InactiveSelection { get; init; }

    /// <summary>The same for the chosen source in a sidebar.</summary>
    public required ColorPair SidebarSelection { get; init; }

    public required ColorPair SidebarInactiveSelection { get; init; }

    /// <summary>Fill of a plain button.</summary>
    public required ColorPair Control { get; init; }

    /// <summary>Track and chosen segment of a segmented switch.</summary>
    public required ColorPair Segment { get; init; }

    public required ColorPair SegmentOn { get; init; }

    public required ColorPair Progress { get; init; }

    public required ColorPair Track { get; init; }

    public required ColorPair Good { get; init; }

    public required ColorPair Warning { get; init; }

    /// <summary>The folder colour of the layout, null for the one Windows gives folders.</summary>
    public ColorPair? FolderTint { get; init; }

    /// <summary>Text of a button that deletes something, in every layout.</summary>
    public static readonly ColorPair Danger = new(0xB3261E, 0xFF8A80);

    public static LayoutPalette For(MainWindowLayout layout) => layout switch
    {
        MainWindowLayout.Bridge => Bridge,
        MainWindowLayout.Command => Command,
        _ => Traditional,
    };

    public static readonly LayoutPalette Traditional = new()
    {
        Window = new(0xFFFFFF, 0x1D1F22),
        Toolbar = new(0xFFFFFF, 0x1D1F22),
        Sidebar = new(0xF5F6F8, 0x26292D),
        Panel = new(0xFFFFFF, 0x1D1F22),
        Header = new(0xFFFFFF, 0x1D1F22),
        ActiveHeader = new(0xF3F7FD, 0x22282F),
        ColumnHeader = new(0xFFFFFF, 0x1D1F22),
        Line = new(0xE2E5E9, 0x383C42),
        Ink = new(0x1B2026, 0xECEEF1),
        Muted = new(0x5B6570, 0xA5ADB7),
        Accent = new(0x0B5CC4, 0x6CB0FF),
        Button = new(0x0B5CC4, 0x2F7FE0),
        OnButton = new(0xFFFFFF, 0xFFFFFF),
        Selection = new(0xDCE9FB, 0x24405F),
        InactiveSelection = new(0xECEEF1, 0x33373C),
        SidebarSelection = new(0xDCE9FB, 0x24405F),
        SidebarInactiveSelection = new(0xDFE2E7, 0x3A3F45),
        Control = new(0xFFFFFF, 0x2F3338),
        Segment = new(0xE9ECF0, 0x2C3035),
        SegmentOn = new(0xFFFFFF, 0x4A5058),
        Progress = new(0x0B5CC4, 0x6CB0FF),
        Track = new(0xDDE1E6, 0x444A52),
        Good = new(0x1D7A4C, 0x6BCB95),
        Warning = new(0x9A5400, 0xF2B35E),
    };

    public static readonly LayoutPalette Bridge = new()
    {
        Window = new(0xE8EEEE, 0x0F1A1C),
        Toolbar = new(0xE8EEEE, 0x0F1A1C),
        Sidebar = new(0xE8EEEE, 0x0F1A1C),
        Panel = new(0xFFFFFF, 0x17262A),
        Header = new(0xFFFFFF, 0x17262A),
        ActiveHeader = new(0xFFFFFF, 0x17262A),
        ColumnHeader = new(0xF4F7F7, 0x1C2D32),
        Line = new(0xD3DDDD, 0x2A3E43),
        Ink = new(0x12272A, 0xE6EFEF),
        Muted = new(0x4E6265, 0x9DB2B4),
        Accent = new(0x17595C, 0x7ACDBD),
        Button = new(0x17595C, 0x7ACDBD),
        OnButton = new(0xFFFFFF, 0x0E2422),
        Selection = new(0xDDEBEA, 0x23474A),
        InactiveSelection = new(0xEDF1F1, 0x22343A),
        SidebarSelection = new(0xFFFFFF, 0x23474A),
        SidebarInactiveSelection = new(0xFFFFFF, 0x23474A),
        Control = new(0xFFFFFF, 0x17262A),
        Segment = new(0xDCE5E5, 0x1D2F33),
        SegmentOn = new(0xFFFFFF, 0x17262A),
        Progress = new(0x1F8A5F, 0x63C79E),
        Track = new(0xCBD7D7, 0x33494E),
        Good = new(0x1C7A52, 0x76D3A5),
        Warning = new(0x8F4E00, 0xF0B566),
        FolderTint = new(0x3F7F82, 0x5FA5A0),
    };

    public static readonly LayoutPalette Command = new()
    {
        Window = new(0xE7EAED, 0x111417),
        Toolbar = new(0xF4F6F7, 0x1D2226),
        Sidebar = new(0xF4F6F7, 0x1D2226),
        Panel = new(0xFFFFFF, 0x171B1F),
        Header = new(0xFFFFFF, 0x171B1F),
        ActiveHeader = new(0xFFFFFF, 0x171B1F),
        ColumnHeader = new(0xFFFFFF, 0x171B1F),
        Line = new(0xD5DADF, 0x2C333A),
        Ink = new(0x182026, 0xE4E9ED),
        Muted = new(0x55616B, 0x98A4AF),
        Accent = new(0x16714C, 0x63C79E),
        Button = new(0x16714C, 0x63C79E),
        OnButton = new(0xFFFFFF, 0x0C1F17),
        Selection = new(0xD9EEE4, 0x1F3B33),
        InactiveSelection = new(0xECEFF1, 0x262D33),
        SidebarSelection = new(0xD9EEE4, 0x1F3B33),
        SidebarInactiveSelection = new(0xDFE4E7, 0x2A3238),
        Control = new(0xFFFFFF, 0x283037),
        Segment = new(0xE7EAED, 0x171B1F),
        SegmentOn = new(0xFFFFFF, 0x283037),
        Progress = new(0x16714C, 0x63C79E),
        Track = new(0xD3D9DE, 0x343D45),
        Good = new(0x16714C, 0x63C79E),
        Warning = new(0x8F5000, 0xF0B35C),
        FolderTint = new(0x3F9A72, 0x57BE94),
    };
}
