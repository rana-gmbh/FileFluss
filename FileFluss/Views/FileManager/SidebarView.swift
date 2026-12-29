import SwiftUI
import FileFlussCore

/// The groups of sources a list shows. A sidebar shows them all; the Command
/// layout, which has no sidebars, drops them down one at a time.
struct SourceGroups: OptionSet {
    let rawValue: Int
    static let favorites = SourceGroups(rawValue: 1)
    static let drives = SourceGroups(rawValue: 2)
    static let accounts = SourceGroups(rawValue: 4)
    static let vaults = SourceGroups(rawValue: 8)
    static let all: SourceGroups = [.favorites, .drives, .accounts, .vaults]
}

/// A panel's sidebar: its sources, and below them its transfers and
/// calculated folder sizes.
struct SidebarView: View {
    let panelSide: PanelSide
    /// True when the sidebar is narrower than the parent's collapse
    /// threshold (default ~100pt). In that mode rows render their icon
    /// only and the row's name moves to a `.help(...)` tooltip.
    var collapsed: Bool = false
    /// True for the Bridge layout's one sidebar, which serves whichever
    /// panel is active and shows the transfers of both.
    var servesBothPanels = false
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @State private var actions = SourceActions()

    var body: some View {
        VStack(spacing: 0) {
            if servesBothPanels, !appState.singlePaneMode {
                PanelSideSwitch(compact: collapsed)
                    .padding(.horizontal, collapsed ? 5 : 10)
                    .padding(.top, 8)
                    .padding(.bottom, 2)
            }
            SourceList(panelSide: panelSide, actions: actions, collapsed: collapsed)
            SidebarActivity(
                panels: servesBothPanels ? [.left, .right] : [panelSide],
                collapsed: collapsed,
                isCard: servesBothPanels,
                popoverEdge: panelSide == .left || servesBothPanels ? .leading : .trailing
            )
        }
        .background(palette.sidebar.ui, ignoresSafeAreaEdges: [])
        .modifier(SourceDialogs(actions: actions, panelSide: panelSide))
    }
}

/// Left or Right: which panel the Bridge layout's sidebar acts on. The same
/// thing as the active panel, so a click into a panel moves it too.
private struct PanelSideSwitch: View {
    let compact: Bool
    @Environment(AppState.self) private var appState

    var body: some View {
        SegmentedSwitch(
            options: [
                .init(value: PanelSide.left, title: L10n.text("Left"), icon: compact ? Image(systemName: "arrow.left") : nil),
                .init(value: PanelSide.right, title: L10n.text("Right"), icon: compact ? Image(systemName: "arrow.right") : nil),
            ],
            selection: Binding(
                get: { appState.activePanel },
                set: {
                    appState.activePanel = $0
                    // The keyboard has to follow, or arrow keys drive one
                    // panel while F5 and ⌘C act on the other.
                    appState.requestActivePanelFocus()
                }
            ),
            axis: compact ? .vertical : .horizontal,
            fills: true,
            prominent: true
        )
        .help(L10n.text("Choose which panel the sidebar opens folders in"))
    }
}

/// Favourites, drives, cloud accounts and vaults of one panel.
struct SourceList: View {
    let panelSide: PanelSide
    let actions: SourceActions
    var groups: SourceGroups = .all
    var collapsed = false
    /// Set where the list is dropped down from a button: a group is then
    /// always open and has no title, and choosing a source calls this.
    var onChoose: (() -> Void)?

    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @AppStorage("showSidebarAddAccount") private var showSidebarAddAccount = true

    // Section expansion is tracked per panel side so users can have different
    // sections collapsed on left vs right. The chooser between the two
    // `@AppStorage` properties below switches at view-creation time based
    // on `panelSide`, and the bindings forwarded to `Section(isExpanded:)`
    // resolve to the correct underlying key.
    @AppStorage("sidebar.left.section.favorites.expanded") private var favoritesExpandedLeft = true
    @AppStorage("sidebar.left.section.drives.expanded") private var drivesExpandedLeft = true
    @AppStorage("sidebar.left.section.cloud.expanded") private var cloudExpandedLeft = true
    @AppStorage("sidebar.right.section.favorites.expanded") private var favoritesExpandedRight = true
    @AppStorage("sidebar.right.section.drives.expanded") private var drivesExpandedRight = true
    @AppStorage("sidebar.right.section.cloud.expanded") private var cloudExpandedRight = true
    @AppStorage("sidebar.left.section.vaults.expanded") private var vaultsExpandedLeft = true
    @AppStorage("sidebar.right.section.vaults.expanded") private var vaultsExpandedRight = true

