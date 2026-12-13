// Draws the Water Pump app icon and writes every size the app needs.
// Run from the repository root:  swift tools/app_icon.swift
//
// The icon is the app's own dial: a round glass, part full, with a drop
// falling into it. It is drawn as vectors at each size, never scaled down
// from a large bitmap, so the small sizes stay sharp.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let app = "water_pump_app"
let canvas: CGFloat = 1024

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha)
}

let skyTop = rgb(0x3FA7FF)
let skyBottom = rgb(0x0063E5)
let white = rgb(0xFFFFFF)

// MARK: Artwork, in a 1024 square with y pointing down.

/// The blue behind everything, filling `rect`.
func drawBackground(_ c: CGContext, in rect: CGRect) {
    let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: [skyTop, skyBottom] as CFArray,
        locations: [0, 1])!
    c.saveGState()
    c.clip(to: rect)
    c.drawLinearGradient(
        gradient,
        start: CGPoint(x: rect.midX, y: rect.minY),
        end: CGPoint(x: rect.midX, y: rect.maxY),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
}

let centre = CGPoint(x: 512, y: 512)
let radius: CGFloat = 330
let rimWidth: CGFloat = 30
let level: CGFloat = 0.40

func wave(surface: CGFloat, amplitude: CGFloat, shift: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let left = centre.x - radius
    let width = radius * 2
    path.move(to: CGPoint(x: left, y: centre.y + radius))
    var x: CGFloat = 0
    while x <= width {
        let angle = x / width * 2 * .pi * 1.25 + shift
        path.addLine(to: CGPoint(x: left + x, y: surface + amplitude * sin(angle)))
        x += 2
    }
    path.addLine(to: CGPoint(x: left + width, y: centre.y + radius))
    path.closeSubpath()
    return path
}

/// A drop with its point up; `top` is the point, `bottom` the lowest edge.
func drop(top: CGFloat, bottom: CGFloat, width: CGFloat) -> CGPath {
    let r = width / 2
    let bulb = bottom - r
    let x = centre.x
    let path = CGMutablePath()
    path.move(to: CGPoint(x: x, y: top))
    path.addCurve(
        to: CGPoint(x: x + r, y: bulb),
        control1: CGPoint(x: x + r * 0.42, y: top + (bulb - top) * 0.30),
        control2: CGPoint(x: x + r, y: bulb - r * 0.85))
    path.addArc(
        center: CGPoint(x: x, y: bulb), radius: r,
        startAngle: 0, endAngle: .pi, clockwise: false)
    path.addCurve(
        to: CGPoint(x: x, y: top),
        control1: CGPoint(x: x - r, y: bulb - r * 0.85),
        control2: CGPoint(x: x - r * 0.42, y: top + (bulb - top) * 0.30))
    path.closeSubpath()
    return path
}

/// The glass, the water and the drop: everything but the background.
func drawDial(_ c: CGContext) {
    let glass = CGPath(
        ellipseIn: CGRect(
            x: centre.x - radius, y: centre.y - radius,
            width: radius * 2, height: radius * 2),
        transform: nil)

    c.addPath(glass)
    c.setFillColor(rgb(0xFFFFFF, 0.10))
    c.fillPath()

    // Two translucent layers a little out of step, as in the app's dial.
    let surface = centre.y + radius - 2 * radius * level
    c.saveGState()
    c.addPath(glass)
    c.clip()
    c.addPath(wave(surface: surface, amplitude: 16, shift: .pi * 0.7))
    c.setFillColor(rgb(0xFFFFFF, 0.24))
    c.fillPath()
    c.addPath(wave(surface: surface + 14, amplitude: 13, shift: 0))
    c.setFillColor(rgb(0xFFFFFF, 0.30))
    c.fillPath()
    c.restoreGState()

    c.addPath(glass.copy(
        strokingWithWidth: rimWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10))
    c.setFillColor(rgb(0xFFFFFF, 0.92))
    c.fillPath()

    c.addPath(drop(top: 250, bottom: 536, width: 204))
    c.setFillColor(white)
    c.fillPath()
}

// MARK: Output

func write(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path)
    let out = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(out, image, nil)
    guard CGImageDestinationFinalize(out) else { fatalError("Could not write \(path)") }
}

