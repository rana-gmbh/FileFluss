import Foundation
import SwiftUI
import AppKit
import FileFlussCore

/// Every user-bindable command in FileFluss. Each command lives in one
/// `Section` and has both a Finder-style and a Commander-style default
/// shortcut. The user can override either via Settings → Keyboard Map.
///
/// Adding a new command is a 4-step process:
///   1. Add a case here and its `displayName` / `section`.
///   2. Add a notification name in `Notification.Name` (see AppState.swift).
///   3. Provide default bindings in `KeyboardShortcutManager.finderDefaults`
///      and `commanderDefaults`.
///   4. Wire a menu item in `FileCommands.swift` that posts the notification,
///      and add a listener wherever the action needs to run.
enum KeyboardCommand: String, CaseIterable, Codable, Identifiable, Hashable {
    // Panel navigation
    case toggleActivePanel
    case parentDirectory
    case openDirectory
    case historyBack
    case historyForward
    case openInOtherPanel
    case focusPathBar
    case jumpToRoot

    // File operations
    case quickLook
    case copyToOtherPanel
    case moveToOtherPanel
    case rename
    case newFolder
    case deleteToTrash
    case duplicate

    // Clipboard
    case copyFiles
    case cutFiles
    case pasteFiles
    case copyPath

    // Selection
    case selectAll
    case deselectAll
    case invertSelection
    /// Selects or deselects the item at the keyboard cursor, keeping the
    /// rest of the selection, and moves the cursor on (Total Commander's
    /// Insert). See `KeyboardMarking`.
    case toggleSelection
    case getInfo

    // View / sort
    case sortByName
    case sortByDate
    case sortBySize
    case sortByKind
    case toggleHiddenFiles
    case viewAsList
    case viewAsGallery

    // Cross-panel & sync
    case swapPanels
    case syncPanels
    case compareFolders
    case targetToSource
    case refreshActive
    case refreshAll

    // Search
    case openSearch
    case quickFilter

    // Misc
    case openSettings
    case indexCurrentSource
    case openInTerminal

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .toggleActivePanel: return "Toggle Active Panel"
        case .parentDirectory: return "Parent Directory"
        case .openDirectory: return "Open Folder"
        case .historyBack: return "Back"
        case .historyForward: return "Forward"
        case .openInOtherPanel: return "Open in Other Panel"
        case .focusPathBar: return "Go to Folder…"
        case .jumpToRoot: return "Jump to Root"
        case .quickLook: return "Quick Look"
        case .copyToOtherPanel: return "Copy to Other Panel"
        case .moveToOtherPanel: return "Move to Other Panel"
        case .rename: return "Rename"
        case .newFolder: return "New Folder"
        case .deleteToTrash: return "Move to Trash"
        case .duplicate: return "Duplicate"
        case .copyFiles: return "Copy"
        case .cutFiles: return "Cut"
        case .pasteFiles: return "Paste"
        case .copyPath: return "Copy Path"
        case .openInTerminal: return "Open in Terminal"
        case .selectAll: return "Select All"
        case .deselectAll: return "Deselect All"
        case .invertSelection: return "Invert Selection"
        case .toggleSelection: return "Toggle Selection"
        case .getInfo: return "Get Info"
        case .sortByName: return "Sort by Name"
        case .sortByDate: return "Sort by Date"
        case .sortBySize: return "Sort by Size"
        case .sortByKind: return "Sort by Kind"
        case .toggleHiddenFiles: return "Show Hidden Files"
        case .viewAsList: return "View as List"
        case .viewAsGallery: return "View as Gallery"
        case .swapPanels: return "Swap Panels"
        case .syncPanels: return "Sync Left and Right Panels"
        case .compareFolders: return "Compare Folders"
        case .targetToSource: return "Target → Source"
        case .refreshActive: return "Refresh Active Panel"
        case .refreshAll: return "Refresh Both Panels"
        case .openSearch: return "Search"
        case .quickFilter: return "Quick Filter"
        case .openSettings: return "Settings"
        case .indexCurrentSource: return "Index Current Source"
        }
    }

    enum Section: String, CaseIterable {
        case panelNavigation = "Panel Navigation"
        case fileOperations = "File Operations"
        case clipboard = "Clipboard"
        case selection = "Selection"
        case viewSort = "View & Sort"
        case crossPanelTools = "Cross-panel & Tools"
        case search = "Search"
        case misc = "Misc"
    }

    var section: Section {
        switch self {
        case .toggleActivePanel, .parentDirectory, .openDirectory, .historyBack, .historyForward,
             .openInOtherPanel, .targetToSource, .focusPathBar, .jumpToRoot:
            return .panelNavigation
        case .quickLook, .copyToOtherPanel, .moveToOtherPanel, .rename, .newFolder,
             .deleteToTrash, .duplicate:
            return .fileOperations
        case .copyFiles, .cutFiles, .pasteFiles, .copyPath:
            return .clipboard
        case .selectAll, .deselectAll, .invertSelection, .toggleSelection, .getInfo:
            return .selection
        case .sortByName, .sortByDate, .sortBySize, .sortByKind, .toggleHiddenFiles,
             .viewAsList, .viewAsGallery:
            return .viewSort
        case .swapPanels, .syncPanels, .compareFolders, .refreshActive, .refreshAll:
            return .crossPanelTools
        case .openSearch, .quickFilter:
            return .search
        case .openSettings, .indexCurrentSource, .openInTerminal:
            return .misc
        }
    }

    /// Notification posted when the user activates this command via menu
    /// shortcut. Listeners in views/panels observe it to perform the action.
    var notification: Notification.Name {
        Notification.Name("FileFluss.command.\(rawValue)")
    }
}