    /// Drives the insertion line that follows the cursor when a folder is
    /// being dragged onto Favorites. nil = no drag in flight over the
    /// section; otherwise the position in the favorites array where the
    /// dropped folder would land.
    @State private var favoritesInsertIndex: Int?
    /// The row currently highlighted as a drop-into target (issue #47): the
    /// id of a favourite, an account or a vault.
    @State private var dropHoverID: AnyHashable?
    /// Mirrors the SyncManager's quota cache as a SwiftUI-observable
    /// dictionary so `.help(...)` can show the latest figure without
    /// each sidebar row spawning its own task.
    @State private var quotas: [UUID: CloudStorageQuota] = [:]

    private var isDropDown: Bool { onChoose != nil }

    private func expansion(_ left: Binding<Bool>, _ right: Binding<Bool>) -> Binding<Bool> {
        panelSide == .left ? left : right
    }

    private var selection: Binding<SidebarItem?> {
        Binding(
            get: { appState.sidebarSelection(for: panelSide) },
            set: { newValue in
                // A list also writes its selection back when it first
                // appears, as after a change of layout or on leaving single
                // pane. Taken for a click, that would send the panel to the
                // account's root and make it the active one.
                if newValue == appState.sidebarSelection(for: panelSide), !Self.isClickInList { return }
                appState.choose(newValue, in: panelSide)
                if newValue != nil { onChoose?() }
            }
        )
    }

    /// Whether the event being handled is a click on a row of a list.
    private static var isClickInList: Bool {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
              let frameView = event.window?.contentView?.superview else { return false }
        var view = frameView.hitTest(event.locationInWindow)
        while let current = view {
            if current is NSTableView { return true }
            view = current.superview
        }
        return false
    }

    private func cloudAccountTooltip(for account: CloudAccount) -> String {
        guard let quota = quotas[account.id] else { return account.displayName }
        return CloudQuotaFormatter.summary(quota, accountDisplayName: account.displayName)
    }

    /// Mirrors the cloud-account tooltip for local drives: shows free / total
    /// space when the drive is mounted, falling back to just the name.
    /// Reads only `DriveCapacityCache`: this runs on every body evaluation,
    /// and asking the volume itself is a server round trip per network drive.
    private func driveTooltip(for drive: Drive) -> String {
        guard appState.driveMonitor.mountURL(for: drive.id) != nil,
              let cap = DriveCapacityCache.shared.capacity(for: drive.id) else {
            return drive.displayName
        }
        return L10n.format("%@: %@", drive.displayName, LocalVolumeFormatter.summary(free: cap.free, total: cap.total))
    }

    /// Transfers that have finished, in either panel. When it goes up the
    /// drives' free space has likely changed, so the cached capacities are
    /// read again.
    private var finishedTransferCount: Int {
        appState.leftTransfers.lazy.filter(\.isComplete).count
            + appState.rightTransfers.lazy.filter(\.isComplete).count
    }

