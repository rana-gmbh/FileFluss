import SwiftUI
import FileFlussCore
import AppKit
import UniformTypeIdentifiers
import QuickLookUI

// MARK: - NSViewRepresentable Bridge

struct NativeFileList: NSViewRepresentable {
    let items: [FileItem]
    let currentDirectory: URL
    let panelSide: PanelSide
    var hideFileExtensions: Bool = false
    @Binding var selectedIDs: Set<String>
    var quickLookController: QuickLookController?
    var onDoubleClick: (FileItem) -> Void
    /// A drag has hovered over this folder long enough that it should open,
    /// so the user can carry the drag on into it (issue #47).
    var onSpringLoadFolder: ((FileItem) -> Void)?
    var onDrop: ([FileItem], URL) -> Void
    var onKeySpace: () -> Void
    var onDelete: (() -> Void)?
    var onCopyToOtherPanel: (([FileItem]) -> Void)?
    var onMoveToOtherPanel: (([FileItem]) -> Void)?
    var onCalculateFolderSize: ((FileItem) -> Void)?
    var onShowPackageContents: ((FileItem) -> Void)?
    var onAddToFavorites: ((FileItem) -> Void)?
    var onSortChanged: ((String, Bool) -> Void)?
    var onBecameActive: (() -> Void)?
    /// Offers a promise drop to the cloud-panel flow; returns false when
    /// that flow isn't the source, and the generic receiver takes it instead.
    var onReceivePromises: ((URL) -> Bool)?
    var onCreateFolder: (() -> Void)?
    var onRename: ((FileItem) -> Void)?
    var onOpenInFinder: (([FileItem]) -> Void)?
    /// Right-click → Open in Terminal. Empty when the click wasn't on a
    /// row, which means "the folder on screen".
    var onOpenInTerminal: (([FileItem]) -> Void)?
    /// Bumped by AppState after a navigation that should keep keyboard focus in
    /// this panel. A change drives `updateNSView` to re-take first responder,
    /// which survives the table being rebuilt during navigation.
    var focusToken: UUID?
    /// Hides the "Copy/Move to other Panel" context-menu items when only one
    /// pane is shown.
    var singlePaneMode: Bool = false
    /// True while the panel shows the inside of an archive. The listing is
    /// then read-only, and the rows have no files behind them until an entry
    /// is unpacked — so every write action is withheld and a drag hands over
    /// file promises instead of URLs.
    var archiveMode: Bool = false
    /// What a drag out of an archive needs in order to unpack an entry,
    /// snapshot so the promise can be fulfilled off the main actor.
    var archiveDragPlan: ArchiveDragPlan?
    var onCompress: (([FileItem], ArchiveCreationFormat) -> Void)?
    var onExtractHere: ((FileItem) -> Void)?
    var onExtractToOtherPanel: (([FileItem]) -> Void)?
    /// Called when a dropped file promise has been written. Returns the
    /// panel to a fresh listing and reports a failure.
    var onPromisedFilesReceived: ((Error?) -> Void)?
    /// Right-click → Open With: the selection and the application chosen.
    var onOpenWith: (([FileItem], URL) -> Void)?
    /// Rows or tiles. Fixed for the life of the view: the panel gives the
    /// list an `.id` of the mode, so switching builds the other kind afresh.
    var viewMode: FileViewMode = .list
    /// The main window's layout. The list takes its colours from
    /// `FileListTheme`; this is what tells it that they changed.
    var layout: MainWindowLayout = .traditional
    /// The tags of the items that have any, by item ID. Arrives after the
    /// listing, so rows are drawn first and gain their dots a moment later.
    var tags: [String: [FileTag]] = [:]
    /// Right-click → Tags: the items and what to do to their tags.
    var onChangeTags: (([FileItem], TagChange) -> Void)?

    func makeCoordinator() -> FileTableCoordinator {
        FileTableCoordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        coordinator.appliedLayout = layout
        if viewMode == .gallery {
            return makeGallery(coordinator: coordinator)
        }

        let tableView = FileTableView()
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.rowHeight = FileListRowSizePrefs.current.rowHeight
        tableView.intercellSpacing = NSSize(width: 10, height: 4)
        tableView.headerView = NSTableHeaderView()

        // Name column (always visible)
        let nameCol = NSTableColumn(identifier: .nameColumn)
        nameCol.title = L10n.text("Name")
        nameCol.minWidth = FileListNameColumn.minWidth
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true, selector: #selector(NSString.localizedStandardCompare(_:)))
        tableView.addTableColumn(nameCol)

        // Date Modified
        let dateCol = NSTableColumn(identifier: .dateColumn)
        dateCol.title = L10n.text("Date Modified")
        dateCol.width = 160
        dateCol.minWidth = 100
        dateCol.sortDescriptorPrototype = NSSortDescriptor(key: "date", ascending: true)
        tableView.addTableColumn(dateCol)

        // Date Created
        let dateCreatedCol = NSTableColumn(identifier: .dateCreatedColumn)
        dateCreatedCol.title = L10n.text("Date Created")
        dateCreatedCol.width = 160
        dateCreatedCol.minWidth = 100
        dateCreatedCol.sortDescriptorPrototype = NSSortDescriptor(key: "dateCreated", ascending: true)
        tableView.addTableColumn(dateCreatedCol)

        // Size
        let sizeCol = NSTableColumn(identifier: .sizeColumn)
        sizeCol.title = L10n.text("Size")
        sizeCol.width = 80
        sizeCol.minWidth = 60
        sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: true)
        tableView.addTableColumn(sizeCol)

