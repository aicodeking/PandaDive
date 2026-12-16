import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit

@main
@MainActor
enum ScreenDriverTests {
    private static var passed = 0
    private static var failed = 0

    private static func check(_ condition: Bool, _ description: String, line: Int = #line) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL line \(line) \(description)")
        }
    }

    private static func coordinates() {
        func point(_ x: Double, _ y: Double, ox: Double = -1920, oy: Double = 120,
                   width: Int = 1920, height: Int = 1080) -> CGPoint? {
            ScreenGuard.screenPoint(nx: x, ny: y, originX: ox, originY: oy, width: width, height: height)
        }
        check(point(0, 0) == CGPoint(x: -1920, y: 120), "left display origin")
        check(point(1, 1) == CGPoint(x: 0, y: 1200), "inclusive right and bottom bounds")
        check(point(0.5, 0.5) == CGPoint(x: -960, y: 660), "left display center")
        check(point(0.25, 0.75, ox: 1280, oy: -1080) == CGPoint(x: 1760, y: -270), "upper right display")
        check(point(0.25, 0.5, ox: 0, oy: 0, width: 3, height: 1) == CGPoint(x: 0.75, y: 0.5),
              "fractional points")
        for value: Double in [-0.001, 1.001, .nan, .infinity, -.infinity] {
            check(point(value, 0) == nil, "invalid x \(value)")
            check(point(0, value) == nil, "invalid y \(value)")
        }
        check(point(0, 0, ox: .nan) == nil, "NaN origin")
        check(point(0, 0, oy: .infinity) == nil, "infinite origin")
        for dimension in [0, -1] {
            check(point(0, 0, width: dimension) == nil, "invalid width")
            check(point(0, 0, height: dimension) == nil, "invalid height")
        }
        check(ScreenGuard.wheelDelta(dy: 120) == -120, "down is negative wheel1")
        check(ScreenGuard.wheelDelta(dy: -300) == 300, "up is positive wheel1")
        check(ScreenGuard.wheelDelta(dy: 0) == 0, "zero stays zero")
        check(ScreenGuard.wheelDelta(dy: .min) == 2000, "negative overflow clamped before negation")
        check(ScreenGuard.wheelDelta(dy: .max) == -2000, "positive overflow clamped before conversion")
    }

    private static func images() {
        guard let context = CGContext(data: nil, width: 2000, height: 1200, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            check(false, "create synthetic context")
            return
        }
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2000, height: 1200))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 600))
        guard let image = context.makeImage() else {
            check(false, "create synthetic image")
            return
        }
        func verify(_ width: Int, _ height: Int, _ quality: CGFloat, expected: (Int, Int)) {
            guard let jpeg = ScreenGuard.encodeJPEG(image, maxWidth: width, maxHeight: height, quality: quality)
            else {
                check(false, "encode \(width)×\(height)")
                return
            }
            check(jpeg.starts(with: [0xff, 0xd8]), "JPEG header")
            guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                check(false, "decode \(width)×\(height)")
                return
            }
            check(decoded.width <= width && decoded.height <= height, "image fits bounds")
            check((decoded.width, decoded.height) == expected, "aspect-preserving dimensions \(expected)")
        }
        verify(1280, 960, 0.85, expected: (1280, 768))
        check(MacScreenDriver.jpegQuality == 0.65, "step screenshots use JPEG quality 0.65")
        verify(1280, 960, MacScreenDriver.jpegQuality, expected: (1280, 768))
        verify(384, 288, 0.75, expected: (384, 230))
        verify(1000, 240, 0.75, expected: (400, 240))
        verify(2400, 1440, 0.85, expected: (2000, 1200))
        check(ScreenGuard.encodeJPEG(image, maxWidth: 0, maxHeight: 10, quality: 1) == nil, "zero width")
        check(ScreenGuard.encodeJPEG(image, maxWidth: 10, maxHeight: -1, quality: 1) == nil, "negative height")
        check(ScreenGuard.encodeJPEG(image, maxWidth: 10, maxHeight: 10, quality: .nan) == nil, "NaN quality")
    }

    private static func keys() {
        check(ScreenGuard.inputIdle(flags: [], pressedMouseButtons: 0), "no held inputs")
        for flag: CGEventFlags in [.maskShift, .maskCommand, .maskAlternate, .maskControl, .maskSecondaryFn] {
            check(!ScreenGuard.inputIdle(flags: flag, pressedMouseButtons: 0), "held modifier blocks input")
        }
        for buttons in [1, 2, 4, 8, 16, 3] {
            check(!ScreenGuard.inputIdle(flags: [], pressedMouseButtons: buttons), "held buttons block input")
        }
        func mapped(_ key: String, _ code: CGKeyCode, _ modifiers: [String] = [], _ flags: CGEventFlags = []) {
            let event = ScreenGuard.keyEvent(modifiers: modifiers, key: key)
            check(event?.keyCode == code && event?.flags == flags, "map \(modifiers) \(key)")
        }
        let named: [String: CGKeyCode] = [
            "return": 36, "escape": 53, "tab": 48, "space": 49, "backspace": 51,
            "up": 126, "down": 125, "left": 123, "right": 124,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121
        ]
        for (key, code) in named { mapped(key, code) }
        let characters = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./\u{60}"
        let codes: [CGKeyCode] = [
            0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6,
            29, 18, 19, 20, 21, 23, 22, 26, 28, 25, 27, 24, 33, 30, 42, 41, 39, 43, 47, 44, 50
        ]
        check(characters.count == codes.count, "full ANSI table")
        for (key, code) in zip(characters, codes) { mapped(String(key), code) }
        mapped("l", 37, ["cmd"], .maskCommand)
        mapped("a", 0, ["cmd"], .maskCommand)
        mapped("tab", 48, ["shift"], .maskShift)
        mapped("ArrowLeft", 123, ["Control", "Option"], [.maskControl, .maskAlternate])
        mapped("Enter", 36, ["cmd", "ctrl", "opt", "shift"], [.maskCommand, .maskControl, .maskAlternate, .maskShift])
        mapped("delete", 117) // forward delete; Backspace is the Mac delete key
        mapped("Forward_Delete", 117)
        let functionKeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, code) in functionKeys.enumerated() { mapped("F\(index + 1)", code) }
        mapped("F4", 118, ["Shift", "Option"], [.maskShift, .maskAlternate])
        mapped("/", 44, ["Command", "Shift"], [.maskCommand, .maskShift])
        for combo in [["cmd", "q"], ["cmd", "opt", "escape"], ["option", "shift", "command", "esc"],
                      ["control", "command", "Q"], ["shift", "command", "q"], ["cmd", "cmd", "a"], ["fn", "a"],
                      ["F13"], ["F0"], ["é"]] {
            check(VisionKeyValidator.normalizeCombo(combo) == nil, "validator rejects \(combo)")
            check(ScreenGuard.keyEvent(modifiers: Array(combo.dropLast()), key: combo.last!) == nil,
                  "driver rejects \(combo)")
        }
    }

    private static func unicode() {
        func verify(_ text: String, sizes: [Int]) {
            do {
                guard case .text(let chunks) = try ScreenGuard.typeSegments(text).first,
                      try ScreenGuard.typeSegments(text).count == 1 else {
                    return check(false, "single-line text is one text segment")
                }
                check(chunks.map(\.count) == sizes, "expected UTF-16 chunk lengths")
                check(chunks.allSatisfy { (1...20).contains($0.count) }, "bounded non-empty chunks")
                let result = chunks.map { String(decoding: $0, as: UTF16.self) }.joined()
                check(result.utf16.elementsEqual(text.utf16), "each chunk decodes without splitting surrogates")
            } catch {
                check(false, "unexpected rejection \(error)")
            }
        }
        verify("hello", sizes: [5])
        verify(String(repeating: "a", count: 41), sizes: [20, 20, 1])
        verify(String(repeating: "a", count: 19) + "🐼b", sizes: [19, 3])
        verify("👩‍💻", sizes: [5])
        verify(String(repeating: "🐼", count: 512), sizes: Array(repeating: 20, count: 51) + [4])
        for invalid in ["", "\u{0}", "\u{1b}\u{7f}", String(repeating: "x", count: 1025),
                        String(repeating: "🐼", count: 513), String(repeating: "\n", count: 1025)] {
            do {
                _ = try ScreenGuard.typeSegments(invalid)
                check(false, "reject empty or too-long typed text")
            } catch {
                check(error as? VisionFailure == .message("The text to type was empty or too long."),
                      "friendly typed-text error")
            }
        }

        func text(_ value: String) -> ScreenGuard.TypeSegment { .text([Array(value.utf16)]) }
        let cases: [(String, [ScreenGuard.TypeSegment])] = [
            ("a\nb", [text("a"), .lineBreak, text("b")]),
            ("a\r\nb", [text("a"), .lineBreak, text("b")]),
            ("a\rb", [text("a"), .lineBreak, text("b")]),
            ("a\r\n\r\nb", [text("a"), .lineBreak, .lineBreak, text("b")]),
            ("a\n\nb\n", [text("a"), .lineBreak, .lineBreak, text("b"), .lineBreak]),
            ("a\tb", [text("a"), .tab, text("b")]),
            ("a\u{0}b\u{1b}\u{7f}c", [text("abc")]),
            ("\n", [.lineBreak]),
            ("a\u{2028}b", [text("a"), .lineBreak, text("b")])
        ]
        for (input, expected) in cases {
            check((try? ScreenGuard.typeSegments(input)) == expected, "segments for \(input.debugDescription)")
        }
    }

    private static func typing() async {
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 1,
                                       screenHeight: 1, displayOriginX: 0, displayOriginY: 0,
                                       activeApp: "", windowTitle: "")
        var events: [CGEvent] = []
        let driver = MacScreenDriver(inputIdle: { true }, dispatch: { event, release in
            events.append(event)
            if let release { events.append(release) }
        })
        driver.preflightAccessibility = { true }
        driver.sleepUntil = { _ in }
        do {
            try await driver.perform(.type(text: "a\nb", submit: true), on: screen)
        } catch { check(false, "multi-line type failed: \(error)") }
        func unicode(_ event: CGEvent) -> String {
            var length = 0
            var units = [UniChar](repeating: 0, count: 4)
            event.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &units)
            return String(decoding: units.prefix(length), as: UTF16.self)
        }
        let keys = events.map { $0.getIntegerValueField(.keyboardEventKeycode) }
        let downs = events.map { $0.getIntegerValueField(.keyboardEventKeycode) == 36 && $0.type == .keyDown }
        check(events.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp, .flagsChanged, .keyDown, .keyUp, .keyDown, .keyUp],
              "down/up pairs for a, break (then Shift lifted), b, submit")
        check(keys == [0, 0, 36, 36, 56, 0, 0, 36, 36], "a, Return, Shift up, b, Return")
        check(events.count == 9 && unicode(events[0]) == "a" && unicode(events[5]) == "b", "line text in order")
        check(events.count == 9 && events[2].flags.contains(.maskShift) && events[3].flags.contains(.maskShift),
              "Shift+Return between lines")
        check(events.count == 9 && events[4].flags.isEmpty, "Shift released after the break")
        check(events.count == 9 && !events[7].flags.contains(.maskShift), "plain Return submits once at end")
        check(downs.filter { $0 }.count == 2, "one break and one submit")

        var cancel: () -> Void = {}
        var posted = 0
        let interrupted = MacScreenDriver(inputIdle: { true }, dispatch: { event, _ in
            posted += 1
            if event.getIntegerValueField(.keyboardEventKeycode) == 36 { cancel() }
        })
        cancel = { [weak interrupted] in interrupted?.cancel() }
        interrupted.preflightAccessibility = { true }
        interrupted.sleepUntil = { _ in }
        do {
            try await interrupted.perform(.type(text: "a\nb\nc", submit: false), on: screen)
            check(false, "cancellation between lines ignored")
        } catch {
            check(error is CancellationError && posted == 3, "cancellation stops before the next line, Shift still lifted")
        }
    }

    // Simulated HID state: keyboard events latch their modifier flags, mouse buttons stay down
    // until their up event, the way events posted at the HID tap affect the real system state.
    private final class FakeHID {
        var flags: CGEventFlags = []
        var buttons = 0
        var events: [CGEvent] = []
        var polls = 0
        var clock = 0.0
        var idle: Bool { ScreenGuard.inputIdle(flags: flags, pressedMouseButtons: buttons) }

        func record(_ event: CGEvent, _ release: CGEvent?) {
            for posted in [event] + (release.map { [$0] } ?? []) {
                events.append(posted)
                switch posted.type {
                case .keyDown, .keyUp, .flagsChanged: flags = posted.flags
                case .leftMouseDown, .rightMouseDown: buttons = 1
                case .leftMouseUp, .rightMouseUp: buttons = 0
                default: break
                }
            }
        }
    }

    private static func idleGuard() async {
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 100,
                                       screenHeight: 100, displayOriginX: 0, displayOriginY: 0,
                                       activeApp: "", windowTitle: "")
        let held = VisionFailure.message("Release modifier keys and mouse buttons before continuing.")
        func driver(_ hid: FakeHID, idle: (() -> Bool)? = nil, onSleep: (() -> Void)? = nil) -> MacScreenDriver {
            let driver = MacScreenDriver(inputIdle: idle ?? { hid.idle }, dispatch: hid.record)
            driver.preflightAccessibility = { true }
            driver.now = { hid.clock }
            driver.sleepUntil = { _ in
                hid.polls += 1
                hid.clock += 0.05
                onSleep?()
            }
            return driver
        }

        let typed = FakeHID()
        var sawHeld = false
        let typing = driver(typed, idle: { sawHeld = sawHeld || !typed.idle; return typed.idle })
        do {
            try await typing.perform(.type(text: "one\ntwo\nthree", submit: true), on: screen)
            check(!sawHeld && typed.flags.isEmpty, "Shift+Return then more text never waits or trips")
        } catch { check(false, "own Shift+Return tripped the guard: \(error)") }

        let combo = FakeHID()
        let comboDriver = driver(combo)
        do {
            try await comboDriver.perform(.key(keys: ["cmd", "shift", "l"]), on: screen)
            let lifts = combo.events.dropFirst(2)
            check(lifts.map(\.type) == [.flagsChanged, .flagsChanged]
                  && lifts.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [56, 55]
                  && lifts.map(\.flags) == [.maskCommand, []], "modifier key-ups follow a flagged combo")
            try await comboDriver.perform(.leftClick(x: 0.5, y: 0.5), on: screen)
            // No idle polls: the 7 sleeps are the 0.35 s settle after the key (no stream, injected clock).
            check(combo.polls == 7 && combo.events.last?.type == .leftMouseUp, "combo key then click succeeds")
        } catch { check(false, "combo then click failed: \(error)") }

        let released = FakeHID()
        do {
            try await driver(released, idle: { released.polls >= 5 }).perform(.leftClick(x: 0.5, y: 0.5), on: screen)
            check(released.polls == 5 && released.events.count == 3, "user lets go within the grace period")
        } catch { check(false, "released input must proceed: \(error)") }

        let stuck = FakeHID()
        do {
            try await driver(stuck, idle: { false }).perform(.key(keys: ["return"]), on: screen)
            check(false, "held input must fail after the grace period")
        } catch {
            check(error as? VisionFailure == held && stuck.events.isEmpty
                  && stuck.clock >= MacScreenDriver.idleGrace && stuck.polls <= 31, "same error after grace")
        }

        let waiting = FakeHID()
        var cancel: () -> Void = {}
        let cancelled = driver(waiting, idle: { false }, onSleep: { cancel() })
        cancel = { [weak cancelled] in cancelled?.cancel() }
        do {
            try await cancelled.perform(.type(text: "x", submit: false), on: screen)
            check(false, "cancellation during the wait ignored")
        } catch {
            check(error is CancellationError && waiting.polls == 1 && waiting.events.isEmpty, "cancel stops the wait")
        }
    }

    private static func apps() {
        let first = URL(fileURLWithPath: "/Synthetic/Example App.app", isDirectory: true)
        let second = URL(fileURLWithPath: "/Other/Example App.app", isDirectory: true)
        let other = URL(fileURLWithPath: "/Synthetic/Other.app", isDirectory: true)
        let file = URL(fileURLWithPath: "/Synthetic/Example App.txt", isDirectory: false)
        check(ScreenGuard.resolveAppURL(named: "eXAMPLE app", candidates: [first, other, file]) == first,
              "case-insensitive exact stem")
        check(ScreenGuard.resolveAppURL(named: "example app", candidates: [first, first]) == first,
              "running and installed copies of same URL")
        let withoutSlash = URL(fileURLWithPath: first.path, isDirectory: false)
        check(ScreenGuard.resolveAppURL(named: "example app", candidates: [first, withoutSlash]) == first,
              "same app with and without directory slash")
        check(ScreenGuard.resolveAppURL(named: "Example App", candidates: [first, second]) == nil,
              "ambiguous installations")
        check(ScreenGuard.resolveAppURL(named: "Reader", candidates: [other], displayNames: [other: "READER"]) == other,
              "localized display name")
        check(ScreenGuard.resolveAppURL(named: "Example App", candidates: [first, other],
                                        displayNames: [other: "Example App"]) == nil, "display name collision")
        check(ScreenGuard.resolveAppURL(named: "Example App", candidates: [file]) == nil, "non-app")
        check(ScreenGuard.resolveAppURL(named: "Missing", candidates: [first]) == nil, "missing app")
        check(ScreenGuard.resolveAppURL(named: "Example", candidates: [first]) == nil, "partial name")
        for invalid in ["", " ", "../Example App", "/Synthetic/Example App.app", String(repeating: "a", count: 121)] {
            check(ScreenGuard.resolveAppURL(named: invalid, candidates: [first], displayNames: [first: invalid]) == nil,
                  "reject invalid name even on exact match")
        }
    }

    private static func permissions() async {
        let observation = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 1,
                                            screenHeight: 1, displayOriginX: 0, displayOriginY: 0,
                                            activeApp: "", windowTitle: "")
        for granted in [false, true] {
            let driver = MacScreenDriver()
            var screenRequests = 0
            var accessibilityRequests = 0
            var loads = 0
            driver.preflightScreen = { granted }
            driver.preflightAccessibility = { granted }
            driver.requestScreen = { screenRequests += 1 }
            driver.requestAccessibility = { accessibilityRequests += 1 }
            driver.loadContent = {
                loads += 1
                throw NSError(domain: SCStreamErrorDomain, code: -3801)
            }
            for _ in 0..<2 {
                do {
                    _ = try await driver.capture()
                    check(false, "capture must fail")
                } catch {
                    check(error as? VisionFailure == .screenRecording, "preflight or ScreenCaptureKit denial")
                }
                do {
                    // Invalid coordinates stop trusted input before any event can be posted.
                    try await driver.perform(.leftClick(x: -1, y: 0), on: observation)
                    check(false, "invalid click must fail")
                } catch {
                    let expected: VisionFailure = granted
                        ? .message("The pointer target is outside the screen.") : .accessibility
                    check(error as? VisionFailure == expected, "input checks trust before moving")
                }
                check(screenRequests == (granted ? 0 : 1), "screen prompt once only when denied")
                check(accessibilityRequests == (granted ? 0 : 1), "accessibility prompt once only when denied")
            }
            check(loads == (granted ? 2 : 0), "screen preflight gates capture")
        }
    }

    private static func clicks() async {
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 800,
                                       screenHeight: 600, displayOriginX: -800, displayOriginY: 120,
                                       activeApp: "", windowTitle: "")
        let double = VisionAction.doubleClick(x: 1, y: 1)
        let cases: [(VisionAction, CGPoint, [CGEventType])] = [
            (.leftClick(x: 0.25, y: 0.5), CGPoint(x: -600, y: 420), [.leftMouseDown, .leftMouseUp]),
            (.rightClick(x: 0, y: 0), CGPoint(x: -800, y: 120), [.rightMouseDown, .rightMouseUp]),
            (double, CGPoint(x: -1, y: 719), [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        ]
        for (action, point, types) in cases {
            var events: [CGEvent] = []
            var cues: [CGPoint] = []
            let driver = MacScreenDriver(inputIdle: { true }, dispatch: { event, release in
                events.append(event)
                if let release { events.append(release) }
            })
            driver.preflightAccessibility = { true }
            driver.onClick = {
                check(events.map(\.type) == [.mouseMoved] + types, "cue follows every down/up pair")
                cues.append($0)
            }
            do {
                try await driver.perform(action, on: screen)
                check(cues == [point] && events.allSatisfy { $0.location == point }, "one cue at dispatched point")
                let states = events.dropFirst().map { $0.getIntegerValueField(.mouseEventClickState) }
                check(states == (action == double ? [1, 1, 2, 2] : [1, 1]), "click states")
                try await driver.perform(.scroll(x: nil, y: nil, dy: 1), on: screen)
                check(cues == [point], "scroll and pointer moves do not cue")
            } catch { check(false, "unexpected simulated input failure: \(error)") }
        }

        // The guard runs once per action: our own first click must not block the second.
        var dispatched = 0
        var guardChecks = 0
        let once = MacScreenDriver(inputIdle: { guardChecks += 1; return dispatched == 0 },
                                   dispatch: { _, _ in dispatched += 1 })
        once.preflightAccessibility = { true }
        do {
            try await once.perform(double, on: screen)
            check(guardChecks == 1 && dispatched == 3, "guard once per action, not per post")
        } catch { check(false, "own click tripped the guard: \(error)") }

        var cancel: () -> Void = {}
        let interrupted = MacScreenDriver(inputIdle: { true }, dispatch: { _, release in
            if release != nil { cancel() }
        })
        cancel = { [weak interrupted] in interrupted?.cancel() }
        interrupted.preflightAccessibility = { true }
        interrupted.onClick = { _ in check(false, "cancelled dispatch must not cue") }
        do {
            try await interrupted.perform(.leftClick(x: 0, y: 0), on: screen)
            check(false, "dispatch cancellation ignored")
        } catch {
            check(error is CancellationError, "cancellation between dispatch and cue")
        }
    }

    private static func cancellation() async {
        let driver = MacScreenDriver()
        let observation = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 1,
                                            screenHeight: 1, displayOriginX: 0, displayOriginY: 0,
                                            activeApp: "", windowTitle: "")
        driver.sleepUntil = { [weak driver] _ in driver?.cancel() }
        do {
            try await driver.perform(.wait(seconds: 3), on: observation)
            check(false, "cancel must interrupt a pending wait")
        } catch {
            check(error is CancellationError, "driver cancellation")
        }
        do {
            try await driver.perform(.answer("ok"), on: observation)
            try await driver.perform(.done(success: true, text: ""), on: observation)
            check(true, "new generation accepts terminal actions")
        } catch {
            check(false, "terminal actions should be no-ops")
        }
    }

    private static func drags() async {
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 800,
                                       screenHeight: 600, displayOriginX: -800, displayOriginY: 120,
                                       activeApp: "", windowTitle: "")
        var events: [CGEvent] = []
        var cues: [CGPoint] = []
        let driver = MacScreenDriver(inputIdle: { true }, dispatch: { event, release in
            events.append(event)
            if let release { events.append(release) }
        })
        driver.preflightAccessibility = { true }
        driver.sleepUntil = { _ in }
        driver.onClick = { cues.append($0) }
        do {
            try await driver.perform(.drag(x: 0.25, y: 0.5, toX: 1, toY: 0), on: screen)
            let steps = MacScreenDriver.dragSteps
            check(events.map(\.type) == [.mouseMoved, .leftMouseDown]
                  + Array(repeating: .leftMouseDragged, count: steps) + [.leftMouseUp], "move, down, glide, up")
            let start = CGPoint(x: -600, y: 420), end = CGPoint(x: -1, y: 120)
            check(events[0].location == start && events[1].location == start, "press at the start")
            check(events.last?.location == end && events[events.count - 2].location == end, "release at the end")
            let xs = events.dropFirst(2).dropLast().map(\.location.x)
            check(zip(xs, xs.dropFirst()).allSatisfy { $0.0 < $0.1 }, "glide moves steadily toward the end")
            check(cues == [end], "one cue at the drop point")
        } catch { check(false, "unexpected drag failure: \(error)") }

        events = []
        do {
            try await driver.perform(.drag(x: 0.2, y: 0.2, toX: 1.5, toY: 0), on: screen)
            check(false, "off-screen drag end must fail")
        } catch {
            check(events.isEmpty && error as? VisionFailure == .message("The pointer target is outside the screen."),
                  "validate both ends before any event")
        }

        let held = MacScreenDriver(inputIdle: { false }, dispatch: { _, _ in check(false, "held input must block drag") })
        held.preflightAccessibility = { true }
        var heldClock = 0.0
        held.now = { heldClock }
        held.sleepUntil = { _ in heldClock += 0.05 }
        do {
            try await held.perform(.drag(x: 0.1, y: 0.1, toX: 0.2, toY: 0.2), on: screen)
            check(false, "held input must fail")
        } catch {
            check(error as? VisionFailure == .message("Release modifier keys and mouse buttons before continuing."),
                  "drag guarded like clicks")
        }

        var interrupted: [CGEventType] = []
        var cancel: () -> Void = {}
        let cancelled = MacScreenDriver(inputIdle: { true }, dispatch: { event, _ in
            interrupted.append(event.type)
            if event.type == .leftMouseDragged { cancel() }
        })
        cancel = { [weak cancelled] in cancelled?.cancel() }
        cancelled.preflightAccessibility = { true }
        cancelled.sleepUntil = { _ in }
        cancelled.onClick = { _ in check(false, "cancelled drag must not cue") }
        do {
            try await cancelled.perform(.drag(x: 0.1, y: 0.1, toX: 0.9, toY: 0.9), on: screen)
            check(false, "cancellation ignored")
        } catch {
            check(error is CancellationError && interrupted == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp],
                  "cancellation still releases the button")
        }
    }

    // Triple and middle clicks, hover, held modifiers, drag paths and sideways scrolls on a fake event sink.
    private static func richInput() async {
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 800,
                                       screenHeight: 600, displayOriginX: 0, displayOriginY: 0,
                                       activeApp: "", windowTitle: "")
        var events: [CGEvent] = []
        var cues: [CGPoint] = []
        var gaps: [ContinuousClock.Instant] = []
        let driver = MacScreenDriver(inputIdle: { true }, dispatch: { event, release in
            events.append(event)
            if let release { events.append(release) }
        })
        driver.preflightAccessibility = { true }
        driver.sleepUntil = { gaps.append($0) }
        driver.onClick = { cues.append($0) }
        func run(_ action: VisionAction) async -> [CGEvent] {
            events = []
            cues = []
            gaps = []
            do { try await driver.perform(action, on: screen) } catch { check(false, "\(action) failed: \(error)") }
            return events
        }
        let modifierUps: [CGEventType] = [.flagsChanged] // a modifier key-up is a flags-changed event

        var got = await run(.tripleClick(x: 0.5, y: 0.5))
        check(got.map(\.type) == [.mouseMoved] + Array(repeating: [.leftMouseDown, .leftMouseUp], count: 3).flatMap { $0 },
              "triple click: three down/up pairs")
        check(got.dropFirst().map { $0.getIntegerValueField(.mouseEventClickState) } == [1, 1, 2, 2, 3, 3],
              "triple click reaches clickState 3")
        check(cues == [CGPoint(x: 400, y: 300)], "triple click cues once")

        got = await run(.middleClick(x: 0.25, y: 0.25))
        check(got.map(\.type) == [.mouseMoved, .otherMouseDown, .otherMouseUp], "middle click uses the other button")
        check(got.dropFirst().allSatisfy { $0.getIntegerValueField(.mouseEventButtonNumber) == 2 }, "middle is button 2")

        got = await run(.move(x: 0.1, y: 0.2))
        check(got.map(\.type) == [.mouseMoved] && got[0].location == CGPoint(x: 80, y: 120) && cues.isEmpty,
              "hover only moves the pointer, no cue")

        got = await run(.leftClick(x: 0.5, y: 0.5, modifiers: ["cmd", "shift"]))
        let held: CGEventFlags = [.maskCommand, .maskShift]
        check(got.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp] + modifierUps + modifierUps,
              "modified click then one release per modifier")
        check(got[1].flags.contains(held) && got[2].flags.contains(held), "modifiers held during the click")
        check(got.suffix(2).map { $0.getIntegerValueField(.keyboardEventKeycode) } == [56, 55]
              && got.last?.flags.intersection(held) == [], "shift then command released, nothing left held")
        check(got[0].flags.intersection(held) == [], "the pointer move carries no modifiers")

        got = await run(.rightClick(x: 0.5, y: 0.5, modifiers: ["ctrl"]))
        check(got.map(\.type) == [.mouseMoved, .rightMouseDown, .rightMouseUp, .flagsChanged]
              && got[1].flags.contains(.maskControl), "modified right click")

        // A straight drag: press, at least five drags with 10-16 ms gaps, release; modifiers held, then released.
        got = await run(.drag(x: 0.1, y: 0.1, toX: 0.9, toY: 0.9, modifiers: ["opt"]))
        let dragged = got.filter { $0.type == .leftMouseDragged }
        check(got.first?.type == .mouseMoved && got[1].type == .leftMouseDown && dragged.count >= 5
              && got[got.count - 2].type == .leftMouseUp && got.last?.type == .flagsChanged, "down, ≥5 dragged, up, release")
        check(got[1...(got.count - 2)].allSatisfy { $0.flags.contains(.maskAlternate) }, "option held through the drag")
        check(got.last?.getIntegerValueField(.keyboardEventKeycode) == 58 && got.last?.flags == [], "option released")
        check(gaps.count >= dragged.count, "a paced gap before each drag event")
        check((10...16).contains(MacScreenDriver.dragGap.components.attoseconds / 1_000_000_000_000_000),
              "drag gap 10-16 ms")

        // A path drag passes through every waypoint in order and ends at the drop point.
        let path = [CGPoint(x: 0.5, y: 0.1), CGPoint(x: 0.5, y: 0.9), CGPoint(x: 0.1, y: 0.9)]
        got = await run(.drag(x: 0.1, y: 0.1, toX: 0.9, toY: 0.5, path: path))
        let locations = got.filter { $0.type == .leftMouseDragged }.map(\.location)
        let stops = [CGPoint(x: 400, y: 60), CGPoint(x: 400, y: 540), CGPoint(x: 80, y: 540), CGPoint(x: 720, y: 300)]
        var cursor = 0
        for stop in stops {
            guard let found = locations[cursor...].firstIndex(of: stop) else { cursor = -1; break }
            cursor = found
        }
        check(cursor == locations.count - 1, "path visits each waypoint in order, ending at the drop")
        check(got.first?.location == CGPoint(x: 80, y: 60) && got.last?.type == .leftMouseUp
              && got.last?.location == CGPoint(x: 720, y: 300) && cues == [CGPoint(x: 720, y: 300)], "path drag ends")

        events = []
        do {
            try await driver.perform(.drag(x: 0.1, y: 0.1, toX: 0.9, toY: 0.9, path: [CGPoint(x: 0.5, y: 1.5)]), on: screen)
            check(false, "off-screen waypoint must fail")
        } catch { check(events.isEmpty, "every waypoint validated before any event") }

        // Sideways scroll: wheel2, positive dx scrolls right (negative wheel2); plain scrolls stay single-wheel.
        got = await run(.scroll(x: nil, y: nil, dy: 0, dx: 120))
        let wheel = got.last
        check(wheel?.type == .scrollWheel && wheel?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -120
              && wheel?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 0, "horizontal scroll right")
        got = await run(.scroll(x: nil, y: nil, dy: 50, dx: -40))
        check(got.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -50
              && got.last?.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 40, "diagonal scroll")

        // Held user input blocks every new mouse action before any event.
        for action in [VisionAction.tripleClick(x: 0.5, y: 0.5), .middleClick(x: 0.5, y: 0.5), .move(x: 0.5, y: 0.5)] {
            let busy = MacScreenDriver(inputIdle: { false }, dispatch: { _, _ in check(false, "held input must block") })
            busy.preflightAccessibility = { true }
            var clock = 0.0
            busy.now = { clock }
            busy.sleepUntil = { _ in clock += 0.05 }
            do {
                try await busy.perform(action, on: screen)
                check(false, "held input must fail \(action)")
            } catch { check(error is VisionFailure, "guarded: \(action)") }
        }

        // Cancelling mid-drag still releases the button and the held modifier.
        var cancelledEvents: [CGEventType] = []
        var stop: () -> Void = {}
        let cancelled = MacScreenDriver(inputIdle: { true }, dispatch: { event, _ in
            cancelledEvents.append(event.type)
            if event.type == .leftMouseDragged { stop() }
        })
        stop = { [weak cancelled] in cancelled?.cancel() }
        cancelled.preflightAccessibility = { true }
        cancelled.sleepUntil = { _ in }
        do {
            try await cancelled.perform(.drag(x: 0.1, y: 0.1, toX: 0.9, toY: 0.9, modifiers: ["shift"]), on: screen)
            check(false, "cancelled drag must throw")
        } catch {
            check(cancelledEvents == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged],
                  "cancellation releases button and modifier")
        }
    }

    private static func frames() {
        func frame(_ time: Double, _ value: UInt8 = 0, cell: Int = 0) -> StreamFrame {
            var signature = [UInt8](repeating: 0, count: 576)
            signature[cell] = value
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            return StreamFrame(image: context.makeImage()!, time: time, signature: signature)
        }
        let cache = FrameCache()
        check(cache.newest == nil && !cache.failed, "empty cache")
        cache.store(frame(2))
        cache.store(frame(1))
        check(cache.newest?.time == 2, "late-delivered older frame never replaces a newer one")
        check(cache.newest(after: 1.5)?.time == 2, "newest frame after an action")
        check(cache.newest(after: 2) == nil && cache.newest(after: 3) == nil, "stale frames rejected")

        // Signatures: identical images match; a small bright patch registers as a change.
        func image(patch: Bool) -> CGImage {
            let context = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(gray: 0.2, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            if patch {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 300, y: 100, width: 40, height: 40))
            }
            return context.makeImage()!
        }
        let plain = ScreenGuard.signature(image(patch: false)), other = ScreenGuard.signature(image(patch: false))
        let changed = ScreenGuard.signature(image(patch: true))
        check(plain?.count == 576 && plain == other, "deterministic 32×18 signature")
        if let plain, let changed {
            check(ScreenGuard.difference(plain, changed) > SettleDetector.threshold, "small popup counts as change")
        }
        check(ScreenGuard.difference([1], [1, 2]) == 255, "mismatched signatures differ")

        // Settle: injected times, no sleeps. The action happened at t = 10.
        var settle = SettleDetector(actionTime: 10)
        check(!settle.settled(frame(9.9), now: 10.01), "pre-action frame is not enough")
        check(!settle.settled(frame(10.02, 200), now: 10.03), "first post-action frame starts the stability window")
        check(!settle.settled(frame(10.04, 200), now: 10.05), "minimum delay")
        check(!settle.settled(frame(10.06, 90), now: 10.07), "visible change restarts the window")
        check(!settle.settled(frame(10.08, 95), now: 10.10), "small change keeps the window")
        check(settle.settled(frame(10.08, 95), now: 10.13), "stable for two frames")

        var still = SettleDetector(actionTime: 10)
        check(!still.settled(frame(9), now: 10.2), "unchanged screen waits")
        check(still.settled(frame(9), now: 10.36), "maximum delay returns the newest frame")

        var busy = SettleDetector(actionTime: 10)
        for i in 1..<17 { _ = busy.settled(frame(10 + Double(i) * 0.02, UInt8(i % 2) * 200), now: 10 + Double(i) * 0.02) }
        check(busy.settled(frame(10.34, 0), now: 10.36), "animation is capped at the maximum")

        var first = SettleDetector(actionTime: -.infinity)
        check(first.settled(frame(1), now: 1), "first capture is immediate")
    }

    // Settle-based waits on an injected clock and scripted frames: every sleep advances 10 ms.
    private static func settleWaits() async {
        func frame(_ time: Double, _ value: UInt8) -> StreamFrame {
            var signature = [UInt8](repeating: 0, count: 576)
            signature[0] = value
            let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            return StreamFrame(image: context.makeImage()!, time: time, signature: signature)
        }
        // Returns (settled, seconds after the action at t = 10). `screen` maps the clock to the newest frame.
        func run(maximum: Double, _ screen: @escaping (Double) -> StreamFrame?) async -> (Bool, Double) {
            var clock = 10.0
            var settle = SettleDetector(actionTime: 10, minimum: SettleDetector.loadMinimum, maximum: maximum,
                                        window: SettleDetector.loadWindow)
            let settled = (try? await settle.wait(newest: { screen(clock) }, now: { clock },
                                                   sleep: { clock += 0.01 })) ?? false
            return (settled, clock - 10)
        }
        let old = frame(9, 0)
        // A page that paints at +0.1 s and +0.3 s, then holds still, is loaded 0.25 s after the last paint.
        let (loaded, loadTime) = await run(maximum: 0.9) { t in
            t < 10.1 ? old : t < 10.3 ? frame(10.1, 100) : frame(10.3, 200)
        }
        check(loaded && abs(loadTime - 0.55) < 0.03, "open ends 0.25 s after the screen stops changing (\(loadTime))")

        // A fast change still waits the 0.15 s minimum and the 0.25 s window.
        let (quick, quickTime) = await run(maximum: 0.9) { t in t < 10.01 ? old : frame(10.01, 100) }
        check(quick && abs(quickTime - 0.26) < 0.015, "fast change still honours minimum and window (\(quickTime))")

        // Nothing changes: the full maximum (the old fixed wait), reported as not settled.
        let (idle, idleTime) = await run(maximum: 0.9) { _ in old }
        check(!idle && abs(idleTime - 0.9) < 0.015, "unchanged screen waits the full maximum")
        let (empty, emptyTime) = await run(maximum: 0.7) { _ in nil }
        check(!empty && abs(emptyTime - 0.7) < 0.015, "no frames waits the full maximum")

        // Keeps changing (animation, spinner): capped at the maximum.
        let (busy, busyTime) = await run(maximum: 0.9) { t in frame(t, UInt8(Int(t * 100) % 2) * 200) }
        check(!busy && abs(busyTime - 0.9) < 0.015, "constant change is capped at the maximum")

        // Page loads (open_url): blank frames need a long hold, the browser's load state decides when it reports one.
        func page(_ initial: SettleDetector, _ screen: @escaping (Double) -> StreamFrame?,
                  state: @escaping (Double) -> PageState? = { _ in nil }) async -> (SettleOutcome?, Double) {
            var clock = 10.0
            var settle = initial
            _ = try? await settle.wait(newest: { screen(clock) }, now: { clock }, page: { state(clock) },
                                       sleep: { clock += 0.01 })
            return (settle.outcome, clock - 10)
        }
        let open = SettleDetector(actionTime: 10, minimum: SettleDetector.loadMinimum,
                                  maximum: SettleDetector.pageMaximum, window: SettleDetector.pageWindow, page: true)
        let blank = StreamFrame(image: old.image, time: 10.05, signature: [UInt8](repeating: 250, count: 576))
        let painted = StreamFrame(image: old.image, time: 10.8, signature: (0..<576).map { UInt8($0 % 4 * 60) })
        check(SettleDetector.blank(blank.signature) && !SettleDetector.blank(painted.signature)
              && !SettleDetector.blank([]), "blank frames are mostly one tone")
        let (paint, paintTime) = await page(open) { t in t < 10.05 ? old : t < 10.8 ? blank : painted }
        check(paint == .stillness && abs(paintTime - 1.3) < 0.03,
              "a still blank page is not loaded; settles 0.5 s after it paints (\(paintTime))")
        let (white, whiteTime) = await page(open) { t in t < 10.05 ? old : blank }
        check(white == .stillness && abs(whiteTime - 1.55) < 0.03, "a page that stays blank needs 1.5 s still")
        let (plainBlank, plainTime) = await run(maximum: 0.9) { t in t < 10.05 ? old : blank }
        check(plainBlank && abs(plainTime - 0.31) < 0.015, "outside page mode a blank frame settles as before (\(plainTime))")

        // AX: loading holds the wait over a still screen; loaded after loading ends it early.
        let (ax, axTime) = await page(open, { t in t < 10.05 ? old : blank }) { t in t < 10.1 ? .loaded : t < 10.6 ? .loading : .loaded }
        check(ax == .loaded && abs(axTime - 0.7) < 0.03, "loaded after loading ends the wait (\(axTime))")
        let (stale, staleTime) = await page(open, { t in t < 10.05 ? old : painted }) { _ in .loaded }
        check(stale == .stillness && abs(staleTime - 0.55) < 0.03, "loaded without a load seen leaves it to the screen")
        let (stuck, stuckTime) = await page(open, { t in t < 10.05 ? old : painted }) { _ in .loading }
        check(stuck == .timeout && abs(stuckTime - 5) < 0.03, "a page that never loads is capped at 5 s")

        // A click settles fast unless the browser starts loading; then it waits for the page (capped at 5 s).
        let click = SettleDetector(actionTime: 10)
        let (fast, fastTime) = await page(click, { t in t < 10.02 ? old : painted }) { _ in .loaded }
        check(fast == .stillness && abs(fastTime - 0.08) < 0.015, "non-navigation click keeps the fast settle")
        let (nav, navTime) = await page(click, { t in t < 10.02 ? old : painted }) { t in
            t < 10.03 ? .loaded : t < 12 ? .loading : .loaded
        }
        check(nav == .loaded && abs(navTime - 2.1) < 0.03, "a click that starts a load waits for it (\(navTime))")
        let (navStuck, navStuckTime) = await page(click, { _ in old }) { t in t < 10.03 ? .loaded : .loading }
        check(navStuck == .timeout && abs(navStuckTime - 5) < 0.03, "navigation wait capped at 5 s")

        // Driver: a click in a browser probes its load state (no stream: the browser's word or the clock).
        func clicked(_ browser: ((Double) -> PageState?)?) async -> (Double, SettleNote?) {
            var clock = 0.0
            let driver = MacScreenDriver(inputIdle: { true }, dispatch: { _, _ in })
            driver.streaming = false
            driver.preflightAccessibility = { true }
            driver.now = { clock }
            driver.sleepUntil = { _ in clock += 0.025 }
            driver.pageProbe = { browser.map { state in { state(clock) } } }
            let shown = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 100, screenHeight: 100,
                                          displayOriginX: 0, displayOriginY: 0, activeApp: "", windowTitle: "")
            do { try await driver.perform(.leftClick(x: 0.5, y: 0.5), on: shown) } catch {
                check(false, "click failed: \(error)")
            }
            return (clock, driver.takeSettle())
        }
        let (plainClick, plainNote) = await clicked(nil)
        check(plainClick == 0 && plainNote == nil, "outside a browser a click returns at once, as before")
        let (loadClick, loadNote) = await clicked { $0 < 1 ? .loading : .loaded }
        check(loadNote?.outcome == .loaded && (1.05...1.3).contains(loadClick),
              "browser click waits for the page to load (\(loadClick))")
        let (idleClick, idleNote) = await clicked { _ in .loaded }
        check(idleNote?.outcome == .timeout && abs(idleClick - 0.35) < 0.03,
              "browser click without a load keeps the 0.35 s settle (\(idleClick))")
        let (slowClick, slowNote) = await clicked { _ in .loading }
        check(slowNote?.outcome == .timeout && abs(slowClick - 5) < 0.03, "browser click wait capped at 5 s")

        // Cancellation inside the wait propagates.
        var cancelled = SettleDetector(actionTime: 10, maximum: 0.9)
        do {
            _ = try await cancelled.wait(newest: { old }, now: { 10 }, sleep: { throw CancellationError() })
            check(false, "cancelled settle wait returned")
        } catch { check(error is CancellationError, "cancellation stops the settle wait") }

        // Driver without a stream: model waits keep their length on the injected clock; invalid replies cost 0.2 s.
        let screen = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 100,
                                       screenHeight: 100, displayOriginX: 0, displayOriginY: 0,
                                       activeApp: "", windowTitle: "")
        for (seconds, expected) in [(0.2, 0.2), (1.0, 1.0), (0.0, 0.2), (9.0, 9.0), (90.0, 60.0)] {
            var clock = 0.0
            let driver = MacScreenDriver(inputIdle: { true }, dispatch: { _, _ in })
            driver.streaming = false
            driver.now = { clock }
            driver.sleepUntil = { _ in clock += 0.025 }
            do {
                try await driver.perform(.wait(seconds: seconds), on: screen)
                check(abs(clock - expected) < 0.03, "wait \(seconds) s without a stream lasts \(expected) s (\(clock))")
            } catch { check(false, "wait failed: \(error)") }
        }
        let stopping = MacScreenDriver(inputIdle: { true }, dispatch: { _, _ in })
        stopping.sleepUntil = { [weak stopping] _ in stopping?.cancel() }
        do {
            try await stopping.perform(.wait(seconds: 3), on: screen)
            check(false, "cancelled wait finished")
        } catch { check(error is CancellationError, "stop cancels a model wait") }
    }

    private static func fallback() async {
        struct Failure: Error {}
        let policy = StreamFallback()
        var drops = 0
        policy.onFailure = { drops += 1 }
        var attempts = 0
        func stream(_ fail: Bool) -> () async throws -> Int {
            { attempts += 1; if fail { throw Failure() }; return 1 }
        }
        let shot: () async throws -> Int = { 2 }
        do {
            check(try await policy.image(stream: stream(false), oneShot: shot) == 1, "stream frame")
            check(try await policy.image(stream: stream(true), oneShot: shot) == 2 && attempts == 3,
                  "error restarts the stream once, then a screenshot")
            check(try await policy.image(stream: stream(false), oneShot: shot) == 2 && attempts == 3,
                  "later captures stay on screenshots")
            check(policy.failures == 2 && drops == 2, "each failure drops the stream")
        } catch { check(false, "unexpected fallback failure \(error)") }

        let cancelled = StreamFallback()
        do {
            _ = try await cancelled.image(stream: { throw CancellationError() }, oneShot: shot)
            check(false, "cancellation must not fall back")
        } catch {
            check(error is CancellationError && cancelled.failures == 0, "cancellation is not a stream failure")
        }
    }

    static func main() async {
        coordinates()
        images()
        keys()
        unicode()
        await typing()
        await idleGuard()
        apps()
        await permissions()
        await clicks()
        await drags()
        await richInput()
        frames()
        await settleWaits()
        await fallback()
        await cancellation()
        print("ScreenDriver offline checks (coordinates, wheel, JPEG, idle input, keys, Unicode, typing, idle guard, apps, permissions, clicks, drags, frame cache, settle, settle waits, fallback, cancellation)")
        print("\(passed) passed, \(failed) failed, 0 skipped, 0 filtered")
        if failed > 0 { exit(1) }
    }
}
