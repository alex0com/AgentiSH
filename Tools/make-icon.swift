// Draws the Local Agent Shell app icon (1024 px, light and dark) into the asset catalog.
//
//     swift Tools/make-icon.swift            # from the repository root
//     swift Tools/make-icon.swift out.png    # only the light 1024 px icon, to another file
//
// Adapted from the macOS harness app's icon, and made different on purpose: a deep teal ground
// instead of indigo, a robot whose visor shows a shell prompt (the Linux shell) instead of a
// face, and a phone bubble where harness has a container. iOS masks the square to its own shape,
// so the art is full-bleed and opaque (App Store icons can't have transparency). All glyphs are
// drawn here (SF Symbols may not be used in app icons).

import AppKit
import ImageIO
import UniformTypeIdentifiers

let canvas: CGFloat = 1024
let center = CGPoint(x: 512, y: 500)
/// The art is drawn on harness's 824 px body and scaled up to fill the iOS canvas.
let artScale: CGFloat = 1.16

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func linearGradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)!
}

/// A rounded square with continuous (squircle-like) corners, as macOS icons use.
func squircle(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let k: CGFloat = 1.28 // how far the curve starts from the corner, relative to the radius
    let r = radius
    let (minX, minY, maxX, maxY) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    path.move(to: CGPoint(x: minX + r * k, y: maxY))
    path.addLine(to: CGPoint(x: maxX - r * k, y: maxY))
    path.addCurve(to: CGPoint(x: maxX, y: maxY - r * k), control1: CGPoint(x: maxX - r * 0.35, y: maxY), control2: CGPoint(x: maxX, y: maxY - r * 0.35))
    path.addLine(to: CGPoint(x: maxX, y: minY + r * k))
    path.addCurve(to: CGPoint(x: maxX - r * k, y: minY), control1: CGPoint(x: maxX, y: minY + r * 0.35), control2: CGPoint(x: maxX - r * 0.35, y: minY))
    path.addLine(to: CGPoint(x: minX + r * k, y: minY))
    path.addCurve(to: CGPoint(x: minX, y: minY + r * k), control1: CGPoint(x: minX + r * 0.35, y: minY), control2: CGPoint(x: minX, y: minY + r * 0.35))
    path.addLine(to: CGPoint(x: minX, y: maxY - r * k))
    path.addCurve(to: CGPoint(x: minX + r * k, y: maxY), control1: CGPoint(x: minX, y: maxY - r * 0.35), control2: CGPoint(x: minX + r * 0.35, y: maxY))
    path.closeSubpath()
    return path
}

/// What the agent does, drawn in a bubble around the robot.
enum Glyph: CaseIterable {
    case think, chat, globe, database, terminal, code, search, phone
}

/// The bubbles clockwise from the top: a solid color each, and their own distance from the robot,
/// so they don't sit on a circle.
let bubbles: [(glyph: Glyph, color: UInt32, distance: CGFloat)] = [
    (.think, 0xFFB51F, 296),
    (.chat, 0xFF5A5F, 340),
    (.globe, 0xD64FCB, 268),
    (.database, 0x7A5CFF, 352),
    (.terminal, 0x3B82F6, 258),
    (.code, 0x12B5D0, 326),
    (.search, 0x22C55E, 290),
    (.phone, 0x9BCB2A, 346),
]
let bubbleRadius: CGFloat = 66

func bubbleCenter(_ index: Int) -> CGPoint {
    let angle = CGFloat.pi / 2 - CGFloat(index) * .pi / 4
    let distance = bubbles[index].distance
    return CGPoint(x: center.x + distance * cos(angle), y: center.y + distance * sin(angle))
}

func strokeLines(_ context: CGContext, width: CGFloat, _ segments: [[CGPoint]]) {
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    for points in segments {
        context.addLines(between: points)
    }
    context.strokePath()
}

func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

/// A four-pointed sparkle.
func sparkle(_ context: CGContext, at c: CGPoint, size: CGFloat) {
    let path = CGMutablePath()
    let w = size * 0.28
    path.move(to: p(c.x, c.y + size))
    path.addQuadCurve(to: p(c.x + size, c.y), control: p(c.x + w, c.y + w))
    path.addQuadCurve(to: p(c.x, c.y - size), control: p(c.x + w, c.y - w))
    path.addQuadCurve(to: p(c.x - size, c.y), control: p(c.x - w, c.y - w))
    path.addQuadCurve(to: p(c.x, c.y + size), control: p(c.x - w, c.y + w))
    context.addPath(path)
    context.fillPath()
}

