import AppKit
import CoreGraphics

/// Passed through screen-driver decorators without changing the provider protocol.
/// Only the local run controls may arm a single retry. A partial action is never replayed.
struct InputHandoff: LocalizedError, RecoverableError {
    let reason: String
    var allow: (@MainActor @Sendable () -> Bool)?
    var errorDescription: String? { reason }
    var recoveryOptions: [String] { allow == nil ? [] : ["I’ve handled it, continue", "Allow once"] }

    func attemptRecovery(optionIndex: Int) -> Bool {
        guard optionIndex == 1, let allow else { return false }
        return MainActor.assumeIsolated { allow() }
    }
}

@MainActor final class InputReview {
    struct Approval: Equatable {
        let action: VisionAction
        let pid: pid_t?
        let target: InputTarget
    }

    private let action: VisionAction
    private let approval: Approval?
    private var started = false
    private var granted = false
    private let card: Bool
    private let numeric: Bool

    init(_ action: VisionAction, _ approval: Approval?) {
        self.action = action
        self.approval = approval
        if case .type(let text, _) = action {
            card = Self.containsCard(text)
            let digits = text.unicodeScalars.filter {
                !$0.properties.isWhitespace && $0.properties.generalCategory != .dashPunctuation &&
                    $0.properties.generalCategory != .control
            }
            numeric = digits.count >= 3 && digits.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        } else {
            card = false
            numeric = false
        }
    }

    static func containsCard(_ text: String) -> Bool {
        var digits: [Int] = []
        func valid() -> Bool {
            guard (13...19).contains(digits.count) else { return false }
            var sum = 0
            for (index, digit) in digits.reversed().enumerated() {
                let value = index.isMultiple(of: 2) ? digit : digit * 2
                sum += value > 9 ? value - 9 : value
            }
            return sum.isMultiple(of: 10)
        }
        for scalar in text.unicodeScalars {
            if let digit = Character(scalar).wholeNumberValue, digit < 10 {
                digits.append(digit)
            } else if scalar == "\t" || CharacterSet.newlines.contains(scalar) ||
                        (scalar != "-" && !CharacterSet.whitespaces.contains(scalar) && !CharacterSet.controlCharacters.contains(scalar)) {
                if valid() { return true }
                digits.removeAll(keepingCapacity: true)
            }
        }
        return valid()
    }

    // Whole labels, optionally with an amount. "Display", "Payment settings" and "Transfer history" are navigation.
    private static let payment = try! NSRegularExpression(
        pattern: #"^\s*(?:pay(?:\s+now)?|place\s+(?:your\s+)?order|buy\s+now|confirm\s+(?:payment|purchase|transfer|order)|transfer(?:\s+(?:money|funds|now))?|submit\s+(?:payment|order)|complete\s+(?:purchase|payment)|send\s+money)(?:\s+[(]?(?:\p{Sc}|[a-z]{3}\s+)?\s*\d[\d,.]*(?:\s*[a-z]{3})?[)]?)?\s*[.!…]?\s*$"#,
        options: [.caseInsensitive])
    private static let cardNumber = try! NSRegularExpression(
        pattern: #"\b(?:card[\s_-]*(?:number|no\b|num\b)|cc[\s_-]*(?:number|num))\b|\bcard\s*#"#,
        options: [.caseInsensitive])
    private static let code = try! NSRegularExpression(
        pattern: #"\b(?:cvv2?|cvc2?|cid|cc-csc|(?:card[\s_-]*)?security[\s_-]*code|card\s+verification\s+(?:code|value))\b"#,
        options: [.caseInsensitive])
    /// The same card and payment tests for a step judged without the driver, as the recipe recorder does.
    static func protects(_ action: VisionAction, label: String?) -> Bool {
        if case .type(let text, _) = action, containsCard(text) { return true }
        guard let label else { return false }
        return [cardNumber, code, payment].contains { matches($0, label) }
    }

    private static func matches(_ regex: NSRegularExpression, _ label: String) -> Bool {
        regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
    }

