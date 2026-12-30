import SwiftUI
import FileFlussCore
import AppKit
import UniformTypeIdentifiers
import QuickLookUI

// MARK: - NSViewRepresentable Bridge

struct NativeCloudFileList: NSViewRepresentable {
    let items: [CloudFileItem]
    let panelSide: PanelSide
    var hideFileExtensions: Bool = false
    @Binding var selectedIDs: Set<String>
    var quickLookController: QuickLookController?
    var onDoubleClick: (CloudFileItem) -> Void
    /// A drag has hovered over this folder long enough that it should open,
    /// so the user can carry the drag on into it (issue #47).
    var onSpringLoadFolder: ((CloudFileItem) -> Void)?
    var onDrop: (([URL], CloudFileItem?) -> Void)?
    var onKeySpace: () -> Void
    var onDelete: (() -> Void)?
    var onCopyToOtherPanel: (([CloudFileItem]) -> Void)?
    var onMoveToOtherPanel: (([CloudFileItem]) -> Void)?
    var onCalculateFolderSize: ((CloudFileItem) -> Void)?
    var onAddToFavorites: ((CloudFileItem) -> Void)?
    var onSortChanged: ((String, Bool) -> Void)?
    var onBecameActive: (() -> Void)?
    var onDownloadToTemp: ((CloudFileItem, @escaping (URL?) -> Void) -> Void)?
    var onDragSessionStarted: (([CloudFileItem]) -> Void)?
    var onDragSessionEnded: (() -> Void)?
    /// Offers a promise drop to the cloud-to-cloud flow; returns false when
    /// that flow isn't the source, and the promises are written to disk and
    /// uploaded instead.
    var onReceiveCloudDrop: ((CloudFileItem?) -> Bool)?
    var onInternalCloudDrop: (([CloudFileItem], CloudFileItem) -> Void)?
    var onCreateFolder: (() -> Void)?
    var onRename: ((CloudFileItem) -> Void)?
    var onOpenInFinder: (([CloudFileItem]) -> Void)?
    /// Right-click → Open in Terminal. Offered whether or not the account
    /// is mounted: without a mount the handler offers to mount it, which is
    /// more use than a missing entry.
    var onOpenInTerminal: (([CloudFileItem]) -> Void)?
    var canCreateFolder: Bool = true
    /// What the account's provider can do with public share links; decides
    /// whether the "Copy Share Link" entries appear at all.
    var shareCapabilities: ShareLinkCapabilities = .unsupported
    /// Called with the file to share and whether the user asked for the
    /// options sheet (password / expiry) rather than a one-click link.
    var onCreateShareLink: ((CloudFileItem, Bool) -> Void)?
    /// Copy the link a file already has.
    var onCopyExistingShareLink: ((CloudFileItem) -> Void)?
    /// Withdraw a file's public link.
    var onStopSharing: ((CloudFileItem) -> Void)?
    /// Paths known to be shared. Paths absent from the set are either not
    /// shared or not yet checked — both cases offer the plain "share" items.
    var sharedPaths: Set<String> = []
    /// Import-only device (e.g. GoPro): suppress Paste / New Folder / Rename in
    /// the context menu since the camera has no write path.
    var isReadOnly: Bool = false
    var canDelete: Bool = true
    /// Packs the selection into an archive beside it. Nil hides the entry —
    /// on a read-only account there is nowhere to put the archive.
    var onCompress: (([CloudFileItem], ArchiveCreationFormat) -> Void)?
    /// True while the panel shows the inside of an archive: read-only, and
    /// a drag hands over file promises that unpack the entry at the drop.
    var archiveMode: Bool = false
    var archiveDragPlan: ArchiveDragPlan?
    /// The account whose files the gallery fetches previews of. Nil shows
    /// type icons only.
    var thumbnailAccountId: UUID?
    /// Unpacks the clicked archive beside it. Nil on a read-only account.
    var onExtractHere: ((CloudFileItem) -> Void)?
    /// Unpacks the clicked archive — or, inside one, the selected entries —
    /// into the other panel.
    var onExtractToOtherPanel: (([CloudFileItem]) -> Void)?
    /// Right-click → Open With: the selection and the application chosen.
    var onOpenWith: (([CloudFileItem], URL) -> Void)?
    /// The tags of the items that have any, by path. Arrives after the
    /// listing, so rows are drawn first and gain their dots a moment later.
    var tags: [String: [FileTag]] = [:]
    /// Right-click → Tags: the items and what to do to their tags. Nil
    /// where tags aren't on offer.
    var onChangeTags: (([CloudFileItem], TagChange) -> Void)?
    /// The folders that are Cryptomator vaults, by path.
    var vaultFolders: [String: VaultFolderState] = [:]
    /// Right-click → Unlock Vault… / Lock Vault.
    var onUnlockVault: ((CloudFileItem) -> Void)?
    var onLockVault: ((CloudFileItem) -> Void)?
    /// Bumped by AppState after a navigation that should keep keyboard focus in
    /// this panel; drives `updateNSView` to re-take first responder even when
    /// the table was rebuilt by the navigation.
    var focusToken: UUID?
    /// Hides the "Copy/Move to other Panel" context-menu items when only one
    /// pane is shown.
    var singlePaneMode: Bool = false
    /// Rows or tiles. Fixed for the life of the view: the panel gives the
    /// list an `.id` of the mode, so switching builds the other kind afresh.
    var viewMode: FileViewMode = .list
    /// The main window's layout. The list takes its colours from
    /// `FileListTheme`; this is what tells it that they changed.
    var layout: MainWindowLayout = .traditional
    /// The folder on screen. The gallery scrolls back to the top when it
    /// changes, as a fresh listing should.
    var currentPath: String = ""

