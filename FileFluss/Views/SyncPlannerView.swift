import SwiftUI
import FileFlussCore

struct SyncPlannerView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var direction: PlanDirection = .leftToRight
    @State private var mode: SyncMode = .newer
    @State private var confirmDestructive: Bool = false
    @State private var confirmLargeDeletion: Bool = false
    @State private var plan: SyncPlan?
    /// The two sides `plan` was worked out for. A sync runs against these,
    /// never against whatever the controls happen to say by then.
    @State private var plannedEndpoints: (source: SyncEndpoint, destination: SyncEndpoint)?
    @State private var isCalculating: Bool = false
    @State private var errorMessage: String?
    /// Free space at the destination at Calculate time (cloud quota or local
    /// volume). nil = unlimited / unknown — no projection shown.
    @State private var destAvailable: Int64?
    /// Items the user's sync exclusions left out of the plan, on either side.
    @State private var excludedCount = 0
    @Environment(\.openWindow) private var openWindow
    /// The Cryptomator vault the destination side syncs into in place of
    /// its panel's folder, chosen with "Encrypt with Cryptomator".
    @State private var chosenVault: (side: PanelSide, vault: CryptomatorVaultSessions.KnownVault)?
    @State private var vaultSheet: VaultSheetRequest?

    /// The vault chooser, for the encryption option or a locked side.
    private struct VaultSheetRequest: Identifiable {
        let id = UUID()
        let side: PanelSide
        let accountId: UUID
        let folderPath: String
        let purpose: VaultChooserSheet.Purpose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            LText("Sync")
                .font(.title2).bold()

            endpointsSection
            encryptionSection
            directionSection
            modeSection
            planSection

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            Divider()
            footerButtons
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: direction) { _, _ in
            // The vault was chosen for the side being written to.
            chosenVault = nil
            resetPlan()
        }
        .onChange(of: mode) { _, _ in resetPlan() }
        .sheet(item: $vaultSheet) { request in
            VaultChooserSheet(
                accountId: request.accountId,
                folderPath: request.folderPath,
                folderName: Self.folderName(request.folderPath),
                purpose: request.purpose
            ) { vault in
                if request.purpose == .sync {
                    chosenVault = (request.side, vault)
                }
                resetPlan()
            }
            .environment(appState)
        }
    }

    // MARK: - Sections

    private var endpointsSection: some View {
        HStack(alignment: .top, spacing: 12) {
            endpointCard(title: L10n.text("Left"), side: .left, endpoint: leftEndpoint)
            Image(systemName: direction == .leftToRight ? "arrow.right" : "arrow.left")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .padding(.top, 24)
            endpointCard(title: L10n.text("Right"), side: .right, endpoint: rightEndpoint)
        }
    }

    private func endpointCard(title: String, side: PanelSide, endpoint: SyncEndpoint?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption).foregroundStyle(.secondary)
            if let endpoint {
                if case .cloud(let accountId, _) = endpoint,
                   let account = appState.syncManager.accounts.first(where: { $0.id == accountId }) {
                    HStack(spacing: 6) {
                        CloudProviderIcon(providerType: account.providerType, size: 16)
                        Text(account.displayName)
                            .font(.callout).bold()
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: endpoint.isCloud ? "folder.fill" : "folder.fill")
                        .foregroundStyle(.secondary)
                    Text(endpoint.displayPath)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .font(.callout)
                }
                if endpoint.isCloud {
                    vaultLine(for: side)
                }
            } else {
                LText("No folder open")
                    .foregroundStyle(.secondary)
                    .italic()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    /// A side in a vault: unlocked (its cleartext is synced), or locked,
    /// with the way to unlock it.
    @ViewBuilder
    private func vaultLine(for side: PanelSide) -> some View {
        if let locked = lockedVault(on: side), let accountId = appState.cloudAccountId(for: side) {
            VStack(alignment: .leading, spacing: 4) {
                Label(SyncPlannerError.vaultLocked(Self.folderName(locked)).localizedDescription, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Unlock…")) {
                    vaultSheet = VaultSheetRequest(side: side, accountId: accountId, folderPath: locked, purpose: .unlock)
                }
                .controlSize(.small)
            }
        } else if let vaultPath = vaultPath(on: side) {
            Label(L10n.format("Cryptomator vault \"%@\": encrypted in the cloud", Self.folderName(vaultPath)),
                  systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    /// "Encrypt with Cryptomator": offered for a cloud destination that
    /// isn't a vault already.
    @ViewBuilder
    private var encryptionSection: some View {
        let side = destSide
        if chosenVault?.side == side || canEncrypt(side) {
            Toggle(isOn: Binding(
                get: { chosenVault?.side == side },
                set: { on in
                    if on {
                        guard let accountId = appState.cloudAccountId(for: side) else { return }
                        let folder = appState.cloudFileManager(for: accountId, side: side).currentPath
                        vaultSheet = VaultSheetRequest(side: side, accountId: accountId, folderPath: folder, purpose: .sync)
                    } else {
                        chosenVault = nil
                        resetPlan()
                    }
                }
            )) {
                LText("Encrypt with Cryptomator")
            }
            .toggleStyle(.checkbox)
            .disabled(isCalculating)
        }
    }

    private var directionSection: some View {
        HStack {
            LText("Direction").font(.headline)
            Spacer()
            Picker("", selection: $direction) {
                LText("Left → Right").tag(PlanDirection.leftToRight)
                LText("Left ← Right").tag(PlanDirection.rightToLeft)
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
            .labelsHidden()
            .disabled(isCalculating)
        }
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            LText("Mode").font(.headline)
            ForEach(SyncMode.allCases, id: \.self) { option in
                Button {
                    mode = option
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: mode == option ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(mode == option ? Color.accentColor : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.text(option.title)).font(.callout).bold()
                            Text(L10n.text(option.subtitle)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCalculating)
            }
            if mode.isDestructive {
                Toggle(isOn: $confirmDestructive) {
                    LText("I understand files on the destination will be deleted.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .toggleStyle(.checkbox)
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var planSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                LText("Plan").font(.headline)
                Spacer()
                Button {
                    Task { await calculate() }
                } label: {
                    if isCalculating {
                        ProgressView().controlSize(.small)
                    } else {
                        LText("Calculate")
                    }
                }
                .disabled(isCalculating || leftEndpoint == nil || rightEndpoint == nil || readOnlyDestination != nil || anySideLocked)
            }

            if let plan {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow { LText("Files to add:").foregroundStyle(.secondary); Text("\(plan.filesToAdd)") }
                    GridRow { LText("Files to replace:").foregroundStyle(.secondary); Text("\(plan.filesToReplace)") }
                    GridRow {
                        LText("Files to delete:").foregroundStyle(.secondary)
                        Text("\(plan.filesToDelete)")
                            .foregroundStyle(plan.filesToDelete > 0 ? .red : .primary)
                    }
                    GridRow { LText("Folders to add:").foregroundStyle(.secondary); Text("\(plan.foldersToAdd)") }
                    GridRow {
                        LText("Folders to delete:").foregroundStyle(.secondary)
                        Text("\(plan.foldersToDelete)")
                            .foregroundStyle(plan.foldersToDelete > 0 ? .red : .primary)
                    }
                    Divider().gridCellColumns(2)
                    if plan.downloadBytes > 0 {
                        GridRow {
                            LText("Download:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: plan.downloadBytes, countStyle: .file))
                        }
                    }
                    if plan.uploadBytes > 0 {
                        GridRow {
                            LText("Upload:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: plan.uploadBytes, countStyle: .file))
                        }
                    }
                    if plan.downloadBytes == 0 && plan.uploadBytes == 0 && plan.totalBytes > 0 {
                        GridRow {
                            LText("Transfer:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file))
                        }
                    }
                    if let available = destAvailable {
                        Divider().gridCellColumns(2)
                        GridRow {
                            LText("Available:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))
                        }
                        let after = available - plan.netDestinationDelta
                        GridRow {
                            LText("After sync:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: max(0, after), countStyle: .file))
                                .foregroundStyle(after < 0 ? .red : .primary)
                        }
                    }
                    // A sync that both downloads and uploads is passing the
                    // files through this Mac, and the disk they cross is
                    // not the destination's quota. Shown next to it, since
                    // that is where someone is already looking.
                    if let staging = stagingNeed(for: plan) {
                        Divider().gridCellColumns(2)
                        GridRow {
                            LText("Needs on this Mac:").foregroundStyle(.secondary)
                            Text(ByteCountFormatter.string(fromByteCount: staging.needed, countStyle: .file))
                                .foregroundStyle(staging.wouldExceed ? .red : .primary)
                        }
                        GridRow {
                            Text(verbatim: staging.volumeName).foregroundStyle(.secondary)
                            Text(staging.free.map {
                                L10n.format("%@ free", ByteCountFormatter.string(fromByteCount: max(0, $0), countStyle: .file))
                            } ?? L10n.text("free space unknown"))
                        }
                    }
                }
                .font(.callout)

                if excludedCount > 0 {
                    Label(L10n.format("%d item(s) left out by your sync exclusions.", excludedCount),
                          systemImage: "line.3.horizontal.decrease.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                if plan.typeClashes > 0 {
                    Label(L10n.format("Leaving %d file(s) alone: a folder with the same name is at the destination.", plan.typeClashes),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
                if plan.wouldEmptyDestination {
                    Label(L10n.text("The source is empty, so Mirror would delete everything at the destination. Check that the right folder is open."),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                } else if plan.deletesMostOfDestination {
                    Toggle(isOn: $confirmLargeDeletion) {
                        Text(L10n.format("Yes, delete %d of the %d items at the destination.",
                                         plan.filesToDelete + plan.foldersToDelete, plan.destinationEntryCount))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .toggleStyle(.checkbox)
                    .padding(.top, 2)
                }
                if let available = destAvailable, available - plan.netDestinationDelta < 0 {
                    Label(L10n.text("This sync would exceed the available space at the destination."),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.top, 2)
                }
                if let staging = stagingNeed(for: plan), staging.wouldExceed {
                    Label(
                        L10n.format("The files pass through this Mac: %@ doesn't have room for that.", staging.volumeName),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 2)
                }
            } else if let readOnlyDestination {
                Label(SyncPlannerError.destinationReadOnly(readOnlyDestination).localizedDescription,
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else {
                LText("Press Calculate to compute how many files will be added, replaced, or deleted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footerButtons: some View {
        HStack {
            // The exclusions apply to every sync, so the way to them is
            // always there — not only once a plan has left something out.
            Button(L10n.text("Edit Exclusions…")) {
                appState.requestedSettingsTab = .sync
                openWindow(id: "settings")
            }
            Spacer()
            Button(L10n.text("Cancel"), role: .cancel) { dismiss() }
            Button(L10n.text("Start Sync")) {
                Task { await startSync() }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!canStart)
        }
    }

    // MARK: - Derived state

    private var destSide: PanelSide { direction == .leftToRight ? .right : .left }

    /// The panel's folder, when it is a Cryptomator vault that is locked.
    private func lockedVault(on side: PanelSide) -> String? {
        guard chosenVault?.side != side, let accountId = appState.cloudAccountId(for: side) else { return nil }
        return appState.cloudFileManager(for: accountId, side: side).lockedVaultPath
    }

    /// The vault a side's files are in: the one chosen for it, or the
    /// unlocked vault its panel is inside.
    private func vaultPath(on side: PanelSide) -> String? {
        if let chosen = chosenVault, chosen.side == side { return chosen.vault.path }
        guard let accountId = appState.cloudAccountId(for: side) else { return nil }
        return appState.cloudFileManager(for: accountId, side: side).unlockedVaultPath
    }

    private func canEncrypt(_ side: PanelSide) -> Bool {
        guard let accountId = appState.cloudAccountId(for: side),
              let account = appState.syncManager.accounts.first(where: { $0.id == accountId }),
              !account.providerType.isReadOnly else { return false }
        return lockedVault(on: side) == nil && vaultPath(on: side) == nil
    }

    private var anySideLocked: Bool {
        lockedVault(on: .left) != nil || lockedVault(on: .right) != nil
    }

    static func folderName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private var leftEndpoint: SyncEndpoint? { endpoint(for: .left) }
    private var rightEndpoint: SyncEndpoint? { endpoint(for: .right) }
    private var sourceEndpoint: SyncEndpoint? { direction == .leftToRight ? leftEndpoint : rightEndpoint }
    private var destEndpoint: SyncEndpoint? { direction == .leftToRight ? rightEndpoint : leftEndpoint }

    private func endpoint(for side: PanelSide) -> SyncEndpoint? {
        if let accountId = appState.cloudAccountId(for: side) {
            if let chosen = chosenVault, chosen.side == side, chosen.vault.accountId == accountId {
                return .cloud(accountId: accountId, rootPath: chosen.vault.path)
            }
            let vm = appState.cloudFileManager(for: accountId, side: side)
            return .cloud(accountId: accountId, rootPath: vm.currentPath)
        }
        // Inside an archive `currentDirectory` is still the folder around
        // it, which isn't what the panel shows and not what the user means.
        let fileManager = appState.fileManager(for: side)
        return fileManager.isBrowsingArchive ? nil : .local(fileManager.currentDirectory)
    }

    /// The account type's name, when the destination is one that can't be
    /// written to: a GoPro or a GitHub repository.
    private var readOnlyDestination: String? {
        guard case .cloud(let accountId, _) = destEndpoint,
              let type = appState.syncManager.accounts.first(where: { $0.id == accountId })?.providerType,
              type.isReadOnly else { return nil }
        return type.displayName
    }

    private var canStart: Bool {
        guard let plan, !isCalculating, plannedEndpoints != nil, readOnlyDestination == nil, !anySideLocked,
              plan.matches(mode: mode, direction: direction) else { return false }
        if plan.mode.isDestructive && !confirmDestructive { return false }
        if plan.wouldEmptyDestination { return false }
        if plan.deletesMostOfDestination && !confirmLargeDeletion { return false }
        return !plan.operations.isEmpty
    }

    // MARK: - Actions

    /// Everything a calculation produced or a confirmation agreed to belongs
    /// to one direction and mode, so a change throws it all away.
    private func resetPlan() {
        plan = nil
        plannedEndpoints = nil
        destAvailable = nil
        excludedCount = 0
        confirmDestructive = false
        confirmLargeDeletion = false
    }

    private func calculate() async {
        guard let src = sourceEndpoint, let dst = destEndpoint else { return }
        isCalculating = true
        errorMessage = nil
        confirmLargeDeletion = false
        defer { isCalculating = false }
        let planner = SyncPlanner()
        let exclusions = SyncExclusionStore.shared.exclusions
        do {
            async let srcScanTask = planner.scan(src, excluding: exclusions)
            async let dstScanTask = planner.scan(dst, excluding: exclusions)
            let (srcScan, dstScan) = try await (srcScanTask, dstScanTask)
            let destinationIgnoresCase = await planner.destinationIgnoresCase(dst)
            plan = await planner.plan(
                sourceEntries: srcScan.entries,
                destEntries: dstScan.entries,
                mode: mode,
                direction: direction,
                sourceIsCloud: src.isCloud,
                destIsCloud: dst.isCloud,
                destinationIgnoresCase: destinationIgnoresCase,
                dateTolerance: dateTolerance(between: src, and: dst),
                exclusions: exclusions
            )
            excludedCount = Self.distinctCount(srcScan.excludedPaths + dstScan.excludedPaths)
            plannedEndpoints = (src, dst)
            destAvailable = await availableSpace(for: dst)
        } catch {
            errorMessage = L10n.format("Could not compute plan: %@", error.localizedDescription)
            plan = nil
            plannedEndpoints = nil
            destAvailable = nil
            excludedCount = 0
        }
    }

    /// Items excluded on both sides are one item, however each side spells it.
    static func distinctCount(_ paths: [String]) -> Int {
        Set(paths.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count
    }

    /// How far apart two dates can be and still mean the same moment.
    private func dateTolerance(between source: SyncEndpoint, and destination: SyncEndpoint) -> TimeInterval {
        let usesMinuteDates = [source, destination].contains { endpoint in
            guard case .cloud(let accountId, _) = endpoint,
                  let type = appState.syncManager.accounts.first(where: { $0.id == accountId })?.providerType
            else { return false }
            return type == .sftp || type == .ftp
        }
        return usesMinuteDates ? SyncPlanner.minuteDateTolerance : SyncPlanner.defaultDateTolerance
    }

    /// What this sync needs on the Mac while it runs, or nil when nothing
    /// passes through: a plan that only uploads reads from files already
    /// here, and one that only downloads writes straight to where they are
    /// going.
    private func stagingNeed(for plan: SyncPlan) -> SpaceImpact.Staging? {
        guard plan.downloadBytes > 0, plan.uploadBytes > 0 else { return nil }
        let staging = StagingLocation.base()
        return SpaceImpact.Staging(
            volumeName: SpaceCheck.volumeName(at: staging),
            needed: plan.downloadBytes,
            free: SpaceCheck.localVolumeFreeBytes(at: staging)
        )
    }

    /// Free space at the destination: a cloud account's `total − used` quota,
    /// or a local volume's free bytes. nil = unlimited / unknown.
    private func availableSpace(for endpoint: SyncEndpoint) async -> Int64? {
        switch endpoint {
        case .cloud(let accountId, _):
            guard let quota = await appState.syncManager.storageQuota(for: accountId),
                  let total = quota.totalBytes, total > 0 else { return nil }
            return max(0, total - quota.usedBytes)
        case .local(let url):
            return SpaceCheck.localVolumeFreeBytes(at: url)
        case .offlineIndexed:
            return nil
        }
    }

    private func startSync() async {
        guard let plan, let (src, dst) = plannedEndpoints, plan.matches(mode: mode, direction: direction) else { return }
        let destSide: PanelSide = plan.direction == .leftToRight ? .right : .left
        let label: String
        switch plan.mode {
        case .mirror:   label = "Mirroring"
        case .newer:    label = "Syncing newer"
        case .additive: label = "Adding"
        }
        let transfer = TransferProgress(operation: label, totalItems: plan.operations.count)
        appState.addTransfer(transfer, panel: destSide)
        transfer.task = Task {
            await SyncExecutor.execute(plan: plan, source: src, destination: dst, progress: transfer)
            if let destAccountId = appState.cloudAccountId(for: destSide) {
                await appState.cloudFileManager(for: destAccountId, side: destSide).refresh()
            } else {
                await appState.fileManager(for: destSide).refresh()
            }
        }
        dismiss()
    }
}