    var body: some View {
        List(selection: selection) {
            if groups.contains(.favorites) { favoritesSection }
            if groups.contains(.drives), !appState.driveMonitor.drives.isEmpty { drivesSection }
            if groups.contains(.accounts) { accountsSection }
            if groups.contains(.vaults), !knownVaults.isEmpty { vaultsSection }
        }
        .listStyle(.sidebar)
        // Two sidebars in a plain HStack: AppKit takes only the leading one
        // for "the" window sidebar and gives it another material than the
        // trailing one. Without the List's own background both stand on the
        // layout's colour.
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, Self.rowHeight)
        .task(id: appState.syncManager.accounts.map(\.id)) {
            guard groups.contains(.accounts) else { return }
            // Each call hits the SyncManager's cache (TTL 120s), so revisits
            // are free.
            for account in appState.syncManager.accounts {
                if let quota = await appState.syncManager.storageQuota(for: account.id) {
                    quotas[account.id] = quota
                }
            }
        }
        .onChange(of: finishedTransferCount) { old, new in
            if new > old { DriveCapacityCache.shared.refreshAll() }
        }
    }

    static let rowHeight: CGFloat = 26

    /// How tall the list is when dropped down: all of it, up to a limit
    /// above which it scrolls. The list puts 3 points above and below each
    /// row, and a margin around them all.
    static func dropDownHeight(rows: Int) -> CGFloat {
        min(460, CGFloat(max(rows, 1)) * (rowHeight + 6) + 20)
    }

    /// A group that folds under its title. Dropped down from a button, which
    /// says what it is, it has neither.
    @ViewBuilder
    private func group<Content: View, Header: View>(
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content,
        @ViewBuilder header: () -> Header
    ) -> some View {
        if isDropDown {
            content()
        } else {
            Section(isExpanded: isExpanded, content: content, header: header)
        }
    }

    // MARK: - Rows

    private func isSelected(_ item: SidebarItem?) -> Bool {
        guard let item else { return false }
        return appState.sidebarSelection(for: panelSide) == item
    }

    /// What every row shares: its height, its selection and drop highlight,
    /// and what a click and a drag resting on it do.
    private func row<Icon: View, Title: View>(
        item: SidebarItem,
        id: AnyHashable,
        help: String,
        dropPosition: SidebarDropTarget.Position?,
        destination: TransferDestination? = nil,
        destinationName: String = "",
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder title: () -> Title
    ) -> some View {
        let selected = isSelected(item)
        let isActivePanel = appState.activePanel == panelSide
        return HStack(spacing: 9) {
            icon()
                .font(.system(size: 13))
                .foregroundStyle(palette.muted.ui)
                .frame(width: 18)
            if !collapsed {
                title()
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(palette.ink.ui)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: collapsed ? .center : .leading)
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
        // The drop target sits on top so AppKit routes the drag to it before
        // SwiftUI's URL-tag selection plumbing can intercept (defaults like
        // Home/Desktop are tagged with their own URLs and otherwise reject
        // the drop).
        .overlay {
            if let dropPosition {
                SidebarDropTarget(
                    panelSide: panelSide,
                    appState: appState,
                    position: dropPosition,
                    setHoverInsertIndex: { index in
                        if dropPosition != .fixedRow { favoritesInsertIndex = index }
                    },
                    transferDestination: destination,
                    transferDestinationName: destinationName,
                    setTransferHovered: { hovering in
                        if hovering { dropHoverID = id } else if dropHoverID == id { dropHoverID = nil }
                    },
                    springLoadAction: { springLoad(item) }
                )
            }
        }
        .help(help)
        .tag(item)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: collapsed ? 0 : 4, bottom: 0, trailing: collapsed ? 0 : 4))
        .listRowBackground(
            SourceRowBackground(
                fill: selected ? (isActivePanel ? palette.sidebarSelection : palette.sidebarInactiveSelection) : nil,
                // Distinct from the insertion line: a filled surround means
                // "into this folder", the line means "reorder to here".
                dropAccent: dropHoverID == id ? palette.accent : nil
            )
        )
    }

    /// Opens a sidebar row in this panel while a drag is still in flight, so
    /// the user can carry on into one of its folders (issue #47). Routed
    /// through the same selection binding a click uses, so the panel lands
    /// exactly where clicking would have put it.
    private func springLoad(_ item: SidebarItem) {
        guard selection.wrappedValue != item else { return }
        selection.wrappedValue = item
    }

    /// A group's title, or nothing where there is no room or need for it.
    @ViewBuilder
    private func header(_ key: String) -> some View {
        if !collapsed {
            Text(L10n.text(key))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.muted.ui)
        }
    }

    // MARK: - Favorites

    private var favoritesSection: some View {
        group(isExpanded: expansion($favoritesExpandedLeft, $favoritesExpandedRight)) {
            let favs = appState.favorites(for: panelSide)
            if isDropDown, favs.isEmpty {
                // No header here to drop the first one on.
                Color.clear
                    .frame(height: Self.rowHeight)
                    .overlay { firstFavoriteTarget }
                    .listRowSeparator(.hidden)
            }
            ForEach(Array(favs.enumerated()), id: \.element.id) { idx, fav in
                if let item = sidebarItem(for: fav) {
                    row(
                        item: item, id: fav.id, help: fav.displayName,
                        dropPosition: .row(index: idx),
                        destination: transferDestination(for: fav),
                        destinationName: fav.displayName
                    ) {
                        FavoriteIconView(icon: fav.icon)
                    } title: {
                        Text(fav.displayName)
                    }
                    .contextMenu {
                        FavoriteContextMenu(favorite: fav, panelSide: panelSide, actions: actions)
                    }
                    // Rows touch, so the line between two of them sits on
                    // their common edge.
                    .overlay(alignment: .top) {
                        if favoritesInsertIndex == idx {
                            FavoritesInsertionLine().offset(y: -4)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if idx == favs.count - 1, favoritesInsertIndex == favs.count {
                            FavoritesInsertionLine().offset(y: 4)
                        }
                    }
                }
            }
            .onMove { indices, destination in
                appState.moveFavorites(in: panelSide, fromOffsets: indices, toOffset: destination)
            }
        } header: {
            Group {
                if collapsed {
                    // Still anchors the drop target, so dragging onto the
                    // section's top edge keeps working.
                    Color.clear.frame(height: 1)
                } else {
                    header("Favorites")
                }
            }
            .overlay { firstFavoriteTarget }
        }
    }

    /// A folder dropped here becomes the first favourite.
    private var firstFavoriteTarget: some View {
        SidebarDropTarget(
            panelSide: panelSide,
            appState: appState,
            position: .header,
            setHoverInsertIndex: { favoritesInsertIndex = $0 }
        )
    }

    /// The sidebar selection this favourite stands for — what a click on it
    /// would select, and what a drag resting on it opens.
    private func sidebarItem(for fav: SidebarFavorite) -> SidebarItem? {
        switch fav.kind {
        case .localPath:
            guard let url = fav.url else { return nil }
            return .location(url)
        case .cloudFolder:
            guard let accountId = fav.accountId, let path = fav.cloudPath else { return nil }
            return .cloudFolder(accountId: accountId, path: path)
        }
    }

    // MARK: - Drives

    private var drivesSection: some View {
        group(isExpanded: expansion($drivesExpandedLeft, $drivesExpandedRight)) {
            ForEach(appState.driveMonitor.drives) { drive in
                let isOnline = appState.driveMonitor.isOnline(drive)
                row(
                    item: .drive(driveId: drive.id), id: drive.id,
                    help: driveTooltip(for: drive), dropPosition: nil
                ) {
                    Image(systemName: drive.kind.sfSymbol).opacity(isOnline ? 1 : 0.6)
                } title: {
                    HStack(spacing: 6) {
                        Text(drive.displayName)
                            .foregroundStyle(isOnline ? palette.ink.ui : palette.muted.ui)
                        Spacer(minLength: 0)
                        if let job = appState.indexingService.activeJob(sourceId: drive.id) {
                            indexingProgress(processed: job.filesProcessed)
                        } else if !isOnline {
                            statusText("Offline")
                        }
                    }
                }
                .contextMenu { DriveContextMenu(drive: drive) }
            }
        } header: {
            header("Drives")
        }
    }

    // MARK: - Cloud accounts

    private var accountsSection: some View {
        group(isExpanded: expansion($cloudExpandedLeft, $cloudExpandedRight)) {
            ForEach(appState.syncManager.accounts) { account in
                // Dropping on an account uploads into its root; resting on
                // it opens the account in this panel so the drag can go on
                // into a folder (issue #47).
                row(
                    item: .cloudAccount(account), id: account.id,
                    help: cloudAccountTooltip(for: account),
                    dropPosition: .fixedRow,
                    destination: account.rootDestination(panel: panelSide),
                    destinationName: account.displayName
                ) {
                    CloudProviderIcon(providerType: account.providerType, size: 17)
                        .opacity(account.isConnected && !account.isOfflineMode ? 1 : 0.55)
                        .overlay(alignment: .topTrailing) {
                            if collapsed, needsAttention(account) { AttentionDot().offset(x: 3, y: -2) }
                        }
                } title: {
                    HStack(spacing: 6) {
                        AccountNameText(account: account)
                        Spacer(minLength: 0)
                        accountStatus(account)
                    }
                }
                .contextMenu { AccountContextMenu(account: account, actions: actions) }
            }
            .onMove { indices, destination in
                appState.syncManager.accounts.move(fromOffsets: indices, toOffset: destination)
                appState.syncManager.saveAccounts()
            }

            if showSidebarAddAccount || isDropDown { addAccountRow }
        } header: {
            header("Cloud Accounts")
        }
    }

    private var addAccountRow: some View {
        Button {
            onChoose?()
            appState.syncManager.isAddingAccount = true
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "plus")
                    .font(.system(size: 13))
                    .frame(width: 18)
                if !collapsed {
                    LText("Add Account…").font(.system(size: 13)).lineLimit(1)
                }
            }
            .foregroundStyle(palette.muted.ui)
            .frame(maxWidth: .infinity, alignment: collapsed ? .center : .leading)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text("Add Cloud Account…"))
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: collapsed ? 0 : 4, bottom: 0, trailing: collapsed ? 0 : 4))
        .listRowBackground(SourceRowBackground(fill: nil, dropAccent: nil))
    }

    private func needsAttention(_ account: CloudAccount) -> Bool {
        !account.isOfflineMode && !appState.syncManager.isSignedIn(account)
    }

    /// Nothing for an account that works. Only what needs a look is said.
    @ViewBuilder
    private func accountStatus(_ account: CloudAccount) -> some View {
        if let job = appState.indexingService.activeJob(sourceId: account.id.uuidString) {
            indexingProgress(processed: job.filesProcessed)
        } else if account.isOfflineMode {
            // The user's own choice, not a lost connection.
            statusText("Offline")
        } else if needsAttention(account) {
            SignInBadge(account: account)
        }
    }

    // MARK: - Cryptomator vaults

    /// The vaults opened before, on accounts that still exist.
    private var knownVaults: [CryptomatorVaultSessions.KnownVault] {
        appState.cryptomatorVaults.listed.filter { appState.syncManager.accountFor(id: $0.accountId) != nil }
    }

    private var vaultsSection: some View {
        group(isExpanded: expansion($vaultsExpandedLeft, $vaultsExpandedRight)) {
            ForEach(knownVaults) { vault in
                let isUnlocked = appState.cryptomatorVaults.isUnlocked(vault)
                let account = appState.syncManager.accountFor(id: vault.accountId)
                // Only an unlocked vault takes a drop: into a locked one the
                // files would land unencrypted among its ciphertext.
                row(
                    item: .cloudFolder(accountId: vault.accountId, path: vault.path), id: vault.id,
                    help: L10n.format("Cryptomator vault in %@: %@", account?.displayName ?? "", vault.path),
                    dropPosition: .fixedRow,
                    destination: isUnlocked && account?.isConnected == true
                        ? .cloud(accountId: vault.accountId, path: vault.path, panel: panelSide)
                        : nil,
                    destinationName: vault.name
                ) {
                    Image(systemName: isUnlocked ? "lock.open" : "lock")
                        .foregroundStyle(isUnlocked ? palette.good.ui : palette.muted.ui)
                } title: {
                    Text(vault.name)
                }
                .contextMenu { VaultContextMenu(vault: vault) }
            }
        } header: {
            header("Vaults")
        }
    }

    // MARK: - Drop destinations

    /// Where a drop on this favourite should go. Nil when the favourite
    /// can't be written to — a cloud folder whose account is gone.
    private func transferDestination(for fav: SidebarFavorite) -> TransferDestination? {
        switch fav.kind {
        case .localPath:
            guard let url = fav.url else { return nil }
            return .local(directory: url, panel: panelSide)
        case .cloudFolder:
            guard let accountId = fav.accountId,
                  let path = fav.cloudPath,
                  let account = appState.syncManager.accountFor(id: accountId),
                  account.isConnected else { return nil }
            return .cloud(accountId: accountId, path: path, panel: panelSide)
        }
    }

    // MARK: - Status

    private func statusText(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(.system(size: 11))
            .foregroundStyle(palette.muted.ui)
    }

    /// Spinner + count shown next to a drive or cloud account while a
    /// background indexing job is running.
    private func indexingProgress(processed: Int) -> some View {
        HStack(spacing: 4) {
            ProgressView().controlSize(.mini)
            Text(verbatim: "\(processed)")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(palette.muted.ui)
        }
    }
}

