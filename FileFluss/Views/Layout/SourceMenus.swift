import AppKit
import SwiftUI
import FileFlussCore

/// What the context menus of favourites, drives, accounts and vaults start:
/// renaming, removing, mounting. Kept apart from the views, because the same
/// menus hang on the sidebar rows and on the account tiles of the Command
/// layout. `SourceDialogs` shows what is asked here.
@Observable @MainActor
final class SourceActions {
    var renamingFavorite: SidebarFavorite?
    var renamingAccountId: UUID?
    /// Text of the rename prompt that is open.
    var renameText = ""
    var pendingRemoveAccount: CloudAccount?
    /// Set while a per-account Mount/Unmount call is in flight so the
    /// context menu can show "Mounting…" / "Unmounting…" instead of the
    /// usual labels.
    private(set) var mountingAccountIds: Set<UUID> = []
    /// Surfaces mount failures triggered from a context menu — the menu
    /// disappears the moment it is clicked, so an alert is needed.
    var mountErrorMessage: String?

    func rename(_ favorite: SidebarFavorite) {
        renameText = favorite.displayName
        renamingFavorite = favorite
    }

    func rename(_ account: CloudAccount) {
        renameText = account.displayName
        renamingAccountId = account.id
    }

    func mount(_ account: CloudAccount, in appState: AppState) async {
        mountingAccountIds.insert(account.id)
        defer { mountingAccountIds.remove(account.id) }
        guard let provider = await appState.syncManager.providerFor(accountId: account.id) else {
            mountErrorMessage = L10n.format("“%@” isn't connected — sign in first.", account.displayName)
            return
        }
        do {
            _ = try await appState.mountService.mount(
                provider: provider,
                accountId: account.id,
                displayName: account.displayName
            )
        } catch {
            mountErrorMessage = L10n.format("Could not mount “%@”: %@", account.displayName, error.localizedDescription)
        }
    }

    func unmount(_ mount: LoopbackMountService.ActiveMount, accountId: UUID, in appState: AppState) async {
        mountingAccountIds.insert(accountId)
        defer { mountingAccountIds.remove(accountId) }
        _ = await appState.mountService.unmount(mount)
    }
}

// MARK: - Favorites

struct FavoriteContextMenu: View {
    let favorite: SidebarFavorite
    let panelSide: PanelSide
    let actions: SourceActions
    @Environment(AppState.self) private var appState

    var body: some View {
        Button(L10n.text("Rename")) { actions.rename(favorite) }
        changeIconMenu(for: favorite)
        Divider()
        Button(L10n.text("Remove from Favorites"), role: .destructive) {
            appState.removeFavorite(id: favorite.id, from: panelSide)
        }
    }

    /// "Change Icon" submenu shown in the favorite's context menu. Lists
    /// the matching cloud provider's logo (when this is a cloud favorite)
    /// and a curated set of SF Symbols.
    @ViewBuilder
    private func changeIconMenu(for fav: SidebarFavorite) -> some View {
        Menu {
            if fav.kind == .cloudFolder,
               let providerType = fav.providerType,
               let asset = providerType.logoAssetName,
               let menuImage = Self.menuSizedImage(named: asset) {
                Button {
                    appState.setFavoriteIcon(id: fav.id, to: .favoriteAssetIcon(asset), in: panelSide)
                } label: {
                    Label {
                        Text(L10n.format("%@ Logo", providerType.displayName))
                    } icon: {
                        // AppKit menus ignore SwiftUI .frame() on Image,
                        // so we hand them an NSImage whose intrinsic size
                        // is already 16×16.
                        Image(nsImage: menuImage)
                    }
                }
                Divider()
            }
            ForEach(FavoriteIconLibrary.allSymbols, id: \.self) { item in
                Button {
                    appState.setFavoriteIcon(id: fav.id, to: item.symbol, in: panelSide)
                } label: {
                    Label(L10n.text(item.name), systemImage: item.symbol)
                }
            }
        } label: {
            LText("Change Icon")
        }
    }

    /// Loads an asset-catalog image and returns a 16×16 NSImage copy.
    /// The original image data is preserved; only the layout size hint
    /// changes, which is what NSMenuItem honours.
    private static func menuSizedImage(named asset: String) -> NSImage? {
        guard let original = NSImage(named: asset) else { return nil }
        // Copy so we don't mutate the cached app-wide instance.
        let copy = original.copy() as? NSImage ?? original
        copy.size = NSSize(width: 16, height: 16)
        return copy
    }
}

// MARK: - Drives

struct DriveContextMenu: View {
    let drive: Drive
    @Environment(AppState.self) private var appState