    func makeCoordinator() -> CloudTableCoordinator {
        CloudTableCoordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        coordinator.appliedLayout = layout
        if viewMode == .gallery {
            return makeGallery(coordinator: coordinator)
        }

        let tableView = CloudTableView()
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.rowHeight = FileListRowSizePrefs.current.rowHeight
        tableView.intercellSpacing = NSSize(width: 10, height: 4)
        tableView.headerView = NSTableHeaderView()

        let nameCol = NSTableColumn(identifier: .cloudNameColumn)
        nameCol.title = L10n.text("Name")
        nameCol.minWidth = FileListNameColumn.minWidth
        nameCol.sortDescriptorPrototype = NSSortDescriptor(key: "name", ascending: true, selector: #selector(NSString.localizedStandardCompare(_:)))
        tableView.addTableColumn(nameCol)

        let dateCol = NSTableColumn(identifier: .cloudDateColumn)
        dateCol.title = L10n.text("Date Modified")
        dateCol.width = 160
        dateCol.minWidth = 100
        dateCol.sortDescriptorPrototype = NSSortDescriptor(key: "date", ascending: true)
        tableView.addTableColumn(dateCol)

        let sizeCol = NSTableColumn(identifier: .cloudSizeColumn)
        sizeCol.title = L10n.text("Size")
        sizeCol.width = 80
        sizeCol.minWidth = 60
        sizeCol.sortDescriptorPrototype = NSSortDescriptor(key: "size", ascending: true)
        tableView.addTableColumn(sizeCol)

        let kindCol = NSTableColumn(identifier: .cloudKindColumn)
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

        let headerMenu = NSMenu()
        headerMenu.delegate = coordinator
        coordinator.headerMenu = headerMenu
        tableView.headerView?.menu = headerMenu

        tableView.sizeLastColumnToFit()

        tableView.dataSource = coordinator
        tableView.delegate = coordinator

        tableView.doubleAction = #selector(coordinator.handleDoubleClick(_:))
        tableView.target = coordinator

        tableView.registerForDraggedTypes([.fileURL, .filePromise])
        tableView.setDraggingSourceOperationMask(.every, forLocal: true)
        tableView.setDraggingSourceOperationMask(.every, forLocal: false)

        tableView.onSpaceKey = { [weak coordinator] in
            coordinator?.onKeySpace?()
        }
        tableView.onDelete = { [weak coordinator] in
            coordinator?.onDelete?()
        }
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

        let menu = NSMenu()
        menu.delegate = coordinator
        tableView.menu = menu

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

        coordinator.panelSide = panelSide
        coordinator.onDoubleClick = onDoubleClick
        coordinator.onDrop = onDrop
        coordinator.onKeySpace = onKeySpace
        coordinator.onDelete = onDelete
        coordinator.onCopyToOtherPanel = onCopyToOtherPanel
        coordinator.onMoveToOtherPanel = onMoveToOtherPanel
        coordinator.onCalculateFolderSize = onCalculateFolderSize
        coordinator.onAddToFavorites = onAddToFavorites
        coordinator.onSortChanged = onSortChanged
        coordinator.onBecameActive = onBecameActive
        coordinator.onDownloadToTemp = onDownloadToTemp
        coordinator.onDragSessionStarted = onDragSessionStarted
        coordinator.onDragSessionEnded = onDragSessionEnded
        coordinator.onReceiveCloudDrop = onReceiveCloudDrop
        coordinator.onInternalCloudDrop = onInternalCloudDrop
        coordinator.onCreateFolder = onCreateFolder
        coordinator.onRename = onRename
        coordinator.onOpenInFinder = onOpenInFinder
        coordinator.onOpenInTerminal = onOpenInTerminal
        coordinator.onSpringLoadFolder = onSpringLoadFolder
        coordinator.singlePaneMode = singlePaneMode
        coordinator.canCreateFolder = canCreateFolder
        coordinator.isReadOnly = isReadOnly
        coordinator.onCompress = onCompress
        coordinator.archiveMode = archiveMode
        coordinator.archiveDragPlan = archiveDragPlan
        coordinator.thumbnailAccountId = thumbnailAccountId
        coordinator.onExtractHere = onExtractHere
        coordinator.onExtractToOtherPanel = onExtractToOtherPanel
        coordinator.onOpenWith = onOpenWith
        coordinator.onChangeTags = onChangeTags
        let tagsChanged = coordinator.tags != tags
        coordinator.tags = tags
        coordinator.onUnlockVault = onUnlockVault
        coordinator.onLockVault = onLockVault
        let vaultsChanged = coordinator.vaultFolders != vaultFolders
        coordinator.vaultFolders = vaultFolders
        coordinator.canDelete = canDelete
        coordinator.shareCapabilities = shareCapabilities
        coordinator.onCreateShareLink = onCreateShareLink
        coordinator.onCopyExistingShareLink = onCopyExistingShareLink
        coordinator.onStopSharing = onStopSharing
        coordinator.sharedPaths = sharedPaths
        coordinator.selectedIDs = _selectedIDs

        // Diff in a single pass — comparing via `.map(\.id) != …` three times
        // allocates six arrays per refresh on large directories.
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
                location: currentPath,
                focusToken: focusToken
            )
            if tagsChanged || vaultsChanged, !(itemsChanged || extensionPrefChanged) {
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
        } else if tagsChanged || vaultsChanged {
            // Tags and vaults are found after the rows are up. Only the rows
            // on screen need touching, and nothing is reloaded for it.
            coordinator.refreshVisibleTags()
            if vaultsChanged { coordinator.refreshVisibleKinds() }
        }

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

        // A navigation asked us to keep keyboard focus. Now that the reload is
        // applied, re-assert first responder so the arrow keys keep working.
        if let focusToken, focusToken != coordinator.lastFocusToken {
            coordinator.lastFocusToken = focusToken
            coordinator.focusTableViewSoon()
        }
    }
}

// MARK: - Custom NSTableView

class CloudTableView: NSTableView {
    var onSpaceKey: (() -> Void)?
    /// Called when a drag leaves or ends — `validateDrop` reports where the
    /// cursor is but never that it has gone, so a pending spring-load has to
    /// be cancelled from here.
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
        // See FileTableView: handle Open Folder / Parent Directory inline while
        // this table is focused so keyboard navigation never loses focus to the
        // menu (which would kill the arrow keys until the user clicked back in).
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

    override func mouseDown(with event: NSEvent) {
        onBecameFirstResponder?()
        marking?.mouseDown()
        super.mouseDown(with: event)
    }

