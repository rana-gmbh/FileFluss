import SwiftUI
import FileFlussCore
import AppKit

/// Settings → Keyboard Map: every bindable command, grouped by section.
/// Users can pick a preset (Finder / Commander), record a custom shortcut
/// per command, clear a binding, or reset everything back to the preset
/// defaults.
struct KeyboardMapSettingsView: View {
    @State private var manager = KeyboardShortcutManager.shared
    @State private var recordingCommand: KeyboardCommand?
    @State private var resetConfirm = false
    /// A recorded shortcut that's already taken, waiting for a decision.
    @State private var pendingClash: ShortcutClash?

    private struct ShortcutClash {
        let binding: ShortcutBinding
        let command: KeyboardCommand
        let others: [KeyboardCommand]
    }

    /// Whether the page is wide enough for two columns of groups.
    @State private var hasTwoColumns = true
    @Environment(\.palette) private var palette

    private let fieldWidth: CGFloat = 136

    var body: some View {
        SettingsPage(title: L10n.text("Keyboard Map")) {
            EmptyView()
        } content: {
            presetPicker
            commandList
                .onGeometryChange(for: Bool.self) { $0.size.width >= 600 } action: { hasTwoColumns = $0 }
        } footer: {
            footer
        }
        .alert(
            L10n.text("Shortcut already in use"),
            isPresented: Binding(get: { pendingClash != nil }, set: { if !$0 { pendingClash = nil } }),
            presenting: pendingClash
        ) { clash in
            Button(L10n.text("Replace")) {
                for other in clash.others {
                    manager.setBinding(.init(key: "", modifiers: []), for: other)
                }
                manager.setBinding(clash.binding, for: clash.command)
                pendingClash = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) { pendingClash = nil }
        } message: { clash in
            Text(L10n.format("This shortcut is assigned to “%@”. Replacing it leaves that command without one.",
                             clash.others.map { L10n.text($0.displayName) }.joined(separator: ", ")))
        }
    }

    // MARK: - Sections

    private var presetPicker: some View {
        HStack(spacing: 14) {
            SegmentedSwitch(
                options: KeyboardShortcutManager.Preset.allCases.map {
                    .init(value: $0, title: L10n.text($0.displayName))
                },
                selection: Bindable(manager).preset
            )
            Spacer(minLength: 0)
            LText("Pick a preset, then customise individual commands below.")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
        }
    }

    private typealias SectionCommands = (section: KeyboardCommand.Section, commands: [KeyboardCommand])

    private var sections: [SectionCommands] {
        KeyboardCommand.Section.allCases.compactMap { section in
            let commands = KeyboardCommand.allCases.filter { $0.section == section }
            return commands.isEmpty ? nil : (section, commands)
        }
    }

    /// The sections in one column or two of about the same length: each goes
    /// into the shorter one.
    private var columns: [[SectionCommands]] {
        guard hasTwoColumns else { return [sections] }
        var columns: [[SectionCommands]] = [[], []]
        var rows = [0, 0]
        for entry in sections {
            let target = rows[0] <= rows[1] ? 0 : 1
            columns[target].append(entry)
            // A title and the gap above it take up about two rows.
            rows[target] += entry.commands.count + 2
        }
        return columns
    }

