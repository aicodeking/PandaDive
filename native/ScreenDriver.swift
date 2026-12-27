import AppKit
import Carbon.HIToolbox
import ApplicationServices
import CoreGraphics
import CoreMedia
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

enum ScreenGuard {
    static func screenPoint(nx: Double, ny: Double, originX: Double, originY: Double,
                            width: Int, height: Int) -> CGPoint? {
        guard nx.isFinite, ny.isFinite, originX.isFinite, originY.isFinite,
              (0...1).contains(nx), (0...1).contains(ny), width > 0, height > 0 else { return nil }
        return CGPoint(x: originX + nx * Double(width), y: originY + ny * Double(height))
    }

    static func jpegSize(_ image: CGImage, maxWidth: Int = 1280, maxHeight: Int = 960) -> (Int, Int) {
        let scale = min(1, CGFloat(maxWidth) / CGFloat(image.width),
                        CGFloat(maxHeight) / CGFloat(image.height))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        return (width, height)
    }

    static func encodeJPEG(_ image: CGImage, maxWidth: Int, maxHeight: Int, quality: CGFloat) -> Data? {
        guard maxWidth > 0, maxHeight > 0, (0...1).contains(quality) else { return nil }
        let (width, height) = jpegSize(image, maxWidth: maxWidth, maxHeight: maxHeight)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let scaled = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(
                data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled,
                                   [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // ANSI virtual key codes. Literal text uses Unicode events instead of physical keys.
    private static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "\u{60}": 50, "backspace": 51, "escape": 53,
        "home": 115, "pageup": 116, "end": 119, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126, "forwarddelete": 117,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]

    static func keyEvent(modifiers: [String], key: String) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        guard let combo = VisionKeyValidator.normalizeCombo(modifiers + [key]),
              let code = keyCodes[combo.key], let flags = flags(combo.modifiers) else { return nil }
        return (code, flags)
    }

    /// Event flags for canonical modifier names; nil if any is unknown.
    static func flags(_ modifiers: [String]) -> CGEventFlags? {
        var flags: CGEventFlags = []
        for modifier in modifiers {
            switch modifier {
            case "cmd": flags.insert(.maskCommand)
            case "ctrl": flags.insert(.maskControl)
            case "opt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: return nil
            }
        }
        return flags
    }

    enum TypeSegment: Equatable {
        case text([[UniChar]])
        case lineBreak
        case tab
    }

    // Multi-line text types line by line with Shift+Return between lines, so chat and post
    // composers insert a break instead of sending. \r\n counts once; other control characters
    // are dropped rather than failing the run.
    static func typeSegments(_ text: String) throws -> [TypeSegment] {
        let invalid = VisionFailure.message("The text to type was empty or too long.")
        guard text.utf16.count <= 1024 else { throw invalid }
        var segments: [TypeSegment] = []
        var line = String.UnicodeScalarView()
        func flush() {
            if !line.isEmpty { segments.append(.text(unicodeChunks(line))) }
            line = String.UnicodeScalarView()
        }
        var afterCR = false
        for scalar in text.unicodeScalars {
            let skip = afterCR && scalar == "\n"
            afterCR = scalar == "\r"
            if skip { continue }
            if scalar == "\t" {
                flush()
                segments.append(.tab)
            } else if CharacterSet.newlines.contains(scalar) {
                flush()
                segments.append(.lineBreak)
            } else if scalar.properties.generalCategory != .control {
                line.append(scalar)
            }
        }
        flush()
        guard !segments.isEmpty else { throw invalid }
        return segments
    }

    static func unicodeChunks(_ text: String.UnicodeScalarView) -> [[UniChar]] {
        // Break only between scalars so a surrogate pair never spans two events.
        var chunks: [[UniChar]] = []
        var chunk: [UniChar] = []
        for scalar in text {
            if chunk.count + scalar.utf16.count > 20 {
                chunks.append(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(contentsOf: scalar.utf16)
        }
        chunks.append(chunk)
        return chunks
    }

    static func resolveAppURL(named name: String, candidates: [URL]) -> URL? {
        resolveAppURL(named: name, candidates: candidates, displayNames: [:])
    }

    // The caller supplies Finder display names so matching needs no filesystem access.
    static func resolveAppURL(named name: String, candidates: [URL], displayNames: [URL: String]) -> URL? {
        guard (1...120).contains(name.count), !name.trimmingCharacters(in: .whitespaces).isEmpty,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
        else { return nil }
        var match: URL?
        for url in candidates where url.isFileURL && url.pathExtension.lowercased() == "app" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard stem.caseInsensitiveCompare(name) == .orderedSame ||
                (displayNames[url] ?? url.lastPathComponent).caseInsensitiveCompare(name) == .orderedSame
            else { continue }
            // Running and installed URLs can differ only by a trailing directory slash.
            if let match {
                guard match.path == url.path else { return nil }
            } else {
                match = url
            }
        }
        return match
    }

    static func inputIdle(flags: CGEventFlags, pressedMouseButtons: Int) -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        return flags.intersection(modifiers).isEmpty && pressedMouseButtons == 0
    }

    static func wheelDelta(dy: Int) -> Int32 {
        // The model uses positive dy for down. Quartz wheel1 is positive for up.
        // Clamp before negation to handle even Int.min safely.
        -Int32(min(2000, max(-2000, dy)))
    }
}

// Persistent-capture building blocks. They hold no ScreenCaptureKit state, so tests drive them directly.
extension ScreenGuard {
    static let signatureSize = (width: 32, height: 18)

