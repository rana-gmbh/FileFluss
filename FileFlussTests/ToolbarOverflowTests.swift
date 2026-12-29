import AppKit
import SwiftUI
import Testing
@testable import FileFluss
import FileFlussCore

/// macOS leaves an item without a name out of the menu behind the toolbar's
/// arrow, and shows no arrow if that menu is empty. A narrow window then has a
/// gap where the item was and no way to it.
@Suite("Toolbar items in the menu behind the arrow")
@MainActor
struct ToolbarOverflowTests {
    /// The toolbar item macOS makes of a view.
    private func withToolbarItem(
        for view: some View,
        _ check: (NSToolbarItem) async throws -> Void
    ) async throws {
        let host = NSHostingController(rootView: Color.clear.toolbar(id: "test") {
            ToolbarItem(id: "item", placement: .primaryAction) { view }
        })
        host.sceneBridgingOptions = .toolbars
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 600, height: 200))
        window.layoutIfNeeded()

        let item = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "item" })
        try await check(item)
    }

    @Test("Search has a name")
    func search() async throws {
        let view = SearchFieldButton(title: "Search").frame(width: 128).padding(.trailing, 6)
        try await withToolbarItem(for: view) { #expect($0.label == "Search") }
    }

    @Test("Transfers has a name, shown or not", arguments: [true, false], [nil, 0.42])
    func transfers(showsTitle: Bool, fraction: Double?) async throws {
        let view = Button {} label: {
            TransfersButtonLabel(showsTitle: showsTitle, fraction: fraction, runningCount: fraction == nil ? 0 : 1)
        }
        try await withToolbarItem(for: view) { #expect($0.label == L10n.text("Transfers")) }
    }

    @Test("On drop has a name and its three choices")
    func onDrop() async throws {
        try await withToolbarItem(for: OnDropToolbarSwitch(selection: .constant(.ask))) { item in
            #expect(item.label == L10n.text("On drop"))
            // SwiftUI fills in the menu a moment after the item.
            let expected = ["Ask", "Copy", "Move"].map { L10n.text($0) }
            var choices: [String]?
            for _ in 0..<100 where choices != expected {
                try await Task.sleep(for: .milliseconds(20))
                choices = item.menuFormRepresentation?.submenu?.items.map(\.title)
            }
            #expect(choices == expected)
        }
    }
}
