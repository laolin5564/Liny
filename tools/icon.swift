import AppKit

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

func rgb(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
        blue: CGFloat(value & 255) / 255, alpha: alpha)
}

func render(_ n: Int, _ name: String) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: rep)
    else { fatalError("无法创建图标画布") }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let scale = CGFloat(n) / 1024
    context.cgContext.scaleBy(x: scale, y: scale)
    let tile = NSBezierPath(roundedRect: NSMakeRect(99, 99, 826, 826), xRadius: 193, yRadius: 193)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -14 * scale)
    shadow.shadowBlurRadius = 24 * scale
    shadow.shadowColor = rgb(0x4B1D11, 0.32)
    shadow.set()
    rgb(0xB8401C).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [rgb(0xB84122), rgb(0xD95930), rgb(0xEF8453)])!.draw(in: tile, angle: 72)
    rgb(0xFFE9D5, 0.35).setStroke()
    tile.lineWidth = 4
    tile.stroke()

    // The foot of the L doubles as the cursor below the terminal prompt.
    let letter = NSBezierPath()
    letter.move(to: NSPoint(x: 334, y: 717))
    letter.line(to: NSPoint(x: 334, y: 440))
    letter.curve(to: NSPoint(x: 463, y: 311), controlPoint1: NSPoint(x: 334, y: 353),
                 controlPoint2: NSPoint(x: 376, y: 311))
    letter.line(to: NSPoint(x: 692, y: 311))
    letter.lineWidth = 118
    letter.lineCapStyle = .round

    let prompt = NSBezierPath()
    prompt.move(to: NSPoint(x: 555, y: 713))
    prompt.line(to: NSPoint(x: 694, y: 592))
    prompt.line(to: NSPoint(x: 555, y: 471))
    prompt.lineWidth = 92
    prompt.lineCapStyle = .round
    prompt.lineJoinStyle = .round

    let relief = NSShadow()
    relief.shadowOffset = NSSize(width: 0, height: -9 * scale)
    relief.shadowBlurRadius = 10 * scale
    relief.shadowColor = rgb(0x632609, 0.24)
    relief.set()
    rgb(0xFFF9F0).setStroke()
    letter.stroke()
    rgb(0xFFE4B0).setStroke()
    prompt.stroke()

    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    let output = destination.appendingPathComponent(name + ".png")
    try rep.representation(using: .png, properties: [:])!.write(to: output)
}

for size in [16, 32, 128, 256, 512] {
    try render(size, "icon_\(size)x\(size)")
    try render(size * 2, "icon_\(size)x\(size)@2x")
}
