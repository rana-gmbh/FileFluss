import SwiftUI
import AppKit
import FileFlussCore

/// Settings → General.
struct GeneralSettingsView: View {
    @AppStorage("showHiddenFiles") private var showHiddenFiles = false
    @AppStorage("confirmDelete") private var confirmDelete = true
    @AppStorage(TerminalLauncher.bundleIDKey) private var terminalBundleID = TerminalLauncher.defaultBundleID
    /// A terminal the user picked with "Choose…" that isn't one of the
    /// known ones; kept so the picker can show its name.
    @State private var customTerminalName: String?
    @AppStorage(SpaceCheck.enabledKey) private var checkSpaceBeforeTransfer = false
    @AppStorage("shareLinkPreferDirectDownload") private var shareLinkPreferDirectDownload = true
    @AppStorage("automaticUpdateChecksEnabled") private var automaticUpdateChecks = true
    @AppStorage("panelStartupMode") private var panelStartupMode = PanelStartupMode.home.rawValue
    /// Mirrors the stored "specific folders" so the picker shows what is set
    /// without re-reading defaults on every redraw.
    @State private var specificLeft: String = ""
    @State private var specificRight: String = ""
    @AppStorage("hasCompletedWelcome") private var hasCompletedWelcome = false
    @AppStorage(AppLanguage.storageKey) private var appLanguage: String = AppLanguage.system.rawValue
    @State private var showRelaunchPrompt = false