/// Draws a glyph in white around (0, 0), about 72 px across; `accent` is the bubble's color.
func drawGlyph(_ glyph: Glyph, in context: CGContext, accent: CGColor) {
    let white = color(0xFFFFFF)
    context.setStrokeColor(white)
    context.setFillColor(white)
    switch glyph {
    case .think:
        sparkle(context, at: p(-8, -4), size: 34)
        sparkle(context, at: p(24, 26), size: 14)
        sparkle(context, at: p(26, -24), size: 9)
    case .chat:
        let body = CGPath(roundedRect: CGRect(x: -34, y: -14, width: 68, height: 48), cornerWidth: 18, cornerHeight: 18, transform: nil)
        context.addPath(body)
        context.fillPath()
        context.move(to: p(-22, -8))
        context.addLine(to: p(-30, -34))
        context.addLine(to: p(0, -12))
        context.closePath()
        context.fillPath()
        context.setFillColor(accent)
        for x in [-17, 0, 17] as [CGFloat] {
            context.fillEllipse(in: CGRect(x: x - 6, y: 4, width: 12, height: 12))
        }
    case .globe:
        context.setLineWidth(7)
        context.strokeEllipse(in: CGRect(x: -32, y: -32, width: 64, height: 64))
        context.strokeEllipse(in: CGRect(x: -13, y: -32, width: 26, height: 64))
        strokeLines(context, width: 6, [[p(-32, 0), p(32, 0)], [p(-27, 16), p(27, 16)], [p(-27, -16), p(27, -16)]])
    case .database:
        context.setLineWidth(7)
        context.strokeEllipse(in: CGRect(x: -30, y: 16, width: 60, height: 22))
        context.move(to: p(-30, 27))
        context.addLine(to: p(-30, -23))
        context.addArc(tangent1End: p(-30, -36), tangent2End: p(0, -36), radius: 14)
        context.addQuadCurve(to: p(30, -23), control: p(30, -36))
        context.addLine(to: p(30, 27))
        context.strokePath()
        context.move(to: p(-30, 2))
        context.addQuadCurve(to: p(30, 2), control: p(0, -22))
        context.strokePath()
    case .terminal:
        strokeLines(context, width: 11, [[p(-28, 20), p(-6, 0), p(-28, -20)], [p(6, -22), p(30, -22)]])
    case .code:
        strokeLines(context, width: 9, [[p(-14, 22), p(-34, 0), p(-14, -22)], [p(14, 22), p(34, 0), p(14, -22)], [p(7, 30), p(-7, -30)]])
    case .search:
        context.setLineWidth(9)
        context.strokeEllipse(in: CGRect(x: -30, y: -6, width: 44, height: 44))
        strokeLines(context, width: 13, [[p(8, -8), p(28, -30)]])
    case .phone:
        // A phone with a prompt on its screen.
        let body = CGPath(roundedRect: CGRect(x: -22, y: -36, width: 44, height: 72), cornerWidth: 12, cornerHeight: 12, transform: nil)
        context.addPath(body)
        context.fillPath()
        context.setFillColor(accent)
        context.addPath(CGPath(roundedRect: CGRect(x: -15, y: -26, width: 30, height: 52), cornerWidth: 5, cornerHeight: 5, transform: nil))
        context.fillPath()
        context.setStrokeColor(white)
        strokeLines(context, width: 5, [[p(-9, 8), p(-1, 1), p(-9, -6)], [p(2, -8), p(10, -8)]])
        context.setFillColor(white)
        context.fill(CGRect(x: -6, y: 29, width: 12, height: 3))
    }
}

/// The two looks of the icon.
struct Palette {
    var ground: UInt32
    var visor: UInt32

    static let light = Palette(ground: 0x0B5563, visor: 0x0A2E36)
    static let dark = Palette(ground: 0x062A31, visor: 0x041A1F)
}