// MARK: - Pieces shared with the Command layout's account tiles

extension CloudAccount {
    /// Where a drop onto the account should go: its root. Nil when it can't
    /// be written to — not connected, or forced offline.
    func rootDestination(panel: PanelSide) -> TransferDestination? {
        guard isConnected, !isOfflineMode else { return nil }
        return .cloud(accountId: id, path: rootPath.isEmpty ? "/" : rootPath, panel: panel)
    }
}

/// An account's name, with what the user added to the service's own name set
/// back: "kDrive Office".
struct AccountNameText: View {
    let account: CloudAccount
    @Environment(\.palette) private var palette

    var body: some View {
        let name = account.displayName
        let service = account.providerType.displayName
        let isDimmed = account.isOfflineMode || !account.isConnected
        if name.hasPrefix(service + " ") {
            let added = Text(name.dropFirst(service.count))
                .fontWeight(.regular)
                .foregroundStyle(palette.muted.ui)
            Text("\(Text(service).foregroundStyle(isDimmed ? palette.muted.ui : palette.ink.ui))\(added)")
        } else {
            Text(name).foregroundStyle(isDimmed ? palette.muted.ui : palette.ink.ui)
        }
    }
}

/// "Sign in" beside an account whose sign-in stopped working. Only a label
/// where FileFluss can't ask for the sign-in itself.
struct SignInBadge: View {
    let account: CloudAccount
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    var body: some View {
        switch appState.syncManager.reconnectMethod(for: account.providerType) {
        case .browser, .credentials:
            Button {
                appState.reconnect(accountId: account.id)
            } label: {
                LText("Sign in")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.warning.ui)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(L10n.text("Sign In Again"))
        case .systemSettings, .addAgain:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.warning.ui)
                .help(L10n.text("Not connected"))
        }
    }
}

