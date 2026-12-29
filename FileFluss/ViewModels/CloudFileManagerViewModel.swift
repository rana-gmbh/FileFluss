import SwiftUI
import FileFlussCore
import QuickLookUI
import os

private let cloudFileVMLog = Logger(subsystem: "com.rana.FileFluss", category: "cloudFileVM")

/// What the tasks of one download or upload batch share: the slots that
/// bound how many requests are in flight, and the counts the progress bar
/// shows. Every task of a batch runs on the main actor, so the counts need
/// no lock; only the waits for a slot and the network calls leave it.
@MainActor
final class TransferRun {
    let slots: TransferSlots
    nonisolated var limit: Int { slots.limit }
    /// Files that arrived.
    private(set) var filesDone = 0
    /// Selected items that are finished with, however they ended.
    private(set) var itemsSettled = 0

    init(limit: Int = TransferConcurrency.filesAtOnce) {
        slots = TransferSlots(limit: limit)
    }

    func fileDone(_ progress: TransferProgress?) {
        filesDone += 1
        progress?.totalFiles = filesDone
        report(progress)
    }

    func itemSettled(_ progress: TransferProgress?) {
        itemsSettled += 1
        report(progress)
    }

    /// Items done, as the bar counts them before it knows any sizes: the
    /// files that arrived, or the selected items settled when more of those.
    private func report(_ progress: TransferProgress?) {
        progress?.countsArrivingFiles = true
        progress?.completedItems = max(filesDone, itemsSettled)
    }
}

@Observable @MainActor
final class CloudFileManagerViewModel {
    let accountId: UUID
    let providerType: CloudProviderType?
    var currentPath: String = "/"
    /// The folder on screen, when it is a locked Cryptomator vault: the
    /// panel then shows its lock screen instead of the encrypted files.
    private(set) var lockedVaultPath: String?
    /// The locked vault whose encrypted files the user chose to see. For
    /// this one visit: once the panel leaves it, the vault asks for its
    /// password again.
    private var vaultShownEncrypted: String?
    /// The folder of the unlocked vault the panel is in, if it is in one.
    private(set) var unlockedVaultPath: String?
    /// The folders on screen that are Cryptomator vaults, as far as earlier
    /// listings told. Filled in after the rows are up, from the index: no
    /// request is made for it.
    private(set) var recognizedVaults: Set<String> = []
    /// Vaults this panel came across, for the way back out of one: the index
    /// may still be writing.
    private var vaultsSeen: Set<String> = []

    /// Non-nil while the panel shows the inside of an archive stored on this
    /// account. The archive is downloaded once to the preview cache and
    /// listed from there; `archiveRemotePath` is where it lives on the
    /// account, and the panel's paths inside it are that path plus the
    /// entry's — `/Photos/holiday.zip/beach` — so the breadcrumb and history
    /// read like any other folder.
    var archiveSession: ArchiveBrowseSession?
    var archiveRemotePath: String?
    /// An archive operation that failed, for the panel to show.
    var archiveError: String?
    var items: [CloudFileItem] = [] { didSet { _filteredItemsCache = nil; _listingSummaryCache = nil } }
    /// The tags of the items on screen that have any, by path. Filled in
    /// after the listing, from FileFluss's own record for the account — or,
    /// for iCloud Drive, from the files themselves.
    var tags: [String: [FileTag]] = [:]
    /// Bumped whenever the tags on screen are about to be replaced, so a
    /// read that finishes late can tell it has been overtaken.
    @ObservationIgnored private var tagGeneration = 0
    var selectedItemIDs: Set<String> = []
    var isLoading = false
    var error: String?
    /// True when the latest load failed because the stored credentials are no
    /// longer valid (`CloudProviderError.notAuthenticated`/`.unauthorized`).
    /// The panel's error view uses this to surface a "Sign In Again" button.
    var needsReAuth: Bool = false
    /// The listing failed with an error that may come from an expired
    /// sign-in, although the service didn't say so. The panel then offers to
    /// sign in again beside Try Again; the account isn't marked.
    private(set) var signInMayHelp = false
    var searchText: String = "" { didSet { _filteredItemsCache = nil; _listingSummaryCache = nil } }
    /// Toggled by the Edit → Quick Filter… command; when true, the panel
    /// shows an inline filter bar bound to `searchText`.
    var isFilterBarVisible: Bool = false
    var sortOrder: SortOrder = .name { didSet { _filteredItemsCache = nil; _listingSummaryCache = nil } }
    var sortAscending: Bool = true { didSet { _filteredItemsCache = nil; _listingSummaryCache = nil } }
    /// When false (default), dot-prefixed entries (`.gitignore`, `.ssh`,
    /// SFTP server-side `lost+found`-style dotfiles) are hidden from the
    /// listing. Mirrored to the local `FileManagerViewModel.showHiddenFiles`
    /// flag by the toolbar toggle.
    var showHiddenFiles: Bool = UserDefaults.standard.bool(forKey: "showHiddenFiles") { didSet { _filteredItemsCache = nil; _listingSummaryCache = nil } }

    /// Memoised result of `filteredItems` — recomputed lazily and invalidated
    /// (via the `didSet`s above) only when an input that affects it changes:
    /// items, search text, sort, or hidden-files. `selectedItemIDs` is not an
    /// input, so selecting rows no longer re-filters and re-sorts the listing.
    /// `@ObservationIgnored` so writing the cache never triggers a SwiftUI
    /// invalidation on its own.
    @ObservationIgnored private var _filteredItemsCache: [CloudFileItem]?
    @ObservationIgnored private var _listingSummaryCache: ListingSummary?

    /// See `FileManagerViewModel.listingSummary` — same reasoning.
    var listingSummary: ListingSummary {
        let items = filteredItems
        if let cached = _listingSummaryCache { return cached }
        var summary = ListingSummary()
        for item in items {
            if item.isDirectory {
                summary.folderCount += 1
            } else {
                summary.fileCount += 1
                summary.totalSize += item.size
            }
        }
        _listingSummaryCache = summary
        return summary
    }
    /// Cached storage quota snapshot for the panel's status bar. nil
    /// either because the provider doesn't support quota (S3, SFTP,
    /// WordPress) or because the first probe hasn't completed.
    var storageQuota: CloudStorageQuota?
    /// Known public-link state per remote path: a link when the file is
    /// shared, nil when it is known not to be. A path absent from the
    /// dictionary simply hasn't been checked. Populated on demand (when a
    /// single file is selected) and after every share action, because the
    /// context menu is built synchronously and can't await a lookup.
    var shareStates: [String: CloudShareLink?] = [:]

    /// Share options this account has already rejected. Providers bill
    /// passwords and expiry dates, and the API answers a request that uses
    /// one with a flat refusal ("Forbidden"), so the only reliable way to
    /// know is to be told once — after which the sheet stops offering it.
    var rejectedPassword: Bool {
        get { UserDefaults.standard.bool(forKey: "shareOptionRejected.password.\(accountId.uuidString)") }
        set { UserDefaults.standard.set(newValue, forKey: "shareOptionRejected.password.\(accountId.uuidString)") }
    }
    var rejectedExpiry: Bool {
        get { UserDefaults.standard.bool(forKey: "shareOptionRejected.expiry.\(accountId.uuidString)") }
        set { UserDefaults.standard.set(newValue, forKey: "shareOptionRejected.expiry.\(accountId.uuidString)") }
    }

    /// Set once this account has produced a link that turned out to demand
    /// a sign-in. Warning up front beats letting the user send a dead link
    /// and find out from the recipient.
    var linksAreNotPublic: Bool {
        get { UserDefaults.standard.bool(forKey: "shareLinksNotPublic.\(accountId.uuidString)") }
        set { UserDefaults.standard.set(newValue, forKey: "shareLinksNotPublic.\(accountId.uuidString)") }
    }

    /// Last share failure. Deliberately separate from `error`, which
    /// replaces the whole panel with an error view — a share that fails
    /// must not take the file listing down with it.
    var shareError: String?

    /// What this account's provider can do with public share links.
    /// Refreshed with each directory load; `.unsupported` until then, so
    /// the menu simply omits the entries for providers without sharing.
    var shareCapabilities: ShareLinkCapabilities = .unsupported

    let quickLookController = QuickLookController()

    // MARK: - Per-item conflict resolution

    var conflictDirection: ConflictDirection = .leftToRight

    /// This view model told the app the sign-in stopped working, so a listing
    /// that succeeds has to say otherwise.
    private var reportedSignInProblem = false

    /// Reads the account's saved sign-in again when it has no provider —
    /// `SyncViewModel.restoreSavedSignIn(accountId:)`, handed in by
    /// `AppState`, which owns both. True when a provider exists afterwards.
    @ObservationIgnored var restoreSavedSignIn: (@MainActor (UUID) async -> Bool)?

    /// A failed action, for an alert. Kept apart from `error`, which replaces
    /// the file list and belongs to listing failures: a rename that clashes
    /// shouldn't hide the folder it happened in.
    var actionError: String?

    private var pathHistory: [String] = ["/"]
    private var pathHistoryIndex: Int = 0
    private var tempDownloadDir: URL
    private var quickLookTask: Task<Void, Never>?

    /// An edited copy that was kept rather than overwritten, so the panel
    /// can tell the user where their work went.
    struct PreservedEdit: Identifiable, Equatable {
        let id = UUID()
        let fileName: String
        let url: URL
    }

    var preservedEdit: PreservedEdit?

    enum SortOrder: String, CaseIterable {
        case name, date, size, kind

        var label: String {
            switch self {
            case .name: return "Name"
            case .date: return "Date Modified"
            case .size: return "Size"
            case .kind: return "Kind"
            }
        }
    }

    init(accountId: UUID, providerType: CloudProviderType? = nil) {
        self.accountId = accountId
        self.providerType = providerType
        self.tempDownloadDir = StagingLocation.base()
            .appendingPathComponent("FileFluss-cloud-\(accountId.uuidString)", isDirectory: true)
        // The cache survives across navigations so Quick Look / downloads
        // don't have to redo the network round-trip on every open and
        // Settings → Storage shows a non-zero value. Stale-content safety
        // is enforced at the read path below: a cached entry is only
        // returned when both size AND modification-date match the remote
        // item, so a re-uploaded file invalidates its cached copy.
        try? FileManager.default.createDirectory(at: tempDownloadDir, withIntermediateDirectories: true)
    }