    /// A tiny grayscale thumbnail for cheap frame-to-frame change detection.
    static func signature(_ image: CGImage) -> [UInt8]? {
        let (width, height) = signatureSize
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? pixels : nil
    }

    /// The largest per-cell change, so a small popup or caret counts as much as a page change.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return 255 }
        return zip(a, b).reduce(0) { max($0, abs(Int($1.0) - Int($1.1))) }
    }
}

struct StreamFrame: @unchecked Sendable {
    let image: CGImage
    let time: Double // host-clock seconds, the clock of ScreenCaptureKit presentation timestamps
    let signature: [UInt8]
}

/// Holds only the newest complete frame. ScreenCaptureKit writes it on its queue; the driver reads it.
final class FrameCache: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "app.pandadive.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var frame: StreamFrame?
    private var stopped = false
    private var handler: LiveFrameTap.Handler?
    private var lastForward = -Double.infinity // sample queue only

    private let privacy: ScreenFramePrivacy
    private var previousMasks: [CGRect] // sample queue only
    private var transitions: [(until: Double, regions: [CGRect])] = []

    init(privacy: ScreenFramePrivacy) throws {
        self.privacy = privacy
        previousMasks = privacy.masks(try privacy.snapshot())
    }

    func setHandler(_ handler: LiveFrameTap.Handler?) {
        lock.withLock { self.handler = handler }
    }

    var newest: StreamFrame? { lock.withLock { frame } }
    var failed: Bool { lock.withLock { stopped } }

    func newest(after time: Double) -> StreamFrame? {
        lock.withLock { frame.flatMap { $0.time > time ? $0 : nil } }
    }

    func store(_ next: StreamFrame) {
        lock.withLock { if next.time > frame?.time ?? -.infinity { frame = next } }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.withLock { stopped = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Idle, blank and suspended frames carry no new pixels.
        guard type == .screen, buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard let image else { return }
        // Presentation times use the host clock. Fall back to arrival time if one ever looks implausible.
        let arrived = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        let shown = buffer.presentationTimeStamp.seconds
        accept(image, time: (arrived - 1...arrived).contains(shown) ? shown : arrived, arrived: arrived)
    }

    func accept(_ raw: CGImage, time: Double, arrived: Double) {
        guard !failed else { return }
        let image: CGImage
        do {
            let current = privacy.masks(try privacy.snapshot())
            // Several frames predating a move/close can still be queued. Keep the
            // transition mask until the presentation clock passes that snapshot.
            transitions.removeAll { time > $0.until }
            if current != previousMasks {
                let span = ScreenFramePrivacy.transition(from: previousMasks, to: current)
                transitions.append((arrived, span))
                previousMasks = current
            }
            image = try privacy.masked(raw, regions: transitions.isEmpty ? current : transitions.flatMap(\.regions))
        } catch {
            // A missed snapshot breaks continuity. Drop the cache and force a fresh target.
            lock.withLock { stopped = true; frame = nil; handler = nil }
            return
        }
        guard let signature = ScreenGuard.signature(image) else { return }
        store(StreamFrame(image: image, time: time, signature: signature))
        guard arrived - lastForward >= 1.0 / 6, let forward = lock.withLock({ handler }) else { return }
        lastForward = arrived
        if let jpeg = ScreenGuard.encodeJPEG(image, maxWidth: 1280, maxHeight: 960, quality: MacScreenDriver.jpegQuality) {
            let (width, height) = ScreenGuard.jpegSize(image)
            forward(jpeg, width, height)
        }
    }
}

/// What the frontmost browser says about its page (accessibility load state).
enum PageState: Equatable, Sendable { case loading, loaded }

/// Decides when the screen has settled after an action: a frame newer than the action, then no
/// visible change for `window`, no sooner than `minimum` and no later than `maximum` after the action.
/// Page mode (opens, waits, browser navigations) also listens to the browser: while it reports loading the
/// wait holds; once it reports loaded after loading, the wait ends. A blank frame must hold still for
/// `blankWindow`, since a page that hasn't painted yet is perfectly still.
struct SettleDetector {
    static let minimum = 0.05, maximum = 0.35, window = 0.06, threshold = 12
    /// Opens and model waits: a page paints in bursts, so it must hold still longer before it counts as loaded.
    static let loadMinimum = 0.15, loadWindow = 0.25
    /// Page loads: capped at 5 s, then the newest frame is taken anyway.
    static let pageMaximum = 5.0, pageWindow = 0.5, blankWindow = 1.5, paintDelay = 0.1