    func check(_ driver: MacScreenDriver, pid: pid_t?, point: CGPoint?, key: CGKeyCode? = nil,
               preview: Bool = false) throws {
        let typing: Bool
        let enter = key == 36
        switch action {
        case .type:
            typing = !enter && key != 48
        case .key(let keys):
            guard let combo = VisionKeyValidator.normalizeCombo(keys) else { return }
            typing = ((combo.key.count == 1 || combo.key == "space") &&
                      !combo.modifiers.contains("cmd") && !combo.modifiers.contains("ctrl")) ||
                (combo.key == "v" && combo.modifiers.contains("cmd"))
        default:
            typing = false
        }
        guard point != nil || typing || enter || key == 49 || card || approval != nil else {
            started = true
            return
        }
        let target = driver.inputTarget(pid, point, enter)
        let cardField = target.labels.contains { Self.matches(Self.cardNumber, $0) }
        let codeField = target.labels.contains { Self.matches(Self.code, $0) }
        let identified = target.id != nil && target.labels.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        // No AX reply after a click into a secure field isn't evidence that focus moved.
        if target.secure || cardField || codeField {
            driver.sensitiveFocus = (pid, target.id)
        } else if point == nil, let last = driver.sensitiveFocus,
                  pid != last.pid || (target.id != nil && last.id != nil && target.id != last.id) ||
                  (last.id == nil && identified) {
            driver.sensitiveFocus = nil
        }
        let candidate = Approval(action: action, pid: pid, target: target)
        if let approval {
            guard approval == candidate else {
                throw InputHandoff(reason: "The target changed. Finish this step yourself before continuing.")
            }
            return
        }
        let reason: String
        if typing && target.secure {
            reason = "Type in a secure field"
        } else if card {
            reason = "Type a possible card number"
        } else if typing && cardField {
            reason = "Type in a card number field"
        } else if typing && codeField {
            reason = "Type in a card security code field"
        } else if typing && driver.sensitiveFocus != nil {
            reason = "Type where a secure or payment field was last detected"
        } else if typing && numeric && !identified {
            reason = "Type digits in an unidentified field"
        } else if (point != nil || enter || key == 49),
                  let label = target.labels.first(where: { Self.matches(Self.payment, $0) }) {
            reason = "Press “\(label.prefix(80))” to make a payment"
        } else {
            if !preview { started = true }
            return
        }
        guard !started, target.id != nil else {
            throw InputHandoff(reason: "\(reason)? Please handle this step yourself, then continue.")
        }
        let submit = if case .type(_, true) = action { " and press Return" } else { "" }
        throw InputHandoff(reason: "\(reason)\(submit)? Handle it yourself or allow this action once.") { [weak driver] in
            guard let driver, !self.granted else { return false }
            self.granted = true
            driver.approvedInput = candidate
            return true
        }
    }
}

/// What one replayed action still needs once the driver has finished waiting. Task-local, so it reaches the driver
/// through decorators and ends with its action, even one that is cancelled or fails. Ordinary actions have none.
@MainActor final class ReplayGuard {
    /// The app, site or focus is no longer what the saved task needs. Nothing more was sent.
    struct Changed: Error {}
    @TaskLocal static var current: ReplayGuard?

    private var needsFocus: Bool
    private let holds: () async -> Bool
    private var pid: pid_t?
    private var focus: AnyHashable?

    /// `holds` reads the screen again. `needsFocus`: the action goes to the focused control.
    init(needsFocus: Bool, holds: @escaping () async -> Bool) {
        self.needsFocus = needsFocus
        self.holds = holds
    }

    /// After the driver's waits. Notes the app and focused control first, so a change during the read shows up in `check`.
    func arm(_ driver: MacScreenDriver) async throws {
        pid = driver.privacy.frontmost()?.pid
        focus = needsFocus ? driver.inputTarget(pid, nil, false).id : nil
        guard await holds() else { throw Changed() }
        try check(driver)
    }

    /// Right before every event.
    func check(_ driver: MacScreenDriver) throws {
        guard let pid, driver.privacy.frontmost()?.pid == pid else { throw Changed() }
        guard needsFocus else { return }
        guard let focus, driver.inputTarget(pid, nil, false).id == focus else { throw Changed() }
    }

    /// A typed Tab moves the focus on purpose. Only the app is compared from there on.
    func movedFocus() { needsFocus = false }
}

/// Synthetic mouse and keyboard input for MacScreenDriver. `perform` has already settled the screen,
/// checked Accessibility and waited for the user's hands to be idle.
extension MacScreenDriver {
    static let dragSteps = 15
    /// Gap between drag events, so apps see a real drag rather than a jump.
    static let dragGap: Duration = .milliseconds(12)

