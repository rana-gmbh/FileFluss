import SwiftUI
import FileFlussCore

/// Shows the questions `ConflictPrompter` asks. A view of its own for the same
/// reason as the welcome sheet below: sheets stacked on one view don't surface
/// reliably. The binding ignores writes, because only an answer ends a
/// question, and the sheet can't be dismissed without one.
private struct ConflictSheetHost: View {
    private let prompter = ConflictPrompter.shared

    var body: some View {
        Color.clear.sheet(item: Binding(get: { prompter.current }, set: { _ in })) { question in
            ConflictResolutionView(conflict: question.conflict) { resolution in
                prompter.resolve(resolution)
            }
            .interactiveDismissDisabled()
        }
    }
}

/// Root wrapper that owns the first-launch welcome sheet. The sheet lives
/// here rather than on `ContentView` because that view already presents two
/// other sheets (sync planner, add account) and stacking three `.sheet`
/// modifiers on the same view doesn't reliably surface the late-set one.
struct RootView: View {
    @AppStorage("hasCompletedWelcome") private var hasCompletedWelcome = false
    @State private var showWelcome = false

    var body: some View {
        ContentView()
            .background(WindowFrameAutosaver(defaultsKey: "mainWindowFrame"))
            .background(ConflictSheetHost())
            .background(EncryptedCopySheetHost())
            .background(VaultUnlockSheetHost())
            .sheet(isPresented: $showWelcome) {
                WelcomeView()
            }
            .onChange(of: hasCompletedWelcome, initial: true) { _, completed in
                showWelcome = !completed
            }
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @State private var supportLog = SupportLogService.shared

    /// Persistent per-side sidebar width. Defaults to ~200pt, the same
    /// `idealWidth` used by the previous fixed-frame layout.
    @AppStorage("sidebarWidth.left") private var leftSidebarWidth: Double = 200
    @AppStorage("sidebarWidth.right") private var rightSidebarWidth: Double = 200

    /// Drag-bounds for the resize handle. The lower bound is just wide
    /// enough to show icons + the small selection indicator without
    /// truncation; the upper bound matches the previous `maxWidth` cap
    /// of the fixed layout.
    /// Detent the sidebar magnetically locks to in icon-only mode. Sized
    /// so a 16pt icon sits centred with comfortable padding on each side.
    private static let sidebarCollapsedWidth: Double = 48
    /// Smallest *expanded* width. Set to twice the collapsed detent so the
    /// panel resizes freely all the way down to a narrow text column
    /// before the magnetic snap kicks in — anything below this snaps to
    /// either the icon-only detent or back to this width.
    private static let sidebarExpandedMinWidth: Double = 96
    private static let sidebarMinWidth: Double = 48
    private static let sidebarMaxWidth: Double = 320
    /// Width restored when the user double-clicks the resize handle.
    /// Matches the `@AppStorage` default so first-launch and
    /// double-click land on the same column width.
    private static let sidebarDefaultWidth: Double = 200
    /// Anything below this width renders the sidebar in icon-only mode.
    /// Sits at the midpoint between the two snap detents.
    private static let sidebarCollapseThreshold: Double = 72

    private var layout: MainWindowLayout { appState.mainWindowLayout }
    private var palette: LayoutPalette { .palette(for: layout) }

    var body: some View {
        // One arrangement with optional parts, not one per layout: the two
        // panels keep their place in it, so changing the layout doesn't cost
        // them their scroll position, selection or an open dialog.
        VStack(spacing: 0) {
            if layout != .bridge {
                LayoutDivider()
            }
            HStack(spacing: 0) {
                leadingSidebar
                if shows(.left) {
                    panel(.left)
                }
                if !appState.singlePaneMode {
                    if layout == .bridge {
                        BridgeColumn()
                    } else {
                        LayoutDivider(axis: .vertical)
                    }
                }
                if shows(.right) {
                    panel(.right)
                }
                trailingSidebar
            }
            if layout == .command {
                CommandDock()
                CommandBar()
            }
        }
        .background(palette.window.ui, ignoresSafeAreaEdges: [])
        .modifier(PanelSourceNavigator(panelSide: .left))
        .modifier(PanelSourceNavigator(panelSide: .right))
        .background(SidebarDropDialogHost())
        .background(LayoutToolbar())
        .background(WindowTint(color: palette.toolbar))
        .overlay(alignment: .top) {
            if supportLog.isRecording {
                supportLogBanner
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay {
            if appState.isCheckingSpace {
                spaceCheckHUD
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: supportLog.isRecording)
        .animation(.easeInOut(duration: 0.2), value: appState.isCheckingSpace)
        .sheet(isPresented: Binding(
            get: { appState.showSyncSheet && !appState.singlePaneMode },
            set: { appState.showSyncSheet = $0 }
        )) {
            SyncPlannerView()
                .environment(appState)
        }
        .sheet(isPresented: Bindable(appState.syncManager).isAddingAccount) {
            AddCloudAccountView()
                .environment(appState)
        }
        .sheet(item: Bindable(appState).reconnectSheetAccount) { account in
            EditCloudAccountView(account: account, isReconnecting: true)
                .environment(appState)
        }
        .sheet(isPresented: Bindable(appState).showGoToFolder) {
            GoToFolderSheet()
                .environment(appState)
        }
        .confirmationDialog(
            L10n.text("Not enough space"),
            isPresented: Binding(
                get: { appState.pendingSpaceWarning != nil },
                set: { if !$0 { appState.pendingSpaceWarning = nil } }
            ),
            presenting: appState.pendingSpaceWarning
        ) { warning in
            Button(L10n.format("%@ Anyway", L10n.text(warning.verb)), role: .destructive) {
                appState.pendingSpaceWarning = nil
                warning.proceed()
            }
            Button(L10n.text("Cancel"), role: .cancel) { appState.pendingSpaceWarning = nil }
        } message: { warning in
            Text(SpaceImpactFormatter.warning(warning.impact, verb: warning.verb))
        }
        .alert(
            L10n.text("Couldn't open a terminal"),
            isPresented: Binding(
                get: { appState.terminalError != nil },
                set: { if !$0 { appState.terminalError = nil } }
            ),
            presenting: appState.terminalError
        ) { _ in
            Button(L10n.text("OK"), role: .cancel) { appState.terminalError = nil }
        } message: { message in
            Text(message)
        }
        .rarInstallPrompt()
        .onReceive(NotificationCenter.default.publisher(for: .requestShowStorageWindow)) { _ in
            openWindow(id: "storage")
        }
        .onReceive(NotificationCenter.default.publisher(for: .requestShowDuplicatesWindow)) { _ in
            openWindow(id: "duplicates")
        }
        .onReceive(NotificationCenter.default.publisher(for: .requestShowCompareWindow)) { _ in
            openWindow(id: "compare")
        }
        .onReceive(NotificationCenter.default.publisher(for: KeyboardCommand.openSearch.notification)) { _ in
            openWindow(id: "search")
        }
        .environment(\.palette, palette)
        .tint(palette.accent.ui)
    }

    private var spaceCheckHUD: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            LText("Checking available space…")
                .font(.callout)
            LText("Calculating the size of the items and the destination.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(width: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.secondary.opacity(0.2)))
        .shadow(radius: 12, y: 4)
    }

    private var supportLogBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "record.circle.fill")
                .foregroundStyle(.red)
                .symbolEffect(.pulse)
            LText("Recording support log — reproduce the issue now")
                .font(.callout)
            Text(supportLog.elapsedText)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Button(L10n.text("Stop & Save…")) {
                supportLog.stop()
            }
            .font(.callout)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(.secondary.opacity(0.2)))
        .shadow(radius: 4, y: 2)
    }

    // MARK: - Sidebars

    /// Traditional: the left panel's. Bridge: the only one, for whichever
    /// panel is active.
    @ViewBuilder
    private var leadingSidebar: some View {
        switch layout {
        case .traditional:
            if shows(.left) {
                sidebar(.left, width: $leftSidebarWidth)
                resizeHandle(.left, width: $leftSidebarWidth)
            }
        case .bridge:
            sidebar(appState.activePanel, width: $leftSidebarWidth, servesBothPanels: true)
            resizeHandle(.left, width: $leftSidebarWidth, showsLine: false)
        case .command:
            EmptyView()
        }
    }

    @ViewBuilder
    private var trailingSidebar: some View {
        if layout == .traditional, shows(.right) {
            resizeHandle(.right, width: $rightSidebarWidth)
            sidebar(.right, width: $rightSidebarWidth)
        }
    }

    private func sidebar(_ side: PanelSide, width: Binding<Double>, servesBothPanels: Bool = false) -> some View {
        SidebarView(
            panelSide: side,
            collapsed: width.wrappedValue < Self.sidebarCollapseThreshold,
            servesBothPanels: servesBothPanels
        )
        .frame(width: width.wrappedValue)
    }

    private func resizeHandle(_ side: PanelSide, width: Binding<Double>, showsLine: Bool = true) -> some View {
        SidebarResizeHandle(
            width: width,
            side: side,
            showsLine: showsLine,
            minWidth: Self.sidebarMinWidth,
            maxWidth: Self.sidebarMaxWidth,
            defaultWidth: Self.sidebarDefaultWidth,
            collapsedSnapWidth: Self.sidebarCollapsedWidth,
            expandedSnapMinWidth: Self.sidebarExpandedMinWidth
        )
    }

    // MARK: - Panels

    /// In single-pane mode only the active panel is on screen.
    private func shows(_ side: PanelSide) -> Bool {
        !appState.singlePaneMode || appState.activePanel == side
    }

    private func panel(_ side: PanelSide) -> some View {
        VStack(spacing: 0) {
            if layout == .command {
                SourceStrip(panelSide: side)
                LayoutDivider()
            }
            filePanelContent(side: side)
        }
        .background(palette.panel.ui, ignoresSafeAreaEdges: [])
        .modifier(PanelFrame(
            isCard: layout == .bridge,
            // Pointless with only one pane.
            isActive: appState.activePanel == side && !appState.singlePaneMode
        ))
        .padding(.vertical, layout == .bridge ? 8 : 0)
        .padding(.trailing, layout == .bridge && (side == .right || appState.singlePaneMode) ? 10 : 0)
        .contentShape(Rectangle())
        .onTapGesture {
            appState.activePanel = side
        }
    }

    @ViewBuilder
    private func filePanelContent(side: PanelSide) -> some View {
        let sidebarItem = appState.sidebarSelection(for: side)

        switch sidebarItem {
        case .cloudAccount(let account):
            if account.isConnected && !account.isOfflineMode {
                CloudFileListView(panelSide: side, accountId: account.id)
            } else {
                OfflineSourceView(sourceId: account.id.uuidString, panelSide: side)
            }
        case .cloudFolder(let accountId, let path):
            if let account = appState.syncManager.accountFor(id: accountId),
               account.isConnected,
               !account.isOfflineMode {
                CloudFileListView(panelSide: side, accountId: accountId)
            } else {
                OfflineSourceView(sourceId: accountId.uuidString, panelSide: side, initialPath: path)
            }
        case .drive(let driveId):
            if appState.driveMonitor.mountURL(for: driveId) != nil {
                // Online — sidebar onChange already navigated the local FM.
                FileListView(panelSide: side)
            } else {
                OfflineSourceView(sourceId: driveId, panelSide: side)
            }
        case .offlineFolder(let sourceId, let path):
            OfflineSourceView(sourceId: sourceId, panelSide: side, initialPath: path)
        default:
            FileListView(panelSide: side)
        }
    }
}

/// The panel's frame: a line on top of the active panel, or, in the Bridge
/// layout, a card whose border shows the same.
private struct PanelFrame: ViewModifier {
    let isCard: Bool
    let isActive: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: isCard ? 10 : 0, style: .continuous)
        content
            .clipShape(shape)
            .overlay(alignment: .top) {
                if isActive, !isCard {
                    Rectangle()
                        .fill(palette.accent.ui)
                        .frame(height: 2)
                }
            }
            .overlay {
                if isCard {
                    shape
                        .strokeBorder(isActive ? palette.accent.ui : palette.line.ui, lineWidth: isActive ? 1.5 : 1)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Gives the title bar the layout's colour.
private struct WindowTint: NSViewRepresentable {
    let color: NSColor

    func makeNSView(context: Context) -> TintView { TintView() }

    func updateNSView(_ view: TintView, context: Context) {
        view.color = color
    }

    final class TintView: NSView {
        var color: NSColor? { didSet { if color != oldValue { apply() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            guard let window, let color else { return }
            window.titlebarAppearsTransparent = true
            window.backgroundColor = color
        }
    }
}

/// Small modal prompt for "Go to Folder…" — the user types a path,
/// presses Return, the active panel navigates there. Supports `~` and
/// paths relative to the active panel's current directory.
private struct GoToFolderSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var path: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LText("Go to Folder")
                .font(.headline)
            TextField(L10n.text("/path/to/folder"), text: $path)
                .textFieldStyle(.roundedBorder)
                .frame(width: 360)
                .onSubmit { go() }
            HStack {
                Spacer()
                Button(L10n.text("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.text("Go")) { go() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }

    private func go() {
        appState.goToFolder(path)
        dismiss()
    }
}
