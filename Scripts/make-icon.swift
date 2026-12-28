// Draws the app icon and writes every file the Mac and the Windows app take it from:
//
//   FileFluss/Resources/Assets.xcassets/AppIcon.appiconset   light and dark, 16 to 1024 px
//   FileFluss/Resources/AppIcon{,-Light,-Dark}.icns          the Dock icon follows the appearance
//   windows/src/FileFluss.App/Assets/FileFluss.{ico,png}     without the tile, as Windows icons are
//
//   swift Scripts/make-icon.swift            from the root of the repository, on a Mac
//
// The picture: a cloud of frosted glass in front of a folder. Everything is drawn on a square of
// 1024 units, y down, at each size anew.

import AppKit
import CoreImage

enum Look { case light, dark, windows }

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [.workingColorSpace: NSNull()])

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: [16, 8, 0].map { CGFloat(hex >> $0 & 0xFF) / 255 } + [alpha])!
}

// MARK: - Shapes

/// The tile of macOS icons: a square of 824 with continuous corners.
func tilePath() -> CGPath {
    let side: CGFloat = 824, origin: CGFloat = 100, r: CGFloat = 225
    // One corner, from the top edge to the right one, as distances from the corner in radii.
    let corner: [(CGFloat, CGFloat)] = [
        (1.528665, 0), (1.088493, 0), (0.868407, 0), (0.669934, 0.065496), (0.631494, 0.074911),
        (0.372824, 0.169060), (0.169060, 0.372824), (0.074911, 0.631494), (0, 0.868407), (0, 1.088493), (0, 1.528665),
    ]
    let path = CGMutablePath()
    for turn in 0..<4 {
        let t = CGAffineTransform(translationX: 512, y: 512).rotated(by: CGFloat(turn) * .pi / 2)
        let p = corner.map { CGPoint(x: side / 2 - $0.0 * r, y: $0.1 * r - side / 2).applying(t) }
        if turn == 0 { path.move(to: p[0]) } else { path.addLine(to: p[0]) }
        path.addCurve(to: p[3], control1: p[1], control2: p[2])
        path.addLine(to: p[4])
        path.addCurve(to: p[7], control1: p[5], control2: p[6])
        path.addCurve(to: p[10], control1: p[8], control2: p[9])
    }
    path.closeSubpath()
    precondition(abs(path.boundingBoxOfPath.minX - origin) < 1)
    return path
}

func folderPath() -> CGPath {
    let x: CGFloat = 236, y: CGFloat = 300, w: CGFloat = 440, h: CGFloat = 346, r: CGFloat = 46
    let tab: CGFloat = 168, step: CGFloat = 46, s = step * 1.15
    let path = CGMutablePath()
    path.move(to: CGPoint(x: x, y: y + r))
    path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x + r, y: y), radius: r)
    path.addLine(to: CGPoint(x: x + tab - s * 0.35, y: y))
    path.addCurve(to: CGPoint(x: x + tab + s * 0.8, y: y + step),
                  control1: CGPoint(x: x + tab + s * 0.15, y: y), control2: CGPoint(x: x + tab + s * 0.25, y: y + step))
    path.addArc(tangent1End: CGPoint(x: x + w, y: y + step), tangent2End: CGPoint(x: x + w, y: y + h), radius: r)
    path.addArc(tangent1End: CGPoint(x: x + w, y: y + h), tangent2End: CGPoint(x: x, y: y + h), radius: r)
    path.addArc(tangent1End: CGPoint(x: x, y: y + h), tangent2End: CGPoint(x: x, y: y), radius: r)
    path.closeSubpath()
    return path
}

/// Three circles standing on one line.
func cloudPath() -> CGPath {
    let foot: CGFloat = 722
    let circles: [(x: CGFloat, y: CGFloat, r: CGFloat)] = [(420, 630, 92), (546, 556, 134), (698, 618, 104)]
    var path = CGPath(rect: CGRect(x: 420, y: 610, width: 278, height: foot - 610), transform: nil)
    for c in circles {
        path = path.union(CGPath(ellipseIn: CGRect(x: c.x - c.r, y: c.y - c.r, width: 2 * c.r, height: 2 * c.r), transform: nil))
    }
    return path
}

// MARK: - Drawing

extension CGContext {
    /// Fills a path from its top to its bottom.
    func fill(_ path: CGPath, from top: CGColor, to bottom: CGColor, over box: CGRect? = nil) {
        let box = box ?? path.boundingBoxOfPath
        saveGState()
        addPath(path)
        clip()
        let gradient = CGGradient(colorsSpace: sRGB, colors: [top, bottom] as CFArray, locations: nil)!
        drawLinearGradient(gradient, start: CGPoint(x: 0, y: box.minY), end: CGPoint(x: 0, y: box.maxY),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        restoreGState()
    }

    /// Draws a picture the right way up where y runs down.
    func draw(_ picture: CGImage, over frame: CGRect) {
        saveGState()
        translateBy(x: frame.minX, y: frame.maxY)
        scaleBy(x: 1, y: -1)
        draw(picture, in: CGRect(origin: .zero, size: frame.size))
        restoreGState()
    }
}

func canvas(_ pixels: Int, _ frame: CGRect, _ draw: (CGContext) -> Void) -> CGImage {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / frame.width
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: -frame.minX, y: -frame.minY)
    draw(context)
    return context.makeImage()!
}

