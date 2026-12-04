import AppKit

// MARK: - Rules

/// Picking items from the keyboard the way Total Commander does (issue #81):
/// Toggle Selection selects or deselects the item at the cursor, keeps the
/// rest of the selection, and moves the cursor to the next item. While the
/// user is marking like this, the arrow keys move only the cursor.
///
/// In a FileFluss panel the selection is also the keyboard cursor — an arrow
/// key selects the next item and drops the rest — so the cursor is kept here,
/// by item, apart from the selection. These are only the rules; the views
/// reach them through `KeyboardMarkingController`. The Windows app has the
/// same rules in `KeyboardMarking.cs`.
struct KeyboardMarking: Equatable {
    /// The item the cursor is on while marking; nil when not marking.
    private(set) var cursorID: String?
    /// The item last selected on its own: where the cursor is when not
    /// marking. Kept through Select All, so a toggle afterwards starts there
    /// and not at the end of the list.
    private(set) var lastSingleID: String?

    var isMarking: Bool { cursorID != nil }

    /// What a toggle leaves behind.
    struct Step: Equatable {
        var selection: Set<String>
        /// Where the cursor is now.
        var cursor: Int
    }

    func cursorIndex(in ids: [String]) -> Int? {
        guard let cursorID else { return nil }
        return ids.firstIndex(of: cursorID)
    }

    /// Notes a selection made some other way — a click, the arrow keys,
    /// Select All — so a later toggle starts at the item the user was on.
    mutating func noteSelection(_ selection: Set<String>) {
        if selection.count == 1 { lastSingleID = selection.first }
    }

    /// Selects or deselects the item at the cursor and moves the cursor to
    /// the next one; nil for an empty folder.
    ///
    /// Outside marking, a single selected item is only where the cursor is,
    /// so the first toggle selects it rather than taking it away. A larger
    /// selection, made with ⇧ or ⌘, is kept as it is. When the last selected
    /// item is deselected, marking ends and the item at the cursor becomes
    /// the selection, as in Total Commander, where a command acts on the item
    /// under the cursor when nothing is marked.
    mutating func toggle(ids: [String], selection: Set<String>) -> Step? {
        guard !ids.isEmpty else { return nil }
        let index: Int
        var marked: Set<String>
        if let current = cursorIndex(in: ids) {
            index = current
            marked = selection
        } else {
            if selection.count == 1, let only = selection.first, let at = ids.firstIndex(of: only) {
                index = at
            } else if let lastSingleID, let at = ids.firstIndex(of: lastSingleID) {
                index = at
            } else {
                index = 0
            }
            marked = selection.count > 1 ? selection : []
        }

        let id = ids[index]
        if marked.contains(id) {
            marked.remove(id)
        } else {
            marked.insert(id)
        }

        let next = min(index + 1, ids.count - 1)
        if marked.isEmpty {
            cursorID = nil
            lastSingleID = ids[next]
            return Step(selection: [ids[next]], cursor: next)
        }
        cursorID = ids[next]
        return Step(selection: marked, cursor: next)
    }

    mutating func moveCursor(to index: Int, in ids: [String]) {
        guard isMarking, ids.indices.contains(index) else { return }
        cursorID = ids[index]
    }

    /// Stops marking. The selection stays; the cursor's item is remembered
    /// for the next toggle.
    mutating func end() {
        if let cursorID { lastSingleID = cursorID }
        cursorID = nil
    }

    /// How many rows of `rowHeight` fit into `height`, at least one. A view
    /// that isn't on screen can report a height of zero or without bound.
    static func rowsFitting(_ height: CGFloat, rowHeight: CGFloat) -> Int {
        guard rowHeight > 0, height.isFinite, height > 0 else { return 1 }
        return max(1, Int(min(height / rowHeight, 100_000)))
    }

    /// Where a cursor key takes the cursor in a list, or nil for a key that
    /// doesn't move it. `page` is the number of rows a page moves.
    static func listTarget(for key: CursorKey, from index: Int, count: Int, page: Int) -> Int? {
        guard count > 0 else { return nil }
        let target: Int
        switch key {
        case .up: target = index - 1
        case .down: target = index + 1
        case .pageUp: target = index - max(1, page)
        case .pageDown: target = index + max(1, page)
        case .home: target = 0
        case .end: target = count - 1
        case .left, .right: return nil
        }
        return min(max(target, 0), count - 1)
    }

