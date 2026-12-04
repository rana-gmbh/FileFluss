import SwiftUI
import FileFlussCore

enum PanelSide: Hashable {
    case left, right
}

/// Forces drag & drop operations to a specific outcome, bypassing the
/// "Move or Copy?" confirmation dialog. `.ask` keeps the default prompt.
enum DragDropMode: String {
    case ask
    case copy
    case move
}

extension Notification.Name {
    // Aliased to the unified `KeyboardCommand.notification` names so a
    // single post from `FileCommands` reaches both the legacy
    // FileListView/CloudFileListView listeners and any new listener that
    // observes the command directly.
    static let menuNewFolder = KeyboardCommand.newFolder.notification
    static let menuRename = KeyboardCommand.rename.notification
    static let menuDelete = KeyboardCommand.deleteToTrash.notification
    static let menuCopyToOtherPanel = KeyboardCommand.copyToOtherPanel.notification
    static let menuMoveToOtherPanel = KeyboardCommand.moveToOtherPanel.notification

    /// Sent by AppState when the user triggers Compare via menu/shortcut.
    /// ContentView listens for it and calls `openWindow(id: "compare")`
    /// — `openWindow` is a SwiftUI environment value not reachable from
    /// AppState.
    static let requestShowCompareWindow = Notification.Name("FileFluss.requestShowCompareWindow")
    static let requestShowStorageWindow = Notification.Name("FileFluss.requestShowStorageWindow")
    static let requestShowDuplicatesWindow = Notification.Name("FileFluss.requestShowDuplicatesWindow")
    /// A cloud panel found its credentials no longer work.
    static let cloudAccountNeedsReAuthentication = Notification.Name("FileFluss.cloudAccountNeedsReAuthentication")
    static let cloudAccountSignInWorks = Notification.Name("FileFluss.cloudAccountSignInWorks")
}

@Observable @MainActor
final class AppState {
    var leftFileManager: FileManagerViewModel
    var rightFileManager: FileManagerViewModel
    var syncManager: SyncViewModel
    var searchVM = SearchViewModel()
    var showSyncSheet = false

    /// When true, only the active pane is shown. Dual-pane-only actions
    /// (copy/move to the other panel, Open in Other Panel, Compare, Sync) are
    /// hidden; within-pane copy/move/paste still work. Persisted across launches.
    var singlePaneMode: Bool = UserDefaults.standard.bool(forKey: "singlePaneMode") {
        didSet { UserDefaults.standard.set(singlePaneMode, forKey: "singlePaneMode") }
    }

    /// List or gallery, per panel, remembered across launches. Read and
    /// changed through `viewMode(for:)` / `setViewMode(_:for:)`.
    private(set) var leftViewMode: FileViewMode = FileViewModePrefs.load(for: .left)
    private(set) var rightViewMode: FileViewMode = FileViewModePrefs.load(for: .right)

    func viewMode(for side: PanelSide) -> FileViewMode {
        side == .left ? leftViewMode : rightViewMode
    }

    /// Switches one panel between list and gallery and keeps the choice for
    /// the next launch. The panel that was switched becomes the active one
    /// and gets keyboard focus back: the list or gallery it showed is
    /// replaced, and the replacement would otherwise leave the arrow keys
    /// with nowhere to go.
    func setViewMode(_ mode: FileViewMode, for side: PanelSide) {
        guard viewMode(for: side) != mode else { return }
        switch side {
        case .left: leftViewMode = mode
        case .right: rightViewMode = mode
        }
        FileViewModePrefs.save(mode, for: side)
        activePanel = side
        requestActivePanelFocus()
    }

    /// When set, the Settings window selects this tab on open. Lets toolbar
    /// shortcuts (e.g. the cloud button) deep-link straight to a tab. Cleared
    /// by SettingsView once consumed.
    var requestedSettingsTab: SettingsTab?

    /// Pending copy/move that would exceed the destination's available space.
    /// Set by `confirmSpace(...)`; a root-level confirmation dialog presents it
    /// with Cancel / "<verb> Anyway", and "anyway" runs `proceed`.
    var pendingSpaceWarning: SpaceWarning?

    /// True while the space pre-flight is summing sizes. Drives a "Checking
    /// available space…" HUD so a slow check (large folders) doesn't look
    /// like nothing happened — otherwise users retry the copy repeatedly.
    var isCheckingSpace = false

    // Drive detection + background indexing. Both are singletons but exposed
    // here so SwiftUI views can observe them via the AppState environment.
    let driveMonitor = DriveMonitor.shared
    let indexingService = IndexingService.shared
    /// Loopback WebDAV mounts of cloud accounts as Finder drives. Lives for
    /// the lifetime of the app; quitting tears down every active mount.
    let mountService = LoopbackMountService()

    /// In-app file clipboard for Cmd+C / Cmd+X / Cmd+V. Tracks both the
    /// item URLs and whether it was a copy or cut so paste can move
    /// rather than copy when requested. Files captured by a cut are only
    /// deleted on a successful paste — if the user does Cmd+X but never
    /// pastes, the originals stay untouched.
    enum ClipboardOperation: String, Hashable {
        case copy
        case cut
    }

    struct FileClipboardSnapshot: Hashable {
        let urls: [URL]
        let operation: ClipboardOperation
    }

    /// Current clipboard contents from this app. Non-nil only when the
    /// user pressed Cmd+C or Cmd+X within FileFluss. The system pasteboard
    /// may also carry file URLs from other apps (e.g. Finder) — `pasteFiles`
    /// falls back to it when this is nil.
    var fileClipboard: FileClipboardSnapshot?

    /// Set while a paste is in flight so a second Cmd+V doesn't queue the
    /// same files a second time before the first completes. For copy
    /// operations the user can still re-paste once the current one
    /// finishes (Finder-style "duplicate at dest").
    private(set) var isPasteInProgress: Bool = false

    /// Timestamps used to absorb duplicate command deliveries. macOS
    /// occasionally dispatches the same `⌘C` / `⌘X` / `⌘V` through both
    /// the SwiftUI menu shortcut AND the responder-chain action selector,
    /// which would otherwise run our handlers twice (the user-reported
    /// "Items (2) — same filename" / "50% Done" bug). A short window is
    /// short enough that a deliberate retry from the user still works.
    private var lastCopyDispatch: Date = .distantPast
    private var lastCutDispatch: Date = .distantPast
    private var lastPasteDispatch: Date = .distantPast
    private static let dispatchDebounceWindow: TimeInterval = 0.3

    /// "Go to Folder…" dialog visibility, bound by ContentView.
    var showGoToFolder = false

    /// Per-cloud-account index summary, refreshed after every indexing run
    /// and when the Settings → Index Status panel appears. Keyed by account
    /// UUID. The summary type only carries the fields the UI needs.
    struct CloudIndexInfo: Hashable {
        let lastIndexed: Date
        let totalFiles: Int
        let totalFolders: Int
        let totalBytes: Int64
    }
    var cloudIndexInfo: [UUID: CloudIndexInfo] = [:]

    func refreshIndexInfo() async {
        var next: [UUID: CloudIndexInfo] = [:]
        for account in syncManager.accounts {
            // Only treat an account as indexed if a full crawl has been
            // recorded in `indexed_sources`. Browsing a folder upserts
            // those entries into `cloud_files` for incremental search,
            // but the resulting (low) file count would otherwise leak
            // into the sidebar as "Indexed N files, today" — making the
            // user think the account had been fully indexed when only a
            // handful of items were touched.
            guard let source = await SearchIndex.shared.source(account.id.uuidString),
                  let lastFullIndex = source.lastIndexed,
                  let s = await SearchIndex.shared.cloudAccountSummary(accountId: account.id)
            else { continue }
            next[account.id] = CloudIndexInfo(
                lastIndexed: lastFullIndex,
                totalFiles: s.totalFiles,
                totalFolders: s.totalFolders,
                totalBytes: s.totalBytes
            )
        }
        cloudIndexInfo = next
    }

    /// Bumped each time the user clicks Compare in the toolbar (or
    /// Compare-again in the compare window). The compare window observes
    /// this via `.task(id:)` and snapshots the current panels — so simply
    /// browsing folders while the compare window is open does not re-run
    /// the comparison.
    var compareTrigger: UUID = UUID()

    var selectedLeftSidebarItem: SidebarItem? = .location(
        FileManager.default.homeDirectoryForCurrentUser
    )
    var selectedRightSidebarItem: SidebarItem? = .location(
        FileManager.default.homeDirectoryForCurrentUser
    )

    var activePanel: PanelSide = .left

    /// When set to `.copy` or `.move`, drag & drop operations skip the
    /// confirmation dialog and run that operation directly. Session-only;
    /// resets to `.ask` on relaunch so the destructive Move Mode can't
    /// silently persist across sessions.
    var dragDropMode: DragDropMode = .ask

    var activeFileManager: FileManagerViewModel {
        activePanel == .left ? leftFileManager : rightFileManager
    }

    var isActivePanelCloud: Bool {
        cloudAccountId(for: activePanel) != nil
    }

    /// Returns the provider type of the active cloud panel, if any.
    var activePanelProviderType: CloudProviderType? {
        guard let accountId = cloudAccountId(for: activePanel) else { return nil }
        return syncManager.accountFor(id: accountId)?.providerType
    }

    /// Whether the active panel supports creating folders (WordPress doesn't;
    /// read-only devices like a GoPro camera don't either).
    var canCreateFolderInActivePanel: Bool {
        if let providerType = activePanelProviderType {
            return providerType != .wordpress && !providerType.isReadOnly
        }
        return true // Local file system always supports it
    }

    /// Whether the active panel is an import-only cloud device (e.g. a GoPro
    /// camera). Drives gating of Rename and other write affordances.
    var activePanelIsReadOnly: Bool {
        activePanelProviderType?.isReadOnly ?? false
    }

    var hasSelection: Bool {
        if isActivePanelCloud {
            if let cloudId = cloudAccountId(for: activePanel) {
                return !cloudFileManager(for: cloudId, side: activePanel).selectedItemIDs.isEmpty
            }
            return false
        }
        return !activeFileManager.selectedItemIDs.isEmpty
    }

    var hasSingleSelection: Bool {
        if isActivePanelCloud {
            if let cloudId = cloudAccountId(for: activePanel) {
                return cloudFileManager(for: cloudId, side: activePanel).selectedItemIDs.count == 1
            }
            return false
        }
        return activeFileManager.selectedItemIDs.count == 1
    }

    func fileManager(for panel: PanelSide) -> FileManagerViewModel {
        panel == .left ? leftFileManager : rightFileManager
    }

    func sidebarSelection(for panel: PanelSide) -> SidebarItem? {
        panel == .left ? selectedLeftSidebarItem : selectedRightSidebarItem
    }

    /// Returns the cloud account ID if the given panel is showing a cloud view, nil otherwise.
    func cloudAccountId(for panel: PanelSide) -> UUID? {
        switch sidebarSelection(for: panel) {
        case .cloudAccount(let account): return account.id
        case .cloudFolder(let accountId, _): return accountId
        default: return nil
        }
    }

    func setSidebarSelection(_ item: SidebarItem?, for panel: PanelSide) {
        if panel == .left { selectedLeftSidebarItem = item }
        else { selectedRightSidebarItem = item }
    }

    /// A panel being pointed at one specific folder of an account, rather
    /// than at the account.
    struct PendingCloudOpen {
        let accountId: UUID
        let path: String
    }

    /// Set just before a panel's selection is moved to a cloud account by
    /// something other than a click — restoring last session's folders, so
    /// far. Read once, by whoever acts on that selection change.
    private var pendingCloudOpen: [PanelSide: PendingCloudOpen] = [:]

    /// Takes the pending target for a panel, if any. Consumed on every
    /// selection change for that panel, not only a matching one: an intent
    /// that nobody acted on is stale, and a later click on the same account
    /// must behave like a click.
    func takePendingCloudOpen(for panel: PanelSide) -> PendingCloudOpen? {
        pendingCloudOpen.removeValue(forKey: panel)
    }

    /// Where a panel should go when its selection becomes `account`: the
    /// folder that was announced for it, or the account's root.
    ///
    /// Pure, so the rule that issue #60 turned on can be tested without a
    /// window, two panels and a network.
    static func cloudOpenTarget(for account: CloudAccount, pending: PendingCloudOpen?) -> String {
        if let pending, pending.accountId == account.id, !pending.path.isEmpty {
            return pending.path
        }
        return account.rootPath.isEmpty ? "/" : account.rootPath
    }

    /// True when either panel is sitting on an offline source — an
    /// unmounted indexed drive, a disconnected cloud account, or an
    /// offline-folder selection opened from a search result. Used by the
    /// toolbar to disable Sync, since the offline snapshot has no live
    /// destination to write to.
    var hasOfflineSelection: Bool {
        isPanelOffline(.left) || isPanelOffline(.right)
    }