    let actionTime: Double
    let minimum: Double
    private(set) var maximum, window: Double
    private(set) var page: Bool
    private(set) var outcome: SettleOutcome?
    private var previous: StreamFrame?
    private var stableSince = -Double.infinity
    private var sawLoading = false
    private var loadedAt: Double?

    init(actionTime: Double, minimum: Double = Self.minimum, maximum: Double = Self.maximum,
         window: Double = Self.window, page: Bool = false) {
        self.actionTime = actionTime
        self.minimum = minimum
        self.maximum = maximum
        self.window = window
        self.page = page
    }

    mutating func settled(_ frame: StreamFrame, now: Double, page state: PageState? = nil) -> Bool {
        check(frame, now: now, page: state) != nil
    }

    /// nil while still waiting; how it ended otherwise. `state` is the browser's report, nil when unknown.
    mutating func check(_ frame: StreamFrame?, now: Double, page state: PageState?) -> SettleOutcome? {
        if let frame {
            if frame.time != previous?.time,
               previous.map({ ScreenGuard.difference($0.signature, frame.signature) > Self.threshold }) ?? true {
                stableSince = now
            }
            previous = frame
        }
        if state == .loading, !sawLoading {
            sawLoading = true
            // A click or key that started a navigation: wait for the page like an open does.
            if !page { (page, maximum, window) = (true, max(maximum, Self.pageMaximum), Self.pageWindow) }
        }
        outcome = now - actionTime >= maximum ? .timeout : ready(frame, now: now, state: state)
        return outcome
    }

    private mutating func ready(_ frame: StreamFrame?, now: Double, state: PageState?) -> SettleOutcome? {
        switch state {
        case .loading:
            return nil
        case .loaded where sawLoading:
            let loaded = loadedAt ?? now
            loadedAt = loaded
            return now - loaded >= Self.paintDelay && now - stableSince >= Self.window ? .loaded : nil
        default: // unknown, or "loaded" before any load began (the old page): the screen decides
            guard let frame, frame.time > actionTime, now - actionTime >= minimum else { return nil }
            let needed = page && Self.blank(frame.signature) ? Self.blankWindow : window
            return now - stableSince >= needed ? .stillness : nil
        }
    }

    /// Mostly one flat tone, like an unpainted page: 60% of cells within ±6 of one value.
    /// ponytail: whole-screen heuristic; a sparse loaded page (a search home page) also counts and costs ~1 s more.
    static func blank(_ signature: [UInt8]) -> Bool {
        guard !signature.isEmpty else { return false }
        var counts = [Int](repeating: 0, count: 256)
        for value in signature { counts[Int(value)] += 1 }
        let widest = (0..<256).map { counts[max(0, $0 - 6)...min(255, $0 + 6)].reduce(0, +) }.max() ?? 0
        return Double(widest) >= Double(signature.count) * 0.6
    }

    /// Polls until settled. Returns true when it settled, false at `maximum` (no frame, no change, still
    /// changing or still loading); `outcome` says how. `sleep` must check cancellation.
    /// Runs on the caller's actor, so closures over main-actor state stay on the main actor.
    mutating func wait(isolation: isolated (any Actor)? = #isolation, newest: () -> StreamFrame?, now: () -> Double,
                       page: () -> PageState? = { nil }, sleep: () async throws -> Void) async throws -> Bool {
        while true {
            if let outcome = check(newest(), now: now(), page: page()) { return outcome != .timeout }
            try await sleep()
        }
    }
}

/// Streams first, restarts the stream once after an error, then uses one-shot screenshots.
@MainActor final class StreamFallback {
    private(set) var failures = 0
    var onFailure: () -> Void = {}

    func image<T>(stream: () async throws -> T, oneShot: () async throws -> T) async throws -> T {
        while failures < 2 {
            do {
                return try await stream()
            } catch let error as CancellationError {
                throw error
            } catch {
                failures += 1
                onFailure()
            }
        }
        return try await oneShot()
    }
}

/// What a capture targets: one display, minus this app's own windows.
final class CaptureTarget {
    let filter: SCContentFilter
    let displayID: CGDirectDisplayID
    let bounds: CGRect
    let ownWindows: Set<CGWindowID>? // nil when the filter excludes this whole app

    let privacy: ScreenFramePrivacy
    let included: Set<pid_t>?

    init(filter: SCContentFilter, displayID: CGDirectDisplayID, bounds: CGRect, ownWindows: Set<CGWindowID>?,
         privacy: ScreenFramePrivacy, included: Set<pid_t>?) {
        self.privacy = privacy
        self.included = included
        self.filter = filter
        self.displayID = displayID
        self.bounds = bounds
        self.ownWindows = ownWindows
    }
}