    // Responder-chain Cut/Copy/Paste — see the long-form comment on
    // FileTableView for why this is the only reliable way to bind
    // ⌘C/⌘X/⌘V on macOS.
    @objc func copy(_ sender: Any?) {
        NotificationCenter.default.post(name: KeyboardCommand.copyFiles.notification, object: nil)
    }

    @objc func cut(_ sender: Any?) {
        NotificationCenter.default.post(name: KeyboardCommand.cutFiles.notification, object: nil)
    }

    @objc func paste(_ sender: Any?) {
        NotificationCenter.default.post(name: KeyboardCommand.pasteFiles.notification, object: nil)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)):
            return numberOfSelectedRows > 0
        case #selector(paste(_:)):
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
}

// MARK: - Coordinator

@MainActor
class CloudTableCoordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var items: [CloudFileItem] = []
    /// The layout whose colours the view shows.
    var appliedLayout: MainWindowLayout = .traditional
    var selectedIDs: Binding<Set<String>>?
    var panelSide: PanelSide = .left
    /// When true, file rows render their name without the extension.
    /// Folders are always shown verbatim.
    var hideFileExtensions: Bool = false

    func displayedName(for item: CloudFileItem) -> String {
        guard hideFileExtensions, !item.isDirectory else { return item.name }
        let stripped = (item.name as NSString).deletingPathExtension
        return stripped.isEmpty ? item.name : stripped
    }
    var onDoubleClick: ((CloudFileItem) -> Void)?
    var onDrop: (([URL], CloudFileItem?) -> Void)?
    var onKeySpace: (() -> Void)?
    var onDelete: (() -> Void)?
    var onCopyToOtherPanel: (([CloudFileItem]) -> Void)?
    var onMoveToOtherPanel: (([CloudFileItem]) -> Void)?
    var onCalculateFolderSize: ((CloudFileItem) -> Void)?
    var onAddToFavorites: ((CloudFileItem) -> Void)?
    var onSortChanged: ((String, Bool) -> Void)?
    var onBecameActive: (() -> Void)?
    var onDownloadToTemp: ((CloudFileItem, @escaping (URL?) -> Void) -> Void)?
    var onDragSessionStarted: (([CloudFileItem]) -> Void)?
    var onDragSessionEnded: (() -> Void)?
    var onReceiveCloudDrop: ((CloudFileItem?) -> Bool)?
    var onInternalCloudDrop: (([CloudFileItem], CloudFileItem) -> Void)?
    var onCreateFolder: (() -> Void)?
    var onRename: ((CloudFileItem) -> Void)?
    var onOpenInFinder: (([CloudFileItem]) -> Void)?
    var onOpenInTerminal: (([CloudFileItem]) -> Void)?
    var onSpringLoadFolder: ((CloudFileItem) -> Void)?
    var canCreateFolder: Bool = true
    var isReadOnly = false
    var onCompress: (([CloudFileItem], ArchiveCreationFormat) -> Void)?
    var archiveMode = false
    var archiveDragPlan: ArchiveDragPlan?
    var thumbnailAccountId: UUID?
    var onExtractHere: ((CloudFileItem) -> Void)?
    var onExtractToOtherPanel: (([CloudFileItem]) -> Void)?
    var onOpenWith: (([CloudFileItem], URL) -> Void)?
    var onChangeTags: (([CloudFileItem], TagChange) -> Void)?
    /// The folders that are Cryptomator vaults, by path.
    var vaultFolders: [String: VaultFolderState] = [:]
    var onUnlockVault: ((CloudFileItem) -> Void)?
    var onLockVault: ((CloudFileItem) -> Void)?
    var tags: [String: [FileTag]] = [:]
    let archivePromiseDelegate = ArchiveFilePromiseDelegate()
    var canDelete = true
    var shareCapabilities: ShareLinkCapabilities = .unsupported
    var onCreateShareLink: ((CloudFileItem, Bool) -> Void)?
    var onCopyExistingShareLink: ((CloudFileItem) -> Void)?
    var onStopSharing: ((CloudFileItem) -> Void)?
    var sharedPaths: Set<String> = []
    var singlePaneMode = false
    weak var tableView: CloudTableView?
    /// Set instead of `tableView` when the panel shows a gallery. Exactly
    /// one of the two exists for a coordinator's lifetime.
    weak var galleryView: FileGalleryView?
    /// Tile size the gallery is currently drawn at.
    var galleryMetrics: FileGalleryMetrics?
    /// The folder the gallery last scrolled for.
    var lastGalleryLocation: String?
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
    let filePromiseDelegate = CloudFilePromiseDelegate()

    private var currentDragItems: [CloudFileItem] = []
    private let springLoad = SpringLoadTimer()

    override init() {
        super.init()
        columnsObserver = NotificationCenter.default.addObserver(
            forName: .fileListColumnsChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Only reapply when the cloud-panel prefs changed.
            if let forCloud = note.object as? Bool, !forCloud { return }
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
    /// re-takes focus once per request.
    var lastFocusToken: UUID?

    @MainActor
    func focusTableViewSoon() {
        forceFocus(attemptsLeft: 6)
    }

    /// See NativeFileList.forceFocus: re-assert real first responder across the
    /// next few run-loop turns so SwiftUI's hosting view can't leave the table
    /// only optically focused after the navigation reload, and plant a
    /// selection anchor so the arrow keys are live immediately.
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

        DispatchQueue.main.async { [weak self] in
            self?.applyNameColumnAutoResize()
        }
    }

    func applyColumnVisibility(to tableView: NSTableView) {
        let visible = FileListColumnPrefs.visibleColumns(forCloud: true)
        for column in tableView.tableColumns {
            switch column.identifier {
            case .cloudDateColumn:
                column.isHidden = !visible.contains(.dateModified)
            case .cloudSizeColumn:
                column.isHidden = !visible.contains(.size)
            case .cloudKindColumn:
                column.isHidden = !visible.contains(.kind)
            default:
                break
            }
        }
        applyNameColumnAutoResize()
    }

    /// Cloud-list counterpart of the local file list helper. Pins the
    /// Name column's minimum width to the widest visible filename when
    /// the Auto Resize preference is on for cloud panels.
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
        if FileListColumnPrefs.nameAutoResize(forCloud: true) {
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
        FileListNameColumn.resizeNameColumn(in: tableView, nameColumnID: .cloudNameColumn, floor: floor)
    }


    // MARK: - Data Source

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    // MARK: - Delegate

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        LayoutRowView.make(for: tableView)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count, let columnID = tableColumn?.identifier else { return nil }
        let item = items[row]

        switch columnID {
        case .cloudNameColumn:
            return makeNameCell(for: item, in: tableView)
        case .cloudDateColumn:
            return makeTextCell(
                text: item.formattedDate,
                identifier: .cloudDateColumn,
                in: tableView,
                color: FileListTheme.palette.muted,
                font: FileListRowSizePrefs.current.figureFont
            )
        case .cloudSizeColumn:
            return makeTextCell(
                text: item.formattedSize,
                identifier: .cloudSizeColumn,
                in: tableView,
                color: FileListTheme.palette.muted,
                alignment: .right,
                font: FileListRowSizePrefs.current.figureFont
            )
        case .cloudKindColumn:
            return makeTextCell(
                text: displayedKind(for: item),
                identifier: .cloudKindColumn,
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

        // The synthetic "Shared drives" container only ever lists shared-drive
        // roots. When that's what we're viewing, the current directory isn't a
        // real folder, so Paste / New Folder don't apply.
        let inVirtualContainer = !items.isEmpty && items.allSatisfy { $0.role == .driveRoot }

        // Right-click on empty area — offer Paste + New Folder.
        if clickedRow < 0 || clickedRow >= items.count {
            if inVirtualContainer || isReadOnly { return }
            let pasteItem = NSMenuItem(title: L10n.text("Paste"), action: #selector(handlePaste(_:)), keyEquivalent: "v")
            pasteItem.keyEquivalentModifierMask = [.command]
            pasteItem.target = self
            menu.addItem(pasteItem)
            if canCreateFolder {
                menu.addItem(.separator())
                let newFolderItem = NSMenuItem(title: L10n.text("New Folder"), action: #selector(handleCreateFolder(_:)), keyEquivalent: "")
                newFolderItem.target = self
                menu.addItem(newFolderItem)
            }
            return
        }

        if !displayedSelection.contains(clickedRow) {
            selectOnly(clickedRow)
        }

        let selectedRows = displayedSelection
        let contextItems = selectedRows.compactMap { index -> CloudFileItem? in
            guard index < items.count else { return nil }
            return items[index]
        }
        guard !contextItems.isEmpty else { return }

        // One string per side, not "Left"/"Right" in a placeholder: French, Spanish
        // and German inflect the word, which a substituted noun can't do.
        let targetsLeft = panelSide == .right

        // "Open With", first, where Finder keeps it. Files only, and real
        // ones: a shared-drive row has nothing to open. Nothing is on this
        // Mac yet, so the apps are looked up by type, from the names.
        if onOpenWith != nil,
           contextItems.allSatisfy({ !$0.isDirectory && $0.role == .normal }) {
            let types = contextItems.map {
                UTType(filenameExtension: ($0.name as NSString).pathExtension) ?? .data
            }
            menu.addItem(OpenWithMenu.item(for: .types(types)) { [weak self] app in
                self?.onOpenWith?(contextItems, app)
            })
            menu.addItem(.separator())
        }

        // Inside an archive the only other thing to do with a row is unpack it.
        if archiveMode {
            if !singlePaneMode {
                let extractItem = NSMenuItem(
                    title: targetsLeft ? L10n.text("Extract to Left Panel") : L10n.text("Extract to Right Panel"),
                    action: #selector(handleExtractToOtherPanel(_:)), keyEquivalent: ""
                )
                extractItem.target = self
                extractItem.representedObject = contextItems
                menu.addItem(extractItem)
            }
            return
        }

        if contextItems.count == 1, let vaultItem = vaultMenuItem(for: contextItems[0]) {
            menu.addItem(vaultItem)
            menu.addItem(.separator())
        }

        // Synthetic shared-drive nodes can't be renamed, deleted, moved, or
        // cut; the bare container can't even be copied. Suppress those rather
        // than offer actions that would just fail.
        let containsVirtualContainer = contextItems.contains { $0.role == .virtualContainer }
        let containsImmovable = contextItems.contains { $0.role != .normal }

        // Open in Finder — only for real items; synthetic container/drive-root
        // rows don't map to a concrete path inside the mounted volume.
        if !containsImmovable {
            let openInFinderItem = NSMenuItem(title: L10n.text("Open in Finder"), action: #selector(handleOpenInFinder(_:)), keyEquivalent: "")
            openInFinderItem.target = self
            openInFinderItem.representedObject = contextItems
            menu.addItem(openInFinderItem)

            // Offered even when the account isn't mounted — the handler
            // then offers to mount it, which is what the user wants anyway.
            let terminalItem = NSMenuItem(title: L10n.text("Open in Terminal"), action: #selector(handleOpenInTerminal(_:)), keyEquivalent: "")
            terminalItem.target = self
            terminalItem.representedObject = contextItems
            menu.addItem(terminalItem)
            menu.addItem(.separator())
        }

        // Share links are per-file: folders, multi-selections and synthetic
        // rows have no single shareable path.
        if shareCapabilities.canCreate,
           contextItems.count == 1,
           let file = contextItems.first,
           !file.isDirectory,
           file.role == .normal {
            let isShared = sharedPaths.contains(file.path)

            // A file that is already shared gets actions for the link it
            // has, rather than a "create" that the provider would reject.
            let shareItem = NSMenuItem(
                title: L10n.text("Copy Share Link"),
                action: isShared ? #selector(handleCopyExistingShareLink(_:)) : #selector(handleCopyShareLink(_:)),
                keyEquivalent: ""
            )
            shareItem.target = self
            shareItem.representedObject = file
            menu.addItem(shareItem)

            if isShared {
                // The state marker: a checked item reading "Shared" tells the
                // user at a glance, without a lookup on every right-click.
                let marker = NSMenuItem(title: L10n.text("Shared"), action: nil, keyEquivalent: "")
                marker.state = .on
                marker.isEnabled = false
                menu.addItem(marker)

                if shareCapabilities.canUpdate, shareCapabilities.hasOptions {
                    let changeItem = NSMenuItem(title: L10n.text("Change Sharing…"), action: #selector(handleShareLinkWithOptions(_:)), keyEquivalent: "")
                    changeItem.target = self
                    changeItem.representedObject = file
                    menu.addItem(changeItem)
                }
                if shareCapabilities.canRemove {
                    let stopItem = NSMenuItem(title: L10n.text("Stop Sharing"), action: #selector(handleStopSharing(_:)), keyEquivalent: "")
                    stopItem.target = self
                    stopItem.representedObject = file
                    menu.addItem(stopItem)
                }
            } else if shareCapabilities.hasOptions {
                // Only worth a sheet when there is actually something to set.
                let optionsItem = NSMenuItem(title: L10n.text("Share Link…"), action: #selector(handleShareLinkWithOptions(_:)), keyEquivalent: "")
                optionsItem.target = self
                optionsItem.representedObject = file
                menu.addItem(optionsItem)
            }
            menu.addItem(.separator())
        }

        if !containsImmovable {
            let cutCtx = NSMenuItem(title: L10n.text("Cut"), action: #selector(handleCut(_:)), keyEquivalent: "x")
            cutCtx.keyEquivalentModifierMask = [.command]
            cutCtx.target = self
            menu.addItem(cutCtx)
        }

        if !containsVirtualContainer {
            let copyCtx = NSMenuItem(title: L10n.text("Copy"), action: #selector(handleCopy(_:)), keyEquivalent: "c")
            copyCtx.keyEquivalentModifierMask = [.command]
            copyCtx.target = self
            menu.addItem(copyCtx)
        }

        // Paste targets the current directory, not the clicked item — only
        // offer it when that directory is a real folder and writable.
        if !inVirtualContainer, !isReadOnly {
            let pasteCtx = NSMenuItem(title: L10n.text("Paste"), action: #selector(handlePaste(_:)), keyEquivalent: "v")
            pasteCtx.keyEquivalentModifierMask = [.command]
            pasteCtx.target = self
            menu.addItem(pasteCtx)
        }

        menu.addItem(.separator())

        // Copy/Move to the other panel only make sense with two panels.
        if !singlePaneMode, !containsVirtualContainer {
            let copyItem = NSMenuItem(title: targetsLeft ? L10n.text("Copy to Left Panel") : L10n.text("Copy to Right Panel"), action: #selector(handleCopyToOtherPanel(_:)), keyEquivalent: "")
            copyItem.target = self
            copyItem.representedObject = contextItems
            menu.addItem(copyItem)
        }

        if !singlePaneMode, !containsImmovable {
            let moveItem = NSMenuItem(title: targetsLeft ? L10n.text("Move to Left Panel") : L10n.text("Move to Right Panel"), action: #selector(handleMoveToOtherPanel(_:)), keyEquivalent: "")
            moveItem.target = self
            moveItem.representedObject = contextItems
            menu.addItem(moveItem)
        }

        menu.addItem(.separator())

        // Extract — one archive at a time, like the local panel. Unpacking
        // into the other panel works from a read-only account too, which is
        // how a GitHub snapshot gets opened up.
        if contextItems.count == 1, let archive = contextItems.first,
           !archive.isDirectory, archive.role == .normal,
           ArchiveFormat.detect(fileName: archive.name) != nil {
            if onExtractHere != nil, !isReadOnly {
                let hereItem = NSMenuItem(
                    title: L10n.text("Extract Here"),
                    action: #selector(handleExtractHere(_:)), keyEquivalent: ""
                )
                hereItem.target = self
                hereItem.representedObject = archive
                menu.addItem(hereItem)
            }
            if !singlePaneMode {
                let thereItem = NSMenuItem(
                    title: targetsLeft ? L10n.text("Extract to Left Panel") : L10n.text("Extract to Right Panel"),
                    action: #selector(handleExtractToOtherPanel(_:)), keyEquivalent: ""
                )
                thereItem.target = self
                thereItem.representedObject = contextItems
                menu.addItem(thereItem)
            }
            menu.addItem(.separator())
        }

        // Compress — the archive is written back beside the selection, so
        // the folder has to be a real, writable one.
        if onCompress != nil, !isReadOnly, !inVirtualContainer, !containsImmovable {
            menu.addItem(CompressMenu.item(
                itemCount: contextItems.count, payload: contextItems,
                target: self, action: #selector(handleCompress(_:))
            ))
            menu.addItem(.separator())
        }

        // Tags are FileFluss's own record for a cloud item, so they need
        // nothing from the account — only a real item to belong to.
        if onChangeTags != nil, !containsImmovable {
            menu.addItem(TagMenu.item(
                selection: contextItems.map { ($0.id, tags[$0.path] ?? []) },
                target: self, action: #selector(handleChangeTags(_:))
            ))
        }
        // Synthetic containers ("Shared drives") never take part in a sync.
        if !containsImmovable {
            menu.addItem(SyncExclusionMenu.item(names: contextItems.map(\.name)))
        }
        menu.addItem(.separator())

        // Rename — only for single, renamable selection (not on read-only devices)
        if contextItems.count == 1, contextItems[0].role == .normal, !isReadOnly {
            let renameItem = NSMenuItem(title: L10n.text("Rename"), action: #selector(handleRename(_:)), keyEquivalent: "")
            renameItem.target = self
            renameItem.representedObject = contextItems[0]
            menu.addItem(renameItem)
        }

        if canCreateFolder, !inVirtualContainer {
            let newFolderItem = NSMenuItem(title: L10n.text("New Folder"), action: #selector(handleCreateFolder(_:)), keyEquivalent: "")
            newFolderItem.target = self
            menu.addItem(newFolderItem)
        }

        if contextItems.count == 1, let folder = contextItems.first, folder.isDirectory {
            menu.addItem(.separator())

            let favItem = NSMenuItem(title: L10n.text("Add to Favorites"), action: #selector(handleAddToFavorites(_:)), keyEquivalent: "")
            favItem.target = self
            favItem.representedObject = folder
            menu.addItem(favItem)

            // The bare container has no single size worth computing.
            if folder.role != .virtualContainer {
                let calcItem = NSMenuItem(title: L10n.text("Calculate Folder Size"), action: #selector(handleCalculateFolderSize(_:)), keyEquivalent: "")
                calcItem.target = self
                calcItem.representedObject = folder
                menu.addItem(calcItem)
            }
        }

        if !containsImmovable, canDelete {
            menu.addItem(.separator())
            let deleteItem = NSMenuItem(title: L10n.text("Delete"), action: #selector(handleDeleteFromMenu(_:)), keyEquivalent: "")
            deleteItem.target = self
            deleteItem.representedObject = contextItems
            menu.addItem(deleteItem)
        }

        Self.removeRedundantSeparators(menu)
    }

    /// Strips leading/trailing separators and collapses consecutive ones, so
    /// conditionally-omitted menu items don't leave dangling dividers.
    private static func removeRedundantSeparators(_ menu: NSMenu) {
        while let first = menu.items.first, first.isSeparatorItem {
            menu.removeItem(first)
        }
        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(last)
        }
        var index = menu.items.count - 1
        while index > 0 {
            if menu.items[index].isSeparatorItem, menu.items[index - 1].isSeparatorItem {
                menu.removeItem(at: index)
            }
            index -= 1
        }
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
            // A collection view reports only selections the user made.
            gallerySelectionDidChange()
        }
    }

    /// For a Cryptomator vault's folder: entering its password, or locking
    /// it again.
    func vaultMenuItem(for folder: CloudFileItem) -> NSMenuItem? {
        guard let vault = vaultState(of: folder) else { return nil }
        let item = switch vault {
        case .locked: NSMenuItem(title: L10n.text("Unlock Vault…"), action: #selector(handleUnlockVault(_:)), keyEquivalent: "")
        case .unlocked: NSMenuItem(title: L10n.text("Lock Vault"), action: #selector(handleLockVault(_:)), keyEquivalent: "")
        }
        item.target = self
        item.representedObject = folder
        return item
    }

    @objc func handleUnlockVault(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? CloudFileItem else { return }
        onUnlockVault?(folder)
    }

    @objc func handleLockVault(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? CloudFileItem else { return }
        onLockVault?(folder)
    }

    /// The vault an ordinary folder is; nil for everything else.
    func vaultState(of item: CloudFileItem) -> VaultFolderState? {
        guard !vaultFolders.isEmpty, showsFolderIcon(item), item.role == .normal else { return nil }
        return vaultFolders[item.path]
    }

    private func displayedKind(for item: CloudFileItem) -> String {
        vaultState(of: item) == nil ? item.kind : L10n.text("Cryptomator vault")
    }

    /// Rewrites the Kind column of what is on screen, after folders turned
    /// out to be vaults.
    func refreshVisibleKinds() {
        guard let tableView else { return }
        let column = tableView.column(withIdentifier: .cloudKindColumn)
        guard column >= 0 else { return }
        let rows = tableView.rows(in: tableView.visibleRect)
        for row in rows.location..<(rows.location + rows.length) where row < items.count {
            let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView
            cell?.textField?.stringValue = displayedKind(for: items[row])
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
            let column = tableView.column(withIdentifier: .cloudNameColumn)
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

    /// What a gallery tile, which has no Kind column, says about its item.
    func toolTip(for item: CloudFileItem) -> String {
        vaultState(of: item) == nil ? item.name : item.name + "\n" + L10n.text("Cryptomator vault")
    }

    /// Whether the row is drawn as an ordinary folder, which is what takes
    /// a tag's colour. A shared drive keeps its drive glyph.
    private func showsFolderIcon(_ item: CloudFileItem) -> Bool {
        item.isDirectory && item.symbolIconOverride == nil
    }

    private func applyTags(to cell: NSTableCellView, item: CloudFileItem) {
        let itemTags = tags[item.path] ?? []
        TagDotsView.find(in: cell)?.colors = itemTags.dotColors
        if showsFolderIcon(item) {
            cell.imageView?.image = FileTypeIcon.folderIcon(tint: itemTags.folderTint, vault: vaultState(of: item))
        }
        cell.imageView?.toolTip = vaultState(of: item) == nil ? nil : L10n.text("Cryptomator vault")
    }

    func applyTags(to tile: FileGalleryItem, item: CloudFileItem) {
        let itemTags = tags[item.path] ?? []
        let size = (galleryMetrics ?? FileGalleryMetrics()).thumbnailSize
        tile.showTags(
            itemTags.dotColors,
            folderIcon: showsFolderIcon(item)
                ? FileTypeIcon.folderIcon(pointSize: size, tint: itemTags.folderTint, vault: vaultState(of: item)) : nil
        )
        tile.setToolTip(toolTip(for: item))
    }

    @objc func handleCopyToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [CloudFileItem] else { return }
        onCopyToOtherPanel?(contextItems)
    }

    @objc func handleMoveToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [CloudFileItem] else { return }
        onMoveToOtherPanel?(contextItems)
    }

    @objc func handleCopyShareLink(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? CloudFileItem else { return }
        onCreateShareLink?(item, false)
    }

    @objc func handleShareLinkWithOptions(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? CloudFileItem else { return }
        onCreateShareLink?(item, true)
    }

    @objc func handleCopyExistingShareLink(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? CloudFileItem else { return }
        onCopyExistingShareLink?(item)
    }

    @objc func handleStopSharing(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? CloudFileItem else { return }
        onStopSharing?(item)
    }

    @objc func handleAddToFavorites(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? CloudFileItem else { return }
        onAddToFavorites?(folder)
    }

    @objc func handleCalculateFolderSize(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? CloudFileItem else { return }
        onCalculateFolderSize?(folder)
    }

    @objc func handleOpenInFinder(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [CloudFileItem] else { return }
        onOpenInFinder?(contextItems)
    }

    @objc func handleOpenInTerminal(_ sender: NSMenuItem) {
        let contextItems = sender.representedObject as? [CloudFileItem] ?? []
        onOpenInTerminal?(contextItems)
    }

    @objc func handleCreateFolder(_ sender: NSMenuItem) {
        onCreateFolder?()
    }

    @objc func handleExtractHere(_ sender: NSMenuItem) {
        guard let archive = sender.representedObject as? CloudFileItem else { return }
        onExtractHere?(archive)
    }

    @objc func handleExtractToOtherPanel(_ sender: NSMenuItem) {
        guard let contextItems = sender.representedObject as? [CloudFileItem] else { return }
        onExtractToOtherPanel?(contextItems)
    }

    @objc func handleCompress(_ sender: NSMenuItem) {
        guard let request = sender.representedObject as? CompressRequest,
              let contextItems = request.items as? [CloudFileItem] else { return }
        onCompress?(contextItems, request.format)
    }

    @objc func handleRename(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? CloudFileItem else { return }
        onRename?(item)
    }

    // MARK: - Header menu (column visibility)

    private func populateHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let visible = FileListColumnPrefs.visibleColumns(forCloud: true)
        for column in FileListColumnPrefs.availableColumns(forCloud: true) {
            let item = NSMenuItem(title: column.title, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = visible.contains(column) ? .on : .off
            menu.addItem(item)
        }
        if clickedHeaderColumnIdentifier() == .cloudNameColumn {
            menu.addItem(.separator())
            let autoItem = NSMenuItem(title: L10n.text("Auto Resize"), action: #selector(toggleNameAutoResize(_:)), keyEquivalent: "")
            autoItem.target = self
            autoItem.state = FileListColumnPrefs.nameAutoResize(forCloud: true) ? .on : .off
            menu.addItem(autoItem)
        }
    }

    /// Header column the user right-clicked, identified by its
    /// NSUserInterfaceItemIdentifier. NSMenu's delegate doesn't surface
    /// the click location, so read it off the current event.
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
        FileListColumnPrefs.toggle(id, forCloud: true)
    }

    @objc func toggleNameAutoResize(_ sender: NSMenuItem) {
        let next = !FileListColumnPrefs.nameAutoResize(forCloud: true)
        FileListColumnPrefs.setNameAutoResize(next, forCloud: true)
        applyNameColumnAutoResize()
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

    // MARK: - Drag Source

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        pasteboardWriter(at: row)
    }

    /// What a drag of the item at `index` puts on the pasteboard — the same
    /// for a row and a tile.
    func pasteboardWriter(at index: Int) -> (any NSPasteboardWriting)? {
        guard index >= 0, index < items.count else { return nil }
        let item = items[index]

        // Inside an archive the drop end gets a promise that unpacks the
        // entry, the same as the local panel's — the cloud flow's promise is
        // a marker for a provider download, and the provider has never heard
        // of this path.
        if archiveMode, let plan = archiveDragPlan {
            let fileType = item.isDirectory ? UTType.folder.identifier : UTType.data.identifier
            let provider = NSFilePromiseProvider(fileType: fileType, delegate: archivePromiseDelegate)
            provider.userInfo = ArchiveEntryPromise(
                entryPath: plan.entryPath(forName: item.name), name: item.name, plan: plan
            )
            return provider
        }

        filePromiseDelegate.downloadHandler = onDownloadToTemp
        let fileType = item.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        let provider = NSFilePromiseProvider(fileType: fileType, delegate: filePromiseDelegate)
        provider.userInfo = item
        return provider
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        dragBegan(at: rowIndexes)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragEnded()
    }

    func dragBegan(at indexes: IndexSet) {
        currentDragItems = indexes.compactMap { index in
            guard index < items.count else { return nil }
            return items[index]
        }
        // Not announced from inside an archive: the receiving panel would
        // take it for a cloud drag and try to download the entries.
        if !archiveMode { onDragSessionStarted?(currentDragItems) }
    }

    func dragEnded() {
        currentDragItems = []
        onDragSessionEnded?()
    }

    // MARK: - Drop Destination (accept local files for upload)

    /// Arms the spring for the hovered row, or cancels it when there is no
    /// folder worth opening under the cursor. The folder a drag came from is
    /// excluded: opening it would move the ground under the drag.
    private func armSpringLoad(row: Int?) {
        guard onSpringLoadFolder != nil else { return }
        guard let row, row >= 0, row < items.count else {
            springLoad.disarm()
            return
        }
        let item = items[row]
        guard item.isDirectory, !currentDragItems.contains(where: { $0.id == item.id }) else {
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

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        switch dropTarget(for: info, onItemAt: dropOperation == .on ? row : nil) {
        case .refuse:
            return []
        case .item(let operation):
            return operation
        case .background(let operation):
            // Fall back to dropping on the background (current directory)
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
        // An archive listing is read-only; there is nowhere for a drop to go.
        if archiveMode { return .refuse }

        // Hovering a folder opens it after a moment, so a drag can be carried
        // into a subfolder without dropping first.
        armSpringLoad(row: index)

        // Internal drag from the same cloud panel: allow drop onto a subfolder row
        if !currentDragItems.isEmpty, let index, index >= 0, index < items.count {
            let target = items[index]
            if target.isDirectory, !currentDragItems.contains(where: { $0.id == target.id }) {
                return .item(.generic)
            }
        }

        let hasPromises = info.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
        let hasURLs = info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])

        if hasPromises || hasURLs {
            // Allow dropping onto a specific subfolder row
            if let index, index >= 0, index < items.count, items[index].isDirectory {
                return .item(hasPromises ? .copy : .generic)
            }
            // Fall back to dropping on the background (current directory)
            return .background(hasPromises ? .copy : .generic)
        }
        return .refuse
    }

    /// Runs a drop on the item at `index`, or on the folder on screen when
    /// `index` is nil.
    func performDrop(_ info: any NSDraggingInfo, onItemAt index: Int?) -> Bool {
        cancelSpringLoad()
        if archiveMode { return false }

        // Resolve an optional subfolder target from the drop row
        var targetFolder: CloudFileItem?
        if let index, index >= 0, index < items.count, items[index].isDirectory {
            targetFolder = items[index]
        }

        // Internal drag: drop onto a subfolder in the same panel
        if !currentDragItems.isEmpty, let target = targetFolder,
           !currentDragItems.contains(where: { $0.id == target.id }) {
            onInternalCloudDrop?(currentDragItems, target)
            return true
        }

        // Handle file promises — call immediately before the drag session
        // ends. Another cloud panel's promises are a marker only: that flow
        // transfers cloud-to-cloud and says so by returning true. Anything
        // else — today, entries dragged out of an archive — carries a
        // promise that writes a real file, so it is written to a staging
        // folder and then uploaded like any local drop.
        if info.draggingPasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) {
            if onReceiveCloudDrop?(targetFolder) != true {
                uploadPromisedFiles(info, into: targetFolder)
            }
            return true
        }

        guard let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else {
            return false
        }
        onDrop?(urls, targetFolder)
        return true
    }

    /// Writes the dragged promises to a staging folder and then hands them
    /// to the ordinary upload path, which gets the conflict dialog, the
    /// progress row and the space check for free.
    private func uploadPromisedFiles(_ info: any NSDraggingInfo, into targetFolder: CloudFileItem?) {
        guard let receivers = info.draggingPasteboard.readObjects(
            forClasses: [NSFilePromiseReceiver.self], options: nil
        ) as? [NSFilePromiseReceiver], !receivers.isEmpty else { return }

        let staging = StagingLocation.stagingDirectory(prefix: "drop")
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        nonisolated(unsafe) let onDrop = self.onDrop
        let countdown = PromiseCountdown(receivers.count)
        // `@Sendable` for the same reason as the local panel's receiver: it
        // runs on `queue`, and a main-actor closure called there is stopped
        // by the runtime. The URLs are collected on the main queue.
        let reader: @Sendable (URL, (any Error)?) -> Void = { url, error in
            DispatchQueue.main.async {
                if error == nil { countdown.staged.append(url) }
                countdown.remaining -= 1
                guard countdown.remaining == 0 else { return }
                if countdown.staged.isEmpty {
                    try? FileManager.default.removeItem(at: staging)
                } else {
                    onDrop?(countdown.staged, targetFolder)
                }
            }
        }
        for receiver in receivers {
            receiver.receivePromisedFiles(
                atDestination: staging, options: [:], operationQueue: queue, reader: reader
            )
        }
    }

    // MARK: - Cell Factories

    private static let cloudBadgeTag = 9911

    private func makeNameCell(for item: CloudFileItem, in tableView: NSTableView) -> NSTableCellView {
        let id = NSUserInterfaceItemIdentifier("CloudNameCell")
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

            // Small overlay badge for iCloud evicted / downloading items.
            // Pinned to the bottom-right of the file icon so it overlaps
            // the corner without obscuring file-type recognition.
            let badge = NSImageView()
            badge.tag = Self.cloudBadgeTag
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            badge.isHidden = true

            cell.addSubview(imageView)
            cell.addSubview(textField)
            cell.addSubview(badge)
            cell.imageView = imageView
            cell.textField = textField

            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2 + FileListNameColumn.leadingInset),
                imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                imageView.widthAnchor.constraint(equalToConstant: 18),
                imageView.heightAnchor.constraint(equalToConstant: 18),
                textField.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 6),
                textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                badge.trailingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 2),
                badge.bottomAnchor.constraint(equalTo: imageView.bottomAnchor, constant: 2),
                badge.widthAnchor.constraint(equalToConstant: 11),
                badge.heightAnchor.constraint(equalToConstant: 11),
            ] + TagDotsView.add(to: cell, after: textField))
        }

        let itemTags = tags[item.path] ?? []
        TagDotsView.find(in: cell)?.colors = itemTags.dotColors

        cell.textField?.stringValue = displayedName(for: item)
        cell.textField?.textColor = FileListTheme.palette.ink
        cell.textField?.font = FileListRowSizePrefs.current.systemFont

        if let symbol = item.symbolIconOverride,
           let symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            // Synthetic entries (e.g. Google Drive "Shared drives") render as a
            // drive glyph rather than the standard folder icon.
            cell.imageView?.image = symbolImage
            cell.imageView?.contentTintColor = .secondaryLabelColor
        } else if item.isDirectory {
            cell.imageView?.image = FileTypeIcon.folderIcon(tint: itemTags.folderTint, vault: vaultState(of: item))
            cell.imageView?.contentTintColor = nil
        } else {
            cell.imageView?.image = FreeFileIcon.icon(forFilename: item.name)
                ?? FileTypeIcon.icon(forFilename: item.name)
            cell.imageView?.contentTintColor = nil
        }

        cell.imageView?.toolTip = vaultState(of: item) == nil ? nil : L10n.text("Cryptomator vault")

        if let badge = cell.viewWithTag(Self.cloudBadgeTag) as? NSImageView {
            switch item.downloadStatus {
            case .local:
                badge.isHidden = true
                badge.image = nil
            case .evicted:
                badge.isHidden = false
                badge.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: "Not downloaded")
                badge.contentTintColor = .secondaryLabelColor
            case .downloading:
                badge.isHidden = false
                badge.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Downloading")
                badge.contentTintColor = .controlAccentColor
            }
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

// MARK: - File Promise Delegate Helper

class CloudFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    nonisolated(unsafe) var downloadHandler: ((CloudFileItem, @escaping (URL?) -> Void) -> Void)?

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        guard let item = filePromiseProvider.userInfo as? CloudFileItem else { return "unknown" }
        return item.name
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler handler: @escaping ((any Error)?) -> Void) {
        // No-op: actual download is triggered by the copy/move dialog on the receiving side
        handler(nil)
    }

    nonisolated func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        .main
    }
}

// MARK: - Column Identifiers

private extension NSUserInterfaceItemIdentifier {
    static let cloudNameColumn = NSUserInterfaceItemIdentifier("CloudNameColumn")
    static let cloudDateColumn = NSUserInterfaceItemIdentifier("CloudDateColumn")
    static let cloudSizeColumn = NSUserInterfaceItemIdentifier("CloudSizeColumn")
    static let cloudKindColumn = NSUserInterfaceItemIdentifier("CloudKindColumn")
}
