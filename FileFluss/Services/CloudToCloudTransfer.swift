import Foundation
import os
import FileFlussCore

/// Copies or moves items from one cloud account to another, through this Mac.
///
/// Every byte comes down to the staging folder and goes up again. It used to
/// be done in two phases — everything downloaded, then everything uploaded —
/// so nothing reached the other account until the last file had come down,
/// and the staging folder had to hold the whole selection. Now it is one
/// pipeline:
///
/// 1. The selected items are walked once, which gives the files in the order
///    they will be uploaded, their sizes, and the names they get.
/// 2. A `DownloadPrefetcher` downloads those files a few at a time, never
///    holding more than a few files or a gigabyte in staging.
/// 3. The uploads run in order, one at a time: each top-level item's folders
///    are created before the files that go in them, and each file goes up the
///    moment it has landed, while the next ones are still coming down.
///
/// What a top-level item means is unchanged: it succeeds only when all of it
/// arrived, a failure ends that item but not the rest, Replace keeps the old
/// copy until the new one is complete, and a move deletes only the sources
/// that made it across.
@MainActor
enum CloudToCloudTransfer {

    /// The prefetcher's limits; tests make them small.
    static var limits: DownloadPrefetcher.Limits = .standard
    /// The staging folder's name starts with this; tests look for leftovers by it.
    static var stagingPrefix = "cloud-transfer"

    /// A file to fetch, as the prefetcher's download step needs it.
    private struct SourceFile: Sendable {
        let item: CloudFileItem
        /// Reads it: the account, with the vaults that go along closed.
        let provider: any CloudProvider
        /// The name it takes in staging, and so at the destination.
        let localName: String
        /// Tags just learned from the service itself, for a file inside a
        /// folder never listed in a panel.
        let knownTags: [FileTag]?
        let exportExtensions: [String]
    }

    /// Something inside a top-level folder, in the order it is uploaded:
    /// every folder comes before what is in it.
    private struct Entry {
        let item: CloudFileItem
        /// Below the top-level folder, under the names they get there.
        let relativePath: String
        /// The prefetcher's index for a file; nil for a folder.
        let fileIndex: Int?
        let knownTags: [FileTag]?
    }

    private struct Plan {
        let item: CloudFileItem
        let localName: String
        let renamedForClash: Bool
        let resolution: CloudFileManagerViewModel.PreFlightResult
        /// The prefetcher's index for a top-level file.
        var fileIndex: Int?
        var entries: [Entry] = []
        /// One past the last prefetcher index belonging to this item.
        var endIndex = 0
        /// The Cryptomator vaults among the folders, as in `Entry`; "" is
        /// the item itself.
        var vaults: [String] = []
        var walkError: String?
    }

    /// Everything one run needs, so the helpers below don't take ten arguments.
    private struct Context {
        let sourceVM: CloudFileManagerViewModel
        let targetVM: CloudFileManagerViewModel
        let sourceProvider: any CloudProvider
        var targetProvider: any CloudProvider
        let progress: TransferProgress?
        let queue: DownloadPrefetcher
        let remoteBase: String
    }

