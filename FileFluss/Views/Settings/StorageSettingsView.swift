import SwiftUI
import AppKit
import FileFlussCore

/// Settings → Storage: the preview and download cache.
struct StorageSettingsView: View {
    @Environment(\.palette) private var palette
    @AppStorage("cacheAutoManage") private var autoManage = true
    @AppStorage("cacheMaxSizeMB") private var maxSizeMB = CacheManager.defaultMaxSizeMB
    @AppStorage("cacheAutoDeleteDays") private var autoDeleteDays = CacheManager.defaultAutoDeleteDays
    /// Absolute path of the user-chosen cache/staging folder; empty = default.
    @AppStorage(StagingLocation.customFolderKey) private var cacheFolderPath = ""

    @State private var cache = CacheManager.shared
    @State private var showClearConfirm = false
    @State private var sliderValue: Double = Double(CacheManager.defaultMaxSizeMB)
    @State private var sizeFieldText: String = String(CacheManager.defaultMaxSizeMB)

    private let dayChoices = [1, 3, 7, 14, 30]

    var body: some View {
        SettingsPage(title: L10n.text("Storage")) {
            SettingsGroup(title: L10n.text("Cache Usage"), captions: [
                L10n.text("When the cache exceeds this size, the oldest files are removed first. Applied on launch and when this value changes."),
            ]) {
                VStack(spacing: 8) {
                    HStack(spacing: 12) {
                        LText("Current cache size")
                        Spacer(minLength: 0)
                        if cache.isCalculating {
                            ProgressView().controlSize(.small)
                        }
                        Text(currentSizeText)
                            .monospacedDigit()
                            .foregroundStyle(palette.muted.ui)
                        Button(L10n.text("Clear Cache…")) { showClearConfirm = true }
                            .buttonStyle(LayoutButtonStyle(destructive: true))
                            .disabled(cache.isClearing || (cache.currentSize ?? 0) == 0)
                    }
                    MeterBar(fraction: usedFraction, height: 6)
                }
                .padding(.vertical, 4)
                .settingsRow()
                SettingsToggle(
                    title: L10n.text("Automatically manage cache"),
                    detail: L10n.text("On launch, FileFluss removes cached previews older than the selected age and trims the cache to the size limit below."),
                    isOn: $autoManage
                )
                SettingsRow(title: L10n.text("Delete files older than")) {
                    Picker(L10n.text("Delete files older than"), selection: $autoDeleteDays) {
                        ForEach(dayChoices, id: \.self) { d in
                            Text(d == 1 ? L10n.text("1 day") : L10n.format("%d days", d)).tag(d)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!autoManage)
                }
                HStack(spacing: 14) {
                    LText("Cache Size Limit")
                        .frame(width: 150, alignment: .leading)
                    Slider(
                        value: $sliderValue,
                        in: CacheManager.minSizeMB ... CacheManager.maxSizeMB,
                        onEditingChanged: { editing in
                            if !editing { commitSliderValue() }
                        }
                    )
                    .accessibilityLabel(L10n.text("Cache Size Limit"))
                    TextField(L10n.text("Cache Size Limit"), text: $sizeFieldText)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 68)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { commitFieldValue() }
                    LText("MB")
                        .foregroundStyle(palette.muted.ui)
                }
                .settingsRow()
            }

            SettingsGroup(title: L10n.text("Cache Location"), captions: [
                L10n.text("Where downloads are staged and previews are cached. Choose a folder on an external drive to copy large files from a cloud account without filling your internal disk. If the folder is unavailable, the system folder is used."),
            ]) {
                SettingsPathRow(
                    title: L10n.text("Location"),
                    path: cacheFolderPath.isEmpty ? L10n.text("Default (system folder)") : cacheFolderPath
                ) {
                    if !cacheFolderPath.isEmpty {
                        Button(L10n.text("Reset to Default")) { cacheFolderPath = "" }
                    }
                    Button(L10n.text("Choose…")) { chooseCacheFolder() }
                }
            }

            FinderMountReadCacheSection()
        }
        .confirmationDialog(
            L10n.text("Clear the cache?"),
            isPresented: $showClearConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.text("Clear Cache"), role: .destructive) {
                Task { await cache.clearAll() }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            LText("This removes all cached cloud previews and downloaded files. Files will be re-downloaded on next preview.")
        }
        .task {
            sliderValue = Double(maxSizeMB)
            sizeFieldText = String(maxSizeMB)
            await cache.refreshSize()
        }
    }

