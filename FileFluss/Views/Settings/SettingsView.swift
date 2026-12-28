import SwiftUI
import FileFlussCore

/// The pages of the Settings window. Other parts of the app (e.g. a toolbar
/// button) open one directly via `AppState.requestedSettingsTab`.
enum SettingsTab: Hashable, CaseIterable, Identifiable {
    case general, appearance, cloud, sync, storage, index, keyboard

    var id: Self { self }

    /// English key of the page's name.
    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .cloud: return "Cloud Accounts"
        case .sync: return "Sync"
        case .storage: return "Storage"
        case .index: return "Index Status"
        case .keyboard: return "Keyboard Map"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "macwindow"
        case .cloud: return "cloud"
        case .sync: return "arrow.triangle.2.circlepath"
        case .storage: return "internaldrive"
        case .index: return "magnifyingglass"
        case .keyboard: return "keyboard"
        }
    }
}

/// The Settings window: a list of pages, and the chosen page beside it.
struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var selectedTab: SettingsTab = .general

    private let palette = LayoutPalette.traditional

    var body: some View {
        HStack(spacing: 0) {
            pageList
            LayoutDivider(axis: .vertical)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The window has no title bar of its own; its buttons sit on top of
        // the page list.
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.palette, palette)
        .tint(palette.accent.ui)
        // The hosting `Window` scene (see FileFlussApp) handles min size,
        // default size, and resizability. No NSWindow workaround needed.
        .onAppear { consumeRequestedTab() }
        .onChange(of: appState.requestedSettingsTab) { _, _ in consumeRequestedTab() }
    }

    private var pageList: some View {
        VStack(spacing: 2) {
            ForEach(SettingsTab.allCases) { tab in
                PageListButton(title: L10n.text(tab.title), systemImage: tab.systemImage, isSelected: tab == selectedTab) {
                    selectedTab = tab
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        // Clear of the window's buttons.
        .padding(.top, 56)
        .frame(width: 212)
        .frame(maxHeight: .infinity)
        .background(palette.sidebar.ui)
    }

    @ViewBuilder
    private var page: some View {
        switch selectedTab {
        case .general: GeneralSettingsView()
        case .appearance: AppearanceSettingsView()
        case .cloud: CloudSettingsView()
        case .sync: SyncSettingsView()
        case .storage: StorageSettingsView()
        case .index: IndexStatusSettingsView()
        case .keyboard: KeyboardMapSettingsView()
        }
    }

    /// Switches to a page requested via `AppState.requestedSettingsTab` (set
    /// by a deep-link such as the toolbar's cloud button) and clears the
    /// request.
    private func consumeRequestedTab() {
        guard let tab = appState.requestedSettingsTab else { return }
        selectedTab = tab
        appState.requestedSettingsTab = nil
    }
}