    func isPanelOffline(_ side: PanelSide) -> Bool {
        switch sidebarSelection(for: side) {
        case .cloudAccount(let account):
            return account.isOfflineMode || !account.isConnected
        case .cloudFolder(let accountId, _):
            guard let account = syncManager.accountFor(id: accountId) else { return true }
            return account.isOfflineMode || !account.isConnected
        case .drive(let driveId):
            return driveMonitor.mountURL(for: driveId) == nil
        case .offlineFolder:
            return true
        default:
            return false
        }
    }

    /// Refresh both panels (used after cross-panel move)
    func refreshAllPanels() async {
        await leftFileManager.refresh()
        await rightFileManager.refresh()
    }

    /// What's really at these paths. The clipboard and a sidebar drag carry
    /// nothing but a path, and treating every one as a file sent folders down
    /// the single-file path, which can't handle them. Listing the parent tells
    /// the two apart on any provider, where a metadata call on a folder
    /// doesn't always. Nil, with the transfer ended, when it can't be found out.
    func resolvedCloudItems(_ items: [CloudFileItem], accountId: UUID, transfer: TransferProgress) async -> [CloudFileItem]? {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            transfer.failAll(items.map(\.name), error: L10n.text("Cloud account not connected"))
            return nil
        }
        var listings: [String: [CloudFileItem]] = [:]
        var resolved: [CloudFileItem] = []
        for item in items {
            var parent = (item.path as NSString).deletingLastPathComponent
            if parent.isEmpty { parent = "/" }
            do {
                if listings[parent] == nil {
                    listings[parent] = try await provider.listDirectory(at: parent)
                }
            } catch {
                transfer.failAll(items.map(\.name), error: error.localizedDescription)
                return nil
            }
            guard let found = listings[parent]?.first(where: { $0.name == item.name }) else {
                transfer.recordFailure(item.name, error: CloudProviderError.notFound(item.path).localizedDescription)
                continue
            }
            resolved.append(found)
        }
        return resolved
    }

    /// Reloads what both panels are showing, cloud folders included. For an
    /// explicit Refresh: `refreshAllPanels` skips the network, which is what
    /// the local operations that call it want.
    func refreshVisiblePanels() async {
        await refreshAllPanels()
        for side in [PanelSide.left, .right] where !isPanelOffline(side) {
            if let accountId = cloudAccountId(for: side) {
                await cloudFileManager(for: accountId, side: side).refresh()
            }
        }
    }

    // Per-panel favorites — fully customizable, persisted across launches.
    // Each panel keeps its own ordered list, mixing local-folder and
    // cloud-folder entries. System defaults (Home / Desktop / etc.) are
    // seeded once on first run as ordinary entries, so the user can
    // remove or rename them just like any custom favorite.
    var leftFavorites: [SidebarFavorite] = []
    var rightFavorites: [SidebarFavorite] = []

    private static let leftFavoritesKey = "sidebarFavorites.left"
    private static let rightFavoritesKey = "sidebarFavorites.right"
    private static let favoritesInitializedKey = "sidebarFavorites.initialized"

    func favorites(for side: PanelSide) -> [SidebarFavorite] {
        side == .left ? leftFavorites : rightFavorites
    }

    func addLocalFavorite(url: URL, to side: PanelSide, at insertIndex: Int? = nil) {
        var favs = favorites(for: side)
        guard !favs.contains(where: { $0.kind == .localPath && $0.url == url }) else { return }
        let entry = SidebarFavorite.local(name: url.lastPathComponent, icon: "folder.fill", url: url)
        if let i = insertIndex, i >= 0, i <= favs.count {
            favs.insert(entry, at: i)
        } else {
            favs.append(entry)
        }
        write(favs, to: side)
    }

    func addCloudFavorite(accountId: UUID, path: String, name: String, to side: PanelSide, at insertIndex: Int? = nil) {
        var favs = favorites(for: side)
        guard !favs.contains(where: {
            $0.kind == .cloudFolder && $0.accountId == accountId && $0.cloudPath == path
        }) else { return }
        let account = syncManager.accountFor(id: accountId)
        let providerSuffix = account?.providerType.displayName ?? L10n.text("Cloud")
        let displayName = "\(name) (\(providerSuffix))"
        let entry = SidebarFavorite.cloud(
            name: displayName,
            accountId: accountId,
            path: path,
            providerType: account?.providerType ?? .pCloud
        )
        if let i = insertIndex, i >= 0, i <= favs.count {
            favs.insert(entry, at: i)
        } else {
            favs.append(entry)
        }
        write(favs, to: side)
    }

    func removeFavorite(id: UUID, from side: PanelSide) {
        var favs = favorites(for: side)
        favs.removeAll { $0.id == id }
        write(favs, to: side)
    }

    func renameFavorite(id: UUID, to newName: String, in side: PanelSide) {
        var favs = favorites(for: side)
        guard let idx = favs.firstIndex(where: { $0.id == id }) else { return }
        favs[idx].displayName = newName
        write(favs, to: side)
    }

    /// Replaces a favorite's icon. Accepts either an SF Symbol name or an
    /// `@asset:<asset-catalog-name>` reference (use `String.favoriteAssetIcon`
    /// to build one).
    func setFavoriteIcon(id: UUID, to icon: String, in side: PanelSide) {
        var favs = favorites(for: side)
        guard let idx = favs.firstIndex(where: { $0.id == id }) else { return }
        favs[idx].icon = icon
        write(favs, to: side)
    }

    func moveFavorites(in side: PanelSide, fromOffsets: IndexSet, toOffset: Int) {
        var favs = favorites(for: side)
        favs.move(fromOffsets: fromOffsets, toOffset: toOffset)
        write(favs, to: side)
    }

    private func write(_ favs: [SidebarFavorite], to side: PanelSide) {
        if side == .left { leftFavorites = favs } else { rightFavorites = favs }
        saveFavorites()
    }

    /// Set when stored favourites existed but couldn't be decoded. The list
    /// is then empty through no fault of the user, and writing that back
    /// would destroy it — the same failure that once wiped the cloud
    /// accounts (see `SyncViewModel.accountsLoadFailed`).
    private var favoritesLoadFailed = false
    /// Favourites this version can't read, written back as they were.
    private var unreadableLeftFavorites: [Data] = []
    private var unreadableRightFavorites: [Data] = []

    private func saveFavorites() {
        if favoritesLoadFailed && leftFavorites.isEmpty && rightFavorites.isEmpty {
            NSLog("[FileFluss] saveFavorites skipped: stored favourites couldn't be decoded, refusing to overwrite them")
            return
        }
        let defaults = UserDefaults.standard
        if let leftData = try? StoredList.encode(leftFavorites, unreadable: unreadableLeftFavorites) {
            defaults.set(leftData, forKey: Self.leftFavoritesKey)
        }
        if let rightData = try? StoredList.encode(rightFavorites, unreadable: unreadableRightFavorites) {
            defaults.set(rightData, forKey: Self.rightFavoritesKey)
        }
    }

    private func loadFavorites() {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()

        if defaults.bool(forKey: Self.favoritesInitializedKey) {
            if let data = defaults.data(forKey: Self.leftFavoritesKey) {
                if let decoded = StoredList.decode(data, as: SidebarFavorite.self) {
                    leftFavorites = decoded.items
                    unreadableLeftFavorites = decoded.unreadable
                } else {
                    favoritesLoadFailed = true
                }
            }
            if let data = defaults.data(forKey: Self.rightFavoritesKey) {
                if let decoded = StoredList.decode(data, as: SidebarFavorite.self) {
                    rightFavorites = decoded.items
                    unreadableRightFavorites = decoded.unreadable
                } else {
                    favoritesLoadFailed = true
                }
            }
            if favoritesLoadFailed {
                NSLog("[FileFluss] loadFavorites: stored favourites could not be decoded — they will not be overwritten")
            }
            return
        }

        // First run after this update — seed both panels with the system
        // defaults but with independent UUIDs so reordering or removing
        // on one side doesn't affect the other.
        leftFavorites = SidebarFavorite.defaultLocalFavorites()
        rightFavorites = SidebarFavorite.defaultLocalFavorites()
        defaults.set(true, forKey: Self.favoritesInitializedKey)
        saveFavorites()
    }

    // Cloud file managers (cached per account and panel side, so the
    // same cloud account on both panels keeps independent navigation
    // state, just like local folders).
    private struct CloudFMKey: Hashable {
        let accountId: UUID
        let side: PanelSide
    }
    private var cloudFileManagers: [CloudFMKey: CloudFileManagerViewModel] = [:]

    func cloudFileManager(for accountId: UUID, side: PanelSide) -> CloudFileManagerViewModel {
        let key = CloudFMKey(accountId: accountId, side: side)
        if let existing = cloudFileManagers[key] {
            return existing
        }
        let providerType = syncManager.accountFor(id: accountId)?.providerType
        let vm = CloudFileManagerViewModel(accountId: accountId, providerType: providerType)
        vm.restoreSavedSignIn = { [weak self] id in
            await self?.syncManager.restoreSavedSignIn(accountId: id) ?? false
        }
        cloudFileManagers[key] = vm
        return vm
    }

    // MARK: - Reconnecting an account

    /// The account whose credentials sheet is open to reconnect it. Lives
    /// here rather than in a panel so the sidebar can open it too, and so
    /// only one sheet appears when both panels show the same account.
    var reconnectSheetAccount: CloudAccount?

    /// The account waiting on a browser sign-in started from a panel or the
    /// sidebar, so every panel showing it can say so.
    private(set) var browserReconnectAccountId: UUID?

    /// Why the last browser sign-in for an account failed, shown under the
    /// panel's Reconnect button until the next attempt.
    private(set) var reconnectFailures: [UUID: String] = [:]

    /// Identifies the browser sign-in that's being waited on. The loopback
    /// sign-in can't be called off once the browser is open, so Cancel only
    /// stops waiting; a sign-in that still completes afterwards is kept,
    /// but its outcome no longer drives the panel.
    @ObservationIgnored private var browserReconnectAttempt: UUID?

    /// Starts whatever gets this account signed in again: the provider's
    /// page in the browser, or the credentials sheet. iCloud and accounts
    /// that must be added again are left to the caller, which can open
    /// System Settings or the Settings window.
    func reconnect(accountId: UUID) {
        guard let account = syncManager.accountFor(id: accountId) else { return }
        switch syncManager.reconnectMethod(for: account.providerType) {
        case .browser where account.providerType == .googleDrive:
            // With no saved sign-in left, nothing says whether the account
            // used the user's own Google client or FileFluss's, so the sheet
            // asks instead of the browser opening on FileFluss's.
            Task { [weak self] in
                let saved = await Task.detached { GoogleDriveProvider.savedCredentials(accountId: accountId) }.value
                guard let self else { return }
                if saved == nil {
                    self.syncManager.authError = nil
                    self.reconnectSheetAccount = account
                } else {
                    self.reconnectInBrowser(accountId: accountId)
                }
            }
        case .browser:
            reconnectInBrowser(accountId: accountId)
        case .credentials:
            syncManager.authError = nil
            reconnectSheetAccount = account
        case .systemSettings, .addAgain:
            break
        }
    }

    private func reconnectInBrowser(accountId: UUID) {
        guard browserReconnectAccountId == nil else { return }
        let attempt = UUID()
        browserReconnectAttempt = attempt
        browserReconnectAccountId = accountId
        reconnectFailures[accountId] = nil
        Task { [weak self] in
            guard let self else { return }
            await self.syncManager.reauthenticate(accountId: accountId)
            let failure = self.syncManager.authError
            self.syncManager.authError = nil
            let stillWaited = self.browserReconnectAttempt == attempt
            if stillWaited {
                self.browserReconnectAttempt = nil
                self.browserReconnectAccountId = nil
                self.reconnectFailures[accountId] = failure
            }
            if failure == nil {
                await self.reloadCloudPanels(for: accountId)
            }
        }
    }

    /// Stops waiting for a browser sign-in. See `browserReconnectAttempt`.
    func cancelBrowserReconnect() {
        browserReconnectAttempt = nil
        browserReconnectAccountId = nil
        syncManager.cancelPendingBrowserAuth()
    }

    /// Lists the folder again in every panel showing this account, after
    /// its sign-in was fixed.
    func reloadCloudPanels(for accountId: UUID) async {
        for (key, vm) in cloudFileManagers where key.accountId == accountId {
            await vm.refresh()
        }
    }

    /// Removes both panel sides' VMs for an account (used when an account
    /// is disconnected).
    func removeCloudFileManager(for accountId: UUID) {
        cloudFileManagers = cloudFileManagers.filter { $0.key.accountId != accountId }
    }

    // Cloud drag source tracking (for cross-panel drag from cloud to local
    // or between same-account panels). The side identifies which panel
    // initiated the drag so the source VM can be looked up correctly.
    /// Set when a sidebar drop needs the user to choose copy or move.
    var pendingSidebarDrop: PendingSidebarDrop?
    /// Surfaces a failure to open a terminal — there is no other feedback
    /// when an app simply doesn't launch.
    var terminalError: String?
    var cloudDragSourceItems: [CloudFileItem] = []
    var cloudDragSourceAccountId: UUID?
    var cloudDragSourceSide: PanelSide?

    // Transfer progress per panel (shown in the sidebar of the destination panel)
    var leftTransfers: [TransferProgress] = []
    var rightTransfers: [TransferProgress] = []

    func transfers(for panel: PanelSide) -> [TransferProgress] {
        panel == .left ? leftTransfers : rightTransfers
    }

    func addTransfer(_ transfer: TransferProgress, panel: PanelSide) {
        // Insert at index 0 so the newest transfer renders at the top of
        // the sidebar's Transfers section — users shouldn't have to scroll
        // past completed jobs to see what just started or finished.
        if panel == .left {
            leftTransfers.insert(transfer, at: 0)
        } else {
            rightTransfers.insert(transfer, at: 0)
        }
    }

    func removeTransfer(id: UUID, panel: PanelSide) {
        if panel == .left {
            leftTransfers.removeAll { $0.id == id }
        } else {
            rightTransfers.removeAll { $0.id == id }
        }
    }

    /// A transfer that hasn't finished yet. Cancelling counts as running: the
    /// task is still winding down and the user can still watch it.
    static func isRunning(_ transfer: TransferProgress) -> Bool {
        !transfer.isComplete
    }

    /// Both panels' transfers, running ones first and newest first within
    /// each group, each paired with the panel it belongs to.
    ///
    /// A transfer's progress used to be visible only in its destination
    /// panel's sidebar, which is exactly where it can't be seen: the sidebar
    /// may be icon-only, or scrolled past a long list of accounts. The
    /// toolbar shows this combined list instead.
    var allTransfers: [PanelTransfer] {
        Self.ordered(left: leftTransfers, right: rightTransfers)
    }

    /// Pure so it can be tested without standing up an `AppState`, which on
    /// init reconnects cloud accounts.
    static func ordered(
        left: [TransferProgress],
        right: [TransferProgress]
    ) -> [PanelTransfer] {
        let combined = left.map { PanelTransfer(panel: .left, transfer: $0) }
            + right.map { PanelTransfer(panel: .right, transfer: $0) }
        return combined.sorted { lhs, rhs in
            let lhsRunning = isRunning(lhs.transfer)
            let rhsRunning = isRunning(rhs.transfer)
            if lhsRunning != rhsRunning { return lhsRunning }
            return lhs.transfer.startTime > rhs.transfer.startTime
        }
    }

    var runningTransfers: [TransferProgress] {
        (leftTransfers + rightTransfers).filter(Self.isRunning)
    }

    var hasFinishedTransfers: Bool {
        (leftTransfers + rightTransfers).contains { !Self.isRunning($0) }
    }

    /// Mean progress of everything still running, for the toolbar's ring.
    /// Nil when nothing is running, which is how the toolbar knows to show
    /// a plain icon rather than a ring stuck at zero.
    var runningTransferFraction: Double? {
        Self.meanFraction(of: runningTransfers)
    }

    static func meanFraction(of transfers: [TransferProgress]) -> Double? {
        guard !transfers.isEmpty else { return nil }
        let total = transfers.reduce(0.0) { $0 + max(0, min(1, $1.fraction)) }
        return total / Double(transfers.count)
    }

    /// Clears out everything that has finished, in both panels. The running
    /// ones are left alone — this is a tidy-up, not a cancel.
    func clearFinishedTransfers() {
        leftTransfers.removeAll { !Self.isRunning($0) }
        rightTransfers.removeAll { !Self.isRunning($0) }
    }

    // Folder size calculations per panel
    var leftFolderSizes: [FolderSizeEntry] = []
    var rightFolderSizes: [FolderSizeEntry] = []

    func folderSizes(for panel: PanelSide) -> [FolderSizeEntry] {
        panel == .left ? leftFolderSizes : rightFolderSizes
    }

    func calculateFolderSize(for url: URL, panel: PanelSide) {
        let entries = panel == .left ? leftFolderSizes : rightFolderSizes
        guard !entries.contains(where: { $0.url == url }) else { return }

        let entry = FolderSizeEntry(url: url)
        let entryId = entry.id
        if panel == .left {
            leftFolderSizes.append(entry)
        } else {
            rightFolderSizes.append(entry)
        }

        Task {
            do {
                let size = try await FileSystemService.shared.directorySize(at: url)
                updateFolderSizeEntry(id: entryId, panel: panel, size: size)
            } catch {
                updateFolderSizeEntry(id: entryId, panel: panel, size: 0)
            }
        }
    }

    func calculateCloudFolderSize(path: String, name: String, accountId: UUID, panel: PanelSide) {
        let entries = panel == .left ? leftFolderSizes : rightFolderSizes
        guard !entries.contains(where: { $0.cloudPath == path && $0.accountId == accountId }) else { return }

        let entry = FolderSizeEntry(cloudPath: path, accountId: accountId, name: name)
        let entryId = entry.id
        if panel == .left {
            leftFolderSizes.append(entry)
        } else {
            rightFolderSizes.append(entry)
        }

        Task {
            do {
                guard let provider = await SyncEngine.shared.provider(for: accountId) else {
                    throw CloudProviderError.notAuthenticated
                }
                let size = try await provider.folderSize(at: path)
                updateFolderSizeEntry(id: entryId, panel: panel, size: size)
            } catch {
                updateFolderSizeEntry(id: entryId, panel: panel, size: 0)
            }
        }
    }

    private func updateFolderSizeEntry(id: UUID, panel: PanelSide, size: Int64) {
        if panel == .left {
            if let idx = leftFolderSizes.firstIndex(where: { $0.id == id }) {
                leftFolderSizes[idx].size = size
                leftFolderSizes[idx].isCalculating = false
            }
        } else {
            if let idx = rightFolderSizes.firstIndex(where: { $0.id == id }) {
                rightFolderSizes[idx].size = size
                rightFolderSizes[idx].isCalculating = false
            }
        }
    }

    func removeFolderSize(id: UUID, panel: PanelSide) {
        if panel == .left {
            leftFolderSizes.removeAll { $0.id == id }
        } else {
            rightFolderSizes.removeAll { $0.id == id }
        }
    }

    // MARK: - Keyboard command routing

    /// Subscribes to every `KeyboardCommand.notification` we handle at the
    /// AppState level — anything that mutates panel state or routes a
    /// generic "act on the active panel" action. Commands that need
    /// view-local state (Quick Look, in-table rename, etc.) keep their
    /// existing per-view listeners.
    private func setupCommandHandlers() {
        let nc = NotificationCenter.default
        func on(_ cmd: KeyboardCommand, _ handler: @escaping @MainActor () -> Void) {
            nc.addObserver(forName: cmd.notification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { handler() }
            }
        }

        // --- Panel navigation
        on(.openDirectory) { [weak self] in
            guard let self else { return }
            Task { await self.navigateActiveInto() }
        }
        on(.parentDirectory) { [weak self] in
            guard let self else { return }
            Task { await self.navigateActiveParent() }
        }
        on(.historyBack) { [weak self] in
            guard let self else { return }
            Task { await self.navigateActiveBack() }
        }
        on(.historyForward) { [weak self] in
            guard let self else { return }
            Task { await self.navigateActiveForward() }
        }
        on(.jumpToRoot) { [weak self] in
            guard let self else { return }
            Task { await self.navigateActiveToRoot() }
        }
        on(.openInOtherPanel) { [weak self] in
            guard let self, !self.singlePaneMode else { return }
            self.openSelectionInOtherPanel()
        }
        on(.toggleActivePanel) { [weak self] in
            guard let self else { return }
            activePanel = (activePanel == .left) ? .right : .left
            // The keyboard has to follow, or arrow keys drive one panel while
            // F5 and ⌘C act on the other.
            requestActivePanelFocus()
        }

        // --- Selection
        on(.selectAll) { [weak self] in self?.activeSelectAll() }
        on(.deselectAll) { [weak self] in self?.activeClearSelection() }
        on(.invertSelection) { [weak self] in self?.activeInvertSelection() }

        // --- View / sort
        on(.sortByName) { [weak self] in self?.setActiveSortOrder(.name) }
        on(.sortByDate) { [weak self] in self?.setActiveSortOrder(.date) }
        on(.sortBySize) { [weak self] in self?.setActiveSortOrder(.size) }
        on(.sortByKind) { [weak self] in self?.setActiveSortOrder(.kind) }
        on(.toggleHiddenFiles) { [weak self] in self?.toggleActiveHiddenFiles() }

        // --- Cross-panel
        on(.swapPanels) { [weak self] in
            guard let self, !self.singlePaneMode else { return }
            self.swapPanelSelections()
        }
        on(.targetToSource) { [weak self] in
            guard let self, !self.singlePaneMode else { return }
            self.copyActivePathToOtherPanel()
        }
        on(.refreshActive) { [weak self] in
            guard let self else { return }
            Task { await self.refreshActivePanel() }
        }
        // Compare needs to open the dedicated Window scene, which only the
        // SwiftUI environment can do (openWindow). AppState bumps the
        // trigger so any already-open Compare window re-snapshots, AND
        // posts a separate "show compare window" request that ContentView
        // listens for to call openWindow.
        on(.compareFolders) { [weak self] in
            guard let self, !self.singlePaneMode else { return }
            self.compareTrigger = UUID()
            NotificationCenter.default.post(name: .requestShowCompareWindow, object: nil)
        }

        // --- File operations / clipboard
        on(.copyPath) { [weak self] in self?.copyActiveSelectionPath() }
        on(.openInTerminal) { [weak self] in self?.openActiveFolderInTerminal() }
        on(.duplicate) { [weak self] in
            guard let self else { return }
            Task { await self.duplicateActiveSelection() }
        }
        on(.getInfo) { [weak self] in self?.revealActiveSelectionInFinder() }
        on(.copyFiles) { [weak self] in
            NSLog("[FileFluss] observer fired: copyFiles")
            self?.captureFileClipboard(operation: .copy)
        }
        on(.cutFiles) { [weak self] in
            NSLog("[FileFluss] observer fired: cutFiles")
            self?.captureFileClipboard(operation: .cut)
        }
        on(.pasteFiles) { [weak self] in
            NSLog("[FileFluss] observer fired: pasteFiles")
            guard let self else { return }
            Task { await self.pasteFileClipboard() }
        }

        // --- Navigation: Go to Folder dialog
        on(.focusPathBar) { [weak self] in self?.showGoToFolder = true }

        // --- Indexing
        on(.indexCurrentSource) { [weak self] in self?.indexActiveSource() }
    }

    // MARK: - Command implementations

    /// Asks the active panel's visible file list to re-take keyboard focus
    /// after a navigation. Keyboard-driven navigation reloads the table, which
    /// can drop first responder so the arrow keys stop working until the user
    /// clicks back in. The NativeFileList / NativeCloudFileList for this side
    /// observes `.requestPanelFocus` and restores first responder.
    /// Drives keyboard-focus restoration after a navigation. Navigating can
    /// make SwiftUI rebuild the panel's table view (the `switch` in
    /// ContentView.filePanelContent), which throws away the view that just had
    /// first responder — leaving the new table only optically focused. Rather
    /// than message a coordinator that may already be gone, we bump an
    /// observable token; the file list reads it in `updateNSView` and the
    /// *current* table re-takes real first responder. `focusRequestPanel` keeps
    /// the bump targeted so the other panel isn't disturbed.
    private(set) var focusRequestToken = UUID()
    private(set) var focusRequestPanel: PanelSide?

    func requestActivePanelFocus() {
        focusRequestPanel = activePanel
        focusRequestToken = UUID()
    }

    /// Open Folder (⌘↓): step into the selected folder, mirroring a
    /// double-click. Files are opened with their default app on the local
    /// panel; on the cloud panel only directories are entered (opening a
    /// remote file needs the view-level download path).
    private func navigateActiveInto() async {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            guard let item = vm.selectedItems.first, item.isDirectory else { return }
            await vm.navigateTo(item.path)
        } else {
            guard let item = activeFileManager.selectedItems.first else { return }
            await activeFileManager.openItem(item)
        }
        requestActivePanelFocus()
    }

    private func navigateActiveParent() async {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            let parent = (vm.currentPath as NSString).deletingLastPathComponent
            await vm.navigateTo(parent.isEmpty ? "/" : parent)
        } else {
            await activeFileManager.navigateUp()
        }
        requestActivePanelFocus()
    }

    private func navigateActiveBack() async {
        if let id = cloudAccountId(for: activePanel) {
            await cloudFileManager(for: id, side: activePanel).navigateBack()
        } else {
            await activeFileManager.navigateBack()
        }
        requestActivePanelFocus()
    }

    private func navigateActiveForward() async {
        if let id = cloudAccountId(for: activePanel) {
            await cloudFileManager(for: id, side: activePanel).navigateForward()
        } else {
            await activeFileManager.navigateForward()
        }
        requestActivePanelFocus()
    }

    private func navigateActiveToRoot() async {
        if let id = cloudAccountId(for: activePanel) {
            let account = syncManager.accountFor(id: id)
            let root = account?.rootPath.isEmpty == false ? account!.rootPath : "/"
            await cloudFileManager(for: id, side: activePanel).navigateTo(root)
        } else {
            await activeFileManager.navigateTo(URL(fileURLWithPath: "/"))
        }
        requestActivePanelFocus()
    }

    private func openSelectionInOtherPanel() {
        let otherSide: PanelSide = activePanel == .left ? .right : .left
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            guard let item = vm.selectedItems.first, item.isDirectory else { return }
            setSidebarSelection(.cloudFolder(accountId: id, path: item.path), for: otherSide)
        } else {
            guard let item = activeFileManager.selectedItems.first, item.isDirectory else { return }
            setSidebarSelection(.location(item.url), for: otherSide)
        }
    }

    private func activeSelectAll() {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            vm.selectedItemIDs = Set(vm.filteredItems.map(\.id))
        } else {
            let fm = activeFileManager
            fm.selectedItemIDs = Set(fm.filteredItems.map(\.id))
        }
    }

    private func activeClearSelection() {
        if let id = cloudAccountId(for: activePanel) {
            cloudFileManager(for: id, side: activePanel).selectedItemIDs = []
        } else {
            activeFileManager.selectedItemIDs = []
        }
    }

    private func activeInvertSelection() {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            let allIDs = Set(vm.filteredItems.map(\.id))
            vm.selectedItemIDs = allIDs.symmetricDifference(vm.selectedItemIDs)
        } else {
            let fm = activeFileManager
            let allIDs = Set(fm.filteredItems.map(\.id))
            fm.selectedItemIDs = allIDs.symmetricDifference(fm.selectedItemIDs)
        }
    }

    private func setActiveSortOrder(_ order: FileManagerViewModel.SortOrder) {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            // Map between the two enums by raw value — both use the same
            // four cases ("name", "date", "size", "kind").
            if let mapped = CloudFileManagerViewModel.SortOrder(rawValue: order.rawValue) {
                vm.sortOrder = mapped
            }
        } else {
            activeFileManager.sortOrder = order
        }
    }

    private func toggleActiveHiddenFiles() {
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            vm.showHiddenFiles.toggle()
        } else {
            activeFileManager.showHiddenFiles.toggle()
            Task { await activeFileManager.refresh() }
        }
    }

    /// Captured state of one panel — local URL or (cloud account, path).
    /// Used by `swapPanelSelections` so the swap preserves the actual
    /// current folder rather than falling back to the sidebar root.
    private enum PanelSnapshot {
        case local(URL)
        case cloud(accountId: UUID, path: String)
    }

    private func snapshot(for side: PanelSide) -> PanelSnapshot {
        if let id = cloudAccountId(for: side) {
            let vm = cloudFileManager(for: id, side: side)
            return .cloud(accountId: id, path: vm.currentPath)
        }
        return .local(fileManager(for: side).currentDirectory)
    }

    private func apply(_ snapshot: PanelSnapshot, to side: PanelSide) {
        switch snapshot {
        case .local(let url):
            setSidebarSelection(.location(url), for: side)
            Task { await fileManager(for: side).navigateTo(url) }
        case .cloud(let id, let path):
            if let account = syncManager.accountFor(id: id) {
                let root = account.rootPath.isEmpty ? "/" : account.rootPath
                if path == root {
                    setSidebarSelection(.cloudAccount(account), for: side)
                } else {
                    setSidebarSelection(.cloudFolder(accountId: id, path: path), for: side)
                }
            } else {
                setSidebarSelection(.cloudFolder(accountId: id, path: path), for: side)
            }
            Task { await cloudFileManager(for: id, side: side).navigateTo(path) }
        }
    }

    private func swapPanelSelections() {
        let leftSnapshot = snapshot(for: .left)
        let rightSnapshot = snapshot(for: .right)
        apply(rightSnapshot, to: .left)
        apply(leftSnapshot, to: .right)
        // The way a folder is shown travels with it: a photo folder in a
        // gallery stays a gallery on the other side.
        let leftMode = leftViewMode
        leftViewMode = rightViewMode
        rightViewMode = leftMode
        FileViewModePrefs.save(leftViewMode, for: .left)
        FileViewModePrefs.save(rightViewMode, for: .right)
    }

    private func copyActivePathToOtherPanel() {
        let otherSide: PanelSide = activePanel == .left ? .right : .left
        if let id = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: id, side: activePanel)
            setSidebarSelection(.cloudFolder(accountId: id, path: vm.currentPath), for: otherSide)
        } else {
            setSidebarSelection(.location(activeFileManager.currentDirectory), for: otherSide)
        }
    }

    private func refreshActivePanel() async {
        if let id = cloudAccountId(for: activePanel) {
            await cloudFileManager(for: id, side: activePanel).refresh()
        } else {
            await activeFileManager.refresh()
        }
    }

    private func copyActiveSelectionPath() {
        let pb = NSPasteboard.general
        var paths: [String] = []
        if let id = cloudAccountId(for: activePanel) {
            paths = cloudFileManager(for: id, side: activePanel).selectedItems.map(\.path)
        } else {
            paths = activeFileManager.selectedItems.map { $0.url.path(percentEncoded: false) }
        }
        guard !paths.isEmpty else { return }
        pb.clearContents()
        pb.setString(paths.joined(separator: "\n"), forType: .string)
    }

    /// Opens a terminal at the folder the active panel means (issue #61).
    ///
    /// A cloud panel has no path a shell can reach — unless the account is
    /// mounted in Finder, in which case its mount point is a perfectly real
    /// directory and that is what gets opened.
    func openActiveFolderInTerminal() {
        // A cloud panel answers this itself: it may have to offer mounting
        // the account first, which needs a dialog this layer has no business
        // putting on screen.
        guard let directory = localTerminalDirectory(for: activePanel) else { return }
        do {
            try TerminalLauncher.open(directory: directory)
        } catch {
            terminalError = error.localizedDescription
        }
    }

    /// The folder a *local* panel means, or nil when the panel is showing a
    /// cloud account.
    func localTerminalDirectory(for panel: PanelSide) -> URL? {
        guard cloudAccountId(for: panel) == nil else { return nil }
        let fm = fileManager(for: panel)
        return TerminalLauncher.targetDirectory(
            selection: fm.selectedItems,
            currentDirectory: fm.currentDirectory
        )
    }

    private func duplicateActiveSelection() async {
        // Only meaningful for the local panel — cloud providers don't have
        // a generic in-place copy primitive yet — and not inside an archive,
        // which FileFluss reads but never rewrites.
        guard cloudAccountId(for: activePanel) == nil,
              !activeFileManager.isBrowsingArchive else { return }
        let fm = activeFileManager
        for item in fm.selectedItems {
            let dir = item.url.deletingLastPathComponent()
            let nameNS = item.name as NSString
            let ext = nameNS.pathExtension
            let base = nameNS.deletingPathExtension
            var target = dir.appendingPathComponent(ext.isEmpty ? "\(base) copy" : "\(base) copy.\(ext)")
            var i = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let suffix = ext.isEmpty ? "\(base) copy \(i)" : "\(base) copy \(i).\(ext)"
                target = dir.appendingPathComponent(suffix)
                i += 1
            }
            try? await FileSystemService.shared.copyItem(from: item.url, to: target)
        }
        await fm.refresh()
    }

    private func revealActiveSelectionInFinder() {
        // For local files only; cloud items don't have a Finder path.
        guard cloudAccountId(for: activePanel) == nil else { return }
        // Nothing inside an archive has a path Finder knows, so the archive
        // file itself is what gets revealed.
        if let archive = activeFileManager.archiveSession?.archiveURL {
            NSWorkspace.shared.activateFileViewerSelecting([archive])
            return
        }
        let urls = activeFileManager.selectedItems.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    // MARK: - File clipboard

    /// Snapshots the active panel's selected local files into the in-app
    /// clipboard and also writes them to NSPasteboard so the user can paste
    /// into Finder or other apps. Cloud selections aren't placed on the
    /// system pasteboard (no local URL); they're stashed in-app and the
    /// paste operation uploads/downloads as needed. Cut operations leave
    /// originals in place — they're removed only after a successful paste.
    func captureFileClipboard(operation: ClipboardOperation) {
        // De-dupe duplicate dispatches from menu + responder chain.
        let now = Date()
        let lastDispatch = operation == .cut ? lastCutDispatch : lastCopyDispatch
        if now.timeIntervalSince(lastDispatch) < Self.dispatchDebounceWindow {
            NSLog("[FileFluss] captureFileClipboard debounced op=\(operation.rawValue)")
            return
        }
        if operation == .cut { lastCutDispatch = now } else { lastCopyDispatch = now }
        NSLog("[FileFluss] captureFileClipboard op=\(operation.rawValue) activePanel=\(activePanel) isCloud=\(isActivePanelCloud)")
        // Local panel — selection has real file URLs.
        if cloudAccountId(for: activePanel) == nil {
            // Except inside an archive, where the rows are entries with no
            // files behind them yet. Putting those paths on the system
            // pasteboard would hand Finder somewhere that doesn't exist;
            // "Extract to … Panel" and dragging are the ways out of an
            // archive.
            guard !activeFileManager.isBrowsingArchive else { return }
            let urls = activeFileManager.selectedItems.map(\.url)
            guard !urls.isEmpty else { return }
            fileClipboard = FileClipboardSnapshot(urls: urls, operation: operation)
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(urls as [NSURL])
            return
        }
        // Cloud panel — only support cut/copy within FileFluss for now;
        // pasteboard would have no useful URL representation.
        guard let accountId = cloudAccountId(for: activePanel) else { return }
        let vm = cloudFileManager(for: accountId, side: activePanel)
        // Entries inside an archive aren't paths the provider knows, so a
        // paste would try to download something that doesn't exist.
        guard !vm.isBrowsingArchive, !vm.selectedItems.isEmpty else { return }
        // Wrap paths in URLs with a custom scheme so paste can decode them.
        let urls: [URL] = vm.selectedItems.compactMap { item in
            var components = URLComponents()
            components.scheme = "filefluss-cloud"
            components.host = accountId.uuidString
            components.path = item.path.hasPrefix("/") ? item.path : "/" + item.path
            return components.url
        }
        guard !urls.isEmpty else { return }
        fileClipboard = FileClipboardSnapshot(urls: urls, operation: operation)
    }

    func pasteFileClipboard() async {
        // Debounce duplicate deliveries from menu + responder chain — same
        // root cause as `captureFileClipboard`, but the consequences here
        // were the visible "Items (2) / 50% Done" duplicate-transfer bug
        // because two paste tasks were spawned for one ⌘V keystroke.
        let now = Date()
        if now.timeIntervalSince(lastPasteDispatch) < Self.dispatchDebounceWindow {
            NSLog("[FileFluss] pasteFileClipboard debounced")
            return
        }
        lastPasteDispatch = now

        NSLog("[FileFluss] pasteFileClipboard activePanel=\(activePanel) hasClipboard=\(fileClipboard != nil)")
        // Secondary guard: a *third* paste before the first one's tasks
        // settle would otherwise double-process the same clipboard.
        guard !isPasteInProgress else {
            NSLog("[FileFluss] pasteFileClipboard ignored: paste already in flight")
            return
        }
        // An archive is read-only: there is nowhere in it to paste into.
        if let accountId = cloudAccountId(for: activePanel) {
            guard !cloudFileManager(for: accountId, side: activePanel).isBrowsingArchive else { return }
        } else {
            guard !activeFileManager.isBrowsingArchive else { return }
        }
        isPasteInProgress = true
        defer { isPasteInProgress = false }
        // Prefer the in-app clipboard (preserves cut state). If empty, fall
        // back to the system pasteboard so files copied from Finder paste in.
        let snapshot: FileClipboardSnapshot
        if let local = fileClipboard {
            snapshot = local
        } else if let pbUrls = NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL],
                  !pbUrls.isEmpty {
            snapshot = FileClipboardSnapshot(urls: pbUrls, operation: .copy)
        } else {
            return
        }

        let isCut = snapshot.operation == .cut
        let localURLs = snapshot.urls.filter { $0.isFileURL }
        let cloudURLs = snapshot.urls.filter { $0.scheme == "filefluss-cloud" }

        // Clear the cut clipboard NOW (before the async work) so a second
        // Cmd+V on the way doesn't accidentally cut the same files again
        // after the first paste finishes deleting the originals.
        if isCut { fileClipboard = nil }

        // Destination — active panel.
        if let destAccountId = cloudAccountId(for: activePanel) {
            // Pasting into cloud panel.
            let destVM = cloudFileManager(for: destAccountId, side: activePanel)
            let leftFM = leftFileManager
            let rightFM = rightFileManager
            if !localURLs.isEmpty {
                await gateTransfer(
                    destAccountId: destAccountId, destLocalDir: nil,
                    localSources: localURLs, isMove: isCut, verb: isCut ? "Move" : "Upload"
                ) {
                    let transfer = TransferProgress(operation: isCut ? "Moving" : "Uploading", totalItems: localURLs.count)
                    self.addTransfer(transfer, panel: self.activePanel)
                    transfer.task = Task { [destVM] in
                        await destVM.uploadFiles(from: localURLs, progress: transfer)
                        if isCut {
                            // Only the files that actually uploaded. Deleting
                            // is permanent (no Trash), and a batch can end
                            // with failures, with items skipped in the
                            // conflict dialog, or cancelled part-way.
                            let landed = transfer.succeededNames
                            for url in localURLs where landed.contains(url.lastPathComponent) {
                                try? await FileSystemService.shared.deleteItem(at: url)
                            }
                            // Refresh whichever local panel(s) held the source.
                            await leftFM.refresh()
                            await rightFM.refresh()
                        }
                        await destVM.refresh()
                    }
                }
            }
            // Cloud-to-cloud paste — uses raw provider methods so the
            // single TransferProgress is the only place item counts /
            // bytes are recorded. Going through the VM `downloadItems` +
            // `uploadFiles` would double-write item results (the screen
            // bug where the same filename appeared twice and progress
            // showed 50% after completion).
            if !cloudURLs.isEmpty {
                var byAccount: [UUID: [(remotePath: String, name: String)]] = [:]
                for url in cloudURLs {
                    guard let host = url.host,
                          let sourceAccountId = UUID(uuidString: host) else { continue }
                    let remotePath = url.path
                    let name = (remotePath as NSString).lastPathComponent
                    byAccount[sourceAccountId, default: []].append((remotePath, name))
                }
                for (sourceAccountId, sourceItems) in byAccount {
                    let destAccount = destAccountId
                    let panelForRefresh = activePanel
                    let isCutCopy = isCut
                    Task { @MainActor in
                        await self.runCloudToCloudPaste(
                            sourceAccountId: sourceAccountId,
                            destAccountId: destAccount,
                            destPath: destVM.currentPath,
                            sourceItems: sourceItems,
                            isCut: isCutCopy,
                            destPanel: panelForRefresh
                        )
                    }
                }
            }
        } else {
            // Pasting into local panel.
            let destFM = activeFileManager
            if !localURLs.isEmpty {
                let destDir = destFM.currentDirectory
                await gateTransfer(
                    destAccountId: nil, destLocalDir: destDir,
                    localSources: localURLs, isMove: isCut, verb: isCut ? "Move" : "Copy"
                ) {
                    let transfer = TransferProgress(operation: isCut ? "Moving" : "Copying", totalItems: localURLs.count)
                    self.addTransfer(transfer, panel: self.activePanel)
                    transfer.task = Task { [destFM] in
                        if isCut {
                            await destFM.performMove(items: localURLs.map { FileItem(url: $0) }, to: destDir, progress: transfer)
                        } else {
                            await destFM.performCopy(items: localURLs.map { FileItem(url: $0) }, to: destDir, progress: transfer)
                        }
                        await destFM.refresh()
                    }
                }
            }
            // Cloud-to-local paste: group by account so each account uses
            // its own VM, and use the VM's batch downloadItems.
            if !cloudURLs.isEmpty {
                var byAccount: [UUID: [CloudFileItem]] = [:]
                for url in cloudURLs {
                    guard let host = url.host, let accountId = UUID(uuidString: host) else { continue }
                    let remotePath = url.path
                    let item = CloudFileItem(
                        id: remotePath,
                        name: (remotePath as NSString).lastPathComponent,
                        path: remotePath,
                        isDirectory: false,
                        size: 0,
                        modificationDate: Date(),
                        checksum: nil
                    )
                    byAccount[accountId, default: []].append(item)
                }
                for (accountId, items) in byAccount {
                    let sourceVM = cloudFileManager(for: accountId, side: activePanel)
                    let transfer = TransferProgress(operation: isCut ? "Moving" : "Downloading", totalItems: items.count)
                    addTransfer(transfer, panel: activePanel)
                    let destDir = destFM.currentDirectory
                    transfer.task = Task { [sourceVM, destFM] in
                        guard let items = await self.resolvedCloudItems(items, accountId: accountId, transfer: transfer) else { return }
                        await sourceVM.downloadItems(items, to: destDir, progress: transfer)
                        if isCut {
                            // Delete only what actually downloaded. A batch
                            // can end with failures, with items skipped in
                            // the conflict dialog, or cancelled part-way —
                            // deleting the lot would destroy files that were
                            // never copied anywhere.
                            let landed = transfer.succeededNames
                            let transferred = items.filter { landed.contains($0.name) }
                            if !transferred.isEmpty {
                                await sourceVM.deleteItems(transferred)
                                await sourceVM.refresh()
                            }
                        }
                        await destFM.refresh()
                    }
                }
            }
        }
    }

    /// Refreshes every cloud VM that's currently bound to a given account
    /// id, on both panel sides. Used after copy/cut so whichever panel(s)
    /// happen to be displaying the source or destination see the change
    /// immediately — without this, refreshing only one side leaves the
    /// other (often the user's *source* panel) showing stale rows.
    @MainActor
    func refreshCloudPanels(forAccount accountId: UUID) async {
        for side in [PanelSide.left, .right] {
            let key = CloudFMKey(accountId: accountId, side: side)
            if let vm = cloudFileManagers[key] {
                await vm.refresh()
            }
        }
    }

    /// Performs a robust cloud→cloud transfer for one source account.
    /// Routes through the VM methods (`downloadItems` + `uploadFiles`) with
    /// a pre-flight conflict check so the "already exists" dialog appears
    /// (matching the drag-and-drop UX). `downloadItems` skips recordSuccess
    /// in cloud-to-cloud mode so each file is recorded exactly once
    /// (during upload). On cut, source items are removed only after their
    /// upload landed cleanly so a partial failure never silently destroys
    /// data.
    @MainActor
    /// Also called from `AppState+Transfer`, which is why this is not private.
    func runCloudToCloudPaste(
        sourceAccountId: UUID,
        destAccountId: UUID,
        destPath: String,
        sourceItems: [(remotePath: String, name: String)],
        isCut: Bool,
        destPanel: PanelSide
    ) async {
        guard let sourceProvider = await SyncEngine.shared.provider(for: sourceAccountId),
              let destProvider = await SyncEngine.shared.provider(for: destAccountId) else {
            return
        }
        let sourceVM = cloudFileManager(for: sourceAccountId, side: destPanel)
        let destVM = cloudFileManager(for: destAccountId, side: destPanel)

        // Add the transfer entry up-front so the panel shows immediate
        // feedback. The preflight calls below (per-item metadata fetch,
        // destination listing, conflict dialog) can take several seconds
        // against high-latency clouds — the drag-and-drop path adds its
        // progress entry before doing the same work, so do the same here
        // for ⌘C / ⌘V to match. Item count and expected bytes get refined
        // once we know which items are actually being transferred.
        let transfer = TransferProgress(operation: isCut ? "Moving" : "Copying",
                                        totalItems: sourceItems.count)
        transfer.isCloudToCloud = true
        addTransfer(transfer, panel: destPanel)

        // Fetch metadata for proper sizes (so the pre-flight dialog has
        // real numbers to display, and the progress bar can show
        // meaningful percentages).
        let clipboardItems = sourceItems.map { src in
            CloudFileItem(id: src.remotePath, name: src.name, path: src.remotePath, isDirectory: false,
                          size: 0, modificationDate: Date(), checksum: nil)
        }
        guard let cloudItems = await resolvedCloudItems(clipboardItems, accountId: sourceAccountId, transfer: transfer) else { return }

        // The raw transfer below handles single files. A folder needs its
        // contents walked, which the panel-to-panel path already does.
        if cloudItems.contains(where: \.isDirectory) {
            transfer.task = Task {
                await CloudFileListView.cloudToCloudTransfer(
                    items: cloudItems, from: sourceVM, to: destVM,
                    targetSubfolderPath: destPath, progress: transfer, deleteFromSource: isCut
                )
                await destVM.refresh()
            }
            return
        }

        // List the destination directory if it differs from the VM's
        // current path — `preFlightConflictCheck` compares against
        // `destVM.items` by default, which is only the active folder.
        let targetExistingItems: [CloudFileItem]
        if destPath == destVM.currentPath {
            targetExistingItems = destVM.items
        } else {
            do {
                targetExistingItems = try await destProvider.listDirectory(at: destPath)
            } catch {
                // Not knowing what's there isn't the same as nothing being
                // there: going on would overwrite without asking.
                transfer.failAll(cloudItems.map(\.name), error: L10n.format("Couldn't check the destination for items with the same name: %@", error.localizedDescription))
                return
            }
        }

        // Show the "already exists" dialog for any colliding names. This
        // is the same primitive the drag-and-drop path uses, so the UX
        // matches between drop-paste and ⌘C / ⌘V paste.
        let resolutions = await destVM.preFlightConflictCheck(
            sourceItems: cloudItems,
            against: targetExistingItems
        )
        let resolutionByName = Dictionary(
            resolutions.map { ($0.0.name, $0.1) },
            uniquingKeysWith: { _, last in last }
        )
        let toTransfer = resolutions.filter { $0.1 != .skip }.map(\.0)
        guard !toTransfer.isEmpty else {
            // All items were skipped — mark the transfer complete so the
            // entry doesn't sit at 0% forever.
            for (item, _) in resolutions {
                transfer.recordSkip(item.name)
            }
            transfer.isComplete = true
            transfer.endTime = Date()
            return
        }
        let expectedTotal = toTransfer.reduce(Int64(0)) { $0 + $1.size }

        transfer.totalFiles = toTransfer.count
        transfer.expectedBytesDownload = expectedTotal
        transfer.expectedBytesUpload = expectedTotal

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("filefluss-paste-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let existingNames = Set(targetExistingItems.map(\.name))

        let task = Task.detached(priority: .userInitiated) {
            await MainActor.run {
                transfer.currentPhase = .downloading
                transfer.downloadStartTime = Date()
            }

            var successfulSources: [(path: String, name: String)] = []
            for item in toTransfer {
                if Task.isCancelled { break }
                await MainActor.run { transfer.beginFile(item.name, size: item.size) }

                guard let tempURL = try? SafeLocalPath.destination(for: item.name, in: tempDir) else {
                    await MainActor.run {
                        transfer.recordFailure(item.name, error: L10n.text("Unsafe file name from the server — transfer refused."))
                        transfer.completedItems += 1
                    }
                    continue
                }
                try? FileManager.default.removeItem(at: tempURL)

                // --- Download phase
                let bytesBeforeDownload = await MainActor.run { transfer.downloadBytes }
                do {
                    try await sourceProvider.downloadFile(
                        remotePath: item.path,
                        to: tempURL,
                        onBytes: { bytes in
                            Task { @MainActor in transfer.addDownloadBytes(bytes) }
                        }
                    )
                    // Stamp the staged temp file with the source's
                    // modification date. Some providers (e.g. NextCloud
                    // via X-OC-Mtime) preserve the local file's mtime at
                    // upload time — so propagating it here keeps the
                    // source's "Date Modified" through the round-trip.
                    try? FileManager.default.setAttributes(
                        [.modificationDate: item.modificationDate],
                        ofItemAtPath: tempURL.path
                    )
                    // The item's tags ride on the staged file, and are
                    // read off it again once it has been uploaded.
                    await TagTransfer.downloaded(
                        fromAccount: sourceAccountId,
                        providerType: sourceProvider.providerType,
                        remotePath: item.path,
                        to: tempURL
                    )
                } catch {
                    await MainActor.run {
                        transfer.recordFailure(item.name, error: L10n.format("Download failed: %@", error.localizedDescription))
                        transfer.completedItems += 1
                    }
                    continue
                }
                await MainActor.run {
                    let streamed = transfer.downloadBytes - bytesBeforeDownload
                    if streamed < item.size {
                        transfer.addDownloadBytes(item.size - streamed)
                    }
                    transfer.totalBytes += item.size
                }

                // --- Upload phase
                await MainActor.run {
                    transfer.currentPhase = .uploading
                    if transfer.uploadStartTime == nil { transfer.uploadStartTime = Date() }
                }
                // For .keepBoth, mint a non-clashing destination name.
                let destName: String
                if resolutionByName[item.name] == .keepBoth {
                    destName = await MainActor.run {
                        CloudFileManagerViewModel.uniqueCloudName(
                            for: item.name,
                            existing: existingNames
                        )
                    }
                } else {
                    destName = item.name
                }
                let dstPath: String = {
                    let root = destPath.hasSuffix("/") ? String(destPath.dropLast()) : destPath
                    if root.isEmpty { return "/" + destName }
                    return root + "/" + destName
                }()
                let bytesBeforeUpload = await MainActor.run { transfer.uploadBytes }
                // .replace goes through `replacingItem`, so the existing item
                // stays until this upload has finished.
                let existingToReplace = resolutionByName[item.name] == .replace
                    ? targetExistingItems.first(where: { $0.name == item.name })
                    : nil
                do {
                    let upload: (String) async throws -> Void = { path in
                        try await destProvider.uploadFile(
                            from: tempURL,
                            to: path,
                            onBytes: { bytes in
                                Task { @MainActor in transfer.addUploadBytes(bytes) }
                            }
                        )
                        // Preserve the source's modification date on the
                        // destination so Finder-style mtime semantics hold:
                        // a copy/move shouldn't change "Date Modified" — only
                        // a content edit should. Best-effort; unsupported
                        // providers no-op via the protocol default.
                        try? await destProvider.setModificationDate(
                            at: path,
                            to: item.modificationDate
                        )
                    }
                    if let existingToReplace {
                        try await destProvider.replacingItem(at: existingToReplace.path, using: upload)
                    } else {
                        try await upload(dstPath)
                    }
                    await TagTransfer.uploaded(
                        from: tempURL,
                        toAccount: destAccountId,
                        providerType: destProvider.providerType,
                        remotePath: dstPath
                    )
                    await MainActor.run {
                        let streamed = transfer.uploadBytes - bytesBeforeUpload
                        if streamed < item.size {
                            transfer.addUploadBytes(item.size - streamed)
                        }
                        transfer.recordSuccess(item.name)
                        transfer.transferredFileNames.append(item.name)
                        transfer.completedItems += 1
                    }
                    successfulSources.append((item.path, item.name))
                } catch {
                    await MainActor.run {
                        transfer.recordFailure(item.name, error: L10n.format("Upload failed: %@", error.localizedDescription))
                        transfer.completedItems += 1
                    }
                }
                try? FileManager.default.removeItem(at: tempURL)

                await MainActor.run { transfer.currentPhase = .downloading }
            }

            try? FileManager.default.removeItem(at: tempDir)

            // --- Delete originals (cut only, only the ones that uploaded)
            if isCut && !successfulSources.isEmpty {
                let items = successfulSources.map { src in
                    CloudFileItem(
                        id: src.path,
                        name: src.name,
                        path: src.path,
                        isDirectory: false,
                        size: 0,
                        modificationDate: Date(),
                        checksum: nil
                    )
                }
                await sourceVM.deleteItems(items)
            }

            await MainActor.run {
                transfer.downloadEndTime = transfer.downloadEndTime ?? Date()
                transfer.uploadEndTime = Date()
                transfer.isComplete = true
                transfer.endTime = Date()
            }

            await self.refreshCloudPanels(forAccount: sourceAccountId)
            if destAccountId != sourceAccountId {
                await self.refreshCloudPanels(forAccount: destAccountId)
            }
        }
        transfer.task = task
    }

    // MARK: - Go to Folder

    /// Counts "Go to Folder" requests, so a slow answer for an older one is
    /// dropped.
    @ObservationIgnored private var goToFolderAttempt = 0

    /// Resolves a user-typed path and navigates the active panel there.
    /// Cloud panels stay in the cloud (path is interpreted as a remote path
    /// rooted at "/"). Local panels — including external drives, which are
    /// just local mount points — expand `~` and resolve relative paths
    /// against the panel's current directory.
    func goToFolder(_ rawPath: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        // Cloud panel: navigate the cloud VM along the (remote) path.
        if let accountId = cloudAccountId(for: activePanel) {
            let vm = cloudFileManager(for: accountId, side: activePanel)
            let target: String
            if trimmed.hasPrefix("/") {
                target = trimmed
            } else {
                // Treat as relative to the cloud VM's current path.
                let base = vm.currentPath.hasSuffix("/") ? vm.currentPath : vm.currentPath + "/"
                target = base + trimmed
            }
            if case .cloudAccount(let account) = sidebarSelection(for: activePanel),
               target == (account.rootPath.isEmpty ? "/" : account.rootPath) {
                // Already at root — leave sidebar selection as-is.
            } else {
                setSidebarSelection(.cloudFolder(accountId: accountId, path: target), for: activePanel)
            }
            Task { await vm.navigateTo(target) }
            return
        }

        // Local panel (or external drive mount).
        let expanded = (trimmed as NSString).expandingTildeInPath
        var resolved = expanded
        if !resolved.hasPrefix("/") {
            let base = activeFileManager.currentDirectory.path
            resolved = (base as NSString).appendingPathComponent(resolved)
        }
        let url = URL(fileURLWithPath: resolved)
        // The check runs off the main thread: on a share whose server is
        // gone, `fileExists` waits for the network to time out, and on main
        // that froze the whole app. The panel is the one that was active
        // when the path was entered.
        let panel = activePanel
        goToFolderAttempt += 1
        let attempt = goToFolderAttempt
        let from = fileManager(for: panel).currentDirectory
        Task {
            let isFolder = await Task.detached(priority: .userInitiated) {
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }.value
            // Another path was entered, or the panel moved on, while the
            // disk was answering: this answer is no longer wanted.
            guard isFolder,
                  attempt == goToFolderAttempt,
                  fileManager(for: panel).currentDirectory == from else { return }
            setSidebarSelection(.location(url), for: panel)
            await fileManager(for: panel).navigateTo(url)
        }
    }

    // MARK: - Startup locations (issue #49)

    /// Opens each panel where the startup setting says it should be.
    ///
    /// Split in two phases on purpose: a local folder is available the
    /// instant the app starts, while a cloud panel needs its account back
    /// first. Making the local case wait for the network would mean staring
    /// at the home folder for as long as reconnecting takes — which, with a
    /// dozen accounts, is seconds.
    private func restoreStartupLocations(cloudOnly: Bool) {
        let locations = PanelStartupState.startupLocations()
        guard locations.left != nil || locations.right != nil else { return }
        let connected = Set(syncManager.accounts.filter(\.isConnected).map(\.id))

        for (side, location) in [(PanelSide.left, locations.left), (PanelSide.right, locations.right)] {
            guard let location else { continue }
            guard location.isCloud == cloudOnly else { continue }
            guard PanelStartupState.isUsable(location, connectedAccountIDs: connected) else { continue }
            open(location, on: side)
        }
    }

    private func open(_ location: PanelLocation, on side: PanelSide) {
        switch location {
        case .local(let path):
            let url = URL(fileURLWithPath: path, isDirectory: true)
            setSidebarSelection(.location(url), for: side)
            Task { await fileManager(for: side).navigateTo(url) }
        case .cloud(let accountId, let path):
            guard let account = syncManager.accountFor(id: accountId) else { return }
            // Selecting an account row is itself a navigation: the sidebar
            // watches the selection and sends that panel to the account's
            // root. Announce where this panel is really going first, so that
            // navigation goes to the saved folder instead of racing this one
            // to a different answer (issue #60 — the panel came back at /).
            pendingCloudOpen[side] = PendingCloudOpen(accountId: accountId, path: path)
            setSidebarSelection(.cloudAccount(account), for: side)
            Task {
                let vm = cloudFileManager(for: accountId, side: side)
                await vm.navigateTo(path)
            }
        }
    }

    /// Where a panel currently is, for storing. Nil for panels showing
    /// something there is no sense in restoring — an offline source, the
    /// favourites list.
    func currentLocation(for side: PanelSide) -> PanelLocation? {
        if let accountId = cloudAccountId(for: side) {
            let vm = cloudFileManager(for: accountId, side: side)
            return .cloud(accountId: accountId, path: vm.currentPath)
        }
        switch sidebarSelection(for: side) {
        case .location, .home, .drive, .none:
            let panel = fileManager(for: side)
            // A panel inside an archive is recorded as the folder the
            // archive sits in: the path it is showing is a virtual one, and
            // `PanelStartupState` would reject it at launch for not being a
            // directory and send the panel home instead.
            if let archive = panel.archiveSession?.archiveURL {
                return .local(path: archive.deletingLastPathComponent().path)
            }
            return .local(path: panel.currentDirectory.path)
        default:
            return nil
        }
    }

    /// Called as the app quits. Recording here rather than on every
    /// navigation keeps the write to once per session — the value is only
    /// ever read at launch.
    func recordSessionLocations() {
        guard PanelStartupState.mode == .lastSession else { return }
        PanelStartupState.recordSession(
            left: currentLocation(for: .left),
            right: currentLocation(for: .right)
        )
    }

    private func indexActiveSource() {
        // Drive case: active panel is on .drive() and mounted.
        if case .drive(let driveId) = sidebarSelection(for: activePanel),
           let drive = driveMonitor.drives.first(where: { $0.id == driveId }),
           let mount = driveMonitor.mountURL(for: driveId) {
            indexingService.indexDrive(drive, mountURL: mount)
            return
        }
        // Cloud case: active panel is on a connected cloud account.
        if let id = cloudAccountId(for: activePanel),
           let account = syncManager.accountFor(id: id),
           account.isConnected {
            indexingService.indexCloudAccount(account)
        }
    }

    private static func runCacheMaintenanceIfEnabled() async {
        let defaults = UserDefaults.standard
        // Default ON if the key has never been written.
        let enabled = defaults.object(forKey: "cacheAutoManage") as? Bool ?? true
        guard enabled else {
            await CacheManager.shared.refreshSize()
            return
        }
        let days = (defaults.object(forKey: "cacheAutoDeleteDays") as? Int) ?? CacheManager.defaultAutoDeleteDays
        let sizeMB = (defaults.object(forKey: "cacheMaxSizeMB") as? Int) ?? CacheManager.defaultMaxSizeMB
        await CacheManager.shared.runAutoMaintenance(maxAgeDays: days, maxSizeMB: sizeMB)
    }

    init() {
        // Before the panels list anything: a tag Finder gave reads as grey
        // unless its colour can be told from its name, renamed or not.
        FinderTags.registerSystemNames(SystemTagNames.standard)
        self.leftFileManager = FileManagerViewModel()
        self.rightFileManager = FileManagerViewModel()
        self.syncManager = SyncViewModel()
        loadFavorites()

        NotificationCenter.default.addObserver(
            forName: .cloudAccountNeedsReAuthentication, object: nil, queue: .main
        ) { [weak self] note in
            // Read the id out before hopping isolation: the Notification
            // itself isn't Sendable, a UUID is.
            let accountId = note.userInfo?["accountId"] as? UUID
            MainActor.assumeIsolated {
                guard let self, let accountId else { return }
                self.syncManager.markNeedsReAuthentication(accountId: accountId)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .cloudAccountSignInWorks, object: nil, queue: .main
        ) { [weak self] note in
            let accountId = note.userInfo?["accountId"] as? UUID
            MainActor.assumeIsolated {
                guard let self, let accountId else { return }
                self.syncManager.markSignInWorks(accountId: accountId)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .indexingDidFinish, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { @MainActor in
                    await self.refreshIndexInfo()
                }
            }
        }

        setupCommandHandlers()

        // Local folders first, before any network work.
        restoreStartupLocations(cloudOnly: false)

        Task {
            // Warm the index up front. It opens itself on first use now, so
            // nothing depends on this — it used to be the only open, and it
            // sat behind the reconnect below, where a slow or failed
            // reconnect left every index write in the session writing into
            // a handle that was never opened.
            do {
                try await SearchIndex.shared.open()
            } catch {
                SupportLogger.shared.log(
                    "Could not open the search index at launch: \(error.localizedDescription)",
                    category: "Indexing",
                    level: .error
                )
            }
            await syncManager.reconnectSavedAccounts()
            // Drop orphan indexed_sources rows from prior account incarnations
            // (remove-then-re-add cycles in earlier builds left behind rows
            // keyed by the old account UUID). Runs on every launch — cheap
            // when there are no orphans.
            let liveIds = Set(syncManager.accounts.map(\.id))
            await SearchIndex.shared.purgeOrphanCloudSources(keepAccountIds: liveIds)
            await refreshIndexInfo()
            await Self.runCacheMaintenanceIfEnabled()
            // Cloud panels only: the accounts are back by now. A location
            // that is no longer usable falls back to the home folder rather
            // than erroring at launch.
            restoreStartupLocations(cloudOnly: true)
        }
    }
}

/// A single sidebar favorite — either a local folder or a cloud folder.
/// Both kinds live in the same per-panel array so the user can reorder
/// them, rename them, or remove them uniformly.
struct SidebarFavorite: Identifiable, Hashable, Codable {
    enum Kind: String, Codable, Hashable {
        case localPath
        case cloudFolder
    }

    var id: UUID
    var kind: Kind
    var displayName: String
    var icon: String

    // Set when kind == .localPath
    var url: URL?

    // Set when kind == .cloudFolder
    var accountId: UUID?
    var cloudPath: String?
    var providerType: CloudProviderType?

    init(
        id: UUID = UUID(),
        kind: Kind,
        displayName: String,
        icon: String,
        url: URL? = nil,
        accountId: UUID? = nil,
        cloudPath: String? = nil,
        providerType: CloudProviderType? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.icon = icon
        self.url = url
        self.accountId = accountId
        self.cloudPath = cloudPath
        self.providerType = providerType
    }

    static func local(name: String, icon: String, url: URL) -> SidebarFavorite {
        SidebarFavorite(kind: .localPath, displayName: name, icon: icon, url: url)
    }

    static func cloud(name: String, accountId: UUID, path: String, providerType: CloudProviderType) -> SidebarFavorite {
        // Default the favorite's icon to the provider's own logo (e.g.
        // the Dropbox / Google Drive mark) when one is shipped in the
        // asset catalog. Falls back to the generic SF Symbol cloud only
        // for providers without a branded logo asset.
        let icon: String
        if let asset = providerType.logoAssetName {
            icon = .favoriteAssetIcon(asset)
        } else {
            icon = "cloud.fill"
        }
        return SidebarFavorite(
            kind: .cloudFolder,
            displayName: name,
            icon: icon,
            accountId: accountId,
            cloudPath: path,
            providerType: providerType
        )
    }

    /// The system defaults seeded into both panels on first run. These
    /// are ordinary entries — users can reorder, rename, or remove them.
    static func defaultLocalFavorites() -> [SidebarFavorite] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            .local(name: L10n.text("Home"), icon: "house", url: home),
            // macOS names these folders in the user's language itself
            // ("Schreibtisch", "文稿"), so ask it rather than translating.
            .local(name: systemName(home.appendingPathComponent("Desktop")), icon: "menubar.dock.rectangle", url: home.appendingPathComponent("Desktop")),
            .local(name: systemName(home.appendingPathComponent("Documents")), icon: "doc", url: home.appendingPathComponent("Documents")),
            .local(name: systemName(home.appendingPathComponent("Downloads")), icon: "arrow.down.circle", url: home.appendingPathComponent("Downloads")),
            .local(name: systemName(home.appendingPathComponent("Pictures")), icon: "photo", url: home.appendingPathComponent("Pictures")),
            .local(name: systemName(home.appendingPathComponent("Music")), icon: "music.note", url: home.appendingPathComponent("Music")),
        ]
    }

    private static func systemName(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path)
    }
}

