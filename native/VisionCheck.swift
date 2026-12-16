import AppKit

// Only synthetic pixels, never SCShareableContent. Measure from image availability
// to an annotated preview. This excludes display latency, capture and OS input.
@main
enum VisionCheck {
    static let tasks = [
        ["Keyframes", "Transitions", "Trim Clip", "Speed", "Export Movie", "Inspector", "Playback", "Audio Mixer"],
        ["Data Import", "Statistics", "Forecast", "Pivot Table", "Format Cells", "Charts", "Sort Ascending", "Duplicate Sheet"],
        ["Contributors", "Pull Requests", "Discussions", "Notifications", "Review Changes", "Milestones", "Issues", "Branches"],
        ["Delivery", "Fuel Usage", "Itinerary", "Forecast", "Elevation", "Departures", "Arrivals", "Timetable"]
    ]
    static func bitmap() -> CGContext {
        CGContext(data: nil, width: 1200, height: 780, bitsPerComponent: 8, bytesPerRow: 4800,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
    }

    static func fixture(_ names: [String], dark: Bool) -> (CGImage, [CGRect]) {
        let ctx = bitmap()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let text = dark ? NSColor.white : NSColor.black
        ctx.setFillColor(gray: dark ? 0.12 : 0.92, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 780))
        var boxes = [CGRect]()
        for (i, label) in names.enumerated() {
            let p = dark ? (i * 3 + 1) % 8 : i
            let cols = dark ? 4 : 2
            let w = 1120 / cols
            let box = CGRect(x: 52 + (p % cols) * w, y: 56 + (p / cols) * (dark ? 360 : 174),
                             width: w - 26, height: dark ? 252 : 100)
            ctx.setFillColor(gray: dark ? 0.21 : 1, alpha: 1)
            NSBezierPath(roundedRect: box, xRadius: 14, yRadius: 14).fill()
            let title = NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: dark ? 21 : 24, weight: dark ? .medium : .regular),
                .foregroundColor: text])
            title.draw(at: NSPoint(x: box.midX - title.size().width/2, y: box.midY - title.size().height/2))
            boxes.append(box)
        }
        return (ctx.makeImage()!, boxes)
    }

    static func marker(_ jpeg: Data) -> CGPoint? {
        let src = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        let ctx = bitmap()
        ctx.draw(CGImageSourceCreateImageAtIndex(src, 0, nil)!, in: CGRect(x: 0, y: 0, width: 1200, height: 780))
        let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var x = 0, y = 0, n = 0
        for row in 0..<780 {
            for col in 0..<1200 {
                let offset = row * 4800 + col * 4
                if pixels[offset] > 180 && pixels[offset+1] < 110 && pixels[offset+2] < 135 {
                    n += 1; x += col; y += row
                }
            }
        }
        return n > 0 ? CGPoint(x: x/n, y: 779-y/n) : nil
    }

    static func main() async throws {
        // The live picker runs off the main thread, including semantic fallback.
        try await Task.detached(priority: .userInitiated) { try evaluate() }.value
    }

    static func evaluate() throws {
        let model = try ControlRanker(weights: Data(contentsOf: URL(fileURLWithPath: "control_weights.json")))
        let hybrid = CommandLine.arguments.contains("--hybrid")
        let picker = hybrid ? SemanticPicker(ranker: model) : nil
        print(hybrid ? "Semantic fallback enabled" : "Fast label model only")
        var hits = 0, wrong = 0, abstained = 0, missing = 0
        var ms = [Double]()
        for names in tasks {
            for dark in [true, false] {
                let (image, boxes) = fixture(names, dark: dark)
                for (i, label) in (names + ["Activity Log", "Rotate Left"]).enumerated() {
                    try autoreleasepool {
                        let start = DispatchTime.now().uptimeNanoseconds
                        let preview = try GuidePreview.make(image, query: "Find \(label)") { query, labels in
                            if let picker { return picker.select(query: query, labels: labels) }
                            return model.select(query: query, labels: labels)
                        }
                        ms.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                        if let point = marker(preview.jpeg) {
                            if boxes.indices.contains(i) && boxes[i].contains(point) { hits += 1 }
                            else { wrong += 1 }
                        } else if i >= names.count { abstained += 1 }
                        else { missing += 1; print("Missed \(label), dark=\(dark)") }
                    }
                }
            }
        }
        ms.sort()
        print("8 synthetic images, 64 label requests and 16 absent controls, offline Vision + ranker + image encoding")
        print("hits=\(hits) wrong=\(wrong) missed=\(missing) correctAbstain=\(abstained)")
        print(String(format: "preview p50=%.1f ms p95=%.1f ms", ms[39], ms[75]))
        guard hits >= 56, wrong == 0, abstained == 16 else { exit(1) }
    }
}
