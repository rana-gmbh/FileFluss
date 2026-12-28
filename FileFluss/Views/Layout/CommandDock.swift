import SwiftUI
import FileFlussCore

/// Transfers and folder sizes below the panels of the Command layout. Always
/// there, so nothing jumps when a transfer starts.
struct CommandDock: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    /// Rows beyond this scroll.
    private static let visibleRows = 4
    private static let rowHeight: CGFloat = 22

    var body: some View {
        let transfers = appState.allTransfers
        let sizes = PanelFolderSize.all(in: appState)
        let rows = min(Self.visibleRows, max(transfers.count, sizes.count, 1))

        VStack(spacing: 0) {
            LayoutDivider()
            HStack(spacing: 0) {
                column(rows: rows) {
                    title("Transfers")
                    Spacer(minLength: 8)
                    if appState.hasFinishedTransfers {
                        Button(L10n.text("Clear Finished")) { appState.clearFinishedTransfers() }
                            .buttonStyle(LayoutTextButtonStyle())
                            .help(L10n.text("Remove transfers that have finished. Running transfers are left alone."))
                    }
                } content: {
                    if transfers.isEmpty {
                        note("Nothing is being transferred.")
                    } else {
                        ForEach(transfers) { entry in
                            DockTransferRow(entry: entry).frame(height: Self.rowHeight)
                        }
                    }
                }
                LayoutDivider(axis: .vertical)
                column(rows: rows) {
                    title("Folder Sizes")
                    Spacer(minLength: 8)
                } content: {
                    if sizes.isEmpty {
                        note("No folder sizes")
                    } else {
                        ForEach(sizes) { size in
                            FolderSizeRow(entry: size.entry, panelSide: size.panel).frame(height: Self.rowHeight)
                        }
                    }
                }
                .frame(width: 230)
            }
            .fixedSize(horizontal: false, vertical: true)
            LayoutDivider()
        }
        .background(palette.toolbar.ui)
    }

    private func column<Header: View, Content: View>(
        rows: Int,
        @ViewBuilder header: () -> Header,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) { header() }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: CGFloat(rows) * Self.rowHeight)
        }
        .padding(.horizontal, 12)
        .padding(.top, 7)
        .padding(.bottom, 5)
    }

    private func title(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(palette.muted.ui)
    }

    private func note(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(.system(size: 12))
            .foregroundStyle(palette.muted.ui)
            .frame(height: Self.rowHeight)
    }
}

/// A transfer on one line: what, to which panel, how far, how much.
private struct DockTransferRow: View {
    let entry: PanelTransfer
    @Environment(\.palette) private var palette

    var body: some View {
        let transfer = entry.transfer
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                Text(transfer.statusText)
                    .foregroundStyle(palette.ink.ui)
                    .truncationMode(.middle)
                Text(verbatim: "→ \(entry.panel == .left ? L10n.text("Left panel") : L10n.text("Right panel"))")
                    .foregroundStyle(palette.muted.ui)
                    .layoutPriority(1)
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(transfer.currentFileName.isEmpty ? transfer.statusText : transfer.currentFileName)

            MeterBar(fraction: transfer.fraction, color: transfer.barColor(in: palette))
                .frame(maxWidth: 260)

            Text(transfer.percentText)
                .foregroundStyle(palette.ink.ui)
                .frame(width: 40, alignment: .trailing)
            Text(transfer.liveDetailLine ?? transfer.movedOfExpectedText ?? "")
                .foregroundStyle(palette.muted.ui)
                .lineLimit(1)
                .frame(width: 210, alignment: .leading)
            TransferDetailsButton(transfer: transfer)
            TransferEndButton(transfer: transfer, panelSide: entry.panel)
                .frame(minWidth: 56, alignment: .leading)
        }
        .font(.system(size: 11.5, design: .monospaced))
    }
}