    /// Where a cursor key takes the cursor in a grid of `columns` tiles a
    /// row, `rows` rows to a page. Up in the top row and down in the bottom
    /// row stay where they are, as in Finder; down into a shorter last row
    /// lands on its last tile.
    static func gridTarget(for key: CursorKey, from index: Int, count: Int, columns: Int, rows: Int) -> Int? {
        guard count > 0 else { return nil }
        let columns = max(1, columns)
        let lastRow = (count - 1) / columns
        let row = index / columns
        let target: Int
        switch key {
        case .left: target = index - 1
        case .right: target = index + 1
        case .up: target = row == 0 ? index : index - columns
        case .down: target = row == lastRow ? index : index + columns
        case .pageUp: target = index - columns * max(1, rows)
        case .pageDown: target = index + columns * max(1, rows)
        case .home: target = 0
        case .end: target = count - 1
        }
        if key == .pageUp, target < 0 { return index % columns }
        return min(max(target, 0), count - 1)
    }

    enum CursorKey: Equatable {
        case up, down, left, right, pageUp, pageDown, home, end

        init?(keyCode: UInt16) {
            switch keyCode {
            case 126: self = .up
            case 125: self = .down
            case 123: self = .left
            case 124: self = .right
            case 116: self = .pageUp
            case 121: self = .pageDown
            case 115: self = .home
            case 119: self = .end
            default: return nil
            }
        }
    }
}

// MARK: - Controller

/// Runs keyboard marking for one panel's list or gallery. The coordinator
/// owns it and tells it what happens to the items and the selection; the
/// view hands it the keys and clicks.
@MainActor
final class KeyboardMarkingController {
    private(set) var state = KeyboardMarking()
    /// The IDs of the items shown, in order.
    var itemIDs: () -> [String] = { [] }
    weak var tableView: NSTableView?
    weak var galleryView: FileGalleryView?
    /// Passes on a selection the controller made. A table reports it to its
    /// delegate by itself; a gallery set from code doesn't.
    var selectionApplied: () -> Void = {}

    private var isApplying = false
    private let outline = MarkingCursorOutline()

    var isMarking: Bool { state.isMarking }

    // MARK: Keys and clicks

