// Copyright (C) 2026 Rana GmbH — GPLv3. See LICENSE at the repository root.

using FileFluss.Core.Commands;

namespace FileFluss.Core.Tests;

/// <summary>Toggle Selection (issue #81): the same cases as the Mac's KeyboardMarkingRuleTests.</summary>
public sealed class KeyboardMarkingTests
{
    private static readonly string[] Ids = ["a", "b", "c", "d"];

    private static HashSet<string> Set(params string[] ids) => [.. ids];

    [Fact]
    public void TheFirstToggleSelectsTheItemTheArrowKeysLeftSelectedAndMovesOn()
    {
        var marking = new KeyboardMarking();
        var step = marking.Toggle(Ids, Set("b"));
        Assert.NotNull(step);
        Assert.Equal(Set("b"), step.Selection);
        Assert.Equal(2, step.Cursor);
        Assert.True(marking.IsMarking);
        Assert.Equal(2, marking.CursorIndex(Ids));
    }

    [Fact]
    public void TogglingAddsTheItemAtTheCursorAndKeepsTheRest()
    {
        var marking = new KeyboardMarking();
        marking.Toggle(Ids, Set("a"));
        marking.MoveCursor(3, Ids);
        var step = marking.Toggle(Ids, Set("a"))!;
        Assert.Equal(Set("a", "d"), step.Selection);
        Assert.Equal(3, step.Cursor);
    }

    [Fact]
    public void TogglingASelectedItemDeselectsIt()
    {
        var marking = new KeyboardMarking();
        marking.Toggle(Ids, Set("a"));
        marking.Toggle(Ids, Set("a"));
        marking.MoveCursor(0, Ids);
        var step = marking.Toggle(Ids, Set("a", "b"))!;
        Assert.Equal(Set("b"), step.Selection);
        Assert.True(marking.IsMarking);
    }

    [Fact]
    public void ASelectionMadeWithShiftOrCtrlIsKept()
    {
        var marking = new KeyboardMarking();
        marking.NoteSelection(Set("c"));
        var step = marking.Toggle(Ids, Set("a", "c"))!;
        Assert.Equal(Set("a"), step.Selection);
        Assert.Equal(3, step.Cursor);
    }

    [Fact]
    public void DeselectingTheLastItemEndsMarkingAndSelectsTheItemAtTheCursor()
    {
        var marking = new KeyboardMarking();
        marking.Toggle(Ids, Set("a"));
        marking.MoveCursor(0, Ids);
        var step = marking.Toggle(Ids, Set("a"))!;
        Assert.Equal(Set("b"), step.Selection);
        Assert.False(marking.IsMarking);
    }

    [Fact]
    public void WithoutASelectionTheToggleStartsWhereTheUserLastWas()
    {
        var marking = new KeyboardMarking();
        marking.NoteSelection(Set("c"));
        Assert.Equal(Set("c"), marking.Toggle(Ids, Set())!.Selection);
        Assert.Equal(Set("a"), new KeyboardMarking().Toggle(Ids, Set())!.Selection);
    }

    [Fact]
    public void TheFirstToggleStartsAtTheFocusedItem()
    {
        // Arrows: the focused item is the selection, and the toggle selects it.
        Assert.Equal(Set("b"), new KeyboardMarking().Toggle(Ids, Set("b"), focusedId: "b")!.Selection);

        // Ctrl+↓ from a to c: a stays, c is added.
        var step = new KeyboardMarking().Toggle(Ids, Set("a"), focusedId: "c")!;
        Assert.Equal(Set("a", "c"), step.Selection);
        Assert.Equal(3, step.Cursor);

        // Shift+↓ from a to c, focus on c: c goes.
        Assert.Equal(Set("a", "b"), new KeyboardMarking().Toggle(Ids, Set("a", "b", "c"), focusedId: "c")!.Selection);

        // While marking, the cursor wins over focus.
        var marking = new KeyboardMarking();
        marking.Toggle(Ids, Set("a"));
        Assert.Equal(Set("a", "b"), marking.Toggle(Ids, Set("a"), focusedId: "d")!.Selection);
    }

    [Fact]
    public void EndingRemembersTheCursorAndAnEmptyFolderHasNothingToToggle()
    {
        var marking = new KeyboardMarking();
        marking.Toggle(Ids, Set("a"));
        marking.End();
        Assert.False(marking.IsMarking);
        Assert.Equal(Set("a"), marking.Toggle(Ids, Set("a", "b"))!.Selection);
        Assert.Null(marking.Toggle([], Set()));
    }

    [Theory]
    [InlineData(CursorKey.Down, 1, 2)]
    [InlineData(CursorKey.Up, 0, 0)]
    [InlineData(CursorKey.End, 0, 3)]
    [InlineData(CursorKey.Home, 3, 0)]
    public void CursorKeysInAList(CursorKey key, int from, int expected)
        => Assert.Equal(expected, KeyboardMarking.ListTarget(key, from, 4, 10));

    [Fact]
    public void PagesAndSidewaysKeysInAList()
    {
        Assert.Equal(10, KeyboardMarking.ListTarget(CursorKey.PageDown, 0, 50, 10));
        Assert.Equal(0, KeyboardMarking.ListTarget(CursorKey.PageUp, 5, 50, 10));
        Assert.Null(KeyboardMarking.ListTarget(CursorKey.Left, 1, 4, 10));
        Assert.Equal(10, KeyboardMarking.RowsFitting(260, 26));
        Assert.Equal(1, KeyboardMarking.RowsFitting(double.PositiveInfinity, 26));
        Assert.Equal(1, KeyboardMarking.RowsFitting(100, 0));
    }

    // 10 tiles, four to a row: rows 0–3, 4–7, 8–9.
    [Theory]
    [InlineData(CursorKey.Right, 3, 4)]
    [InlineData(CursorKey.Left, 0, 0)]
    [InlineData(CursorKey.Down, 1, 5)]
    [InlineData(CursorKey.Down, 7, 9)]
    [InlineData(CursorKey.Down, 9, 9)]
    [InlineData(CursorKey.Up, 2, 2)]
    [InlineData(CursorKey.Up, 6, 2)]
    [InlineData(CursorKey.PageUp, 6, 2)]
    [InlineData(CursorKey.PageDown, 0, 8)]
    public void CursorKeysInAGrid(CursorKey key, int from, int expected)
        => Assert.Equal(expected, KeyboardMarking.GridTarget(key, from, 10, 4, 2));
}
