import AppKit
import CoreGraphics

/// Synthetic mouse and keyboard input for MacScreenDriver. `perform` has already settled the screen,
/// checked Accessibility and waited for the user's hands to be idle.
extension MacScreenDriver {
    static let dragSteps = 15
    /// Gap between drag events, so apps see a real drag rather than a jump.
    static let dragGap: Duration = .milliseconds(12)

    func input(_ action: VisionAction, on observation: VisionObservation, token: UUID) async throws {
        switch action {
        case let .leftClick(x, y, modifiers):
            try click(x, y, button: .left, count: 1, modifiers: modifiers, on: observation, token: token)
        case let .doubleClick(x, y, modifiers):
            try click(x, y, button: .left, count: 2, modifiers: modifiers, on: observation, token: token)
        case let .tripleClick(x, y, modifiers):
            try click(x, y, button: .left, count: 3, modifiers: modifiers, on: observation, token: token)
        case let .rightClick(x, y, modifiers):
            try click(x, y, button: .right, count: 1, modifiers: modifiers, on: observation, token: token)
        case let .middleClick(x, y):
            try click(x, y, button: .center, count: 1, modifiers: [], on: observation, token: token)
        case let .move(x, y):
            _ = try move(x, y, on: observation, token: token)
        case let .drag(x, y, toX, toY, path, modifiers):
            let waypoints = [(x, y)] + path.map { (Double($0.x), Double($0.y)) } + [(toX, toY)]
            try await drag(through: waypoints, modifiers: modifiers, on: observation, token: token)
        case let .type(text, submit):
            try await type(text, submit: submit, token: token)
        case .key(let keys):
            guard let key = keys.last,
                  let event = ScreenGuard.keyEvent(modifiers: Array(keys.dropLast()), key: key)
            else { throw VisionFailure.message("Unsupported key combination.") }
            try press(event.keyCode, flags: event.flags, token: token)
        case let .scroll(x, y, dy, dx):
            let point = try move(x ?? 0.5, y ?? 0.5, on: observation, token: token)
            // wheel2 is horizontal; keep the single-wheel event when there is no sideways part.
            guard let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: dx == 0 ? 1 : 2,
                                      wheel1: ScreenGuard.wheelDelta(dy: dy), wheel2: ScreenGuard.wheelDelta(dy: dx),
                                      wheel3: 0)
            else { throw VisionFailure.message("Couldn’t create a scroll event.") }
            wheel.location = point
            try post(wheel, token: token)
        case .openURL, .openApp, .wait, .answer, .done, .tool:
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
                       on observation: VisionObservation, token: UUID) throws {
        guard let flags = ScreenGuard.flags(modifiers) else { throw VisionFailure.message("Unsupported modifier keys.") }
        let point = try move(x, y, on: observation, token: token)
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
            do { try post(down, release: up, flags: flags, token: token) } catch {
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
                      on screen: VisionObservation, token: UUID) async throws {
        guard let flags = ScreenGuard.flags(modifiers) else { throw VisionFailure.message("Unsupported modifier keys.") }
        // Validate every point before any event.
        let points = try waypoints.map { try point($0.0, $0.1, on: screen) }
        let origin = try move(waypoints[0].0, waypoints[0].1, on: screen, token: token)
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
        try post(down, flags: flags, token: token)
        for moved in glide {
            try? await sleepUntil(.now + Self.dragGap)
            guard isCurrent(token) else { break }
            dispatch(moved, nil)
            up.location = moved.location
        }
        dispatch(up, nil)
        releaseModifiers(flags)
        try check(token)
        onClick(points[points.count - 1])
        try check(token)
    }

    private func isCurrent(_ token: UUID) -> Bool { (try? check(token)) != nil }

    private func type(_ text: String, submit: Bool, token: UUID) async throws {
        for segment in try ScreenGuard.typeSegments(text) {
            switch segment {
            case .text(let chunks):
                try await awaitIdle(token)
                for chunk in chunks {
                    try press(0, units: chunk, token: token)
                    try await pause(.milliseconds(25), token: token)
                }
            case .lineBreak:
                try press(36, flags: .maskShift, token: token)
                try await pause(.milliseconds(25), token: token)
            case .tab:
                try press(48, token: token)
                try await pause(.milliseconds(25), token: token)
            }
        }
        if submit {
            try await awaitIdle(token)
            try press(36, token: token)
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

    private func move(_ x: Double, _ y: Double, on screen: VisionObservation, token: UUID) throws -> CGPoint {
        let point = try point(x, y, on: screen)
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                 mouseCursorPosition: point, mouseButton: .left)
        else { throw VisionFailure.message("Couldn’t move the pointer.") }
        try post(move, token: token)
        return point
    }

    private func press(_ code: CGKeyCode, flags: CGEventFlags = [], units: [UniChar] = [], token: UUID) throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else { throw VisionFailure.message("Couldn’t create a keyboard event.") }
        for event in [down, up] where !units.isEmpty {
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        try post(down, release: up, flags: flags, token: token)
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

    private func post(_ event: CGEvent, release: CGEvent? = nil, flags: CGEventFlags = [], token: UUID) throws {
        try requireAccessibility()
        event.flags = flags
        release?.flags = flags
        try check(token)
        dispatch(event, release)
    }
}