    static func run(
        items: [CloudFileItem],
        from sourceVM: CloudFileManagerViewModel,
        to targetVM: CloudFileManagerViewModel,
        targetSubfolderPath: String? = nil,
        progress: TransferProgress?,
        deleteFromSource: Bool
    ) async {
        // Conflicts are settled before anything is downloaded, so no
        // bandwidth goes on items the user then skips. A subfolder target is
        // listed for that; the open folder is what the panel already shows.
        let targetExistingItems: [CloudFileItem]?
        if let targetSubfolderPath {
            let provider = await SyncEngine.shared.provider(for: targetVM.accountId)
            do {
                targetExistingItems = try await provider?.listDirectory(at: targetSubfolderPath) ?? []
            } catch {
                // Not knowing what's there isn't the same as nothing being
                // there: going on would overwrite without asking.
                progress?.failAll(items.map(\.name), error: L10n.format("Couldn't check the destination for items with the same name: %@", error.localizedDescription))
                return
            }
        } else {
            targetExistingItems = nil
        }
        let resolutions = await targetVM.preFlightConflictCheck(sourceItems: items, against: targetExistingItems)
        let toTransfer = resolutions.filter { $0.1 != .skip }
        guard !toTransfer.isEmpty else {
            progress?.endTime = Date()
            progress?.isComplete = true
            return
        }
        let conflictPool = targetExistingItems ?? targetVM.items
        let remoteBase = targetSubfolderPath ?? targetVM.currentPath

        guard let sourceProvider = await SyncEngine.shared.provider(for: sourceVM.accountId),
              let targetProvider = await SyncEngine.shared.provider(for: targetVM.accountId) else {
            SupportLogger.shared.log("cloud-to-cloud aborted: provider unavailable", category: "transfer", level: .error)
            let message = L10n.text("Cloud account not connected")
            targetVM.actionError = message
            progress?.failAll(toTransfer.map(\.0.name), error: message)
            return
        }

        // The folder the user chose in Settings → Storage, not the system
        // temp folder: moving the cache to an external drive exists so a big
        // transfer doesn't fill the internal disk.
        let tempDir = StagingLocation.stagingDirectory(prefix: stagingPrefix)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        if let progress {
            progress.isCloudToCloud = true
            progress.isCloudDownload = true
            progress.isCloudUpload = true
            progress.currentPhase = .downloading
            progress.downloadStartTime = Date()
            progress.transferredFileNames = toTransfer.map(\.0.name)
            progress.transferredFolderNames = Set(toTransfer.map(\.0).filter(\.isDirectory).map(\.name))
            // Downloads and uploads run side by side: only the upload of the
            // file being sent may move that file's own bar.
            progress.currentFileCountsDownloads = false
        }

        // Walk what's selected: one listing pass, which also gives the sizes
        // the progress bar and the space check need.
        let caseSensitive = LocalNameClaims.isCaseSensitive(tempDir)
        var files: [SourceFile] = []
        let plans = await makePlans(
            toTransfer, sourceVM: sourceVM, provider: sourceProvider,
            caseSensitive: caseSensitive, files: &files, progress: progress
        )
        if wasCancelled(progress) {
            finish(progress)
            return
        }

        let expectedBytes = files.reduce(Int64(0)) { $0 + max(0, $1.item.size) }
        let largest = files.map { max(0, $0.item.size) }.max() ?? 0
        if let progress {
            progress.expectedBytesDownload = expectedBytes
            progress.expectedBytesUpload = expectedBytes
            progress.totalFiles = files.count
            progress.expectedFiles = files.count
        }

        // Only what is between its download and the end of its upload sits
        // in staging, so the disk needs room for the largest file — not the
        // whole transfer. A disk that can't hold even that is said now,
        // rather than as a disk-full error half way through.
        var limits = Self.limits
        let free = SpaceCheck.localVolumeFreeBytes(at: tempDir)
        if let free {
            if largest > free {
                let needed = ByteCountFormatter.string(fromByteCount: largest, countStyle: .file)
                let available = ByteCountFormatter.string(fromByteCount: max(0, free), countStyle: .file)
                let volume = SpaceCheck.volumeName(at: tempDir)
                let message = L10n.format(
                    "The files pass through this Mac on the way between the two accounts: that needs %@ on %@, which has %@ free. Free up space, or choose another folder in Settings → Storage.",
                    needed, volume, available
                )
                SupportLogger.shared.log(
                    "cloud-to-cloud refused: needs \(largest) bytes staged on \(volume), \(free) free",
                    category: "transfer", level: .error
                )
                if let progress {
                    progress.errorMessage = message
                    progress.endTime = Date()
                    progress.isComplete = true
                }
                return
            }
            // Never plan to use more than half of what's free.
            limits.bytesAhead = min(limits.bytesAhead, max(largest, free / 2))
        }

        let queue = makeQueue(files: files, sourceVM: sourceVM, stagingDirectory: tempDir, limits: limits, progress: progress)
        await queue.start()
        let context = Context(
            sourceVM: sourceVM, targetVM: targetVM,
            sourceProvider: sourceProvider, targetProvider: targetProvider,
            progress: progress, queue: queue, remoteBase: remoteBase
        )
        let existingNames = Set(conflictPool.map(\.name))
        var deliveredFolders: [(from: String, to: String)] = []

        for plan in plans {
            if wasCancelled(progress) { break }
            if let walkError = plan.walkError {
                progress?.recordFailure(plan.item.name, error: walkError)
                continue
            }
            do {
                let finalPath = try await deliver(plan, context: context, conflictPool: conflictPool, existingNames: existingNames)
                if plan.item.isDirectory {
                    deliveredFolders.append((plan.item.path, finalPath))
                    await vaultsArrived(plan, at: finalPath, context: context)
                }
                progress?.recordSuccess(plan.item.name)
            } catch {
                // Whatever of this item is still coming down is not wanted.
                await queue.discard(below: plan.endIndex)
                if wasCancelled(progress) {
                    // Cancelling isn't a failure to report.
                    progress?.recordSkip(plan.item.name)
                    continue
                }
                targetVM.actionError = error.localizedDescription
                progress?.recordFailure(plan.item.name, error: error.localizedDescription)
                // The rest of the batch goes on: one bad file (a >4 GiB
                // upload the provider rejects) mustn't cancel everything.
            }
        }

        // Stops downloads still running and deletes what they staged.
        await queue.shutDown()
        await targetVM.loadDirectory()

        if let progress {
            if progress.downloadEndTime == nil { progress.downloadEndTime = Date() }
            progress.uploadEndTime = Date()
            // What is still in the inbox counts before any top-up, or it
            // would be counted twice.
            progress.flushBytes()
            if !progress.isCancelled {
                // Providers that don't stream report no bytes; the bar must
                // still end full rather than at the halfway mark.
                if progress.downloadBytes < expectedBytes {
                    progress.addDownloadBytes(expectedBytes - progress.downloadBytes)
                }
                if progress.uploadBytes < expectedBytes {
                    progress.addUploadBytes(expectedBytes - progress.uploadBytes)
                }
            }
            progress.totalBytes = progress.downloadBytes + progress.uploadBytes
        }

        if deleteFromSource {
            // Only what actually arrived at the destination: a failure, a
            // skip or a cancel all leave sources that were never transferred.
            let landed = progress?.succeededNames ?? []
            let transferred = toTransfer.map(\.0).filter { landed.contains($0.name) }
            if !transferred.isEmpty {
                for folder in deliveredFolders {
                    await SyncEngine.shared.folderMoved(
                        accountId: sourceVM.accountId, from: folder.from, toAccount: targetVM.accountId, to: folder.to
                    )
                }
                await sourceVM.deleteItems(transferred)
                await sourceVM.loadDirectory()
            }
        }

        finish(progress)
    }