    /// Toggle Selection, and while marking the keys that move the cursor and
    /// Esc, which stops. Returns whether the key was used.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        if KeyboardShortcutManager.shared.isToggleSelection(event) {
            toggle()
            return true
        }
        guard state.isMarking else { return false }
        let ids = itemIDs()
        guard let index = state.cursorIndex(in: ids) else {
            end()
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard modifiers.isEmpty else { return false }
        if event.keyCode == 53 {
            end()
            return true
        }
        guard let key = KeyboardMarking.CursorKey(keyCode: event.keyCode),
              let target = target(for: key, from: index, count: ids.count) else { return false }
        state.moveCursor(to: target, in: ids)
        showCursor(scrollingTo: target)
        return true
    }

    /// Toggle Selection bound to a combination the window offers as a key
    /// equivalent, such as one with ⌘.
    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard KeyboardShortcutManager.shared.isToggleSelection(event) else { return false }
        toggle()
        return true
    }

    /// A click selects the ordinary way, so marking stops.
    func mouseDown() {
        if state.isMarking { end() }
    }

    /// The view gained or lost keyboard focus: the outline's colour follows
    /// the selection's.
    func focusDidChange() {
        outline.needsDisplay = true
    }

    // MARK: Toggling

    func toggle() {
        let ids = itemIDs()
        guard let step = state.toggle(ids: ids, selection: currentSelection(in: ids)) else { return }
        apply(step.selection, ids: ids)
        showCursor(scrollingTo: step.cursor)
    }

    func end() {
        state.end()
        showCursor()
    }

    // MARK: What the coordinator reports

    /// The view changed the selection itself: a click, ⇧ with an arrow key,
    /// typing a name. That's ordinary selecting again.
    func viewSelectionDidChange(_ selection: Set<String>) {
        guard !isApplying else { return }
        if state.isMarking { end() }
        state.noteSelection(selection)
    }

    /// The selection was set from outside the view: Select All, Deselect
    /// All, a refresh. Marking goes on unless nothing is selected any more.
    func selectionWasSet(_ selection: Set<String>) {
        if state.isMarking {
            if selection.isEmpty { end() }
        } else {
            state.noteSelection(selection)
        }
    }

    /// The listing changed. Marking goes on while the cursor's item is still there.
    func itemsDidChange() {
        guard state.isMarking else { return }
        if state.cursorIndex(in: itemIDs()) == nil {
            end()
        } else {
            showCursor()
        }
    }

    /// Rows were redrawn at another size: the outline moves with its row.
    func layoutDidChange() {
        if state.isMarking { showCursor() }
    }

    // MARK: Private

    private func currentSelection(in ids: [String]) -> Set<String> {
        if let tableView {
            return Set(tableView.selectedRowIndexes.compactMap { $0 < ids.count ? ids[$0] : nil })
        }
        if let galleryView {
            return Set(galleryView.selectionIndexPaths.compactMap { $0.item < ids.count ? ids[$0.item] : nil })
        }
        return []
    }

    private func apply(_ selection: Set<String>, ids: [String]) {
        var indexes = IndexSet()
        for (index, id) in ids.enumerated() where selection.contains(id) {
            indexes.insert(index)
        }
        isApplying = true
        defer { isApplying = false }
        if let tableView {
            tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        } else if let galleryView {
            galleryView.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
            selectionApplied()
        }
    }

    private func showCursor(scrollingTo target: Int? = nil) {
        let index = state.cursorIndex(in: itemIDs())
        if let tableView {
            // Scrolled first: rows that come into view are added on top.
            if let target { tableView.scrollRowToVisible(target) }
            if let index {
                outline.show(on: tableView, row: index)
            } else {
                outline.hide()
            }
        } else if let galleryView {
            galleryView.cursorIndex = index
            if let target, target < galleryView.numberOfItems(inSection: 0) {
                galleryView.scrollToItems(at: [IndexPath(item: target, section: 0)], scrollPosition: .nearestHorizontalEdge)
            }
        }
    }

    private func target(for key: KeyboardMarking.CursorKey, from index: Int, count: Int) -> Int? {
        if let tableView {
            let rowHeight = tableView.rowHeight + tableView.intercellSpacing.height
            // A page leaves one row of the last page in view, as scrolling does.
            let page = KeyboardMarking.rowsFitting(tableView.visibleRect.height, rowHeight: rowHeight) - 1
            return KeyboardMarking.listTarget(for: key, from: index, count: count, page: page)
        }
        if let galleryView {
            let (columns, rows) = galleryView.gridShape(itemCount: count)
            return KeyboardMarking.gridTarget(for: key, from: index, count: count, columns: columns, rows: rows)
        }
        return nil
    }
}

// MARK: - Outline

/// The cursor while marking: an outline around one row, laid over the table
/// so it shows on selected and unselected rows alike. Only the row's size,
/// so a long listing doesn't get a layer as tall as itself.
final class MarkingCursorOutline: NSView {
    /// Where a `.inset` table draws its selection inside a row.
    private static let horizontalInset: CGFloat = 10
    private static let cornerRadius: CGFloat = 5

    private weak var table: NSTableView?
    private var row = -1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // In front of every row, also rows the table adds later while scrolling.
        wantsLayer = true
        layer?.zPosition = 10
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    /// Clicks go to the row underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(on tableView: NSTableView, row: Int) {
        guard row < tableView.numberOfRows else {
            hide()
            return
        }
        if superview !== tableView {
            removeFromSuperview()
        }
        tableView.addSubview(self, positioned: .above, relativeTo: nil)
        table = tableView
        self.row = row
        autoresizingMask = [.width]
        frame = tableView.rect(ofRow: row).insetBy(dx: Self.horizontalInset, dy: 0)
        isHidden = false
        needsDisplay = true
    }

    func hide() {
        isHidden = true
        row = -1
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let table, row >= 0 else { return }
        // On a selected row of the focused table the selection is the accent
        // colour, which an accent outline would vanish into.
        let onEmphasizedSelection = table.isRowSelected(row)
            && table.window?.isKeyWindow == true
            && table.window?.firstResponder === table
        let colour: NSColor = onEmphasizedSelection ? .alternateSelectedControlTextColor : .controlAccentColor
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        path.lineWidth = 2
        colour.setStroke()
        path.stroke()
    }
}