/// Marks an icon whose account needs a look, where there is no room for the
/// words.
struct AttentionDot: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Circle()
            .fill(palette.warning.ui)
            .frame(width: 6, height: 6)
            .accessibilityLabel(L10n.text("Not connected"))
    }
}

/// A sidebar row's background: the selection, and the frame of a row that
/// would take a drop.
///
/// It also turns off the selection the table itself draws. SwiftUI offers no
/// way to colour it, and the system's solid accent bar would hide this one.
private struct SourceRowBackground: NSViewRepresentable {
    let fill: NSColor?
    let dropAccent: NSColor?

    func makeNSView(context: Context) -> RowView { RowView() }

    func updateNSView(_ view: RowView, context: Context) {
        view.fill = fill
        view.dropAccent = dropAccent
        view.hideTableSelection()
    }

    final class RowView: NSView {
        var fill: NSColor? { didSet { if fill != oldValue { needsDisplay = true } } }
        var dropAccent: NSColor? { didSet { if dropAccent != oldValue { needsDisplay = true } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hideTableSelection()
        }

        func hideTableSelection() {
            var ancestor = superview
            while let view = ancestor, !(view is NSTableView) { ancestor = view.superview }
            guard let table = ancestor as? NSTableView, table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 6, yRadius: 6)
            if let fill {
                fill.setFill()
                path.fill()
            }
            if let dropAccent {
                dropAccent.withAlphaComponent(0.2).setFill()
                path.fill()
                path.lineWidth = 1.5
                dropAccent.setStroke()
                path.stroke()
            }
        }
    }
}
