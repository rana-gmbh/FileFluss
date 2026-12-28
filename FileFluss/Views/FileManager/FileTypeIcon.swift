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
    static func folderIcon(pointSize: CGFloat = rasterPointSize, tint: TagColor? = nil) -> NSImage {
        guard let tint, tint != .none else {
            // The Bridge and Command layouts colour plain folders to match
            // their accent; Traditional keeps macOS's own.
            let layoutTint = FileListTheme.palette.folderTint
            let key = layoutTint == nil ? "__folder" : "__folder|\(FileListTheme.layout.rawValue)"
            return cached(key: key, pointSize: pointSize, tint: layoutTint) { NSWorkspace.shared.icon(for: .folder) }
        }
        return cached(key: "__folder|tag\(tint.rawValue)", pointSize: pointSize, tint: tint.nsColor) {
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

    private static func cached(key: String, pointSize: CGFloat, tint: NSColor? = nil, build: () -> NSImage) -> NSImage {
        let appearance = NSApp.effectiveAppearance
        let appearanceKey = appearance.bestMatch(from: [.darkAqua, .aqua])?.rawValue ?? "aqua"
        let fullKey = "\(appearanceKey)|\(Int(pointSize))|\(key)"
        if let cached = cache[fullKey] { return cached }
        var img = build()
        appearance.performAsCurrentDrawingAppearance {
            img = rasterized(img, pointSize: pointSize, tint: tint)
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
    private static func rasterized(_ source: NSImage, pointSize: CGFloat, tint: NSColor? = nil) -> NSImage {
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
                    context.flushGraphics()
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            rep.size = size
            result.addRepresentation(rep)
        }
        return result.representations.isEmpty ? source : result
    }
}
