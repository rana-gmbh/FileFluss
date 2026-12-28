import SwiftUI
import FileFlussCore

struct FileListView: View {
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @AppStorage("showStatusBar") private var showStatusBar = true
    @AppStorage("hideFileExtensions") private var hideFileExtensions = false
    /// Mirrors the Settings → "Confirm before deleting" toggle. When off,
    /// the menu/keyboard Delete action skips the dialog and moves to Trash
    /// straight away. Kept in sync with `SettingsView`'s @AppStorage key.
    @AppStorage("confirmDelete") private var confirmDelete = true
    @State private var showDropConfirmation: Bool = false
    @State private var showSlowLoadIndicator: Bool = false
    @State private var showDeleteConfirmation: Bool = false
    /// Drives the "Delete Immediately?" dialog. We can't bind it straight to
    /// `fm.itemsNeedingPermanentDelete` because that array is populated the
    /// instant the "Move to Trash" dialog is dismissed, and SwiftUI refuses to
    /// present a second confirmationDialog while another is still animating
    /// away — so the prompt silently never appeared (the no-Trash-volume bug).
    /// Instead we observe the array and flip this flag a beat later.
    @State private var showPermanentDeleteConfirmation: Bool = false
    /// Presented when macOS refuses the Trash for want of permission.
    @State private var showPermissionBlockedAlert: Bool = false
    @State private var showCloudDropConfirmation: Bool = false
    @State private var pendingCloudDrop: PendingCloudDrop?
    @State private var showNewFolderDialog: Bool = false
    @State private var newFolderName: String = ""
    @State private var showRenameDialog: Bool = false
    @State private var renameText: String = ""
    @State private var renameItem: FileItem?
    /// Free/total bytes of the volume backing the current folder, shown in the
    /// status bar like a cloud account's quota. Refreshed when the folder or
    /// its contents change.
    @State private var volumeCapacity: (free: Int64, total: Int64)?

    struct PendingCloudDrop {
        let sourceItems: [CloudFileItem]
        let sourceAccountId: UUID
        let targetDirectory: URL
    }

    private var fm: FileManagerViewModel {
        appState.fileManager(for: panelSide)
    }

    /// Direction for conflict dialog: source panel → destination panel (this panel receives)
    private var incomingDirection: ConflictDirection {
        panelSide == .right ? .leftToRight : .rightToLeft
    }

    /// Direction for conflict dialog: this panel → other panel (this panel sends)
    private var outgoingDirection: ConflictDirection {
        panelSide == .left ? .leftToRight : .rightToLeft
    }