        // Kind
        let kindCol = NSTableColumn(identifier: .kindColumn)
        kindCol.title = L10n.text("Kind")
        kindCol.width = 120
        kindCol.minWidth = 80
        kindCol.sortDescriptorPrototype = NSSortDescriptor(key: "kind", ascending: true, selector: #selector(NSString.localizedStandardCompare(_:)))
        tableView.addTableColumn(kindCol)

        for column in tableView.tableColumns {
            FileListTheme.styleHeader(
                of: column,
                alignment: column === sizeCol ? .right : .left,
                leadingInset: column === nameCol ? FileListNameColumn.leadingInset : 0
            )
        }
        coordinator.applyColumnVisibility(to: tableView)

        // Header context menu — right-click on a column header to toggle visibility
        let headerMenu = NSMenu()
        headerMenu.delegate = coordinator
        coordinator.headerMenu = headerMenu
        tableView.headerView?.menu = headerMenu

        // The Name column stretches to fill
        tableView.sizeLastColumnToFit()

        // Data source & delegate
        tableView.dataSource = coordinator
        tableView.delegate = coordinator

        // Double-click
        tableView.doubleAction = #selector(coordinator.handleDoubleClick(_:))
        tableView.target = coordinator

        // Register for drop (file URLs + file promises from cloud panels)
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        tableView.registerForDraggedTypes([.fileURL] + promiseTypes)
        tableView.setDraggingSourceOperationMask(.every, forLocal: true)
        tableView.setDraggingSourceOperationMask(.every, forLocal: false)

        // Space key callback
        tableView.onSpaceKey = { [weak coordinator] in
            coordinator?.onKeySpace?()
        }

        // Delete callback (Cmd+Delete)
        tableView.onDelete = { [weak coordinator] in
            coordinator?.onDelete?()
        }

        // Became active callback (first responder)
        tableView.onBecameFirstResponder = { [weak coordinator] in
            coordinator?.onBecameActive?()
        }

        tableView.onDragLeft = { [weak coordinator] in
            coordinator?.cancelSpringLoad()
        }

        // Quick Look controller
        if let qlController = quickLookController {
            tableView.quickLookController = qlController
            qlController.sourceView = tableView
        }

        // Context menu
        let menu = NSMenu()
        menu.delegate = coordinator
        tableView.menu = menu

        // Scroll view
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        FileListTheme.apply(to: tableView)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        coordinator.tableView = tableView
        tableView.marking = coordinator.marking
        coordinator.marking.tableView = tableView
        coordinator.installNameColumnResizing(scrollView: scrollView)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator

        // Update callbacks
        coordinator.currentDirectory = currentDirectory
        coordinator.panelSide = panelSide
        coordinator.onDoubleClick = onDoubleClick
        coordinator.onDrop = onDrop
        coordinator.onKeySpace = onKeySpace
        coordinator.onDelete = onDelete
        coordinator.onCopyToOtherPanel = onCopyToOtherPanel
        coordinator.onMoveToOtherPanel = onMoveToOtherPanel
        coordinator.onCalculateFolderSize = onCalculateFolderSize
        coordinator.onShowPackageContents = onShowPackageContents
        coordinator.onAddToFavorites = onAddToFavorites
        coordinator.onSortChanged = onSortChanged
        coordinator.onBecameActive = onBecameActive
        coordinator.onReceivePromises = onReceivePromises
        coordinator.onCreateFolder = onCreateFolder
        coordinator.onRename = onRename
        coordinator.onOpenInFinder = onOpenInFinder
        coordinator.onOpenInTerminal = onOpenInTerminal
        coordinator.onSpringLoadFolder = onSpringLoadFolder
        coordinator.singlePaneMode = singlePaneMode
        coordinator.archiveMode = archiveMode
        coordinator.archiveDragPlan = archiveDragPlan
        coordinator.onCompress = onCompress
        coordinator.onExtractHere = onExtractHere
        coordinator.onExtractToOtherPanel = onExtractToOtherPanel
        coordinator.onPromisedFilesReceived = onPromisedFilesReceived
        coordinator.onOpenWith = onOpenWith
        coordinator.onChangeTags = onChangeTags
        coordinator.selectedIDs = _selectedIDs
        let tagsChanged = coordinator.tags != tags
        coordinator.tags = tags

        // Update data. Diff in a single pass — comparing via `.map(\.id) != …`
        // three times allocates six arrays per refresh on large directories.
        let itemsChanged: Bool = {
            if coordinator.items.count != items.count { return true }
            for (a, b) in zip(coordinator.items, items) {
                if a.id != b.id || a.name != b.name || a.modificationDate != b.modificationDate {
                    return true
                }
            }
            return false
        }()

        let extensionPrefChanged = coordinator.hideFileExtensions != hideFileExtensions
        coordinator.hideFileExtensions = hideFileExtensions

        coordinator.items = items

        let layoutChanged = coordinator.appliedLayout != layout
        coordinator.appliedLayout = layout

        if let galleryView = coordinator.galleryView {
            if layoutChanged { galleryView.applyTheme() }
            coordinator.updateGallery(
                galleryView,
                itemsChanged: itemsChanged || extensionPrefChanged || layoutChanged,
                selectedIDs: selectedIDs,
                location: currentDirectory.path,
                focusToken: focusToken
            )
            if tagsChanged, !(itemsChanged || extensionPrefChanged) {
                coordinator.refreshVisibleTags()
            }
            return
        }
        guard let tableView = coordinator.tableView else { return }
        if layoutChanged { FileListTheme.restyle(tableView) }

        if itemsChanged || extensionPrefChanged {
            tableView.reloadData()
            // Items changing may shift the longest filename — re-floor
            // the Name column so Auto Resize stays accurate.
            coordinator.applyNameColumnAutoResize()
            coordinator.marking.itemsDidChange()
        } else if tagsChanged {
            // Tags arrive after the rows. Only the rows on screen need
            // touching, and nothing is reloaded for it.
            coordinator.refreshVisibleTags()
        }

        // Sync selection from SwiftUI → NSTableView (only if they differ).
        // Bounds-checked: a refresh that shrinks the listing while rows are
        // selected would otherwise index past the end and crash. The cloud
        // list already guards this the same way.
        let currentNSSelection = Set(tableView.selectedRowIndexes.compactMap { idx -> String? in
            guard idx < items.count else { return nil }
            return items[idx].id
        })
        if currentNSSelection != selectedIDs {
            let indexSet = NSMutableIndexSet()
            for (index, item) in items.enumerated() {
                if selectedIDs.contains(item.id) {
                    indexSet.add(index)
                }
            }
            coordinator.suppressSelectionUpdate = true
            tableView.selectRowIndexes(indexSet as IndexSet, byExtendingSelection: false)
            coordinator.suppressSelectionUpdate = false
            coordinator.marking.selectionWasSet(selectedIDs)
        }

        // The table outlives a navigation, so it has to be moved by hand: to
        // the selected row when going up, otherwise to the top.
        if coordinator.lastDirectory != currentDirectory {
            coordinator.lastDirectory = currentDirectory
            coordinator.marking.end()
            if tableView.numberOfRows > 0 {
                tableView.scrollRowToVisible(tableView.selectedRowIndexes.first ?? 0)
            }
        }

        // A navigation asked this panel to keep keyboard focus. The token
        // changes once per request; whichever table is current (even one just
        // rebuilt by the navigation) re-takes real first responder here.
        if let focusToken, focusToken != coordinator.lastFocusToken {
            coordinator.lastFocusToken = focusToken
            coordinator.focusTableViewSoon()
        }
    }
}

// MARK: - Custom NSTableView (handles Space key)

class FileTableView: NSTableView {
    var onSpaceKey: (() -> Void)?
    /// Called when a drag leaves or ends. `validateDrop` tells the
    /// coordinator where the cursor is, but never that it has gone, so a
    /// pending spring-load would otherwise open a folder after the drag was
    /// already over somewhere else.
    var onDragLeft: (() -> Void)?
    var onDelete: (() -> Void)?
    var onBecameFirstResponder: (() -> Void)?
    var quickLookController: QuickLookController?
    /// Toggle Selection and the cursor it brings (issue #81).
    weak var marking: KeyboardMarkingController?

