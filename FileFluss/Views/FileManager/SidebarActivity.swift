import SwiftUI
import FileFlussCore

/// Transfers and calculated folder sizes at the foot of a sidebar. They stay
/// in view however long the list of sources above them is.
struct SidebarActivity: View {
    let panels: [PanelSide]
    let collapsed: Bool
    /// The Bridge layout frames them as a card.
    let isCard: Bool
    let popoverEdge: Edge
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    /// Both default to on, so nobody's sidebar changes under them. Turning
    /// transfers off costs nothing now that the toolbar shows them.
    @AppStorage("showSidebarTransfers") private var showSidebarTransfers = true
    @AppStorage("showSidebarFolderSizes") private var showSidebarFolderSizes = true
    /// When the sidebar is in icon-only mode, transfers and folder sizes
    /// collapse to one icon each. These flags drive their popovers.
    @State private var showTransfersPopover = false
    @State private var showFolderSizesPopover = false

    private var transfers: [PanelTransfer] {
        guard showSidebarTransfers else { return [] }
        return appState.allTransfers.filter { panels.contains($0.panel) }
    }

    private var sizes: [PanelFolderSize] {
        guard showSidebarFolderSizes else { return [] }
        return PanelFolderSize.all(in: appState, panels: panels)
    }

    var body: some View {
        let transfers = transfers
        let sizes = sizes
        if !transfers.isEmpty || !sizes.isEmpty {
            if collapsed {
                VStack(spacing: 10) {
                    if !transfers.isEmpty { collapsedTransfers(transfers) }
                    if !sizes.isEmpty { collapsedSizes(sizes) }
                }
                .padding(.vertical, 10)
            } else {
                // As tall as its content, until it would crowd out the
                // sources; then it scrolls.
                ViewThatFits(in: .vertical) {
                    content(transfers: transfers, sizes: sizes)
                    ScrollView { content(transfers: transfers, sizes: sizes) }
                }
                .frame(maxHeight: 230)
                .fixedSize(horizontal: false, vertical: true)
                .modifier(ActivityFrame(isCard: isCard))
            }
        }
    }

    private func content(transfers: [PanelTransfer], sizes: [PanelFolderSize]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !transfers.isEmpty {
                if !isCard { title("Transfers") }
                ForEach(transfers) { entry in
                    TransferRow(transfer: entry.transfer, panelSide: entry.panel)
                }
            }
            if !sizes.isEmpty {
                if isCard, !transfers.isEmpty { LayoutDivider() }
                if !isCard { title("Folder Sizes") }
                ForEach(sizes) { FolderSizeRow(entry: $0.entry, panelSide: $0.panel) }
            }
        }
        .padding(.horizontal, isCard ? 12 : 16)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func title(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(palette.muted.ui)
    }

    // MARK: - Icon-only sidebar

    private func collapsedTransfers(_ transfers: [PanelTransfer]) -> some View {
        collapsedButton(
            systemImage: "arrow.up.arrow.down.circle",
            count: transfers.count,
            help: transfers.count == 1
                ? L10n.text("1 transfer — click for details")
                : L10n.format("%d transfers — click for details", transfers.count),
            isPresented: $showTransfersPopover
        ) {
            popoverContent("Transfers", width: 340) {
                ForEach(transfers) { TransferRow(transfer: $0.transfer, panelSide: $0.panel) }
            }
        }
    }

    private func collapsedSizes(_ sizes: [PanelFolderSize]) -> some View {
        collapsedButton(
            systemImage: "folder.badge.questionmark",
            count: sizes.count,
            help: sizes.count == 1
                ? L10n.text("1 folder size — click for details")
                : L10n.format("%d folder sizes — click for details", sizes.count),
            isPresented: $showFolderSizesPopover
        ) {
            popoverContent("Folder Sizes", width: 300) {
                ForEach(sizes) { FolderSizeRow(entry: $0.entry, panelSide: $0.panel) }
            }
        }
    }

    private func popoverContent<Rows: View>(_ key: String, width: CGFloat, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text(key)).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { rows() }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(12)
        .frame(width: width)
        .frame(maxHeight: 400)
    }

    /// An icon with a small count, a tooltip summarising the contents, and
    /// the full list on a click.
    private func collapsedButton<Content: View>(
        systemImage: String,
        count: Int,
        help: String,
        isPresented: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        Button {
            isPresented.wrappedValue.toggle()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 16))
                .foregroundStyle(palette.accent.ui)
                .overlay(alignment: .topTrailing) {
                    if count > 1 {
                        Text(verbatim: "\(count)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.onButton.ui)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.button.ui))
                            .fixedSize()
                            .offset(x: 9, y: -6)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .popover(isPresented: isPresented, arrowEdge: popoverEdge) { content().popoverBackground(palette) }
    }
}

/// A folder size together with the panel it was calculated in.
struct PanelFolderSize: Identifiable {
    let entry: FolderSizeEntry
    let panel: PanelSide
    var id: UUID { entry.id }

    @MainActor
    static func all(in appState: AppState, panels: [PanelSide] = [.left, .right]) -> [PanelFolderSize] {
        panels.flatMap { panel in
            appState.folderSizes(for: panel).map { PanelFolderSize(entry: $0, panel: panel) }
        }
    }
}

/// Line above, or a card around, a sidebar's activity.
private struct ActivityFrame: ViewModifier {
    let isCard: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        if isCard {
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            content
                .background(palette.panel.ui, in: shape)
                .overlay { shape.strokeBorder(palette.line.ui) }
                .padding(10)
        } else {
            content.overlay(alignment: .top) { LayoutDivider() }
        }
    }
}

/// One calculated folder: name, size, and a way to take it off the list.
struct FolderSizeRow: View {
    let entry: FolderSizeEntry
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "folder")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
            Text(entry.name)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.ink.ui)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if entry.isCalculating {
                CalculatingLabel()
            } else {
                Text(entry.formattedSize)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(palette.muted.ui)
                    .fixedSize()
            }
            Button {
                appState.removeFolderSize(id: entry.id, panel: panelSide)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.muted.ui)
                    .frame(width: 12, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0.45)
            .help(L10n.text("Remove from List"))
        }
        .onHover { isHovered = $0 }
        .help(entry.name)
    }
}

private struct CalculatingLabel: View {
    @State private var opacity: Double = 1.0
    @Environment(\.palette) private var palette

    var body: some View {
        LText("Calculating…")
            .font(.system(size: 11.5))
            .foregroundStyle(palette.muted.ui)
            .opacity(opacity)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    opacity = 0.3
                }
            }
    }
}
