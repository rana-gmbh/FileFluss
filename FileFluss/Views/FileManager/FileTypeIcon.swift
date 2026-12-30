import AppKit
import FileFlussCore
import UniformTypeIdentifiers

/// Cached Finder-style icons (NSWorkspace.shared.icon) for use in file
/// list cells. NSWorkspace.icon hits LaunchServices on every call, so we
/// cache by UTType identifier / extension to keep scrolling smooth.
///
/// Since macOS 26 the images NSWorkspace returns are backed by lazy
/// IconServices reps that render asynchronously per size / scale /
/// appearance: each fresh draw (cell reuse, reloadData, selection
/// highlight, window focus change) can paint blank first and fill in a
/// frame later, which shows up as flickering icons in the file lists.
/// We rasterize every icon once into plain bitmap reps so drawing is
/// synchronous and stable. Bitmaps don't adapt to appearance changes on
/// their own, so the cache is keyed by the effective appearance.
@MainActor
enum FileTypeIcon {
    private static var cache: [String: NSImage] = [:]

    /// Point size the icons are rasterized at. Big enough for the 18pt
    /// list cells and the search popup, with @1x and @2x reps.
    static let rasterPointSize: CGFloat = 32

    /// `pointSize` is only worth raising where the icon is drawn large —
    /// the gallery's tiles. Each size is rasterized and cached on its own.
    ///
    /// `tint` colours the folder like its tag, as Finder does since macOS 26.
    /// The folder of a Cryptomator `vault` carries a lock: closed, or open
    /// and green while the vault is unlocked.
    static func folderIcon(
        pointSize: CGFloat = rasterPointSize, tint: TagColor? = nil, vault: VaultFolderState? = nil
    ) -> NSImage {
        var key = switch vault {
        case nil: "__folder"
        case .locked: "__folder|vault"
        case .unlocked: "__folder|openvault"
        }
        let color: NSColor?
        if let tint, tint != .none {
            color = tint.nsColor
            key += "|tag\(tint.rawValue)"
        } else {
            // The Bridge and Command layouts colour plain folders to match
            // their accent; Traditional keeps macOS's own.
            color = FileListTheme.palette.folderTint
            if color != nil { key += "|\(FileListTheme.layout.rawValue)" }
        }
        return cached(key: key, pointSize: pointSize, tint: color, vault: vault) {
            NSWorkspace.shared.icon(for: .folder)
        }
    }

    static func icon(for type: UTType?, pointSize: CGFloat = rasterPointSize) -> NSImage {
        let utType = type ?? .data
        return cached(key: utType.identifier, pointSize: pointSize) {
            NSWorkspace.shared.icon(for: utType)
        }
    }

    /// For items that only know their filename (cloud listings), resolve
    /// the extension to a UTType and cache the resulting icon.
    static func icon(forFilename name: String, pointSize: CGFloat = rasterPointSize) -> NSImage {
        let ext = (name as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return icon(for: nil, pointSize: pointSize) }
        return cached(key: "ext:\(ext)", pointSize: pointSize) {
            let utType = UTType(filenameExtension: ext) ?? .data
            return NSWorkspace.shared.icon(for: utType)
        }
    }

    private static func cached(
        key: String, pointSize: CGFloat, tint: NSColor? = nil, vault: VaultFolderState? = nil, build: () -> NSImage
    ) -> NSImage {
        let appearance = NSApp.effectiveAppearance
        let appearanceKey = appearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "aqua"
        let fullKey = "\(appearanceKey)|\(Int(pointSize))|\(key)"
        if let cached = cache[fullKey] { return cached }
        var img = build()
        appearance.performAsCurrentDrawingAppearance {
            img = rasterized(img, pointSize: pointSize, tint: tint, vault: vault)
        }
        cache[fullKey] = img
        return img
    }

    /// Renders `source` into static bitmap reps at @1x and @2x. Falls back
    /// to the original image if rendering fails.
    ///
    /// With a `tint` the picture is recoloured: drained of its own colour,
    /// then overlaid with the tint, which keeps the icon's shading. Its
    /// shape is restored from a copy taken beforehand — from the context,
    /// not from `rep.cgImage`, which the rep would cache and go on drawing
    /// instead of the tinted pixels.
    private static func rasterized(
        _ source: NSImage, pointSize: CGFloat, tint: NSColor? = nil, vault: VaultFolderState? = nil
    ) -> NSImage {
        let size = NSSize(width: pointSize, height: pointSize)
        let result = NSImage(size: size)
        for scale in [1, 2] {
            let px = Int(pointSize) * scale
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ), let context = NSGraphicsContext(bitmapImageRep: rep) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            let rect = NSRect(x: 0, y: 0, width: px, height: px)
            source.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
            if let tint {
                context.flushGraphics()
                let cg = context.cgContext
                if let shape = cg.makeImage() {
                    cg.setBlendMode(.saturation)
                    cg.setFillColor(NSColor.gray.cgColor)
                    cg.fill(rect)
                    cg.setBlendMode(.overlay)
                    cg.setFillColor(tint.cgColor)
                    cg.fill(rect)
                    cg.setBlendMode(.destinationIn)
                    cg.draw(shape, in: rect)
                    cg.setBlendMode(.normal)
                    context.flushGraphics()
                }
            }
            if let vault { drawLock(vault, side: CGFloat(px)) }
            NSGraphicsContext.restoreGraphicsState()
            rep.size = size
            result.addRepresentation(rep)
        }
        return result.representations.isEmpty ? source : result
    }

    /// The round badge with a lock in the lower right corner of a vault's
    /// folder, which is `side` wide and high. A badge rather than a lock on
    /// the folder itself: it reads at the lists' 18 points and on every
    /// colour a folder can have.
    private static func drawLock(_ state: VaultFolderState, side: CGFloat) {
        let diameter = side * 0.56
        let circle = NSRect(x: side - diameter, y: 0, width: diameter, height: diameter)
        let disc = NSBezierPath(ovalIn: circle.insetBy(dx: side * 0.02, dy: side * 0.02))
        let fill = switch state {
        case .locked: NSColor(white: 0.2, alpha: 1)
        case .unlocked: NSColor(srgbRed: 0.18, green: 0.6, blue: 0.35, alpha: 1)
        }
        fill.setFill()
        disc.fill()
        NSColor.white.setStroke()
        disc.lineWidth = side * 0.035
        disc.stroke()

        let configuration = NSImage.SymbolConfiguration(pointSize: diameter * 0.52, weight: .bold)
            .applying(.init(paletteColors: [.white]))
        guard let lock = NSImage(
            systemSymbolName: state == .locked ? "lock.fill" : "lock.open.fill", accessibilityDescription: nil
        )?.withSymbolConfiguration(configuration) else { return }
        lock.draw(in: NSRect(
            x: circle.midX - lock.size.width / 2, y: circle.midY - lock.size.height / 2,
            width: lock.size.width, height: lock.size.height
        ))
    }
}
