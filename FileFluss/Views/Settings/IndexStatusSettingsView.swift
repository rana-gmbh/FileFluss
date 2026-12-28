import SwiftUI
import FileFlussCore

private struct IndexStatusRow: Identifiable, Hashable {
    enum Origin: Hashable {
        case drive(id: String)
        case cloud(accountId: UUID)
    }
    let id: String
    let displayName: String
    let kindLabel: String
    let icon: String
    let lastIndexed: Date?
    let totalFiles: Int
    let totalFolders: Int
    let totalBytes: Int64
    let origin: Origin
}

/// Settings → Index Status: what can be searched offline.
struct IndexStatusSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @State private var rows: [IndexStatusRow] = []
    @State private var showWipeConfirm = false
    @State private var isLoading = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        SettingsPage(title: L10n.text("Index Status")) {
            Button {
                refreshAll()
            } label: {
                Label(L10n.text("Refresh All"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(LayoutButtonStyle())
            .disabled(rows.allSatisfy { !canRefresh($0) })
        } content: {
            if rows.isEmpty && !isLoading {
                ContentUnavailableView {
                    Label(L10n.text("No Indexed Sources"), systemImage: "magnifyingglass.circle")
                } description: {
                    LText("Index a drive or cloud account from its sidebar context menu to make its contents searchable while offline.")
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else {
                SettingsGroup(captions: [
                    L10n.text("Index a drive or cloud account from its sidebar context menu to make its contents searchable while offline."),
                ]) {
                    columnTitles
                    ForEach(rows) { row in
                        rowView(row)
                    }
                }
            }

            SettingsCard {
                SettingsRow(
                    title: L10n.text("Erase All Indexes"),
                    detail: L10n.text("This removes the offline search index for every drive and cloud account. Indexing can be redone later.")
                ) {
                    Button(L10n.text("Erase All Indexes…")) { showWipeConfirm = true }
                        .buttonStyle(LayoutButtonStyle(destructive: true))
                        .disabled(rows.isEmpty)
                }
            }
        }
        .task { await load() }
        .confirmationDialog(
            L10n.text("Erase all offline indexes?"),
            isPresented: $showWipeConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.text("Erase Everything"), role: .destructive) {
                Task {
                    await SearchIndex.shared.wipeAll()
                    await appState.refreshIndexInfo()
                    // Drop persisted lastIndexed bookkeeping so the Drives
                    // section no longer claims drives are indexed.
                    for var drive in appState.driveMonitor.drives {
                        drive.lastIndexed = nil
                        drive.totalFiles = 0
                        drive.totalBytes = 0
                        appState.driveMonitor.upsert(drive)
                    }
                    await load()
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            LText("This removes the offline search index for every drive and cloud account. Indexing can be redone later.")
        }
    }

    // MARK: - Table

    private static let dateWidth: CGFloat = 160
    private static let countWidth: CGFloat = 78
    private static let buttonWidth: CGFloat = 28

    private var columnTitles: some View {
        HStack(spacing: 14) {
            LText("Source").frame(maxWidth: .infinity, alignment: .leading)
            LText("Last indexed").frame(width: Self.dateWidth, alignment: .leading)
            LText("Files").frame(width: Self.countWidth, alignment: .trailing)
            LText("Folders").frame(width: Self.countWidth, alignment: .trailing)
            Color.clear.frame(width: Self.buttonWidth, height: 1)
        }
        .fontWeight(.medium)
        .foregroundStyle(palette.muted.ui)
        .settingsRow(minHeight: 32)
    }

    private func rowView(_ row: IndexStatusRow) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                icon(for: row)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    // Resolve display name live from `syncManager.accounts` so a
                    // rename in the Cloud Accounts page updates this row without
                    // requiring a refresh. Drive rows and orphaned cloud rows
                    // (account deleted but indexed_sources entry still present)
                    // fall through to the value captured at indexing time.
                    Text(currentDisplayName(for: row))
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(row.kindLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.muted.ui)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.lastIndexed.map(Self.dateFormatter.string(from:)) ?? L10n.text("Never indexed"))
                .foregroundStyle(palette.muted.ui)
                .lineLimit(1)
                .frame(width: Self.dateWidth, alignment: .leading)
            Text(formatted(row.totalFiles))
                .frame(width: Self.countWidth, alignment: .trailing)
            Text(formatted(row.totalFolders))
                .foregroundStyle(palette.muted.ui)
                .frame(width: Self.countWidth, alignment: .trailing)
            Group {
                if appState.indexingService.activeJob(sourceId: row.id) != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        refresh(row: row)
                    } label: {
                        Label(L10n.text("Re-index this source"), systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(LayoutIconButtonStyle(size: CGSize(width: Self.buttonWidth, height: 26)))
                    .help(L10n.text("Re-index this source"))
                    .disabled(!canRefresh(row))
                }
            }
            .frame(width: Self.buttonWidth)
        }
        .monospacedDigit()
        .settingsRow(minHeight: 54)
    }

    /// The service's logo for a cloud account, the drive's symbol otherwise.
    @ViewBuilder
    private func icon(for row: IndexStatusRow) -> some View {
        if case .cloud(let accountId) = row.origin,
           let account = appState.syncManager.accountFor(id: accountId) {
            CloudProviderIcon(providerType: account.providerType, size: 26)
        } else {
            Image(systemName: row.icon)
                .font(.system(size: 18))
                .foregroundStyle(palette.muted.ui)
        }
    }

    // MARK: - Actions

    private func refresh(row: IndexStatusRow) {
        switch row.origin {
        case .drive(let id):
            guard let drive = appState.driveMonitor.drives.first(where: { $0.id == id }),
                  let mount = appState.driveMonitor.mountURL(for: id) else { return }
            appState.indexingService.indexDrive(drive, mountURL: mount)
        case .cloud(let accountId):
            guard let account = appState.syncManager.accountFor(id: accountId),
                  account.isConnected else { return }
            appState.indexingService.indexCloudAccount(account)
        }
    }

    private func refreshAll() {
        for row in rows where canRefresh(row) { refresh(row: row) }
    }

    /// For cloud rows, return the current display name from
    /// `syncManager.accounts` so rename edits in the Cloud Accounts panel
    /// surface here immediately. Drive rows and orphaned cloud rows
    /// (account removed but indexed_sources entry still present) keep the
    /// value persisted at indexing time.
    private func currentDisplayName(for row: IndexStatusRow) -> String {
        if case .cloud(let accountId) = row.origin,
           let live = appState.syncManager.accounts.first(where: { $0.id == accountId })?.displayName,
           !live.isEmpty {
            return live
        }
        return row.displayName
    }

    private func canRefresh(_ row: IndexStatusRow) -> Bool {
        switch row.origin {
        case .drive(let id):
            return appState.driveMonitor.mountURL(for: id) != nil
        case .cloud(let accountId):
            return appState.syncManager.accountFor(id: accountId)?.isConnected ?? false
        }
    }

    private func formatted(_ n: Int) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }

    // MARK: - Load

    private func load() async {
        isLoading = true
        defer { isLoading = false }

        let sources = await SearchIndex.shared.listIndexedSources()
        var built: [IndexStatusRow] = []

        for src in sources {
            let isCloud = src.kind == "cloud"
            let icon: String
            let kindLabel: String
            let origin: IndexStatusRow.Origin

            // Drive rows count from `indexed_files`; cloud accounts have
            // their entries in `cloud_files`, so `sourceCounts` returns
            // nil → 0/0 for them. Pull from `cloudAccountSummary` instead
            // when the source is a cloud account.
            let files: Int
            let folders: Int
            let bytes: Int64

            if isCloud, let uuid = UUID(uuidString: src.sourceId) {
                icon = "cloud"
                kindLabel = L10n.text("Cloud Account")
                origin = .cloud(accountId: uuid)
                if let summary = await SearchIndex.shared.cloudAccountSummary(accountId: uuid) {
                    files = summary.totalFiles
                    folders = summary.totalFolders
                    bytes = summary.totalBytes
                } else {
                    files = src.totalFiles
                    folders = 0
                    bytes = src.totalBytes
                }
            } else {
                let drive = appState.driveMonitor.drives.first(where: { $0.id == src.sourceId })
                icon = drive?.kind.sfSymbol ?? "externaldrive"
                // `displayName` is the English key, like every other string
                // in the app; translate it here where it's shown.
                kindLabel = drive.map { L10n.text($0.kind.displayName) } ?? L10n.text("Drive")
                origin = .drive(id: src.sourceId)
                let counts = await SearchIndex.shared.sourceCounts(src.sourceId) ?? (0, 0)
                files = counts.files
                folders = counts.folders
                bytes = src.totalBytes
            }

            built.append(IndexStatusRow(
                id: src.sourceId,
                displayName: src.displayName,
                kindLabel: kindLabel,
                icon: icon,
                lastIndexed: src.lastIndexed,
                totalFiles: files,
                totalFolders: folders,
                totalBytes: bytes,
                origin: origin
            ))
        }
        // Note: cloud accounts that have only been *browsed* (and so have
        // rows in `cloud_files` but no `indexed_sources` entry) are
        // deliberately not surfaced here. Showing them as indexed would
        // mislead the user with the (small) browsed file count; they
        // need to trigger a full crawl from the sidebar context menu to
        // appear in this list.
        rows = built.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }
}
