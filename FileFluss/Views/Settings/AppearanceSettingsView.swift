import SwiftUI
import FileFlussCore

/// Settings → Appearance: which layout the main window has, and what its
/// sidebars show.
struct AppearanceSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @AppStorage("showSidebarAddAccount") private var showSidebarAddAccount = true
    @AppStorage("showSidebarTransfers") private var showSidebarTransfers = true
    @AppStorage("showSidebarFolderSizes") private var showSidebarFolderSizes = true

    var body: some View {
        let hasSidebars = appState.mainWindowLayout.hasSidebars
        SettingsPage(title: L10n.text("Appearance")) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Main window layout"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.ink.ui)
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .top, spacing: 18) {
                    ForEach(MainWindowLayout.allCases) { layout in
                        LayoutChoice(layout: layout, isChosen: appState.mainWindowLayout == layout) {
                            appState.mainWindowLayout = layout
                        }
                    }
                }
                .padding(2)
                SettingsCaption(text: L10n.text("The change applies right away. Open folders and running transfers stay as they are."))
                SettingsCard {
                    SettingsToggle(
                        title: L10n.text("Show layout switcher in the main window"),
                        detail: L10n.text("Three icons beside Back and Forward, in place of the title."),
                        isOn: Bindable(appState).showsLayoutSwitcher
                    )
                }
                .padding(.top, 4)
            }

            SettingsGroup(title: L10n.text("Sidebars"), captions: [
                hasSidebars
                    ? L10n.text("Transfers are always available from the Transfers button in the toolbar.")
                    : L10n.text("The Command layout has no sidebars. It always shows Add Account above the panels, and Transfers and Folder Sizes at the bottom."),
            ]) {
                SettingsToggle(title: L10n.text("Show \"Add Cloud Account\" in sidebars"), isOn: $showSidebarAddAccount)
                SettingsToggle(title: L10n.text("Show transfers in sidebars"), isOn: $showSidebarTransfers)
                SettingsToggle(title: L10n.text("Show calculated folder sizes in sidebars"), isOn: $showSidebarFolderSizes)
            }
            .disabled(!hasSidebars)
        }
    }
}

/// A layout to pick: a small picture of it, its name and what sets it apart.
private struct LayoutChoice: View {
    let layout: MainWindowLayout
    let isChosen: Bool
    let choose: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: 10) {
                LayoutPicture(layout: layout)
                    .overlay {
                        if isChosen {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(palette.accent.ui, lineWidth: 2.5)
                                .padding(-2.5)
                        }
                    }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 14))
                        .foregroundStyle(isChosen ? palette.accent.ui : palette.muted.ui)
                    VStack(alignment: .leading, spacing: 2) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline, spacing: 7) { name }
                            VStack(alignment: .leading, spacing: 1) { name }
                        }
                        .lineLimit(1)
                        Text(L10n.text(layout.summary))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.muted.ui)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text(layout.displayName))
        .accessibilityHint(L10n.text(layout.summary))
        .accessibilityAddTraits(isChosen ? [.isButton, .isSelected] : .isButton)
    }

    @ViewBuilder
    private var name: some View {
        Text(L10n.text(layout.displayName))
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.ink.ui)
        if layout == .traditional {
            Text(L10n.text("Default"))
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
        }
    }
}

