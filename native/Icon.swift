import AppKit

// Render the same panda mark at each native icon size.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for points in [16, 32, 128, 256, 512] {
    for scale in [1,2] {
        let size = points * scale
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let ctx = NSGraphicsContext(bitmapImageRep: image)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let factor = CGFloat(size) / 100
        ctx.cgContext.scaleBy(x: factor, y: factor)
        let ink = NSColor(white: 0.055, alpha: 1)
        let deep = NSColor(white: 0.09, alpha: 1)
        let graphite = NSColor(white: 0.24, alpha: 1)
        let highlight = NSColor(white: 0.78, alpha: 1)
        let snow = NSColor(white: 0.97, alpha: 1)
        func ellipse(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ color: NSColor, _ radians: Double = 0) {
            let c = ctx.cgContext
            c.saveGState()
            c.translateBy(x: x, y: y)
            c.rotate(by: radians)
            c.setFillColor(color.cgColor)
            c.fillEllipse(in: CGRect(x: -w/2, y: -h/2, width: w, height: h))
            c.restoreGState()
        }
        let c = ctx.cgContext
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let tile = NSBezierPath(roundedRect: NSRect(x: 5, y: 5, width: 90, height: 90), xRadius: 21, yRadius: 21)
        tile.addClip()
        let glass = CGGradient(colorsSpace: space, colors: [graphite, deep, ink, graphite].map(\.cgColor) as CFArray,
                             locations: [0, 0.54, 0.8, 1])!
        let center = CGPoint(x: 36, y: 73)
        c.drawRadialGradient(glass, startCenter: center, startRadius: 0, endCenter: center,
                             endRadius: 77, options: .drawsAfterEndLocation)

        // Sweep two crests around the larger, menu-size panda.
        let surf = CGGradient(colorsSpace: space,
                              colors: [snow.withAlphaComponent(0.75).cgColor,
                                       highlight.withAlphaComponent(0.22).cgColor,
                                       highlight.withAlphaComponent(0).cgColor] as CFArray,
                              locations: [0, 0.54, 1])!
        for _ in 0..<2 {
            c.saveGState()
            c.move(to: CGPoint(x: 3, y: 20))
            c.addCurve(to: CGPoint(x: 78, y: 96), control1: CGPoint(x: 10, y: 78), control2: CGPoint(x: 20, y: 94))
            c.addCurve(to: CGPoint(x: 3, y: 20), control1: CGPoint(x: 34, y: 83), control2: CGPoint(x: 44, y: 50))
            c.clip()
            c.drawLinearGradient(surf, start: CGPoint(x: 14, y: 91), end: CGPoint(x: 52, y: 48),
                                 options: .drawsBeforeStartLocation)
            c.restoreGState()
            c.translateBy(x: 100, y: 100)
            c.scaleBy(x: -1, y: -1)
        }
        snow.withAlphaComponent(0.56).setStroke()
        tile.lineWidth = 2
        tile.stroke()
        for x in [28.0, 72.0] { ellipse(x, 67, 24, 24, ink) }
        ellipse(50, 47, 62, 51, ink)
        ellipse(50, 47, 59, 48, snow)
        for side in [-1.0, 1.0] {
            ellipse(50 + 14*side, 47, 14, 19, ink, 0.56*side)
            if size >= 32 { ellipse(50 + 13*side, 49, 4, 5, snow) }
        }
        ellipse(50, 36, 10, 7, ink)
        NSGraphicsContext.restoreGraphicsState()
        let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
    }
}
