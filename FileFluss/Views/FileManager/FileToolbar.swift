import SwiftUI
import FileFlussCore

/// The main window's toolbar. Each layout arranges it differently and keeps
/// its own customization, see `LayoutToolbar`.
struct FileToolbar: CustomizableToolbarContent {
    @Environment(AppState.self) private var appState

    private var layout: MainWindowLayout { appState.mainWindowLayout }

    private var activeCloudVM: CloudFileManagerViewModel? {
        guard let id = appState.cloudAccountId(for: appState.activePanel) else { return nil }
        return appState.cloudFileManager(for: id, side: appState.activePanel)
    }

    private var canGoBack: Bool {
        activeCloudVM?.canGoBack ?? appState.activeFileManager.canGoBack
    }

    private var canGoForward: Bool {
        activeCloudVM?.canGoForward ?? appState.activeFileManager.canGoForward
    }

    // Split up because `ToolbarContentBuilder` takes at most ten items per
    // block. Xcode 27 accepts more, Xcode 26 — which builds the release —
    // does not, so the eleventh item compiled here and failed in CI with
    // "extra argument in call". Keep each group under ten.
    var body: some CustomizableToolbarContent {
        navigationItems
        searchInTheMiddle
        panelItems
        // Bridge starts with the transfers, the other two end with them.
        if layout == .bridge {
            transfersItem
            cloudAccountsItem
            hiddenFilesItem
            refreshItem
            singlePaneItem
        } else {
            singlePaneItem
            hiddenFilesItem
            refreshItem
            cloudAccountsItem
            // Command shows its transfers below the panels at all times.
            if layout == .traditional {
                transfersItem
                searchAtTheEnd
            }
        }
    }

    @ToolbarContentBuilder
    private var navigationItems: some CustomizableToolbarContent {
        // Navigation buttons stay pinned — they're effectively a back/forward
        // pair, not a customizable widget.
        ToolbarItem(id: "navigation.back", placement: .navigation) {
            Button {
                if let cloudVM = activeCloudVM {
                    Task { await cloudVM.navigateBack() }
                } else {
                    Task { await appState.activeFileManager.navigateBack() }
                }
            } label: {
                Label(L10n.text("Back"), systemImage: "chevron.left")
            }
            .buttonStyle(LayoutIconButtonStyle())
            .disabled(!canGoBack)
        }
        .customizationBehavior(.disabled)
        .withoutToolbarGlass()

        ToolbarItem(id: "navigation.forward", placement: .navigation) {
            Button {
                if let cloudVM = activeCloudVM {
                    Task { await cloudVM.navigateForward() }
                } else {
                    Task { await appState.activeFileManager.navigateForward() }
                }
            } label: {
                Label(L10n.text("Forward"), systemImage: "chevron.right")
            }
            .buttonStyle(LayoutIconButtonStyle())
            .disabled(!canGoForward)
        }
        .customizationBehavior(.disabled)
        .withoutToolbarGlass()

        // In place of the title. Can't be taken out by customizing: the
        // setting for it is in Settings → Appearance.
        if appState.showsLayoutSwitcher {
            ToolbarItem(id: "layoutSwitcher", placement: .navigation) {
                LayoutSwitcher().padding(.leading, 6).padding(.trailing, 8)
            }
            .customizationBehavior(.disabled)
            .withoutToolbarGlass()
        } else if layout == .bridge {
            ToolbarItem(id: "appIcon", placement: .navigation) {
                ToolbarAppIcon()
                    .frame(width: 22, height: 22)
                    .padding(.leading, 6)
                    .accessibilityHidden(true)
            }
            .customizationBehavior(.disabled)
            .withoutToolbarGlass()
        }
    }

    /// Bridge and Command put the search in the middle; Traditional has it
    /// at the end, where it always was.
    @ToolbarContentBuilder
    private var searchInTheMiddle: some CustomizableToolbarContent {
        if layout != .traditional {
            ToolbarItem(id: "searchField", placement: .principal) {
                SearchFieldButton(title: L10n.text("Search all sources"))
                    .frame(minWidth: 180, idealWidth: searchWidth, maxWidth: searchWidth)
            }
            .withoutToolbarGlass()
        }
    }

    /// Narrower where the "On drop" switch needs room beside it.
    private var searchWidth: CGFloat {
        layout == .bridge && !appState.singlePaneMode ? 420 : 300
    }

