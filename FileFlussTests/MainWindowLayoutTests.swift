import Testing
import Foundation
@testable import FileFluss
import FileFlussCore

@Suite("Main window layout", .serialized)
struct MainWindowLayoutTests {

    /// Defaults of their own, so the test never touches the app's. Always the
    /// same ones, hence one test at a time: macOS keeps an empty file for each
    /// name it ever saw.
    private func withDefaults(_ body: (UserDefaults) -> Void) throws {
        let name = "MainWindowLayoutTests"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        body(defaults)
    }

    @Test("Traditional is the default")
    func defaultLayout() throws {
        try withDefaults { #expect(MainWindowLayout.load(from: $0) == .traditional) }
    }

    @Test("A saved layout is loaded again", arguments: MainWindowLayout.allCases)
    func roundTrip(layout: MainWindowLayout) throws {
        try withDefaults {
            layout.save(to: $0)
            #expect(MainWindowLayout.load(from: $0) == layout)
        }
    }

    @Test("An unknown value falls back to the default")
    func unknownValue() throws {
        try withDefaults {
            $0.set("a later version's layout", forKey: MainWindowLayout.storageKey)
            #expect(MainWindowLayout.load(from: $0) == .traditional)
        }
    }

    @Test("The layout switcher is shown unless it was turned off")
    func switcherSetting() throws {
        try withDefaults {
            #expect(LayoutSwitcherPrefs.load(from: $0))
            LayoutSwitcherPrefs.save(false, to: $0)
            #expect(!LayoutSwitcherPrefs.load(from: $0))
            LayoutSwitcherPrefs.save(true, to: $0)
            #expect(LayoutSwitcherPrefs.load(from: $0))
        }
    }

    @Test("The window starts as it was saved; switching saves at once and keeps folders and selection")
    @MainActor
    func switching() throws {
        // The file list's look is one for the whole app, which runs around
        // these tests.
        let look = MainWindowLayout.load()
        defer { FileListTheme.use(look) }

        let left = URL(fileURLWithPath: "/left", isDirectory: true)
        let right = URL(fileURLWithPath: "/right", isDirectory: true)
        try withDefaults { defaults in
            MainWindowLayout.bridge.save(to: defaults)
            LayoutSwitcherPrefs.save(false, to: defaults)
            let state = AppState(windowDefaults: defaults)
            #expect(state.mainWindowLayout == .bridge)
            #expect(!state.showsLayoutSwitcher)

            state.showsLayoutSwitcher = true
            #expect(LayoutSwitcherPrefs.load(from: defaults))
            #expect(state.mainWindowLayout == .bridge)

            state.leftFileManager.currentDirectory = left
            state.rightFileManager.currentDirectory = right
            state.leftFileManager.selectedItemIDs = ["one", "two"]
            state.activePanel = .right

            for layout in [MainWindowLayout.command, .traditional, .bridge] {
                state.mainWindowLayout = layout
                #expect(MainWindowLayout.load(from: defaults) == layout)
                #expect(FileListTheme.layout == layout)
                #expect(state.leftFileManager.currentDirectory == left)
                #expect(state.rightFileManager.currentDirectory == right)
                #expect(state.leftFileManager.selectedItemIDs == ["one", "two"])
                #expect(state.activePanel == .right)
            }
        }
    }

    @Test("Every layout's name and description are translated", arguments: MainWindowLayout.allCases)
    func translated(layout: MainWindowLayout) throws {
        // Looked up through a variable, so the scan of the sources in
        // `LocalizationCoverageTests` can't see these keys.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("FileFluss/Resources/en.lproj/Localizable.strings"))
        let keys = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        #expect(keys[layout.displayName] != nil)
        #expect(keys[layout.summary] != nil)
    }

    @Test("Every action's title and tooltip are translated")
    func actionsTranslated() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("FileFluss/Resources/en.lproj/Localizable.strings"))
        let keys = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
        for action in PanelAction.allCases {
            #expect(keys[action.title] != nil, "\(action.title)")
            #expect(keys[action.help] != nil, "\(action.help)")
        }
        for tab in SettingsTab.allCases {
            #expect(keys[tab.title] != nil, "\(tab.title)")
        }
    }
}

@Suite("Account tiles above a panel")
struct AccountTileFitTests {
    private let ids = (0..<6).map { _ in UUID() }

    private func shown(selected: UUID? = nil, available: CGFloat) -> Set<UUID> {
        AccountTileFit.shown(ids, selected: selected, selectedNameWidth: 80, tileWidth: 30, available: available)
    }

    @Test("All are shown when there is room for them and the add button")
    func allFit() {
        #expect(shown(available: 210) == Set(ids))
        #expect(shown(selected: ids[3], available: 290) == Set(ids))
    }

    @Test("The first ones are shown when there isn't")
    func someFit() {
        // 200: the add button, the button for the rest, and four accounts.
        #expect(shown(available: 200) == Set(ids.prefix(4)))
    }

    @Test("The selected account is always shown")
    func selectedStays() {
        #expect(shown(selected: ids[5], available: 230) == Set([ids[0], ids[1], ids[5]]))
        #expect(shown(selected: ids[5], available: 10) == [ids[5]])
        #expect(shown(available: 10).isEmpty)
    }

    @Test("A selection from elsewhere takes no room")
    func foreignSelection() {
        #expect(shown(selected: UUID(), available: 210) == Set(ids))
    }

    @Test("Never more than there is room for")
    func neverTooWide() {
        for width in stride(from: CGFloat(0), through: 400, by: 7) {
            for selected in [nil, ids[0], ids[4]] {
                let count = shown(selected: selected, available: width).count
                let needed = CGFloat(count) * 30 + (selected == nil ? 0 : 80) + 30 + (count < ids.count ? 30 : 0)
                #expect(needed <= width || count <= (selected == nil ? 0 : 1))
            }
        }
    }
}