/// A sketch of the main window in the layout's own colours. Drawn on a grid
/// of 216 × 134 and scaled to the width there is.
private struct LayoutPicture: View {
    let layout: MainWindowLayout
    @Environment(\.palette) private var surrounding

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Canvas { context, size in
            let scale = size.width / 216
            context.scaleBy(x: scale, y: scale)
            draw(in: context)
        }
        .aspectRatio(216 / 134, contentMode: .fit)
        .clipShape(shape)
        .overlay { shape.strokeBorder(surrounding.line.ui) }
        .accessibilityHidden(true)
    }

    private var palette: LayoutPalette { .palette(for: layout) }

    private func draw(in context: GraphicsContext) {
        func fill(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ color: NSColor, radius: CGFloat = 0) {
            context.fill(
                Path(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerRadius: radius),
                with: .color(color.ui)
            )
        }
        /// A name, a line of text, a button: a bar.
        func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ color: NSColor? = nil, height: CGFloat = 3) {
            fill(x, y, width, height, color ?? palette.track, radius: 1.5)
        }
        func files(x: CGFloat, y: CGFloat, width: CGFloat, count: Int, selected: Int?) {
            let lengths: [CGFloat] = [0.55, 0.75, 0.72, 0.55, 0.75, 0.75, 0.55, 0.75, 0.72]
            for row in 0..<count {
                let top = y + CGFloat(row) * 9.6
                let isSelected = row == selected
                if isSelected { fill(x - 3, top - 2.8, width, 8.8, palette.button, radius: 1.5) }
                fill(x, top - 0.3, 4.2, 3.8, isSelected ? palette.onButton : palette.accent, radius: 0.8)
                bar(x + 7.6, top, (width - 14) * lengths[row], isSelected ? palette.onButton : nil, height: 2.6)
            }
        }
        func sidebar(x: CGFloat, chosen: Int?) {
            for (row, y) in [CGFloat(24), 31.5, 39, 46.5, 61.5, 69, 76.5, 91.5, 99, 106.5].enumerated() {
                bar(x, y, row % 3 == 1 ? 14 : 19, row == chosen ? palette.accent : nil, height: 2.4)
            }
        }

        fill(0, 0, 216, 134, palette.window)
        fill(0, 0, 216, 18, palette.toolbar)
        for (index, color) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            fill(6 + CGFloat(index) * 6.4, 7, 4, 4, color, radius: 2)
        }

        switch layout {
        case .traditional:
            bar(104, 6, 17, height: 6); bar(124.5, 6, 17, height: 6); bar(162, 6, 45, height: 6)
            fill(0, 18, 33, 116, palette.sidebar); fill(183, 18, 33, 116, palette.sidebar)
            sidebar(x: 6.5, chosen: 2); sidebar(x: 189, chosen: nil)
            fill(33, 18, 0.7, 116, palette.line); fill(108, 18, 0.7, 116, palette.line)
            fill(182.6, 18, 0.7, 116, palette.line); fill(0, 17.5, 216, 0.7, palette.line)
            bar(39.5, 23, 32, height: 4); bar(115, 23, 26, height: 4)
            files(x: 40.5, y: 37.5, width: 67, count: 9, selected: 2)
            files(x: 115.5, y: 37.5, width: 65, count: 7, selected: nil)
        case .bridge:
            bar(162, 6, 45, height: 6)
            fill(6, 22, 30, 6.4, palette.segment, radius: 1.8); fill(6, 22, 15, 6.4, palette.button, radius: 1.8)
            for (row, y) in [CGFloat(35), 42.5, 50, 57.5, 72.5, 80, 87.5, 102.5, 110].enumerated() {
                bar(6.5, y, row % 3 == 2 ? 19 : 26, height: 2.4)
            }
            for (x, width) in [(CGFloat(41), CGFloat(69)), (137, 73)] {
                fill(x, 21, width, 107, palette.panel, radius: 4)
            }
            bar(47, 25.5, 32, height: 4); bar(143, 25.5, 26, height: 4)
            files(x: 48.5, y: 39.5, width: 60, count: 9, selected: 2)
            files(x: 144, y: 39.5, width: 65, count: 7, selected: nil)
            for row in 0..<5 {
                fill(115, 30 + CGFloat(row) * 18, 17, 13.4, row == 0 ? palette.button : palette.panel, radius: 3)
            }
        case .command:
            bar(162, 6, 45, height: 6)
            fill(0, 18, 216, 15.5, palette.toolbar); fill(0, 33.5, 216, 81, palette.panel)
            for (start, chosen) in [(CGFloat(6.5), 1), (114, 2)] {
                for tile in 0..<6 {
                    fill(start + CGFloat(tile) * 14, 20.5, 10.6, 10.6, tile == chosen ? palette.button : palette.track, radius: 2.6)
                }
            }
            fill(107.4, 18, 0.7, 96.5, palette.line)
            files(x: 9, y: 42, width: 97, count: 7, selected: 2)
            files(x: 116.5, y: 42, width: 97, count: 6, selected: nil)
            for button in 0..<6 {
                fill(7 + CGFloat(button) * 34.2, 119.5, 29, 8.6, button == 1 ? palette.button : palette.panel, radius: 1.8)
            }
        }
    }
}
