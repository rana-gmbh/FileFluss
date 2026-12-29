import AppKit
import SwiftUI

/// The colours of one main window layout, each for light and dark.
///
/// Held as `NSColor`, because the file lists are AppKit views; SwiftUI views
/// read them through the `Color` accessors below. Every colour resolves for
/// the appearance it is drawn in, so nothing has to be updated when macOS
/// switches between light and dark.
struct LayoutPalette: Sendable, Equatable {
    /// Behind everything: the gaps between panels, the bottom bar.
    let window: NSColor
    let toolbar: NSColor
    let sidebar: NSColor
    /// The file list itself.
    let panel: NSColor
    let header: NSColor
    /// The header of the active panel.
    let activeHeader: NSColor
    let columnHeader: NSColor
    let line: NSColor
    let ink: NSColor
    let muted: NSColor
    let accent: NSColor
    /// Fill and text of the one prominent button.
    let button: NSColor
    let onButton: NSColor
    /// Selected rows of the panel that has the keyboard, and of any other.
    let selection: NSColor
    let inactiveSelection: NSColor
    /// The same for the chosen source in a sidebar.
    let sidebarSelection: NSColor
    let sidebarInactiveSelection: NSColor
    /// Fill of a plain button.
    let control: NSColor
    /// Track and chosen segment of a segmented switch.
    let segment: NSColor
    let segmentOn: NSColor
    let progress: NSColor
    let track: NSColor
    let good: NSColor
    let warning: NSColor
    /// The dark or light folder tint of the layout, nil for macOS's own blue.
    let folderTint: NSColor?

    static func palette(for layout: MainWindowLayout) -> LayoutPalette {
        switch layout {
        case .traditional: return traditional
        case .bridge: return bridge
        case .command: return command
        }
    }

    static let traditional = LayoutPalette(
        window: pair(0xFFFFFF, 0x1D1F22),
        toolbar: pair(0xFFFFFF, 0x1D1F22),
        sidebar: pair(0xF5F6F8, 0x26292D),
        panel: pair(0xFFFFFF, 0x1D1F22),
        header: pair(0xFFFFFF, 0x1D1F22),
        activeHeader: pair(0xF3F7FD, 0x22282F),
        columnHeader: pair(0xFFFFFF, 0x1D1F22),
        line: pair(0xE2E5E9, 0x383C42),
        ink: pair(0x1B2026, 0xECEEF1),
        muted: pair(0x5B6570, 0xA5ADB7),
        accent: pair(0x0B5CC4, 0x6CB0FF),
        button: pair(0x0B5CC4, 0x2F7FE0),
        onButton: pair(0xFFFFFF, 0xFFFFFF),
        selection: pair(0xDCE9FB, 0x24405F),
        inactiveSelection: pair(0xECEEF1, 0x33373C),
        sidebarSelection: pair(0xDCE9FB, 0x24405F),
        sidebarInactiveSelection: pair(0xDFE2E7, 0x3A3F45),
        control: pair(0xFFFFFF, 0x2F3338),
        segment: pair(0xE9ECF0, 0x2C3035),
        segmentOn: pair(0xFFFFFF, 0x4A5058),
        progress: pair(0x0B5CC4, 0x6CB0FF),
        track: pair(0xDDE1E6, 0x444A52),
        good: pair(0x1D7A4C, 0x6BCB95),
        warning: pair(0x9A5400, 0xF2B35E),
        folderTint: nil
    )