    var body: some View {
        VStack(spacing: 0) {
            pathBar
            LayoutDivider()
            if fm.isFilterBarVisible {
                PanelFilterBar(text: Bindable(fm).searchText, isVisible: Bindable(fm).isFilterBarVisible)
                LayoutDivider()
            }
            fileArea
                .overlay(alignment: .topTrailing) {
                    if showSlowLoadIndicator {
                        ProgressView()
                            .controlSize(.small)
                            .padding(8)
                    }
                }
                // Only for a load that's noticeably slow: a spinner on every
                // refresh would be its own kind of flicker.
                .task(id: fm.isLoading) {
                    guard fm.isLoading else {
                        showSlowLoadIndicator = false
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled, fm.isLoading { showSlowLoadIndicator = true }
                }
            if showStatusBar {
                LayoutDivider()
                statusFooter
            }
        }
        .confirmationDialog(
            L10n.text("Move or Copy?"),
            isPresented: $showDropConfirmation,
            presenting: fm.pendingDrop
        ) { drop in
            Button(L10n.text("Copy Here")) { runLocalDrop(drop, isMove: false) }
            Button(L10n.text("Move Here")) { runLocalDrop(drop, isMove: true) }
            Button(L10n.text("Cancel"), role: .cancel) {
                fm.pendingDrop = nil
            }
        } message: { drop in
            let count = drop.items.count
            let name = drop.destinationFolder.lastPathComponent
            Text(count == 1
                 ? L10n.format("What would you like to do with \"%@\" in \"%@\"?", drop.items[0].name, name)
                 : L10n.format("What would you like to do with %d items in \"%@\"?", count, name))
        }
        .confirmationDialog(
            L10n.text("Move to Trash"),
            isPresented: $showDeleteConfirmation
        ) {
            // `.defaultAction` matters here for two reasons. First, it
            // matches Finder's own Move-to-Trash dialog where Return
            // confirms. Second — and more importantly — without it the
            // Return keypress isn't consumed by the dialog, so it
            // propagates to the global menu-shortcut dispatcher and fires
            // `KeyboardCommand.rename` (also bound to Return), which
            // queues a rename and pops the rename window up the moment
            // the user dismisses the delete dialog with a mouse click.
            Button(L10n.text("Move to Trash"), role: .destructive) {
                Task {
                    await fm.trashSelectedItems()
                    await appState.refreshAllPanels()
                }
            }
            .keyboardShortcut(.defaultAction)
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            let items = fm.selectedItems
            if items.count == 1 {
                Text(L10n.format("Are you sure you want to move \"%@\" to the Trash?", items[0].name))
            } else {
                Text(L10n.format("Are you sure you want to move %d items to the Trash?", items.count))
            }
        }
        .onChange(of: fm.itemsBlockedByPermission.isEmpty) { _, isEmpty in
            guard !isEmpty else { return }
            // Same deferral as below: the Move-to-Trash dialog has to be
            // gone before another one can present.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                showPermissionBlockedAlert = true
            }
        }
        .confirmationDialog(
            trashRefusalTitle(fm.trashRefusal),
            isPresented: $showPermissionBlockedAlert
        ) {
            switch fm.trashRefusal {
            case .trashFolderUnwritable(let trashPath, _):
                Button(L10n.text("Copy Repair Command")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(
                        FileSystemService.trashRepairCommand(trashPath: trashPath), forType: .string)
                    fm.itemsBlockedByPermission = []
                }
                .keyboardShortcut(.defaultAction)
                deletePermanentlyBlockedButton(fm)
            case .folderNotWritable:
                // Deleting needs the same permission, so there's nothing to
                // offer but the explanation.
                Button(L10n.text("OK"), role: .cancel) { fm.itemsBlockedByPermission = [] }
            case .iCloudDrive:
                Button(L10n.text("Open Privacy Settings…")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
                        NSWorkspace.shared.open(url)
                    }
                    fm.itemsBlockedByPermission = []
                }
                .keyboardShortcut(.defaultAction)
                deletePermanentlyBlockedButton(fm)
            case .unknown:
                Button(L10n.text("Open Privacy Settings…")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                    fm.itemsBlockedByPermission = []
                }
                .keyboardShortcut(.defaultAction)
                deletePermanentlyBlockedButton(fm)
            }
            if !isFolderNotWritable(fm.trashRefusal) {
                Button(L10n.text("Cancel"), role: .cancel) { fm.itemsBlockedByPermission = [] }
            }
        } message: {
            Text(trashRefusalMessage(fm.trashRefusal, items: fm.itemsBlockedByPermission))
        }
        .onChange(of: fm.itemsNeedingPermanentDelete.isEmpty) { _, isEmpty in
            guard !isEmpty else { return }
            // Defer until the "Move to Trash" dialog has fully dismissed,
            // otherwise SwiftUI swallows this presentation (see the
            // `showPermanentDeleteConfirmation` declaration).
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                showPermanentDeleteConfirmation = true
            }
        }
        .confirmationDialog(
            L10n.text("Delete Immediately?"),
            isPresented: $showPermanentDeleteConfirmation
        ) {
            Button(L10n.text("Delete Permanently"), role: .destructive) {
                Task {
                    await fm.permanentlyDeletePendingItems()
                    await appState.refreshAllPanels()
                }
            }
            .keyboardShortcut(.defaultAction)
            Button(L10n.text("Cancel"), role: .cancel) { fm.itemsNeedingPermanentDelete = [] }
        } message: {
            let items = fm.itemsNeedingPermanentDelete
            if items.count == 1 {
                Text(L10n.format("\"%@\" can't be moved to the Trash because its volume doesn't have one. Delete it permanently? This can't be undone.", items[0].name))
            } else {
                Text(L10n.format("%d items can't be moved to the Trash because their volume doesn't have one. Delete them permanently? This can't be undone.", items.count))
            }
        }
        .confirmationDialog(
            L10n.text("Move or Copy?"),
            isPresented: $showCloudDropConfirmation,
            presenting: pendingCloudDrop
        ) { drop in
            Button(L10n.text("Copy Here")) {
                pendingCloudDrop = nil
                runCloudToLocalDrop(drop, isMove: false)
            }
            Button(L10n.text("Move Here")) {
                pendingCloudDrop = nil
                runCloudToLocalDrop(drop, isMove: true)
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                pendingCloudDrop = nil
            }
        } message: { drop in
            let count = drop.sourceItems.count
            let name = drop.targetDirectory.lastPathComponent
            Text(count == 1
                 ? L10n.format("What would you like to do with \"%@\" in \"%@\"?", drop.sourceItems[0].name, name)
                 : L10n.format("What would you like to do with %d items in \"%@\"?", count, name))
        }
        .alert(L10n.text("New Folder"), isPresented: $showNewFolderDialog) {
            TextField(L10n.text("Folder name"), text: $newFolderName)
            Button(L10n.text("Create")) {
                let name = newFolderName
                Task { await fm.createNewFolder(named: name) }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $showRenameDialog) {
            RenameSheet(
                text: $renameText,
                onRename: {
                    if let item = renameItem {
                        let newName = renameText
                        Task { await fm.renameItem(item, to: newName) }
                    }
                    showRenameDialog = false
                },
                onCancel: { showRenameDialog = false }
            )
        }
        .alert(
            L10n.text("Error"),
            isPresented: Binding(
                get: { fm.error != nil },
                set: { if !$0 { fm.error = nil } }
            ),
            presenting: fm.error
        ) { _ in
            Button(L10n.text("OK"), role: .cancel) { fm.error = nil }
        } message: { message in
            Text(message)
        }
        .alert(
            L10n.text("Archive failed"),
            isPresented: Binding(
                get: { fm.archiveError != nil },
                set: { if !$0 { fm.archiveError = nil } }
            ),
            presenting: fm.archiveError
        ) { _ in
            Button(L10n.text("OK"), role: .cancel) { fm.archiveError = nil }
        } message: { message in
            Text(message)
        }
        .onReceive(NotificationCenter.default.publisher(for: KeyboardCommand.quickFilter.notification)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud else { return }
            fm.isFilterBarVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuNewFolder)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud,
                  !fm.isBrowsingArchive else { return }
            newFolderName = L10n.text("New Folder")
            showNewFolderDialog = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuRename)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud,
                  !fm.isBrowsingArchive else { return }
            if let item = fm.selectedItems.first, fm.selectedItems.count == 1 {
                renameItem = item
                renameText = item.name
                showRenameDialog = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuDelete)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud,
                  !fm.isBrowsingArchive else { return }
            triggerDelete()
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuCopyToOtherPanel)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud else { return }
            let items = fm.selectedItems
            guard !items.isEmpty else { return }
            if fm.isBrowsingArchive {
                extractToOtherPanel(items)
                return
            }
            let otherSide: PanelSide = panelSide == .left ? .right : .left
            let transfer = TransferProgress(operation: "Copying", totalItems: items.count)
            appState.addTransfer(transfer, panel: otherSide)
            if let cloudId = appState.cloudAccountId(for: otherSide) {
                let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                cloudVM.conflictDirection = outgoingDirection
                transfer.task = Task { await cloudVM.uploadFiles(from: items.map(\.url), progress: transfer) }
            } else {
                let otherFM = appState.fileManager(for: otherSide)
                fm.conflictDirection = outgoingDirection
                transfer.task = Task {
                    await fm.performCopy(items: items, to: otherFM.currentDirectory, progress: transfer)
                    await appState.refreshAllPanels()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .menuMoveToOtherPanel)) { _ in
            guard appState.activePanel == panelSide, !appState.isActivePanelCloud,
                  !fm.isBrowsingArchive else { return }
            let items = fm.selectedItems
            guard !items.isEmpty else { return }
            let otherSide: PanelSide = panelSide == .left ? .right : .left
            let transfer = TransferProgress(operation: "Moving", totalItems: items.count)
            appState.addTransfer(transfer, panel: otherSide)
            if let cloudId = appState.cloudAccountId(for: otherSide) {
                let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                cloudVM.conflictDirection = outgoingDirection
                transfer.task = Task {
                    await cloudVM.uploadFiles(from: items.map(\.url), progress: transfer)
                    // Only what arrived: deleting here is permanent.
                    let landed = transfer.succeededNames
                    await fm.deleteItems(items.filter { landed.contains($0.url.lastPathComponent) })
                    await fm.refresh()
                }
            } else {
                let otherFM = appState.fileManager(for: otherSide)
                fm.conflictDirection = outgoingDirection
                transfer.task = Task {
                    await fm.performMove(items: items, to: otherFM.currentDirectory, progress: transfer)
                    await appState.refreshAllPanels()
                }
            }
        }
    }

    private var pathBar: some View {
        PanelHeader(
            panelSide: panelSide,
            title: fm.currentDirectory.lastPathComponent,
            hasParent: pathComponents.count > 1,
            isFilterVisible: Binding(
                get: { fm.isFilterBarVisible },
                set: { visible in
                    // Hiding the filter ends it, as Escape in it does.
                    if !visible { fm.searchText = "" }
                    fm.isFilterBarVisible = visible
                }
            )
        ) { size in
            Image(nsImage: FileTypeIcon.folderIcon(pointSize: size))
                .resizable()
                .frame(width: size, height: size)
        } path: {
            breadcrumbs
        }
    }

    private var breadcrumbs: some View {
        BreadcrumbScroller(current: pathComponents.last?.url) {
            ForEach(pathComponents, id: \.url) { component in
                PathComponentButton(
                    title: component.name,
                    isCurrent: component.url == pathComponents.last?.url,
                    onClick: {
                        Task { await fm.navigateTo(component.url) }
                    },
                    onDropURLs: { urls in
                        handlePathDropURLs(urls, target: component.url)
                    },
                    onDropCloudPromise: {
                        handlePathDropCloudPromise(target: component.url)
                    }
                )

                if component.url != fm.currentDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(palette.muted.ui.opacity(0.7))
                }
            }
        }
    }

    /// Map a drop of file URLs onto a breadcrumb component into the existing
    /// "Move or Copy?" confirmation flow. Resolves URLs against the current
    /// items first (covers same-panel drags) and falls back to building
    /// `FileItem`s from disk for Finder/cross-panel sources.
    /// Either presents the Move-to-Trash dialog or fires the trash action
    /// straight away, depending on the Settings "Confirm before deleting"
    /// preference. Used by both the menu (`menuDelete` notification) and
    /// the keyboard / context-menu Delete callback so the preference takes
    /// effect everywhere a delete can be initiated from this view.
    /// What a drag out of the open archive needs in order to unpack an
    /// entry at the drop end.
    private var archiveDragPlan: ArchiveDragPlan? {
        guard let session = fm.archiveSession else { return nil }
        return ArchiveDragPlan(
            archiveURL: session.archiveURL,
            format: session.format,
            tree: session.tree,
            innerPath: session.innerPath,
            markQuarantined: session.isUntrusted
        )
    }

    /// Sends the selection to the other panel.
    ///
    /// Inside an archive the selected entries are unpacked and then moved on
    /// — unpacking into FileFluss's staging folder first rather than straight
    /// into the destination, so the usual conflict dialog gets its say about
    /// a name that is already taken. The move costs nothing when staging and
    /// destination share a volume, which is the normal case.
    ///
    /// Outside one, the selected archive is unpacked into the other panel's
    /// folder — or, when that panel is a cloud account, into staging and then
    /// uploaded.
    private func extractToOtherPanel(_ items: [FileItem]) {
        guard !items.isEmpty else { return }
        let otherSide: PanelSide = panelSide == .left ? .right : .left
        let cloudId = appState.cloudAccountId(for: otherSide)
        let transfer = TransferProgress(operation: "Extracting", totalItems: items.count)
        appState.addTransfer(transfer, panel: otherSide)
        fm.conflictDirection = outgoingDirection

        if fm.isBrowsingArchive {
            transfer.task = Task {
                let staged = await fm.materialiseFromArchive(items, progress: transfer)
                guard !staged.isEmpty else {
                    transfer.endTime = Date()
                    transfer.isComplete = true
                    return
                }
                if let cloudId {
                    let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                    cloudVM.conflictDirection = outgoingDirection
                    await cloudVM.uploadFiles(from: staged, progress: transfer)
                } else {
                    let otherFM = appState.fileManager(for: otherSide)
                    await fm.performMove(
                        items: staged.map { FileItem(url: $0) },
                        to: otherFM.currentDirectory,
                        progress: transfer
                    )
                    await appState.refreshAllPanels()
                }
            }
            return
        }

        guard let archive = items.first else { return }
        transfer.task = Task {
            if let cloudId {
                guard let extracted = await fm.extractArchiveToStaging(archive, progress: transfer) else {
                    transfer.endTime = Date()
                    transfer.isComplete = true
                    return
                }
                let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                cloudVM.conflictDirection = outgoingDirection
                await cloudVM.uploadFiles(from: extracted.items, progress: transfer)
                try? FileManager.default.removeItem(at: extracted.staging)
            } else {
                let otherFM = appState.fileManager(for: otherSide)
                await fm.extractArchive(
                    archive, into: otherFM.currentDirectory, progress: transfer
                )
                await appState.refreshAllPanels()
            }
        }
    }

    private func triggerDelete() {
        // Deleting inside an archive would mean rewriting it, which FileFluss
        // doesn't do — the affordance is withheld rather than offered and
        // then refused.
        guard !fm.isBrowsingArchive, !fm.selectedItems.isEmpty else { return }
        if confirmDelete {
            showDeleteConfirmation = true
        } else {
            Task {
                await fm.trashSelectedItems()
                await appState.refreshAllPanels()
            }
        }
    }

    private func handlePathDropURLs(_ urls: [URL], target: URL) -> Bool {
        // A breadcrumb inside an archive points at a path with no folder
        // behind it, so there is nowhere to drop.
        guard !fm.isBrowsingArchive else { return false }
        let urlPaths = Set(urls.map { $0.standardizedFileURL.path() })
        let matched = fm.items.filter { urlPaths.contains($0.url.standardizedFileURL.path()) }
        let droppedItems: [FileItem]
        if !matched.isEmpty {
            droppedItems = matched
        } else {
            droppedItems = urls.compactMap { url -> FileItem? in
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return FileItem(url: url)
            }
        }
        guard !droppedItems.isEmpty else { return false }

        // Don't drop a folder onto itself or into the directory it already lives in.
        if droppedItems.contains(where: { $0.url.standardizedFileURL == target.standardizedFileURL }) {
            return false
        }
        let allInSameDir = droppedItems.allSatisfy {
            $0.url.deletingLastPathComponent().standardizedFileURL == target.standardizedFileURL
        }
        guard !allInSameDir else { return false }

        let drop = FileManagerViewModel.PendingDrop(items: droppedItems, destinationFolder: target)
        presentOrRunLocalDrop(drop)
        return true
    }

    /// Drop a cloud-panel drag onto a breadcrumb component. Reuses
    /// `cloudDragSource*` state set by the cloud panel's drag-start hook.
    private func handlePathDropCloudPromise(target: URL) -> Bool {
        guard !fm.isBrowsingArchive,
              !appState.cloudDragSourceItems.isEmpty,
              let sourceAccountId = appState.cloudDragSourceAccountId else { return false }
        let drop = PendingCloudDrop(
            sourceItems: appState.cloudDragSourceItems,
            sourceAccountId: sourceAccountId,
            targetDirectory: target
        )
        presentOrRunCloudToLocalDrop(drop)
        return true
    }

    /// Decides whether to show the Move/Copy dialog or run the operation
    /// directly based on `appState.dragDropMode`.
    private func presentOrRunLocalDrop(_ drop: FileManagerViewModel.PendingDrop) {
        fm.pendingDrop = drop
        switch appState.dragDropMode {
        case .copy:
            runLocalDrop(drop, isMove: false)
            fm.pendingDrop = nil
        case .move:
            runLocalDrop(drop, isMove: true)
            fm.pendingDrop = nil
        case .ask:
            showDropConfirmation = true
        }
    }

    private func presentOrRunCloudToLocalDrop(_ drop: PendingCloudDrop) {
        switch appState.dragDropMode {
        case .copy:
            runCloudToLocalDrop(drop, isMove: false)
        case .move:
            runCloudToLocalDrop(drop, isMove: true)
        case .ask:
            pendingCloudDrop = drop
            showCloudDropConfirmation = true
        }
    }

    private func runLocalDrop(_ drop: FileManagerViewModel.PendingDrop, isMove: Bool) {
        let items = drop.items
        let dest = drop.destinationFolder
        Task {
            await appState.gateTransfer(
                destAccountId: nil, destLocalDir: dest,
                localSources: items.map(\.url), isMove: isMove, verb: isMove ? "Move" : "Copy"
            ) {
                let transfer = TransferProgress(operation: isMove ? "Moving" : "Copying", totalItems: items.count)
                appState.addTransfer(transfer, panel: panelSide)
                fm.conflictDirection = incomingDirection
                transfer.task = Task {
                    if isMove {
                        await fm.performMove(items: items, to: dest, progress: transfer)
                    } else {
                        await fm.performCopy(items: items, to: dest, progress: transfer)
                    }
                    await appState.refreshAllPanels()
                }
            }
        }
    }

    private func runCloudToLocalDrop(_ drop: PendingCloudDrop, isMove: Bool) {
        let sourceItems = drop.sourceItems
        let targetDir = drop.targetDirectory
        let sourceAccountId = drop.sourceAccountId
        // The cloud drag must originate from the *other* panel (we're a
        // local panel). Fall back to the recorded drag side just in case.
        let sourceSide = appState.cloudDragSourceSide
            ?? (panelSide == .left ? .right : .left)
        Task {
            await appState.gateTransfer(
                destAccountId: nil, destLocalDir: targetDir,
                cloudSources: sourceItems.map { (sourceAccountId, $0) }, isMove: isMove, verb: isMove ? "Move" : "Copy"
            ) {
                let transfer = TransferProgress(operation: isMove ? "Moving" : "Copying", totalItems: sourceItems.count)
                appState.addTransfer(transfer, panel: panelSide)
                transfer.task = Task {
                    let cloudVM = appState.cloudFileManager(for: sourceAccountId, side: sourceSide)
                    cloudVM.conflictDirection = incomingDirection
                    await cloudVM.downloadItems(sourceItems, to: targetDir, progress: transfer)
                    if isMove {
                        // Only the items that actually downloaded. Per-item
                        // failures are deliberately swallowed to keep the
                        // batch going, and the user can skip or cancel — so
                        // the source list is not proof anything arrived.
                        let landed = transfer.succeededNames
                        let transferred = sourceItems.filter { landed.contains($0.name) }
                        if !transferred.isEmpty {
                            await cloudVM.deleteItems(transferred)
                        }
                    }
                    await fm.refresh()
                }
            }
        }
    }

    private var fileArea: some View {
        Group {
            // Only with nothing to show. The table stays up during a refresh,
            // so a finished transfer doesn't cost the scroll position, the
            // sort arrow or the column widths.
            if fm.isLoading && fm.items.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NativeFileList(
                    items: fm.filteredItems,
                    currentDirectory: fm.currentDirectory,
                    panelSide: panelSide,
                    hideFileExtensions: hideFileExtensions,
                    selectedIDs: Bindable(fm).selectedItemIDs,
                    quickLookController: fm.quickLookController,
                    onDoubleClick: { item in
                        Task {
                            await fm.openItem(item)
                            // Entering a folder reloads the list, which drops
                            // first responder; ask for it back so the arrow
                            // keys keep working without re-clicking the pane.
                            if item.isDirectory { appState.requestActivePanelFocus() }
                        }
                    },
                    onSpringLoadFolder: { folder in
                        // Navigate only — no focus request: taking first
                        // responder in the middle of a drag would fight the
                        // drag session for it.
                        Task { await fm.openItem(folder) }
                    },
                    onDrop: { droppedItems, targetURL in
                        let drop = FileManagerViewModel.PendingDrop(
                            items: droppedItems,
                            destinationFolder: targetURL
                        )
                        presentOrRunLocalDrop(drop)
                    },
                    onKeySpace: {
                        fm.toggleQuickLook()
                    },
                    onDelete: {
                        triggerDelete()
                    },
                    onCopyToOtherPanel: { items in
                        let otherSide: PanelSide = panelSide == .left ? .right : .left
                        let cloudId = appState.cloudAccountId(for: otherSide)
                        let destDir = cloudId == nil ? appState.fileManager(for: otherSide).currentDirectory : nil
                        Task {
                            await appState.gateTransfer(
                                destAccountId: cloudId, destLocalDir: destDir,
                                localSources: items.map(\.url), isMove: false, verb: "Copy"
                            ) {
                                let transfer = TransferProgress(operation: "Copying", totalItems: items.count)
                                appState.addTransfer(transfer, panel: otherSide)
                                fm.conflictDirection = outgoingDirection
                                if let cloudId {
                                    let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                                    cloudVM.conflictDirection = outgoingDirection
                                    transfer.task = Task {
                                        await cloudVM.uploadFiles(from: items.map(\.url), progress: transfer)
                                    }
                                } else {
                                    let otherFM = appState.fileManager(for: otherSide)
                                    transfer.task = Task {
                                        await fm.performCopy(items: items, to: otherFM.currentDirectory, progress: transfer)
                                        await appState.refreshAllPanels()
                                    }
                                }
                            }
                        }
                    },
                    onMoveToOtherPanel: { items in
                        let otherSide: PanelSide = panelSide == .left ? .right : .left
                        let cloudId = appState.cloudAccountId(for: otherSide)
                        let destDir = cloudId == nil ? appState.fileManager(for: otherSide).currentDirectory : nil
                        Task {
                            await appState.gateTransfer(
                                destAccountId: cloudId, destLocalDir: destDir,
                                localSources: items.map(\.url), isMove: true, verb: "Move"
                            ) {
                                let transfer = TransferProgress(operation: "Moving", totalItems: items.count)
                                appState.addTransfer(transfer, panel: otherSide)
                                fm.conflictDirection = outgoingDirection
                                if let cloudId {
                                    let cloudVM = appState.cloudFileManager(for: cloudId, side: otherSide)
                                    cloudVM.conflictDirection = outgoingDirection
                                    transfer.task = Task {
                                        await cloudVM.uploadFiles(from: items.map(\.url), progress: transfer)
                                        // Only what arrived: deleting here is permanent.
                                        let landed = transfer.succeededNames
                                        await fm.deleteItems(items.filter { landed.contains($0.url.lastPathComponent) })
                                        await fm.refresh()
                                    }
                                } else {
                                    let otherFM = appState.fileManager(for: otherSide)
                                    transfer.task = Task {
                                        await fm.performMove(items: items, to: otherFM.currentDirectory, progress: transfer)
                                        await appState.refreshAllPanels()
                                    }
                                }
                            }
                        }
                    },
                    onCalculateFolderSize: { folder in
                        appState.calculateFolderSize(for: folder.url, panel: panelSide)
                    },
                    onShowPackageContents: { app in
                        Task {
                            await fm.navigateTo(app.url)
                            appState.requestActivePanelFocus()
                        }
                    },
                    onAddToFavorites: { folder in
                        appState.addLocalFavorite(url: folder.url, to: panelSide)
                    },
                    onSortChanged: { key, ascending in
                        switch key {
                        case "name": fm.sortOrder = .name
                        case "date": fm.sortOrder = .date
                        case "dateCreated": fm.sortOrder = .dateCreated
                        case "size": fm.sortOrder = .size
                        case "kind": fm.sortOrder = .kind
                        default: break
                        }
                        fm.sortAscending = ascending
                    },
                    onBecameActive: {
                        appState.activePanel = panelSide
                    },
                    onReceivePromises: { targetDir in
                        // Only a cloud panel's drag is handled here. Say so,
                        // so anything else on the pasteboard — an entry
                        // dragged out of an archive — goes to the standard
                        // promise receiver instead of being swallowed.
                        guard !appState.cloudDragSourceItems.isEmpty,
                              let sourceAccountId = appState.cloudDragSourceAccountId else {
                            return false
                        }
                        let drop = PendingCloudDrop(
                            sourceItems: appState.cloudDragSourceItems,
                            sourceAccountId: sourceAccountId,
                            targetDirectory: targetDir
                        )
                        presentOrRunCloudToLocalDrop(drop)
                        Task { await fm.refresh() }
                        return true
                    },
                    onCreateFolder: {
                        newFolderName = L10n.text("New Folder")
                        showNewFolderDialog = true
                    },
                    onRename: { item in
                        renameItem = item
                        renameText = item.name
                        showRenameDialog = true
                    },
                    onOpenInFinder: { items in
                        // Nothing inside an archive has a path Finder knows,
                        // so the archive file itself is what gets revealed.
                        if let archive = fm.archiveSession?.archiveURL, items.isEmpty {
                            NSWorkspace.shared.activateFileViewerSelecting([archive])
                            return
                        }
                        // Local files always have a real Finder path — reveal directly.
                        let urls = items.map(\.url)
                        guard !urls.isEmpty else { return }
                        NSWorkspace.shared.activateFileViewerSelecting(urls)
                    },
                    onOpenInTerminal: { items in
                        // The clicked folder, or the folder on screen — the
                        // same rule the menu command uses.
                        let directory = TerminalLauncher.targetDirectory(
                            selection: items,
                            currentDirectory: fm.currentDirectory
                        )
                        do {
                            try TerminalLauncher.open(directory: directory)
                        } catch {
                            appState.terminalError = error.localizedDescription
                        }
                    },
                    focusToken: appState.focusRequestPanel == panelSide ? appState.focusRequestToken : nil,
                    singlePaneMode: appState.singlePaneMode,
                    archiveMode: fm.isBrowsingArchive,
                    archiveDragPlan: archiveDragPlan,
                    onCompress: { items, format in
                        let transfer = TransferProgress(
                            operation: "Compressing", totalItems: items.count
                        )
                        appState.addTransfer(transfer, panel: panelSide)
                        transfer.task = Task {
                            await fm.compress(items, format: format, progress: transfer)
                        }
                    },
                    onExtractHere: { archive in
                        let transfer = TransferProgress(operation: "Extracting", totalItems: 1)
                        appState.addTransfer(transfer, panel: panelSide)
                        transfer.task = Task {
                            await fm.extractArchive(
                                archive, into: fm.currentDirectory, progress: transfer
                            )
                        }
                    },
                    onExtractToOtherPanel: { items in
                        extractToOtherPanel(items)
                    },
                    onPromisedFilesReceived: { error in
                        if let error { fm.archiveError = error.localizedDescription }
                        Task { await appState.refreshAllPanels() }
                    },
                    onOpenWith: { items, app in
                        Task { await fm.open(items, withApplication: app) }
                    },
                    viewMode: appState.viewMode(for: panelSide),
                    layout: appState.mainWindowLayout,
                    tags: fm.tags,
                    onChangeTags: { items, change in
                        fm.changeTags(of: items, change)
                    }
                )
                .modifier(LocalTagSupport(fm: fm))
                // A list and a gallery are different AppKit views; a new
                // identity builds the other one when the mode changes.
                .id(appState.viewMode(for: panelSide))
                .onChange(of: fm.selectedItemIDs) {
                    fm.updateQuickLookSelection()
                    fm.recalculateSelectionSize()
                }
                .overlay {
                    if fm.filteredItems.isEmpty {
                        ContentUnavailableView(L10n.text("No Files"), systemImage: "folder", description: Text(L10n.text("This folder is empty")))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(.top, 40)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    private var statusFooter: some View {
        let summary = fm.listingSummary
        let fileCount = summary.fileCount
        let folderCount = summary.folderCount
        let totalSize = summary.totalSize
        // Only the count is needed here; `selectedItems` filters the whole
        // listing, and this footer re-renders on every selection change.
        let selectedCount = fm.selectedItemIDs.count

        var selection: String?
        if selectedCount > 0 {
            if fm.isCalculatingSelectionSize {
                selection = L10n.format("Selected: %d items, calculating…", selectedCount)
            } else if let size = fm.selectionSize {
                selection = L10n.format("Selected: %d items, %@", selectedCount, ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
            }
        }
        let capacity = volumeCapacity.map { LocalVolumeFormatter.summary(free: $0.free, total: $0.total) }

        return PanelFooter(
            listing: L10n.format("%d files, %d folders — %@", fileCount, folderCount, ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)),
            selection: selection,
            usage: volumeCapacity.flatMap { $0.total > 0 ? 1 - Double($0.free) / Double($0.total) : nil },
            usageText: capacity,
            usageHelp: capacity ?? ""
        )
        .task(id: fm.currentDirectory) {
            volumeCapacity = SpaceCheck.localVolumeCapacity(at: fm.currentDirectory)
        }
        .onChange(of: fm.items.count) { _, _ in
            // A copy/move/delete into this folder changed free space.
            volumeCapacity = SpaceCheck.localVolumeCapacity(at: fm.currentDirectory)
        }
    }

    private var pathComponents: [(name: String, url: URL)] {
        var components: [(String, URL)] = []
        // Standardize so a stray `/..` collapses to `/` instead of walking an
        // endless `/../..` chain. The fixed-point check is a belt-and-braces
        // guard against any URL whose parent never reduces to root.
        var url = fm.currentDirectory.standardizedFileURL
        while url.path() != "/" {
            let parent = url.deletingLastPathComponent().standardizedFileURL
            if parent.path() == url.path() { break }
            components.insert((url.lastPathComponent, url), at: 0)
            url = parent
        }
        components.insert(("/", URL(filePath: "/")), at: 0)
        return components
    }
}


// MARK: - Trash refused

extension FileListView {
    private func isFolderNotWritable(_ refusal: FileSystemService.TrashRefusal) -> Bool {
        if case .folderNotWritable = refusal { return true }
        return false
    }

    private func trashRefusalTitle(_ refusal: FileSystemService.TrashRefusal) -> String {
        switch refusal {
        case .trashFolderUnwritable: L10n.text("Your Trash folder can't be written to")
        case .iCloudDrive: L10n.text("FileFluss isn't allowed to use the iCloud Drive Trash")
        case .folderNotWritable, .unknown: L10n.text("FileFluss isn't allowed to move this to the Trash")
        }
    }

    private func trashRefusalMessage(_ refusal: FileSystemService.TrashRefusal, items: [FileItem]) -> String {
        let name = items.count == 1 ? "\"\(items[0].name)\"" : L10n.format("%d items", items.count)
        switch refusal {
        case .trashFolderUnwritable(let trashPath, let ownerUID):
            let cause: String
            if ownerUID != getuid() {
                let owner = getpwuid(ownerUID).flatMap { String(validatingCString: $0.pointee.pw_name) } ?? String(ownerUID)
                cause = L10n.format("macOS refused to move %@ to the Trash because the Trash folder (%@) belongs to the user \"%@\" instead of you.", name, trashPath, owner)
            } else {
                cause = L10n.format("macOS refused to move %@ to the Trash because the permissions of the Trash folder (%@) don't allow changes.", name, trashPath)
            }
            return cause + " " + L10n.text("Finder runs into the same problem. To repair it, copy the command, paste it into Terminal and enter your password.")
        case .folderNotWritable(let folderPath):
            return L10n.format("You don't have permission to change the folder %@ is in (%@), so it can't be moved to the Trash or deleted. Its owner can change this in Finder under File → Get Info.", name, folderPath)
        case .iCloudDrive:
            return L10n.format("%@ is stored in iCloud Drive — your Desktop and Documents folders are when they're synced with iCloud — so it goes to the iCloud Drive Trash, and macOS didn't let FileFluss use it. Allow FileFluss to access iCloud Drive in System Settings → Privacy & Security → Files and Folders, or give it Full Disk Access; FileFluss may have to be restarted afterwards. If Finder can't move it to the Trash either, the cause lies outside FileFluss.", name)
        case .unknown:
            return L10n.format("macOS refused to let FileFluss move %@ to the Trash. If FileFluss doesn't have Full Disk Access yet, granting it in System Settings → Privacy & Security may help; FileFluss has to be restarted afterwards. If Finder can't move it to the Trash either, the cause lies outside FileFluss.", name)
        }
    }

    @ViewBuilder
    private func deletePermanentlyBlockedButton(_ fm: FileManagerViewModel) -> some View {
        Button(L10n.text("Delete Permanently"), role: .destructive) {
            let items = fm.itemsBlockedByPermission
            fm.itemsBlockedByPermission = []
            Task {
                await fm.permanentlyDelete(items)
                await appState.refreshAllPanels()
            }
        }
    }
}

/// What a local panel needs around its list for tags, kept out of the
/// panel's own modifier chain, which is as long as the compiler will take.
private struct LocalTagSupport: ViewModifier {
    let fm: FileManagerViewModel

    func body(content: Content) -> some View {
        content
            .alert(
                L10n.text("Tags couldn't be changed"),
                isPresented: Binding(
                    get: { fm.tagError != nil },
                    set: { if !$0 { fm.tagError = nil } }
                ),
                presenting: fm.tagError
            ) { _ in
                Button(L10n.text("OK"), role: .cancel) { fm.tagError = nil }
            } message: { message in
                Text(message)
            }
            // A tag given in Finder is on the file but not yet on screen
            // here. Coming back to FileFluss is when that would be noticed,
            // so that is when the tags are read again — it costs nothing in
            // between.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                fm.reloadTags()
            }
    }
}
