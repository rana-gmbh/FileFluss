import Foundation

/// How the main window is arranged. Chosen in the main window itself (see
/// `LayoutSwitcher`) or in Settings → Appearance; every layout offers the same
/// functions, only their places differ.
enum MainWindowLayout: String, CaseIterable, Identifiable, Sendable {
    /// A sidebar beside each panel and one toolbar.
    case traditional
    /// One sidebar for the active panel; Copy, Move and Sync between the
    /// panels.
    case bridge
    /// No sidebars: accounts above each panel, actions below.
    case command

    static let storageKey = "mainWindowLayout"

    var id: String { rawValue }

    /// The stored choice, or the default for anything unknown — a value
    /// written by a later version must not leave the window empty.
    static func load(from defaults: UserDefaults = .standard) -> MainWindowLayout {
        defaults.string(forKey: storageKey).flatMap(MainWindowLayout.init(rawValue:)) ?? .traditional
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }

    /// English key of the name shown in Settings.
    var displayName: String {
        switch self {
        case .traditional: return "Traditional"
        case .bridge: return "Bridge"
        case .command: return "Command"
        }
    }

    /// English key of the line under the name.
    var summary: String {
        switch self {
        case .traditional: return "Both sidebars and one toolbar, close to the window you know."
        case .bridge: return "One sidebar. Copy, Move and Sync sit between the panels."
        case .command: return "No sidebars. Accounts sit above each panel, actions below."
        }
    }

    var hasSidebars: Bool { self != .command }
}

/// Whether the main window's toolbar has the icons to switch the layout with,
/// where it otherwise shows the window's title.
enum LayoutSwitcherPrefs {
    static let storageKey = "showLayoutSwitcher"

    /// Shown unless turned off.
    static func load(from defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) == nil || defaults.bool(forKey: storageKey)
    }

    static func save(_ isShown: Bool, to defaults: UserDefaults = .standard) {
        defaults.set(isShown, forKey: storageKey)
    }
}