    var body: some View {
        SettingsPage(title: L10n.text("General")) {
            SettingsGroup(title: L10n.text("Language")) {
                SettingsRow(
                    title: L10n.text("Language"),
                    detail: L10n.text("System Default follows the language selected in macOS.")
                ) {
                    Picker(L10n.text("Language"), selection: $appLanguage) {
                        ForEach(AppLanguage.allCases) { language in
                            // displayName translates "System Default" (a key) and
                            // passes the native language names through unchanged.
                            Text(L10n.text(language.displayName)).tag(language.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                SettingsRow(title: L10n.text("The menu bar and window titles change after relaunching FileFluss.")) {
                    Button(L10n.text("Relaunch"), action: relaunch).buttonStyle(LayoutButtonStyle())
                }
            }
            .onChange(of: appLanguage) { _, newValue in
                // Mirror the choice into AppleLanguages so a relaunch also
                // localises the menu bar, window titles, and system dialogs —
                // those are macOS-provided and only switch with the process
                // language. In-window content already switched live.
                AppLanguage.apply(.current(from: newValue))
                showRelaunchPrompt = true
            }
            .confirmationDialog(
                L10n.text("Relaunch to finish switching the language?"),
                isPresented: $showRelaunchPrompt
            ) {
                Button(action: relaunch) { LText("Relaunch Now") }
                Button(role: .cancel) { } label: { LText("Later") }
            } message: {
                LText("The app window updated immediately. The menu bar and window titles switch after FileFluss relaunches.")
            }

            SettingsGroup(title: L10n.text("When FileFluss opens"), captions: [
                L10n.text("A folder that no longer exists — a deleted folder, an unplugged drive, a disconnected cloud account — opens at your home folder instead."),
            ]) {
                SettingsRow(title: L10n.text("Show in the panels")) {
                    Picker(L10n.text("Show in the panels"), selection: $panelStartupMode) {
                        ForEach(PanelStartupMode.allCases) { mode in
                            Text(L10n.text(mode.label)).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if panelStartupMode == PanelStartupMode.specific.rawValue {
                    startupFolderRow(title: L10n.text("Left panel"), path: $specificLeft)
                    startupFolderRow(title: L10n.text("Right panel"), path: $specificRight)
                }
            }

            SettingsGroup(title: L10n.text("Files and folders")) {
                SettingsToggle(title: L10n.text("Show hidden files by default"), isOn: $showHiddenFiles)
                SettingsToggle(title: L10n.text("Confirm before deleting"), isOn: $confirmDelete)
                SettingsToggle(
                    title: L10n.text("Check available space before copy or move"),
                    detail: L10n.text("Warns before a transfer that would exceed the destination's storage quota or free disk space. Calculating sizes can add a noticeable delay, so this is off by default for faster file operations."),
                    isOn: $checkSpaceBeforeTransfer
                )
                SettingsToggle(
                    title: L10n.text("Copy direct download links when available"),
                    detail: L10n.text("\"Copy Share Link\" then copies a link that downloads the file straight away, instead of the provider's preview page. Providers that offer no direct link always give their own page."),
                    isOn: $shareLinkPreferDirectDownload
                )
                SettingsRow(title: L10n.text("Open in Terminal uses")) { terminalPicker }
            }

            SettingsGroup(title: L10n.text("Updates and welcome")) {
                SettingsToggle(
                    title: L10n.text("Check for updates automatically"),
                    detail: L10n.text("FileFluss checks daily, verifies each update's signature, and asks before installing."),
                    isOn: $automaticUpdateChecks
                )
                SettingsRow(title: L10n.text("Welcome screen")) {
                    Button(L10n.text("Show Welcome Screen Again")) {
                        hasCompletedWelcome = false
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    .buttonStyle(LayoutButtonStyle())
                }
            }
        }
        .onAppear { loadSpecificFolders() }
    }

    /// Relaunches the app so the menu bar, window titles, and system dialogs
    /// pick up the newly selected language (in-window content already switched
    /// live via LocalizedRoot).
    private func relaunch() {
        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    // MARK: - Open in Terminal (issue #61)

    /// Which terminal "Open in Terminal" uses. Lists the terminals actually
    /// installed, plus whatever the user picked by hand (issue #61).
    @ViewBuilder
    private var terminalPicker: some View {
        let installed = TerminalLauncher.installedTerminals()
        Picker(selection: Binding(
            get: { terminalBundleID },
            set: { newValue in
                if newValue == Self.chooseTerminalTag {
                    chooseTerminalApp()
                } else {
                    terminalBundleID = newValue
                }
            }
        )) {
            ForEach(installed) { terminal in
                Text(terminal.name).tag(terminal.bundleID)
            }
            // A terminal chosen by hand, or one that has since been removed:
            // either way the stored choice stays visible rather than the
            // picker silently showing something else.
            if !installed.contains(where: { $0.bundleID == terminalBundleID }) {
                Text(customTerminalName ?? terminalBundleID).tag(terminalBundleID)
            }
            Divider()
            Text(L10n.text("Choose…")).tag(Self.chooseTerminalTag)
        } label: {
            LText("Open in Terminal uses")
        }
        .labelsHidden()
        .fixedSize()
        .onAppear { customTerminalName = Self.terminalName(for: terminalBundleID) }
    }

    private static let chooseTerminalTag = "filefluss.choose-terminal"

    private static func terminalName(for bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        return url.deletingPathExtension().lastPathComponent
    }

    private func chooseTerminalApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundle = Bundle(url: url),
              let id = bundle.bundleIdentifier else { return }
        terminalBundleID = id
        customTerminalName = url.deletingPathExtension().lastPathComponent
    }

    // MARK: - Startup folders (issue #49)

    private func startupFolderRow(title: String, path: Binding<String>) -> some View {
        SettingsPathRow(title: title, path: path.wrappedValue.isEmpty ? L10n.text("Home folder") : path.wrappedValue) {
            if !path.wrappedValue.isEmpty {
                Button(L10n.text("Reset")) {
                    path.wrappedValue = ""
                    persistSpecificFolders()
                }
            }
            Button(L10n.text("Choose…")) { chooseStartupFolder(into: path) }
        }
    }

    private func chooseStartupFolder(into binding: Binding<String>) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.text("Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        binding.wrappedValue = url.path
        persistSpecificFolders()
    }

    private func loadSpecificFolders() {
        let stored = PanelStartupState.specificFolders()
        if case .local(let path)? = stored.left { specificLeft = path }
        if case .local(let path)? = stored.right { specificRight = path }
    }

    private func persistSpecificFolders() {
        PanelStartupState.setSpecificFolders(
            left: specificLeft.isEmpty ? nil : .local(path: specificLeft),
            right: specificRight.isEmpty ? nil : .local(path: specificRight)
        )
    }
}