    var body: some View {
        let isOnline = appState.driveMonitor.isOnline(drive)
        let activeJob = appState.indexingService.activeJob(sourceId: drive.id)
        // Show the indexed-at info as a disabled label so users can decide
        // whether a re-index is needed before triggering one.
        if let last = drive.lastIndexed {
            Text(L10n.format("Indexed %@", IndexedSummary.text(date: last, files: drive.totalFiles)))
            Divider()
        } else {
            LText("Not indexed yet")
            Divider()
        }
        if isOnline, let mount = appState.driveMonitor.mountURL(for: drive.id) {
            if activeJob == nil {
                Button(L10n.text(drive.lastIndexed == nil ? "Index for Offline Search…" : "Re-index for Offline Search…")) {
                    appState.indexingService.indexDrive(drive, mountURL: mount)
                }
            } else {
                Button(L10n.text("Cancel Indexing")) {
                    appState.indexingService.cancel(sourceId: drive.id)
                }
            }
            Divider()
        }
        if drive.lastIndexed != nil {
            Button(L10n.text("Remove Offline Index"), role: .destructive) {
                Task {
                    await SearchIndex.shared.dropSource(sourceId: drive.id)
                    var d = drive
                    d.lastIndexed = nil
                    d.totalFiles = 0
                    d.totalBytes = 0
                    if isOnline {
                        appState.driveMonitor.upsert(d)
                    } else {
                        appState.driveMonitor.forget(driveId: drive.id)
                    }
                }
            }
        } else if !isOnline {
            Button(L10n.text("Forget Drive"), role: .destructive) {
                appState.driveMonitor.forget(driveId: drive.id)
            }
        }
    }
}

// MARK: - Cloud accounts

struct AccountContextMenu: View {
    let account: CloudAccount
    let actions: SourceActions
    @Environment(AppState.self) private var appState
    @AppStorage("allowSidebarRemoveAccount") private var allowRemoveAccount = false

    var body: some View {
        if appState.syncManager.accountsNeedingSignIn.contains(account.id) {
            switch appState.syncManager.reconnectMethod(for: account.providerType) {
            case .browser:
                Button(L10n.text("Sign In Again")) {
                    appState.reconnect(accountId: account.id)
                }
                Divider()
            case .credentials:
                Button(L10n.text("Reconnect…")) {
                    appState.reconnect(accountId: account.id)
                }
                Divider()
            case .systemSettings, .addAgain:
                EmptyView()
            }
        }
        Button(L10n.text("Rename...")) { actions.rename(account) }
        Divider()
        mountMenu
        Divider()
        offlineModeMenu
        Divider()
        cloudIndexMenu
        if allowRemoveAccount {
            Divider()
            Button(L10n.text("Remove from FileFluss…"), role: .destructive) {
                actions.pendingRemoveAccount = account
            }
        }
    }