/// A user-bindable keyboard shortcut.
///
/// Keys are stored as a canonical string identifier — single character for
/// letter/digit keys, and a token like `"return"`, `"up"`, `"space"` for
/// special keys. Modifiers are an OptionSet. The struct round-trips through
/// JSON / `UserDefaults` and maps both to a printable glyph string and to
/// SwiftUI's `KeyboardShortcut` for binding on menu items.
struct ShortcutBinding: Codable, Hashable {
    var key: String
    var modifiers: Modifiers

    struct Modifiers: OptionSet, Codable, Hashable {
        let rawValue: Int
        static let command = Modifiers(rawValue: 1 << 0)
        static let shift   = Modifiers(rawValue: 1 << 1)
        static let option  = Modifiers(rawValue: 1 << 2)
        static let control = Modifiers(rawValue: 1 << 3)
    }

    /// Human-readable representation like `⇧⌘N` or `⌘↑`. Order follows
    /// macOS conventions: ⌃⌥⇧⌘ then key glyph.
    var displayString: String {
        var s = ""
        if modifiers.contains(.control) { s += "⌃" }
        if modifiers.contains(.option)  { s += "⌥" }
        if modifiers.contains(.shift)   { s += "⇧" }
        if modifiers.contains(.command) { s += "⌘" }
        s += keyGlyph
        return s
    }

    private var keyGlyph: String {
        switch key {
        case "return":    return "↩"
        // The keypad's Enter, which a MacBook types as fn-Return.
        case "enter":     return "⌤"
        // Insert on a PC keyboard, which macOS reports as the Help key.
        case "insert":    return "Ins"
        case "tab":       return "⇥"
        case "space":     return L10n.text("Space")
        case "delete":    return "⌫"
        case "fwdDelete": return "⌦"
        case "up":        return "↑"
        case "down":      return "↓"
        case "left":      return "←"
        case "right":     return "→"
        case "esc":       return "⎋"
        case "home":      return "↖"
        case "end":       return "↘"
        case "pgUp":      return "⇞"
        case "pgDown":    return "⇟"
        case "plus":      return "+"
        case "minus":     return "-"
        case "equals":    return "="
        case "slash":     return "/"
        case "backslash": return "\\"
        case "period":    return "."
        case "comma":     return ","
        case "f1", "f2", "f3", "f4", "f5", "f6",
             "f7", "f8", "f9", "f10", "f11", "f12":
            return "F" + key.dropFirst()
        default:          return key.uppercased()
        }
    }

