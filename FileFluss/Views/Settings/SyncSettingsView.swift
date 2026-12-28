import SwiftUI
import FileFlussCore

/// Settings → Sync: the names every sync and Compare Folders leave out.
struct SyncSettingsView: View {
    @State private var store = SyncExclusionStore.shared
    @State private var newPattern = ""
    @FocusState private var fieldFocused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        SettingsPage(title: L10n.text("Sync")) {
            SettingsGroup(title: L10n.text("Excluded from Sync"), captions: [
                L10n.text("Files and folders with these names are left out of every sync and of Compare Folders, on both sides: they are neither copied nor deleted. * stands for any characters and ? for a single one. Capitalization doesn't matter."),
                L10n.text("To exclude a file or folder by its name, right-click it and choose Exclude from Sync."),
            ]) {
                Button(L10n.text("Restore Defaults")) { store.restoreDefaults() }
                    .buttonStyle(LayoutButtonStyle())
                    .disabled(store.patterns == SyncExclusions(patterns: SyncExclusions.defaultPatterns).patterns)
            } content: {
                HStack(spacing: 10) {
                    TextField(L10n.text("Name or pattern, e.g. *.tmp"), text: $newPattern)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(addPattern)
                    Button(L10n.text("Add"), action: addPattern)
                        .buttonStyle(LayoutButtonStyle())
                        .disabled(!canAdd)
                }
                .settingsRow()
                if store.patterns.isEmpty {
                    LText("No names are excluded.")
                        .foregroundStyle(palette.muted.ui)
                        .settingsRow(minHeight: 38)
                }
                ForEach(store.patterns, id: \.self) { pattern in
                    HStack {
                        Text(verbatim: pattern)
                            .font(.system(size: 12.5, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            store.remove(pattern)
                        } label: {
                            Label(L10n.text("Remove"), systemImage: "xmark")
                        }
                        .buttonStyle(LayoutIconButtonStyle(size: CGSize(width: 24, height: 22)))
                        .help(L10n.text("Remove"))
                    }
                    .settingsRow(minHeight: 38)
                }
            }
        }
    }

    private var canAdd: Bool {
        let pattern = newPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, !pattern.contains("/") else { return false }
        return !SyncExclusions(patterns: store.patterns + [pattern]).patterns.elementsEqual(store.patterns)
    }

    private func addPattern() {
        guard canAdd else { return }
        store.add(newPattern)
        newPattern = ""
        fieldFocused = true
    }
}
