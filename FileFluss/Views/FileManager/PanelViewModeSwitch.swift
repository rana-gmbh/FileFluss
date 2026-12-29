import SwiftUI
import FileFlussCore

/// List / gallery switch at the trailing end of a panel's path bar. It
/// belongs to its panel rather than to the toolbar so it is obvious which
/// side it changes, and each side can show what suits its folder.
struct PanelViewModeSwitch: View {
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState

    var body: some View {
        SegmentedSwitch(
            options: [
                .init(value: FileViewMode.list, title: L10n.text("List"), icon: Image(systemName: "list.bullet")),
                .init(value: FileViewMode.gallery, title: L10n.text("Gallery"), icon: Image(systemName: "square.grid.2x2")),
            ],
            selection: Binding(
                get: { appState.viewMode(for: panelSide) },
                set: { appState.setViewMode($0, for: panelSide) }
            )
        )
        .accessibilityLabel(L10n.text("View"))
    }
}
