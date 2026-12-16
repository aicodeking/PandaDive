import AppKit

// Draws the DMG window background (600x400 pt) at 1x and 2x: soft arrow from the app to Applications.
// Usage: swift dmg-background.swift <out-1x.png> <out-2x.png>. Icon centres must match make-dmg.sh (150,190 / 450,190, top-left origin).
let width = 600.0, height = 400.0
func render(scale: Double, to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    // rep.size is in points, so the context already maps points to pixels at `scale`.
    // Light vertical gradient.
    NSGradient(starting: NSColor(white: 0.985, alpha: 1), ending: NSColor(white: 0.93, alpha: 1))!
        .draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -90)
    // Arrow between icon centres (y flipped: top-left 190 -> bottom-left 210).
    let y = height - 190
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 238, y: y))
    arrow.curve(to: NSPoint(x: 352, y: y), controlPoint1: NSPoint(x: 270, y: y + 22), controlPoint2: NSPoint(x: 320, y: y + 22))
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    let tint = NSColor(white: 0.62, alpha: 1)
    tint.setStroke()
    arrow.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 340, y: y + 16))
    head.line(to: NSPoint(x: 362, y: y - 2))
    head.line(to: NSPoint(x: 336, y: y - 8))
    head.lineWidth = 5
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()
    // Caption.
    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let caption = NSAttributedString(string: "Drag PandaDive to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 17, weight: .medium),
        .foregroundColor: NSColor(white: 0.35, alpha: 1),
        .paragraphStyle: style,
    ])
    caption.draw(in: NSRect(x: 0, y: 52, width: width, height: 26))
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
render(scale: 1, to: CommandLine.arguments[1])
render(scale: 2, to: CommandLine.arguments[2])
