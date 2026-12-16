import CoreText
import Foundation
import ImageIO

@main
struct ScreenTests {
    static func bitmap(_ width: Int, _ height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
    }

    static func fixture(_ point: CGPoint) -> CGImage {
        let ctx = bitmap(2000, 1200)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 2000, height: 1200))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        for (text, position) in [("Settings", point), ("Cancel", CGPoint(x: 800, y: 600))] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]))
            ctx.textPosition = position
            CTLineDraw(line, ctx)
        }
        return ctx.makeImage()!
    }

    // Read pixels from the encoded preview, with row zero at the top.
    static func redBounds(_ data: Data) -> CGRect {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        precondition(image.width == 1200 && image.height == 720)
        let ctx = bitmap(image.width, image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for y in 0..<image.height {
            for x in 0..<image.width {
                let i = (y * image.width + x) * 4
                if pixels[i] > 180 && pixels[i+1] < 100 && pixels[i+2] < 125 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
        return bounds
    }

    static func main() throws {
        let queue = GuideInbox<Int>()
        precondition(queue.offer(1))
        let (first, ticket) = queue.take()!
        precondition(first == 1 && !queue.offer(2) && !queue.offer(3))
        precondition(queue.take()?.0 == 3 && queue.take() == nil)
        precondition(queue.offer(4))
        print("PASS latest pending frame and worker restart")
        let clear = queue.invalidate()
        precondition(!queue.accepts(ticket) && queue.accepts(clear) && queue.take() == nil)
        precondition(queue.offer(5))
        let late = queue.take()!.1
        queue.invalidate(close: true)
        precondition(!queue.accepts(late) && !queue.offer(6) && queue.take() == nil)
        print("PASS invalidation, cancellation and late results")
        for point in [CGPoint(x: 220, y: 920), CGPoint(x: 1400, y: 180)] {
            let preview = try GuidePreview.make(fixture(point), query: "Settings") { query, labels in
                labels.firstIndex { $0.localizedCaseInsensitiveContains(query) }
            }
            let ring = redBounds(preview.jpeg)
            precondition(abs(ring.midX - (point.x + 140) * 0.6) < 18 &&
                         abs(ring.midY - (1200 - point.y - 24) * 0.6) < 12 &&
                         ring.width > 160 && ring.height > 32,
                         "Unexpected ring \(ring) for \(preview.summary)")
            precondition(preview.summary.contains(point.x < 1000 ? "upper left" : "lower right"))
            print("PASS Vision and downscaled marker at \(point)")
        }
        let miss = try GuidePreview.make(fixture(.init(x: 220, y: 920)), query: "Absent") { _, _ in nil }
        precondition(redBounds(miss.jpeg).isNull && miss.summary.contains("No matching"))
        print("PASS miss clears marker")
        print("5 passed, 0 failed, 0 skipped")
    }
}