    func input(_ action: VisionAction, on observation: VisionObservation, token: UUID, review: InputReview) async throws {
        switch action {
        case let .leftClick(x, y, modifiers):
            try click(x, y, button: .left, count: 1, modifiers: modifiers, on: observation, token: token, review: review)
        case let .doubleClick(x, y, modifiers):
            try click(x, y, button: .left, count: 2, modifiers: modifiers, on: observation, token: token, review: review)
        case let .tripleClick(x, y, modifiers):
            try click(x, y, button: .left, count: 3, modifiers: modifiers, on: observation, token: token, review: review)
        case let .rightClick(x, y, modifiers):
            try click(x, y, button: .right, count: 1, modifiers: modifiers, on: observation, token: token, review: review)
        case let .middleClick(x, y):
            try click(x, y, button: .center, count: 1, modifiers: [], on: observation, token: token, review: review)
        case let .move(x, y):
            _ = try move(x, y, on: observation, token: token)
        case let .drag(x, y, toX, toY, path, modifiers):
            let waypoints = [(x, y)] + path.map { (Double($0.x), Double($0.y)) } + [(toX, toY)]
            try await drag(through: waypoints, modifiers: modifiers, on: observation, token: token, review: review)
        case let .type(text, submit):
            try await type(text, submit: submit, token: token, review: review)
        case .key(let keys):
            guard let key = keys.last,
                  let event = ScreenGuard.keyEvent(modifiers: Array(keys.dropLast()), key: key)
            else { throw VisionFailure.message("Unsupported key combination.") }
            try press(event.keyCode, flags: event.flags, token: token, review: review)
        case let .scroll(x, y, dy, dx):
            let point = try move(x ?? 0.5, y ?? 0.5, on: observation, token: token)
            // wheel2 is horizontal; keep the single-wheel event when there is no sideways part.
            guard let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: dx == 0 ? 1 : 2,
                                      wheel1: ScreenGuard.wheelDelta(dy: dy), wheel2: ScreenGuard.wheelDelta(dy: dx),
                                      wheel3: 0)
            else { throw VisionFailure.message("Couldn’t create a scroll event.") }
            wheel.location = point
            try post(wheel, token: token)
        case .openURL, .openApp, .wait, .answer, .done, .tool, .appTool:
            return
        }
    }

    private static func mouseTypes(_ button: CGMouseButton) -> (down: CGEventType, up: CGEventType, dragged: CGEventType) {
        switch button {
        case .right: (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case .left: (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
        default: (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
        }
    }

    private func click(_ x: Double, _ y: Double, button: CGMouseButton, count: Int, modifiers: [String],
                       on observation: VisionObservation, token: UUID, review: InputReview) throws {
        guard let flags = ScreenGuard.flags(modifiers) else { throw VisionFailure.message("Unsupported modifier keys.") }
        let point = try move(x, y, on: observation, token: token, review: review)
        let types = Self.mouseTypes(button)
        for state in 1...count {
            guard let down = CGEvent(mouseEventSource: source, mouseType: types.down,
                                     mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: source, mouseType: types.up,
                                   mouseCursorPosition: point, mouseButton: button)
            else { throw VisionFailure.message("Couldn’t create a click.") }
            for event in [down, up] {
                event.setIntegerValueField(.mouseEventClickState, value: Int64(state))
                event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
            }
            do { try post(down, release: up, flags: flags, token: token, review: review) } catch {
                releaseModifiers(flags)
                throw error
            }
        }
        releaseModifiers(flags)
        try check(token)
        onClick(point)
        try check(token)
    }

    // Press, glide through each waypoint in small steps so apps see a real drag, then release. Once the
    // button is down the release (and any held modifier) is always posted, even on cancellation.
    private func drag(through waypoints: [(Double, Double)], modifiers: [String],
                      on screen: VisionObservation, token: UUID, review: InputReview) async throws {
        guard let flags = ScreenGuard.flags(modifiers) else { throw VisionFailure.message("Unsupported modifier keys.") }
        // Validate every point before any event.
        let points = try waypoints.map { try point($0.0, $0.1, on: screen) }
        let origin = points[0]
        func event(_ type: CGEventType, _ at: CGPoint) throws -> CGEvent {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at,
                                      mouseButton: .left) else { throw VisionFailure.message("Couldn’t create a drag.") }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.flags = flags
            return event
        }
        // A straight drag keeps 15 steps; a path shares them out, at least two per leg, ending on each waypoint.
        let legs = points.count - 1
        let perLeg = max(2, Int((Double(Self.dragSteps) / Double(legs)).rounded(.up)))
        let glide = try (1...legs).flatMap { leg in
            let (from, to) = (points[leg - 1], points[leg])
            let steps = legs == 1 ? Self.dragSteps : perLeg
            return try (1...steps).map { step in
                let t = Double(step) / Double(steps)
                return try event(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t,
                                                            y: from.y + (to.y - from.y) * t))
            }
        }
        let down = try event(.leftMouseDown, origin)
        let up = try event(.leftMouseUp, origin)
        let list = try privacy.snapshot(local: isLocal)
        try list.requirePublic(at: origin)
        for moved in glide { try list.requirePublic(at: moved.location) }
        _ = try move(waypoints[0].0, waypoints[0].1, on: screen, token: token, review: review)
        try post(down, flags: flags, token: token, review: review)
        do {
            // On refusal or cancellation release at the last verified point.
            defer {
                dispatch(up, nil)
                releaseModifiers(flags)
            }
            for moved in glide {
                try? await sleepUntil(.now + Self.dragGap)
                try check(token)
                try privacy.snapshot(local: isLocal).requirePublic(at: moved.location)
                dispatch(moved, nil)
                up.location = moved.location
            }
        }
        try check(token)
        onClick(points[points.count - 1])
        try check(token)
    }

    private func type(_ text: String, submit: Bool, token: UUID, review: InputReview) async throws {
        for segment in try ScreenGuard.typeSegments(text) {
            switch segment {
            case .text(let chunks):
                try await awaitIdle(token)
                for chunk in chunks {
                    try press(0, units: chunk, token: token, review: review)
                    try await pause(.milliseconds(25), token: token)
                }
            case .lineBreak:
                try press(36, flags: .maskShift, token: token, review: review)
                try await pause(.milliseconds(25), token: token)
            case .tab:
                try press(48, token: token, review: review)
                ReplayGuard.current?.movedFocus()
                try await pause(.milliseconds(25), token: token)
            }
        }
        if submit {
            try await awaitIdle(token)
            try press(36, token: token, review: review)
        }
    }

    func point(_ x: Double, _ y: Double, on screen: VisionObservation) throws -> CGPoint {
        guard var point = ScreenGuard.screenPoint(nx: x, ny: y, originX: screen.displayOriginX,
                                                  originY: screen.displayOriginY, width: screen.screenWidth,
                                                  height: screen.screenHeight) else {
            throw VisionFailure.message("The pointer target is outside the screen.")
        }
        // The normalized right/bottom boundary can be the next display's first point.
        point.x = min(point.x, screen.displayOriginX + Double(screen.screenWidth - 1))
        point.y = min(point.y, screen.displayOriginY + Double(screen.screenHeight - 1))
        return point
    }

    private func move(_ x: Double, _ y: Double, on screen: VisionObservation, token: UUID,
                      review: InputReview? = nil) throws -> CGPoint {
        let point = try point(x, y, on: screen)
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left)
        else { throw VisionFailure.message("Couldn’t move the pointer.") }
        try post(move, token: token, review: review)
        return point
    }

    private func press(_ code: CGKeyCode, flags: CGEventFlags = [], units: [UniChar] = [], token: UUID, review: InputReview) throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else { throw VisionFailure.message("Couldn’t create a keyboard event.") }
        for event in [down, up] where !units.isEmpty {
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        try post(down, release: up, flags: flags, token: token, review: review)
        releaseModifiers(flags)
    }

    static let modifierKeys: [(flag: CGEventFlags, code: CGKeyCode)] = [
        (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59), (.maskCommand, 55)
    ]

    // HID-level events with modifier flags latch those modifiers system-wide until a release
    // arrives, so lift each one explicitly. Always sent once the combo was posted.
    private func releaseModifiers(_ flags: CGEventFlags) {
        var held = flags
        for (flag, code) in Self.modifierKeys where held.contains(flag) {
            held.remove(flag)
            guard let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { continue }
            up.flags = held
            dispatch(up, nil)
        }
    }

    private func post(_ event: CGEvent, release: CGEvent? = nil, flags: CGEventFlags = [], token: UUID,
                      review: InputReview? = nil) throws {
        try requireAccessibility()
        event.flags = flags
        release?.flags = flags
        try check(token)
        let list = try privacy.snapshot(local: isLocal)
        if event.type == .keyDown {
            let app = privacy.frontmost()
            try list.requirePublic(focus: app)
            try review?.check(self, pid: app?.pid, point: nil,
                              key: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)))
        } else {
            try list.requirePublic(at: event.location)
            if let review {
                let own = ProcessInfo.processInfo.processIdentifier
                let hit = list.windows.first { $0.pid != own && $0.bounds.contains(event.location) }
                // Check before even moving the cursor and again in case hover changed the button.
                try review.check(self, pid: hit?.pid, point: event.location, preview: event.type == .mouseMoved)
            }
        }
        try check(token)
        try ReplayGuard.current?.check(self)
        dispatch(event, release)
    }
}
