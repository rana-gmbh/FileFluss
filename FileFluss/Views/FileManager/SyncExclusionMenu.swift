import AppKit
import FileFlussCore

/// "Exclude from Sync" / "Include in Sync" in a file list's context menu.
/// Works on names, the way the exclusion list does: excluding "notes.tmp"
/// here leaves every item of that name out of every sync.
@MainActor
enum SyncExclusionMenu {
    static func item(names: [String]) -> NSMenuItem {
        let store = SyncExclusionStore.shared
        let item: NSMenuItem
        switch store.menuState(for: names) {
        case .canExclude:
            item = NSMenuItem(title: L10n.text("Exclude from Sync"),
                              action: #selector(Target.exclude(_:)), keyEquivalent: "")
        case .canInclude:
            item = NSMenuItem(title: L10n.text("Include in Sync"),
                              action: #selector(Target.include(_:)), keyEquivalent: "")
        case .excludedByPattern:
            // A wildcard covers these, and other names besides; lifting it
            // is a decision for Settings, where the whole list is in view.
            item = NSMenuItem(title: L10n.text("Excluded from Sync"), action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = names.flatMap { store.exclusions.patterns(excluding: $0) }
                .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                .joined(separator: ", ")
            return item
        }
        item.target = Target.shared
        item.representedObject = names
        return item
    }

    @MainActor
    private final class Target: NSObject {
        static let shared = Target()

        @objc func exclude(_ sender: NSMenuItem) {
            guard let names = sender.representedObject as? [String] else { return }
            SyncExclusionStore.shared.exclude(names: names)
        }

        @objc func include(_ sender: NSMenuItem) {
            guard let names = sender.representedObject as? [String] else { return }
            SyncExclusionStore.shared.include(names: names)
        }
    }
}
