import Testing
import AppKit
@testable import FileFluss

/// Toggle Selection (issue #81): selecting single items from the keyboard,
/// as Total Commander does with Insert and Space.
@Suite("Keyboard marking rules")
struct KeyboardMarkingRuleTests {
    private let ids = ["a", "b", "c", "d"]

    @Test("The first toggle selects the item the arrow keys left selected, and moves on")
    func firstToggleSelects() throws {
        var marking = KeyboardMarking()
        let stepResult = marking.toggle(ids: ids, selection: ["b"])
        let step = try #require(stepResult)
        #expect(step.selection == ["b"])
        #expect(step.cursor == 2)
        #expect(marking.isMarking)
        #expect(marking.cursorIndex(in: ids) == 2)
    }

    @Test("Toggling adds the item at the cursor and keeps the rest")
    func toggleAdds() throws {
        var marking = KeyboardMarking()
        _ = marking.toggle(ids: ids, selection: ["a"])
        marking.moveCursor(to: 3, in: ids)
        let stepResult = marking.toggle(ids: ids, selection: ["a"])
        let step = try #require(stepResult)
        #expect(step.selection == ["a", "d"])
        #expect(step.cursor == 3, "the last item keeps the cursor")
    }

    @Test("Toggling a selected item deselects it")
    func toggleRemoves() throws {
        var marking = KeyboardMarking()
        _ = marking.toggle(ids: ids, selection: ["a"])
        _ = marking.toggle(ids: ids, selection: ["a"])
        marking.moveCursor(to: 0, in: ids)
        let stepResult = marking.toggle(ids: ids, selection: ["a", "b"])
        let step = try #require(stepResult)
        #expect(step.selection == ["b"])
        #expect(marking.isMarking)
    }

    @Test("A selection made with ⇧ or ⌘ is kept")
    func keepsMultipleSelection() throws {
        var marking = KeyboardMarking()
        marking.noteSelection(["c"])
        let stepResult = marking.toggle(ids: ids, selection: ["a", "c"])
        let step = try #require(stepResult)
        #expect(step.selection == ["a"], "the cursor was on c, so c goes")
        #expect(step.cursor == 3)
    }

    @Test("Deselecting the last item ends marking and selects the item at the cursor")
    func lastDeselectionEndsMarking() throws {
        var marking = KeyboardMarking()
        _ = marking.toggle(ids: ids, selection: ["a"])
        marking.moveCursor(to: 0, in: ids)
        let stepResult = marking.toggle(ids: ids, selection: ["a"])
        let step = try #require(stepResult)
        #expect(step.selection == ["b"])
        #expect(!marking.isMarking)
    }

    @Test("Without a selection the toggle starts where the user last was")
    func startsAtLastItem() throws {
        var marking = KeyboardMarking()
        marking.noteSelection(["c"])
        let stepResult = marking.toggle(ids: ids, selection: [])
        let step = try #require(stepResult)
        #expect(step.selection == ["c"])

        var fresh = KeyboardMarking()
        let firstResult = fresh.toggle(ids: ids, selection: [])
        let first = try #require(firstResult)
        #expect(first.selection == ["a"])
    }

    @Test("Ending remembers the cursor; an empty folder has nothing to toggle")
    func endAndEmpty() throws {
        var marking = KeyboardMarking()
        _ = marking.toggle(ids: ids, selection: ["a"])
        marking.end()
        #expect(!marking.isMarking)
        let stepResult = marking.toggle(ids: ids, selection: ["a", "b"])
        let step = try #require(stepResult)
        #expect(step.selection == ["a"], "the cursor was on b")
        let emptyResult = marking.toggle(ids: [], selection: [])
        #expect(emptyResult == nil)
    }

    @Test("Cursor keys in a list")
    func listTargets() {
        typealias K = KeyboardMarking.CursorKey
        #expect(KeyboardMarking.listTarget(for: .down, from: 1, count: 4, page: 10) == 2)
        #expect(KeyboardMarking.listTarget(for: .up, from: 0, count: 4, page: 10) == 0)
        #expect(KeyboardMarking.listTarget(for: .pageDown, from: 0, count: 50, page: 10) == 10)
        #expect(KeyboardMarking.listTarget(for: .pageUp, from: 5, count: 50, page: 10) == 0)
        #expect(KeyboardMarking.listTarget(for: .end, from: 0, count: 4, page: 10) == 3)
        #expect(KeyboardMarking.listTarget(for: .home, from: 3, count: 4, page: 10) == 0)
        #expect(KeyboardMarking.listTarget(for: .left, from: 1, count: 4, page: 10) == nil)
        #expect(K(keyCode: 125) == .down)
        #expect(K(keyCode: 0) == nil)
        #expect(KeyboardMarking.rowsFitting(260, rowHeight: 26) == 10)
        #expect(KeyboardMarking.rowsFitting(.greatestFiniteMagnitude, rowHeight: 26) == 100_000, "capped, not overflowing")
        #expect(KeyboardMarking.rowsFitting(.infinity, rowHeight: 26) == 1)
        #expect(KeyboardMarking.rowsFitting(100, rowHeight: 0) == 1)
    }

