import Cocoa

let args = CommandLine.arguments
let outDir = args.count > 1 ? args[1] : "AppIcon.iconset"

try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func drawIcon(pixelSize: Int) -> Data? {
    let s = CGFloat(pixelSize)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let pad = s * 0.08
    let cardRect = NSRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let radius = cardRect.width * 0.225

    // Minimal matte black squircle matching Telemetry's aesthetic
    let bgPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
    NSColor(srgbRed: 0.07, green: 0.07, blue: 0.08, alpha: 1.0).setFill()
    bgPath.fill()

    // Subtle crisp edge
    NSColor(white: 1.0, alpha: 0.14).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.012)
    bgPath.stroke()

    // White circle with 3 centered equilateral-triangle cutout dots
    let circleSide = cardRect.width * 0.62
    let circleRect = NSRect(
        x: cardRect.midX - circleSide * 0.5,
        y: cardRect.midY - circleSide * 0.5,
        width: circleSide,
        height: circleSide
    )
    let cx = circleRect.midX
    let cy = circleRect.midY
    let R = circleSide * 0.5
    let triR = R * 0.44
    let dotR = R * 0.16
    let yOffset = -R * 0.04

    let pts: [NSPoint] = [
        NSPoint(x: cx, y: cy + triR + yOffset),
        NSPoint(x: cx - triR * 0.8660254, y: cy - triR * 0.5 + yOffset),
        NSPoint(x: cx + triR * 0.8660254, y: cy - triR * 0.5 + yOffset)
    ]

    let glyph = NSBezierPath(ovalIn: circleRect)
    for pt in pts {
        glyph.appendOval(in: NSRect(x: pt.x - dotR, y: pt.y - dotR, width: dotR * 2.0, height: dotR * 2.0))
    }
    glyph.windingRule = .evenOdd
    NSColor.white.setFill()
    glyph.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_256x256.png", 256),
    ("icon_512x512.png", 512)
]

for (name, px) in specs {
    if let data = drawIcon(pixelSize: px) {
        let url = URL(fileURLWithPath: outDir).appendingPathComponent(name)
        try data.write(to: url)
    }
}