/// - Parameter frame: the part of the drawing that fills the picture.
func icon(_ look: Look, _ pixels: Int) -> CGImage {
    let folder = folderPath(), cloud = cloudPath()
    let motif = folder.boundingBoxOfPath.union(cloud.boundingBoxOfPath)
    let whole = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let small = pixels <= 32
    var frame = whole
    if look == .windows {
        let side = motif.width / 0.95
        frame = CGRect(x: motif.midX - side / 2, y: motif.midY - side / 2, width: side, height: side)
    }
    let scale = CGFloat(pixels) / frame.width
    // Small, the motif takes more of the tile.
    let zoom: CGFloat = small && look != .windows ? 1.2 : 1
    let place = CGAffineTransform(translationX: 512 * (1 - zoom), y: 512 * (1 - zoom)).scaledBy(x: zoom, y: zoom)

    func drawFolder(_ context: CGContext) {
        context.fill(folder, from: color(0x54D898), to: color(0x1FA566))
    }

    return canvas(pixels, frame) { context in
        if look != .windows {
            let tile = tilePath(), dark = look == .dark
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: color(0, 0.22))
            context.addPath(tile)
            context.setFillColor(color(dark ? 0x202427 : 0xF6F8F9))
            context.fillPath()
            context.restoreGState()
            context.fill(tile, from: color(dark ? 0x2A2F33 : 0xFFFFFF), to: color(dark ? 0x15181A : 0xEEF1F3))
            context.saveGState()
            context.addPath(tile)
            context.clip()
            context.addPath(tile)
            context.setLineWidth(5)
            context.setStrokeColor(dark ? color(0xFFFFFF, 0.20) : color(0x0B2230, 0.10))
            context.strokePath()
            context.restoreGState()
        }

        context.concatenate(place)
        drawFolder(context)

        // The glass: what is behind it, out of focus, under a tint and a lit rim. Made as a picture
        // and cut out once, or its layers would each leave a trace along the edge.
        let sharp = canvas(pixels, frame) { $0.concatenate(place); drawFolder($0) }
        let blurred = CIImage(cgImage: sharp, options: [.colorSpace: NSNull()])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 22 * zoom * scale])
        let extent = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        let behind = ciContext.createCGImage(blurred, from: extent, format: .RGBA8, colorSpace: sRGB)!
        let box = cloud.boundingBoxOfPath
        let glass = canvas(pixels, frame) { glass in
            glass.setFillColor(color(look == .dark ? 0x23282B : 0xF4F6F7))
            glass.fill(whole)
            glass.draw(behind, over: frame)
            glass.concatenate(place)
            let pane = CGPath(rect: whole, transform: nil)
            if look == .dark {
                glass.fill(pane, from: color(0x7FB2D0, 0.62), to: color(0x2C5B78, 0.72), over: box)
            } else {
                glass.fill(pane, from: color(0x3A6C8B, 0.66), to: color(0x1C3F55, 0.86), over: box)
            }
            if !small {
                let rim = cloud.copy(strokingWithWidth: 9, lineCap: .butt, lineJoin: .miter, miterLimit: 4)
                glass.fill(rim, from: color(0xFFFFFF, 0.75), to: color(0xFFFFFF, 0.12), over: box)
            }
        }
        context.addPath(cloud)
        context.clip()
        context.concatenate(place.inverted())
        context.draw(glass, over: frame)
    }
}

// MARK: - Files

func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination))
    return data as Data
}

/// An ICO file of PNG pictures.
func ico(_ sizes: [Int]) -> Data {
    let pictures = sizes.map { png(icon(.windows, $0)) }
    var file = Data()
    func write<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
    [0, 1, UInt16(sizes.count)].forEach { write($0 as UInt16) }
    var offset = 6 + 16 * sizes.count
    for (size, picture) in zip(sizes, pictures) {
        [UInt8(size % 256), UInt8(size % 256), 0, 0].forEach { write($0 as UInt8) }
        [1, 32].forEach { write($0 as UInt16) }
        [UInt32(picture.count), UInt32(offset)].forEach { write($0) }
        offset += picture.count
    }
    pictures.forEach { file.append($0) }
    return file
}

let files = FileManager.default
let resources = URL(fileURLWithPath: "FileFluss/Resources"), windows = URL(fileURLWithPath: "windows/src/FileFluss.App/Assets")
let iconSet = resources.appending(path: "Assets.xcassets/AppIcon.appiconset")
guard files.fileExists(atPath: iconSet.path), files.fileExists(atPath: windows.path) else {
    print("Run this from the root of the repository.")
    exit(1)
}

let scratch = files.temporaryDirectory.appending(path: "FileFluss-icon-\(UUID().uuidString)")
defer { try? files.removeItem(at: scratch) }
for (look, suffix, name) in [(Look.light, "", "Light"), (.dark, "_dark", "Dark")] {
    let set = scratch.appending(path: "\(name).iconset")
    try files.createDirectory(at: set, withIntermediateDirectories: true)
    for size in [16, 32, 64, 128, 256, 512, 1024] {
        let data = png(icon(look, size))
        try data.write(to: iconSet.appending(path: "icon_\(size)x\(size)\(suffix).png"))
        if size != 64, size != 1024 { try data.write(to: set.appending(path: "icon_\(size)x\(size).png")) }
        if size != 16, size != 128 { try data.write(to: set.appending(path: "icon_\(size / 2)x\(size / 2)@2x.png")) }
    }
    let icns = resources.appending(path: "AppIcon-\(name).icns")
    let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", icns.path])
    tool.waitUntilExit()
    precondition(tool.terminationStatus == 0, "iconutil failed")
}
try Data(contentsOf: resources.appending(path: "AppIcon-Light.icns")).write(to: resources.appending(path: "AppIcon.icns"))
// Every size Windows asks for: title bar 16/20, taskbar 24/32 at 100 to 200 %, Explorer up to 256.
try ico([16, 20, 24, 32, 40, 48, 64, 96, 128, 256]).write(to: windows.appending(path: "FileFluss.ico"))
try png(icon(.windows, 256)).write(to: windows.appending(path: "FileFluss.png"))
print("The icon's files are written.")
