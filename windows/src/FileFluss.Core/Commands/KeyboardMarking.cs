// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

namespace FileFluss.Core.Commands;

/// <summary>
/// Picking items from the keyboard the way Total Commander does (issue #81): Toggle Selection
/// selects or deselects the item at the cursor, keeps the rest of the selection, and moves the
/// cursor to the next item. While the user is marking like this, the arrow keys move only the
/// cursor.
/// </summary>
/// <remarks>
/// In a FileFluss panel the selection is also the keyboard cursor — an arrow key selects the next
/// item and drops the rest — so the cursor is kept here, by item, apart from the selection. These
/// are only the rules, the same as the Mac's <c>KeyboardMarking</c>; the panel shows the cursor
/// by giving the item keyboard focus.
/// </remarks>
public sealed class KeyboardMarking
{
    /// <summary>The item the cursor is on while marking; null when not marking.</summary>
    public string? CursorId { get; private set; }

    /// <summary>
    /// The item last selected on its own: where the cursor is when not marking. Kept through
    /// Select All, so a toggle afterwards starts there and not at the end of the list.
    /// </summary>
    public string? LastSingleId { get; private set; }

    public bool IsMarking => CursorId is not null;

    /// <summary>What a toggle leaves behind: the selection, and where the cursor is now.</summary>
    public sealed record Step(IReadOnlySet<string> Selection, int Cursor);

    public int? CursorIndex(IReadOnlyList<string> ids)
    {
        if (CursorId is null)
        {
            return null;
        }

        var index = IndexOf(ids, CursorId);
        return index >= 0 ? index : null;
    }

    /// <summary>
    /// Notes a selection made some other way — a click, the arrow keys, Select All — so a later
    /// toggle starts at the item the user was on.
    /// </summary>
    public void NoteSelection(IReadOnlyCollection<string> selection)
    {
        if (selection.Count == 1)
        {
            LastSingleId = selection.First();
        }
    }

    /// <summary>
    /// Selects or deselects the item at the cursor and moves the cursor to the next one; null for
    /// an empty folder.
    /// </summary>
    /// <remarks>
    /// Outside marking, a single selected item is only where the cursor is, so the first toggle
    /// selects it rather than taking it away. A larger selection, made with Shift or Ctrl, is kept
    /// as it is. When the last selected item is deselected, marking ends and the item at the
    /// cursor becomes the selection, as in Total Commander, where a command acts on the item under
    /// the cursor when nothing is marked.
    /// <para>
    /// <paramref name="focusedId"/> is the item with keyboard focus. A Windows list shows it with a
    /// border and moves it without selecting (Ctrl+arrows), so it is where the cursor is when not
    /// marking; then only a selection of that one item is the cursor alone, and any other
    /// selection is kept.
    /// </para>
    /// </remarks>
    public Step? Toggle(IReadOnlyList<string> ids, IReadOnlySet<string> selection, string? focusedId = null)
    {
        if (ids.Count == 0)
        {
            return null;
        }

        int index;
        HashSet<string> marked;
        if (CursorIndex(ids) is { } current)
        {
            index = current;
            marked = [.. selection];
        }
        else if (focusedId is not null && IndexOf(ids, focusedId) is >= 0 and var focused)
        {
            index = focused;
            marked = selection.Count == 1 && selection.Contains(focusedId) ? [] : [.. selection];
        }
        else
        {
            index = 0;
            if (selection.Count == 1 && IndexOf(ids, selection.First()) is >= 0 and var only)
            {
                index = only;
            }
            else if (LastSingleId is not null && IndexOf(ids, LastSingleId) is >= 0 and var last)
            {
                index = last;
            }

            marked = selection.Count > 1 ? [.. selection] : [];
        }

        var id = ids[index];
        if (!marked.Remove(id))
        {
            marked.Add(id);
        }

        var next = Math.Min(index + 1, ids.Count - 1);
        if (marked.Count == 0)
        {
            CursorId = null;
            LastSingleId = ids[next];
            return new Step(new HashSet<string> { ids[next] }, next);
        }

        CursorId = ids[next];
        return new Step(marked, next);
    }

    public void MoveCursor(int index, IReadOnlyList<string> ids)
    {
        if (IsMarking && index >= 0 && index < ids.Count)
        {
            CursorId = ids[index];
        }
    }

    /// <summary>Stops marking. The selection stays; the cursor's item is remembered for the next toggle.</summary>
    public void End()
    {
        if (CursorId is not null)
        {
            LastSingleId = CursorId;
        }

        CursorId = null;
    }

    /// <summary>How many rows of <paramref name="rowHeight"/> fit into <paramref name="height"/>, at least one.</summary>
    public static int RowsFitting(double height, double rowHeight)
    {
        if (rowHeight <= 0 || !double.IsFinite(height) || height <= 0)
        {
            return 1;
        }

        return Math.Max(1, (int)Math.Min(height / rowHeight, 100_000));
    }

    /// <summary>
    /// Where a cursor key takes the cursor in a list, or null for a key that doesn't move it.
    /// <paramref name="page"/> is the number of rows a page moves.
    /// </summary>
    public static int? ListTarget(CursorKey key, int index, int count, int page)
    {
        if (count == 0)
        {
            return null;
        }

        int? target = key switch
        {
            CursorKey.Up => index - 1,
            CursorKey.Down => index + 1,
            CursorKey.PageUp => index - Math.Max(1, page),
            CursorKey.PageDown => index + Math.Max(1, page),
            CursorKey.Home => 0,
            CursorKey.End => count - 1,
            _ => null,
        };
        return target is { } t ? Math.Clamp(t, 0, count - 1) : null;
    }

    /// <summary>
    /// Where a cursor key takes the cursor in a grid of <paramref name="columns"/> tiles a row,
    /// <paramref name="rows"/> rows to a page. Up in the top row and down in the bottom row stay
    /// where they are; down into a shorter last row lands on its last tile.
    /// </summary>
    public static int? GridTarget(CursorKey key, int index, int count, int columns, int rows)
    {
        if (count == 0)
        {
            return null;
        }

        columns = Math.Max(1, columns);
        var lastRow = (count - 1) / columns;
        var row = index / columns;
        var target = key switch
        {
            CursorKey.Left => index - 1,
            CursorKey.Right => index + 1,
            CursorKey.Up => row == 0 ? index : index - columns,
            CursorKey.Down => row == lastRow ? index : index + columns,
            CursorKey.PageUp => index - columns * Math.Max(1, rows),
            CursorKey.PageDown => index + columns * Math.Max(1, rows),
            CursorKey.Home => 0,
            _ => count - 1,
        };
        if (key == CursorKey.PageUp && target < 0)
        {
            return index % columns;
        }

        return Math.Clamp(target, 0, count - 1);
    }

    private static int IndexOf(IReadOnlyList<string> ids, string id)
    {
        for (var i = 0; i < ids.Count; i++)
        {
            if (string.Equals(ids[i], id, StringComparison.Ordinal))
            {
                return i;
            }
        }

        return -1;
    }
}

/// <summary>The keys that move the cursor while marking.</summary>
public enum CursorKey
{
    Up,
    Down,
    Left,
    Right,
    PageUp,
    PageDown,
    Home,
    End,
}