    // MARK: - Planning

    private static func makePlans(
        _ toTransfer: [(CloudFileItem, CloudFileManagerViewModel.PreFlightResult)],
        sourceVM: CloudFileManagerViewModel,
        provider: any CloudProvider,
        caseSensitive: Bool,
        files: inout [SourceFile],
        progress: TransferProgress?
    ) async -> [Plan] {
        // Siblings this Mac would store under one name — README.md and
        // Readme.md from a case-sensitive server — get a name each, as they
        // always have on the way through.
        let names = LocalNameClaims.localNames(for: toTransfer.map(\.0.name), caseSensitive: caseSensitive)
        let providerType = provider.providerType
        var plans: [Plan] = []
        for ((item, resolution), localName) in zip(toTransfer, names) {
            if wasCancelled(progress) { break }
            var plan = Plan(
                item: item,
                localName: localName,
                renamedForClash: localName != SafeLocalPath.fileName(from: item.name),
                resolution: resolution
            )
            if item.isDirectory {
                // A vault that is moved or copied stays one, open or not.
                let source = provider.keepingVaultsEncrypted(in: item.path)
                let lister = WalkLister(root: item, provider: source, parallel: parallelWalkListings)
                defer { lister.cancelAll() }
                do {
                    try await walk(item, relativePath: "", sourceVM: sourceVM, lister: lister, caseSensitive: caseSensitive, plan: &plan, files: &files, progress: progress)
                } catch {
                    if !wasCancelled(progress) {
                        sourceVM.actionError = L10n.format("Failed to download %@: %@", item.name, error.localizedDescription)
                    }
                    plan.walkError = error.localizedDescription
                }
            } else {
                plan.fileIndex = files.count
                files.append(SourceFile(
                    item: item, provider: provider, localName: localName, knownTags: nil,
                    exportExtensions: CloudFileManagerViewModel.exportExtensions(for: item, providerType: providerType)
                ))
            }
            plan.endIndex = files.count
            plans.append(plan)
        }
        return plans
    }