    private var commandList: some View {
        HStack(alignment: .top, spacing: 18) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                VStack(spacing: 24) {
                    ForEach(column, id: \.section) { entry in
                        SettingsGroup(title: L10n.text(entry.section.rawValue)) {
                            ForEach(entry.commands, content: commandRow)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func commandRow(_ command: KeyboardCommand) -> some View {
        HStack(spacing: 10) {
            Text(L10n.text(command.displayName))
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
            shortcutField(for: command)
                .frame(width: fieldWidth)
        }
        .padding(.vertical, -4)
        .settingsRow(minHeight: 35)
    }

    @ViewBuilder
    private func shortcutField(for command: KeyboardCommand) -> some View {
        let isRecording = recordingCommand == command
        let binding = manager.binding(for: command)
        let isCustomised = manager.isCustomised(command)

        if isRecording {
            recordingField()
                .background(
                    ShortcutRecorder { result in
                        if let result {
                            let others = manager.conflicts(with: result, ignoring: command)
                            if others.isEmpty {
                                manager.setBinding(result, for: command)
                            } else {
                                pendingClash = ShortcutClash(binding: result, command: command, others: others)
                            }
                        }
                        recordingCommand = nil
                    }
                )
        } else if let binding {
            assignedField(
                binding: binding,
                showReset: isCustomised,
                onRecord: { recordingCommand = command },
                onReset: { manager.resetToPresetDefault(command) },
                onClear: { manager.setBinding(.init(key: "", modifiers: []), for: command) }
            )
        } else {
            Button {
                recordingCommand = command
            } label: {
                LText("Record Shortcut")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.muted.ui)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .overlay {
                        fieldShape.strokeBorder(palette.muted.ui.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 2.5]))
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: 6, style: .continuous) }

    private func recordingField() -> some View {
        LText("Press a key combo…")
            .font(.system(size: 12))
            .foregroundStyle(palette.accent.ui)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .background(palette.activeHeader.ui, in: fieldShape)
            .overlay { fieldShape.strokeBorder(palette.accent.ui, lineWidth: 1.5) }
    }

    private func assignedField(
        binding: ShortcutBinding,
        showReset: Bool,
        onRecord: @escaping () -> Void,
        onReset: @escaping () -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 6) {
            Button(action: onRecord) {
                Text(binding.displayString)
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.text("Click to record a new shortcut"))

            if showReset {
                Button(action: onReset) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.muted.ui)
                }
                .buttonStyle(.plain)
                .help(L10n.text("Reset to preset default"))
            }
            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.muted.ui)
            }
            .buttonStyle(.plain)
            .help(L10n.text("Clear shortcut"))
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(palette.control.ui, in: fieldShape)
        // One the user set stands out from the preset's own.
        .overlay { fieldShape.strokeBorder(showReset ? palette.accent.ui : palette.line.ui) }
    }

    private var footer: some View {
        HStack {
            LText("Click a shortcut to record. Esc cancels.")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
            Spacer()
            Button(L10n.text("Reset All to Preset Defaults")) {
                resetConfirm = true
            }
            .buttonStyle(LayoutButtonStyle(destructive: true))
            .disabled(manager.customBindings.isEmpty)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 11)
        .overlay(alignment: .top) { LayoutDivider() }
        .confirmationDialog(
            L10n.text("Reset every customised shortcut?"),
            isPresented: $resetConfirm,
            titleVisibility: .visible
        ) {
            Button(L10n.text("Reset"), role: .destructive) {
                manager.resetAllToPresetDefaults()
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.format("All shortcuts will revert to the %@ preset.", manager.preset.displayName))
        }
    }
}

/// Invisible NSView wrapper that captures the next key-down and reports
/// it back as a `ShortcutBinding`. Pressing Escape (or clicking elsewhere)
/// aborts with `nil`.
private struct ShortcutRecorder: NSViewRepresentable {
    let onCapture: (ShortcutBinding?) -> Void

    func makeNSView(context: Context) -> KeyCatcherView {
        let view = KeyCatcherView()
        view.onCapture = onCapture
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ nsView: KeyCatcherView, context: Context) {
        nsView.onCapture = onCapture
        DispatchQueue.main.async { nsView.window?.makeFirstResponder(nsView) }
    }

    final class KeyCatcherView: NSView {
        var onCapture: ((ShortcutBinding?) -> Void)?

        override var acceptsFirstResponder: Bool { true }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { // Escape
                onCapture?(nil)
                return
            }
            guard let binding = ShortcutBinding.from(event) else { return }
            onCapture?(binding)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if let binding = ShortcutBinding.from(event) {
                onCapture?(binding)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }
}