private final class LiveStream {
    static let maxEdge = 1920.0

    let target: CaptureTarget
    let cache: FrameCache
    private let stream: SCStream

    init(_ target: CaptureTarget) throws {
        self.target = target
        cache = try FrameCache(privacy: target.privacy)
        let config = SCStreamConfiguration()
        let scale = min(1, Self.maxEdge / max(target.bounds.width, target.bounds.height))
        config.width = Int(target.bounds.width * scale)
        config.height = Int(target.bounds.height * scale)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 5
        config.showsCursor = false
        stream = SCStream(filter: target.filter, configuration: config, delegate: cache)
        try stream.addStreamOutput(cache, type: .screen, sampleHandlerQueue: cache.queue)
    }

    func start() async throws { try await stream.startCapture() }

    deinit { stream.stopCapture { _ in } }
}

enum MacPermissions {
    static func requestScreen() { _ = CGRequestScreenCaptureAccess() }
    static func requestAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

/// Reads the frontmost browser's page load state from its accessibility tree (AXWebArea AXLoaded / AXElementBusy).
@MainActor enum BrowserPage {
    static let bundleIDs: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.canary",
        "company.thebrowser.Browser", "company.thebrowser.dia", "com.microsoft.edgemac", "com.brave.Browser"]
    static let searchLimit = 300, researchInterval = 0.5

    /// A probe for one wait, or nil when the front app isn't a known browser or Accessibility is off.
    /// It caches the web area and searches again at most every 0.5 s when it has none.
    static func probe() -> (() -> PageState?)? {
        guard AXIsProcessTrusted(), frontmostBrowser() != nil else { return nil }
        var area: AXUIElement?
        var searched = -Double.infinity
        return {
            let time = ProcessInfo.processInfo.systemUptime
            if area == nil, time - searched >= researchInterval {
                searched = time
                area = frontmostBrowser().flatMap(webArea)
            }
            guard let found = area else { return nil }
            let busy = read(found, "AXElementBusy") as? Bool, loaded = read(found, "AXLoaded") as? Bool
            if busy == nil, loaded == nil, read(found, kAXRoleAttribute) as? String != "AXWebArea" { area = nil }
            return state(busy: busy, loaded: loaded)
        }
    }

    static func state(busy: Bool?, loaded: Bool?) -> PageState? {
        if busy == true || loaded == false { return .loading }
        if loaded == true || busy == false { return .loaded }
        return nil
    }

    private static func frontmostBrowser() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              bundleIDs.contains(app.bundleIdentifier ?? "") else { return nil }
        return app.processIdentifier
    }

    static func read(_ element: AXUIElement, _ key: String, timeout: Float = 0.1) -> CFTypeRef? {
        guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success else { return nil }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// The page's top web area: up from the focused element when focus is in the page, else a bounded search.
    private static func webArea(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var top: AXUIElement?
        var node = element(read(app, kAXFocusedUIElementAttribute))
        for _ in 0..<40 {
            guard let current = node else { break }
            if read(current, kAXRoleAttribute) as? String == "AXWebArea" { top = current }
            node = element(read(current, kAXParentAttribute))
        }
        if let top { return top }
        var queue = [element(read(app, kAXFocusedWindowAttribute))].compactMap { $0 }
        var index = 0
        while index < queue.count, index < searchLimit {
            let current = queue[index]
            index += 1
            if read(current, kAXRoleAttribute) as? String == "AXWebArea" { return current }
            let children = read(current, kAXChildrenAttribute) as? [AXUIElement] ?? []
            queue += children.prefix(max(0, searchLimit - queue.count))
        }
        return nil
    }
}

/// Identity and labels only. Never request a field value, selection or surrounding text.
struct InputTarget: Equatable {
    var id: AnyHashable?
    var secure = false
    var labels: [String] = []
    var defaultButton: AnyHashable?

    // One budget for the hit test and all attributes, including parent buttons and Return's default.
    static let budget = 0.012