    override func keyDown(with event: NSEvent) {
        if KeyboardShortcutManager.shared.isQuickLook(event) {
            onSpaceKey?()
        } else if marking?.handleKeyDown(event) == true {
            return
        } else if event.keyCode == 51 && event.modifierFlags.contains(.command) {
            // Cmd+Delete
            onDelete?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragLeft?()
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDragLeft?()
        // No `super` call. `draggingEnded(_:)` is an optional
        // NSDraggingDestination method that NSTableView doesn't implement,
        // so passing it on raised "unrecognized selector" and aborted the
        // app the moment AppKit delivered it — which dragging an entry out
        // of an archive to the other panel reliably did.
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // When this table already owns keyboard focus, handle the Open Folder /
        // Parent Directory shortcuts here instead of letting them reach the
        // menu. Going through the menu resigns first responder (menu tracking),
        // which leaves the arrow keys dead until the user clicks back in.
        // Posting the command keeps focus on the table the whole time.
        if window?.firstResponder === self {
            if let command = KeyboardShortcutManager.shared.navigationCommand(for: event) {
                NotificationCenter.default.post(name: command.notification, object: nil)
                return true
            }
            if marking?.handleKeyEquivalent(event) == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onBecameFirstResponder?()
            marking?.focusDidChange()
        }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { marking?.focusDidChange() }
        return result
    }

    override func mouseDown(with event: NSEvent) {
        onBecameFirstResponder?()
        marking?.mouseDown()
        super.mouseDown(with: event)
    }

    // MARK: - QLPreviewPanel support

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = quickLookController
            panel.delegate = quickLookController
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    // MARK: - Responder-chain Cut / Copy / Paste
    //
    // SwiftUI's menu-level `.keyboardShortcut` for ⌘C/⌘X/⌘V never wins
    // against the responder chain: macOS routes those keys via the
    // `copy:` / `cut:` / `paste:` selectors to the first responder before
    // checking menu key equivalents. By implementing those actions here
    // and posting our keyboard-command notifications, the same handlers
    // that drive the menu items run when the table is focused. Standard
    // text fields keep their own behaviour because they implement these
    // selectors themselves.

    @objc func copy(_ sender: Any?) {
        NSLog("[FileFluss] FileTableView.copy(_:) invoked")
        NotificationCenter.default.post(name: KeyboardCommand.copyFiles.notification, object: nil)
    }

    @objc func cut(_ sender: Any?) {
        NSLog("[FileFluss] FileTableView.cut(_:) invoked")
        NotificationCenter.default.post(name: KeyboardCommand.cutFiles.notification, object: nil)
    }

    @objc func paste(_ sender: Any?) {
        NSLog("[FileFluss] FileTableView.paste(_:) invoked")
        NotificationCenter.default.post(name: KeyboardCommand.pasteFiles.notification, object: nil)
    }

    /// Gate the Edit-menu items (and ⌘C/⌘X/⌘V) on whether anything is
    /// selected / clipboard has contents. Without this AppKit greys out
    /// items it doesn't know how to validate.
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)):
            return numberOfSelectedRows > 0
        case #selector(paste(_:)):
            // Allow paste when our in-app clipboard has anything, or when
            // the system pasteboard has file URLs from another app.
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
}

// MARK: - Coordinator (DataSource + Delegate)

