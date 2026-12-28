// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using System.Runtime.InteropServices;

namespace FileFluss.Native;

/// <summary>The mouse buttons as they are right now, also during a drag that another app runs, which WPF hears nothing about.</summary>
public static class MouseButtons
{
    private const int Left = 1;
    private const int Right = 2;

    /// <summary>Whether a button is down, and so a drag may still be going on.</summary>
    public static bool AnyDown => IsDown(Left) || IsDown(Right);

    // The high bit says "down now"; the low one, "since the last call", is of no use here.
    private static bool IsDown(int button) => (GetAsyncKeyState(button) & 0x8000) != 0;

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern short GetAsyncKeyState(int virtualKey);
}