    @MainActor static func inspect(pid: pid_t?, point: CGPoint?, pressingReturn: Bool) -> InputTarget {
        var target = InputTarget(secure: point == nil && IsSecureEventInputEnabled())
        guard let pid else { return target }
        let app = AXUIElementCreateApplication(pid)
        let end = ProcessInfo.processInfo.systemUptime + budget
        func remaining() -> Float { Float(end - ProcessInfo.processInfo.systemUptime) }
        func child(_ node: AXUIElement, _ key: String) -> AXUIElement? {
            BrowserPage.element(BrowserPage.read(node, key, timeout: remaining()))
        }
        var node: AXUIElement?
        if let point {
            let timeout = remaining()
            guard timeout > 0, AXUIElementSetMessagingTimeout(app, timeout) == .success,
                  AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &node) == .success
            else { return target }
        } else {
            node = child(app, kAXFocusedUIElementAttribute)
        }
        // A browser may return the text or icon inside a button. Walk only a short parent chain.
        let keys = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent", kAXParentAttribute,
                    kAXTitleUIElementAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                    kAXPlaceholderValueAttribute, "AXLabel"]
        func inspectNode(_ element: AXUIElement) -> (String?, AXUIElement?) {
            var raw: CFArray?
            let timeout = remaining()
            guard timeout > 0, AXUIElementSetMessagingTimeout(element, timeout) == .success,
                  AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == keys.count else { return (nil, nil) }
            let role = values[0] as? String
            if role == kAXSecureTextFieldSubrole || values[1] as? String == kAXSecureTextFieldSubrole ||
                values[2] as? Bool == true { target.secure = true }
            target.labels += values.dropFirst(5).compactMap { $0 as? String }
            if let label = BrowserPage.element(values[4]),
               let title = BrowserPage.read(label, kAXTitleAttribute, timeout: remaining()) as? String {
                target.labels.append(title)
            }
            return (role, BrowserPage.element(values[3]))
        }
        if let node {
            target.id = node
            var current = node
            for _ in 0..<3 {
                let (role, parent) = inspectNode(current)
                guard point != nil, let parent, let role,
                      ["AXStaticText", "AXImage", "AXGroup"].contains(role) else { break }
                current = parent
                target.id = current
            }
        }
        if pressingReturn, let window = child(app, kAXFocusedWindowAttribute),
           let button = child(window, kAXDefaultButtonAttribute) {
            target.defaultButton = button
            _ = inspectNode(button)
        }
        return target
    }
}

@MainActor final class MacScreenDriver: ScreenDriver, SettleReporting {
    var onClick: (CGPoint) -> Void = { _ in }
    private let inputIdle: () -> Bool
    let dispatch: (CGEvent, CGEvent?) -> Void
    // A private-state source keeps our synthetic modifiers out of the state the idle guard reads.
    let source = CGEventSource(stateID: .privateState)

    let privacy: ScreenPrivacySource
    var isLocal = false {
        didSet { if isLocal != oldValue { cancel() } }
    }

    convenience init(local: Bool = false) {
        self.init(privacy: ScreenPrivacySource(), inputIdle: {
            ScreenGuard.inputIdle(flags: CGEventSource.flagsState(.hidSystemState),
                                  pressedMouseButtons: NSEvent.pressedMouseButtons)
        }, dispatch: { event, release in
            // Never suspend or fail between down and up, even if cancellation arrives.
            event.post(tap: .cghidEventTap)
            release?.post(tap: .cghidEventTap)
        })
        isLocal = local
        pageProbe = BrowserPage.probe
        inputTarget = InputTarget.inspect
    }

    init(privacy: ScreenPrivacySource, inputIdle: @escaping () -> Bool,
         dispatch: @escaping (CGEvent, CGEvent?) -> Void) {
        self.privacy = privacy
        self.inputIdle = inputIdle
        self.dispatch = dispatch
        fallback.onFailure = { [weak self] in self?.live = nil }
    }

    // Injected drivers never consult the live Accessibility tree.
    var inputTarget: (pid_t?, CGPoint?, Bool) -> InputTarget = { _, _, _ in InputTarget() }
    var approvedInput: InputReview.Approval?
    // Retain only an identity, never a field value. A pause drops approvals but needn't move focus.
    var sensitiveFocus: (pid: pid_t?, id: AnyHashable?)?