@MainActor
class FileTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var items: [FileItem] = []
    /// The layout whose colours the view shows.
    var appliedLayout: MainWindowLayout = .traditional
    var selectedIDs: Binding<Set<String>>?
    var currentDirectory: URL?
    var panelSide: PanelSide = .left
    /// When true, file rows render their name without the extension.
    /// Folders are always shown verbatim.
    var hideFileExtensions: Bool = false

    func displayedName(for item: FileItem) -> String {
        guard hideFileExtensions, !item.isDirectory else { return item.name }
        let stripped = (item.name as NSString).deletingPathExtension
        return stripped.isEmpty ? item.name : stripped
    }
    var onDoubleClick: ((FileItem) -> Void)?
    var onDrop: (([FileItem], URL) -> Void)?
    var onKeySpace: (() -> Void)?
    var onDelete: (() -> Void)?
    var onCopyToOtherPanel: (([FileItem]) -> Void)?
    var onMoveToOtherPanel: (([FileItem]) -> Void)?
    var onCalculateFolderSize: ((FileItem) -> Void)?
    var onShowPackageContents: ((FileItem) -> Void)?
    var onAddToFavorites: ((FileItem) -> Void)?
    var onSortChanged: ((String, Bool) -> Void)?
    var onBecameActive: (() -> Void)?
    var onReceivePromises: ((URL) -> Bool)?
    var onCreateFolder: (() -> Void)?
    var onRename: ((FileItem) -> Void)?
    var onOpenInFinder: (([FileItem]) -> Void)?
    var onOpenInTerminal: (([FileItem]) -> Void)?
    var onCompress: (([FileItem], ArchiveCreationFormat) -> Void)?
    var onExtractHere: ((FileItem) -> Void)?
    var onExtractToOtherPanel: (([FileItem]) -> Void)?
    var onPromisedFilesReceived: ((Error?) -> Void)?
    /// Right-click → Open With: the selection and the application chosen.
    var onOpenWith: (([FileItem], URL) -> Void)?
    var onChangeTags: (([FileItem], TagChange) -> Void)?
    var tags: [String: [FileTag]] = [:]
    var archiveMode = false
    var archiveDragPlan: ArchiveDragPlan?
    let archivePromiseDelegate = ArchiveFilePromiseDelegate()
    var onSpringLoadFolder: ((FileItem) -> Void)?
    var singlePaneMode = false
    weak var tableView: FileTableView?
    /// Set instead of `tableView` when the panel shows a gallery. Exactly
    /// one of the two exists for a coordinator's lifetime.
    weak var galleryView: FileGalleryView?
    /// Tile size the gallery is currently drawn at.
    var galleryMetrics: FileGalleryMetrics?
    var suppressSelectionUpdate = false
    weak var headerMenu: NSMenu?
    nonisolated(unsafe) private var columnsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var boundsObserver: NSObjectProtocol?
    nonisolated(unsafe) private var frameObserver: NSObjectProtocol?
    nonisolated(unsafe) private var activationObserver: NSObjectProtocol?
    nonisolated(unsafe) private var deminiaturizeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var rowSizeObserver: NSObjectProtocol?
    /// Toggle Selection: the keyboard cursor and marking (issue #81).
    let marking = KeyboardMarkingController()
    nonisolated(unsafe) private var toggleSelectionObserver: NSObjectProtocol?

    // Resolved items being dragged (set when drag starts)
    private var currentDragItems: [FileItem] = []
    // Parallel set of IDs for the active drag. Cheaper than a linear search
    // through `currentDragItems` on every cursor move during validateDrop.
    private var currentDragItemIDs: Set<String> = []
    private let springLoad = SpringLoadTimer()

    override init() {
        super.init()
        columnsObserver = NotificationCenter.default.addObserver(
            forName: .fileListColumnsChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Only reapply when the local-panel prefs changed.
            if let forCloud = note.object as? Bool, forCloud { return }
            MainActor.assumeIsolated {
                guard let self, let tableView = self.tableView else { return }
                self.applyColumnVisibility(to: tableView)
            }
        }
        rowSizeObserver = NotificationCenter.default.addObserver(
            forName: .fileListRowSizeChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyRowSize()
            }
        }
        marking.itemIDs = { [weak self] in self?.items.map(\.id) ?? [] }
        marking.selectionApplied = { [weak self] in self?.gallerySelectionDidChange() }
        // Edit → Toggle Selection, chosen from the menu or typed with the
        // focus somewhere else. Sent with the active panel's side.
        toggleSelectionObserver = NotificationCenter.default.addObserver(
            forName: KeyboardCommand.toggleSelection.notification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let side = note.object as? PanelSide
            MainActor.assumeIsolated {
                guard let self, side == self.panelSide,
                      (self.tableView?.window ?? self.galleryView?.window) != nil else { return }
                self.marking.toggle()
            }
        }
    }

    /// The last navigation focus token we acted on, so `updateNSView` only
    /// re-takes focus once per request (not on every unrelated update).
    var lastFocusToken: UUID?
    var lastDirectory: URL?
    /// The folder the gallery last scrolled for, by path.
    var lastGalleryLocation: String?

    @MainActor
    func focusTableViewSoon() {
        forceFocus(attemptsLeft: 6)
    }

    /// Make the table the *real* first responder after a navigation. A single
    /// `makeFirstResponder` doesn't hold: navigation can rebuild the table and
    /// SwiftUI's hosting view reclaims first responder, leaving the table only
    /// optically focused (focus ring, but the arrow keys are dead until the
    /// user tabs into it). Re-asserting across the next few run-loop turns lets
    /// the final assert land after SwiftUI has settled, so focus genuinely
    /// sticks. Also plants a selection anchor so the arrow keys have a row to
    /// move from (mirrors what tabbing into the table does).
    @MainActor
    private func forceFocus(attemptsLeft: Int) {
        if let tableView, let window = tableView.window {
            if tableView.selectedRow < 0 && tableView.numberOfRows > 0 {
                tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                tableView.scrollRowToVisible(0)
            }
            if window.firstResponder !== tableView {
                window.makeFirstResponder(tableView)
            }
        } else if let galleryView, let window = galleryView.window {
            if galleryView.selectionIndexPaths.isEmpty && !items.isEmpty {
                let first = IndexPath(item: 0, section: 0)
                galleryView.selectionIndexPaths = [first]
                gallerySelectionDidChange()
                galleryView.scrollToItems(at: [first], scrollPosition: .nearestHorizontalEdge)
            }
            if window.firstResponder !== galleryView {
                window.makeFirstResponder(galleryView)
            }
        }
        guard attemptsLeft > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.forceFocus(attemptsLeft: attemptsLeft - 1)
        }
    }

    @MainActor
    private func applyRowSize() {
        if let galleryView {
            let metrics = FileGalleryMetrics()
            galleryMetrics = metrics
            galleryView.apply(metrics)
            return
        }
        guard let tableView else { return }
        tableView.rowHeight = FileListRowSizePrefs.current.rowHeight
        // reloadData re-routes through `viewFor:row:` so each cell's
        // text field picks up the freshly-sized font.
        tableView.reloadData()
        marking.layoutDidChange()
    }

    deinit {
        let nc = NotificationCenter.default
        if let columnsObserver { nc.removeObserver(columnsObserver) }
        if let boundsObserver { nc.removeObserver(boundsObserver) }
        if let frameObserver { nc.removeObserver(frameObserver) }
        if let activationObserver { nc.removeObserver(activationObserver) }
        if let deminiaturizeObserver { nc.removeObserver(deminiaturizeObserver) }
        if let rowSizeObserver { nc.removeObserver(rowSizeObserver) }
        if let toggleSelectionObserver { nc.removeObserver(toggleSelectionObserver) }
    }

    /// Keep the Name column sized to fit the panel as the scroll view's clip
    /// view resizes (HSplitView drag, window resize) and when the app/window
    /// returns to the foreground after being hidden or minimized.
    func installNameColumnResizing(scrollView: NSScrollView) {
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true

        let nc = NotificationCenter.default
        let resize: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyNameColumnAutoResize()
            }
        }
        boundsObserver = nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main, using: resize)
        frameObserver = nc.addObserver(forName: NSView.frameDidChangeNotification, object: clipView, queue: .main, using: resize)
        activationObserver = nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: resize)
        deminiaturizeObserver = nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main, using: resize)

        // Initial fit, after the scroll view has been placed in the view tree.
        DispatchQueue.main.async { [weak self] in
            self?.applyNameColumnAutoResize()
        }
    }

    func applyColumnVisibility(to tableView: NSTableView) {
        let visible = FileListColumnPrefs.visibleColumns(forCloud: false)
        for column in tableView.tableColumns {
            switch column.identifier {
            case .dateColumn:
                column.isHidden = !visible.contains(.dateModified)
            case .dateCreatedColumn:
                column.isHidden = !visible.contains(.dateCreated)
            case .sizeColumn:
                column.isHidden = !visible.contains(.size)
            case .kindColumn:
                column.isHidden = !visible.contains(.kind)
            default:
                break
            }
        }
        applyNameColumnAutoResize()
    }

    /// Re-runs the Name-column elastic sizing with a floor derived from
    /// the current items when the Auto Resize preference is on for the
    /// local file list.
    /// Cached widest-name measurement, keyed by the listing it was taken
    /// from. Scrolling posts a bounds change on every tick, and measuring
    /// every filename in a 10k-file folder per tick is what turns a scroll
    /// into a judder — the answer only changes when the items do.
    private var cachedNameFloor: CGFloat?
    private var cachedNameFloorCount: Int = -1
    private var cachedNameFloorFirst: String?
    private var cachedNameFloorLast: String?

    func applyNameColumnAutoResize() {
        guard let tableView else { return }
        var floor: CGFloat?
        if FileListColumnPrefs.nameAutoResize(forCloud: false) {
            // Cheap identity check on the listing: count plus first and last
            // name. A rename that changes neither can't change the widest
            // name enough to matter, and the next real reload refreshes it.
            if cachedNameFloorCount == items.count,
               cachedNameFloorFirst == items.first?.name,
               cachedNameFloorLast == items.last?.name,
               let cached = cachedNameFloor {
                floor = cached
            } else {
                let measured = FileListNameColumn.widestRequiredWidth(forNames: items.map(\.name))
                cachedNameFloor = measured
                cachedNameFloorCount = items.count
                cachedNameFloorFirst = items.first?.name
                cachedNameFloorLast = items.last?.name
                floor = measured
            }
        }
        FileListNameColumn.resizeNameColumn(in: tableView, nameColumnID: .nameColumn, floor: floor)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    // MARK: - Data Source

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    // MARK: - Delegate (cell views)

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        LayoutRowView.make(for: tableView)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count, let columnID = tableColumn?.identifier else { return nil }
        let item = items[row]

        switch columnID {
        case .nameColumn:
            return makeNameCell(for: item, in: tableView)
        case .dateColumn:
            return makeTextCell(
                text: Self.dateFormatter.string(from: item.modificationDate),
                identifier: .dateColumn,
                in: tableView,
                color: FileListTheme.palette.muted,
                font: FileListRowSizePrefs.current.figureFont
            )
        case .dateCreatedColumn:
            return makeTextCell(
                text: item.formattedCreationDate,
                identifier: .dateCreatedColumn,
                in: tableView,
                color: FileListTheme.palette.muted,
                font: FileListRowSizePrefs.current.figureFont
            )
        case .sizeColumn:
            return makeTextCell(
                text: item.formattedSize,
                identifier: .sizeColumn,
                in: tableView,
                color: FileListTheme.palette.muted,
                alignment: .right,
                font: FileListRowSizePrefs.current.figureFont
            )
        case .kindColumn:
            return makeTextCell(
                text: item.kind,
                identifier: .kindColumn,
                in: tableView,
                color: FileListTheme.palette.muted
            )
        default:
            return nil
        }
    }

    // MARK: - Selection

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelectionUpdate, let tableView else { return }
        let newSelection = Set(tableView.selectedRowIndexes.compactMap { index -> String? in
            guard index < items.count else { return nil }
            return items[index].id
        })
        if selectedIDs?.wrappedValue != newSelection {
            selectedIDs?.wrappedValue = newSelection
        }
        marking.viewSelectionDidChange(newSelection)
    }

    // MARK: - Double-click

    @objc func handleDoubleClick(_ sender: NSTableView) {
        let row = sender.clickedRow
        guard row >= 0, row < items.count else { return }
        onDoubleClick?(items[row])
    }

    // MARK: - Sorting

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first,
              let key = descriptor.key else { return }
        onSortChanged?(key, descriptor.ascending)
    }

    // MARK: - Context Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === headerMenu {
            populateHeaderMenu(menu)
            return
        }
        menu.removeAllItems()
        guard tableView != nil || galleryView != nil else { return }

        let clickedRow = contextClickedIndex

        // Right-click on empty area — Paste (if clipboard has items) + New Folder.
        // Neither applies inside an archive, which can't be written to.
        if clickedRow < 0 || clickedRow >= items.count {
            guard !archiveMode else { return }
            let pasteItem = NSMenuItem(title: L10n.text("Paste"), action: #selector(handlePaste(_:)), keyEquivalent: "v")
            pasteItem.keyEquivalentModifierMask = [.command]
            pasteItem.target = self
            menu.addItem(pasteItem)
            menu.addItem(.separator())
            let newFolderItem = NSMenuItem(title: L10n.text("New Folder"), action: #selector(handleCreateFolder(_:)), keyEquivalent: "")
            newFolderItem.target = self
            menu.addItem(newFolderItem)
            return
        }

        // If the clicked row is not in the current selection, select only that row
        if !displayedSelection.contains(clickedRow) {
            selectOnly(clickedRow)
        }

        let selectedRows = displayedSelection
        let contextItems = selectedRows.compactMap { index -> FileItem? in
            guard index < items.count else { return nil }
            return items[index]
        }
        guard !contextItems.isEmpty else { return }

        // One string per side, not "Left"/"Right" in a placeholder: French, Spanish
        // and German inflect the word, which a substituted noun can't do.
        let targetsLeft = panelSide == .right

        // First, where Finder keeps it.
        if let openWith = openWithItem(for: contextItems) {
            menu.addItem(openWith)
            menu.addItem(.separator())
        }

        // Inside an archive there is nothing to cut, paste, rename or trash,
        // and the rows have no files behind them. Beyond opening an entry,
        // all the menu offers is unpacking what was clicked.
        if archiveMode {
            if !singlePaneMode {
                let extractItem = NSMenuItem(
                    title: targetsLeft ? L10n.text("Extract to Left Panel") : L10n.text("Extract to Right Panel"),
                    action: #selector(handleExtractToOtherPanel(_:)), keyEquivalent: ""
                )
                extractItem.target = self
                extractItem.representedObject = contextItems
                menu.addItem(extractItem)
                menu.addItem(.separator())
            }
            let revealItem = NSMenuItem(
                title: L10n.text("Show Archive in Finder"),
                action: #selector(handleOpenInFinder(_:)), keyEquivalent: ""
            )
            revealItem.target = self
            // The archive itself, not the entry: the entry has no path in
            // Finder to reveal.
            revealItem.representedObject = [FileItem]()
            menu.addItem(revealItem)
            return
        }

        // Reveal in Finder — top of the menu, matching where Finder keeps
        // its own "Open" entry.
        let openInFinderItem = NSMenuItem(title: L10n.text("Open in Finder"), action: #selector(handleOpenInFinder(_:)), keyEquivalent: "")
        openInFinderItem.target = self
        openInFinderItem.representedObject = contextItems
        menu.addItem(openInFinderItem)

        // Opening an app launches it, so this is the way inside, as in Finder.
        if contextItems.count == 1, let app = contextItems.first, app.isApplicationBundle {
            let packageItem = NSMenuItem(title: L10n.text("Show Package Contents"), action: #selector(handleShowPackageContents(_:)), keyEquivalent: "")
            packageItem.target = self
            packageItem.representedObject = app
            menu.addItem(packageItem)
        }

        // Opens the clicked folder, or the folder on screen when the click
        // wasn't on one (issue #61).
        let terminalItem = NSMenuItem(title: L10n.text("Open in Terminal"), action: #selector(handleOpenInTerminal(_:)), keyEquivalent: "")
        terminalItem.target = self
        terminalItem.representedObject = contextItems
        menu.addItem(terminalItem)
        menu.addItem(.separator())

        // Standard clipboard ops first so they line up with where users
        // expect them in Finder's context menu.
        let cutItem = NSMenuItem(title: L10n.text("Cut"), action: #selector(handleCut(_:)), keyEquivalent: "x")
        cutItem.keyEquivalentModifierMask = [.command]
        cutItem.target = self
        menu.addItem(cutItem)

        let copyContextItem = NSMenuItem(title: L10n.text("Copy"), action: #selector(handleCopy(_:)), keyEquivalent: "c")
        copyContextItem.keyEquivalentModifierMask = [.command]
        copyContextItem.target = self
        menu.addItem(copyContextItem)

        let pasteItem = NSMenuItem(title: L10n.text("Paste"), action: #selector(handlePaste(_:)), keyEquivalent: "v")
        pasteItem.keyEquivalentModifierMask = [.command]
        pasteItem.target = self
        menu.addItem(pasteItem)

        menu.addItem(.separator())

        // Copy/Move to the other panel only make sense with two panels.
        if !singlePaneMode {
            let copyItem = NSMenuItem(title: targetsLeft ? L10n.text("Copy to Left Panel") : L10n.text("Copy to Right Panel"), action: #selector(handleCopyToOtherPanel(_:)), keyEquivalent: "")
            copyItem.target = self
            copyItem.representedObject = contextItems
            menu.addItem(copyItem)

            let moveItem = NSMenuItem(title: targetsLeft ? L10n.text("Move to Left Panel") : L10n.text("Move to Right Panel"), action: #selector(handleMoveToOtherPanel(_:)), keyEquivalent: "")
            moveItem.target = self
            moveItem.representedObject = contextItems
            menu.addItem(moveItem)

            menu.addItem(.separator())
        }

        menu.addItem(CompressMenu.item(
            itemCount: contextItems.count, payload: contextItems,
            target: self, action: #selector(handleCompress(_:))
        ))

        // Unpacking is offered for one archive at a time: a multi-selection
        // of archives would each want its own destination folder, and the
        // choice of where the contents land is the whole question.
        if contextItems.count == 1, let archive = contextItems.first,
           !archive.isDirectory, ArchiveFormat.detect(archive.url) != nil {
            let extractHereItem = NSMenuItem(
                title: L10n.text("Extract Here"),
                action: #selector(handleExtractHere(_:)), keyEquivalent: ""
            )
            extractHereItem.target = self
            extractHereItem.representedObject = archive
            menu.addItem(extractHereItem)

            if !singlePaneMode {
                let extractThereItem = NSMenuItem(
                    title: targetsLeft ? L10n.text("Extract to Left Panel") : L10n.text("Extract to Right Panel"),
                    action: #selector(handleExtractToOtherPanel(_:)), keyEquivalent: ""
                )
                extractThereItem.target = self
                extractThereItem.representedObject = contextItems
                menu.addItem(extractThereItem)
            }
        }

        menu.addItem(.separator())

        menu.addItem(TagMenu.item(
            selection: contextItems.map { ($0.id, tags[$0.id] ?? []) },
            target: self, action: #selector(handleChangeTags(_:))
        ))
        menu.addItem(SyncExclusionMenu.item(names: contextItems.map(\.name)))
        menu.addItem(.separator())

        // Rename — only for single selection
        if contextItems.count == 1 {
            let renameItem = NSMenuItem(title: L10n.text("Rename"), action: #selector(handleRename(_:)), keyEquivalent: "")
            renameItem.target = self
            renameItem.representedObject = contextItems[0]
            menu.addItem(renameItem)
        }

        let newFolderItem = NSMenuItem(title: L10n.text("New Folder"), action: #selector(handleCreateFolder(_:)), keyEquivalent: "")
        newFolderItem.target = self
        menu.addItem(newFolderItem)

        // Show folder-specific options if exactly one folder is right-clicked
        if contextItems.count == 1, let folder = contextItems.first, folder.isDirectory {
            menu.addItem(.separator())

            let favItem = NSMenuItem(title: L10n.text("Add to Favorites"), action: #selector(handleAddToFavorites(_:)), keyEquivalent: "")
            favItem.target = self
            favItem.representedObject = folder
            menu.addItem(favItem)

            let calcItem = NSMenuItem(title: L10n.text("Calculate Folder Size"), action: #selector(handleCalculateFolderSize(_:)), keyEquivalent: "")
            calcItem.target = self
            calcItem.representedObject = folder
            menu.addItem(calcItem)
        }

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(title: L10n.text("Move to Trash"), action: #selector(handleDeleteFromMenu(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = contextItems
        menu.addItem(deleteItem)
    }

    /// The item a context menu was opened on, or -1 for the background,
    /// from whichever of the list and the gallery is showing.
    private var contextClickedIndex: Int {
        if let tableView { return tableView.clickedRow }
        return galleryView?.clickedIndex ?? -1
    }

    /// The selection as the view on screen has it.
    var displayedSelection: IndexSet {
        if let tableView { return tableView.selectedRowIndexes }
        guard let galleryView else { return [] }
        return IndexSet(galleryView.selectionIndexPaths.map(\.item))
    }

    /// Selects just this item, as right-clicking outside the selection does.
    private func selectOnly(_ index: Int) {
        if let tableView {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        } else if let galleryView {
            galleryView.selectionIndexPaths = [IndexPath(item: index, section: 0)]
            // Unlike a table, a collection view reports only selections the
            // user made, so a change made here is passed on by hand.
            gallerySelectionDidChange()
        }
    }

    @objc func handleChangeTags(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? TagMenuPayload else { return }
        let ids = Set(payload.itemIDs)
        let affected = items.filter { ids.contains($0.id) }
        guard !affected.isEmpty else { return }
        onChangeTags?(affected, payload.change)
    }

    /// Redraws the dots and folder colours of what is on screen, after the
    /// tags changed and nothing else did.
    func refreshVisibleTags() {
        if let tableView {
            let column = tableView.column(withIdentifier: .nameColumn)
            guard column >= 0 else { return }
            let rows = tableView.rows(in: tableView.visibleRect)
            guard rows.length > 0 else { return }
            for row in rows.location..<(rows.location + rows.length) where row < items.count {
                guard let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView else { continue }
                applyTags(to: cell, item: items[row])
            }
        } else if let galleryView {
            for case let tile as FileGalleryItem in galleryView.visibleItems() {
                guard let id = tile.representedID, let item = items.first(where: { $0.id == id }) else { continue }
                applyTags(to: tile, item: item)
            }
        }
    }

    private func applyTags(to cell: NSTableCellView, item: FileItem) {
        let itemTags = tags[item.id] ?? []
        TagDotsView.find(in: cell)?.colors = itemTags.dotColors
        // A folder shows its tag in its colour too. A file's icon may be a
        // thumbnail by now, which stays as it is.
        if item.isDirectory, !item.isApplicationBundle {
            cell.imageView?.image = FileTypeIcon.folderIcon(tint: itemTags.folderTint)
        }
    }

    func applyTags(to tile: FileGalleryItem, item: FileItem) {
        let itemTags = tags[item.id] ?? []
        let size = (galleryMetrics ?? FileGalleryMetrics()).thumbnailSize
        tile.showTags(
            itemTags.dotColors,
            folderIcon: item.isDirectory && !item.isApplicationBundle
                ? FileTypeIcon.folderIcon(pointSize: size, tint: itemTags.folderTint) : nil
        )
    }

    @objc func handleCopyToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [FileItem] else { return }
        onCopyToOtherPanel?(contextItems)
    }

    @objc func handleMoveToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [FileItem] else { return }
        onMoveToOtherPanel?(contextItems)
    }

    @objc func handleAddToFavorites(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? FileItem else { return }
        onAddToFavorites?(folder)
    }

    @objc func handleOpenInFinder(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [FileItem] else { return }
        onOpenInFinder?(contextItems)
    }

    @objc func handleOpenInTerminal(_ sender: NSMenuItem) {
        let contextItems = sender.representedObject as? [FileItem] ?? []
        onOpenInTerminal?(contextItems)
    }

    /// "Open With", for a selection of files. Folders are left out, as most
    /// apps that claim to open one only mean "reveal it", and Finder's own
    /// folder handling is a row's double-click away.
    private func openWithItem(for contextItems: [FileItem]) -> NSMenuItem? {
        guard onOpenWith != nil, !contextItems.isEmpty,
              contextItems.allSatisfy({ !$0.isDirectory }) else { return nil }
        // Inside an archive nothing exists on disk yet, so the apps are
        // looked up by type, from the entry names.
        let source: OpenWithCandidates.Source = archiveMode
            ? .types(contextItems.map { $0.contentType ?? .data })
            : .files(contextItems.map(\.url))
        return OpenWithMenu.item(for: source) { [weak self] app in
            self?.onOpenWith?(contextItems, app)
        }
    }

    @objc func handleCompress(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? CompressRequest,
              let contextItems = request.items as? [FileItem] else { return }
        onCompress?(contextItems, request.format)
    }

    @objc func handleExtractHere(_ sender: NSMenuItem) {
        guard let archive = sender.representedObject as? FileItem else { return }
        onExtractHere?(archive)
    }

    @objc func handleExtractToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [FileItem] else { return }
        onExtractToOtherPanel?(contextItems)
    }

    @objc func handleShowPackageContents(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? FileItem else { return }
        onShowPackageContents?(app)
    }

    @objc func handleCalculateFolderSize(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? FileItem else { return }
        onCalculateFolderSize?(folder)
    }

    @objc func handleDeleteFromMenu(_ sender: NSMenuItem) {
        onDelete?()
    }

    @objc func handleCut(_ sender: NSMenuItem) {
        NotificationCenter.default.post(name: KeyboardCommand.cutFiles.notification, object: nil)
    }

    @objc func handleCopy(_ sender: NSMenuItem) {
        NotificationCenter.default.post(name: KeyboardCommand.copyFiles.notification, object: nil)
    }

    @objc func handlePaste(_ sender: NSMenuItem) {
        NotificationCenter.default.post(name: KeyboardCommand.pasteFiles.notification, object: nil)
    }

    @objc func handleCreateFolder(_ sender: NSMenuItem) {
        onCreateFolder?()
    }

    @objc func handleRename(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? FileItem else { return }
        onRename?(item)
    }

    // MARK: - Header menu (column visibility)

    private func populateHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let visible = FileListColumnPrefs.visibleColumns(forCloud: false)
        for column in FileListColumnPrefs.availableColumns(forCloud: false) {
            let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = visible.contains(column) ? .on : .off
            menu.addItem(item)
        }
        // Per-column extras for the Name column. Limited to Name for
        // now because the other columns hold compact fixed-format
        // values (dates, sizes, kinds) that almost never need
        // auto-resizing in practice.
        if clickedHeaderColumnIdentifier() == .nameColumn {
            menu.addItem(.separator())
            let autoItem = NSMenuItem(title: L10n.text("Auto Resize"), action: #selector(toggleNameAutoResize(_:)), keyEquivalent: "")
            autoItem.target = self
            autoItem.state = FileListColumnPrefs.nameAutoResize(forCloud: false) ? .on : .off
            menu.addItem(autoItem)
        }
    }

    /// Which header column the user right-clicked, if any. NSMenu's
    /// delegate doesn't carry the click location, so we read it off
    /// the current event and map to a column index.
    private func clickedHeaderColumnIdentifier() -> NSUserInterfaceItemIdentifier? {
        guard let headerView = tableView?.headerView,
              let event = NSApp.currentEvent else { return nil }
        let pointInWindow = event.locationInWindow
        let pointInHeader = headerView.convert(pointInWindow, from: nil)
        let column = headerView.column(at: pointInHeader)
        guard column >= 0, let cols = tableView?.tableColumns, column < cols.count else { return nil }
        return cols[column].identifier
    }

    @objc func toggleColumn(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = FileListColumnID(rawValue: raw) else { return }
        FileListColumnPrefs.toggle(id, forCloud: false)
    }

    @objc func toggleNameAutoResize(_ sender: NSMenuItem) {
        let next = !FileListColumnPrefs.nameAutoResize(forCloud: false)
        FileListColumnPrefs.setNameAutoResize(next, forCloud: false)
        applyNameColumnAutoResize()
    }

    // MARK: - Drag Source

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        pasteboardWriter(at: row)
    }

    /// What a drag of the item at `index` puts on the pasteboard — the same
    /// for a row and a tile.
    func pasteboardWriter(at index: Int) -> (any NSPasteboardWriting)? {
        guard index >= 0, index < items.count else { return nil }
        let item = items[index]
        guard archiveMode, let plan = archiveDragPlan else { return item.url as NSURL }

        // Inside an archive there is no file to hand over yet. A file promise
        // lets the drop decide where the entry should land and unpacks it
        // there — so one mechanism covers the other panel, Finder, and any
        // app that takes files, with nothing extracted unless the drag is
        // actually completed.
        let fileType = item.isDirectory
            ? UTType.folder.identifier
            : (item.contentType?.identifier ?? UTType.data.identifier)
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: archivePromiseDelegate)
        provider.userInfo = ArchiveEntryPromise(
            entryPath: plan.entryPath(forName: item.name), name: item.name, plan: plan
        )
        return provider
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        dragBegan(at: rowIndexes)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragEnded()
    }

    func dragBegan(at indexes: IndexSet) {
        // Collect all dragged items
        currentDragItems = indexes.compactMap { index in
            guard index < items.count else { return nil }
            return items[index]
        }
        currentDragItemIDs = Set(currentDragItems.map(\.id))
    }

    func dragEnded() {
        currentDragItems = []
        currentDragItemIDs = []
    }

    // MARK: - Spring-loaded Folders

    /// Arms the spring for the hovered row, or cancels it when the cursor is
    /// not over a folder it makes sense to open. A row the drag itself came
    /// from is excluded — opening that would pull the ground out from under
    /// the drag.
    private func armSpringLoad(row: Int?) {
        guard onSpringLoadFolder != nil, !archiveMode else { return }
        guard let row, row >= 0, row < items.count else {
            springLoad.disarm()
            return
        }
        let item = items[row]
        // An app is a folder on disk, but opening it would launch it: hovering
        // a drag over one must not do that.
        guard item.isDirectory, !item.isApplicationBundle,
              !currentDragItemIDs.contains(item.id) else {
            springLoad.disarm()
            return
        }
        springLoad.arm(row) { [weak self] in
            guard let self, row < self.items.count else { return }
            let folder = self.items[row]
            guard folder.isDirectory, folder.id == item.id else { return }
            self.onSpringLoadFolder?(folder)
        }
    }

    func cancelSpringLoad() {
        springLoad.disarm()
    }

    // MARK: - Drop Destination

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        switch dropTarget(for: info, onItemAt: dropOperation == .on ? row : nil) {
        case .refuse:
            return []
        case .item(let operation):
            return operation
        case .background(let operation):
            // Retarget to the whole table (drop on background)
            tableView.setDropRow(-1, dropOperation: .on)
            return operation
        }
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        performDrop(info, onItemAt: dropOperation == .on ? row : nil)
    }

    /// Where a drag over the item at `index` — nil for the space between
    /// items — would land, for a row and a tile alike.
    func dropTarget(for info: any NSDraggingInfo, onItemAt index: Int?) -> FileDropTarget {
        // Hovering a folder opens it after a moment, so a drag can be
        // carried into a subfolder without dropping first.
        armSpringLoad(row: index)

        // An archive listing is read-only; there is nowhere for a drop to go.
        if archiveMode { return .refuse }

        // Accept file promises from cloud panels
        let hasPromises = info.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
        if hasPromises {
            // Allow drop onto a specific subfolder row; otherwise target the current directory.
            if let index, index >= 0, index < items.count, items[index].isDirectory {
                return .item(.copy)
            }
            return .background(.copy)
        }

        if let index {
            // Dropping ON a specific row — must be a directory
            guard index >= 0, index < items.count else { return .refuse }
            let target = items[index]
            // A file isn't a place to drop, so the row means the folder it's
            // in. Refusing made a folder full of files nearly impossible to
            // drop into.
            guard target.isDirectory else {
                guard currentDirectory != nil else { return .refuse }
                return .background(.generic)
            }
            // Don't drop onto a dragged item itself
            if currentDragItemIDs.contains(target.id) {
                return .refuse
            }
            return .item(.generic)
        } else {
            // Dropping between rows or on table background — target is current directory
            guard currentDirectory != nil else { return .refuse }
            return .background(.generic)
        }
    }

    /// Runs a drop on the item at `index`, or on the folder on screen when
    /// `index` is nil.
    func performDrop(_ info: any NSDraggingInfo, onItemAt index: Int?) -> Bool {
        cancelSpringLoad()
        if archiveMode { return false }

        // Determine target directory
        let targetURL: URL
        if let index, index >= 0, index < items.count {
            let target = items[index]
            guard target.isDirectory else { return false }
            targetURL = target.url
        } else {
            // Dropped on table background — use current directory
            guard let dir = currentDirectory else { return false }
            targetURL = dir
        }

        // Handle file promises — call immediately before the drag session
        // ends. A cloud panel's promises are a marker only: that flow does
        // its own download from the receiving side, and says so by returning
        // true. Anything else — today, entries dragged out of an archive —
        // carries a promise that really does write the file, so it goes to
        // the standard receiver.
        if info.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) {
            if onReceivePromises?(targetURL) != true {
                receivePromisedFiles(info, to: targetURL)
            }
            return true
        }

        let droppedItems: [FileItem]
        if !currentDragItems.isEmpty {
            // Internal drag
            droppedItems = currentDragItems
        } else {
            // External drag (from Finder or other panel) — resolve URLs
            guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else {
                return false
            }
            // First try matching against our items
            let urlPaths = Set(urls.map { $0.standardizedFileURL.path() })
            let matched = items.filter { urlPaths.contains($0.url.standardizedFileURL.path()) }
            if !matched.isEmpty {
                droppedItems = matched
            } else {
                // Build FileItems from URLs (cross-panel or external drag)
                droppedItems = urls.compactMap { url -> FileItem? in
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return FileItem(url: url)
                }
                guard !droppedItems.isEmpty else { return false }
            }
        }

        // Standardize the target URL once — recomputing it for every dropped
        // item (and inside `allInSameDir`) is wasteful on large drops.
        let standardizedTarget = targetURL.standardizedFileURL

        // Don't drop a folder into itself, or into a folder inside it: the
        // copy would recurse into its own copy.
        guard !droppedItems.contains(where: {
            $0.url.standardizedFileURL == standardizedTarget
                || ($0.isDirectory && FileManagerViewModel.isSameOrInside(targetURL, of: $0.url))
        }) else { return false }

        // Don't drop into the same directory the items are already in
        let allInSameDir = droppedItems.allSatisfy {
            $0.url.deletingLastPathComponent().standardizedFileURL == standardizedTarget
        }
        guard !allInSameDir else { return false }

        onDrop?(droppedItems, targetURL)
        return true
    }

    /// Asks each promise on the pasteboard to write itself into
    /// `destination`, then refreshes the panel.
    private func receivePromisedFiles(_ info: any NSDraggingInfo, to destination: URL) {
        guard let receivers = info.draggingPasteboard.readObjects(
            forClasses: [NSFilePromiseReceiver.self], options: nil
        ) as? [NSFilePromiseReceiver], !receivers.isEmpty else { return }

        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        nonisolated(unsafe) let onReceived = onPromisedFilesReceived
        // One completion per promise, each on `queue`. Counted down on the
        // main queue so the panel reloads once at the end rather than once
        // per file — a ten-file drag would otherwise reload ten times.
        let countdown = PromiseCountdown(receivers.count)
        // `@Sendable` so the closure isn't taken to belong to the main
        // actor, as everything else in this class does: it runs on `queue`,
        // and a main-actor closure called there is stopped by the runtime.
        let reader: @Sendable (URL, (any Error)?) -> Void = { _, error in
            DispatchQueue.main.async {
                countdown.remaining -= 1
                if error != nil || countdown.remaining == 0 {
                    onReceived?(error)
                }
            }
        }
        for receiver in receivers {
            receiver.receivePromisedFiles(
                atDestination: destination, options: [:], operationQueue: queue, reader: reader
            )
        }
    }

    // MARK: - Cell Factories

    private func makeNameCell(for item: FileItem, in tableView: NSTableView) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier("NameCell")
        let cell: NSTableCellView

        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = id

            let imageView = NSImageView()
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.setContentHuggingPriority(.required, for: .horizontal)

            let textField = NSTextField(labelWithString: "")
            textField.translatesAutoresizingMaskIntoConstraints = false
            textField.lineBreakMode = .byTruncatingMiddle
            textField.cell?.truncatesLastVisibleLine = true

            cell.addSubview(imageView)
            cell.addSubview(textField)
            cell.imageView = imageView
            cell.textField = textField

            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2 + FileListNameColumn.leadingInset),
                imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                imageView.widthAnchor.constraint(equalToConstant: 18),
                imageView.heightAnchor.constraint(equalToConstant: 18),
                textField.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 6),
                textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ] + TagDotsView.add(to: cell, after: textField))
        }

        cell.textField?.stringValue = displayedName(for: item)
        cell.textField?.textColor = FileListTheme.palette.ink
        cell.textField?.font = FileListRowSizePrefs.current.systemFont

        let itemTags = tags[item.id] ?? []
        TagDotsView.find(in: cell)?.colors = itemTags.dotColors
        // An app shows the generic app icon until its own one is drawn.
        let baseIcon: NSImage = item.isDirectory && !item.isApplicationBundle
            ? FileTypeIcon.folderIcon(tint: itemTags.folderTint)
            : FileTypeIcon.icon(for: item.contentType)
        cell.imageView?.contentTintColor = nil

        // Tag the imageView so an in-flight thumbnail request from a prior
        // (now-reused) row doesn't paint the wrong image when it finishes.
        let itemID = item.id
        cell.imageView?.identifier = NSUserInterfaceItemIdentifier(itemID)

        if item.isApplicationBundle, !archiveMode {
            let cache = ThumbnailCache.shared
            if let icon = cache.cachedAppIcon(for: item.url, mtime: item.modificationDate, pointSize: 18) {
                cell.imageView?.image = icon
            } else {
                cell.imageView?.image = baseIcon
                let url = item.url
                let mtime = item.modificationDate
                let imageView = cell.imageView
                Task { @MainActor in
                    let icon = await cache.appIcon(for: url, mtime: mtime, pointSize: 18)
                    guard let icon,
                          let imageView,
                          imageView.identifier?.rawValue == itemID else { return }
                    imageView.image = icon
                }
            }
        } else if !item.isDirectory, ThumbnailCache.shouldUseThumbnail(for: item.contentType) {
            if let thumb = ThumbnailCache.shared.cached(for: item.url, mtime: item.modificationDate, size: item.size) {
                cell.imageView?.image = thumb
            } else {
                cell.imageView?.image = baseIcon
                let url = item.url
                let mtime = item.modificationDate
                let size = item.size
                let imageView = cell.imageView
                Task { @MainActor in
                    let thumb = await ThumbnailCache.shared.thumbnail(for: url, mtime: mtime, size: size)
                    guard let thumb,
                          let imageView,
                          imageView.identifier?.rawValue == itemID else { return }
                    imageView.image = thumb
                }
            }
        } else {
            cell.imageView?.image = baseIcon
        }

        return cell
    }

    private func makeTextCell(
        text: String,
        identifier: NSUserInterfaceItemIdentifier,
        in tableView: NSTableView,
        color: NSColor = .labelColor,
        alignment: NSTextAlignment = .left,
        font: NSFont = FileListRowSizePrefs.current.systemFont
    ) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier(identifier.rawValue + "Cell")
        let cell: NSTableCellView

        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = id

            let textField = NSTextField(labelWithString: "")
            textField.translatesAutoresizingMaskIntoConstraints = false
            textField.lineBreakMode = .byTruncatingTail

            cell.addSubview(textField)
            cell.textField = textField

            NSLayoutConstraint.activate([
                textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
        }

        cell.textField?.stringValue = text
        cell.textField?.textColor = color
        cell.textField?.alignment = alignment
        cell.textField?.font = font

        return cell
    }
}

// MARK: - Drop target

/// Where a drag would land, as decided by a panel's coordinator for both its
/// list and its gallery. Each view then shows it its own way — the table by
/// retargeting to its whole area, the gallery by outlining itself.
enum FileDropTarget {
    case refuse
    /// Into the folder the hovered item is.
    case item(NSDragOperation)
    /// Into the folder on screen.
    case background(NSDragOperation)
}

// MARK: - Column Identifiers

private extension NSUserInterfaceItemIdentifier {
    static let nameColumn = NSUserInterfaceItemIdentifier("NameColumn")
    static let dateColumn = NSUserInterfaceItemIdentifier("DateColumn")
    static let dateCreatedColumn = NSUserInterfaceItemIdentifier("DateCreatedColumn")
    static let sizeColumn = NSUserInterfaceItemIdentifier("SizeColumn")
    static let kindColumn = NSUserInterfaceItemIdentifier("KindColumn")
}