    /// Folder listings a plan's walk keeps in flight. "Preparing…" for a
    /// cloud tree with thousands of folders took folders × round trips one
    /// listing at a time. Tests set it to 1 to compare.
    static var parallelWalkListings = 4

    /// A folder's listing as the walk takes it: its contents, and the
    /// service's own labels where it has them.
    struct WalkListing: Sendable {
        let contents: [CloudFileItem]
        let native: [String: [FileTag]]?
    }

    /// Lists the folders of one tree ahead of a depth-first walk, up to
    /// `parallel` at a time, and hands each listing over when the walk asks
    /// for it — in the order a one-at-a-time walk lists them, so its entries,
    /// every parent before its children, and its errors come out unchanged.
    ///
    /// The folders still to come are kept in walk order: taking a folder's
    /// listing puts its subfolders at the front, since a depth-first walk
    /// goes through them before the folder's later siblings. Prefetching
    /// takes them from the front. A listing that fails is only reported when
    /// the walk reaches it; one the walk never reaches is cancelled.
    @MainActor
    final class WalkLister {
        private struct Upcoming {
            let id: Int
            let folder: CloudFileItem
        }

        let provider: any CloudProvider
        private let parallel: Int
        /// The folders still to list, the next one last, so taking it and
        /// putting subfolders in front of the rest costs nothing however
        /// many there are.
        private var upcoming: [Upcoming]
        private var started: [Int: Task<WalkListing, Error>] = [:]
        private var nextId = 1

        var nativeTagSupport: NativeTagSupport { provider.nativeTagSupport }
        var providerType: CloudProviderType { provider.providerType }

        init(root: CloudFileItem, provider: any CloudProvider, parallel: Int) {
            self.provider = provider
            self.parallel = max(1, parallel)
            self.upcoming = [Upcoming(id: 0, folder: root)]
        }

        /// The listing of `folder`, which must be the next folder of the walk.
        func listing(of folder: CloudFileItem) async throws -> WalkListing {
            let next: Upcoming
            if let first = upcoming.last, first.folder.path == folder.path {
                next = upcoming.removeLast()
            } else {
                // Not where the walk was expected to be: list it on its own.
                next = Upcoming(id: -1, folder: folder)
            }
            if started[next.id] == nil { started[next.id] = Self.list(next.folder, provider) }
            topUp()
            let task = started[next.id]!
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            started[next.id] = nil
            let subfolders = result.contents.filter(\.isDirectory).map { folder -> Upcoming in
                defer { nextId += 1 }
                return Upcoming(id: nextId, folder: folder)
            }
            upcoming.append(contentsOf: subfolders.reversed())
            topUp()
            return result
        }

        func cancelAll() {
            for task in started.values { task.cancel() }
            started.removeAll()
        }

        /// Starts the listings of the next folders of the walk while fewer
        /// than `parallel` are in flight or waiting to be taken.
        private func topUp() {
            for candidate in upcoming.reversed() {
                guard started.count < parallel else { break }
                if started[candidate.id] == nil {
                    started[candidate.id] = Self.list(candidate.folder, provider)
                }
            }
        }

        private static func list(_ folder: CloudFileItem, _ provider: any CloudProvider) -> Task<WalkListing, Error> {
            let path = folder.path
            return Task.detached {
                let contents = try await provider.listDirectory(at: path)
                // A folder never opened in a panel has no record yet. Where
                // the service has labels of its own, they are asked for here
                // so the files inside arrive tagged all the same.
                let native = provider.nativeTagSupport == .none ? nil : try? await provider.nativeTags(inFolder: path)
                return WalkListing(contents: contents, native: native)
            }
        }
    }