    /// What acts on both panels. Bridge has Sync and Compare between the
    /// panels, Command below them.
    @ToolbarContentBuilder
    private var panelItems: some CustomizableToolbarContent {
        // Keeps the tools at the far end, as the title does where it is shown.
        if layout == .traditional, appState.showsLayoutSwitcher {
            ToolbarItem(id: "layoutSwitcher.space", placement: .primaryAction) { Spacer() }
                .customizationBehavior(.disabled)
        }
        if layout == .traditional, !appState.singlePaneMode {
            ToolbarItem(id: "sync", placement: .primaryAction) {
                SyncToolbarButton().buttonStyle(LayoutButtonStyle()).padding(.horizontal, 3)
            }
            .withoutToolbarGlass()

            ToolbarItem(id: "compare", placement: .primaryAction) {
                CompareToolbarButton().buttonStyle(LayoutButtonStyle()).padding(.horizontal, 3)
            }
            .withoutToolbarGlass()
        }
        // With one pane, Bridge has no middle column to hold the switch.
        if layout != .bridge || appState.singlePaneMode {
            ToolbarItem(id: "onDrop", placement: .primaryAction) {
                OnDropToolbarSwitch(selection: Bindable(appState).dragDropMode)
            }
            .withoutToolbarGlass()
        }
    }

    private var singlePaneItem: some CustomizableToolbarContent {
        ToolbarItem(id: "singlePane", placement: .primaryAction) {
            Button {
                appState.singlePaneMode.toggle()
            } label: {
                Label(L10n.text("Single Pane"), systemImage: "rectangle.split.2x1")
            }
            .buttonStyle(LayoutIconButtonStyle(isOn: appState.singlePaneMode))
            .accessibilityAddTraits(appState.singlePaneMode ? .isSelected : [])
            .help(L10n.text("Show a single pane (hides the second panel)"))
        }
        .withoutToolbarGlass()
    }

    private var hiddenFilesItem: some CustomizableToolbarContent {
        ToolbarItem(id: "hiddenFiles", placement: .primaryAction) {
            HiddenFilesToolbarButton(cloudVM: activeCloudVM)
        }
        .withoutToolbarGlass()
    }

    private var refreshItem: some CustomizableToolbarContent {
        ToolbarItem(id: "refresh", placement: .primaryAction) {
            Button {
                Task { await appState.refreshVisiblePanels() }
            } label: {
                Label(L10n.text("Refresh"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(LayoutIconButtonStyle())
            .help(L10n.text("Refresh both panels"))
        }
        .withoutToolbarGlass()
    }

    private var cloudAccountsItem: some CustomizableToolbarContent {
        ToolbarItem(id: "cloudAccounts", placement: .primaryAction) {
            CloudAccountsToolbarButton().buttonStyle(LayoutIconButtonStyle())
        }
        .withoutToolbarGlass()
    }

    private var transfersItem: some CustomizableToolbarContent {
        ToolbarItem(id: "transfers", placement: .primaryAction) {
            TransfersToolbarButton(showsTitle: layout == .bridge)
                .padding(.horizontal, 3)
        }
        .withoutToolbarGlass()
    }

    private var searchAtTheEnd: some CustomizableToolbarContent {
        ToolbarItem(id: "search", placement: .primaryAction) {
            SearchFieldButton(title: L10n.text("Search"))
                .frame(width: 128)
                .padding(.trailing, 6)
        }
        .withoutToolbarGlass()
    }
}

private extension CustomizableToolbarContent {
    /// macOS 26 groups toolbar buttons in glass capsules. The layouts bring
    /// their own buttons, which would sit as frames inside frames.
    @ToolbarContentBuilder
    func withoutToolbarGlass() -> some CustomizableToolbarContent {
        if #available(macOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

/// Carries the toolbar, apart from the panels: every layout has its own,
/// with its own saved arrangement, so changing the layout replaces it. The
/// panels beside it are left as they are.
struct LayoutToolbar: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Color.clear
            .toolbar(id: "mainWindow.\(appState.mainWindowLayout.rawValue)") {
                FileToolbar()
            }
            // A new toolbar brings its own background, which would cover the
            // layout's colour in the title bar (see `WindowTint`).
            .toolbarBackground(.hidden, for: .windowToolbar)
            .modifier(TitleRemoval(isRemoved: appState.showsLayoutSwitcher))
            .id(appState.mainWindowLayout)
    }
}

/// Takes the title out of the title bar where the layout switcher stands in
/// its place. The window keeps its name, in the Window menu for example.
private struct TitleRemoval: ViewModifier {
    let isRemoved: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: isRemoved ? .title : nil)
        } else {
            content.background(TitleVisibility(isVisible: !isRemoved))
        }
    }
}

/// The same for macOS 14, where SwiftUI has no word for it.
private struct TitleVisibility: NSViewRepresentable {
    let isVisible: Bool