    /// Right-click → Mount in Finder / Unmount + Reveal. Mirrors the
    /// Settings → Cloud Accounts row but reachable directly from the
    /// sidebar. The actual mount call lives on `LoopbackMountService`
    /// and runs in the background; failures pop a sidebar-level alert
    /// since the context menu has already closed by then.
    @ViewBuilder
    private var mountMenu: some View {
        let activeMount = appState.mountService.mount(for: account.id)
        let isBusy = actions.mountingAccountIds.contains(account.id)
        if let mount = activeMount {
            Button(L10n.text("Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([mount.mountPoint])
            }
            Button(L10n.text(isBusy ? "Unmounting…" : "Unmount from Finder")) {
                let target = mount
                Task { await actions.unmount(target, accountId: account.id, in: appState) }
            }
            .disabled(isBusy)
        } else {
            Button(L10n.text(isBusy ? "Mounting…" : "Mount in Finder")) {
                Task { await actions.mount(account, in: appState) }
            }
            .disabled(isBusy)
            .help(L10n.text("Open this account as a drive in Finder"))
        }
    }

    /// Right-click → Go Offline / Go Online toggle. Going offline routes
    /// the panel to `OfflineSourceView`, which reads the cached file/folder
    /// listing from `cloud_files`. The option is only meaningful when the
    /// account has actually been indexed end-to-end (presence in
    /// `cloudIndexInfo`); offering it on a never-indexed account would land
    /// the user on an empty offline view with no obvious fix.
    @ViewBuilder
    private var offlineModeMenu: some View {
        let hasFullIndex = appState.cloudIndexInfo[account.id] != nil
        if account.isOfflineMode {
            Button(L10n.text("Go Online")) {
                appState.syncManager.setOfflineMode(false, accountId: account.id)
            }
        } else if hasFullIndex {
            Button(L10n.text("Go Offline")) {
                appState.syncManager.setOfflineMode(true, accountId: account.id)
            }
            .help(L10n.text("Browse and search this account's last-indexed contents without contacting the server."))
        } else {
            Button(L10n.text("Go Offline")) {}
                .disabled(true)
                .help(L10n.text("Index this account for offline use first."))
        }
    }

    @ViewBuilder
    private var cloudIndexMenu: some View {
        let activeJob = appState.indexingService.activeJob(sourceId: account.id.uuidString)
        let lastIndexed = appState.cloudIndexInfo[account.id]
        if let info = lastIndexed {
            Text(L10n.format("Indexed %@", IndexedSummary.text(date: info.lastIndexed, files: info.totalFiles)))
            Divider()
        } else {
            // Distinct from "Never indexed" — covers both the
            // truly-untouched case and the "you've browsed a few folders
            // but never ran a full crawl" case, since the per-folder
            // upserts shouldn't be advertised as a complete index.
            LText("Not fully indexed yet")
            Divider()
        }
        if account.isConnected {
            if activeJob == nil {
                Button(L10n.text(lastIndexed == nil ? "Index for Offline Search…" : "Re-index for Offline Search…")) {
                    appState.indexingService.indexCloudAccount(account)
                }
            } else {
                Button(L10n.text("Cancel Indexing")) {
                    appState.indexingService.cancel(sourceId: account.id.uuidString)
                }
            }
            if lastIndexed != nil {
                Divider()
                Button(L10n.text("Remove Offline Index"), role: .destructive) {
                    let accountId = account.id
                    Task {
                        await SearchIndex.shared.dropCloudAccount(accountId: accountId)
                        await SearchIndex.shared.dropSource(sourceId: accountId.uuidString)
                        await appState.refreshIndexInfo()
                    }
                }
            }
        }
    }
}

// MARK: - Vaults

struct VaultContextMenu: View {
    let vault: CryptomatorVaultSessions.KnownVault
    @Environment(AppState.self) private var appState

    var body: some View {
        let sessions = appState.cryptomatorVaults
        if sessions.isUnlocked(vault) {
            Button(L10n.text("Lock")) {
                Task { await appState.lockVault(vault) }
            }
        } else if appState.syncManager.accountFor(id: vault.accountId)?.isConnected == true {
            Button(L10n.text("Unlock Vault…")) {
                Task { await appState.requestVaultUnlock(accountId: vault.accountId, path: vault.path) }
            }
        }
        if sessions.hasStoredPassword(vault) {
            Button(L10n.text("Forget Password")) {
                sessions.forgetPassword(vault)
            }
        }
        Divider()
        Button(L10n.text("Remove from List")) {
            Task { await appState.forgetVault(vault) }
        }
    }
}

enum IndexedSummary {
    /// e.g. "today · 12,304 files" or "3 days ago · 12,304 files"
    static func text(date: Date, files: Int) -> String {
        let secs = Date().timeIntervalSince(date)
        let when: String
        if secs < 60 { when = L10n.text("just now") }
        else if secs < 86_400 { when = L10n.text("today") }
        else if secs < 86_400 * 2 { when = L10n.text("yesterday") }
        else { when = L10n.format("%d days ago", Int(secs / 86_400)) }
        let countStr = NumberFormatter.localizedString(from: NSNumber(value: files), number: .decimal)
        return L10n.format("%@ · %@ files", when, countStr)
    }
}

// MARK: - Dialogs

/// The prompts behind the menus above.
struct SourceDialogs: ViewModifier {
    @Bindable var actions: SourceActions
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState

