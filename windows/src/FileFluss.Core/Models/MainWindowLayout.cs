// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

namespace FileFluss.Core.Models;

/// <summary>
/// How the main window is arranged (macOS <c>MainWindowLayout</c>). Chosen in the window's toolbar
/// or in Settings → Appearance; every layout offers the same functions, only their places differ.
/// </summary>
public enum MainWindowLayout
{
    /// <summary>A sidebar beside each panel and one toolbar. First, so an unknown stored value reads as this one.</summary>
    Traditional,

    /// <summary>One sidebar for the active panel; Copy, Move and Sync between the panels.</summary>
    Bridge,

    /// <summary>No sidebars: accounts above each panel, actions below.</summary>
    Command,
}

public static class MainWindowLayouts
{
    /// <summary>English key of the name shown in Settings.</summary>
    public static string DisplayName(this MainWindowLayout layout) => layout switch
    {
        MainWindowLayout.Bridge => "Bridge",
        MainWindowLayout.Command => "Command",
        _ => "Traditional",
    };

    /// <summary>English key of the line under the name.</summary>
    public static string Summary(this MainWindowLayout layout) => layout switch
    {
        MainWindowLayout.Bridge => "One sidebar. Copy, Move and Sync sit between the panels.",
        MainWindowLayout.Command => "No sidebars. Accounts sit above each panel, actions below.",
        _ => "Both sidebars and one toolbar, close to the window you know.",
    };

    public static bool HasSidebars(this MainWindowLayout layout) => layout != MainWindowLayout.Command;
}