    func makeNSView(context: Context) -> TitleView { TitleView() }

    func updateNSView(_ view: TitleView, context: Context) {
        view.isTitleVisible = isVisible
    }

    final class TitleView: NSView {
        var isTitleVisible = true { didSet { apply() } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // Once more after SwiftUI has put in the toolbar this view comes
            // with, which brings the title back.
            DispatchQueue.main.async { [self] in apply() }
        }

        private func apply() {
            window?.titleVisibility = isTitleVisible ? .visible : .hidden
        }
    }
}

/// The "On drop" switch. Behind the toolbar's arrow (») macOS shows an item's
/// first control, and a switch drawn from single buttons ends up there as a
/// line of text that does nothing, or not at all. The picker nobody sees gives
/// that menu the name and the three choices.
struct OnDropToolbarSwitch: View {
    @Binding var selection: DragDropMode

    var body: some View {
        ZStack {
            OnDropPicker(selection: $selection)
                .pickerStyle(.segmented)
                .frame(width: 0, height: 0)
                .opacity(0)
                .allowsHitTesting(false)
                .focusable(false)
                .accessibilityHidden(true)
            OnDropSwitch(selection: $selection)
        }
        .padding(.horizontal, 6)
    }
}

/// Shows or hides hidden files in whichever panel is active, cloud or local.
private struct HiddenFilesToolbarButton: View {
    let cloudVM: CloudFileManagerViewModel?
    @Environment(AppState.self) private var appState

    private var isOn: Bool {
        cloudVM?.showHiddenFiles ?? appState.activeFileManager.showHiddenFiles
    }

    var body: some View {
        Button {
            if let cloudVM {
                cloudVM.showHiddenFiles.toggle()
            } else {
                appState.activeFileManager.showHiddenFiles.toggle()
                Task { await appState.activeFileManager.refresh() }
            }
        } label: {
            Label(L10n.text("Hidden Files"), systemImage: isOn ? "eye" : "eye.slash")
        }
        .buttonStyle(LayoutIconButtonStyle(isOn: isOn))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .help(L10n.text("Show hidden files"))
    }
}

/// Sync toolbar button. Disabled when either panel sits on an offline
/// source — there's no live destination to write to — and shows a tooltip
/// explaining why. Clicking the disabled button does nothing; macOS
/// surfaces the `.help` text on hover, including for disabled controls.
private struct SyncToolbarButton: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let blocked = appState.hasOfflineSelection
        Button {
            if !blocked { appState.showSyncSheet = true }
        } label: {
            Label(L10n.text("Sync"), systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(blocked)
        .help(blocked
              ? L10n.text("It's not possible to sync with an offline folder.")
              : L10n.text("Sync left and right panels"))
    }
}

/// Opens the Settings window straight to the Cloud Accounts tab. Sets the
/// requested tab on `AppState` before opening so SettingsView can deep-link.
private struct CloudAccountsToolbarButton: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            appState.requestedSettingsTab = .cloud
            openWindow(id: "settings")
        } label: {
            Label(L10n.text("Cloud Accounts"), systemImage: "cloud")
        }
        .help(L10n.text("Open cloud accounts settings"))
    }
}

/// Compare needs to bump `compareTrigger` so the compare window snapshots
/// the *currently* selected folders, instead of re-running every time the
/// user navigates a panel.
private struct CompareToolbarButton: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            appState.compareTrigger = UUID()
            openWindow(id: "compare")
        } label: {
            Label(L10n.text("Compare"), systemImage: "arrow.left.arrow.right.square")
        }
        .help(L10n.text("Compare the two folders side by side"))
    }
}

// MARK: - Quick Filter bar

/// Inline filter bar shown above a panel's file list when the user invokes
/// Edit → Quick Filter… (default ⌘S / ⌥⌘F). Mutates the panel's `searchText`
/// directly — the existing `filteredItems` pipeline picks the result up
/// without further plumbing. Escape clears + hides the bar.
struct PanelFilterBar: View {
    @Binding var text: String
    @Binding var isVisible: Bool
    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .foregroundStyle(.secondary)
            TextField(L10n.text("Filter visible items…"), text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onExitCommand {
                    text = ""
                    isVisible = false
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L10n.text("Clear filter"))
            }
            Button {
                text = ""
                isVisible = false
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help(L10n.text("Close filter (Esc)"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(palette.sidebar.ui)
        .onAppear { focused = true }
    }
}

/// The app's icon, which `AppDelegate` changes with the appearance.
private struct ToolbarAppIcon: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            // Drawn anew when the appearance changes, as nothing else tells of the new icon.
            .id(colorScheme)
    }
}