    private var promptedScreen = false
    private var promptedAccessibility = false
    var sleepUntil: (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }
    var preflightScreen: () -> Bool = CGPreflightScreenCaptureAccess
    var requestScreen: () -> Void = MacPermissions.requestScreen
    var preflightAccessibility: () -> Bool = AXIsProcessTrusted
    var requestAccessibility: () -> Void = MacPermissions.requestAccessibility
    var loadContent: () async throws -> SCShareableContent = {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// Host-clock seconds, comparable with stream frame timestamps.
    var now: () -> Double = { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    /// Off: every capture is a one-shot screenshot after a fixed settle (the pre-stream behavior).
    var streaming = true
    private var live: LiveStream? {
        didSet {
            oldValue?.cache.setHandler(nil)
            live?.cache.setHandler(onLiveFrame)
        }
    }
    var onLiveFrame: LiveFrameTap.Handler? {
        didSet { live?.cache.setHandler(onLiveFrame) }
    }
    private weak var attachedTap: LiveFrameTap?
    private let fallback = StreamFallback()
    private var lastActionTime = -Double.infinity
    /// A page-load probe for the frontmost browser, nil when it isn't one. Off unless set (tests stay offline).
    var pageProbe: () -> (() -> PageState?)? = { nil }
    private var settleNote: SettleNote?

    func takeSettle() -> SettleNote? {
        defer { settleNote = nil }
        return settleNote
    }

    private func note(_ outcome: SettleOutcome, since start: Double) {
        settleNote = SettleNote(outcome: outcome, ms: Int(((now() - start) * 1000).rounded()))
    }

    private var generation = UUID()

    func cancel() {
        generation = UUID()
        approvedInput = nil
        live = nil
    }

    func check(_ token: UUID) throws {
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
    }

    func pause(_ duration: Duration, token: UUID) async throws {
        let deadline = ContinuousClock.now + duration
        try check(token)
        while ContinuousClock.now < deadline {
            let slice = min(deadline, .now + .milliseconds(25))
            try await sleepUntil(slice)
            try check(token)
            if slice == deadline { return }
        }
    }

    func capture() async throws -> VisionObservation {
        let token = generation
        try check(token)
        guard preflightScreen() else {
            if !promptedScreen {
                promptedScreen = true
                requestScreen()
            }
            throw VisionFailure.screenRecording
        }
        do {
            return try await captureScreen(token)
        } catch SCStreamError.userDeclined {
            throw VisionFailure.screenRecording
        }
    }

    private func captureScreen(_ token: UUID) async throws -> VisionObservation {
        if let tap = LiveFrameTap.current, attachedTap !== tap {
            attachedTap = tap
            onLiveFrame = tap.forward
            tap.detach = { [weak self, weak tap] in
                guard let self, attachedTap === tap else { return }
                onLiveFrame = nil
                attachedTap = nil
            }
        }
        let target = try await currentTarget(token)
        let (image, before) = streaming
            ? try await fallback.image(stream: {
                // The cache already covered all earlier masks.
                (try await streamFrame(target, token: token), [CGRect]())
            }, oneShot: { try await screenshot(target, token: token) })
            : try await screenshot(target, token: token)
        try check(token)
        let result = try observation(image, privacy: target.privacy, before: before)
        try check(token)
        return result
    }

    // Recheck on delivery too: a settled/confirmation frame may have waited in the cache.
    func observation(_ raw: CGImage, privacy: ScreenFramePrivacy, before: [CGRect] = []) throws -> VisionObservation {
        let bounds = privacy.bounds
        let app = privacy.source.frontmost()
        let list = try privacy.snapshot()
        let metadata = list.metadata(app, on: bounds)
        let regions = ScreenFramePrivacy.transition(from: before, to: privacy.masks(list))
        let image = try privacy.masked(raw, regions: regions)
        guard let jpeg = ScreenGuard.encodeJPEG(image, maxWidth: 1280, maxHeight: 960, quality: Self.jpegQuality),
              let thumbnail = onLiveFrame != nil ? Data() : ScreenGuard.encodeJPEG(image, maxWidth: 384, maxHeight: 288, quality: 0.75)
        else { throw VisionFailure.message("Couldn’t encode the screenshot.") }
        let (width, height) = ScreenGuard.jpegSize(image)
        return VisionObservation(imageJPEG: jpeg, thumbnailJPEG: thumbnail,
                                 screenWidth: Int(bounds.width), screenHeight: Int(bounds.height),
                                 displayOriginX: bounds.minX, displayOriginY: bounds.minY,
                                 activeApp: metadata.app, windowTitle: metadata.title,
                                 jpegWidth: width, jpegHeight: height)
    }

    // CGEvent and CGDisplayBounds use global, top-left coordinates in points,
    // independent of the screenshot's pixel density and the JPEG dimensions.
    private static func cursorDisplay() -> CGDirectDisplayID? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count == 1 else { return nil }
        return display
    }

    private static func ownWindowIDs() -> Set<CGWindowID> {
        let pid = ProcessInfo.processInfo.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(windows.compactMap {
            $0[kCGWindowOwnerPID as String] as? pid_t == pid ? $0[kCGWindowNumber as String] as? CGWindowID : nil
        })
    }

    // Reuse the running stream's target while the display and own-window exclusions still hold.
    private func currentTarget(_ token: UUID) async throws -> CaptureTarget {
        let hovered = Self.cursorDisplay()
        let policy = privacy.policy().effective(local: isLocal)
        if let target = live?.target, target.privacy.policy == policy,
           target.included.map({ ids in
               !NSWorkspace.shared.runningApplications.contains {
                   $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                   !policy.blocks($0.bundleIdentifier) && !ids.contains($0.processIdentifier)
               }
           }) ?? true, target.displayID == (hovered ?? CGMainDisplayID()),
           CGDisplayBounds(target.displayID) == target.bounds,
           target.ownWindows == nil || target.ownWindows == Self.ownWindowIDs() {
            return target
        }
        live = nil
        let content = try await loadContent()
        try check(token)
        guard let display = content.displays.first(where: { $0.displayID == hovered })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
        else { throw VisionFailure.message("No screen is available to capture.") }
        let bounds = CGDisplayBounds(display.displayID)
        guard !bounds.isEmpty else { throw VisionFailure.message("The selected screen is unavailable.") }
        let pid = ProcessInfo.processInfo.processIdentifier
        let filter: SCContentFilter
        var excluded = Set<pid_t>()
        var included: Set<pid_t>?
        var ownWindows: Set<CGWindowID>?
        if policy.onlySelected {
            let apps = content.applications.filter { $0.processID != pid && !policy.blocks($0.bundleIdentifier) }
            let ids = Set(apps.map(\.processID))
            included = ids
            // These windows aren't in the composition. Masking their rectangles again
            // would also hide allowed apps in front of them.
            excluded = Set(content.applications.map(\.processID)).subtracting(ids)
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        } else {
            let apps = content.applications.filter { $0.processID == pid || policy.blocks($0.bundleIdentifier) }
            excluded = Set(apps.map(\.processID))
            // Exceptions to an excluded app would re-include its windows.
            let own = excluded.contains(pid) ? [] : content.windows.filter { $0.owningApplication?.processID == pid }
            if !excluded.contains(pid) { ownWindows = Set(own.map(\.windowID)) }
            filter = SCContentFilter(display: display, excludingApplications: apps, exceptingWindows: own)
        }
        let protection = ScreenFramePrivacy(source: privacy, local: isLocal, bounds: bounds,
                                            policy: policy, excluded: excluded)
        return CaptureTarget(filter: filter, displayID: display.displayID, bounds: bounds,
                             ownWindows: ownWindows, privacy: protection, included: included)
    }

    // Keep the pre-capture mask until observation() takes the post-capture snapshot.
    private func screenshot(_ target: CaptureTarget, token: UUID) async throws -> (CGImage, [CGRect]) {
        // Without frames to compare, keep the fixed settle delay after an action.
        let remaining = lastActionTime + SettleDetector.maximum - now()
        if remaining > 0 { try await pause(.seconds(remaining), token: token) }
        let config = SCStreamConfiguration()
        config.width = Int(target.bounds.width)
        config.height = Int(target.bounds.height)
        config.showsCursor = false
        let before = target.privacy.masks(try target.privacy.snapshot())
        let image = try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: config)
        try check(token)
        return (image, before)
    }