/// Renders a `pixels` square. `opaque` drops the alpha channel, which the
/// App Store requires of iOS icons. `draw` works in the 1024 canvas, y down.
func render(_ pixels: Int, opaque: Bool, _ draw: (CGContext) -> Void) -> CGImage {
    let c = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: opaque
            ? CGImageAlphaInfo.noneSkipLast.rawValue
            : CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.setShouldAntialias(true)
    let s = CGFloat(pixels) / canvas
    c.translateBy(x: 0, y: CGFloat(pixels))
    c.scaleBy(x: s, y: -s)
    draw(c)
    return c.makeImage()!
}

/// The macOS icon outline: Apple's template rounds an 824 body by 185.4.
func squircle(_ rect: CGRect) -> CGPath {
    let corner = rect.width * 185.4 / 824
    return CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
}

/// Draws the whole icon scaled into `rect` of the 1024 canvas.
func drawIcon(_ c: CGContext, in rect: CGRect) {
    c.saveGState()
    c.translateBy(x: rect.minX, y: rect.minY)
    c.scaleBy(x: rect.width / canvas, y: rect.height / canvas)
    drawBackground(c, in: CGRect(x: 0, y: 0, width: canvas, height: canvas))
    drawDial(c)
    c.restoreGState()
}

struct Entry: Decodable {
    let size: String
    let scale: String
    let filename: String?
}
struct Catalog: Decodable { let images: [Entry] }

/// Each file an asset catalog names, with its size in pixels.
func sizes(in set: String) -> [(String, Int)] {
    let data = try! Data(contentsOf: URL(fileURLWithPath: "\(set)/Contents.json"))
    let catalog = try! JSONDecoder().decode(Catalog.self, from: data)
    var seen = Set<String>()
    return catalog.images.compactMap { entry in
        guard let file = entry.filename, seen.insert(file).inserted else { return nil }
        let points = Double(entry.size.split(separator: "x")[0])!
        let scale = Double(entry.scale.dropLast())!
        return (file, Int((points * scale).rounded()))
    }
}

let full = CGRect(x: 0, y: 0, width: canvas, height: canvas)

// iOS: a full square; the system rounds the corners.
let ios = "\(app)/ios/Runner/Assets.xcassets/AppIcon.appiconset"
for (file, pixels) in sizes(in: ios) {
    write(render(pixels, opaque: true) { drawIcon($0, in: full) }, to: "\(ios)/\(file)")
}

// macOS: the rounded body sits in a margin with a soft shadow, as Apple's
// template has it (an 824 body on a 1024 canvas).
let macos = "\(app)/macos/Runner/Assets.xcassets/AppIcon.appiconset"
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
for (file, pixels) in sizes(in: macos) {
    let image = render(pixels, opaque: false) { c in
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: 10), blur: 20, color: rgb(0x000000, 0.30))
        c.addPath(squircle(body))
        c.setFillColor(skyBottom)
        c.fillPath()
        c.restoreGState()
        c.addPath(squircle(body))
        c.clip()
        drawIcon(c, in: body)
    }
    write(image, to: "\(macos)/\(file)")
}

// Android: an adaptive icon (background and foreground layers, 108 dp with
// the middle 72 dp visible), plus a rounded square for launchers before 8.0.
let res = "\(app)/android/app/src/main/res"
let densities: [(String, CGFloat)] = [
    ("mdpi", 1), ("hdpi", 1.5), ("xhdpi", 2), ("xxhdpi", 3), ("xxxhdpi", 4),
]
// The 1024 artwork maps to the visible 72 dp of the 108 dp layer.
let inset = canvas * 18 / 72
let layer = CGRect(x: -inset, y: -inset, width: canvas + 2 * inset, height: canvas + 2 * inset)
for (name, scale) in densities {
    let dir = "\(res)/mipmap-\(name)"
    let layerPixels = Int(108 * scale)
    let ratio = canvas / layer.width
    write(render(layerPixels, opaque: true) { c in
        drawBackground(c, in: full)
    }, to: "\(dir)/ic_launcher_background.png")
    write(render(layerPixels, opaque: false) { c in
        c.scaleBy(x: ratio, y: ratio)
        c.translateBy(x: inset, y: inset)
        drawDial(c)
    }, to: "\(dir)/ic_launcher_foreground.png")
    write(render(Int(48 * scale), opaque: false) { c in
        let edge = canvas * 2 / 48
        let rect = full.insetBy(dx: edge, dy: edge)
        c.addPath(CGPath(
            roundedRect: rect, cornerWidth: rect.width * 0.2, cornerHeight: rect.width * 0.2,
            transform: nil))
        c.clip()
        drawIcon(c, in: rect)
    }, to: "\(dir)/ic_launcher.png")
}

print("Icons written for iOS, macOS and Android.")
