import AppKit
import SwiftUI
import FileFlussCore

/// The sources above a panel of the Command layout: favourites, drives and
/// vaults drop down, the cloud accounts stand side by side.
struct SourceStrip: View {
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @State private var actions = SourceActions()
    /// The group that is dropped down.
    @State private var openGroup: DropDown?
    @State private var hoveredAccountID: UUID?
    @State private var quotas: [UUID: CloudStorageQuota] = [:]

    private enum DropDown: Hashable {
        case favorites, drives, accounts, vaults
    }

    private static let tileWidth: CGFloat = 31

    var body: some View {
        GeometryReader { geometry in
            // Below this the titles of the drop-downs make way for the
            // accounts.
            let compact = geometry.size.width < 520
            HStack(spacing: 2) {
                dropDown(.favorites, title: "Favorites", systemImage: "star", compact: compact)
                if !appState.driveMonitor.drives.isEmpty {
                    dropDown(.drives, title: "Drives", systemImage: "externaldrive", compact: compact)
                }
                separator
                GeometryReader { tiles in
                    accountTiles(width: tiles.size.width)
                }
                if !vaults.isEmpty {
                    separator
                    dropDown(.vaults, title: "Vaults", systemImage: "lock", compact: compact)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: geometry.size.height)
        }
        .frame(height: 40)
        .background(palette.toolbar.ui, ignoresSafeAreaEdges: [])
        .modifier(SourceDialogs(actions: actions, panelSide: panelSide))
        .task(id: appState.syncManager.accounts.map(\.id)) {
            for account in appState.syncManager.accounts {
                if let quota = await appState.syncManager.storageQuota(for: account.id) {
                    quotas[account.id] = quota
                }
            }
        }
    }

    private var vaults: [CryptomatorVaultSessions.KnownVault] {
        appState.cryptomatorVaults.listed.filter { appState.syncManager.accountFor(id: $0.accountId) != nil }
    }

    private var separator: some View {
        LayoutDivider(axis: .vertical)
            .frame(height: 18)
            .padding(.horizontal, 5)
    }

    // MARK: - Drop-downs

    private func dropDown(_ group: DropDown, title: String, systemImage: String, compact: Bool) -> some View {
        Button {
            openGroup = openGroup == group ? nil : group
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.system(size: 12))
                if !compact {
                    Text(L10n.text(title)).font(.system(size: 13)).fixedSize()
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).opacity(0.7)
            }
            .foregroundStyle(palette.ink.ui)
            .padding(.horizontal, 7)
            .frame(height: 28)
            .background { tileBackground(isSelected: isCurrent(group), isHovered: false, takesDrop: false) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text(title))
        // A drag resting here opens the list, so files can be dropped on one
        // of its rows.
        .overlay { springTarget { openGroup = group } }
        .popover(isPresented: isOpen(group), arrowEdge: .bottom) {
            list(group)
        }
    }

    private func isOpen(_ group: DropDown) -> Binding<Bool> {
        Binding(
            get: { openGroup == group },
            set: { if !$0, openGroup == group { openGroup = nil } }
        )
    }

    private func list(_ group: DropDown) -> some View {
        let groups: SourceGroups
        let rows: Int
        switch group {
        case .favorites: (groups, rows) = (.favorites, appState.favorites(for: panelSide).count)
        case .drives: (groups, rows) = (.drives, appState.driveMonitor.drives.count)
        case .accounts: (groups, rows) = (.accounts, appState.syncManager.accounts.count + 1)
        case .vaults: (groups, rows) = (.vaults, vaults.count)
        }
        return SourceList(panelSide: panelSide, actions: actions, groups: groups) { openGroup = nil }
            .frame(width: 240, height: SourceList.dropDownHeight(rows: rows))
            .popoverBackground(palette)
    }

    /// Whether the panel shows something chosen from this list.
    private func isCurrent(_ group: DropDown) -> Bool {
        switch (group, appState.sidebarSelection(for: panelSide)) {
        case (.favorites, .location(let url)):
            return appState.favorites(for: panelSide).contains { $0.kind == .localPath && $0.url == url }
        case (.drives, .drive):
            return true
        default:
            return false
        }
    }

    // MARK: - Accounts

    private func accountTiles(width: CGFloat) -> some View {
        let accounts = appState.syncManager.accounts
        let selectedId = appState.cloudAccountId(for: panelSide)
        let selected = accounts.first { $0.id == selectedId }
        let shown = AccountTileFit.shown(
            accounts.map(\.id),
            selected: selectedId,
            selectedNameWidth: selected.map { nameWidth($0) } ?? 0,
            tileWidth: Self.tileWidth,
            available: width
        )
        return HStack(spacing: 0) {
            ForEach(accounts.filter { shown.contains($0.id) }) { account in
                tile(account, isSelected: account.id == selectedId)
            }
            if shown.count < accounts.count {
                Button {
                    openGroup = openGroup == .accounts ? nil : .accounts
                } label: {
                    Label(L10n.text("All cloud accounts"), systemImage: "ellipsis")
                }
                .buttonStyle(LayoutIconButtonStyle(size: CGSize(width: Self.tileWidth, height: 28)))
                .help(L10n.text("All cloud accounts"))
                .overlay { springTarget { openGroup = .accounts } }
                .popover(isPresented: isOpen(.accounts), arrowEdge: .bottom) { list(.accounts) }
            }
            Button {
                appState.syncManager.isAddingAccount = true
            } label: {
                Label(L10n.text("Add Cloud Account…"), systemImage: "plus")
            }
            .buttonStyle(LayoutIconButtonStyle(size: CGSize(width: Self.tileWidth, height: 28)))
            .help(L10n.text("Add Cloud Account…"))
            Spacer(minLength: 0)
        }
        .frame(height: 40)
    }

