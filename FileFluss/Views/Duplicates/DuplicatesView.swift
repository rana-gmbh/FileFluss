import SwiftUI
import FileFlussCore

/// Find Duplicates: files that are copies of each other across the chosen
/// cloud accounts and local folders, as groups the user can sort, filter by
/// size, and thin out.
struct DuplicatesView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var scanner = DuplicateScanner()
    @State private var chosenSourceIDs: Set<String> = []
    @State private var extraSources: [DuplicateScanSource] = []
    @State private var didPreselect = false
    @AppStorage("duplicatesVerifyByDownloading") private var verifyByDownloading = false

    @State private var minimumSize: Int64 = 0
    @State private var sortOrder: DuplicateSortOrder = .largestFirst
    @State private var showLikely = true

    @State private var pendingDelete: PendingDelete?
    @State private var deletingIDs: Set<String> = []
    /// Not observed: filling it mustn't cause a redraw of its own.
    @State private var visibleMemo = DuplicateDetector.VisibleGroupsMemo()
    @State private var deleteError: String?

    private struct PendingDelete: Identifiable {
        let entry: DuplicateEntry
        let confidence: DuplicateConfidence
        var id: String { entry.id }
    }

    private static let sizeThresholds: [(label: String, bytes: Int64)] = [
        ("All sizes", 0),
        ("1 MB and up", 1_000_000),
        ("10 MB and up", 10_000_000),
        ("100 MB and up", 100_000_000),
        ("1 GB and up", 1_000_000_000),
    ]

    private static let sortOrders: [(label: String, order: DuplicateSortOrder)] = [
        ("Largest first", .largestFirst),
        ("Smallest first", .smallestFirst),
        ("Most space wasted", .mostWasted),
        ("Most copies", .mostCopies),
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            sourcePanel
            Divider()
            if scanner.hasResult {
                filterBar
                Divider()
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear(perform: preselect)
        .onDisappear { scanner.cancel() }
        .alert(
            L10n.text("Delete this copy?"),
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { pending in
            Button(L10n.text("Delete"), role: .destructive) { delete(pending.entry) }
            Button(L10n.text("Cancel"), role: .cancel) { pendingDelete = nil }
        } message: { pending in
            Text(deleteMessage(pending))
        }
        .alert(
            L10n.text("Couldn't delete the copy"),
            isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }),
            presenting: deleteError
        ) { _ in
            Button(L10n.text("OK"), role: .cancel) { deleteError = nil }
        } message: { message in
            Text(message)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            LText("Find Duplicates")
                .font(.title2).bold()

            if scanner.isScanning {
                ProgressView()
                    .controlSize(.small)
                Text(progressText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button(L10n.text("Cancel")) { scanner.cancel() }
                    .controlSize(.small)
            } else if scanner.hasResult {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("Close (Esc)"))
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Sources

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            LText("Look in:")
                .font(.callout.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(sources) { source in
                        Toggle(isOn: Binding(
                            get: { chosenSourceIDs.contains(source.id) },
                            set: { on in
                                if on { chosenSourceIDs.insert(source.id) } else { chosenSourceIDs.remove(source.id) }
                            }
                        )) {
                            HStack(spacing: 6) {
                                sourceIcon(source)
                                Text(source.title)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .toggleStyle(.checkbox)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(minHeight: 60, maxHeight: 130)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
            .disabled(scanner.isScanning)

            HStack(spacing: 10) {
                Button(L10n.text("Add Folder…")) { chooseLocalFolder() }
                    .disabled(scanner.isScanning)
                Toggle(L10n.text("Download files to confirm likely duplicates"), isOn: $verifyByDownloading)
                    .toggleStyle(.checkbox)
                    .help(L10n.text("Files whose service can't vouch for their contents are downloaded and compared byte for byte. This can take a while and uses bandwidth."))
                    .disabled(scanner.isScanning)
                Spacer()
                Button(L10n.text("Find Duplicates")) { startScan() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosenSources.isEmpty || scanner.isScanning)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func sourceIcon(_ source: DuplicateScanSource) -> some View {
        switch source {
        case .cloud(_, let providerType, _, _):
            CloudProviderIcon(providerType: providerType, size: 16)
        case .local:
            Image(systemName: "folder.fill")
                .foregroundStyle(.tint)
                .frame(width: 16)
        }
    }

    // MARK: - Filters

    private var filterBar: some View {
        HStack(spacing: 12) {
            Picker(L10n.text("Sort"), selection: $sortOrder) {
                ForEach(Self.sortOrders, id: \.order) { option in
                    Text(L10n.text(option.label)).tag(option.order)
                }
            }
            .frame(width: 220)

            Picker(L10n.text("Show"), selection: $minimumSize) {
                ForEach(Self.sizeThresholds, id: \.bytes) { threshold in
                    Text(L10n.text(threshold.label)).tag(threshold.bytes)
                }
            }
            .frame(width: 200)

            Toggle(L10n.text("Show likely duplicates"), isOn: $showLikely)
                .toggleStyle(.checkbox)
                .help(L10n.text("Files with the same name and size whose contents couldn't be compared"))

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let message = scanner.errorMessage {
            centered(icon: "exclamationmark.triangle", text: message)
        } else if scanner.hasResult {
            VStack(spacing: 0) {
                if scanner.wasCancelled {
                    banner(icon: "exclamationmark.triangle.fill", text: L10n.text("Stopped early, so not every file was compared."))
                }
                if !scanner.failedSources.isEmpty {
                    banner(icon: "exclamationmark.triangle.fill", text: L10n.format("Couldn't read: %@", scanner.failedSources.joined(separator: ", ")))
                }
                results
            }
        } else if scanner.isScanning {
            VStack(spacing: 10) {
                ProgressView()
                Text(progressText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: 520)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 34))
                    .foregroundStyle(.secondary)
                LText("Tick the accounts and folders to compare, then choose Find Duplicates.")
                    .foregroundStyle(.secondary)
                LText("Files are compared by size and by the checksums the services report. Local files are read and hashed; copies whose contents can't be compared are shown as likely duplicates when their names match.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var results: some View {
        let groups = visibleGroups
        if groups.isEmpty {
            centered(
                icon: "checkmark.circle",
                text: scanner.groups.isEmpty
                    ? L10n.text("No duplicates found.")
                    : L10n.text("No duplicates match these filters.")
            )
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        DuplicateGroupHeader(group: group)
                        ForEach(group.members) { entry in
                            DuplicateMemberRow(
                                entry: entry,
                                isDeleting: deletingIDs.contains(entry.id),
                                reveal: { reveal(entry) },
                                showInFinder: entry.isLocal ? { showInFinder(entry) } : nil,
                                open: entry.isLocal ? { open(entry) } : nil,
                                delete: { pendingDelete = PendingDelete(entry: entry, confidence: group.confidence) }
                            )
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private var visibleGroups: [DuplicateGroup] {
        visibleMemo.groups(
            scanner.groups,
            version: scanner.groupsVersion,
            minimumSize: minimumSize,
            includeLikely: showLikely,
            order: sortOrder
        )
    }

    private func centered(icon: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func banner(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.3))
    }

    // MARK: - Text

    private var progressText: String {
        let p = scanner.progress
        switch p.phase {
        case .listing:
            return p.current.isEmpty
                ? L10n.format("%d files found", p.filesSeen)
                : L10n.format("%d files found · %@", p.filesSeen, p.current)
        case .hashing:
            return L10n.format(
                "Comparing local files: %d of %d (%@ of %@)",
                p.done, p.total, Self.bytes(p.bytesDone), Self.bytes(p.bytesTotal)
            )
        case .downloading:
            return L10n.format(
                "Downloading to compare: %d of %d (%@ of %@)",
                p.done, p.total, Self.bytes(p.bytesDone), Self.bytes(p.bytesTotal)
            )
        }
    }

    private var summary: String {
        let groups = visibleGroups
        let wasted = groups.reduce(Int64(0)) { $0 + $1.wastedBytes }
        return L10n.format("%d groups · %@ in extra copies", groups.count, Self.bytes(wasted))
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func deleteMessage(_ pending: PendingDelete) -> String {
        let entry = pending.entry
        var text = entry.isLocal
            ? L10n.format("“%@” will be moved to the Trash.", entry.name)
            : L10n.format("“%@” will be deleted from %@. Some services keep deleted files in their own trash for a while.", entry.name, entry.locationName)
        if pending.confidence == .likely {
            text += "\n\n" + L10n.text("These files have the same name and size, but their contents weren't compared, so they may differ.")
        }
        return text
    }

    // MARK: - Sources

    private var sources: [DuplicateScanSource] {
        var result: [DuplicateScanSource] = []
        for account in appState.syncManager.accounts where account.isConnected && !account.isOfflineMode {
            result.append(.cloud(accountId: account.id, providerType: account.providerType, rootPath: "/", displayName: account.displayName))
        }
        result.append(contentsOf: panelSources)
        result.append(contentsOf: extraSources)
        var seen: Set<String> = []
        return result.filter { seen.insert($0.id).inserted }
    }

    /// The folder each panel is showing, so "compare what I'm looking at"
    /// needs no folder picker.
    private var panelSources: [DuplicateScanSource] {
        var result: [DuplicateScanSource] = []
        for side in [PanelSide.left, PanelSide.right] {
            if let accountId = appState.cloudAccountId(for: side) {
                let vm = appState.cloudFileManager(for: accountId, side: side)
                if vm.currentPath != "/", let account = appState.syncManager.accountFor(id: accountId), account.isConnected {
                    result.append(.cloud(accountId: accountId, providerType: account.providerType, rootPath: vm.currentPath, displayName: account.displayName))
                }
            } else {
                result.append(.local(url: appState.fileManager(for: side).currentDirectory))
            }
        }
        return result
    }

    private var chosenSources: [DuplicateScanSource] {
        sources.filter { chosenSourceIDs.contains($0.id) }
    }

    private func preselect() {
        guard !didPreselect else { return }
        didPreselect = true
        chosenSourceIDs = Set(panelSources.map(\.id))
    }

    // MARK: - Actions

    private func startScan() {
        scanner.scan(chosenSources, verifyByDownloading: verifyByDownloading)
    }

    private func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = L10n.text("Add")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let source = DuplicateScanSource.local(url: url)
            if !sources.contains(where: { $0.id == source.id }) {
                extraSources.append(source)
            }
            chosenSourceIDs.insert(source.id)
        }
    }

    /// Opens the copy's folder in the active panel with the file selected.
    private func reveal(_ entry: DuplicateEntry) {
        let side = appState.activePanel
        switch entry.location {
        case .local:
            let url = URL(fileURLWithPath: entry.path)
            let parent = url.deletingLastPathComponent()
            appState.setSidebarSelection(.location(parent), for: side)
            let fm = appState.fileManager(for: side)
            Task {
                await fm.navigateTo(parent)
                fm.selectedItemIDs = [url.path()]
            }
        case .cloud(let accountId, _):
            guard let account = appState.syncManager.accountFor(id: accountId) else { return }
            appState.setSidebarSelection(.cloudAccount(account), for: side)
            let vm = appState.cloudFileManager(for: accountId, side: side)
            Task {
                await vm.navigateTo(entry.parentPath)
                if let item = vm.items.first(where: { $0.path == entry.path }) {
                    vm.selectedItemIDs = [item.id]
                }
            }
        }
        NSApp.mainWindow?.makeKeyAndOrderFront(nil)
    }

    private func showInFinder(_ entry: DuplicateEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
    }

    private func open(_ entry: DuplicateEntry) {
        NSWorkspace.shared.open(URL(fileURLWithPath: entry.path))
    }

    private func delete(_ entry: DuplicateEntry) {
        pendingDelete = nil
        deletingIDs.insert(entry.id)
        Task {
            do {
                try await DuplicateScanner.delete(entry)
                scanner.remove(entry)
            } catch {
                deleteError = error.localizedDescription
            }
            deletingIDs.remove(entry.id)
        }
    }
}

/// A group's title line: name, size, number of copies, and how sure the
/// match is.
private struct DuplicateGroupHeader: View {
    let group: DuplicateGroup

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.on.doc.fill")
                .foregroundStyle(.secondary)
            Text(group.name)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(L10n.format("%@ each · %d copies", DuplicatesView.bytes(group.size), group.members.count))
                .font(.caption)
                .foregroundStyle(.secondary)
            confidenceBadge
            Spacer(minLength: 8)
            Text(L10n.format("%@ extra", DuplicatesView.bytes(group.wastedBytes)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var confidenceBadge: some View {
        switch group.confidence {
        case .identical:
            badge(L10n.text("Identical"), color: .green)
                .help(L10n.text("Same size and same checksum"))
        case .likely:
            badge(L10n.text("Likely"), color: .orange)
                .help(L10n.text("Same name and size, but the contents couldn't be compared"))
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
    }
}

/// One copy: where it is, when it changed, and what can be done with it.
private struct DuplicateMemberRow: View {
    let entry: DuplicateEntry
    let isDeleting: Bool
    let reveal: () -> Void
    let showInFinder: (() -> Void)?
    let open: (() -> Void)?
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14, height: 1)
            locationIcon
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.locationName)
                    .font(.callout)
                Text(entry.parentPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let date = entry.modificationDate {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if isDeleting {
                ProgressView().controlSize(.small)
            } else {
                iconButton("arrow.right.circle", help: L10n.text("Reveal in Panel"), action: reveal)
                if let open {
                    iconButton("arrow.up.forward.app", help: L10n.text("Open"), action: open)
                }
                iconButton("trash", help: L10n.text("Delete…"), action: delete)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { reveal() }
        .contextMenu {
            Button(L10n.text("Reveal in Panel")) { reveal() }
            if let showInFinder {
                Button(L10n.text("Show in Finder")) { showInFinder() }
            }
            if let open {
                Button(L10n.text("Open")) { open() }
            }
            Button(L10n.text("Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.path, forType: .string)
            }
            Divider()
            Button(L10n.text("Delete…"), role: .destructive) { delete() }
        }
    }

    @ViewBuilder
    private var locationIcon: some View {
        switch entry.location {
        case .cloud(_, let providerType):
            CloudProviderIcon(providerType: providerType, size: 18)
        case .local:
            Image(systemName: "desktopcomputer")
                .foregroundStyle(.secondary)
                .frame(width: 18)
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
        }
        .buttonStyle(.borderless)
        .help(help)
    }
}