    static let bridge = LayoutPalette(
        window: pair(0xE8EEEE, 0x0F1A1C),
        toolbar: pair(0xE8EEEE, 0x0F1A1C),
        sidebar: pair(0xE8EEEE, 0x0F1A1C),
        panel: pair(0xFFFFFF, 0x17262A),
        header: pair(0xFFFFFF, 0x17262A),
        activeHeader: pair(0xFFFFFF, 0x17262A),
        columnHeader: pair(0xF4F7F7, 0x1C2D32),
        line: pair(0xD3DDDD, 0x2A3E43),
        ink: pair(0x12272A, 0xE6EFEF),
        muted: pair(0x4E6265, 0x9DB2B4),
        accent: pair(0x17595C, 0x7ACDBD),
        button: pair(0x17595C, 0x7ACDBD),
        onButton: pair(0xFFFFFF, 0x0E2422),
        selection: pair(0xDDEBEA, 0x23474A),
        inactiveSelection: pair(0xEDF1F1, 0x22343A),
        sidebarSelection: pair(0xFFFFFF, 0x23474A),
        sidebarInactiveSelection: pair(0xFFFFFF, 0x23474A),
        control: pair(0xFFFFFF, 0x17262A),
        segment: pair(0xDCE5E5, 0x1D2F33),
        segmentOn: pair(0xFFFFFF, 0x33494E),
        progress: pair(0x1F8A5F, 0x63C79E),
        track: pair(0xCBD7D7, 0x33494E),
        good: pair(0x1C7A52, 0x76D3A5),
        warning: pair(0x8F4E00, 0xF0B566),
        folderTint: pair(0x3F7F82, 0x5FA5A0)
    )

    static let command = LayoutPalette(
        window: pair(0xE7EAED, 0x111417),
        toolbar: pair(0xF4F6F7, 0x1D2226),
        sidebar: pair(0xF4F6F7, 0x1D2226),
        panel: pair(0xFFFFFF, 0x171B1F),
        header: pair(0xFFFFFF, 0x171B1F),
        activeHeader: pair(0xFFFFFF, 0x171B1F),
        columnHeader: pair(0xFFFFFF, 0x171B1F),
        line: pair(0xD5DADF, 0x2C333A),
        ink: pair(0x182026, 0xE4E9ED),
        muted: pair(0x55616B, 0x98A4AF),
        accent: pair(0x16714C, 0x63C79E),
        button: pair(0x16714C, 0x63C79E),
        onButton: pair(0xFFFFFF, 0x0C1F17),
        selection: pair(0xD9EEE4, 0x1F3B33),
        inactiveSelection: pair(0xECEFF1, 0x262D33),
        sidebarSelection: pair(0xD9EEE4, 0x1F3B33),
        sidebarInactiveSelection: pair(0xDFE4E7, 0x2A3238),
        control: pair(0xFFFFFF, 0x283037),
        segment: pair(0xE7EAED, 0x171B1F),
        segmentOn: pair(0xFFFFFF, 0x283037),
        progress: pair(0x16714C, 0x63C79E),
        track: pair(0xD3D9DE, 0x343D45),
        good: pair(0x16714C, 0x63C79E),
        warning: pair(0x8F5000, 0xF0B35C),
        folderTint: pair(0x3F9A72, 0x57BE94)
    )

    /// Text of a button that deletes something, in every layout.
    static let danger = pair(0xB3261E, 0xFF8A80)

    /// `light` and `dark` as 0xRRGGBB.
    private static func pair(_ light: UInt32, _ dark: UInt32) -> NSColor {
        let lightColor = rgb(light)
        let darkColor = rgb(dark)
        // `@Sendable`: SwiftUI also resolves colours away from the main
        // thread.
        let provider: @Sendable (NSAppearance) -> NSColor = { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
        }
        return NSColor(name: nil, dynamicProvider: provider)
    }

    private static func rgb(_ value: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension EnvironmentValues {
    /// The colours of the layout a view is shown in.
    @Entry var palette: LayoutPalette = .traditional
}

extension View {
    /// Puts a drop-down on the layout's own colour, arrow included. The
    /// system's glass takes on what is behind it, and over a dark desktop
    /// the layout's text would be lost on it.
    func popoverBackground(_ palette: LayoutPalette) -> some View {
        background { palette.panel.ui.ignoresSafeArea() }
            .environment(\.palette, palette)
    }
}

extension NSColor {
    /// Short spelling for SwiftUI call sites: `palette.line.ui`.
    var ui: Color { Color(nsColor: self) }
}