    // The newest complete frame once the screen settles after the last action.
    private func streamFrame(_ target: CaptureTarget, token: UUID) async throws -> CGImage {
        let stream: LiveStream
        if let live, live.target === target {
            stream = live
        } else {
            stream = try LiveStream(target)
            try await stream.start()
            try check(token)
            live = stream
        }
        let started = now()
        var settle = SettleDetector(actionTime: lastActionTime)
        while true {
            try check(token)
            guard !stream.cache.failed else { throw VisionFailure.message("The screen stream stopped.") }
            let time = now()
            if let frame = stream.cache.newest {
                // Keep the fresh-frame barrier, skip the quiet period for live inference.
                if onLiveFrame != nil, frame.time > lastActionTime { return frame.image }
                if let outcome = settle.check(frame, now: time, page: nil) {
                    note(outcome, since: started)
                    return frame.image
                }
            } else if time - started > 1 {
                throw VisionFailure.message("The screen stream produced no frame.")
            }
            try await sleepUntil(.now + .milliseconds(8))
        }
    }

    /// Waits until `settle` decides, polling the live stream and, when given, the browser's load state
    /// (at most every 0.1 s). Without a stream it is the plain wait on the driver's clock (or the browser's word).
    private func settleWait(_ initial: SettleDetector, page probe: (() -> PageState?)? = nil,
                            token: UUID) async throws -> SettleOutcome {
        let stream = streaming ? live : nil
        var settle = initial
        let clock = now, interval = Self.pageProbeInterval
        var probed = -Double.infinity
        var state: PageState?
        _ = try await settle.wait(newest: { stream.flatMap { $0.cache.failed ? nil : $0.cache.newest } },
                                  now: clock, page: {
            guard let probe, clock() - probed >= interval else { return state }
            probed = clock()
            state = probe()
            return state
        }, sleep: {
            try check(token)
            try await sleepUntil(.now + .milliseconds(stream == nil ? 25 : 8))
            try check(token)
        })
        return settle.outcome ?? .timeout
    }

