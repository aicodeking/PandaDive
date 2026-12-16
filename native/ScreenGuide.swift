import CoreImage
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

// One worker owns the current frame. Incoming samples replace a single waiting frame.
final class GuideInbox<Frame>: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Frame?
    private var running = false
    private var closed = false
    private var epoch = 0

    func offer(_ frame: Frame) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            pending = frame
            defer { running = true }
            return !running
        }
    }

    func take() -> (Frame, Int)? {
        lock.withLock {
            guard let frame = pending else { running = false; return nil }
            pending = nil
            return (frame, epoch)
        }
    }

    @discardableResult
    func invalidate(close: Bool = false) -> Int {
        lock.withLock {
            pending = nil
            closed = closed || close
            epoch += 1
            return epoch
        }
    }

    func accepts(_ ticket: Int) -> Bool {
        lock.withLock { !closed && epoch == ticket }
    }
}

struct GuidePreview {
    let jpeg: Data
    let summary: String

    static func make(_ image: CGImage, query: String,
                     select: @Sendable (String, [String]) -> Int?) throws -> GuidePreview {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { ($0.string, observation.boundingBox) }
        }
        let labels = lines.map { $0.0 }
        let scale = min(1, 1200 / CGFloat(image.width), 900 / CGFloat(image.height))
        let w = Int((CGFloat(image.width) * scale).rounded())
        let h = Int((CGFloat(image.height) * scale).rounded())
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
        var summary = "No matching text on the main display. Bring the control into view."
        if let i = select(query, labels), labels.indices.contains(i) {
            // Both Vision and the raw Quartz bitmap use a lower-left origin.
            let box = VNImageRectForNormalizedRect(lines[i].1, w, h)
            if bounds.contains(box), !box.isEmpty {
                let ring = box.insetBy(dx: -max(9, box.width * 0.22),
                                       dy: -max(9, box.height * 0.25))
                ctx.setStrokeColor(gray: 1, alpha: 1)
                ctx.setLineWidth(9)
                ctx.strokeEllipse(in: ring)
                ctx.setStrokeColor(red: 1, green: 0.08, blue: 0.2, alpha: 1)
                ctx.setLineWidth(5)
                ctx.strokeEllipse(in: ring)
                let side = box.midX < bounds.midX ? "left" : "right"
                let row = box.midY > bounds.midY ? "upper" : "lower"
                summary = "Look for “\(labels[i])” in the red ring (\(row) \(side))."
            }
        }
        let bytes = NSMutableData()
        guard let result = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.coderInvalidValue) }
        CGImageDestinationAddImage(dest, result, [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.coderInvalidValue) }
        return GuidePreview(jpeg: bytes as Data, summary: summary)
    }
}

private final class GuideOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let inbox = GuideInbox<CVPixelBuffer>()
    let samples = DispatchQueue(label: "PandaDive.samples")
    private let worker = DispatchQueue(label: "PandaDive.vision", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let query: String
    private let select: @Sendable (String, [String]) -> Int?
    private let update: @MainActor (Data, String) -> Void
    private let failed: @MainActor (GuideOutput) -> Void

    init(query: String, select: @escaping @Sendable (String, [String]) -> Int?,
         update: @escaping @MainActor (Data, String) -> Void,
         failed: @escaping @MainActor (GuideOutput) -> Void) {
        self.query = query
        self.select = select
        self.update = update
        self.failed = failed
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.failed(self) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        let status = (info?.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        if status == .idle { return } // unchanged display
        guard status == .complete, sample.isValid, sample.dataReadiness == .ready,
              let pixels = sample.imageBuffer else {
            publish(nil, ticket: inbox.invalidate())
            return
        }
        guard inbox.offer(pixels) else { return }
        worker.async {
            while let (pixels, ticket) = self.inbox.take() {
                autoreleasepool {
                    let frame = CIImage(cvPixelBuffer: pixels)
                    let preview = self.context.createCGImage(frame, from: frame.extent).flatMap {
                        try? GuidePreview.make($0, query: self.query, select: self.select)
                    }
                    self.publish(preview, ticket: ticket)
                }
            }
        }
    }

    private func publish(_ preview: GuidePreview?, ticket: Int) {
        DispatchQueue.main.async {
            guard self.inbox.accepts(ticket) else { return }
            self.update(preview?.jpeg ?? Data(), preview?.summary ?? "Waiting for a readable screen.")
        }
    }
}

@MainActor
final class ScreenGuide {
    private var stream: SCStream?
    private var output: GuideOutput?
    private var timeout: Task<Void, Never>?
    private var setup: Task<Void, Never>?

    func start(query: String, select: @escaping @Sendable (String, [String]) -> Int?,
               update: @escaping @MainActor (Data, String) -> Void,
               failure: @escaping @MainActor (String) -> Void) {
        cancel()
        let sink = GuideOutput(query: query, select: select, update: update) { [weak self] source in
            guard let self, self.output === source else { return }
            self.cancel()
            failure("Screen sharing stopped. Check Screen Recording access and try again.")
        }
        output = sink
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.output === sink else { return }
            self.cancel()
            failure("Screen guidance ended after one minute.")
        }
        setup = Task { [weak self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let self, self.output === sink else { return }
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
                      let app = content.applications.first(where: { $0.processID == ProcessInfo.processInfo.processIdentifier })
                else { throw CocoaError(.featureUnsupported) }
                let filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
                let config = SCStreamConfiguration()
                let scale = min(CGFloat(filter.pointPixelScale), 2560 / CGFloat(display.width))
                config.width = Int(CGFloat(display.width) * scale)
                config.height = Int(CGFloat(display.height) * scale)
                config.minimumFrameInterval = CMTime(value: 1, timescale: 3)
                config.queueDepth = 4
                config.showsCursor = false
                config.capturesAudio = false
                let capture = SCStream(filter: filter, configuration: config, delegate: sink)
                try capture.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.samples)
                self.stream = capture
                try await capture.startCapture()
                if self.output !== sink { try? await capture.stopCapture() }
            } catch {
                guard let self, self.output === sink else { return }
                self.cancel()
                failure("Couldn’t share the main display. Check Screen Recording access and try again.")
            }
        }
    }

    isolated deinit { cancel() }

    func cancel() {
        timeout?.cancel()
        setup?.cancel()
        output?.inbox.invalidate(close: true)
        output = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        timeout = nil
        setup = nil
    }
}