    private static func walk(
        _ folder: CloudFileItem,
        relativePath: String,
        sourceVM: CloudFileManagerViewModel,
        lister: WalkLister,
        caseSensitive: Bool,
        plan: inout Plan,
        files: inout [SourceFile],
        progress: TransferProgress?
    ) async throws {
        if wasCancelled(progress) { throw CancellationError() }
        let listing = try await lister.listing(of: folder)
        let contents = listing.contents
        if CryptomatorVaultProvider.looksLikeVault(contents) { plan.vaults.append(relativePath) }
        let childNames = LocalNameClaims.localNames(for: contents.map(\.name), caseSensitive: caseSensitive)
        let support = lister.nativeTagSupport
        let native = listing.native
        let standard = SystemTagNames.standard
        let providerType = lister.providerType
        for (child, childName) in zip(contents, childNames) {
            var childTags: [FileTag]?
            if let native {
                childTags = NativeTagSync.reconcile(
                    stored: await TagStore.shared.tags(account: sourceVM.accountId, path: child.path),
                    native: native[child.path] ?? [],
                    support: support,
                    pending: false,
                    standard: standard
                ).tags
            }
            let childPath = relativePath.isEmpty ? childName : relativePath + "/" + childName
            if child.isDirectory {
                plan.entries.append(Entry(item: child, relativePath: childPath, fileIndex: nil, knownTags: childTags))
                try await walk(child, relativePath: childPath, sourceVM: sourceVM, lister: lister, caseSensitive: caseSensitive, plan: &plan, files: &files, progress: progress)
            } else {
                plan.entries.append(Entry(item: child, relativePath: childPath, fileIndex: files.count, knownTags: childTags))
                files.append(SourceFile(
                    item: child, provider: lister.provider, localName: childName, knownTags: childTags,
                    exportExtensions: CloudFileManagerViewModel.exportExtensions(for: child, providerType: providerType)
                ))
            }
        }
    }

    // MARK: - Downloading

    private static func makeQueue(
        files: [SourceFile],
        sourceVM: CloudFileManagerViewModel,
        stagingDirectory: URL,
        limits: DownloadPrefetcher.Limits,
        progress: TransferProgress?
    ) -> DownloadPrefetcher {
        let account = sourceVM.accountId
        let tagProviderType = sourceVM.providerType
        // Straight into the inbox: `onBytes` fires per network chunk, and a
        // main-actor hop each time costs more than the figure is worth.
        let inbox = progress?.byteInbox
        return DownloadPrefetcher(
            sizes: files.map(\.item.size),
            stagingDirectory: stagingDirectory,
            limits: limits,
            onAllDownloaded: {
                Task { @MainActor in
                    if let progress, progress.downloadEndTime == nil { progress.downloadEndTime = Date() }
                }
            },
            fetch: { index, folder in
                let file = files[index]
                let localURL = try SafeLocalPath.destination(for: file.localName, in: folder)
                let reported = OSAllocatedUnfairLock(initialState: Int64(0))
                try await file.provider.downloadFile(remotePath: file.item.path, to: localURL, onBytes: { bytes in
                    reported.withLock { $0 += bytes }
                    inbox?.addDownload(bytes)
                })
                // A provider that doesn't stream reports nothing; the file
                // still counts once it's here, so the bar keeps moving.
                let missing = file.item.size - reported.withLock { $0 }
                if missing > 0 { inbox?.addDownload(missing) }

                // A Google Workspace document lands under its exported name;
                // for anything else a `Name.pdf` beside it is no concern.
                let landed = file.exportExtensions
                    .lazy.map { localURL.appendingPathExtension($0) }
                    .first { FileManager.default.fileExists(atPath: $0.path) } ?? localURL
                // The source's date goes along: some services take the local
                // file's date from the upload itself.
                try? FileManager.default.setAttributes([.modificationDate: file.item.modificationDate], ofItemAtPath: landed.path)
                // The item's tags come down with it, as Finder tags on the
                // staged file, and go up again from there.
                await TagTransfer.downloaded(fromAccount: account, providerType: tagProviderType, remotePath: file.item.path, to: landed, known: file.knownTags)
                return landed
            }
        )
    }

    // MARK: - Uploading

