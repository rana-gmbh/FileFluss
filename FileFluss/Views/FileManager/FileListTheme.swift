import AppKit
import FileFlussCore

/// The current layout's colours for the AppKit file lists.
///
/// The lists draw rows, headers and icons from AppKit callbacks, where no
/// SwiftUI environment is at hand, so the layout in use is kept here.
/// `AppState.mainWindowLayout` is the only writer.
@MainActor
enum FileListTheme {
    private(set) static var layout: MainWindowLayout = .load()
    private(set) static var palette = LayoutPalette.palette(for: layout)

    static func use(_ newLayout: MainWindowLayout) {
        layout = newLayout
        palette = .palette(for: newLayout)
    }

    /// Dates and sizes: figures of one width, so the columns read as columns.
    static func figureFont(ofSize size: CGFloat) -> NSFont {
        layout == .command
            ? .monospacedSystemFont(ofSize: size - 1, weight: .regular)
            : .monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    /// Look shared by the local and the cloud list. Called when a table is
    /// built and again when the layout changes.
    static func apply(to tableView: NSTableView) {
        tableView.style = .fullWidth
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.backgroundColor = palette.panel
        tableView.enclosingScrollView?.backgroundColor = palette.panel
        tableView.headerView?.needsDisplay = true
        tableView.enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
    }

    /// Restyles a table that is already on screen. Only the rows in view are
    /// drawn anew, so the scroll position and the selection stay.
    static func restyle(_ tableView: NSTableView) {
        apply(to: tableView)
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0, let rows = Range(visible) else { return }
        tableView.reloadData(
            forRowIndexes: IndexSet(integersIn: rows),
            columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns)
        )
    }

    /// Replaces the column's header cell with one drawn in the layout's
    /// colours, keeping title and alignment.
    static func styleHeader(of column: NSTableColumn, alignment: NSTextAlignment = .left, leadingInset: CGFloat = 0) {
        let cell = LayoutHeaderCell(textCell: column.title)
        cell.alignment = alignment
        cell.leadingInset = leadingInset
        column.headerCell = cell
    }
}

/// A row whose selection is a soft tint with dark text on it, instead of the
/// system's solid accent bar with white text.
final class LayoutRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("LayoutRow")

    static func make(for tableView: NSTableView) -> LayoutRowView {
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? LayoutRowView {
            return reused
        }
        let row = LayoutRowView()
        row.identifier = identifier
        return row
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let palette = FileListTheme.palette
        (isEmphasized ? palette.selection : palette.inactiveSelection).setFill()
        bounds.fill()
    }

    override func drawDraggingDestinationFeedback(in dirtyRect: NSRect) {
        let accent = FileListTheme.palette.accent
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 5, yRadius: 5)
        accent.withAlphaComponent(0.18).setFill()
        path.fill()
        path.lineWidth = 1.5
        accent.setStroke()
        path.stroke()
    }

    /// The tint is light in light mode and dark in dark mode, so the text
    /// keeps its ordinary colour on it.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

/// Column header in the layout's colours: a quiet title, the sort arrow, and
/// a hairline below.
final class LayoutHeaderCell: NSTableHeaderCell {
    /// What the column's cells leave free before their content.
    var leadingInset: CGFloat = 0

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let palette = FileListTheme.palette
        palette.columnHeader.setFill()
        cellFrame.fill()
        palette.line.setFill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
        guard flag else { return }
        FileListTheme.palette.ink.withAlphaComponent(0.06).setFill()
        cellFrame.fill(using: .sourceOver)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: FileListTheme.palette.muted,
            .paragraphStyle: paragraph,
        ])
        let height = title.size().height
        let arrow = sortArrow(in: controlView)
        var frame = cellFrame.insetBy(dx: 7, dy: 0)
        frame.origin.x += leadingInset
        frame.size.width -= leadingInset
        if arrow != nil { frame.size.width -= 14 }
        frame.origin.y = cellFrame.midY - height / 2
        frame.size.height = height
        title.draw(in: frame)

        guard let arrow else { return }
        let titleWidth = min(title.size().width, frame.width)
        // Beside the title, not at the far edge of a wide Name column.
        let x = alignment == .right ? cellFrame.maxX - 15 : frame.minX + titleWidth + 5
        let size = arrow.size
        arrow.draw(
            in: NSRect(x: x, y: cellFrame.midY - size.height / 2, width: size.width, height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
        )
    }

    /// Drawn with the title above; the header view's own call would add a
    /// second arrow.
    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) {}

    /// The arrow of the column the list is sorted by, nil for the others.
    private func sortArrow(in controlView: NSView) -> NSImage? {
        guard let table = (controlView as? NSTableHeaderView)?.tableView,
              let sort = table.sortDescriptors.first,
              let column = table.tableColumns.first(where: { $0.headerCell === self }),
              column.sortDescriptorPrototype?.key == sort.key else { return nil }
        let configuration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(.init(paletteColors: [FileListTheme.palette.muted]))
        return NSImage(systemSymbolName: sort.ascending ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }
}