    private func application(named name: String) throws -> URL {
        let fm = FileManager.default
        var dirs = fm.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
        dirs += dirs.map { $0.appendingPathComponent("Utilities") }
        dirs.append(URL(fileURLWithPath: "/System/Library/CoreServices"))
        var urls = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        for dir in dirs {
            urls += (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                 options: .skipsHiddenFiles)) ?? []
        }
        var names: [URL: String] = [:]
        for url in urls where url.pathExtension.lowercased() == "app" {
            names[url.resolvingSymlinksInPath()] = fm.displayName(atPath: url.path)
        }
        guard let url = ScreenGuard.resolveAppURL(named: name, candidates: Array(names.keys), displayNames: names)
        else { throw VisionFailure.message("Couldn’t identify one installed app with that name.") }
        return url
    }

    func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
        // Even a retry cancelled before dispatch must consume its one-shot permission.
        let approval = approvedInput
        approvedInput = nil
        let token = generation
        try check(token)
        // Waits and replies change nothing on screen, so they don't restart the settle clock.
        let changesScreen = switch action {
        case .answer, .done, .wait, .tool, .appTool: false
        default: true
        }
        // Batched actions follow each other without a capture: let the previous one settle first.
        // After a capture this returns at once, since the model call outlasts the settle maximum.
        if changesScreen && onLiveFrame == nil { _ = try await settleWait(SettleDetector(actionTime: lastActionTime), token: token) }
        switch action {
        case .leftClick, .doubleClick, .rightClick, .tripleClick, .middleClick, .move, .drag, .scroll, .key, .type:
            try requireAccessibility()
            try await awaitIdle(token)
            if let replay = ReplayGuard.current {
                try await replay.arm(self)
                try check(token)
                // Input that started during that read may be about to change the app or the focus.
                guard inputIdle() else { throw ReplayGuard.Changed() }
            }
        case .answer, .done, .wait, .openURL, .openApp, .tool, .appTool: break
        }
        // An open whose load already settled counts from when it opened, so the next capture needn't wait again.
        var settledFrom: Double?
        defer { if changesScreen { lastActionTime = settledFrom ?? now() } }
        // Settles in place and returns how; the next capture then needn't wait again.
        func load(_ settle: SettleDetector, page: (() -> PageState?)?) async throws -> SettleOutcome {
            let outcome = try await settleWait(settle, page: page, token: token)
            note(outcome, since: settle.actionTime)
            return outcome
        }
        // A click or key in a browser may start a navigation: probe its load state while settling.
        let browser = Self.mayNavigate(action) ? pageProbe() : nil
        switch action {
        case .answer, .done, .tool, .appTool: return // tools run in VisionLoop
        case .wait(let seconds):
            _ = try await load(SettleDetector(actionTime: now(), minimum: SettleDetector.loadMinimum,
                                              maximum: VisionAction.clampWait(seconds), window: SettleDetector.loadWindow,
                                              page: true), page: pageProbe())
        case .openURL(let raw):
            guard let url = VisionURLValidator.validatePublicHTTPS(raw) else {
                throw VisionFailure.message("Expected a public HTTPS URL.")
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            try check(token)
            _ = try await NSWorkspace.shared.open(url, configuration: config)
            let opened = now()
            let page = SettleDetector(actionTime: opened, minimum: SettleDetector.loadMinimum,
                                      maximum: SettleDetector.pageMaximum, window: SettleDetector.pageWindow, page: true)
            if try await load(page, page: pageProbe()) != .timeout { settledFrom = opened }
        case .openApp(let name):
            let url = try application(named: name)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            try check(token)
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            let opened = now()
            let launch = SettleDetector(actionTime: opened, minimum: SettleDetector.loadMinimum,
                                        maximum: Self.openAppMaximum, window: SettleDetector.loadWindow)
            if try await load(launch, page: nil) != .timeout { settledFrom = opened }
        case .leftClick, .doubleClick, .rightClick, .tripleClick, .middleClick, .move, .drag, .scroll, .key, .type:
            try await input(action, on: observation, token: token, review: InputReview(action, approval))
        }
        // Fast settle unless the browser reports a load starting; then up to 5 s for the page.
        if let browser {
            let acted = now()
            _ = try await load(SettleDetector(actionTime: acted), page: browser)
            settledFrom = acted
        }
    }

    /// Clicks, keys and submitted text can start a browser navigation; scrolls, drags and right-clicks don't.
    static func mayNavigate(_ action: VisionAction) -> Bool {
        switch action {
        case .leftClick, .doubleClick, .key: true
        case .type(_, let submit): submit
        default: false
        }
    }

    /// About half the bytes of 0.85 at the same 1280×960 size; small text stays readable.
    nonisolated static let jpegQuality: CGFloat = 0.65
    static let openAppMaximum = 0.7, pageProbeInterval = 0.1
    static let idleGrace = 1.5
    static let idlePoll: Duration = .milliseconds(50)

    // The guard exists for keys and buttons the user is physically holding. Give them a short
    // grace period to let go before failing the action.
    func awaitIdle(_ token: UUID) async throws {
        let deadline = now() + Self.idleGrace
        while !inputIdle() {
            guard now() < deadline else {
                throw VisionFailure.message("Release modifier keys and mouse buttons before continuing.")
            }
            try await sleepUntil(.now + Self.idlePoll)
            try check(token)
        }
    }

    func requireAccessibility() throws {
        guard preflightAccessibility() else {
            if !promptedAccessibility {
                promptedAccessibility = true
                requestAccessibility()
            }
            throw VisionFailure.accessibility
        }
    }
}