    private func nameWidth(_ account: CloudAccount) -> CGFloat {
        let size = (account.displayName as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        return min(140, ceil(size.width)) + 14
    }

    private func tile(_ account: CloudAccount, isSelected: Bool) -> some View {
        let needsAttention = !account.isOfflineMode && !appState.syncManager.isSignedIn(account)
        return Button {
            appState.choose(.cloudAccount(account), in: panelSide)
        } label: {
            HStack(spacing: 7) {
                CloudProviderIcon(providerType: account.providerType, size: 18)
                    .opacity(account.isConnected && !account.isOfflineMode ? 1 : 0.55)
                    .overlay(alignment: .topTrailing) {
                        if needsAttention { AttentionDot().offset(x: 4, y: -3) }
                    }
                if isSelected {
                    AccountNameText(account: account)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .frame(maxWidth: 140, alignment: .leading)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 6.5)
            .frame(height: 28)
            .background {
                tileBackground(isSelected: isSelected, isHovered: false, takesDrop: hoveredAccountID == account.id)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip(account, needsAttention: needsAttention))
        .accessibilityLabel(account.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay {
            SidebarDropTarget(
                panelSide: panelSide,
                appState: appState,
                position: .fixedRow,
                setHoverInsertIndex: { _ in },
                transferDestination: account.rootDestination(panel: panelSide),
                transferDestinationName: account.displayName,
                setTransferHovered: { hovering in
                    if hovering { hoveredAccountID = account.id }
                    else if hoveredAccountID == account.id { hoveredAccountID = nil }
                },
                springLoadAction: {
                    if !isSelected { appState.choose(.cloudAccount(account), in: panelSide) }
                }
            )
        }
        .contextMenu {
            AccountContextMenu(account: account, actions: actions)
            Divider()
            // Tiles can't be dragged into another order; the sidebar's rows
            // can.
            moveButton("Move Left", account: account, by: -1)
            moveButton("Move Right", account: account, by: 1)
        }
    }

    private func moveButton(_ key: String, account: CloudAccount, by offset: Int) -> some View {
        let accounts = appState.syncManager.accounts
        let index = accounts.firstIndex { $0.id == account.id }
        let target = index.map { $0 + offset }
        return Button(L10n.text(key)) {
            guard let index, let target else { return }
            appState.syncManager.accounts.swapAt(index, target)
            appState.syncManager.saveAccounts()
        }
        .disabled(target.map { !accounts.indices.contains($0) } ?? true)
    }

    private func tooltip(_ account: CloudAccount, needsAttention: Bool) -> String {
        let name = quotas[account.id].map { CloudQuotaFormatter.summary($0, accountDisplayName: account.displayName) }
            ?? account.displayName
        if account.isOfflineMode { return "\(name) — \(L10n.text("Offline"))" }
        return needsAttention ? "\(name) — \(L10n.text("Not connected"))" : name
    }

    // MARK: - Pieces

    @ViewBuilder
    private func tileBackground(isSelected: Bool, isHovered: Bool, takesDrop: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        if takesDrop {
            shape.fill(palette.accent.ui.opacity(0.2))
                .overlay { shape.strokeBorder(palette.accent.ui, lineWidth: 1.5) }
        } else if isSelected {
            shape.fill(
                appState.activePanel == panelSide
                    ? palette.sidebarSelection.ui
                    : palette.sidebarInactiveSelection.ui
            )
        }
    }

    private func springTarget(_ open: @escaping @MainActor () -> Void) -> some View {
        SidebarDropTarget(
            panelSide: panelSide,
            appState: appState,
            position: .opener,
            setHoverInsertIndex: { _ in },
            springLoadAction: open
        )
    }
}

/// Which account tiles fit into the strip.
enum AccountTileFit {
    /// The first accounts there is room for beside the "add" button, and in
    /// any case the selected one. If not all fit, the button for the rest
    /// needs a tile's room too.
    static func shown(
        _ ids: [UUID],
        selected: UUID?,
        selectedNameWidth: CGFloat,
        tileWidth: CGFloat,
        available: CGFloat
    ) -> Set<UUID> {
        let selected = selected.flatMap { ids.contains($0) ? $0 : nil }
        let room = available - (selected == nil ? 0 : selectedNameWidth) - tileWidth
        if CGFloat(ids.count) * tileWidth <= room { return Set(ids) }
        let count = max(0, Int((room - tileWidth) / tileWidth))
        var shown = Array(ids.prefix(count))
        if let selected, !shown.contains(selected) {
            if !shown.isEmpty { shown.removeLast() }
            shown.append(selected)
        }
        return Set(shown)
    }
}