    var filteredItems: [CloudFileItem] {
        // Read every input up front so SwiftUI observation keeps tracking
        // them as dependencies even on a cache hit — otherwise the view
        // would stop re-rendering when they change.
        let items = self.items
        let query = self.searchText
        let showHidden = self.showHiddenFiles
        _ = self.sortOrder
        _ = self.sortAscending
        if let cached = _filteredItemsCache { return cached }
        var filtered = items
        if !showHidden {
            filtered = filtered.filter { !$0.name.hasPrefix(".") }
        }
        if !query.isEmpty {
            filtered = filtered.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        let result = sorted(filtered)
        _filteredItemsCache = result
        return result
    }

    var selectedItems: [CloudFileItem] {
        items.filter { selectedItemIDs.contains($0.id) }
    }

    // MARK: - Selection Size (for footer)

    var selectionSize: Int64? = nil
    var isCalculatingSelectionSize = false
    private var selectionSizeTask: Task<Void, Never>?

    func recalculateSelectionSize() {
        selectionSizeTask?.cancel()

        let selected = selectedItems
        guard !selected.isEmpty else {
            selectionSize = nil
            isCalculatingSelectionSize = false
            return
        }

        let files = selected.filter { !$0.isDirectory }
        let folders = selected.filter { $0.isDirectory }
        let fileSize = files.reduce(Int64(0)) { $0 + $1.size }

        if folders.isEmpty {
            selectionSize = fileSize
            isCalculatingSelectionSize = false
            return
        }

        isCalculatingSelectionSize = true
        selectionSize = fileSize

        selectionSizeTask = Task {
            var total = fileSize
            guard let provider = await SyncEngine.shared.provider(for: accountId) else { return }
            for folder in folders {
                guard !Task.isCancelled else { return }
                do {
                    let size = try await provider.folderSize(at: folder.path)
                    total += size
                } catch {
                    // skip folders that fail
                }
            }
            guard !Task.isCancelled else { return }
            self.selectionSize = total
            self.isCalculatingSelectionSize = false
        }
    }

    var canGoBack: Bool { pathHistoryIndex > 0 }
    var canGoForward: Bool { pathHistoryIndex < pathHistory.count - 1 }

    // MARK: - Navigation

    func loadDirectory(at path: String? = nil) async {
        let targetPath = path ?? currentPath

        if archiveSession != nil {
            if let inner = archiveInnerPath(for: targetPath) {
                // Inside the archive: served from its entry list, with no
                // provider call and nothing to wait for.
                if let path, path != currentPath {
                    currentPath = path
                    pushToHistory(path)
                }
                items = archiveRows(at: inner)
                reloadTags()
                selectedItemIDs.removeAll()
                error = nil
                isLoading = false
                return
            }
            // The navigation left the archive.
            closeArchive()
        }
        // Explicit navigation (caller passed a path that's not where we
        // already are) flips the panel to the destination *immediately*:
        // path bar, items, selection all reset before the network call
        // begins. Without this, switching between cloud accounts — or any
        // navigation that goes through the sidebar — leaves the panel
        // showing the previous folder's items while the new path bar has
        // already moved on, which looks broken (the bug that surfaced in
        // testing: cloud A panel shows folder X but breadcrumb is at root
        // after coming back from cloud B). For pure refreshes
        // (path == nil) we keep showing the current items so a re-list
        // doesn't blink the panel.
        if let path, path != self.currentPath {
            self.currentPath = path
            pushToHistory(path)
            self.lockedVaultPath = nil
            if let shown = vaultShownEncrypted, !Self.isInside(path, folder: shown) { vaultShownEncrypted = nil }
            self.recognizedVaults = []
            self.items = []
            if !self.tags.isEmpty { self.tags = [:] }
            self.selectedItemIDs.removeAll()
        }
        isLoading = true
        error = nil
        needsReAuth = false
        signInMayHelp = false

        do {
            var provider = await SyncEngine.shared.provider(for: accountId)
            if provider == nil, let restoreSavedSignIn, await restoreSavedSignIn(accountId) {
                provider = await SyncEngine.shared.provider(for: accountId)
            }
            guard let provider else {
                // Nothing saved that works. Saying "not connected" with only
                // a Try Again button left people stuck: trying again can't
                // conjure up credentials. As a sign-in problem the panel
                // offers the way back for this kind of account instead.
                guard self.currentPath == targetPath else { return }
                error = providerType == .iCloud
                    ? L10n.text("iCloud Drive isn't available. Check that this Mac is signed in to iCloud with iCloud Drive turned on.")
                    : L10n.text("FileFluss couldn't use the saved sign-in for this account. Reconnect it to see your files again.")
                flagNeedsReAuthentication()
                isLoading = false
                return
            }

            let loadedItems = try await provider.listDirectory(at: targetPath)

            // Cheap (it's a static property) but only reachable through the
            // provider actor, so cache it here: the context menu is built
            // synchronously and can't await anything.
            self.shareCapabilities = provider.shareLinkCapabilities

            // A racing load might have already moved the panel elsewhere
            // (the user clicked rapidly through folders). Drop the result
            // if the user has navigated past us — items must always match
            // currentPath, not whatever was current when we started.
            guard self.currentPath == targetPath else { return }

            // Inside an unlocked Cryptomator vault the listing is cleartext:
            // it stays out of the search index, which outlives the unlock.
            let vaultPath = await SyncEngine.shared.unlockedVault(accountId: accountId, containing: targetPath)
            guard self.currentPath == targetPath else { return }
            self.unlockedVaultPath = vaultPath
            let isLockedVault = vaultPath == nil && CryptomatorVaultProvider.looksLikeVault(loadedItems)
            self.lockedVaultPath = isLockedVault && vaultShownEncrypted != targetPath ? targetPath : nil
            if isLockedVault { vaultsSeen.insert(targetPath) } else { vaultsSeen.remove(targetPath) }

            // Feed into search index (fire-and-forget)
            if vaultPath == nil {
                let accId = self.accountId
                Task.detached(priority: .utility) {
                    await SearchIndex.shared.upsertItemsLogging(loadedItems, accountId: accId, context: "browsing")
                    if !isLockedVault { await SearchIndex.shared.forgetCryptomatorVault(accountId: accId, folder: targetPath) }
                }
            }

            self.items = loadedItems
            self.recognizeVaults(insideVault: vaultPath != nil)
            self.reloadTags()
            // A refresh keeps the selection, less anything now gone. A
            // navigation has already cleared it.
            self.selectedItemIDs.formIntersection(loadedItems.map(\.id))
            self.isLoading = false
            if reportedSignInProblem {
                reportedSignInProblem = false
                NotificationCenter.default.post(name: .cloudAccountSignInWorks, object: nil, userInfo: ["accountId": accountId])
            }
        } catch {
            // Same staleness guard for the error path — if the user has
            // moved on, the failure was for the *previous* folder and
            // shouldn't clobber the current panel state.
            guard self.currentPath == targetPath else { return }
            self.error = error.localizedDescription
            if let cpe = error as? CloudProviderError {
                switch cpe {
                case .notAuthenticated, .unauthorized, .invalidCredentials:
                    self.flagNeedsReAuthentication()
                default:
                    self.signInMayHelp = cpe.mayBeSignInProblem
                }
            }
            self.isLoading = false
        }
    }

    // MARK: - Tags

    /// iCloud Drive's items are files on this Mac and carry Finder tags;
    /// every other account's tags are kept by FileFluss.
    private var tagsLiveInFiles: Bool { providerType?.keepsTagsInFiles == true }

    /// Looks up the tags of the folder on screen again.
    func reloadTags() {
        tagGeneration += 1
        guard archiveSession == nil else {
            // Rows inside an archive aren't items on the account.
            if !tags.isEmpty { tags = [:] }
            return
        }
        let generation = tagGeneration
        let listed = items
        let account = accountId
        if tagsLiveInFiles {
            let files = listed.map { (key: $0.path, path: ICloudProvider.localURL(forRemotePath: $0.path).path) }
            Task {
                let loaded = await FinderTags.readAll(files)
                guard generation == self.tagGeneration else { return }
                if loaded != self.tags { self.tags = loaded }
            }
        } else {
            let lasting = providerType?.hasLastingItemIDs ?? false
            let references = listed.map { (id: $0.id, path: $0.path) }
            let folder = currentPath
            let standard = SystemTagNames.standard
            Task {
                let record = await TagStore.shared.resolveDetailed(account: account, items: references, stableIDs: lasting)
                var loaded = record.tags
                var toSend: [(path: String, tags: [FileTag])] = []

                // A service with labels of its own is asked for them, and
                // the two sides are brought into step (see NativeTagSync).
                // If it can't be asked, FileFluss's record is shown as it is.
                let provider = await SyncEngine.shared.provider(for: account)
                if let provider, provider.nativeTagSupport != .none {
                    let support = provider.nativeTagSupport
                    do {
                        let native = try await provider.nativeTags(inFolder: folder)
                        for item in listed where item.role == .normal {
                            let stored = loaded[item.path] ?? []
                            let outcome = NativeTagSync.reconcile(
                                stored: stored,
                                native: native[item.path] ?? [],
                                support: support,
                                pending: record.newlySeen.contains(item.path),
                                standard: standard
                            )
                            if outcome.tags != stored {
                                await TagStore.shared.setTags(outcome.tags, account: account, path: item.path, itemID: item.id)
                                loaded[item.path] = outcome.tags.isEmpty ? nil : outcome.tags
                            }
                            if let push = outcome.push {
                                toSend.append((item.path, push))
                            }
                        }
                    } catch {
                        SupportLogger.shared.log("labels of \(folder) could not be read — \(error.localizedDescription)", category: self.cloudCategory, level: .error)
                    }
                }

                if generation == self.tagGeneration, loaded != self.tags {
                    self.tags = loaded
                }

                // What a transfer brought and the service hasn't been told.
                // Sent even if the panel has moved on: next time the item is
                // listed it would no longer count as just written.
                if let provider {
                    for item in toSend {
                        do {
                            try await provider.setNativeTags(item.tags, at: item.path)
                        } catch {
                            SupportLogger.shared.log("labels of \(item.path) could not be written — \(error.localizedDescription)", category: self.cloudCategory, level: .error)
                        }
                    }
                }
            }
        }
    }

    /// Adds or removes a tag on the given items.
    func changeTags(of items: [CloudFileItem], _ change: TagChange) {
        guard archiveSession == nil, !items.isEmpty else { return }
        var shown = tags
        for item in items {
            let updated = change.applied(to: shown[item.path] ?? [])
            shown[item.path] = updated.isEmpty ? nil : updated
        }
        tags = shown
        tagGeneration += 1
        let generation = tagGeneration

        if tagsLiveInFiles {
            let files = items.map { (key: $0.path, url: ICloudProvider.localURL(forRemotePath: $0.path)) }
            Task {
                let outcome = await FinderTags.applyAll(change, to: files)
                if let failure = outcome.failure {
                    self.actionError = L10n.format("The tags of “%@” couldn't be changed: %@", failure.name, failure.message)
                }
                guard generation == self.tagGeneration else { return }
                var actual = self.tags
                for (key, value) in outcome.tags {
                    actual[key] = value.isEmpty ? nil : value
                }
                if actual != self.tags { self.tags = actual }
            }
        } else {
            let lasting = providerType?.hasLastingItemIDs ?? false
            let account = accountId
            let writes = items.map { (path: $0.path, name: $0.name, tags: shown[$0.path] ?? [], id: lasting ? $0.id : nil) }
            Task {
                for write in writes {
                    await TagStore.shared.setTags(write.tags, account: account, path: write.path, itemID: write.id)
                }
                // And on the service itself, where it has labels of its own.
                guard let provider = await SyncEngine.shared.provider(for: account),
                      provider.nativeTagSupport != .none else { return }
                var failed = false
                for write in writes {
                    do {
                        try await provider.setNativeTags(
                            NativeTagSync.nativeForm(write.tags, support: provider.nativeTagSupport),
                            at: write.path
                        )
                    } catch {
                        failed = true
                        self.actionError = L10n.format("The tags of “%@” couldn't be changed: %@", write.name, error.localizedDescription)
                    }
                }
                // What the service has is what counts; show that again.
                if failed { self.reloadTags() }
            }
        }
    }

    /// Tells the tag record that FileFluss moved or renamed an item, so its
    /// tags — and those of everything inside it — go with it.
    private func tagsFollowMove(from oldPath: String, to newPath: String) async {
        guard !tagsLiveInFiles else { return }
        await TagStore.shared.moveSubtree(account: accountId, from: oldPath, to: newPath)
    }

    /// The same for the vaults recognised among the folders. Those FileFluss
    /// knows follow by themselves (see `CryptomatorVaultList`).
    private func vaultsFollowMove(from oldPath: String, to newPath: String) async {
        vaultsSeen = Set(vaultsSeen.map { $0.cloudPath(movedFrom: oldPath, to: newPath) ?? $0 })
        await SearchIndex.shared.moveCryptomatorVaults(accountId: accountId, from: oldPath, to: newPath)
    }

    /// A transfer brought these vaults here: they are drawn as such, though
    /// nobody has opened them in this place yet. What lies in an unlocked
    /// vault stays out of the index.
    func vaultsArrived(_ folders: [String]) async {
        var outside: [String] = []
        for folder in folders where await SyncEngine.shared.unlockedVault(accountId: accountId, containing: folder) == nil {
            outside.append(folder)
        }
        if !outside.isEmpty { await SearchIndex.shared.rememberCryptomatorVaults(accountId: accountId, folders: outside) }
    }

    /// The service copied a folder: a vault in there is one in the copy too.
    private func vaultsFollowCopy(from oldPath: String, to newPath: String) async {
        let vaults = CryptomatorVaultRegistry.vaults(accountId: accountId).union(recognizedVaults).union(vaultsSeen)
        await vaultsArrived(vaults.compactMap { $0.cloudPath(movedFrom: oldPath, to: newPath) })
    }

    private func vaultsForgetDeleted(_ path: String) async {
        guard recognizedVaults.contains(path) else { return }
        vaultsSeen.remove(path)
        await SearchIndex.shared.forgetCryptomatorVault(accountId: accountId, folder: path)
    }

    private func tagsFollowCopy(from oldPath: String, to newPath: String) async {
        guard !tagsLiveInFiles else { return }
        await TagStore.shared.copySubtree(fromAccount: accountId, path: oldPath, toAccount: accountId, to: newPath)
    }

    private func tagsForgetDeleted(_ path: String) async {
        guard !tagsLiveInFiles else { return }
        await TagStore.shared.removeSubtree(account: accountId, path: path)
    }

    /// Navigate to `path`. Unlike the previous "skip when the path didn't
    /// change" guard, this always issues a fresh load — clicking the
    /// current cloud account again in the sidebar should re-fetch the
    /// folder, since the sidebar is the user's "take me back here" lever.
    /// Pure no-op short-circuiting moves to `navigateTo(_:forceRefresh:)`
    /// when we need it.
    func navigateTo(_ path: String) async {
        if path == currentPath {
            await loadDirectory()
        } else {
            await loadDirectory(at: path)
        }
    }

    func navigateUp() async {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        await navigateTo(parent.isEmpty ? "/" : parent)
    }

    func navigateBack() async {
        guard canGoBack else { return }
        pathHistoryIndex -= 1
        let path = pathHistory[pathHistoryIndex]
        // Funnel through loadDirectory so the items + path bar reset
        // happens atomically — see the comment on loadDirectory. The
        // history-position bookkeeping is already done by the index
        // adjustment above; pushToHistory inside loadDirectory is a
        // no-op for a value that matches the current cursor.
        await loadDirectory(at: path)
    }

    func navigateForward() async {
        guard canGoForward else { return }
        pathHistoryIndex += 1
        let path = pathHistory[pathHistoryIndex]
        await loadDirectory(at: path)
    }

    func refresh() async {
        await loadDirectory()
    }

    // MARK: - Cryptomator vaults

    /// Shows a locked vault's encrypted files instead of its lock screen,
    /// until the panel leaves the vault.
    func showVaultEncrypted() {
        guard let lockedVaultPath else { return }
        vaultShownEncrypted = lockedVaultPath
        self.lockedVaultPath = nil
    }

    /// The panel turns to something other than this account. Its folder
    /// stays open here for when it comes back; a vault shown encrypted is
    /// then locked away again.
    func panelLeftAccount() {
        guard let shown = vaultShownEncrypted else { return }
        vaultShownEncrypted = nil
        if currentPath == shown { lockedVaultPath = shown }
    }

    private static func isInside(_ path: String, folder: String) -> Bool {
        path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// Finds the vaults among the folders on screen, so that they are drawn
    /// as such.
    private func recognizeVaults(insideVault: Bool) {
        let folders = insideVault ? [] : items.filter { $0.isDirectory && $0.role == .normal }.map(\.path)
        // What is known already stays while the index is asked.
        let known = recognizedVaults.union(vaultsSeen).intersection(folders)
        if known != recognizedVaults { recognizedVaults = known }
        guard !folders.isEmpty else { return }
        let listed = currentPath
        let account = accountId
        Task {
            let indexed = await SearchIndex.shared.cryptomatorVaults(accountId: account, among: folders)
            guard listed == self.currentPath, !self.items.isEmpty else { return }
            let found = indexed.union(self.vaultsSeen.intersection(folders))
            if found != self.recognizedVaults { self.recognizedVaults = found }
        }
    }

    func openItem(_ item: CloudFileItem) async {
        if item.isDirectory {
            await navigateTo(item.path)
        }
    }

    // MARK: - Create & Rename

    func createNewFolder(named name: String) async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return }
        let folderPath = currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)"
        do {
            try await provider.createDirectory(at: folderPath)
            SupportLogger.shared.log("createDirectory \(folderPath)", category: cloudCategory)
            await loadDirectory()
        } catch {
            SupportLogger.shared.log("createDirectory FAILED \(folderPath) — \(error.localizedDescription)", category: cloudCategory, level: .error)
            self.actionError = L10n.format("Failed to create folder: %@", error.localizedDescription)
        }
    }

    func renameItem(_ item: CloudFileItem, to newName: String) async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return }
        do {
            try await provider.renameItem(at: item.path, to: newName)
            SupportLogger.shared.log("renameItem \(item.path) → \(newName)", category: cloudCategory)
            let parent = (item.path as NSString).deletingLastPathComponent
            let newPath = parent == "/" ? "/\(newName)" : "\(parent)/\(newName)"
            await tagsFollowMove(from: item.path, to: newPath)
            if item.isDirectory { await vaultsFollowMove(from: item.path, to: newPath) }
            await loadDirectory()
        } catch {
            SupportLogger.shared.log("renameItem FAILED \(item.path) → \(newName) — \(error.localizedDescription)", category: cloudCategory, level: .error)
            self.actionError = L10n.format("Failed to rename: %@", error.localizedDescription)
        }
    }

    private var cloudCategory: String {
        let short = accountId.uuidString.prefix(8)
        if let providerType {
            return "cloud[\(providerType.rawValue):\(short)]"
        }
        return "cloud[\(short)]"
    }

    // MARK: - Delete

    func deleteSelectedItems() async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return }

        for item in selectedItems {
            do {
                try await provider.deleteItem(at: item.path)
                SupportLogger.shared.log("deleteItem \(item.path)", category: cloudCategory)
                await tagsForgetDeleted(item.path)
                await vaultsForgetDeleted(item.path)
            } catch {
                SupportLogger.shared.log("deleteItem FAILED \(item.path) — \(error.localizedDescription)", category: cloudCategory, level: .error)
                self.actionError = L10n.format("Failed to delete %@: %@", item.name, error.localizedDescription)
                return
            }
        }
        selectedItemIDs.removeAll()
        await loadDirectory()
    }

    func deleteItems(_ items: [CloudFileItem]) async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return }

        for item in items {
            do {
                try await provider.deleteItem(at: item.path)
                SupportLogger.shared.log("deleteItem \(item.path)", category: cloudCategory)
                await tagsForgetDeleted(item.path)
                await vaultsForgetDeleted(item.path)
            } catch {
                SupportLogger.shared.log("deleteItem FAILED \(item.path) — \(error.localizedDescription)", category: cloudCategory, level: .error)
                self.actionError = L10n.format("Failed to delete %@: %@", item.name, error.localizedDescription)
                return
            }
        }
        await loadDirectory()
    }

    // MARK: - Pre-flight Conflict Resolution (for cloud-to-cloud)

    enum PreFlightResult: Equatable {
        case transfer          // download + upload normally
        case replace           // delete existing on target, then transfer
        case keepBoth          // upload with a unique name
        case skip              // don't transfer this item
    }

    /// Check source items against this VM's current items and resolve conflicts
    /// before any downloads happen. Returns a resolution for each source item.
    func preFlightConflictCheck(sourceItems: [CloudFileItem], against existingItems: [CloudFileItem]? = nil) async -> [(CloudFileItem, PreFlightResult)] {
        let target = existingItems ?? items
        let existingByName = Dictionary(target.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var results: [(CloudFileItem, PreFlightResult)] = []
        var applyToAllChoice: ConflictChoice?

        for (index, item) in sourceItems.enumerated() {
            guard let existing = existingByName[item.name] else {
                results.append((item, .transfer))
                continue
            }

            let choice: ConflictChoice
            if let saved = applyToAllChoice {
                choice = saved
            } else {
                let remaining = sourceItems[(index + 1)...].filter { existingByName[$0.name] != nil }.count
                let resolution = await ConflictPrompter.shared.ask(PendingConflict(
                    source: ConflictFileInfo(name: item.name, date: item.modificationDate, size: item.size, fileExtension: (item.name as NSString).pathExtension, localURL: nil),
                    destination: ConflictFileInfo(name: existing.name, date: existing.modificationDate, size: existing.size, fileExtension: (existing.name as NSString).pathExtension, localURL: nil),
                    remainingConflicts: remaining,
                    direction: self.conflictDirection
                ))
                choice = resolution.choice
                if resolution.applyToAll { applyToAllChoice = choice }
            }
            switch choice {
            case .skip: results.append((item, .skip))
            case .stop:
                // Mark remaining items as skip
                for remaining in sourceItems[index...] {
                    results.append((remaining, .skip))
                }
                return results
            case .keepBoth: results.append((item, .keepBoth))
            case .replace: results.append((item, .replace))
            }
        }
        return results
    }

    // MARK: - Download

    /// Returns the names of the items that downloaded in full. A folder whose
    /// walk failed part way leaves a partial copy on disk and is not among
    /// them, so nothing may treat "it exists" as "it arrived".
    @discardableResult
    func downloadItems(_ items: [CloudFileItem], to localDirectory: URL, progress: TransferProgress? = nil, skipConflictCheck: Bool = false) async -> Set<String> {
        let landed = await downloadItemsLocating(items, to: localDirectory, progress: progress, skipConflictCheck: skipConflictCheck)
        return Set(items.filter { landed[$0.id] != nil }.map(\.name))
    }

    /// Where a downloaded item ended up. `renamedForClash` is set when its
    /// name was taken by a sibling the disk treats as the same name, and it
    /// landed as "name (2)" instead.
    struct LandedDownload: Equatable {
        let url: URL
        let renamedForClash: Bool
    }

    /// The same as `downloadItems`, keyed by item id and saying where each
    /// item landed. Callers that go on to use the files (a cloud-to-cloud
    /// copy staged on this Mac) must ask this rather than rebuild the path
    /// from the item's name: on a disk that ignores case, `Readme.md` names
    /// `README.md` too, and the name alone would hand over the wrong file.
    ///
    /// `keepingVaultsEncrypted`: for folders on their way to another place on
    /// an account, where a vault stays a vault, open or not. What is meant
    /// for this Mac comes down decrypted from an open one.
    func downloadItemsLocating(_ items: [CloudFileItem], to localDirectory: URL, progress: TransferProgress? = nil, skipConflictCheck: Bool = false, keepingVaultsEncrypted: Bool = false) async -> [String: LandedDownload] {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            SupportLogger.shared.log("downloadItems aborted: provider unavailable", category: cloudCategory, level: .error)
            return [:]
        }
        SupportLogger.shared.log("downloadItems start: \(items.count) item(s) → \(localDirectory.path)", category: cloudCategory)

        progress?.transferredFileNames = items.map(\.name)
        progress?.transferredFolderNames = Set(items.filter(\.isDirectory).map(\.name))
        progress?.isCloudDownload = true

        // Pre-compute expected bytes for byte-weighted progress.
        // For cloud-to-cloud transfers, expectedBytesDownload is already set by the caller.
        if progress?.isCloudToCloud != true {
            var expected: Int64 = 0
            for item in items {
                if item.isDirectory {
                    expected += (try? await provider.folderSize(at: item.path)) ?? 0
                } else {
                    expected += item.size
                }
            }
            progress?.expectedBytesSingle = expected
        }

        var applyToAllChoice: ConflictChoice?
        // Listed at the first conflict, for the "remaining" count.
        var takenNames: Set<String>?
        var landed: [String: LandedDownload] = [:]
        // Asked once: every name below lands on the same volume.
        let caseSensitive = LocalNameClaims.isCaseSensitive(localDirectory)
        // Siblings the disk would store under one name get distinct ones.
        let localNames = LocalNameClaims.localNames(for: items.map(\.name), caseSensitive: caseSensitive)
        let providerType = provider.providerType
        // A few files at once (see `TransferConcurrency`) — one at a time
        // when an item's export could land on another item's name.
        let run = TransferRun(limit: Self.exportsCouldCollide(items, providerType: providerType) ? 1 : TransferConcurrency.filesAtOnce)

        // Conflicts are settled here, one question at a time and in order;
        // each item then downloads in a task of its own while the next is
        // looked at. At most `run.limit` items are under way at once.
        await withTaskGroup(of: (id: String, landed: LandedDownload?).self) { group in
            var running = 0
            for (index, item) in items.enumerated() {
                if Self.wasCancelled(progress) { break }
                if running >= run.limit, let finished = await group.next() {
                    running -= 1
                    if let arrived = finished.landed { landed[finished.id] = arrived }
                }
                if Self.wasCancelled(progress) { break }
                let localName = localNames[index]
                let renamedForClash = localName != SafeLocalPath.fileName(from: item.name)
                let exportExtensions = Self.exportExtensions(for: item, providerType: providerType)
                // Server-supplied name: sanitise and confine before writing. A
                // name that escapes the target directory is refused rather than
                // downloaded; the rest of the batch continues.
                guard let base = try? SafeLocalPath.destination(for: localName, in: localDirectory) else {
                    let msg = L10n.text("Unsafe file name from the server — download refused.")
                    self.actionError = msg
                    progress?.recordFailure(item.name, error: msg)
                    run.itemSettled(progress)
                    continue
                }
                // Stats off the main thread, where a slow volume would freeze
                // the app.
                let existingURL = await Task.detached(priority: .userInitiated) {
                    Self.findExistingFile(base: base, convertedExtensions: exportExtensions)
                }.value
                var keepBoth = false

                if let existingURL, !skipConflictCheck {
                    let choice: ConflictChoice
                    if let saved = applyToAllChoice {
                        choice = saved
                    } else {
                        // One listing for the count, not a stat per remaining
                        // item at every prompt.
                        if takenNames == nil { takenNames = await FileManagerViewModel.takenNames(in: localDirectory) }
                        let taken = takenNames ?? []
                        let remaining = items[(index + 1)...].filter { nextItem in
                            let names = [nextItem.name] + Self.exportExtensions(for: nextItem, providerType: providerType)
                                .map { (nextItem.name as NSString).appendingPathExtension($0) ?? nextItem.name }
                            return FileManagerViewModel.conflictCount(of: names, in: taken) > 0
                        }.count
                        let destInfo = await FileManagerViewModel.localFileInfoOffMain(at: existingURL)
                        let resolution = await ConflictPrompter.shared.ask(PendingConflict(
                            source: ConflictFileInfo(name: item.name, date: item.modificationDate, size: item.size, fileExtension: (item.name as NSString).pathExtension, localURL: nil),
                            destination: destInfo,
                            remainingConflicts: remaining,
                            direction: self.conflictDirection
                        ))
                        choice = resolution.choice
                        if resolution.applyToAll { applyToAllChoice = choice }
                    }
                    // Stop: nothing more starts; what is under way finishes.
                    if choice == .stop { break }
                    if choice == .skip {
                        progress?.recordSkip(item.name)
                        run.itemSettled(progress)
                        continue
                    }
                    keepBoth = choice == .keepBoth
                }

                running += 1
                let download = TopLevelDownload(
                    item: item, localName: localName, base: base, existing: existingURL,
                    exportExtensions: exportExtensions, keepBoth: keepBoth,
                    skipConflictCheck: skipConflictCheck, renamedForClash: renamedForClash
                )
                let source = keepingVaultsEncrypted && item.isDirectory ? provider.keepingVaultsEncrypted(in: item.path) : provider
                group.addTask {
                    (item.id, await self.downloadTopLevel(download, to: localDirectory, provider: source, progress: progress, caseSensitive: caseSensitive, run: run))
                }
            }
            for await finished in group {
                if let arrived = finished.landed { landed[finished.id] = arrived }
            }
        }

        if !(progress?.isCloudToCloud ?? false) {
            progress?.endTime = Date()
            progress?.isComplete = true
        }
        return landed
    }

    /// One selected item on its way down, as the conflict check left it.
    private struct TopLevelDownload: Sendable {
        let item: CloudFileItem
        let localName: String
        let base: URL
        /// What is already here under its name, if anything.
        let existing: URL?
        let exportExtensions: [String]
        let keepBoth: Bool
        let skipConflictCheck: Bool
        let renamedForClash: Bool
    }

    /// Downloads one selected item and records how it went. Nil when it
    /// didn't arrive in full.
    private func downloadTopLevel(
        _ download: TopLevelDownload,
        to localDirectory: URL,
        provider: any CloudProvider,
        progress: TransferProgress?,
        caseSensitive: Bool,
        run: TransferRun
    ) async -> LandedDownload? {
        let item = download.item
        defer { run.itemSettled(progress) }
        do {
            let arrived: URL
            if let existing = download.existing, !download.skipConflictCheck {
                arrived = try await downloadOverExisting(
                    item: item,
                    localName: download.localName,
                    existing: existing,
                    exportExtensions: download.exportExtensions,
                    keepBoth: download.keepBoth,
                    in: localDirectory,
                    provider: provider,
                    progress: progress,
                    caseSensitive: caseSensitive,
                    run: run
                )
            } else {
                if download.existing != nil {
                    // A caller that settled conflicts already asked for
                    // this item to be replaced. Its earlier export
                    // (`Doc.pdf` beside the `Doc.docx` about to land)
                    // goes to the Trash — and only for a Workspace
                    // document: for anything else these extensions name
                    // unrelated files.
                    for ext in download.exportExtensions {
                        let converted = download.base.appendingPathExtension(ext)
                        if await FileSystemService.shared.itemExists(at: converted) {
                            try? await FileSystemService.shared.trashItem(at: converted)
                        }
                    }
                }
                arrived = try await downloadRecursively(item: item, localName: download.localName, to: localDirectory, provider: provider, progress: progress, caseSensitive: caseSensitive, run: run)
            }
            // In a cloud-to-cloud transfer the upload phase is the
            // canonical place to record per-item success — recording
            // here too would double-write to `itemResults` (the
            // "Items (2)" duplicate-row artefact users saw on
            // drag-and-drop between two cloud accounts).
            if progress?.isCloudToCloud != true {
                progress?.recordSuccess(item.name)
            }
            return LandedDownload(url: arrived, renamedForClash: download.renamedForClash)
        } catch {
            // Cancelling isn't a failure to report.
            if Self.wasCancelled(progress) {
                progress?.recordSkip(item.name)
                return nil
            }
            self.actionError = L10n.format("Failed to download %@: %@", item.name, error.localizedDescription)
            // Failures must always be recorded so cloud-to-cloud
            // download errors aren't silently dropped — the upload
            // phase won't see those items. The other items go on.
            progress?.recordFailure(item.name, error: error.localizedDescription)
            return nil
        }
    }

    /// Whether one item's Google export could land under another item's
    /// name — `Doc` exported as `Doc.pdf` beside a file called `Doc.pdf`.
    /// One after the other, the second finds the first and asks; side by
    /// side they would write the same file. Such a batch runs one at a time.
    nonisolated static func exportsCouldCollide(_ items: [CloudFileItem], providerType: CloudProviderType?) -> Bool {
        let names = Set(items.map { $0.name.lowercased() })
        return items.contains { item in
            exportExtensions(for: item, providerType: providerType).contains { ext in
                names.contains("\(item.name).\(ext)".lowercased())
            }
        }
    }

    /// Downloads an item whose name is already taken here. It goes to a
    /// staging folder on the same volume first, so the existing item is only
    /// touched once the new one is complete. Returns where it landed.
    private func downloadOverExisting(
        item: CloudFileItem,
        localName: String,
        existing: URL,
        exportExtensions: [String],
        keepBoth: Bool,
        in localDirectory: URL,
        provider: any CloudProvider,
        progress: TransferProgress?,
        caseSensitive: Bool,
        run: TransferRun
    ) async throws -> URL {
        let staging = localDirectory.appendingPathComponent(".filefluss-download-\(UUID().uuidString)", isDirectory: true)
        try await Self.createDirectoryOffMain(staging)

        let arrived: URL
        do {
            try await downloadRecursively(item: item, localName: localName, to: staging, provider: provider, progress: progress, caseSensitive: caseSensitive, run: run)

            // The name can differ from `item.name`: Google Docs gain an extension.
            let listed = try await Task.detached(priority: .userInitiated) {
                try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first
            }.value
            guard let listed else {
                throw CloudProviderError.notFound(item.path)
            }
            arrived = listed
        } catch {
            // Off the main thread: after a failure it can hold a whole
            // folder, and deleting that on main froze the app.
            await StagingLocation.remove(staging)
            throw error
        }
        let target = localDirectory.appendingPathComponent(arrived.lastPathComponent)
        if keepBoth {
            let unique = await Task.detached(priority: .userInitiated) {
                FileManagerViewModel.uniqueDestination(for: target)
            }.value
            do {
                try await FileSystemService.shared.moveItem(from: arrived, to: unique)
            } catch {
                await StagingLocation.remove(staging)
                throw error
            }
            await StagingLocation.remove(staging)
            return unique
        }
        do {
            try await FileSystemService.shared.replaceItem(at: target, withMoved: arrived)
        } catch {
            await StagingLocation.remove(staging)
            throw error
        }
        await StagingLocation.remove(staging)
        // What was found under another name goes too — but only when it is
        // this same item's earlier export (`Doc.pdf` replaced by the
        // `Doc.docx` that just arrived), and to the Trash rather than for
        // good. `Report.pdf` beside a folder called `Report` is an unrelated
        // file, and Replace used to delete it.
        if existing.standardizedFileURL != target.standardizedFileURL,
           Self.isExport(existing, ofLocalName: localName, in: localDirectory, extensions: exportExtensions) {
            do {
                try await FileSystemService.shared.trashItem(at: existing)
            } catch {
                SupportLogger.shared.log("kept the earlier export \(existing.lastPathComponent): \(error.localizedDescription)", category: cloudCategory)
            }
        }
        return target
    }

    private static func wasCancelled(_ progress: TransferProgress?) -> Bool {
        progress?.isCancelled == true || Task.isCancelled
    }

    /// `createDirectory`, off the main thread, where a slow volume would
    /// stall the app once per folder downloaded.
    nonisolated private static func createDirectoryOffMain(_ url: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }.value
    }

    /// `localName` is the name the item takes on this disk, which differs
    /// from its own when a sibling already claimed that name (see
    /// `LocalNameClaims`). Returns where the item landed — for a Google
    /// Workspace document, under its exported name.
    @discardableResult
    private func downloadRecursively(item: CloudFileItem, localName: String? = nil, to localDirectory: URL, provider: any CloudProvider, progress: TransferProgress?, caseSensitive: Bool, run: TransferRun, knownTags: [FileTag]? = nil) async throws -> URL {
        // Some providers make no call that notices a cancel, so a folder
        // would otherwise go on fetching its remaining files.
        if Self.wasCancelled(progress) { throw CancellationError() }
        if item.isDirectory {
            // The folder exists before anything is put in it.
            let folderURL = try SafeLocalPath.destination(for: localName ?? item.name, in: localDirectory)
            try await Self.createDirectoryOffMain(folderURL)
            await TagTransfer.downloaded(fromAccount: accountId, providerType: providerType, remotePath: item.path, to: folderURL, known: knownTags)
            // A listing is a request like a download, and takes a slot.
            let support = provider.nativeTagSupport
            let path = item.path
            let (contents, native) = try await withTransferSlot(run.slots) {
                let contents = try await provider.listDirectory(at: path)
                // A folder never opened in a panel has no record yet. Where
                // the service has labels of its own, they are asked for here
                // so the files inside come down tagged all the same.
                let native = support == .none ? nil : try? await provider.nativeTags(inFolder: path)
                return (contents, native)
            }
            // A case-sensitive server can hold README.md and Readme.md side
            // by side, a Drive folder two files of one name, and any server
            // the NFC and NFD spellings of Café. Written here under their
            // own names, the second silently replaced the first, the folder
            // still counted as downloaded, and a cut then deleted the
            // original. Each child gets a name of its own instead.
            let childNames = LocalNameClaims.localNames(for: contents.map(\.name), caseSensitive: caseSensitive)
            let standard = SystemTagNames.standard
            // The children go side by side, a few at a time. The first that
            // fails ends the folder: the rest are cancelled, and the folder
            // counts as failed, as it did one file at a time.
            try await withThrowingTaskGroup(of: Void.self) { group in
                var running = 0
                for (child, childName) in zip(contents, childNames) {
                    if running >= run.limit {
                        _ = try await group.next()
                        running -= 1
                    }
                    if Self.wasCancelled(progress) { throw CancellationError() }
                    var childTags: [FileTag]?
                    if let native {
                        childTags = NativeTagSync.reconcile(
                            stored: await TagStore.shared.tags(account: accountId, path: child.path),
                            native: native[child.path] ?? [],
                            support: support,
                            pending: false,
                            standard: standard
                        ).tags
                    }
                    let tags = childTags
                    running += 1
                    group.addTask {
                        try await self.downloadRecursively(item: child, localName: childName, to: folderURL, provider: provider, progress: progress, caseSensitive: caseSensitive, run: run, knownTags: tags)
                    }
                }
                while try await group.next() != nil {}
            }
            return folderURL
        } else {
            let localURL = try SafeLocalPath.destination(for: localName ?? item.name, in: localDirectory)
            // Its own byte count: other files are moving alongside it.
            let ticket = progress?.beginParallelFile(item.name, size: item.size)
            defer { if let ticket { progress?.endParallelFile(ticket) } }
            // Straight into the inbox: this fires per network chunk, and a
            // main-actor hop each time costs more than the figure is worth.
            let inbox = progress?.byteInbox
            let path = item.path
            try await withTransferSlot(run.slots, weight: TransferConcurrency.weight(forSize: item.size, limit: run.limit)) {
                try await provider.downloadFile(remotePath: path, to: localURL, onBytes: { bytes in
                    inbox?.addDownload(bytes)
                    ticket?.add(bytes)
                })
            }
            // Preserve original cloud modification date on the local file
            // so conflict dialogs and file listings show the correct date.
            // A Google Workspace document lands under its exported name;
            // for anything else a `Name.pdf` beside it is a sibling, which
            // must not be stamped, marked or tagged in its place.
            // Off the main thread: three file-system calls per file add up
            // over a large folder, and a slow volume stalls each of them.
            let exportExtensions = Self.exportExtensions(for: item, providerType: provider.providerType)
            let modificationDate = item.modificationDate
            let finalURL = await Task.detached(priority: .userInitiated) {
                let finalURL = exportExtensions
                    .lazy.map { localURL.appendingPathExtension($0) }
                    .first { FileManager.default.fileExists(atPath: $0.path) } ?? localURL
                try? FileManager.default.setAttributes(
                    [.modificationDate: modificationDate],
                    ofItemAtPath: finalURL.path
                )
                Quarantine.mark(finalURL)
                return finalURL
            }.value
            // The item's tags come down with it, as Finder tags on the file.
            await TagTransfer.downloaded(fromAccount: accountId, providerType: providerType, remotePath: item.path, to: finalURL, known: knownTags)
            progress?.totalBytes += item.size
            run.fileDone(progress)
            return finalURL
        }
    }

    // MARK: - Google Workspace exports

    /// The extensions a Google Workspace document can come down with. It
    /// has no bytes of its own, so the provider exports it and writes `Doc`
    /// as `Doc.docx` (or `.xlsx`, `.pptx`, `.pdf`).
    nonisolated static let googleExportExtensions = ["docx", "xlsx", "pptx", "pdf"]

    /// The extensions `item` may gain on the way down: none for anything
    /// but a Google Workspace document.
    ///
    /// Applied to every item, a folder or plain file called `Report`
    /// "already existed" whenever `Report.pdf` or `Report.docx` sat in the
    /// destination, and Replace then deleted that unrelated file. The
    /// listing carries no MIME type, but a Workspace document is the one
    /// kind of Drive file without an MD5 checksum — Drive keeps one for
    /// every file with content of its own — and is never a folder.
    nonisolated static func exportExtensions(for item: CloudFileItem, providerType: CloudProviderType?) -> [String] {
        guard providerType == .googleDrive || providerType == .googleDrivePicker,
              !item.isDirectory, item.checksum == nil else { return [] }
        return googleExportExtensions
    }

    /// Whether `url` is the exported form of the item that lands as
    /// `localName` in `directory` — `Doc.pdf` for `Doc` — rather than some
    /// other file that merely shares the stem.
    nonisolated static func isExport(_ url: URL, ofLocalName localName: String, in directory: URL, extensions: [String]) -> Bool {
        guard url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL else { return false }
        let safe = SafeLocalPath.fileName(from: localName)
        return extensions.contains { url.lastPathComponent == "\(safe).\($0)" }
    }

    // MARK: - Share links

    /// UserDefaults key recording that this account's provider refuses to
    /// serve its own direct-download URLs.
    private var directLinkBlockedKey: String { "shareLinkDirectBlocked.\(accountId.uuidString)" }

    /// Confirms the provider's direct-download URL actually serves the file
    /// to someone without an account, and drops back to the share page when
    /// it doesn't.
    ///
    /// Box hands back a `download_url` on every plan but refuses to serve it
    /// on plans without the direct-links feature ("This user is not allowed
    /// to use direct links"), so copying it unchecked would hand the user a
    /// link that fails for the recipient. The verdict is remembered per
    /// account, so this costs one extra request once, not on every share.
    /// Confirms the link works for a stranger. Where the provider offers a
    /// direct-download URL this checks that; otherwise it checks the share
    /// page itself, because a link that lands on a sign-in page is the one
    /// failure the user must not discover from the recipient.
    private func verifiedShareLink(_ link: CloudShareLink) async -> CloudShareLink {
        guard link.directDownloadURL == nil || link.directDownloadURL == link.url else {
            return await verifiedDirectLink(link)
        }
        let result = await PublicURLCheck.isReachable(link.url)
        if result.ok {
            // A public link proves the account can make them after all.
            if linksAreNotPublic { linksAreNotPublic = false }
            return link
        }
        if result.couldNotCheck {
            // The check never reached the server — a self-signed
            // certificate on a self-hosted box, a blocked port, no network.
            // Declaring the link private on that basis would be a guess,
            // and `linksAreNotPublic` would make it a sticky one, so the
            // link is handed over as the provider described it with a note
            // saying plainly what didn't happen.
            cloudFileVMLog.info("[Share] Link could not be checked for account \(self.accountId, privacy: .public)")
            return CloudShareLink(
                url: link.url,
                directDownloadURL: link.directDownloadURL,
                expiresAt: link.expiresAt,
                hasPassword: link.hasPassword,
                isPublic: link.isPublic,
                note: [link.note, L10n.format("The link couldn't be checked from here: %@", result.detail ?? L10n.text("the server didn't answer."))]
                    .compactMap { $0 }
                    .joined(separator: " ")
            )
        }
        linksAreNotPublic = true
        // Deliberately not logging `result.detail`: it carries the final
        // URL, and for S3-style accounts that is a presigned URL — a
        // working download credential. It reaches the user in the banner
        // instead, which is where it is useful and where it doesn't end up
        // in a sysdiagnose.
        cloudFileVMLog.info("[Share] Link is not publicly reachable for account \(self.accountId, privacy: .public)")
        return CloudShareLink(
            url: link.url,
            directDownloadURL: link.directDownloadURL,
            expiresAt: link.expiresAt,
            hasPassword: link.hasPassword,
            isPublic: false,
            note: [link.note, L10n.format("Checked just now: %@", result.detail ?? L10n.text("the link is not reachable without signing in."))]
                .compactMap { $0 }
                .joined(separator: " ")
        )
    }

    private func verifiedDirectLink(_ link: CloudShareLink) async -> CloudShareLink {
        guard let direct = link.directDownloadURL, direct != link.url else { return link }

        if UserDefaults.standard.bool(forKey: directLinkBlockedKey) {
            return withoutDirectDownload(link, note: L10n.text("This account can't serve direct download links, so the share page link was copied instead."))
        }

        let result = await PublicURLCheck.isReachable(direct)
        // An unanswered check is not evidence the provider refuses direct
        // links, and this verdict is written to disk and never revisited —
        // one certificate error would downgrade the account's links for
        // good.
        if result.couldNotCheck { return link }
        guard result.ok else {
            UserDefaults.standard.set(true, forKey: directLinkBlockedKey)
            cloudFileVMLog.info("[Share] Direct link rejected for account \(self.accountId, privacy: .public) — falling back to the share page")
            return withoutDirectDownload(link, note: L10n.text("This account can't serve direct download links, so the share page link was copied instead."))
        }
        return link
    }

    private func withoutDirectDownload(_ link: CloudShareLink, note: String) -> CloudShareLink {
        CloudShareLink(
            url: link.url,
            directDownloadURL: nil,
            expiresAt: link.expiresAt,
            hasPassword: link.hasPassword,
            note: [link.note, note].compactMap { $0 }.joined(separator: " ")
        )
    }

    /// Creates a public link for `item` and puts it on the clipboard.
    /// Returns the link on success, nil on failure — in which case
    /// `error` carries the server's own message, which is what the user
    /// needs: the usual reasons are an admin disabling link sharing or a
    /// password/expiry needing a paid plan.
    func createShareLink(
        for item: CloudFileItem,
        options: ShareLinkOptions,
        preferDirectDownload: Bool,
        reuseExisting: Bool = true
    ) async -> CloudShareLink? {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            error = L10n.text("Cloud account not connected")
            return nil
        }

        do {
            // A file that is already shared should hand back its existing
            // link rather than failing — that is what the user asked for.
            // `try?` flattens both "not shared" and a failed lookup to nil,
            // and either way creating is the right next step.
            var link: CloudShareLink
            if reuseExisting,
               provider.shareLinkCapabilities.canQueryExisting,
               let existing = try? await provider.existingShareLink(at: item.path) {
                link = existing
            } else {
                // Applying settings the user just chose must never hand back
                // an old link that ignores them.
                link = try await provider.createShareLink(at: item.path, options: options)
            }
            // Only remember a link for providers that can read one back.
            // S3-style accounts have no stored link at all — every share is
            // a freshly signed URL — so recording one would make the menu
            // offer "copy the existing link" for something that can't be
            // looked up.
            if provider.shareLinkCapabilities.canQueryExisting {
                shareStates[item.path] = link
            }
            noteShareOptionsAccepted(options)
            link = await verifiedShareLink(link)
            copyToPasteboard(link, preferDirectDownload: preferDirectDownload)
            return link
        } catch CloudProviderError.notAuthenticated {
            // Only a genuine 401 means the session is over. A provider that
            // refuses the *action* (403) must not send the user off to sign
            // in again while browsing and downloading plainly still work —
            // the Dropbox missing-scope case maps itself to this deliberately.
            needsReAuth = true
            shareError = CloudProviderError.unauthorized.localizedDescription
            return nil
        } catch {
            noteShareOptionsRejected(options, error: error)
            shareError = L10n.format("Couldn't create the share link: %@", shareFailureMessage(error, options: options))
            return nil
        }
    }

    /// Applies the settings chosen in the sheet. Whether that means
    /// creating or changing is decided by asking the provider *now*, not by
    /// the cached state: the cache can say "shared" for a link that was
    /// since removed elsewhere, or for a provider that can't read its own
    /// links back, and trying to change a link that isn't there fails with
    /// a message about a limitation the user never hit.
    func applyShareOptions(
        for item: CloudFileItem,
        options: ShareLinkOptions,
        preferDirectDownload: Bool
    ) async -> CloudShareLink? {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            shareError = L10n.text("Cloud account not connected")
            return nil
        }
        let capabilities = provider.shareLinkCapabilities

        var alreadyShared = false
        if capabilities.canQueryExisting {
            if let existing = try? await provider.existingShareLink(at: item.path) {
                shareStates[item.path] = existing
                alreadyShared = true
            } else {
                shareStates[item.path] = CloudShareLink?.none
            }
        }

        if alreadyShared && capabilities.canUpdate {
            return await updateShareLink(for: item, options: options, preferDirectDownload: preferDirectDownload)
        }
        return await createShareLink(
            for: item,
            options: options,
            preferDirectDownload: preferDirectDownload,
            reuseExisting: false
        )
    }

    /// Marks the panel as needing a sign-in and tells the rest of the app,
    /// so the sidebar's connection dot stops claiming everything is fine
    /// while this panel says otherwise (issue #46).
    private func flagNeedsReAuthentication() {
        needsReAuth = true
        reportedSignInProblem = true
        NotificationCenter.default.post(
            name: .cloudAccountNeedsReAuthentication,
            object: nil,
            userInfo: ["accountId": accountId]
        )
    }

    /// Re-copies the link a file already has.
    func copyExistingShareLink(for item: CloudFileItem, preferDirectDownload: Bool) async -> CloudShareLink? {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return nil }
        // A provider that can't read its links back can still make one, and
        // that is what the user asked for.
        guard provider.shareLinkCapabilities.canQueryExisting else {
            return await createShareLink(
                for: item,
                options: .default,
                preferDirectDownload: preferDirectDownload
            )
        }
        do {
            guard let link = try await provider.existingShareLink(at: item.path) else {
                // Someone removed it elsewhere in the meantime.
                shareStates[item.path] = CloudShareLink?.none
                shareError = L10n.text("This file is no longer shared.")
                return nil
            }
            shareStates[item.path] = link
            let checked = await verifiedShareLink(link)
            copyToPasteboard(checked, preferDirectDownload: preferDirectDownload)
            return checked
        } catch {
            shareError = L10n.format("Couldn't read this file's share link: %@", error.localizedDescription)
            return nil
        }
    }

    /// Applies new settings (password, expiry, download permission) to an
    /// existing link.
    func updateShareLink(
        for item: CloudFileItem,
        options: ShareLinkOptions,
        preferDirectDownload: Bool
    ) async -> CloudShareLink? {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return nil }
        do {
            var link = try await provider.updateShareLink(at: item.path, options: options)
            shareStates[item.path] = link
            noteShareOptionsAccepted(options)
            link = await verifiedShareLink(link)
            copyToPasteboard(link, preferDirectDownload: preferDirectDownload)
            return link
        } catch {
            noteShareOptionsRejected(options, error: error)
            shareError = L10n.format("Couldn't change sharing: %@", shareFailureMessage(error, options: options))
            return nil
        }
    }

    /// Records that an option this account refused before now works — plans
    /// get upgraded, and the sheet shouldn't keep hiding it.
    private func noteShareOptionsAccepted(_ options: ShareLinkOptions) {
        if options.password?.isEmpty == false, rejectedPassword { rejectedPassword = false }
        if options.expiry != nil, rejectedExpiry { rejectedExpiry = false }
    }

    /// Remembers an option the provider refused, but only for refusals that
    /// look like a plan or policy limit — a typo'd password or a network
    /// blip must not permanently hide the control.
    private func noteShareOptionsRejected(_ options: ShareLinkOptions, error: Error) {
        let text = error.localizedDescription.lowercased()
        let planRefusal = ["forbidden", "not_authorized", "not authorized", "settings_error",
                           "403", "payment", "upgrade", "premium", "plan", "subscription"]
        guard planRefusal.contains(where: text.contains) else { return }
        if options.password?.isEmpty == false { rejectedPassword = true }
        if options.expiry != nil { rejectedExpiry = true }
    }

    /// Adds the missing "why" to a bare refusal like Box's "Forbidden".
    private func shareFailureMessage(_ error: Error, options: ShareLinkOptions) -> String {
        let base = error.localizedDescription
        let usedPassword = options.password?.isEmpty == false
        let usedExpiry = options.expiry != nil
        guard usedPassword || usedExpiry else { return base }
        let text = base.lowercased()
        let planRefusal = ["forbidden", "not_authorized", "not authorized", "settings_error",
                           "403", "payment", "upgrade", "premium", "plan", "subscription"]
        guard planRefusal.contains(where: text.contains) else { return base }
        let what: String
        switch (usedPassword, usedExpiry) {
        case (true, true): what = L10n.text("a password and an expiry date")
        case (true, false): what = L10n.text("a password")
        default: what = L10n.text("an expiry date")
        }
        return base + "\n\n" + L10n.format(
            "This account refused %@ for the link. Most providers only offer these on paid plans. Sharing without them will still work, and these options are now hidden for this account.",
            what
        )
    }

    /// Withdraws the public link. Returns true on success.
    @discardableResult
    func stopSharing(_ item: CloudFileItem) async -> Bool {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else { return false }
        do {
            try await provider.removeShareLink(at: item.path)
            shareStates[item.path] = CloudShareLink?.none
            return true
        } catch {
            shareError = L10n.format("Couldn't stop sharing: %@", error.localizedDescription)
            return false
        }
    }

    /// Looks up whether `item` is shared, so the context menu can offer the
    /// right actions. Cheap to call repeatedly: a path already known is not
    /// asked about again.
    func refreshShareState(for item: CloudFileItem) async {
        guard !shareStates.keys.contains(item.path) else { return }
        guard let provider = await SyncEngine.shared.provider(for: accountId),
              provider.shareLinkCapabilities.canQueryExisting else { return }
        // `try?` flattens a lookup failure and "not shared" into the same
        // nil, and both mean the menu should offer to create a link.
        let link = try? await provider.existingShareLink(at: item.path)
        shareStates[item.path] = link
    }

    private func copyToPasteboard(_ link: CloudShareLink, preferDirectDownload: Bool) {
        let url = preferDirectDownload ? link.preferredURL : link.url
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.absoluteString, forType: .string)
    }

    /// Watches `localURL`, the opened copy of `item`, so a save in the app
    /// it opened in goes back to the account. Not for a file inside an
    /// archive, which has its own way back, nor for a Google document,
    /// which opens as an export (a `.docx` of a Doc) that isn't the file.
    func watchForEdits(
        _ localURL: URL,
        of item: CloudFileItem,
        report: @escaping @MainActor (TransferProgress) -> Void
    ) {
        guard archiveSession == nil,
              Self.exportExtensions(for: item, providerType: providerType).isEmpty else { return }
        // Strong: a panel's view model lives as long as its account does.
        EditedCopyUploader.shared.watch(localURL, accountId: accountId, item: item, report: report) { folder in
            guard self.currentPath == folder else { return }
            Task { await self.loadDirectory() }
        }
    }

    func downloadToTemp(_ item: CloudFileItem) async -> URL? {
        // Inside an archive the file is unpacked rather than downloaded —
        // the provider has never heard of this path. Everything that wants a
        // local copy (opening, Quick Look, the drag-out fallback) comes
        // through here, so this one branch covers them all.
        if let session = archiveSession, let inner = archiveInnerPath(for: item.path) {
            do {
                return try await session.materialise(innerPaths: [inner], openedExternally: true).first
            } catch {
                archiveError = error.localizedDescription
                return nil
            }
        }
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            cloudFileVMLog.debug("QuickLook: no provider for account \(self.accountId, privacy: .public)")
            return nil
        }

        // Use the parent path as subdirectory to avoid collisions between
        // files with the same name in different folders
        let parentPath = (item.path as NSString).deletingLastPathComponent
        let safeParent = parentPath
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let cacheDir = tempDownloadDir.appendingPathComponent(safeParent, isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        // Quick Look / Open staging: same untrusted name, same guard.
        guard let localURL = try? SafeLocalPath.destination(for: item.name, in: cacheDir) else { return nil }

        // Use the cached copy if size AND modification date match — size alone
        // isn't enough, since a re-uploaded file with identical bytes would
        // return stale-decrypted content from a prior build. A copy saved over
        // since FileFluss wrote it holds the user's edits: it's kept aside,
        // never deleted.
        if FileManager.default.fileExists(atPath: localURL.path) {
            let uploader = EditedCopyUploader.shared
            // A save on its way to the account: open it as it is, never
            // download over it.
            if uploader.hasPendingEdit(localURL) { return localURL }
            let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
            // An edit already uploaded is later than nothing on the account
            // only by date; it is the current version all the same.
            let decision: CachedCopyDecision = uploader.isUploadedCopy(localURL, of: item) ? .reuse : CachedCopyDecision.decide(
                localSize: attrs?[.size] as? Int64 ?? -1,
                localModified: attrs?[.modificationDate] as? Date,
                remoteSize: item.size,
                remoteModified: item.modificationDate
            )
            switch decision {
            case .reuse:
                // A copy cached by an earlier version went unmarked.
                Quarantine.mark(localURL)
                return localURL
            case .refresh:
                try? FileManager.default.removeItem(at: localURL)
            case .preserveEditsThenRefresh:
                do {
                    let kept = try CachedCopyDecision.preserve(localURL)
                    preservedEdit = PreservedEdit(fileName: item.name, url: kept)
                    SupportLogger.shared.log("open: kept an edited copy of \(item.name) before downloading it again", category: cloudCategory)
                } catch {
                    // Never write over it: open the user's version as it is.
                    SupportLogger.shared.log("open: an edited copy of \(item.name) couldn't be moved aside (\(error.localizedDescription)); opening it as it is", category: cloudCategory)
                    return localURL
                }
            }
        }
        // Only a Google Workspace document comes down under another name.
        // For anything else `Name.pdf` in this folder is a sibling, and
        // opening `Name` must not open that instead.
        let exportExtensions = Self.exportExtensions(for: item, providerType: provider.providerType)
        for ext in exportExtensions {
            let converted = localURL.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: converted.path) {
                Quarantine.mark(converted)
                return converted
            }
        }

        do {
            try await provider.downloadFile(remotePath: item.path, to: localURL)
            // Google Workspace files get written with an appended extension
            let finalURL = exportExtensions
                .lazy.map { localURL.appendingPathExtension($0) }
                .first { FileManager.default.fileExists(atPath: $0.path) } ?? localURL
            try? FileManager.default.setAttributes(
                [.modificationDate: item.modificationDate],
                ofItemAtPath: finalURL.path
            )
            EditedCopyUploader.shared.didDownload(finalURL, item: item)
            // Everything that opens a cloud file comes through here — a
            // double-click, Open With, Quick Look, browsing a cloud archive —
            // and the copy is as much a download as one from a browser.
            // Without the mark Gatekeeper never looks at it, and a `.dmg`,
            // a `.terminal` file or an app in a shared folder would run
            // unchecked.
            Quarantine.mark(finalURL)
            return finalURL
        } catch {
            cloudFileVMLog.error("QuickLook download failed for \(item.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Upload

    /// `replacing` names, by upload name, items a caller has already decided
    /// to overwrite. It's how a transfer that resolved its conflicts up front
    /// gets the same safe replacement as the dialog here.
    func uploadFiles(from urls: [URL], toPath: String? = nil, progress: TransferProgress? = nil, skipConflictCheck: Bool = false, replacing: [String: CloudFileItem] = [:]) async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            SupportLogger.shared.log("uploadFiles aborted: provider unavailable", category: cloudCategory, level: .error)
            self.actionError = "Cloud account not connected"
            progress?.isComplete = true
            return
        }
        SupportLogger.shared.log("uploadFiles start: \(urls.count) item(s) → \(toPath ?? currentPath)", category: cloudCategory)

        let remoteBase = toPath ?? currentPath
        let existingItems: [CloudFileItem]
        if skipConflictCheck {
            existingItems = []
        } else if let toPath, toPath != currentPath {
            do {
                existingItems = try await provider.listDirectory(at: toPath)
            } catch {
                // Not knowing what's there isn't the same as nothing being
                // there: going on would overwrite without asking.
                let message = L10n.format("Couldn't check the destination for items with the same name: %@", error.localizedDescription)
                self.actionError = message
                progress?.failAll(urls.map(\.lastPathComponent), error: message)
                return
            }
        } else {
            existingItems = items
        }
        let existingByName = Dictionary(existingItems.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        progress?.transferredFileNames = urls.map(\.lastPathComponent)
        progress?.isCloudUpload = true

        // Which items are folders, and the bytes to send for byte-weighted
        // progress. Sizing a folder walks every file in it, and done here
        // on the main actor a 100,000-file folder froze the app for seconds
        // before the first byte went out. The walk runs alongside the
        // upload instead; until it reports, the bar counts files.
        if let progress {
            let wantsBytes = progress.isCloudToCloud != true
            let toInspect = urls
            Task {
                let inspected = await Task.detached(priority: .userInitiated) {
                    Self.inspectUploadSources(toInspect, measuringBytes: wantsBytes)
                }.value
                progress.transferredFolderNames = inspected.folderNames
                if wantsBytes, !progress.isComplete {
                    progress.expectedBytesSingle = inspected.bytes
                    progress.expectedFiles = inspected.files
                }
            }
        }

        var applyToAllChoice: ConflictChoice?
        let run = TransferRun()

        // Conflicts are settled here, one question at a time and in order;
        // each item then uploads in a task of its own while the next is
        // looked at. At most `run.limit` items are under way at once.
        await withTaskGroup(of: Void.self) { group in
            var running = 0
            for (index, url) in urls.enumerated() {
                if Self.wasCancelled(progress) { break }
                if running >= run.limit, await group.next() != nil { running -= 1 }
                if Self.wasCancelled(progress) { break }
                let name = url.lastPathComponent
                // The name the item gets on the account: one it accepts, which
                // "Keep Both" may change further.
                let remoteName = Self.remoteName(for: name, on: provider.providerType)
                var uploadName = remoteName
                var itemToReplace = replacing[name]
                if let existing = existingByName[remoteName], !skipConflictCheck {
                    let choice: ConflictChoice
                    if let saved = applyToAllChoice {
                        choice = saved
                    } else {
                        let remaining = urls[(index + 1)...].filter { existingByName[Self.remoteName(for: $0.lastPathComponent, on: provider.providerType)] != nil }.count
                        let sourceInfo = FileManagerViewModel.localFileInfo(at: url)
                        let resolution = await ConflictPrompter.shared.ask(PendingConflict(
                            source: sourceInfo,
                            destination: ConflictFileInfo(name: existing.name, date: existing.modificationDate, size: existing.size, fileExtension: (existing.name as NSString).pathExtension, localURL: nil),
                            remainingConflicts: remaining,
                            direction: self.conflictDirection
                        ))
                        choice = resolution.choice
                        if resolution.applyToAll { applyToAllChoice = choice }
                    }
                    // Stop: nothing more starts; what is under way finishes.
                    if choice == .stop { break }
                    switch choice {
                    case .skip:
                        progress?.recordSkip(name)
                        run.itemSettled(progress)
                        continue
                    case .keepBoth:
                        // Uploaded straight from the original under the new
                        // name. A renamed copy in staging used to be made first,
                        // on the main actor, which froze the app for the whole
                        // copy of a large file and left the copy behind whenever
                        // the upload failed.
                        uploadName = Self.uniqueCloudName(for: remoteName, existing: Set(existingByName.keys))
                    case .replace:
                        itemToReplace = existing
                    case .stop:
                        break
                    }
                }

                running += 1
                let upload = TopLevelUpload(url: url, uploadName: uploadName, replacing: itemToReplace)
                group.addTask {
                    await self.uploadTopLevel(upload, to: remoteBase, provider: provider, progress: progress, run: run)
                }
            }
            await group.waitForAll()
        }

        if !(progress?.isCloudToCloud ?? false) {
            progress?.endTime = Date()
            progress?.isComplete = true
        }
        await loadDirectory()
    }

    /// How one item inside an uploaded folder went: how many files it took
    /// up, or why it failed. A struct, not a tuple; see where it's made.
    private struct FolderChildOutcome: Sendable {
        let name: String
        let result: Result<Int, any Error>
    }

    /// One selected item on its way up, as the conflict check left it.
    private struct TopLevelUpload: Sendable {
        let url: URL
        /// The name it gets on the account; "Keep Both" changes it.
        let uploadName: String
        /// What it replaces there, if anything.
        let replacing: CloudFileItem?
    }

    /// The files of a folder upload that failed while the rest went on, by
    /// their path inside the folder, and how many files the folder held.
    struct FolderUploadFailure: Error {
        struct Failure {
            var path: String
            var reason: String
        }
        var failures: [Failure]
        var fileCount: Int
        /// Set when the folder was to replace an item: a failure takes the
        /// new copy away again, so nothing arrived.
        var rolledBack = false

        /// True when some files arrived: the folder is there, only incomplete.
        var isPartial: Bool { !rolledBack && fileCount > failures.count }

        /// The first failure, with the file's name on a line of its own and
        /// the reason below it:
        ///
        ///     1 of 96 files failed: “Report⏎.docx”
        ///     NextCloud doesn't accept line breaks …
        var summary: String {
            let first = failures.first
            let line = L10n.format(
                "%@ of %@ files failed: %@",
                "\(failures.count)",
                "\(max(fileCount, failures.count))",
                L10n.format("“%@”", CloudFileManagerViewModel.visibleName(first?.path ?? ""))
            )
            guard let reason = first?.reason else { return line }
            return line + "\n" + reason
        }
    }

    /// The name `name` gets on an account of this type: NextCloud refuses
    /// line breaks and other control characters, so a copy goes up with
    /// them turned into spaces rather than not at all.
    nonisolated static func remoteName(for name: String, on providerType: CloudProviderType) -> String {
        providerType == .nextCloud ? NextCloudAPIClient.acceptableName(name) : name
    }

    /// `name` with its line breaks and other control characters shown, for
    /// a message: a line break as ⏎, the rest as their Unicode pictures.
    nonisolated static func visibleName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D: scalars.append("⏎")
            case 0x00..<0x20: scalars.append(Unicode.Scalar(0x2400 + scalar.value)!)
            case 0x7F: scalars.append("␡")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// Records a result for a folder some of whose files failed: partial
    /// when the rest arrived, failed when none did.
    private static func recordFolderFailure(_ failure: FolderUploadFailure, name: String, progress: TransferProgress?) {
        if failure.isPartial {
            progress?.recordPartial(name, error: failure.summary, failedFiles: failure.failures.count, fileCount: failure.fileCount)
        } else {
            progress?.recordFailure(name, error: failure.summary)
        }
    }

    /// Notes that `name` went up as `remoteName`, if the account changed it.
    private static func noteRename(of name: String, to remoteName: String, progress: TransferProgress?) {
        guard remoteName != name else { return }
        progress?.recordNote(L10n.format("“%@” was uploaded as “%@”: NextCloud doesn't accept line breaks or other control characters in names.", visibleName(name), remoteName))
    }

    /// Uploads one selected item and records how it went.
    private func uploadTopLevel(_ upload: TopLevelUpload, to remoteBase: String, provider: any CloudProvider, progress: TransferProgress?, run: TransferRun) async {
        let url = upload.url
        let name = url.lastPathComponent
        let uploadName = upload.uploadName
        let uploadPath = remoteBase == "/" ? "/\(uploadName)" : "\(remoteBase)/\(uploadName)"
        defer { run.itemSettled(progress) }
        do {
            if let itemToReplace = upload.replacing {
                do {
                    try await provider.replacingItem(at: itemToReplace.path, finalName: uploadName) { temporaryPath in
                        try await uploadItem(url, to: temporaryPath, shownName: uploadName, provider: provider, progress: progress, run: run)
                    }
                } catch var folder as FolderUploadFailure {
                    folder.rolledBack = true
                    throw folder
                }
            } else {
                try await uploadItem(url, to: uploadPath, shownName: uploadName, provider: provider, progress: progress, run: run)
            }
            Self.noteRename(of: name, to: Self.remoteName(for: name, on: provider.providerType), progress: progress)
            // The Finder tags of what was uploaded become the tags of
            // the items on the account. Read from the original, under
            // the name the upload ended up with.
            await TagTransfer.uploaded(
                from: url,
                toAccount: accountId,
                providerType: providerType,
                remotePath: uploadPath
            )
            progress?.recordSuccess(name)
        } catch {
            if Self.wasCancelled(progress) {
                progress?.recordSkip(name)
                return
            }
            if let folder = error as? FolderUploadFailure {
                self.actionError = folder.summary
                Self.recordFolderFailure(folder, name: name, progress: progress)
            } else {
                self.actionError = error.localizedDescription
                progress?.recordFailure(name, error: error.localizedDescription)
            }
            // The other items go on, so a single bad file (e.g. a >4 GiB
            // upload that the provider rejects) doesn't cancel the batch.
        }
    }

    /// Uploads one local item to `itemRemotePath`, a folder with all that
    /// is in it. `shownName` is the name a file shows in the progress row
    /// when it differs from its own: the new name "Keep Both" gave it.
    ///
    /// A folder is created before anything goes into it; its contents then
    /// go up a few at a time. A file that fails doesn't stop the others: the
    /// folder throws a `FolderUploadFailure` naming every one once the rest
    /// are up, so a move still keeps the original. Only what makes the rest
    /// pointless (cancelling, signing out, a full account) ends it early.
    ///
    /// Returns how many files it uploaded or tried to.
    @discardableResult
    private func uploadItem(_ url: URL, to itemRemotePath: String, shownName: String? = nil, provider: any CloudProvider, progress: TransferProgress?, run: TransferRun) async throws -> Int {
        if Self.wasCancelled(progress) { throw CancellationError() }
        // Stat and list off the main actor; see `inspectLocalUploadItem`.
        guard let local = try await Self.inspectLocalUploadItem(url) else {
            cloudFileVMLog.debug("Upload: file not found, skipping \(url.path, privacy: .public)")
            return 0
        }

        if local.isDirectory {
            cloudFileVMLog.debug("Upload: creating directory \(itemRemotePath, privacy: .public)")
            try await withTransferSlot(run.slots) {
                do {
                    try await provider.createDirectory(at: itemRemotePath)
                } catch let error as CloudProviderError {
                    switch error {
                    case .notAuthenticated, .unauthorized:
                        throw error // Auth errors must propagate
                    default:
                        // Folder may already exist — continue uploading contents
                        cloudFileVMLog.debug("Upload: create directory failed (may already exist) \(itemRemotePath, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            let contents = local.children
            cloudFileVMLog.debug("Upload: directory \(url.lastPathComponent, privacy: .public) has \(contents.count) items")
            var fileCount = 0
            var failures: [FolderUploadFailure.Failure] = []
            var arrived: [String] = []
            var fatal: (any Error)?
            await withTaskGroup(of: FolderChildOutcome.self) { group in
                func settle(_ done: FolderChildOutcome) {
                    switch done.result {
                    case .success(let count):
                        fileCount += count
                        arrived.append(done.name)
                    case .failure(let folder as FolderUploadFailure):
                        fileCount += folder.fileCount
                        failures += folder.failures.map { .init(path: "\(done.name)/\($0.path)", reason: $0.reason) }
                    case .failure(let error) where Self.endsFolderUpload(error):
                        if fatal == nil { fatal = error }
                    case .failure(let error):
                        fileCount += 1
                        failures.append(.init(path: done.name, reason: error.localizedDescription))
                    }
                }
                var running = 0
                for child in contents {
                    if running >= run.limit, let done = await group.next() {
                        running -= 1
                        settle(done)
                    }
                    if fatal != nil || Self.wasCancelled(progress) { break }
                    let name = child.lastPathComponent
                    let remoteName = Self.remoteName(for: name, on: provider.providerType)
                    let childPath = itemRemotePath == "/" ? "/\(remoteName)" : "\(itemRemotePath)/\(remoteName)"
                    running += 1
                    group.addTask {
                        // The outcome is put together after the do/catch and
                        // returned from this one place. Returned from inside
                        // it as a tuple, the optimizer of Swift 6.3 and 6.4
                        // loses it in Release builds: the loop below ended
                        // with files still on their way, the folder counted
                        // as done without them, and the app crashed when they
                        // finished (swiftlang/swift#92698, #93208; fixed in
                        // 6.5). See `TaskResultShapeTests`.
                        let result: Result<Int, any Error>
                        do {
                            result = .success(try await self.uploadItem(child, to: childPath, provider: provider, progress: progress, run: run))
                        } catch {
                            result = .failure(error)
                        }
                        return FolderChildOutcome(name: name, result: result)
                    }
                }
                for await done in group { settle(done) }
            }
            for name in arrived {
                Self.noteRename(of: name, to: Self.remoteName(for: name, on: provider.providerType), progress: progress)
            }
            if let fatal { throw fatal }
            if Self.wasCancelled(progress) { throw CancellationError() }
            if !failures.isEmpty {
                cloudFileVMLog.error("Upload: \(failures.count) of \(fileCount) file(s) in \(itemRemotePath, privacy: .public) failed")
                throw FolderUploadFailure(failures: failures, fileCount: fileCount)
            }
            return fileCount
        } else {
            let fileBytes = local.size
            // Its own byte count: other files are moving alongside it.
            let ticket = progress?.beginParallelFile(shownName ?? url.lastPathComponent, size: fileBytes)
            defer { if let ticket { progress?.endParallelFile(ticket) } }

            // Pre-flight: reject oversized files locally before sending
            // any bytes. Saves the user from a multi-gigabyte upload that
            // the server would refuse anyway.
            try await CloudProviderError.enforceUploadSizeLimit(url, provider: provider)

            cloudFileVMLog.debug("Upload: \(url.lastPathComponent, privacy: .public) (\(fileBytes) bytes) → \(itemRemotePath, privacy: .public)")
            let inbox = progress?.byteInbox
            let modificationDate = local.modificationDate
            try await withTransferSlot(run.slots, weight: TransferConcurrency.weight(forSize: fileBytes, limit: run.limit)) {
                try await provider.uploadFile(from: url, to: itemRemotePath, onBytes: { bytes in
                    inbox?.addUpload(bytes)
                    ticket?.add(bytes)
                })
                // Preserve the source file's modification date on the
                // newly-uploaded remote so cross-source transfers behave
                // like Finder — only content changes update "Date Modified".
                // For cloud→local→cloud transfers the local mtime was set
                // to the original source mtime during download (see
                // downloadRecursively), so this carries it through.
                if let modificationDate {
                    try? await provider.setModificationDate(at: itemRemotePath, to: modificationDate)
                }
            }
            cloudFileVMLog.debug("Upload: success \(url.lastPathComponent, privacy: .public)")
            progress?.totalBytes += fileBytes
            run.fileDone(progress)
            return 1
        }
    }

    /// Errors after which the rest of a folder would fail the same way, or
    /// shouldn't be tried: the user stopped, the sign-in is gone, the account
    /// is full.
    nonisolated static func endsFolderUpload(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        switch error as? CloudProviderError {
        case .notAuthenticated, .unauthorized, .invalidCredentials, .quotaExceeded:
            return true
        default:
            return false
        }
    }

    // MARK: - Intra-cloud transfer (drag/drop onto subfolder of same account)

    /// Move or copy items from the current folder into another folder of the same cloud account.
    /// Tries a server-side move/copy first (no bytes touch the user's machine);
    /// falls back to download+upload+delete when the provider doesn't support
    /// it. Pre-flight conflict resolution runs in both cases.
    func transferItemsToSubfolder(
        _ sourceItems: [CloudFileItem],
        targetPath: String,
        deleteFromSource: Bool,
        progress: TransferProgress?
    ) async {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            SupportLogger.shared.log("transferItemsToSubfolder aborted: provider unavailable", category: cloudCategory, level: .error)
            progress?.endTime = Date(); progress?.isComplete = true; return
        }
        SupportLogger.shared.log("transferItemsToSubfolder \(sourceItems.count) item(s) → \(targetPath) (deleteSource=\(deleteFromSource))", category: cloudCategory)

        let targetSiblings: [CloudFileItem]
        do {
            targetSiblings = try await provider.listDirectory(at: targetPath)
        } catch {
            // Not knowing what's there isn't the same as nothing being there:
            // going on would overwrite without asking.
            let message = L10n.format("Couldn't check the destination for items with the same name: %@", error.localizedDescription)
            self.actionError = message
            progress?.failAll(sourceItems.map(\.name), error: message)
            return
        }
        let resolutions = await preFlightConflictCheck(sourceItems: sourceItems, against: targetSiblings)
        let itemsToTransfer = resolutions.filter { $0.1 != .skip }.map(\.0)
        for (item, result) in resolutions where result == .skip {
            progress?.recordSkip(item.name)
        }
        guard !itemsToTransfer.isEmpty else {
            progress?.endTime = Date(); progress?.isComplete = true; return
        }
        let resolutionByName = Dictionary(resolutions.map { ($0.0.name, $0.1) }, uniquingKeysWith: { _, last in last })

        // Fast path: ask the provider to do the move/copy server-side. This
        // is what the user actually wants for an intra-cloud relocation —
        // nothing leaves the cloud. If the provider returns .notImplemented
        // we fall through to the legacy download+upload path below.
        if await tryServerSideTransfer(
            items: itemsToTransfer,
            targetPath: targetPath,
            targetSiblings: targetSiblings,
            resolutionByName: resolutionByName,
            deleteFromSource: deleteFromSource,
            provider: provider,
            progress: progress
        ) {
            await loadDirectory()
            progress?.endTime = Date()
            progress?.isComplete = true
            return
        }

        var expectedBytes: Int64 = 0
        for item in itemsToTransfer {
            if item.isDirectory {
                expectedBytes += (try? await provider.folderSize(at: item.path)) ?? 0
            } else {
                expectedBytes += item.size
            }
        }

        let tempDir = StagingLocation.stagingDirectory(prefix: "intra-cloud")
        defer { StagingLocation.removeInBackground(tempDir) }

        if let progress {
            progress.isCloudToCloud = true
            progress.currentPhase = .downloading
            progress.downloadStartTime = Date()
            progress.expectedBytesDownload = expectedBytes
            progress.expectedBytesUpload = expectedBytes
        }

        // Only what downloaded in full goes on. A failed folder still has a
        // partial copy in staging, which must not upload and pass for it.
        // Where each item landed, as the download reports it: on a disk that
        // ignores case the path rebuilt from `Readme.md` would also find a
        // staged `README.md`, and upload that in its place.
        let staged = await downloadItemsLocating(itemsToTransfer, to: tempDir, progress: progress, skipConflictCheck: true, keepingVaultsEncrypted: true)
        progress?.downloadEndTime = Date()

        let existingNames = Set(targetSiblings.map(\.name))
        var clashRenamed: Set<String> = []
        let stagedItems: [(item: CloudFileItem, url: URL)] = itemsToTransfer.compactMap { item -> (item: CloudFileItem, url: URL)? in
            guard let landed = staged[item.id] else { return nil }
            let url = landed.url
            // Staged as "name (2)" next to a sibling of the same name: it
            // goes up under that name, and replaces nothing.
            if landed.renamedForClash {
                clashRenamed.insert(item.id)
                return (item, url)
            }

            if resolutionByName[item.name] == .keepBoth {
                let uniqueName = Self.uniqueCloudName(for: url.lastPathComponent, existing: existingNames)
                let renamed = tempDir.appendingPathComponent(uniqueName)
                do {
                    try FileManager.default.moveItem(at: url, to: renamed)
                    return (item, renamed)
                } catch {
                    return (item, url)
                }
            }
            return (item, url)
        }

        if let progress {
            progress.currentPhase = .uploading
            progress.completedItems = 0
            progress.clearCurrentFile()
            progress.uploadStartTime = Date()
        }

        // A folder's contents go up a few at a time, as in `uploadFiles`.
        let run = TransferRun()
        var landed: Set<String> = []
        var landedFolders: [(from: String, to: String)] = []
        for (item, url) in stagedItems {
            if progress?.isCancelled == true || Task.isCancelled { break }
            do {
                if resolutionByName[item.name] == .replace, !clashRenamed.contains(item.id),
                   let existing = targetSiblings.first(where: { $0.name == item.name }) {
                    do {
                        try await provider.replacingItem(at: existing.path, finalName: url.lastPathComponent) { temporaryPath in
                            try await uploadItem(url, to: temporaryPath, provider: provider, progress: progress, run: run)
                        }
                    } catch var folder as FolderUploadFailure {
                        folder.rolledBack = true
                        throw folder
                    }
                } else {
                    let remotePath = targetPath == "/" ? "/\(url.lastPathComponent)" : "\(targetPath)/\(url.lastPathComponent)"
                    // A vault still open in this place is gone: see `CloudToCloudTransfer`.
                    try await uploadItem(url, to: remotePath, provider: provider.keepingVaultsEncrypted(in: remotePath), progress: progress, run: run)
                }
                landed.insert(item.name)
                if item.isDirectory {
                    let arrived = targetPath == "/" ? "/\(url.lastPathComponent)" : "\(targetPath)/\(url.lastPathComponent)"
                    landedFolders.append((item.path, arrived))
                    let vaults = await Task.detached { CryptomatorVaultProvider.vaultFolders(in: url) }.value
                    for inner in vaults { await tagsFollowCopy(from: item.path + inner, to: arrived + inner) }
                    await vaultsArrived(vaults.map { arrived + $0 })
                }
                progress?.recordSuccess(item.name)
            } catch let folder as FolderUploadFailure {
                self.actionError = folder.summary
                Self.recordFolderFailure(folder, name: item.name, progress: progress)
            } catch {
                self.actionError = error.localizedDescription
                progress?.recordFailure(item.name, error: error.localizedDescription)
            }
        }

        progress?.uploadEndTime = Date()
        progress?.totalBytes = (progress?.downloadBytes ?? 0) + (progress?.uploadBytes ?? 0)

        if deleteFromSource {
            // A move may only delete what arrived.
            let transferred = itemsToTransfer.filter { landed.contains($0.name) }
            if !transferred.isEmpty {
                for folder in landedFolders {
                    await SyncEngine.shared.folderMoved(accountId: accountId, from: folder.from, toAccount: accountId, to: folder.to)
                }
                await deleteItems(transferred)
            }
        }

        await loadDirectory()

        progress?.endTime = Date()
        progress?.isComplete = true
    }

    // MARK: - Quick Look

    func toggleQuickLook() {
        // If panel is already visible, close it (instant toggle)
        if let panel = QLPreviewPanel.shared(), panel.isVisible {
            panel.orderOut(nil)
            return
        }

        let fileItems = selectedItems.filter { !$0.isDirectory }
        guard !fileItems.isEmpty else { return }

        quickLookTask?.cancel()
        quickLookTask = Task {
            var urls: [URL] = []
            for item in fileItems {
                guard !Task.isCancelled else { return }
                if let url = await downloadToTemp(item) {
                    urls.append(url)
                }
            }
            guard !Task.isCancelled, !urls.isEmpty else { return }
            quickLookController.urls = urls
            quickLookController.toggle()
        }
    }

    func updateQuickLookSelection() {
        let fileItems = selectedItems.filter { !$0.isDirectory }
        guard !fileItems.isEmpty else {
            quickLookController.updateAndReload(urls: [])
            return
        }
        // Previewing means downloading, so only do it while the preview is
        // open: otherwise clicking a 4 GB video would fetch 4 GB.
        // `toggleQuickLook` fetches for itself when the panel opens.
        guard quickLookController.isPanelVisible else { return }

        quickLookTask?.cancel()
        quickLookTask = Task {
            var urls: [URL] = []
            for item in fileItems {
                guard !Task.isCancelled else { return }
                if let url = await downloadToTemp(item) {
                    urls.append(url)
                }
            }
            guard !Task.isCancelled else { return }
            quickLookController.updateAndReload(urls: urls)
        }
    }

    // MARK: - Server-side transfer (fast path for intra-account move/copy)

    /// Try to perform the move/copy entirely on the cloud side. Returns
    /// `true` if it succeeded for at least one item — in which case all
    /// items were attempted and per-item results were recorded on
    /// `progress`. Returns `false` if the provider doesn't support
    /// server-side moves at all (`.notImplemented` on the very first item),
    /// signalling the caller to fall back to download+upload.
    private func tryServerSideTransfer(
        items: [CloudFileItem],
        targetPath: String,
        targetSiblings: [CloudFileItem],
        resolutionByName: [String: PreFlightResult],
        deleteFromSource: Bool,
        provider: any CloudProvider,
        progress: TransferProgress?
    ) async -> Bool {
        // Probe the provider on the first item. If it throws .notImplemented
        // we bail before doing anything visible. Any other error is reported
        // per-item and we keep going (rest of the batch may still succeed).
        progress?.expectedBytesSingle = 0
        progress?.expectedBytesDownload = 0
        progress?.expectedBytesUpload = 0
        progress?.isCloudToCloud = false

        var providerSupports = true
        let existingNames = Set(targetSiblings.map(\.name))

        // A copy of a folder, to a provider whose server-side copy handles
        // one file at a time, has to be declined now rather than part way
        // through. Falling back mid-batch would hand the whole list to the
        // download-and-upload path, including the items already copied.
        if !deleteFromSource,
           items.contains(where: { $0.isDirectory }),
           await provider.canCopyDirectoriesServerSide == false {
            SupportLogger.shared.log(
                "server-side copy can't take a folder on this provider — falling back before copying anything",
                category: cloudCategory
            )
            return false
        }

        for (index, item) in items.enumerated() {
            if progress?.isCancelled == true || Task.isCancelled { return providerSupports }
            progress?.beginFile(item.name, size: item.size)

            // Determine the destination path. KeepBoth → unique name.
            let resolution = resolutionByName[item.name] ?? .transfer
            var destName = item.name
            if resolution == .keepBoth {
                destName = Self.uniqueCloudName(for: item.name, existing: existingNames)
            }
            let destPath = targetPath == "/" ? "/\(destName)" : "\(targetPath)/\(destName)"
            let existing = resolution == .replace ? targetSiblings.first(where: { $0.name == item.name }) : nil

            do {
                // Replace sets the old item aside rather than deleting it, so
                // a move that fails, or a provider that turns out not to
                // support moves at all, can put it back.
                var setAside: String?
                if let existing {
                    let name = FileSystemService.temporaryReplacementName(for: item.name)
                    try await provider.renameItem(at: existing.path, to: name)
                    setAside = targetPath == "/" ? "/\(name)" : "\(targetPath)/\(name)"
                }
                do {
                    if deleteFromSource {
                        SupportLogger.shared.log("server-side move \(item.path) → \(destPath)", category: cloudCategory)
                        try await provider.moveItem(at: item.path, toPath: destPath)
                    } else {
                        SupportLogger.shared.log("server-side copy \(item.path) → \(destPath)", category: cloudCategory)
                        try await provider.copyItem(at: item.path, toPath: destPath)
                    }
                } catch {
                    if let setAside { try? await provider.renameItem(at: setAside, to: item.name) }
                    throw error
                }
                if let setAside { try? await provider.deleteItem(at: setAside) }
                if deleteFromSource {
                    await tagsFollowMove(from: item.path, to: destPath)
                    if item.isDirectory { await vaultsFollowMove(from: item.path, to: destPath) }
                } else {
                    await tagsFollowCopy(from: item.path, to: destPath)
                    if item.isDirectory { await vaultsFollowCopy(from: item.path, to: destPath) }
                }
                progress?.recordSuccess(item.name)
                progress?.completedItems = index + 1
                progress?.totalBytes += item.size
            } catch CloudProviderError.notImplemented {
                if index == 0 {
                    // Provider can't do server-side at all — let caller fall back.
                    SupportLogger.shared.log("server-side move not supported, falling back to download+upload", category: cloudCategory)
                    providerSupports = false
                    return false
                }
                // Mid-batch: the items before this one are already moved,
                // so handing the batch back to the fallback would redo
                // them. Report this one and carry on with the rest.
                progress?.recordFailure(
                    item.name,
                    error: deleteFromSource
                        ? L10n.text("The server wouldn't move this item — try copying it and deleting the original.")
                        : L10n.text("The server wouldn't copy this item.")
                )
            } catch {
                SupportLogger.shared.log(
                    "server-side \(deleteFromSource ? "move" : "copy") FAILED \(item.path) → \(destPath) — \(error.localizedDescription)",
                    category: cloudCategory,
                    level: .error
                )
                progress?.recordFailure(item.name, error: error.localizedDescription)
            }
        }

        return true
    }

    // MARK: - Helpers

    static func uniqueCloudName(for name: String, existing: Set<String>) -> String {
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let base = nsName.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            if !existing.contains(candidate) { return candidate }
            counter += 1
        }
    }

    /// What `uploadFiles` shows before the bytes move: which of the sources
    /// are folders, and (when asked) how many files and bytes all of them
    /// hold. Walks the disk, so it is called off the main actor.
    nonisolated static func inspectUploadSources(_ urls: [URL], measuringBytes: Bool) -> (folderNames: Set<String>, files: Int, bytes: Int64) {
        let fm = FileManager.default
        var folders: Set<String> = []
        var files = 0
        var bytes: Int64 = 0
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { folders.insert(url.lastPathComponent) }
            if measuringBytes {
                let tally = localTally(url: url)
                files += tally.files
                bytes += tally.bytes
            }
        }
        return (folders, files, bytes)
    }

    /// One local item as an upload needs it. `nil` when it isn't there.
    struct LocalUploadItem: Sendable {
        let isDirectory: Bool
        let size: Int64
        let modificationDate: Date?
        /// A folder's contents; empty for a file.
        let children: [URL]
    }

    /// Reads what `uploadItem` needs to know about `url` — whether it
    /// exists, is a folder, its size and date, a folder's contents — in one
    /// go off the main actor. Asked once per item, these stats and listings
    /// on the main actor added up to seconds of frozen UI for a big folder.
    nonisolated static func inspectLocalUploadItem(_ url: URL) async throws -> LocalUploadItem? {
        try await Task.detached(priority: .userInitiated) { () throws -> LocalUploadItem? in
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
            if isDir.boolValue {
                // In the Finder's order, so the files go up (and show under
                // the bar) as "01", "02", … rather than in the order the
                // volume happens to keep them.
                let children = try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                return LocalUploadItem(isDirectory: true, size: 0, modificationDate: nil, children: children)
            }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return LocalUploadItem(
                isDirectory: false,
                size: Int64(values?.fileSize ?? 0),
                modificationDate: values?.contentModificationDate,
                children: []
            )
        }.value
    }

    /// Recursively sums up the total byte size of a local file or directory.
    nonisolated static func localSizeRecursively(url: URL) -> Int64 {
        localTally(url: url).bytes
    }

    /// The files in a local file or folder, and their bytes.
    nonisolated static func localTally(url: URL) -> (files: Int, bytes: Int64) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, 0) }
        if isDir.boolValue {
            var files = 0
            var total: Int64 = 0
            guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return (0, 0) }
            for case let fileURL as URL in enumerator {
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values?.isRegularFile == true {
                    files += 1
                    total += Int64(values?.fileSize ?? 0)
                }
            }
            return (files, total)
        } else {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return (1, Int64(values?.fileSize ?? 0))
        }
    }

    nonisolated static func findExistingFile(base: URL, convertedExtensions: [String]) -> URL? {
        if FileManager.default.fileExists(atPath: base.path) { return base }
        for ext in convertedExtensions {
            let converted = base.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: converted.path) { return converted }
        }
        return nil
    }

    // MARK: - Private

    func pushToHistory(_ path: String) {
        // No-op when the cursor is already on this path — navigateBack /
        // navigateForward funnel through loadDirectory(at:), which calls
        // pushToHistory after they've already moved the cursor. Without
        // this guard a back-navigation would truncate the forward stack
        // and re-append, breaking go-forward.
        if pathHistoryIndex >= 0,
           pathHistoryIndex < pathHistory.count,
           pathHistory[pathHistoryIndex] == path {
            return
        }
        if pathHistoryIndex < pathHistory.count - 1 {
            pathHistory.removeSubrange((pathHistoryIndex + 1)...)
        }
        pathHistory.append(path)
        pathHistoryIndex = pathHistory.count - 1
    }

    private func sorted(_ items: [CloudFileItem]) -> [CloudFileItem] {
        // `kind` resolves a UTType from the extension and asks for its
        // localized description — a type-database lookup. Inside a
        // comparator that runs ~n·log n times with two accesses each, a
        // 10k-file listing means hundreds of thousands of lookups on the
        // main actor. Resolve it once per item instead, and memoise by
        // extension so a folder of 10k photos does one lookup, not 10k.
        if sortOrder == .kind {
            var kindByExtension: [String: String] = [:]
            let decorated: [(item: CloudFileItem, kind: String)] = items.map { item in
                let ext = (item.name as NSString).pathExtension.lowercased()
                if item.isDirectory { return (item, item.kind) }
                if let cached = kindByExtension[ext] { return (item, cached) }
                let kind = item.kind
                kindByExtension[ext] = kind
                return (item, kind)
            }
            let sorted = decorated.sorted { a, b in
                if a.item.isDirectory != b.item.isDirectory {
                    return a.item.isDirectory
                }
                let result = a.kind.localizedStandardCompare(b.kind) == .orderedAscending
                return sortAscending ? result : !result
            }
            return sorted.map(\.item)
        }

        return items.sorted { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            let result: Bool
            switch sortOrder {
            case .name:
                result = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .date:
                result = a.modificationDate < b.modificationDate
            case .size:
                result = a.size < b.size
            case .kind:
                result = a.kind.localizedStandardCompare(b.kind) == .orderedAscending
            }
            return sortAscending ? result : !result
        }
    }
}
