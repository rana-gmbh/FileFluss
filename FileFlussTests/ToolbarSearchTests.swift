import AppKit
import SwiftUI
import Testing
@testable import FileFluss

@Suite("Search in the toolbar")
@MainActor
struct ToolbarSearchTests {
    /// macOS leaves an item without a name out of the menu behind the
    /// toolbar's arrow, and shows no arrow if that menu is empty. A narrow
    /// window then has a gap where the search was and no way to it.
    @Test func searchFieldGivesItsToolbarItemAName() async throws {
        let content = Color.clear.toolbar(id: "test") {
            ToolbarItem(id: "search", placement: .primaryAction) {
                SearchFieldButton(title: "Search")
                    .frame(width: 128)
                    .padding(.trailing, 6)
            }
        }
        let host = NSHostingController(rootView: content)
        host.sceneBridgingOptions = .toolbars
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 600, height: 200))
        window.layoutIfNeeded()

        let item = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "search" })
        #expect(item.label == "Search")
    }
}