    @Test("Cursor keys in a grid of four columns")
    func gridTargets() {
        // 10 tiles: rows 0–3, 4–7, 8–9.
        func target(_ key: KeyboardMarking.CursorKey, _ from: Int) -> Int? {
            KeyboardMarking.gridTarget(for: key, from: from, count: 10, columns: 4, rows: 2)
        }
        #expect(target(.right, 3) == 4)
        #expect(target(.left, 0) == 0)
        #expect(target(.down, 1) == 5)
        #expect(target(.down, 7) == 9, "into the shorter last row: its last tile")
        #expect(target(.down, 9) == 9, "the bottom row stays")
        #expect(target(.up, 2) == 2, "the top row stays")
        #expect(target(.up, 6) == 2)
        #expect(target(.pageUp, 6) == 2, "to the same column in the top row")
        #expect(target(.pageDown, 0) == 8)
    }
}

/// The controller on a real table: what the keys do to its selection.
@Suite("Keyboard marking in a table")
@MainActor
struct KeyboardMarkingTableTests {
    private final class Rows: NSObject, NSTableViewDataSource {
        let count: Int
        init(_ count: Int) { self.count = count }
        func numberOfRows(in tableView: NSTableView) -> Int { count }
    }

    private func key(_ code: UInt16, _ text: String = "") throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, characters: text,
                                      charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    @Test("Space selects item by item, arrows move only the cursor, Esc stops")
    func marking() throws {
        let manager = KeyboardShortcutManager.shared
        let saved = manager.customBindings[.toggleSelection]
        manager.setBinding(.plain("space"), for: .toggleSelection)
        defer {
            if let saved { manager.setBinding(saved, for: .toggleSelection) } else { manager.resetToPresetDefault(.toggleSelection) }
        }

        let rows = Rows(5)
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.allowsMultipleSelection = true
        table.dataSource = rows
        table.reloadData()
        let controller = KeyboardMarkingController()
        controller.tableView = table
        controller.itemIDs = { ["a", "b", "c", "d", "e"] }

        table.selectRowIndexes([0], byExtendingSelection: false)
        controller.viewSelectionDidChange(["a"])

        #expect(controller.handleKeyDown(try key(49, " ")))
        #expect(table.selectedRowIndexes == [0])
        #expect(controller.state.cursorIndex(in: ["a", "b", "c", "d", "e"]) == 1)

        #expect(controller.handleKeyDown(try key(125)), "↓ moves the cursor")
        #expect(table.selectedRowIndexes == [0], "…and leaves the selection")
        #expect(controller.handleKeyDown(try key(49, " ")))
        #expect(table.selectedRowIndexes == [0, 2])

        #expect(controller.handleKeyDown(try key(53)), "Esc stops marking")
        #expect(!controller.isMarking)
        #expect(table.selectedRowIndexes == [0, 2], "and keeps the selection")
        #expect(!controller.handleKeyDown(try key(125)), "↓ is the table's own again")
    }

    @Test("A click, or a selection emptied from outside, stops marking")
    func endsMarking() throws {
        let manager = KeyboardShortcutManager.shared
        let saved = manager.customBindings[.toggleSelection]
        manager.setBinding(.plain("space"), for: .toggleSelection)
        defer {
            if let saved { manager.setBinding(saved, for: .toggleSelection) } else { manager.resetToPresetDefault(.toggleSelection) }
        }

        let rows = Rows(3)
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("name")))
        table.allowsMultipleSelection = true
        table.dataSource = rows
        table.reloadData()
        let controller = KeyboardMarkingController()
        controller.tableView = table
        controller.itemIDs = { ["a", "b", "c"] }

        controller.toggle()
        #expect(controller.isMarking)
        controller.mouseDown()
        #expect(!controller.isMarking)

        controller.toggle()
        controller.selectionWasSet(["a", "b"])
        #expect(controller.isMarking, "Select All keeps marking")
        controller.selectionWasSet([])
        #expect(!controller.isMarking, "Deselect All ends it")
    }
}

@Suite("Toggle Selection shortcut")
@MainActor
struct ToggleSelectionShortcutTests {
    @Test("Both presets use fn-Return, never Space")
    func defaults() {
        // Space is Quick Look to most people, whatever the preset.
        #expect(KeyboardShortcutManager.commanderDefaults[.toggleSelection] == .plain("enter"))
        #expect(KeyboardShortcutManager.finderDefaults[.toggleSelection] == .plain("enter"))
        #expect(KeyboardCommand.toggleSelection.section == .selection)
    }

    @Test("No preset gives one key to two commands")
    func noClashes() {
        for defaults in [KeyboardShortcutManager.finderDefaults, KeyboardShortcutManager.commanderDefaults] {
            let clashes = Dictionary(grouping: defaults, by: \.value).filter { $0.value.count > 1 }
            #expect(clashes.isEmpty, "\(clashes.values.map { $0.map(\.key.rawValue) })")
        }
    }

    @Test("fn-Return and Insert can be recorded")
    func newKeys() throws {
        func event(_ code: UInt16, _ text: String) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, characters: text,
                                          charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let enter = try #require(ShortcutBinding.from(try event(76, "\u{03}")))
        #expect(enter == .plain("enter"))
        #expect(enter.displayString == "⌤")
        #expect(enter.swiftUIShortcut != nil)

        let insert = try #require(ShortcutBinding.from(try event(114, "\u{F746}")))
        #expect(insert == .plain("insert"))
        #expect(insert.displayString == "Ins")
        #expect(ShortcutBinding.from(try event(36, "\r")) == .plain("return"), "Return stays Return")
    }
}