    private var limitBytes: Int64 { Int64(maxSizeMB) * 1_000_000 }

    private var usedFraction: Double {
        guard let size = cache.currentSize, limitBytes > 0 else { return 0 }
        return Double(size) / Double(limitBytes)
    }

    private var currentSizeText: String {
        guard let size = cache.currentSize else { return L10n.text("Calculating…") }
        return L10n.format(
            "%@ of %@",
            ByteCountFormatter.string(fromByteCount: size, countStyle: .file),
            ByteCountFormatter.string(fromByteCount: limitBytes, countStyle: .file)
        )
    }

    private func chooseCacheFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        // Surface the panel's built-in "New Folder" button so the user can
        // make a dedicated cache folder before selecting it.
        panel.canCreateDirectories = true
        panel.prompt = L10n.text("Choose")
        panel.message = L10n.text("Choose a folder for FileFluss to stage downloads and cache previews.")
        if panel.runModal() == .OK, let url = panel.url {
            cacheFolderPath = url.path
        }
    }

    private func commitSliderValue() {
        let mb = Int((sliderValue / 50).rounded()) * 50
        sliderValue = Double(mb)
        maxSizeMB = mb
        sizeFieldText = String(mb)
        Task { await cache.enforceMaxSize(mb) }
    }

    private func commitFieldValue() {
        let parsed = Int(sizeFieldText) ?? maxSizeMB
        let clamped = min(max(parsed, Int(CacheManager.minSizeMB)), Int(CacheManager.maxSizeMB))
        maxSizeMB = clamped
        sliderValue = Double(clamped)
        sizeFieldText = String(clamped)
        Task { await cache.enforceMaxSize(clamped) }
    }
}

/// Settings section for the per-mount Finder-mount LRU read cache.
/// Slider stores its value in `LoopbackMountService.cacheBudgetMBKey`
/// (mirrored to `@AppStorage`) and takes effect on the next mount.
private struct FinderMountReadCacheSection: View {
    @Environment(\.palette) private var palette
    @AppStorage(LoopbackMountService.cacheBudgetMBKey) private var maxMB: Int = LoopbackMountService.defaultCacheBudgetMB
    @State private var sliderValue: Double = Double(LoopbackMountService.defaultCacheBudgetMB)
    @State private var usedBytes: Int64?

    var body: some View {
        SettingsGroup(title: L10n.text("Finder-Mount Read Cache"), captions: [
            L10n.text("Each cloud account you mount in Finder keeps recently-downloaded files locally up to this size, so re-opening the same file is instant. New value applies to the next mount."),
        ]) {
            SettingsRow(title: L10n.text("Currently used")) {
                if usedBytes == nil {
                    ProgressView().controlSize(.small)
                }
                Text(usedDisplay)
                    .monospacedDigit()
                    .foregroundStyle(palette.muted.ui)
            }
            HStack(spacing: 14) {
                LText("Limit per account")
                    .frame(width: 150, alignment: .leading)
                Slider(
                    value: $sliderValue,
                    in: 50...5000,
                    onEditingChanged: { editing in
                        if !editing {
                            // Snap to the nearest 50 MB so the stored value
                            // stays tidy without macOS drawing tick marks.
                            let snapped = (Int(sliderValue) / 50) * 50
                            sliderValue = Double(snapped)
                            maxMB = snapped
                        }
                    }
                )
                .accessibilityLabel(L10n.text("Limit per account"))
                Text(L10n.format("%d MB", Int(sliderValue)))
                    .foregroundStyle(palette.muted.ui)
                    .monospacedDigit()
                    .frame(width: 72, alignment: .trailing)
            }
            .settingsRow()
        }
        .onAppear {
            sliderValue = Double(maxMB)
            refreshUsed()
        }
    }

    private var usedDisplay: String {
        guard let bytes = usedBytes else { return "—" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func refreshUsed() {
        let root = LoopbackMountService.readCacheBaseURL
        Task.detached(priority: .utility) {
            let total = Self.directorySize(at: root)
            await MainActor.run { self.usedBytes = total }
        }
    }

    /// Sum of every regular file under `url`. Returns 0 when the directory
    /// doesn't exist yet (no mounts have written a cache).
    nonisolated private static func directorySize(at url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true, let size = values?.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