    /// Uploads one top-level item, as its files come down.
    private static func deliver(
        _ plan: Plan,
        context: Context,
        conflictPool: [CloudFileItem],
        existingNames: Set<String>
    ) async throws -> String {
        let progress = context.progress
        let queue = context.queue
        let deliveredTo: String
        // Staged as "name (2)" next to a sibling of the same name: it goes up
        // under that name, and replaces nothing.
        let replacing = !plan.renamedForClash && plan.resolution == .replace
            ? conflictPool.first(where: { $0.name == plan.item.name })
            : nil
        let keepBoth = !plan.renamedForClash && plan.resolution == .keepBoth
        var tags: [(path: String, tags: [FileTag])] = []

        if let index = plan.fileIndex {
            let staged = try await waitForDownload(index, name: plan.item.name, context: context)
            do {
                var name = staged.lastPathComponent
                if keepBoth {
                    name = CloudFileManagerViewModel.uniqueCloudName(for: name, existing: existingNames)
                }
                let finalPath = join(context.remoteBase, name)
                deliveredTo = finalPath
                if let replacing {
                    try await context.targetProvider.replacingItem(at: replacing.path, finalName: name) { temporaryPath in
                        try await upload(staged, item: plan.item, to: temporaryPath, context: context)
                    }
                } else {
                    try await upload(staged, item: plan.item, to: finalPath, context: context)
                }
                tags.append(contentsOf: fileTags(staged, remotePath: finalPath))
            } catch {
                await queue.release(index)
                throw error
            }
            await queue.release(index)
        } else {
            var name = plan.localName
            if keepBoth {
                name = CloudFileManagerViewModel.uniqueCloudName(for: name, existing: existingNames)
            }
            let finalRoot = join(context.remoteBase, name)
            deliveredTo = finalRoot
            // The folder is new. A vault that FileFluss still has open in
            // this place is gone, and must not encrypt what arrives.
            var context = context
            context.targetProvider = context.targetProvider.keepingVaultsEncrypted(in: finalRoot)
            // Tags are recorded under the folder's final path, also when it
            // is built under a temporary name first.
            tags.append(contentsOf: await folderTags(plan.item, known: nil, remotePath: finalRoot, context: context))
            func build(_ root: String) async throws {
                try await createFolder(root, context: context)
                for entry in plan.entries {
                    if wasCancelled(progress) { throw CancellationError() }
                    let remotePath = root + "/" + entry.relativePath
                    let finalPath = finalRoot + "/" + entry.relativePath
                    guard let index = entry.fileIndex else {
                        try await createFolder(remotePath, context: context)
                        tags.append(contentsOf: await folderTags(entry.item, known: entry.knownTags, remotePath: finalPath, context: context))
                        continue
                    }
                    let staged = try await waitForDownload(index, name: entry.item.name, context: context)
                    do {
                        // A Google document gains its extension on the way.
                        let added = String(staged.lastPathComponent.dropFirst((entry.relativePath as NSString).lastPathComponent.count))
                        try await upload(staged, item: entry.item, to: remotePath + added, context: context)
                        tags.append(contentsOf: fileTags(staged, remotePath: finalPath + added))
                    } catch {
                        await queue.release(index)
                        throw error
                    }
                    await queue.release(index)
                }
            }
            if let replacing {
                try await context.targetProvider.replacingItem(at: replacing.path, finalName: name) { temporaryPath in
                    try await build(temporaryPath)
                }
            } else {
                try await build(finalRoot)
            }
        }

        // The tags go across once the item has: a failed item records none.
        if !tags.isEmpty, context.targetVM.providerType?.keepsTagsInFiles != true {
            await TagStore.shared.setTags(tags, account: context.targetVM.accountId)
        }
        return deliveredTo
    }