func drawIcon(in context: CGContext, detailed: Bool, palette: Palette) {
    // Full-bleed, opaque ground: iOS applies its own mask.
    context.setFillColor(color(palette.ground))
    context.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))

    context.saveGState()
    context.translateBy(x: center.x, y: canvas / 2)
    context.scaleBy(x: artScale, y: artScale)
    context.translateBy(x: -center.x, y: -center.y)

    // Wires: solid lines in each bubble's color, under the robot and the bubbles.
    for (index, bubble) in bubbles.enumerated() {
        context.setStrokeColor(color(bubble.color))
        context.setLineWidth(detailed ? 10 : 18)
        context.setLineCap(.round)
        context.move(to: center)
        context.addLine(to: bubbleCenter(index))
        context.strokePath()
    }

    for (index, bubble) in bubbles.enumerated() {
        let c = bubbleCenter(index)
        context.setFillColor(color(bubble.color))
        context.fillEllipse(in: CGRect(x: c.x - bubbleRadius, y: c.y - bubbleRadius, width: bubbleRadius * 2, height: bubbleRadius * 2))
        if detailed {
            context.saveGState()
            context.translateBy(x: c.x, y: c.y)
            drawGlyph(bubble.glyph, in: context, accent: color(bubble.color))
            context.restoreGState()
        }
    }

    drawRobot(in: context, palette: palette)
    context.restoreGState()
}

func drawRobot(in context: CGContext, palette: Palette) {
    let mint = color(0x5EEAD4)
    let metal = color(0xE4E8F4)
    let trim = color(0xAEB7D3)
    let head = CGRect(x: center.x - 132, y: center.y - 104, width: 264, height: 212)

    // Antenna: a stem and a ball in the top bubble's color.
    context.setFillColor(trim)
    context.fill(CGRect(x: center.x - 9, y: head.maxY - 10, width: 18, height: 64))
    let ball = CGPoint(x: center.x, y: head.maxY + 62)
    context.setFillColor(color(bubbles[0].color))
    context.fillEllipse(in: CGRect(x: ball.x - 24, y: ball.y - 24, width: 48, height: 48))

    // Ears.
    context.setFillColor(trim)
    for side in [-1, 1] as [CGFloat] {
        let ear = CGRect(x: center.x + side * (head.width / 2 + 8) - 22, y: center.y - 44, width: 44, height: 88)
        context.addPath(CGPath(roundedRect: ear, cornerWidth: 18, cornerHeight: 18, transform: nil))
        context.fillPath()
    }

    // Head and visor.
    context.setFillColor(metal)
    context.addPath(CGPath(roundedRect: head, cornerWidth: 64, cornerHeight: 64, transform: nil))
    context.fillPath()
    let visor = head.insetBy(dx: 30, dy: 32).offsetBy(dx: 0, dy: -4)
    context.setFillColor(color(palette.visor))
    context.addPath(CGPath(roundedRect: visor, cornerWidth: 44, cornerHeight: 44, transform: nil))
    context.fillPath()

    // The visor is a terminal: a prompt chevron and a block cursor.
    context.setStrokeColor(mint)
    context.setLineWidth(20)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    let x = visor.minX + 46
    context.addLines(between: [CGPoint(x: x, y: visor.midY + 34), CGPoint(x: x + 40, y: visor.midY), CGPoint(x: x, y: visor.midY - 34)])
    context.strokePath()
    context.setFillColor(mint)
    context.fill(CGRect(x: x + 66, y: visor.midY - 36, width: 56, height: 16))
    context.setFillColor(color(0xF08BAE))
    context.fill(CGRect(x: x + 132, y: visor.midY - 36, width: 18, height: 60))
}

/// Renders the icon without an alpha channel.
func render(size: Int, palette: Palette) -> CGImage {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.interpolationQuality = .high
    context.setShouldAntialias(true)
    context.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
    drawIcon(in: context, detailed: size > 64, palette: palette)
    return context.makeImage()!
}

func write(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}

let arguments = CommandLine.arguments.dropFirst()
if let output = arguments.first {
    try write(render(size: 1024, palette: .light), to: URL(fileURLWithPath: output))
    print("Wrote \(output)")
    exit(0)
}

let iconSet = URL(fileURLWithPath: "App/Resources/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
guard FileManager.default.fileExists(atPath: iconSet.path) else {
    FileHandle.standardError.write(Data("Run this from the repository root.\n".utf8))
    exit(1)
}
try write(render(size: 1024, palette: .light), to: iconSet.appendingPathComponent("AppIcon-1024.png"))
try write(render(size: 1024, palette: .dark), to: iconSet.appendingPathComponent("AppIcon-1024-dark.png"))
print("Wrote the light and dark icons to \(iconSet.path)")
