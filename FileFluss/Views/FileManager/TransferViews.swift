import SwiftUI
import FileFlussCore

/// The views that render a transfer's progress. Shared, not duplicated: the
/// same row appears in a panel sidebar's Transfers section, in that
/// section's popover when the sidebar is icon-only, and in the toolbar's
/// transfers popover, which shows both panels' transfers at once.

/// One transfer: what it does, how far it is, and what can be done about it.
struct TransferRow: View {
    let transfer: TransferProgress
    let panelSide: PanelSide
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(transfer.statusText)
                    .foregroundStyle(palette.ink.ui)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(statusHelp)
                Spacer(minLength: 4)
                Text(transfer.percentText)
                    .monospacedDigit()
                    .foregroundStyle(palette.ink.ui)
                    .fixedSize()
            }
            .font(.system(size: 12))

            MeterBar(fraction: transfer.fraction, color: transfer.barColor(in: palette))

            // The file in flight, then speed · moved of total · time left.
            // Each part appears only when it is known, so a path that
            // reports no bytes — a local copy — simply shows nothing rather
            // than zeroes.
            if !transfer.currentFileName.isEmpty, !transfer.isComplete {
                detail(transfer.currentFileName, truncation: .middle)
            }
            if let line = transfer.liveDetailLine {
                detail(line, truncation: .tail)
            }

            HStack {
                TransferDetailsButton(transfer: transfer)
                Spacer(minLength: 8)
                TransferEndButton(transfer: transfer, panelSide: panelSide)
            }
        }
    }

    private var statusHelp: String {
        if transfer.isComplete, let names = transfer.completionDetailNames { return names }
        return transfer.statusText
    }

    private func detail(_ text: String, truncation: Text.TruncationMode) -> some View {
        Text(text)
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(palette.muted.ui)
            .lineLimit(1)
            .truncationMode(truncation)
            .help(text)
    }
}

/// Details is available while the transfer runs, not only afterwards: what
/// is happening right now — which file, how fast — is exactly what it is
/// wanted for (issue #50).
struct TransferDetailsButton: View {
    let transfer: TransferProgress
    @State private var showDetails = false

    var body: some View {
        Button(L10n.text("Details")) { showDetails = true }
            .buttonStyle(LayoutTextButtonStyle())
            .help(L10n.text("Show the current file, speed and per-file progress"))
            .popover(isPresented: $showDetails) {
                TransferDetailsView(transfer: transfer)
            }
    }
}

/// Cancels a running transfer, after a question, or takes a finished one off
/// the list.
struct TransferEndButton: View {
    let transfer: TransferProgress
    let panelSide: PanelSide
    @Environment(AppState.self) private var appState
    @State private var showCancelConfirmation = false

    var body: some View {
        Group {
            if transfer.isComplete {
                Button(L10n.text("Remove")) {
                    appState.removeTransfer(id: transfer.id, panel: panelSide)
                }
                .help(L10n.text("Remove from List"))
            } else if !transfer.isCancelled {
                Button(L10n.text("Cancel")) { showCancelConfirmation = true }
                    .help(L10n.text("Cancel this transfer"))
            }
        }
        .buttonStyle(LayoutTextButtonStyle())
        .confirmationDialog(
            L10n.text("Cancel this transfer?"),
            isPresented: $showCancelConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.text("Cancel Transfer"), role: .destructive) {
                transfer.cancel()
            }
            Button(L10n.text("Keep Running"), role: .cancel) {}
        } message: {
            LText("Files already transferred will remain. Any partial file currently in flight will be discarded.")
        }
    }
}

extension TransferProgress {
    /// The bar tells at a glance how a finished transfer went: orange when
    /// only part of it got through, red when nothing did.
    @MainActor
    func barColor(in palette: LayoutPalette) -> Color {
        guard isComplete else { return palette.progress.ui }
        guard hasErrors else { return palette.good.ui }
        return hasPartialSuccess ? .orange : .red
    }
}

/// The bar itself, without knowing what it is measuring — the overall
/// transfer in a row, a single file in the details popover.
struct ProgressCapsule: View {
    let fraction: Double
    let gradient: LinearGradient
    let label: String?

    var body: some View {
        GeometryReader { geo in
            let fraction = max(0, min(1, fraction))
            let filledWidth = geo.size.width * fraction

            ZStack(alignment: .leading) {
                // Track
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.05), lineWidth: 0.5)
                    )

                // Fill
                Capsule()
                    .fill(gradient)
                    .frame(width: filledWidth)
                    .animation(.easeOut(duration: 0.15), value: fraction)

                // Percentage label, centered in the bar
                if let label {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(fraction > 0.55 ? Color.white : Color.primary.opacity(0.75))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .shadow(color: fraction > 0.55 ? .black.opacity(0.15) : .clear, radius: 0.5, y: 0.5)
                }
            }
        }
    }
}

struct TransferDetailsView: View {
    let transfer: TransferProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LText("Transfer Details")
                .font(.headline)