    /// The vaults in a folder that arrived are drawn as such there. The tags
    /// given to their files while they were open are kept under decrypted
    /// names, which this transfer never saw.
    private static func vaultsArrived(_ plan: Plan, at finalPath: String, context: Context) async {
        guard !plan.vaults.isEmpty else { return }
        let vaults = plan.vaults.map { inner in
            inner.isEmpty ? (from: plan.item.path, to: finalPath) : (from: plan.item.path + "/" + inner, to: finalPath + "/" + inner)
        }
        if context.sourceVM.providerType?.keepsTagsInFiles != true, context.targetVM.providerType?.keepsTagsInFiles != true {
            for vault in vaults {
                await TagStore.shared.copySubtree(
                    fromAccount: context.sourceVM.accountId, path: vault.from, toAccount: context.targetVM.accountId, to: vault.to
                )
            }
        }
        await context.targetVM.vaultsArrived(vaults.map(\.to))
    }

    /// Waits for a file's download. The bar shows its name meanwhile, but
    /// no per-file progress: other downloads are running alongside it.
    private static func waitForDownload(_ index: Int, name: String, context: Context) async throws -> URL {
        if let progress = context.progress {
            progress.beginFile(name, size: 0)
            progress.currentFilePhase = .downloading
        }
        return try await context.queue.take(index)
    }

    private static func upload(_ staged: URL, item: CloudFileItem, to remotePath: String, context: Context) async throws {
        let progress = context.progress
        if wasCancelled(progress) { throw CancellationError() }
        let size = Int64((try? staged.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? Int(max(0, item.size)))
        if let progress {
            if progress.uploadStartTime == nil { progress.uploadStartTime = Date() }
            // Once uploads are under way the transfer counts as uploading;
            // it doesn't flip back each time it waits for a download.
            progress.currentPhase = .uploading
            progress.currentFilePhase = .uploading
            progress.beginFile(item.name, size: size)
        }
        // Rejected locally before any byte is sent: saves a multi-gigabyte
        // upload the server would refuse anyway.
        try await CloudProviderError.enforceUploadSizeLimit(staged, provider: context.targetProvider)
        let inbox = progress?.byteInbox
        let reported = OSAllocatedUnfairLock(initialState: Int64(0))
        try await context.targetProvider.uploadFile(from: staged, to: remotePath, onBytes: { bytes in
            reported.withLock { $0 += bytes }
            inbox?.addUpload(bytes)
        })
        let missing = size - reported.withLock { $0 }
        if missing > 0 { inbox?.addUpload(missing) }
        // Like Finder: only a change of content changes "Date Modified".
        try? await context.targetProvider.setModificationDate(at: remotePath, to: item.modificationDate)
        if let progress {
            progress.completedItems += 1
        }
    }

    private static func createFolder(_ remotePath: String, context: Context) async throws {
        do {
            try await context.targetProvider.createDirectory(at: remotePath)
        } catch let error as CloudProviderError {
            switch error {
            case .notAuthenticated, .unauthorized:
                throw error
            default:
                // It may already exist: its contents go in all the same.
                SupportLogger.shared.log("create folder \(remotePath) failed (may exist): \(error.localizedDescription)", category: "transfer")
            }
        }
    }

    // MARK: - Tags

    /// The Finder tags of a staged file, written there by its download.
    private static func fileTags(_ staged: URL, remotePath: String) -> [(path: String, tags: [FileTag])] {
        let tags = FinderTags.read(at: staged)
        return tags.isEmpty ? [] : [(remotePath, tags)]
    }

    /// A folder has no staged copy to carry its tags; they are read from
    /// the record, or taken from what the service just said.
    private static func folderTags(_ folder: CloudFileItem, known: [FileTag]?, remotePath: String, context: Context) async -> [(path: String, tags: [FileTag])] {
        if context.sourceVM.providerType?.keepsTagsInFiles == true { return [] }
        let tags: [FileTag]
        if let known {
            tags = known
        } else {
            tags = await TagStore.shared.tags(account: context.sourceVM.accountId, path: folder.path)
        }
        return tags.isEmpty ? [] : [(remotePath, tags)]
    }

    // MARK: - Helpers

    private static func join(_ base: String, _ name: String) -> String {
        base == "/" ? "/\(name)" : "\(base)/\(name)"
    }

    private static func wasCancelled(_ progress: TransferProgress?) -> Bool {
        progress?.isCancelled == true || Task.isCancelled
    }

    private static func finish(_ progress: TransferProgress?) {
        guard let progress else { return }
        progress.endTime = Date()
        progress.isComplete = true
    }
}
