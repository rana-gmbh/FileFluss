// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

namespace FileFluss.Core.Models;

/// <summary>Which account tiles fit into the strip above a panel of the Command layout (macOS <c>AccountTileFit</c>).</summary>
public static class AccountTileFit
{
    /// <summary>
    /// The first accounts there is room for beside the "add" button, and in any case the
    /// selected one. If not all fit, the button for the rest needs a tile's room too.
    /// </summary>
    public static HashSet<Guid> Shown(IReadOnlyList<Guid> ids, Guid? selected, double selectedNameWidth, double tileWidth, double available)
    {
        var chosen = selected is { } id && ids.Contains(id) ? selected : null;
        var room = available - (chosen is null ? 0 : selectedNameWidth) - tileWidth;
        if (ids.Count * tileWidth <= room)
        {
            return [.. ids];
        }

        var count = Math.Max(0, (int)((room - tileWidth) / tileWidth));
        var shown = ids.Take(count).ToList();
        if (chosen is { } keep && !shown.Contains(keep))
        {
            if (shown.Count > 0)
            {
                shown.RemoveAt(shown.Count - 1);
            }

            shown.Add(keep);
        }

        return [.. shown];
    }
}