    /// Maps to SwiftUI `KeyboardShortcut` for use in `.keyboardShortcut(...)`.
    /// Returns nil when the binding can't be expressed as a SwiftUI shortcut
    /// (e.g. function-key tokens we haven't mapped). Menu items with a nil
    /// shortcut still appear, just without a key combo.
    var swiftUIShortcut: KeyboardShortcut? {
        let keyEquiv: KeyEquivalent
        switch key {
        case "return":    keyEquiv = .return
        case "enter":     keyEquiv = KeyEquivalent("\u{03}")    // NSEnterCharacter
        case "insert":    keyEquiv = KeyEquivalent("\u{F746}")  // NSHelpFunctionKey
        case "tab":       keyEquiv = .tab
        case "space":     keyEquiv = .space
        case "delete":    keyEquiv = .delete
        case "fwdDelete": keyEquiv = .deleteForward
        case "up":        keyEquiv = .upArrow
        case "down":      keyEquiv = .downArrow
        case "left":      keyEquiv = .leftArrow
        case "right":     keyEquiv = .rightArrow
        case "esc":       keyEquiv = .escape
        case "home":      keyEquiv = .home
        case "end":       keyEquiv = .end
        case "pgUp":      keyEquiv = .pageUp
        case "pgDown":    keyEquiv = .pageDown
        case "plus":      keyEquiv = KeyEquivalent("+")
        case "minus":     keyEquiv = KeyEquivalent("-")
        case "equals":    keyEquiv = KeyEquivalent("=")
        case "slash":     keyEquiv = KeyEquivalent("/")
        case "backslash": keyEquiv = KeyEquivalent("\\")
        case "period":    keyEquiv = KeyEquivalent(".")
        case "comma":     keyEquiv = KeyEquivalent(",")
        // Function keys use the AppKit Unicode private-use range that
        // NSEvent reports for F1–F12 (NSF1FunctionKey = 0xF704, …).
        case "f1":  keyEquiv = KeyEquivalent("\u{F704}")
        case "f2":  keyEquiv = KeyEquivalent("\u{F705}")
        case "f3":  keyEquiv = KeyEquivalent("\u{F706}")
        case "f4":  keyEquiv = KeyEquivalent("\u{F707}")
        case "f5":  keyEquiv = KeyEquivalent("\u{F708}")
        case "f6":  keyEquiv = KeyEquivalent("\u{F709}")
        case "f7":  keyEquiv = KeyEquivalent("\u{F70A}")
        case "f8":  keyEquiv = KeyEquivalent("\u{F70B}")
        case "f9":  keyEquiv = KeyEquivalent("\u{F70C}")
        case "f10": keyEquiv = KeyEquivalent("\u{F70D}")
        case "f11": keyEquiv = KeyEquivalent("\u{F70E}")
        case "f12": keyEquiv = KeyEquivalent("\u{F70F}")
        default:
            guard let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1 else { return nil }
            keyEquiv = KeyEquivalent(Character(scalar))
        }
        var mods: EventModifiers = []
        if modifiers.contains(.command) { mods.insert(.command) }
        if modifiers.contains(.shift)   { mods.insert(.shift) }
        if modifiers.contains(.option)  { mods.insert(.option) }
        if modifiers.contains(.control) { mods.insert(.control) }
        return KeyboardShortcut(keyEquiv, modifiers: mods)
    }

    // MARK: - Convenience constructors