struct FolderSizeEntry: Identifiable {
    let id = UUID()
    let url: URL?
    let cloudPath: String?
    let accountId: UUID?
    var size: Int64?
    var isCalculating: Bool = true

    init(url: URL) {
        self.url = url
        self.cloudPath = nil
        self.accountId = nil
    }

    init(cloudPath: String, accountId: UUID, name: String) {
        self.url = nil
        self.cloudPath = cloudPath
        self.accountId = accountId
        self._name = name
    }

    private var _name: String?

    var name: String { _name ?? url?.lastPathComponent ?? L10n.text("Unknown") }

    var formattedSize: String {
        guard let size else { return "Calculating…" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

struct TransferItemResult: Identifiable, Hashable {
    enum Status: Hashable { case succeeded, failed, skipped, cancelled }

    let id = UUID()
    let name: String
    let status: Status
    let errorMessage: String?
}

/// Collects byte deltas off the main actor so a transfer can be measured
/// without paying for a main-actor hop per network chunk.
///
/// `onBytes` fires once per chunk — thousands of times a second on a fast
/// link — and each call used to spawn a `Task` onto the main actor just to
/// add a number. The transfer drains this a few times a second instead,
/// which is as often as any of it can be read.
final class TransferByteInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var download: Int64 = 0
    private var upload: Int64 = 0
    private var files = 0
    private var lastFileName = ""

    func addDownload(_ bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock(); download += bytes; lock.unlock()
    }

    func addUpload(_ bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock(); upload += bytes; lock.unlock()
    }

    func drain() -> (download: Int64, upload: Int64) {
        lock.lock()
        defer { download = 0; upload = 0; lock.unlock() }
        return (download, upload)
    }

    /// A file a helper tool has just finished with. `zip` reports one line
    /// per file, which is the same problem as the byte deltas above: it
    /// arrives off the main actor, and far more often than the display can
    /// use.
    func addFile(named name: String) {
        lock.lock(); files += 1; lastFileName = name; lock.unlock()
    }

    func drainFiles() -> (count: Int, lastName: String?) {
        lock.lock()
        defer { files = 0; lastFileName = ""; lock.unlock() }
        return (files, lastFileName.isEmpty ? nil : lastFileName)
    }
}

/// A transfer together with the panel it belongs to. Needed because the
/// toolbar's list mixes both panels and still has to tell the sidebar-side
/// row which panel to remove a finished transfer from.
struct PanelTransfer: Identifiable {
    let panel: PanelSide
    let transfer: TransferProgress
    /// Copied at construction rather than read through `transfer`, which is
    /// main-actor isolated — `Identifiable` has to be satisfiable from
    /// anywhere.
    let id: UUID

    @MainActor
    init(panel: PanelSide, transfer: TransferProgress) {
        self.panel = panel
        self.transfer = transfer
        self.id = transfer.id
    }
}

@Observable @MainActor
final class TransferProgress: Identifiable {
    let id = UUID()
    let operation: String  // "Copying", "Moving", "Downloading"
    let totalItems: Int
    var completedItems: Int = 0
    var totalFiles: Int = 0 // actual file count discovered during recursive traversal
    var currentFileName: String = ""
    var isComplete: Bool = false {
        didSet {
            if isComplete, let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        }
    }
    /// Keeps the Mac from idling to sleep while this runs, and macOS from
    /// throttling the app in the background.
    private var activity: NSObjectProtocol?
    /// Set when the entire transfer fails before any per-item work could be
    /// done (e.g. provider unavailable). For per-item failures during the
    /// loop, use `itemResults` instead.
    var errorMessage: String?
    /// Per-item outcomes (one entry per top-level item attempted).
    var itemResults: [TransferItemResult] = []
    var transferredFileNames: [String] = []
    var totalBytes: Int64 = 0
    let startTime = Date()
    var endTime: Date?

    func recordSuccess(_ name: String) {
        itemResults.append(TransferItemResult(name: name, status: .succeeded, errorMessage: nil))
    }

    func recordFailure(_ name: String, error: String) {
        itemResults.append(TransferItemResult(name: name, status: .failed, errorMessage: error))
    }

    func recordSkip(_ name: String) {
        itemResults.append(TransferItemResult(name: name, status: .skipped, errorMessage: nil))
    }

    var successCount: Int { itemResults.lazy.filter { $0.status == .succeeded }.count }
    var failureCount: Int { itemResults.lazy.filter { $0.status == .failed }.count }
    var skippedCount: Int { itemResults.lazy.filter { $0.status == .skipped }.count }

    /// True when the transfer ended with at least one item failing. Reflects
    /// both fatal `errorMessage` failures and per-item failures recorded via
    /// `recordFailure`.
    var hasErrors: Bool { errorMessage != nil || failureCount > 0 }

    /// Names of the top-level items that actually made it. The only safe
    /// basis for deleting a source after a move: a batch can end with
    /// failures, skips *or* a cancellation, and in each case some sources
    /// were never transferred.
    var succeededNames: Set<String> {
        var succeeded: Set<String> = []
        var incomplete: Set<String> = []
        for result in itemResults {
            if result.status == .succeeded {
                succeeded.insert(result.name)
            } else {
                incomplete.insert(result.name)
            }
        }
        // An item can be recorded twice, once per phase of a transfer between
        // two accounts. One that failed anywhere didn't make it.
        return succeeded.subtracting(incomplete)
    }

    /// Ends a batch that couldn't start at all.
    func failAll(_ names: [String], error: String) {
        for name in names { recordFailure(name, error: error) }
        endTime = Date()
        isComplete = true
    }

    /// True only when every attempted item succeeded and nothing was
    /// skipped or cancelled. `hasErrors` alone is not enough — it counts
    /// neither skips nor cancellation, and treating those as success is how
    /// a "move" deletes files it never copied.
    var completedCleanly: Bool {
        !hasErrors && !isCancelled && skippedCount == 0
    }

    // Byte-weighted progress
    /// Expected bytes for the download phase (local→cloud uploads: 0; cloud→cloud: source bytes).
    var expectedBytesDownload: Int64 = 0
    /// Expected bytes for the upload phase (cloud→local downloads: 0; cloud→cloud: source bytes).
    var expectedBytesUpload: Int64 = 0
    /// Expected bytes for a single-phase transfer (download OR upload).
    var expectedBytesSingle: Int64 = 0

    /// Task running this transfer, set by the caller after `Task { ... }` is created.
    /// Call `cancel()` to request cancellation.
    var task: Task<Void, Never>?
    var isCancelled: Bool = false

    func cancel() {
        isCancelled = true
        task?.cancel()
        liveBytesPerSecond = nil
    }

    // Cloud-to-cloud phase tracking
    var isCloudToCloud: Bool = false
    var currentPhase: TransferPhase = .downloading
    var downloadBytes: Int64 = 0
    var uploadBytes: Int64 = 0
    var downloadStartTime: Date?
    var downloadEndTime: Date?
    var uploadStartTime: Date?
    var uploadEndTime: Date?

    // Transfer direction for speed display
    var isCloudDownload: Bool = false
    var isCloudUpload: Bool = false

    enum TransferPhase {
        case downloading, uploading
    }

    init(operation: String, totalItems: Int) {
        self.operation = operation
        self.totalItems = totalItems
        self.activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "File transfer"
        )
        startBytePump()
    }

    var fraction: Double {
        // A finished transfer reads its outcome, not its counters. Copying
        // an empty folder moves no bytes and no files, so every counter
        // below stays where it started however well the copy went — for a
        // cloud-to-cloud transfer that is the halfway mark between the
        // download and upload phases, which is why an empty folder arrived
        // safely and still reported 50%.
        //
        // Cancelled is deliberately not included: it stopped where it
        // stopped, and the bar should go on saying so.
        if isComplete, !isCancelled { return 1 }

        if isCloudToCloud {
            let totalExpected = expectedBytesDownload + expectedBytesUpload
            if totalExpected > 0 {
                let transferred = min(downloadBytes + uploadBytes, totalExpected)
                return Double(transferred) / Double(totalExpected)
            }
            // Fall back to file-count halves until sizes are known
            let effectiveTotal = totalFiles > 0 ? totalFiles : totalItems
            guard effectiveTotal > 0 else { return 0 }
            let half = Double(effectiveTotal)
            switch currentPhase {
            case .downloading: return Double(completedItems) / (half * 2)
            case .uploading: return (half + Double(completedItems)) / (half * 2)
            }
        }

        // Single-phase transfer — prefer byte-weighted if we have expected bytes.
        if expectedBytesSingle > 0 {
            let transferred = isCloudUpload ? uploadBytes : downloadBytes
            let clamped = min(transferred, expectedBytesSingle)
            return Double(clamped) / Double(expectedBytesSingle)
        }

        let effectiveTotal = totalFiles > 0 ? totalFiles : totalItems
        guard effectiveTotal > 0 else { return 0 }
        return Double(completedItems) / Double(effectiveTotal)
    }

    /// Percentage string for display inside the progress bar (e.g. "42%").
    var percentText: String {
        "\(Int((fraction * 100).rounded()))%"
    }

    /// Where providers post byte deltas from whatever thread they are on.
    /// Drained by the pump a few times a second (issue #50).
    @ObservationIgnored nonisolated let byteInbox = TransferByteInbox()

    /// Byte deltas land here first and are applied in batches; the display
    /// can't show more than a few updates a second anyway.
    func addDownloadBytes(_ delta: Int64) {
        guard delta > 0 else { return }
        downloadBytes += delta
        if currentFileCountsDownloads { creditCurrentFile(delta) }
    }

    func addUploadBytes(_ delta: Int64) {
        guard delta > 0 else { return }
        uploadBytes += delta
        creditCurrentFile(delta)
    }

    // MARK: - Live figures (issue #50)

    /// The file being transferred right now, and how much of it has moved.
    /// `currentFileSize` is 0 when the size isn't known ahead of time, which
    /// is how the UI knows not to draw a per-file bar.
    var currentFileSize: Int64 = 0
    var currentFileBytes: Int64 = 0
    /// Off for a transfer between two accounts, where the next files are
    /// downloading while the current one uploads: their bytes are not this
    /// file's.
    @ObservationIgnored var currentFileCountsDownloads = true
    /// What is happening to the current file, where that differs from the
    /// transfer's phase: between two accounts the next file can be coming
    /// down while the transfer as a whole is uploading. Nil: the phase says.
    var currentFilePhase: TransferPhase?

    /// Bytes per second over the last few seconds — what "current speed"
    /// means to someone watching. `averageSpeed` covers the whole transfer
    /// and never recovers from a slow start, so it can't answer "is it
    /// moving now?".
    var liveBytesPerSecond: Double?

    /// True once any byte has been reported. A local copy reports none —
    /// `FileManager.copyItem` has nothing to report — so speed and per-file
    /// progress stay hidden there rather than showing a bar that can't move.
    var hasByteReporting: Bool { downloadBytes + uploadBytes > 0 }

    private struct ByteSample {
        let time: Date
        let bytes: Int64
    }

    /// Kept out of observation: it changes on every tick and nothing reads
    /// it directly — `liveBytesPerSecond` is the published result.
    @ObservationIgnored private var samples: [ByteSample] = []
    @ObservationIgnored private var pump: Task<Void, Never>?

    /// Long enough to smooth out a chunky provider, short enough to notice a
    /// transfer slowing down.
    private static let speedWindow: TimeInterval = 4
    private static let pumpInterval = Duration.milliseconds(120)

    /// Starts a new file, resetting its byte count. Callers pass the size
    /// when they know it — `item.size` on a download, the file's own size on
    /// an upload — and 0 when they don't.
    func beginFile(_ name: String, size: Int64 = 0) {
        currentFileName = name
        currentFileSize = size
        currentFileBytes = 0
    }

    func clearCurrentFile() {
        currentFileName = ""
        currentFileSize = 0
        currentFileBytes = 0
    }

    private func creditCurrentFile(_ delta: Int64) {
        guard !currentFileName.isEmpty else { return }
        currentFileBytes += delta
    }

    /// How far through the current file, or nil when its size is unknown or
    /// nothing has been reported for it yet.
    var currentFileFraction: Double? {
        guard currentFileSize > 0, currentFileBytes > 0 else { return nil }
        return min(1, Double(currentFileBytes) / Double(currentFileSize))
    }

    /// Total bytes this transfer expects to move, counting a cloud-to-cloud
    /// transfer's two phases separately, since every byte really does travel
    /// twice.
    var expectedTotalBytes: Int64 {
        if isCloudToCloud { return expectedBytesDownload + expectedBytesUpload }
        return expectedBytesSingle
    }

    var movedBytes: Int64 { downloadBytes + uploadBytes }

    /// Seconds left at the current speed. Nil whenever that would be a guess
    /// dressed up as a number — nothing measured yet, no expected total, or
    /// the transfer already over.
    var secondsRemaining: TimeInterval? {
        guard !isComplete, !isCancelled else { return nil }
        guard let speed = liveBytesPerSecond, speed > 0 else { return nil }
        let expected = expectedTotalBytes
        guard expected > 0 else { return nil }
        let remaining = expected - movedBytes
        guard remaining > 0 else { return nil }
        return Double(remaining) / speed
    }

    private func startBytePump() {
        pump = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pumpInterval)
                // The transfer being gone is the usual way out: a released
                // TransferProgress takes its pump with it.
                guard let self else { return }
                let moved = self.flushBytes()
                if self.isComplete { return }
                // A cancelled transfer keeps draining until its last chunk
                // has landed, then stops rather than ticking forever while
                // it sits in the list waiting to be dismissed.
                if self.isCancelled, !moved { return }
            }
        }
    }

    /// Applies whatever arrived since the last tick and re-measures the
    /// speed. Runs even when nothing arrived, so a stalled transfer stops
    /// claiming the speed it had a minute ago.
    @discardableResult
    func flushBytes() -> Bool {
        let batch = byteInbox.drain()
        if batch.download > 0 { addDownloadBytes(batch.download) }
        if batch.upload > 0 { addUploadBytes(batch.upload) }

        let fileBatch = byteInbox.drainFiles()
        if fileBatch.count > 0 {
            completedItems += fileBatch.count
            if let name = fileBatch.lastName { currentFileName = name }
        }
        let didMove = batch.download + batch.upload > 0 || fileBatch.count > 0

        let now = Date()
        samples.append(ByteSample(time: now, bytes: movedBytes))
        samples.removeAll { now.timeIntervalSince($0.time) > Self.speedWindow }

        guard let first = samples.first, let last = samples.last else {
            liveBytesPerSecond = nil
            return didMove
        }
        let seconds = last.time.timeIntervalSince(first.time)
        let moved = last.bytes - first.bytes
        guard seconds >= 0.5, moved > 0 else {
            liveBytesPerSecond = nil
            return didMove
        }
        liveBytesPerSecond = Double(moved) / seconds
        return didMove
    }

    // MARK: - Live figures, as text

    private static func speedText(_ bytesPerSecond: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file) + "/s"
    }

    var liveSpeedText: String? {
        guard let liveBytesPerSecond else { return nil }
        return Self.speedText(liveBytesPerSecond)
    }

    /// "340 MB of 1,2 GB" — nil when there is no total to measure against.
    var movedOfExpectedText: String? {
        let expected = expectedTotalBytes
        guard expected > 0, hasByteReporting else { return nil }
        let moved = ByteCountFormatter.string(fromByteCount: min(movedBytes, expected), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
        return L10n.format("%@ of %@", moved, total)
    }

    var etaText: String? {
        guard let seconds = secondsRemaining else { return nil }
        return L10n.format("~%@ left", Self.durationText(seconds))
    }

    /// Rounded the way someone reads a countdown: seconds below a minute,
    /// whole minutes below an hour, hours and minutes above.
    static func durationText(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return L10n.format("%d s", max(1, Int(seconds.rounded()))) }
        if seconds < 3600 { return L10n.format("%d min", Int((seconds / 60).rounded())) }
        let hours = Int(seconds / 3600)
        let minutes = Int((seconds - Double(hours) * 3600) / 60)
        return minutes == 0 ? L10n.format("%d h", hours) : L10n.format("%d h %d min", hours, minutes)
    }

    /// The one-line summary under the progress bar: speed, how much of how
    /// much, and how long is left — each part only when it is actually
    /// known, so nothing here is ever invented.
    var liveDetailLine: String? {
        guard !isComplete else { return nil }
        var parts: [String] = []
        if let liveSpeedText { parts.append(liveSpeedText) }
        if let movedOfExpectedText { parts.append(movedOfExpectedText) }
        if let etaText { parts.append(etaText) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var statusText: String {
        if isComplete { return completionSummary }
        if isCancelled { return L10n.text("Cancelling…") }
        if isCloudToCloud {
            let names = transferredFileNames
            let label = names.count == 1 ? names[0] : L10n.format("%d items", names.count)
            switch currentPhase {
            case .downloading:
                return L10n.format("Downloading %@", label)
            case .uploading:
                return L10n.format("Uploading %@", label)
            }
        }
        return L10n.format("%@ %@ — %d of %d files", L10n.text(operation), itemSummary,
                           completedItems, totalFiles > 0 ? totalFiles : totalItems)
    }

    private var itemSummary: String {
        let names = transferredFileNames
        if names.count == 1 {
            return names[0]
        }
        let folders = names.filter { transferredFolderNames.contains($0) }
        let files = names.filter { !transferredFolderNames.contains($0) }
        var parts: [String] = []
        if !folders.isEmpty {
            parts.append(folders.count == 1 ? L10n.text("1 folder") : L10n.format("%d folders", folders.count))
        }
        if !files.isEmpty {
            parts.append(files.count == 1 ? L10n.text("1 file") : L10n.format("%d files", files.count))
        }
        return parts.joined(separator: ", ")
    }

    /// Names of top-level items that are directories (set by the caller)
    var transferredFolderNames: Set<String> = []

    /// `operation` is also the key the details view translates, so it
    /// stays English; this is only ever shown.
    private var pastTenseOperation: String {
        switch operation {
        case "Copying": return L10n.text("Copied")
        case "Moving": return L10n.text("Moved")
        case "Downloading": return L10n.text("Downloaded")
        case "Uploading": return L10n.text("Uploaded")
        case "Opening": return L10n.text("Opened")
        case "Compressing": return L10n.text("Compressed")
        case "Extracting": return L10n.text("Extracted")
        default: return L10n.text(operation)
        }
    }

    var completionSummary: String {
        let names = transferredFileNames
        let pastTense = pastTenseOperation

        if isCancelled {
            let label = names.count == 1 ? names[0] : L10n.format("%d items", names.count)
            return L10n.format("Cancelled: %@ %@", L10n.text(operation), label)
        }

        // Partial success: some items succeeded, some failed. Surface a
        // mixed summary so the user knows to check the details popover.
        if failureCount > 0 && successCount > 0 {
            let total = successCount + failureCount + skippedCount
            return L10n.format("%@ %d of %d — %d failed", pastTense, successCount, total, failureCount)
        }

        // Whole-transfer failure (either a fatal errorMessage with no
        // per-item progress, or every per-item attempt failed).
        if errorMessage != nil || (failureCount > 0 && successCount == 0) {
            let label: String
            if failureCount > 0 {
                label = failureCount == 1
                    ? itemResults.first(where: { $0.status == .failed })?.name ?? L10n.text("1 item")
                    : L10n.format("%d items", failureCount)
            } else {
                label = names.count == 1 ? names[0] : L10n.format("%d items", names.count)
            }
            let detail = errorMessage ?? itemResults.first(where: { $0.status == .failed })?.errorMessage ?? L10n.text("Unknown error")
            return L10n.format("Failed: %@ %@ — %@", L10n.text(operation), label, detail)
        }

        if names.isEmpty { return L10n.text("Done") }

        let maxInline = 3
        let done: String
        if names.count == 1 {
            let fileCount = totalFiles > 0 ? totalFiles : totalItems
            if !transferredFolderNames.isEmpty && fileCount > 1 {
                done = L10n.format("%@ (%d files)", names[0], fileCount)
            } else {
                done = names[0]
            }
        } else {
            let shown = names.prefix(maxInline).joined(separator: ", ")
            let remaining = names.count - maxInline
            done = remaining > 0 ? L10n.format("%@ +%d more", shown, remaining) : shown
        }
        return L10n.format("Done: %@ %@", pastTense, done)
    }

    /// Full item list for tooltip display when the summary is truncated.
    var completionDetailNames: String? {
        let names = transferredFileNames
        guard names.count > 3 else { return nil }
        return names.joined(separator: "\n")
    }

    var duration: TimeInterval {
        (endTime ?? Date()).timeIntervalSince(startTime)
    }

    var averageSpeed: String {
        guard duration > 0, totalBytes > 0 else { return "--" }
        let bytesPerSec = Double(totalBytes) / duration
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSec), countStyle: .file) + "/s"
    }

    var downloadSpeed: String {
        guard let start = downloadStartTime else { return "--" }
        let end = downloadEndTime ?? Date()
        let dur = end.timeIntervalSince(start)
        guard dur > 0, downloadBytes > 0 else { return "--" }
        let bytesPerSec = Double(downloadBytes) / dur
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSec), countStyle: .file) + "/s"
    }

    var uploadSpeed: String {
        guard let start = uploadStartTime else { return "--" }
        let end = uploadEndTime ?? Date()
        let dur = end.timeIntervalSince(start)
        guard dur > 0, uploadBytes > 0 else { return "--" }
        let bytesPerSec = Double(uploadBytes) / dur
        return ByteCountFormatter.string(fromByteCount: Int64(bytesPerSec), countStyle: .file) + "/s"
    }

    var formattedEndTime: String {
        guard let end = endTime else { return "--" }
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .medium
        return f.string(from: end)
    }
}

enum SidebarItem: Hashable, Identifiable {
    case home
    case favorites
    case location(URL)
    case cloudAccount(CloudAccount)
    case cloudFolder(accountId: UUID, path: String)
    /// An external or network drive. When online, panel navigates to its
    /// mount path via `.location`. When offline, panel shows OfflineSourceView.
    case drive(driveId: String)
    /// An offline-source folder view, opened from a search result.
    /// Used for both indexed drives and disconnected cloud accounts.
    case offlineFolder(sourceId: String, path: String)

    var id: String {
        switch self {
        case .home: return "home"
        case .favorites: return "favorites"
        case .location(let url): return url.path()
        case .cloudAccount(let account): return account.id.uuidString
        case .cloudFolder(let accountId, let path): return "cloud:\(accountId.uuidString):\(path)"
        case .drive(let id): return "drive:\(id)"
        case .offlineFolder(let sourceId, let path): return "offline:\(sourceId):\(path)"
        }
    }
}
