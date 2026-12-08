import SwiftUI
import FileFlussCore

/// Settings → Sync: the names every sync and Compare Folders leave out.
struct SyncSettingsView: View {
    @State private var store = SyncExclusionStore.shared
    @State private var newPattern = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        Form {
            Section {
                if store.patterns.isEmpty {
                    LText("No names are excluded.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.patterns, id: \.self) { pattern in
                        HStack {
                            Text(verbatim: pattern)
                                .font(.body.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                store.remove(pattern)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(L10n.text("Remove"))
                            .accessibilityLabel(L10n.text("Remove"))
                        }
                    }
                }
                HStack {
                    TextField(L10n.text("Name or pattern, e.g. *.tmp"), text: $newPattern)
                        .textFieldStyle(.roundedBorder)
                        .focused($fieldFocused)
                        .onSubmit(addPattern)
                    Button(L10n.text("Add"), action: addPattern)
                        .disabled(!canAdd)
                }
            } header: {
                LText("Excluded from Sync")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    LText("Files and folders with these names are left out of every sync and of Compare Folders, on both sides: they are neither copied nor deleted. * stands for any characters and ? for a single one. Capitalization doesn't matter.")
                    LText("To exclude a file or folder by its name, right-click it and choose Exclude from Sync.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section {
                HStack {
                    Spacer()
                    Button(L10n.text("Restore Defaults")) { store.restoreDefaults() }
                        .disabled(store.patterns == SyncExclusions(patterns: SyncExclusions.defaultPatterns).patterns)
                }
            }
        }
        .formStyle(.grouped)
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