    static func cmd(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: .command) }
    static func cmdShift(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: [.command, .shift]) }
    static func cmdOption(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: [.command, .option]) }
    static func cmdControl(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: [.command, .control]) }
    static func cmdOptionShift(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: [.command, .option, .shift]) }
    static func plain(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: []) }
    static func fn(_ key: String) -> ShortcutBinding { .init(key: key, modifiers: []) }

    // MARK: - Event matching

    /// Builds the binding represented by a key event, so it can be compared
    /// against stored bindings (shortcut recording, in-table shortcut
    /// handling). Returns nil for keys we can't express (e.g. bare Escape).
    static func from(_ event: NSEvent) -> ShortcutBinding? {
        var mods: Modifiers = []
        if event.modifierFlags.contains(.command) { mods.insert(.command) }
        if event.modifierFlags.contains(.shift)   { mods.insert(.shift) }
        if event.modifierFlags.contains(.option)  { mods.insert(.option) }
        if event.modifierFlags.contains(.control) { mods.insert(.control) }

        switch event.keyCode {
        case 36:  return ShortcutBinding(key: "return", modifiers: mods)
        case 76:  return ShortcutBinding(key: "enter",  modifiers: mods)
        case 114: return ShortcutBinding(key: "insert", modifiers: mods)
        case 48:  return ShortcutBinding(key: "tab",    modifiers: mods)
        case 49:  return ShortcutBinding(key: "space",  modifiers: mods)
        case 51:  return ShortcutBinding(key: "delete", modifiers: mods)
        case 117: return ShortcutBinding(key: "fwdDelete", modifiers: mods)
        case 53:  return nil
        case 123: return ShortcutBinding(key: "left",   modifiers: mods)
        case 124: return ShortcutBinding(key: "right",  modifiers: mods)
        case 125: return ShortcutBinding(key: "down",   modifiers: mods)
        case 126: return ShortcutBinding(key: "up",     modifiers: mods)
        case 115: return ShortcutBinding(key: "home",   modifiers: mods)
        case 119: return ShortcutBinding(key: "end",    modifiers: mods)
        case 116: return ShortcutBinding(key: "pgUp",   modifiers: mods)
        case 121: return ShortcutBinding(key: "pgDown", modifiers: mods)
        case 122: return ShortcutBinding(key: "f1",  modifiers: mods)
        case 120: return ShortcutBinding(key: "f2",  modifiers: mods)
        case 99:  return ShortcutBinding(key: "f3",  modifiers: mods)
        case 118: return ShortcutBinding(key: "f4",  modifiers: mods)
        case 96:  return ShortcutBinding(key: "f5",  modifiers: mods)
        case 97:  return ShortcutBinding(key: "f6",  modifiers: mods)
        case 98:  return ShortcutBinding(key: "f7",  modifiers: mods)
        case 100: return ShortcutBinding(key: "f8",  modifiers: mods)
        case 101: return ShortcutBinding(key: "f9",  modifiers: mods)
        case 109: return ShortcutBinding(key: "f10", modifiers: mods)
        case 103: return ShortcutBinding(key: "f11", modifiers: mods)
        case 111: return ShortcutBinding(key: "f12", modifiers: mods)
        default: break
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(),
              let c = chars.first else { return nil }
        switch c {
        case ".": return ShortcutBinding(key: "period", modifiers: mods)
        case ",": return ShortcutBinding(key: "comma", modifiers: mods)
        case "+": return ShortcutBinding(key: "plus", modifiers: mods)
        case "-": return ShortcutBinding(key: "minus", modifiers: mods)
        case "=": return ShortcutBinding(key: "equals", modifiers: mods)
        case "/": return ShortcutBinding(key: "slash", modifiers: mods)
        case "\\": return ShortcutBinding(key: "backslash", modifiers: mods)
        default: return ShortcutBinding(key: String(c), modifiers: mods)
        }
    }
}