    func body(content: Content) -> some View {
        content
        .alert(L10n.text("Rename Favorite"), isPresented: Binding(
            get: { actions.renamingFavorite != nil },
            set: { if !$0 { actions.renamingFavorite = nil } }
        )) {
            TextField(L10n.text("Name"), text: $actions.renameText)
            Button(L10n.text("Rename")) {
                if let fav = actions.renamingFavorite, !actions.renameText.isEmpty {
                    appState.renameFavorite(id: fav.id, to: actions.renameText, in: panelSide)
                }
                actions.renamingFavorite = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                actions.renamingFavorite = nil
            }
        } message: {
            LText("Enter a new name for this favorite.")
        }
        .alert(L10n.text("Rename Cloud Account"), isPresented: Binding(
            get: { actions.renamingAccountId != nil },
            set: { if !$0 { actions.renamingAccountId = nil } }
        )) {
            TextField(L10n.text("Name"), text: $actions.renameText)
            Button(L10n.text("Rename")) {
                if let accountId = actions.renamingAccountId, !actions.renameText.isEmpty {
                    appState.syncManager.renameAccount(id: accountId, to: actions.renameText)
                }
                actions.renamingAccountId = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                actions.renamingAccountId = nil
            }
        } message: {
            LText("Enter a new name for this cloud account.")
        }
        .confirmationDialog(
            actions.pendingRemoveAccount.map { L10n.format("Remove %@?", $0.displayName) } ?? L10n.text("Remove Cloud Account?"),
            isPresented: Binding(
                get: { actions.pendingRemoveAccount != nil },
                set: { if !$0 { actions.pendingRemoveAccount = nil } }
            ),
            titleVisibility: .visible,
            presenting: actions.pendingRemoveAccount
        ) { account in
            Button(L10n.text("Remove"), role: .destructive) {
                appState.cryptomatorVaults.forgetVaults(ofAccount: account.id)
                Task { await appState.syncManager.removeAccount(account) }
                actions.pendingRemoveAccount = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                actions.pendingRemoveAccount = nil
            }
        } message: { account in
            Text(L10n.format("This disconnects %@ from FileFluss. Files in the cloud aren't deleted.", account.displayName))
        }
        .alert(L10n.text("Could not mount in Finder"), isPresented: Binding(
            get: { actions.mountErrorMessage != nil },
            set: { if !$0 { actions.mountErrorMessage = nil } }
        ), presenting: actions.mountErrorMessage) { _ in
            Button(L10n.text("OK"), role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }
}

/// Asks whether a drop on a favourite, account or vault copies or moves.
/// One per window, whichever row or tile took the drop.
struct SidebarDropDialogHost: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Color.clear
        .confirmationDialog(
            L10n.text("Copy or move?"),
            isPresented: Binding(
                get: { appState.pendingSidebarDrop != nil },
                set: { if !$0 { appState.pendingSidebarDrop = nil } }
            ),
            presenting: appState.pendingSidebarDrop
        ) { drop in
            Button(L10n.format("Copy to %@", drop.destinationName)) {
                appState.resolvePendingSidebarDrop(isMove: false)
            }
            Button(L10n.format("Move to %@", drop.destinationName)) {
                appState.resolvePendingSidebarDrop(isMove: true)
            }
            if case .cloud(let accountId, let path, let panel) = drop.destination {
                Button(L10n.text("Copy Encrypted…")) {
                    appState.pendingSidebarDrop = nil
                    appState.pendingEncryptedCopy = EncryptedCopyRequest(
                        localURLs: drop.localURLs, cloudURLs: drop.cloudURLs,
                        accountId: accountId, folderPath: path,
                        folderName: drop.destinationName, panel: panel
                    )
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                appState.pendingSidebarDrop = nil
            }
        } message: { drop in
            let count = drop.localURLs.count + drop.cloudURLs.count
            Text(L10n.format("%d item(s) dropped on \"%@\".", count, drop.destinationName))
        }
    }
}

/// Sends a panel where its selected source leads.
///
/// The selection is changed from many places — a sidebar row, an account
/// tile, "Go to Folder", the startup folders — and has to be followed in
/// every layout, also one without a sidebar.
struct PanelSourceNavigator: ViewModifier {
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState

    func body(content: Content) -> some View {
        content
        .onChange(of: appState.sidebarSelection(for: panelSide)) { _, newValue in
            // Any selection change consumes a pending target: one that
            // nobody acted on is stale, and a click has to behave like a
            // click (issue #60).
            let pending = appState.takePendingCloudOpen(for: panelSide)
            switch newValue {
            case .location(let url):
                Task {
                    await appState.fileManager(for: panelSide).navigateTo(url)
                }
            case .cloudFolder(let accountId, let path):
                Task {
                    let cloudFM = appState.cloudFileManager(for: accountId, side: panelSide)
                    await cloudFM.navigateTo(path)
                }
            case .cloudAccount(let account):
                Task {
                    let cloudFM = appState.cloudFileManager(for: account.id, side: panelSide)
                    // The account's root, unless this panel was pointed at a
                    // particular folder — restoring last session's folders
                    // is such a case, and sending it to the root here is
                    // what put it back at / every launch.
                    let target = AppState.cloudOpenTarget(for: account, pending: pending)
                    await cloudFM.navigateTo(target)
                }
            case .drive(let driveId):
                // Online drives navigate the local file manager to the
                // mount path; offline drives are handled by the panel
                // content via OfflineSourceView.
                if let mount = appState.driveMonitor.mountURL(for: driveId) {
                    Task {
                        await appState.fileManager(for: panelSide).navigateTo(mount)
                    }
                }
            default:
                break
            }
        }
    }
}
