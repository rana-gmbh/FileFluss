import SwiftUI
import FileFlussCore

/// Top of a file panel: where it is, Quick Filter, and list or gallery.
/// The Bridge layout has room for the folder's name above the path.
struct PanelHeader<Icon: View, Path: View>: View {
    let panelSide: PanelSide
    /// Name of the folder on screen.
    let title: String
    /// False at the root of an account or disk, where the path is the title
    /// again.
    var hasParent = true
    /// Nil where there is nothing to filter, as in the offline view.
    var isFilterVisible: Binding<Bool>?
    /// The source's icon at the given size.
    @ViewBuilder let icon: (CGFloat) -> Icon
    @ViewBuilder let path: Path

    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    private var isActive: Bool {
        appState.activePanel == panelSide && !appState.singlePaneMode
    }

    var body: some View {
        HStack(spacing: 6) {
            switch appState.mainWindowLayout {
            case .traditional:
                icon(17)
                path
            case .bridge:
                icon(28)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isActive || appState.singlePaneMode ? palette.ink.ui : palette.muted.ui)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 4)
                    if hasParent { path }
                }
            case .command:
                path
            }
            Spacer(minLength: 0)
            if let isFilterVisible {
                Button {
                    isFilterVisible.wrappedValue.toggle()
                    appState.activePanel = panelSide
                } label: {
                    Label(L10n.text("Quick Filter…"), systemImage: "line.3.horizontal.decrease")
                }
                .buttonStyle(LayoutIconButtonStyle(isOn: isFilterVisible.wrappedValue, size: CGSize(width: 28, height: 26)))
                .help(L10n.text("Quick Filter…"))
                PanelViewModeSwitch(panelSide: panelSide)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(height: appState.mainWindowLayout == .bridge ? 56 : 40)
        .background(isActive ? palette.activeHeader.ui : palette.header.ui)
    }
}

/// The path in a panel header. When it is longer than the header, its end is
/// what shows: the folder on screen, not the root of the disk.
struct BreadcrumbScroller<ID: Hashable, Content: View>: View {
    /// Identifies the last component in `content`.
    let current: ID?
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) { content }
                    // Again whenever the components change their width, such
                    // as when they first get one.
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { _ in showCurrent(proxy) }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { _ in showCurrent(proxy) }
            .onChange(of: current) { _, _ in showCurrent(proxy) }
        }
        // As tall as its text: a horizontal scroll view otherwise takes all
        // the height the header has.
        .fixedSize(horizontal: false, vertical: true)
    }

    private func showCurrent(_ proxy: ScrollViewProxy) {
        // Unwrapped: an optional never equals a component's own id.
        guard let last = current else { return }
        // Once the new components are laid out.
        Task { @MainActor in proxy.scrollTo(last, anchor: .trailing) }
    }
}

/// Bottom of a file panel: counts, selection, and how full the account or
/// drive is.
struct PanelFooter: View {
    let listing: String
    let selection: String?
    /// Used and total, when the source tells.
    let usage: Double?
    let usageText: String?
    let usageHelp: String
    /// The account's name, which Command puts before its usage.
    var usageName: String?
    @Environment(\.palette) private var palette
    @Environment(AppState.self) private var appState

    private var isCommand: Bool { appState.mainWindowLayout == .command }

    var body: some View {
        HStack(spacing: 4) {
            Text(listing)
                .foregroundStyle(palette.muted.ui)
                .layoutPriority(1)
            if let selection {
                Text(verbatim: "·").foregroundStyle(palette.muted.ui)
                Text(selection)
                    .foregroundStyle(palette.ink.ui)
                    .layoutPriority(2)
            }
            Spacer(minLength: 10)
            if let usageText {
                let meter = MeterBar(fraction: usage ?? 0, color: (usage ?? 0) > 0.95 ? palette.warning.ui : nil)
                    .frame(width: isCommand ? 72 : 34)
                // In a narrow panel the counts matter more: the meter stays,
                // its text is in the tooltip.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        if usage != nil { meter }
                        Text(isCommand && usageName != nil ? "\(usageName ?? ""): \(usageText)" : usageText)
                            .foregroundStyle(palette.muted.ui)
                    }
                    if usage != nil { meter }
                }
                .help(usageHelp)
            }
        }
        .font(.system(size: 11.5))
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(palette.header.ui)
    }
}

/// Hairline in the layout's colour.
struct LayoutDivider: View {
    var axis: Axis = .horizontal
    @Environment(\.palette) private var palette

    var body: some View {
        Rectangle()
            .fill(palette.line.ui)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
            .accessibilityHidden(true)
    }
}
