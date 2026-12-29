import SwiftUI
import FileFlussCore

/// Switches the main window between its layouts. Stands in the toolbar where
/// the window's title would be, unless turned off in Settings → Appearance.
struct LayoutSwitcher: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        SegmentedSwitch(
            options: MainWindowLayout.allCases.map { layout in
                .init(
                    value: layout,
                    title: L10n.text(layout.displayName),
                    icon: layout.icon,
                    detail: L10n.text(layout.summary)
                )
            },
            selection: Bindable(appState).mainWindowLayout
        )
        .accessibilityLabel(L10n.text("Main window layout"))
    }
}

private extension MainWindowLayout {
    /// The window in outline, with the parts filled in that set this layout
    /// apart: its sidebars, the buttons between the panels, the bar below.
    /// The Windows app draws the same figures (`LayoutIcon`).
    var icon: Image {
        Image(size: CGSize(width: 18, height: 14)) { context in
            func fill(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
                context.fill(Path(CGRect(x: x, y: y, width: width, height: height)), with: .foreground)
            }
            let window = Path(roundedRect: CGRect(x: 0, y: 0, width: 18, height: 14), cornerRadius: 3)
            context.clip(to: window)
            context.stroke(
                Path(roundedRect: CGRect(x: 0.6, y: 0.6, width: 16.8, height: 12.8), cornerRadius: 2.4),
                with: .foreground,
                lineWidth: 1.2
            )
            switch self {
            case .traditional:
                fill(0, 0, 4, 14)
                fill(14, 0, 4, 14)
                fill(8.4, 0, 1.2, 14)
            case .bridge:
                fill(0, 0, 4, 14)
                for y in [3, 6, 9] as [CGFloat] { fill(9.7, y, 2, 2) }
            case .command:
                fill(8.4, 0, 1.2, 10)
                fill(0, 10, 18, 4)
            }
        }
        .renderingMode(.template)
    }
}