            if let errorMessage = transfer.errorMessage {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.callout)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }

            if transfer.failureCount > 0 || transfer.successCount > 0 || transfer.partialCount > 0 {
                HStack(spacing: 10) {
                    if transfer.successCount > 0 {
                        Label(L10n.format("%d succeeded", transfer.successCount), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    if transfer.partialCount > 0 {
                        Label(L10n.format("%d incomplete", transfer.partialCount), systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                    }
                    if transfer.failureCount > 0 {
                        Label(L10n.format("%d failed", transfer.failureCount), systemImage: "xmark.octagon.fill")
                            .foregroundStyle(.red)
                    }
                    if transfer.skippedCount > 0 {
                        Label(L10n.format("%d skipped", transfer.skippedCount), systemImage: "minus.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }

            // Files that went up under another name, and the like.
            ForEach(transfer.notes.indices, id: \.self) { index in
                Label(transfer.notes[index], systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !transfer.isComplete {
                liveSection
            }

            Divider()

            LabeledContent("Operation") {
                Text(L10n.text(transfer.operation))
            }
            if transfer.isComplete {
                LabeledContent("Finished") {
                    Text(transfer.formattedEndTime)
                }
            } else {
                LabeledContent("Elapsed") {
                    Text(TransferProgress.durationText(transfer.duration))
                }
            }
            if transfer.totalBytes > 0 {
                LabeledContent("Total Size") {
                    Text(ByteCountFormatter.string(fromByteCount: transfer.totalBytes, countStyle: .file))
                }
                if transfer.isCloudToCloud {
                    LabeledContent("Download Speed") {
                        Text(transfer.downloadSpeed)
                    }
                    LabeledContent("Upload Speed") {
                        Text(transfer.uploadSpeed)
                    }
                } else if transfer.isCloudDownload {
                    LabeledContent("Download Speed") {
                        Text(transfer.averageSpeed)
                    }
                } else if transfer.isCloudUpload {
                    LabeledContent("Upload Speed") {
                        Text(transfer.averageSpeed)
                    }
                } else {
                    LabeledContent("Avg. Speed") {
                        Text(transfer.averageSpeed)
                    }
                }
            }

            Divider()

            itemsList
        }
        .padding()
        .frame(width: 340)
    }

    /// What is happening right now: the file in flight, how far into it we
    /// are, how fast, and how long is left. Only the parts that are actually
    /// measured appear — a local copy reports no bytes, and inventing a
    /// speed for it would be worse than saying nothing.
    @ViewBuilder
    private var liveSection: some View {
        Divider()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                LText("Current file")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if transfer.isCloudToCloud {
                    Text((transfer.currentFilePhase ?? transfer.currentPhase) == .downloading
                         ? L10n.text("Downloading")
                         : L10n.text("Uploading"))
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
            }

            if transfer.currentFileName.isEmpty {
                LText("Preparing…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text(transfer.currentFileName)
                    .font(.callout)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            if let fileFraction = transfer.currentFileFraction {
                ProgressCapsule(
                    fraction: fileFraction,
                    gradient: LinearGradient(
                        colors: [Color.blue.opacity(0.85), Color.cyan],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    label: nil
                )
                .frame(height: 8)

                Text(L10n.format("%@ of %@", ByteCountFormatter.string(fromByteCount: min(transfer.currentFileBytes, transfer.currentFileSize), countStyle: .file), ByteCountFormatter.string(fromByteCount: transfer.currentFileSize, countStyle: .file)))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }

        if transfer.liveSpeedText != nil || transfer.movedOfExpectedText != nil || transfer.etaText != nil {
            Divider()

            if let speed = transfer.liveSpeedText {
                LabeledContent("Speed") { Text(speed).monospacedDigit() }
            }
            if let moved = transfer.movedOfExpectedText {
                LabeledContent("Transferred") { Text(moved).monospacedDigit() }
            }
            if let seconds = transfer.secondsRemaining {
                LabeledContent("Time Left") {
                    Text(TransferProgress.durationText(seconds)).monospacedDigit()
                }
            }
        }
    }

    @ViewBuilder
    private var itemsList: some View {
        if !transfer.itemResults.isEmpty {
            Text(transfer.isComplete
                 ? L10n.format("Items (%d)", transfer.itemResults.count)
                 : L10n.format("Finished so far (%d)", transfer.itemResults.count))
                .font(.subheadline)
                .foregroundStyle(.secondary)

            // Lazy: a big sync records one result per operation, and only
            // the rows in view should be built while the popover is open.
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(transfer.itemResults) { result in
                        TransferItemRow(result: result)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
        } else if !transfer.transferredFileNames.isEmpty {
            // Fallback for transfers that didn't record per-item results
            // (e.g. older code paths still in flight).
            Text(L10n.format("Items (%d)", transfer.transferredFileNames.count))
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ScrollView {
                // By position: two files of the same name in different
                // folders would otherwise share an id.
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(transfer.transferredFileNames.indices, id: \.self) { index in
                        Text(transfer.transferredFileNames[index])
                            .font(.caption)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
        }
    }
}

struct TransferItemRow: View {
    let result: TransferItemResult

    private var icon: (name: String, color: Color) {
        switch result.status {
        case .succeeded: return ("checkmark.circle.fill", .green)
        case .partial: return ("exclamationmark.circle.fill", .orange)
        case .failed: return ("xmark.octagon.fill", .red)
        case .skipped: return ("minus.circle.fill", .secondary)
        case .cancelled: return ("slash.circle.fill", .secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Image(systemName: icon.name)
                    .foregroundStyle(icon.color)
                    .font(.caption)
                Text(result.name)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(result.name)
            }
            if let error = result.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(result.status == .partial ? .orange : .red)
                    // The count, the file's name and the reason, a line each.
                    .lineLimit(4)
                    .padding(.leading, 18)
                    .textSelection(.enabled)
            }
        }
    }
}
