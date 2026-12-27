import CoreGraphics
import Foundation

// Reflex in the run loop: fake client, driver, controls and clock. No sleeps, no screen, no network.

private func control(_ id: Int, _ role: String, _ label: String, x: Double, y: Double,
                     focused: Bool = false) -> ScreenControl {
    ScreenControl(id: id, role: role, label: label, value: nil, x: x, y: y, width: 0.1, height: 0.04, focused: focused)
}

private func screen(_ controls: [ScreenControl], app: String = "com.example.mail") -> ControlMap {
    ControlMap(controls: controls, activeApp: "Mail", bundleID: app, windowTitle: "Mail", page: nil)
}

private func click(_ c: ScreenControl) -> VisionAction {
    .leftClick(x: Double(c.center.x), y: Double(c.center.y))
}

private let next = control(1, "button", "Next", x: 0.1, y: 0.1)
private let page2 = control(5, "link", "Page 2", x: 0.3, y: 0.3)
private let before = screen([next])
private let after = screen([next, page2])
private func target(_ c: ScreenControl, index: Int? = nil) -> ControlTarget {
    ControlTarget(role: c.role, label: c.label, index: index)
}
private let appearsPage2 = StepExpectation.appears(target(page2))
private let placeholder = VisionAction.leftClick(x: 0, y: 0)

private struct Payment: LocalizedError, RecoverableError {
    var errorDescription: String? { "Press “Pay” to make a payment" }
    var recoveryOptions: [String] { [] }
    func attemptRecovery(optionIndex: Int) -> Bool { false }
}

private final class Bodies: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Data] = []
    var list: [Data] { lock.withLock { all } }
    func add(_ body: Data?) -> Int { lock.withLock { all.append(body ?? Data()); return all.count } }
}

@MainActor private final class Rig: ProgramClient, ScreenDriver, ControlReading {
    enum Reply {
        case steps([ProgramStep], hold: Int? = nil, fail: VisionFailure? = nil)
        case directive(VisionDirective)
        case recipe(RecipeCall)
    }

    var replies: [Reply] = []
    var requests: [ProgramRequest] = []
    var stepCalls = 0
    var performed: [VisionAction] = []
    var openDuringPerform: [Bool] = []
    var reads = 0
    var states: [VisionRunState] = []
    var clock = 100.0
    /// When the last action ran, and how long the model takes before its first step.
    var acted = 0.0, thinking = 0.0
    /// The screen's controls as the fake Accessibility tree reports them now.
    var map: () -> ControlMap? = { nil }
    var onPerform: (VisionAction) throws -> Void = { _ in }
    var onState: (VisionRunState) -> Void = { _ in }
    /// The real driver behind this one, for tests of its own waits and events.
    var base: MacScreenDriver?
    private var replyOpen = false
    private var gate: CheckedContinuation<Void, Never>?

    func makeLoop(programs: Bool = true, learning: Bool = false, settings: ReflexSettings? = nil,
                  directory: URL, trace: StepTrace? = nil) -> VisionLoop {
        let reflex = settings ?? ReflexSettings(programs: programs, learning: learning, attendedBambooed: true)
        let loop = VisionLoop(client: self, driver: self, maxSteps: 12, trace: trace, reflex: reflex, controls: self,
                              recipeDirectory: directory)
        loop.now = { [unowned self] in clock }
        loop.sleep = { [unowned self] in clock += $0 }
        loop.onStateChange = { [unowned self] state in
            states.append(state)
            onState(state)
        }
        return loop
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
              history: [String], stepNumber: Int) async throws -> VisionStepResult {
        stepCalls += 1
        return VisionStepResult(model: "m", thought: "", action: .done(success: true, text: "Plain"))
    }

    func program(_ request: ProgramRequest,
                 onStep: @escaping @MainActor (Int, ProgramStep) -> Void) async throws -> ProgramReply {
        requests.append(request)
        clock += thinking
        guard !replies.isEmpty else {
            return ProgramReply(model: "m", thought: "Finished", body: .directive(.action(.done(success: true, text: "Finished"))))
        }
        switch replies.removeFirst() {
        case .steps(let steps, let hold, let fail):
            for (index, step) in steps.enumerated() {
                onStep(index, step)
                try Task.checkCancellation()
                if hold == index {
                    replyOpen = true
                    await withCheckedContinuation { gate = $0 }
                    replyOpen = false
                    try Task.checkCancellation()
                }
            }
            if let fail { throw fail }
            return ProgramReply(model: "m", thought: "plan", body: .steps(steps))
        case .recipe(let call): return ProgramReply(model: "m", thought: "", body: .recipe(call))
        case .directive(let directive):
            return ProgramReply(model: "m", thought: "t", body: .directive(directive))
        }
    }

    func capture() async throws -> VisionObservation {
        VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data([2]), screenWidth: 1440, screenHeight: 900,
                          displayOriginX: 0, displayOriginY: 0, activeApp: "Mail", windowTitle: "Mail")
    }

    func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
        performed.append(action)
        acted = clock
        openDuringPerform.append(replyOpen)
        if let gate {
            self.gate = nil
            gate.resume()
        }
        try onPerform(action)
        try await base?.perform(action, on: observation)
    }

    func cancel() { base?.cancel() }

    func controls() async -> ControlMap? {
        reads += 1
        return map()
    }

    /// The `after` screen once anything was clicked.
    func pages() {
        map = { [unowned self] in performed.isEmpty ? before : after }
    }
}

@MainActor enum ProgramRunnerTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reflex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func history(_ rig: Rig, _ request: Int, contains text: String) -> Bool {
        rig.requests.indices.contains(request) && rig.requests[request].history.contains { $0.contains(text) }
    }

    static func run(_ passed: (String) -> Void) async throws {
        try await typingTargets(passed)
        try await replayContext(passed)
        try await replayTiming(passed)
        try await scrolling(passed)
        try await evidence(passed)
        try await programs(passed)
        try await interruptions(passed)
        try await recipes(passed)
        try await waiting(passed)
        try await seen(passed)
        try await selection(passed)
        try await lateControls(passed)
        try await modelTime(passed)
        try await shortcutReplay(passed)
        try await historyLimit(passed)
        try await failedReads(passed)
        try await switchesOff(passed)
    }

    private static func typingTargets(_ passed: (String) -> Void) async throws {
        let typed = VisionAction.type(text: "x", submit: false)
        let wheel = VisionAction.scroll(x: 0.1, y: 0.1, dy: 320, dx: 0)
        var failures: [String] = []
        for label in ["Send", "Delete"] {
            let dir = try folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let button = control(4, "button", label, x: 0.4, y: 0.1, focused: true)
            let goal = "Type x into " + label
            let step = ProgramStep(action: typed, target: target(button))
            // Seed a previously saved task without running its unsafe step to teach it.
            let recorded = ExecutedStep(action: typed, control: button, map: screen([button]),
                                        expect: .focused(target(button)), met: true, protected: false)
            let recipe = try RecipeRecorder(goal: goal, mode: .bambooed, checks: ProgramRunner.checks)
                .recording(recorded).compile(ending: .done(success: true, text: ""), id: "old", now: Date()).get()
            let store = RecipeStore(directory: dir, checks: ProgramRunner.checks)
            _ = try store.learn(recipe)
            for position in ["first", "second", "replay"] {
                let rig = Rig()
                rig.map = { [unowned rig] in
                    position == "second" && rig.performed.isEmpty ? before : screen([next, button])
                }
                if position == "first" {
                    rig.replies = [.steps([ProgramStep(action: typed, controlID: button.id)])]
                } else if position == "second" {
                    rig.replies = [.steps([ProgramStep(action: wheel, expect: .appears(target(button))), step])]
                }
                let replay = position == "replay"
                _ = try await rig.makeLoop(learning: replay, directory: dir).run(goal: goal, status: { _ in })
                if rig.performed != (position == "second" ? [wheel] : [])
                    || !history(rig, replay ? 0 : 1, contains: "only type into a text field") {
                    failures.append("\(label) \(position): \(rig.performed)")
                }
            }
        }
        precondition(failures.isEmpty, failures.joined(separator: "; "))
        passed("targeted typing rejects Send and Delete first, second and in replay")
    }

    /// What the user does while the real driver waits or types.
    @MainActor private final class Desk {
        var app = "browser", site = "a.test/edit", focus = "Name"
        var readable = true, identified = true, held = false
        var events: [CGEvent] = []
        var sleeps = 0
        var onSleep: () -> Void = {}
        var onEvent: (CGEvent) -> Void = { _ in }

        var map: ControlMap? {
            guard readable else { return nil }
            let fields = ["Name", "Other"].enumerated().map { index, label in
                control(index + 1, "field", label, x: 0.1 + 0.3 * Double(index), y: 0.1, focused: focus == label)
            }
            return ControlMap(controls: fields, activeApp: app, bundleID: app, windowTitle: "", page: site)
        }
        var pid: pid_t { app == "browser" ? 900_001 : 900_002 }

        /// The real driver with a fake clock, keyboard, front app and Accessibility tree.
        func driver(_ rig: Rig) -> MacScreenDriver {
            let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let windows = [ScreenWindow(pid: 900_001, bundleID: "browser", bounds: bounds, title: "A"),
                           ScreenWindow(pid: 900_002, bundleID: "other", bounds: bounds, title: "B")]
            let driver = MacScreenDriver(
                privacy: ScreenPrivacySource(policy: { ScreenPrivacy() }, windows: { windows }, frontmost: { [unowned self] in
                    ScreenFrontApp(pid: pid, bundleID: app, name: app)
                }), inputIdle: { [unowned self] in !held }, dispatch: { [unowned self] event, release in
                    events += [event] + (release.map { [$0] } ?? [])
                    onEvent(event)
                })
            driver.preflightAccessibility = { true }
            driver.now = { [unowned rig] in rig.clock }
            driver.sleepUntil = { [unowned self, unowned rig] _ in
                rig.clock += 0.05
                sleeps += 1
                onSleep()
            }
            driver.inputTarget = { [unowned self] _, point, _ in
                InputTarget(id: identified ? AnyHashable(point == nil ? focus : "pointer") : nil, labels: [focus])
            }
            return driver
        }
    }

    private static func replayTiming(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecipeStore(directory: dir, checks: ProgramRunner.checks)
        let paste = VisionAction.key(keys: ["cmd", "v"])
        let words = String(repeating: "abcde", count: 10) // three key events of at most 20 characters
        let write = VisionAction.type(text: words, submit: true), writeGoal = "Write " + words
        let name = Desk().map!.controls[0]
        func seed(_ goal: String, _ action: VisionAction, untargeted: Bool) throws {
            let step = ExecutedStep(action: action, control: name, map: Desk().map!, expect: .appears(target(name)),
                                    met: true, protected: false, untargeted: untargeted)
            _ = try store.learn(RecipeRecorder(goal: goal, mode: .bambooed, checks: ProgramRunner.checks).recording(step)
                .compile(ending: .done(success: true, text: ""), id: untargeted ? "paste" : "write", now: Date()).get())
        }
        try seed("Paste", paste, untargeted: true)
        try seed(writeGoal, write, untargeted: false)

        var errors: [String] = []
        /// Replays with the real driver. `downs` are the key and button presses that may reach the Mac.
        @discardableResult
        func replay(_ what: String, _ goal: String, downs: Int, stops: Bool = true,
                    _ setUp: (Desk, Rig) -> Void) async throws -> (Desk, Rig) {
            let desk = Desk(), rig = Rig()
            rig.map = { desk.map }
            rig.base = desk.driver(rig)
            setUp(desk, rig)
            let loop = rig.makeLoop(learning: true, directory: dir)
            rig.onState = { if case .asking = $0 { loop.resume(note: ProgramRunner.allow) } }
            _ = try await loop.run(goal: goal, status: { _ in })
            let sent = desk.events.filter { [.keyDown, .leftMouseDown].contains($0.type) }.count
            if sent != downs || downs == 0 && !desk.events.isEmpty { errors.append("\(what): \(sent) presses, \(desk.events.count) events") }
            let told = history(rig, 0, contains: "app, site or focus changed")
            if told != stops || rig.requests.isEmpty == stops { errors.append("\(what): stop reported \(told)") }
            return (desk, rig)
        }
        /// Keys are held as the driver starts, something changes, then they are released.
        func held(_ change: @escaping (Desk) -> Void) -> (Desk, Rig) -> Void {
            { desk, _ in
                desk.held = true
                desk.onSleep = { [unowned desk] in
                    if desk.sleeps == 2 { change(desk) }
                    if desk.sleeps == 4 { desk.held = false }
                }
            }
        }

        let (away, awayRig) = try await replay("app during wait", "Paste", downs: 0, held { $0.app = "other" })
        try await replay("focus during wait", "Paste", downs: 0, held { $0.focus = "Other" })
        try await replay("site during wait", "Paste", downs: 0, held { $0.site = "b.test/edit" })
        try await replay("unreadable screen", "Paste", downs: 0, held { $0.readable = false })
        try await replay("unknown focus", "Paste", downs: 0, held { $0.identified = false })
        try await replay("unchanged paste", "Paste", downs: 1, stops: false, held { _ in })
        try await replay("app before typing", writeGoal, downs: 0, held { $0.app = "other" })
        try await replay("focus before typing", writeGoal, downs: 0, held { $0.focus = "Other" })
        try await replay("unchanged typing", writeGoal, downs: 4, stops: false, held { _ in })
        try await replay("app halfway", writeGoal, downs: 1) { desk, _ in desk.onEvent = { [unowned desk] (_: CGEvent) in desk.app = "other" } }
        try await replay("focus halfway", writeGoal, downs: 1) { desk, _ in desk.onEvent = { [unowned desk] (_: CGEvent) in desk.focus = "Other" } }
        // The click that gives the field its focus, then the typing after it.
        try await replay("app before the focus click", writeGoal, downs: 0) { desk, rig in
            held { $0.app = "other" }(desk, rig)
            desk.focus = "Other"
        }
        func clickFocuses(_ desk: Desk) {
            desk.focus = "Other"
            desk.onEvent = { [unowned desk] (event: CGEvent) in if event.type == .leftMouseDown { desk.focus = "Name" } }
        }
        try await replay("click then typing", writeGoal, downs: 5, stops: false) { desk, _ in clickFocuses(desk) }
        try await replay("focus after the focus click", writeGoal, downs: 1) { desk, rig in
            clickFocuses(desk)
            rig.onPerform = { [unowned desk] action in
                guard action == write else { return }
                desk.held = true
                let start = desk.sleeps
                desk.onSleep = { [unowned desk] in
                    if desk.sleeps == start + 9 { desk.focus = "Other" }
                    if desk.sleeps == start + 11 { desk.held = false }
                }
            }
        }

        // Nothing of a stopped or cancelled replay reaches the next ordinary action.
        let shot = try await awayRig.capture()
        try await awayRig.base!.perform(paste, on: shot)
        if away.events.filter({ $0.type == .keyDown }).count != 1 { errors.append("a stopped replay blocked an ordinary key") }
        let desk = Desk(), rig = Rig()
        rig.map = { desk.map }
        rig.base = desk.driver(rig)
        let loop = rig.makeLoop(learning: true, directory: dir)
        desk.held = true
        desk.onSleep = { [unowned desk, unowned loop] in
            desk.onSleep = {}
            loop.cancel()
        }
        do {
            _ = try await loop.run(goal: "Paste", status: { _ in })
            errors.append("a cancelled replay finished")
        } catch is CancellationError {}
        (desk.held, desk.app) = (false, "other")
        if !desk.events.isEmpty { errors.append("a cancelled replay sent input") }
        try await rig.base!.perform(paste, on: shot)
        if desk.events.filter({ $0.type == .keyDown }).count != 1 { errors.append("a cancelled replay blocked an ordinary key") }
        // A typed Tab moves the focus itself: typing goes on, but still only in the same app.
        for leaves in [false, true] {
            let desk = Desk(), rig = Rig()
            let driver = desk.driver(rig)
            desk.onEvent = { [unowned desk] event in
                guard event.getIntegerValueField(.keyboardEventKeycode) == 48 else { return }
                desk.focus = "Other"
                if leaves { desk.app = "other" }
            }
            var changed = false
            do {
                try await ReplayGuard.$current.withValue(ReplayGuard(needsFocus: true) { true }) {
                    try await driver.perform(.type(text: "a\tb", submit: false), on: shot)
                }
            } catch is ReplayGuard.Changed { changed = true }
            let downs = desk.events.filter { $0.type == .keyDown }.count
            if changed != leaves || downs != (leaves ? 2 : 3) { errors.append("Tab, leaving \(leaves): \(downs) keys") }
        }
        precondition(errors.isEmpty, errors.joined(separator: "; "))
        passed("replay sends nothing once the app, site or focus changed during the driver’s waits or typing")
    }

    private static func replayContext(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecipeStore(directory: dir, checks: ProgramRunner.checks)
        let paste = VisionAction.key(keys: ["cmd", "v"])
        let space = VisionAction.key(keys: ["space"])
        func page(_ app: String = "browser", _ site: String? = "a.test/edit",
                  field: String = "Name", button: String = "Delete") -> ControlMap {
            let controls = [control(1, "field", "Name", x: 0.1, y: 0.1, focused: field == "Name"),
                            control(2, "field", "Other", x: 0.3, y: 0.1, focused: field == "Other"),
                            control(3, "button", button, x: 0.5, y: 0.1, focused: field.isEmpty)]
            return ControlMap(controls: controls, activeApp: app, bundleID: app, windowTitle: "", page: site)
        }
        func seed(_ goal: String, _ map: ControlMap, _ actions: [VisionAction]) throws {
            var recorder = RecipeRecorder(goal: goal, mode: .bambooed, checks: ProgramRunner.checks)
            for action in actions {
                let field = map.controls.first(where: \.focused)
                recorder = recorder.recording(ExecutedStep(action: action, control: field, map: map,
                    expect: field.map { .appears(target($0)) }, met: field == nil ? nil : true, protected: false))
            }
            _ = try store.learn(recorder.compile(ending: .done(success: true, text: ""), id: goal, now: Date()).get())
        }
        try seed("Paste", page(), [paste])
        try seed("Twice", page(), [paste, paste])
        try seed("Press", page(field: ""), [space])
        try seed("Elsewhere", page("other"), [paste])
        try seed("Different", page("browser", "b.test"), [paste])
        var errors: [String] = []
        func run(_ goal: String, _ map: @escaping (Rig) -> ControlMap?, _ expected: [VisionAction],
                 model: Bool = false, approvedMap: ControlMap? = nil) async throws {
            let rig = Rig()
            var approved = false
            rig.map = { [unowned rig] in approved ? approvedMap : map(rig) }
            if model { rig.replies = [.recipe(RecipeCall(id: "Paste", values: [:]))] }
            let loop = rig.makeLoop(learning: true, directory: dir)
            rig.onState = { state in
                if case .asking = state {
                    approved = true
                    loop.resume(note: ProgramRunner.allow)
                }
            }
            _ = try await loop.run(goal: goal, status: { _ in })
            if rig.performed != expected || rig.requests.isEmpty != (goal == "Paste" && expected == [paste]) {
                errors.append("\(goal): \(rig.performed), calls \(rig.requests.count)")
            }
        }
        for wrong in [page("other"), page("browser", "a.test.evil/edit"), page(""), page("browser", nil), nil] {
            try await run("Paste", { _ in wrong }, [])
        }
        try await run("Paste", { _ in page("browser", "a.test/path") }, [paste])
        try await run("Model", { $0.requests.isEmpty ? page() : page("other") }, [], model: true)
        try await run("Twice", { $0.performed.isEmpty ? page() : page(field: "Other") }, [paste])
        try await run("Twice", { $0.performed.isEmpty ? page() : page("other") }, [paste])
        try await run("Press", { _ in page(field: "") }, [], approvedMap: page(field: "", button: "Other"))
        if store.list().contains(where: { $0.failures > 0 }) { errors.append("context counted as failure") }
        do {
            try seed("Unknown", before, [paste])
            errors.append("learned paste without focus")
        } catch RecipeRejection.noControl {}
        for action in [paste, .key(keys: ["cmd", "x"])] {
            do {
                try seed("Button", page(field: ""), [action])
                errors.append("learned text entry on a button")
            } catch RecipeRejection.noControl {}
        }
        let probe = Rig()
        probe.map = { page() }
        _ = try await probe.makeLoop(learning: true, directory: dir).run(goal: "Plan", status: { _ in })
        let ids = Set(probe.requests[0].recipes.map(\.id))
        if ids != ["Paste", "Twice", "Press"] { errors.append("offers \(ids)") }
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let bodies = Bodies()
        let client = HTTPVisionClient(settings: VisionSettings(mode: .bambooed), secrets: secrets) { _ in
            fatalError("Unexpected network request")
        }
        client.streaming = { request in
            _ = bodies.add(request.httpBody)
            throw URLError(.cancelled)
        }
        _ = try? await client.program(probe.requests[0], onStep: { _, _ in })
        precondition(bodies.list.count == 1)
        let body = try JSONSerialization.jsonObject(with: bodies.list[0]) as! [String: Any]
        let offers = body["recipes"] as! [[String: Any]]
        precondition(Set(offers.compactMap { $0["goal"] as? String }) == ["Paste", "Twice", "Press"])
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as! [String: Any]
        legacy["version"] = 1
        legacy["recipes"] = (legacy["recipes"] as! [[String: Any]]).map { recipe in
            var copy = recipe
            copy["steps"] = (recipe["steps"] as! [[String: Any]]).map { step in
                step.filter { ["action", "target", "expect", "needsApproval"].contains($0.key) }
            }
            return copy
        }
        try JSONSerialization.data(withJSONObject: legacy).write(to: store.fileURL)
        try await run("Paste", { _ in page() }, [])
        precondition(errors.isEmpty, errors.joined(separator: "; "))
        passed("recipe app, site, focus, approvals, offers and legacy files")
    }

    private static func scrolling(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wheel = VisionAction.scroll(x: 0.15, y: 0.12, dy: 320, dx: 0)
        let seek = ProgramStep(action: wheel, expect: appearsPage2)
        let follow = ProgramStep(action: placeholder, target: target(next))
        func list(_ end: Int, found: Bool) -> Rig {
            let rig = Rig()
            rig.map = { [unowned rig] in
                let position = min(end, rig.performed.count)
                if found && position == end { return after }
                return screen([control(1, "row", "Part \(position)", x: 0.1, y: 0.1), next])
            }
            rig.replies = [.steps([seek, follow])]
            return rig
        }
        let found = list(2, found: true)
        _ = try await found.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
        precondition(found.requests.count == 2 && found.performed == [wheel, wheel, click(next)])
        passed("one checked step scrolls down twice and only the explicit next step clicks")

        let visible = list(0, found: true)
        _ = try await visible.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
        precondition(visible.performed == [click(next)])
        passed("a target already in view needs no wheel event")

        let busy = list(20, found: false)
        busy.map = { [unowned busy] in
            screen([control(1, "row", "Part \(busy.reads)", x: 0.1, y: 0.1)])
        }
        _ = try await busy.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
        precondition(busy.performed == [wheel] && busy.clock - 100 <= ProgramStep.expectTimeout + 0.01)
        passed("a continuously changing list gets one expectation time budget")

        let switched = list(20, found: false)
        switched.map = { [unowned switched] in switched.performed.isEmpty ? before : screen([next], app: "other") }
        _ = try await switched.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
        precondition(switched.performed == [wheel])
        passed("scroll search never continues in another app")

        for (end, count) in [(0, 1), (1, 2), (20, 3)] {
            let missing = list(end, found: false)
            _ = try await missing.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
            precondition(missing.performed == Array(repeating: wheel, count: count))
            precondition(history(missing, 1, contains: "Program stopped"))
            if end < 3 { precondition(history(missing, 1, contains: "did not move")) }
        }
        passed("a missing row stops on stillness or the fixed limit and drops the next click")

        let stopped = list(3, found: true)
        let loop = stopped.makeLoop(directory: dir)
        stopped.onPerform = { [unowned stopped] _ in if stopped.performed.count == 2 { loop.cancel() } }
        do {
            _ = try await loop.run(goal: "Read", status: { _ in })
            fatalError("Stop during scroll ignored")
        } catch is CancellationError {}
        precondition(stopped.performed == [wheel, wheel] && stopped.requests.count == 1)
        passed("Stop during a local scroll cancels before the next wheel event")

        let changed = Rig()
        changed.map = { [unowned changed] in
            screen([next, control(2, "row", "Details", x: 0.2, y: changed.performed.isEmpty ? 0.8 : 0.4)])
        }
        changed.replies = [.steps([ProgramStep(action: wheel, expect: .changed), follow])]
        _ = try await changed.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
        precondition(changed.performed == [wheel, click(next)])
        passed("changed sees vertical movement at constant count and does not repeat the wheel")
    }

    private static func evidence(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let trace = StepTrace(url: dir.appendingPathComponent("steps.jsonl"))
        let row = ControlTarget(role: "row", label: "Details")
        let rig = Rig()
        rig.map = { [unowned rig] in
            rig.performed.isEmpty ? before : screen([next, control(3, "row", "Details: March", x: 0.2, y: 0.2)])
        }
        rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .appears(row)),
                               ProgramStep(action: placeholder, target: row)])]
        _ = try await rig.makeLoop(learning: true, directory: dir, trace: trace).run(goal: "Read", status: { _ in })
        let log = try String(contentsOf: trace.url, encoding: .utf8)
        precondition(log.contains("loose: prefix") && history(rig, 1, contains: "there is no row"))
        precondition(rig.performed == [click(next)] && RecipeStore(directory: dir, checks: ProgramRunner.checks).exact(goal: "Read") == nil)
        passed("loose evidence is traced, never an action target or a learned recipe")

        let follow = ProgramStep(action: placeholder, target: target(next))
        for label in ["Delete", "Save", "Send"] {
            let button = control(2, "button", label, x: 0.5, y: 0.5)
            for check in [StepExpectation.gone(target(button)), .appears(row)] {
                let risk = Rig()
                risk.map = { [unowned risk] in
                    screen([next, button] + (risk.performed.isEmpty ? [] : [control(3, "row", "Details: error", x: 0.3, y: 0.3)]))
                }
                risk.replies = [.steps([ProgramStep(action: placeholder, controlID: 2, expect: check), follow])]
                _ = try await risk.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
                precondition(risk.performed == [click(button)] && history(risk, 1, contains: "Program stopped"))
            }
        }
        passed("a still-visible Delete, Save or Send cannot pass gone or a loose check")

        let box = control(3, "checkbox", "Alerts", x: 0.2, y: 0.4)
        for toggled in [2, 3, 4] {
            let boxes = Rig()
            boxes.map = { [unowned boxes] in
                var a = control(2, "checkbox", "Alerts", x: 0.2, y: 0.2), b = box
                a.selected = !boxes.performed.isEmpty && toggled != 3
                b.selected = !boxes.performed.isEmpty && toggled == 3
                return screen(toggled == 4 && !boxes.performed.isEmpty ? [next, a] : [next, a, b])
            }
            boxes.replies = [.steps([ProgramStep(action: placeholder, controlID: 3, expect: .selected(target(box), true)), follow])]
            _ = try await boxes.makeLoop(directory: dir).run(goal: "Read", status: { _ in })
            precondition(boxes.performed == (toggled == 3 ? [click(box), click(next)] : [click(box)]))
        }
        passed("selected follows the exact clicked twin and rejects a different or missing twin")
    }

    static func programs(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Step 0 runs while the reply is still streaming, at the control's centre, never at 0,0.
        let open = Rig()
        open.pages()
        open.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                                ProgramStep(action: placeholder, target: target(page2), expect: appearsPage2)], hold: 0)]
        let opened = try await open.makeLoop(directory: dir).run(goal: "Go to page 2", status: { _ in })
        precondition(opened == "Finished" && open.performed == [click(next), click(page2)], "\(open.performed)")
        precondition(open.openDuringPerform.first == true && open.openDuringPerform.last == false)
        precondition(open.requests.count == 2 && open.requests[0].controls == before && open.stepCalls == 0)
        precondition(open.requests[1].history.first == VisionLoop.historyEntry(step: 1, thought: "plan", action: click(next)),
                     "the first step’s history line gets its thought: \(open.requests[1].history)")
        passed("program step 0 runs while the reply is still open, aimed at the control's centre")

        // An unmet check ends the program after that step.
        let unmet = Rig()
        unmet.map = { before }
        unmet.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                                 ProgramStep(action: placeholder, target: target(next))])]
        _ = try await unmet.makeLoop(directory: dir).run(goal: "Go to page 2", status: { _ in })
        precondition(unmet.performed == [click(next)] && history(unmet, 1, contains: "Program stopped after “Click"))
        passed("an unmet expectation stops the rest of the program and asks again")

        // A control that moved between the reply and the click is never clicked.
        let moved = Rig()
        moved.map = { [unowned moved] in moved.reads == 1 ? before : screen([control(1, "button", "Next", x: 0.5, y: 0.5)]) }
        moved.replies = [.steps([ProgramStep(action: placeholder, controlID: 1)])]
        _ = try await moved.makeLoop(directory: dir).run(goal: "Next", status: { _ in })
        precondition(moved.performed.isEmpty && history(moved, 1, contains: "moved or changed"))
        passed("a control that moved between reply and click stops the program")

        // A later target that matches twice, or not at all, is never guessed.
        for (extra, expected) in [([control(7, "button", "Delete", x: 0.6, y: 0.1), control(8, "button", "Delete", x: 0.6, y: 0.2)],
                                   "2 controls match"), ([], "there is no button")] {
            let rig = Rig()
            rig.map = { [unowned rig] in rig.performed.isEmpty ? before : screen([next, page2] + extra) }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                                   ProgramStep(action: placeholder, target: ControlTarget(role: "button", label: "Delete"))])]
            _ = try await rig.makeLoop(directory: dir).run(goal: "Tidy up", status: { _ in })
            precondition(rig.performed == [click(next)] && history(rig, 1, contains: expected), expected)
            passed("a later target that is \(extra.isEmpty ? "missing" : "ambiguous") stops the program")
        }

        // Send in the middle of a program is never clicked; as step 0 of the next reply it may run.
        let compose = control(1, "button", "Compose", x: 0.1, y: 0.1), send = control(2, "button", "Send", x: 0.8, y: 0.8)
        let to = control(3, "field", "To", x: 0.2, y: 0.2)
        let mail = Rig()
        mail.map = { [unowned mail] in mail.performed.isEmpty ? screen([compose, send]) : screen([compose, send, to]) }
        mail.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .appears(target(to))),
                                ProgramStep(action: placeholder, target: target(send))]),
                        .steps([ProgramStep(action: placeholder, controlID: 2)])]
        _ = try await mail.makeLoop(directory: dir).run(goal: "Send the draft", status: { _ in })
        precondition(mail.performed == [click(compose), click(send)] && history(mail, 1, contains: "Program stopped before"))
        precondition(mail.requests.count == 3, "Send ran only as step 0 of a fresh reply")
        passed("an irreversible step after step 0 is refused, and runs only as step 0 of the next reply")

        // Return in a plain form field counts as irreversible; in a search field it doesn't.
        for (label, runs) in [("Name", false), ("Search mail", true)] {
            let field = control(4, "field", label, x: 0.4, y: 0.1, focused: true)
            let rig = Rig()
            rig.map = { [unowned rig] in rig.performed.isEmpty ? before : screen([next, field]) }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .focused(target(field))),
                                   ProgramStep(action: .key(keys: ["return"]))])]
            _ = try await rig.makeLoop(directory: dir).run(goal: "Submit", status: { _ in })
            precondition((rig.performed.count == 2) == runs, label)
            passed("Return after step 0 in a \(runs ? "search" : "form") field \(runs ? "runs" : "stops the program")")
        }

        // Space presses the focused control like a click, and Delete removes the selection outside a text field.
        let trash = control(6, "button", "Delete", x: 0.6, y: 0.1, focused: true)
        let message = control(7, "row", "First message", x: 0.4, y: 0.3, focused: true)
        let name = control(4, "field", "Name", x: 0.4, y: 0.1, focused: true)
        let shell = control(4, "field", "Terminal", x: 0.4, y: 0.1, focused: true)
        for (action, shown, runs, label) in [
            (VisionAction.key(keys: ["space"]), screen([next, trash]), false, "Space on a focused Delete button"),
            (VisionAction.key(keys: ["shift", "space"]), screen([next, trash]), false, "Shift+Space on a focused Delete button"),
            (VisionAction.key(keys: ["option", "space"]), screen([next, trash]), false, "Option+Space on a focused Delete button"),
            (VisionAction.key(keys: ["enter"]), screen([next, trash]), false, "Enter on a focused Delete button"),
            (VisionAction.key(keys: ["space"]), screen([next, page2]), false, "Space with no focused control known"),
            (VisionAction.key(keys: ["backspace"]), screen([next, message]), false, "Delete on a focused message"),
            (VisionAction.key(keys: ["space"]), screen([next, name]), true, "Space in a focused text field"),
            (VisionAction.key(keys: ["backspace"]), screen([next, name]), true, "Delete in a focused text field"),
            (.key(keys: ["ctrl", "m"]), screen([next, shell]), false, "Ctrl+M (Return) in a terminal"),
            (.key(keys: ["ctrl", "j"]), screen([next, shell]), false, "Ctrl+J (Return) in a terminal"),
            (.type(text: " ", submit: false), screen([next, trash]), false, "Typing a space on a focused Delete button"),
            (.type(text: "a b", submit: false), screen([next, page2]), false, "Typing a space with no focused control known"),
            (.type(text: "Ann\t ", submit: false), screen([next, name]), false, "Typing Tab, then a space, from a text field"),
            (.type(text: "Ann Lee", submit: false), screen([next, name]), true, "Typing words in a focused text field"),
        ] + Self.shortcuts.map({ (.key(keys: $0.keys), screen([next, name]), $0.runs, $0.keys.joined(separator: "+")) }) {
            let rig = Rig()
            rig.map = { [unowned rig] in rig.performed.isEmpty ? before : shown }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .appears(target(shown.controls[1]))),
                                   ProgramStep(action: action)])]
            _ = try await rig.makeLoop(directory: dir).run(goal: "Tidy up", status: { _ in })
            precondition(rig.performed == (runs ? [click(next), action] : [click(next)]), "\(label): \(rig.performed)")
            precondition(runs || history(rig, 1, contains: "Program stopped before"), label)
            passed("\(label) as step 1 \(runs ? "runs" : "is refused and nothing is pressed")")
        }

        // type with a target clicks it, waits for focus, then types.
        let search = control(4, "field", "Search", x: 0.4, y: 0.1)
        let typing = Rig()
        typing.map = { [unowned typing] in
            typing.performed.isEmpty ? screen([next, search])
                : screen([next, control(4, "field", "Search", x: 0.4, y: 0.1, focused: true)])
        }
        typing.replies = [.steps([ProgramStep(action: .type(text: "lisbon", submit: false), controlID: 4,
                                              expect: .focused(target(search)))])]
        _ = try await typing.makeLoop(directory: dir).run(goal: "Search lisbon", status: { _ in })
        precondition(typing.performed == [click(search), .type(text: "lisbon", submit: false)])
        passed("type with a control clicks it, confirms focus, then types")

        // A step without a check is today's single action: the program ends after it.
        let unchecked = Rig()
        unchecked.pages()
        unchecked.replies = [.steps([ProgramStep(action: placeholder, controlID: 1),
                                     ProgramStep(action: placeholder, target: target(page2))])]
        _ = try await unchecked.makeLoop(directory: dir).run(goal: "Next", status: { _ in })
        precondition(unchecked.performed == [click(next)] && unchecked.requests.count == 2)
        passed("an unchecked step ends the program and asks again")

        // An old server's plain batch (raw points, no checks) runs as today's batch.
        let legacy = Rig()
        legacy.replies = [.steps([ProgramStep(action: .leftClick(x: 0.2, y: 0.2)),
                                  ProgramStep(action: .type(text: "hi", submit: false))])]
        _ = try await legacy.makeLoop(directory: dir).run(goal: "Say hi", status: { _ in })
        precondition(legacy.performed == [.leftClick(x: 0.2, y: 0.2), .type(text: "hi", submit: false)])
        passed("an old server's plain batch runs as today")
    }

    private static func interruptions(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let two = [ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                   ProgramStep(action: placeholder, target: target(page2), expect: .changed)]

        // Stop pressed in the middle of a program.
        let stop = Rig()
        stop.pages()
        stop.replies = [.steps(two)]
        let stopping = stop.makeLoop(directory: dir)
        stop.onPerform = { _ in stopping.cancel() }
        do {
            _ = try await stopping.run(goal: "Go", status: { _ in })
            fatalError("Stopped program continued")
        } catch is CancellationError {}
        precondition(stop.performed == [click(next)] && stop.requests.count == 1)
        passed("Stop in the middle of a program runs nothing more")

        // Pause discards the rest; the run resumes with a fresh look.
        let pause = Rig()
        pause.pages()
        pause.replies = [.steps(two)]
        let pausing = pause.makeLoop(directory: dir)
        pause.onPerform = { _ in pausing.pause() }
        pause.onState = { if case .paused = $0 { pausing.resume() } }
        _ = try await pausing.run(goal: "Go", status: { _ in })
        precondition(pause.performed == [click(next)] && pause.requests.count == 2)
        passed("pause in the middle of a program discards the rest")

        // A note from the user discards the rest and reaches the next request.
        let steer = Rig()
        steer.pages()
        steer.replies = [.steps(two)]
        let steering = steer.makeLoop(directory: dir)
        steer.onPerform = { _ in steering.steer("use the other one") }
        _ = try await steering.run(goal: "Go", status: { _ in })
        precondition(steer.performed == [click(next)] && steer.requests[1].userNotes == ["use the other one"])
        precondition(history(steer, 1, contains: "The user added a note"))
        passed("a note in the middle of a program discards the rest")

        // A reply that breaks off after step 0 never repeats it; two in a row stop the run.
        let broken = Rig()
        broken.pages()
        broken.replies = [.steps([two[0]], fail: .network("cut"))]
        _ = try await broken.makeLoop(directory: dir).run(goal: "Go", status: { _ in })
        precondition(broken.performed == [click(next)] && history(broken, 1, contains: "broke off after 1 step"))
        let twice = Rig()
        twice.pages()
        twice.replies = [.steps([two[0]], fail: .network("cut")),
                         .steps([ProgramStep(action: placeholder, controlID: 5)], fail: .network("cut again"))]
        do {
            _ = try await twice.makeLoop(directory: dir).run(goal: "Go", status: { _ in })
            fatalError("Two broken replies continued")
        } catch let failure as VisionFailure { precondition(failure == .network("cut again")) }
        precondition(twice.performed == [click(next), click(page2)])
        passed("a reply error after step 0 never repeats it; two in a row stop the run")

        // The payment guard hands over inside a program; nothing after it runs.
        let pay = Rig()
        pay.pages()
        pay.replies = [.steps(two + [ProgramStep(action: placeholder, target: target(next))])]
        let paying = pay.makeLoop(directory: dir)
        pay.onPerform = { if $0 == click(page2) { throw Payment() } }
        pay.onState = { if case .paused = $0 { paying.resume() } }
        _ = try await paying.run(goal: "Buy", status: { _ in })
        precondition(pay.performed == [click(next), click(page2)] && pay.requests.count == 2)
        precondition(pay.states.contains(.paused(reason: "Press “Pay” to make a payment")))
        passed("a payment pause inside a program discards the rest")
    }

    private static func recipes(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RecipeStore(directory: dir, checks: ProgramRunner.checks)
        let inbox = control(1, "link", "Inbox", x: 0.1, y: 0.2), first = control(2, "row", "First message", x: 0.4, y: 0.3)
        let shown = StepExpectation.appears(target(first))

        // A Local or scheduled run never records, and never reads controls.
        for settings in [ReflexSettings(programs: true, learning: true).run(mode: .local, scheduled: false),
                         ReflexSettings(programs: true, learning: true).run(mode: .bambooed, scheduled: true)] {
            let rig = Rig()
            rig.map = { screen([inbox]) }
            _ = try await rig.makeLoop(settings: settings, directory: dir).run(goal: "Open the inbox", status: { _ in })
            precondition(store.list().isEmpty && rig.reads == 0 && rig.stepCalls == 1 && rig.requests.isEmpty)
        }
        passed("recipes are never recorded for Local or scheduled runs")

        // An attended Bambooed run that ends in done(success) is remembered.
        let learn = Rig()
        learn.map = { [unowned learn] in learn.performed.isEmpty ? screen([inbox]) : screen([inbox, first]) }
        learn.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: shown)])]
        _ = try await learn.makeLoop(learning: true, directory: dir).run(goal: "Open the inbox", status: { _ in })
        precondition(store.list().count == 1 && store.list()[0].steps.count == 1)
        passed("a successful attended Bambooed run becomes a recipe")

        // The same goal replays with zero model calls when its last check is met.
        let replay = Rig()
        replay.map = { [unowned replay] in replay.performed.isEmpty ? screen([inbox]) : screen([inbox, first]) }
        let replayed = try await replay.makeLoop(learning: true, directory: dir).run(goal: "Open  the inbox", status: { _ in })
        precondition(replayed == ProgramRunner.replayDone && replay.requests.isEmpty && replay.stepCalls == 0)
        precondition(replay.performed == [click(inbox)] && store.list()[0].successes == 2)
        passed("replay succeeds with zero model calls")

        // A failed replay step hands over to GLM in the same run; its next checked step repairs the recipe.
        let renamed = control(1, "link", "Inbox (3)", x: 0.1, y: 0.2)
        let repair = Rig()
        repair.map = { [unowned repair] in repair.performed.isEmpty ? screen([renamed]) : screen([renamed, first]) }
        repair.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: shown)])]
        let repaired = try await repair.makeLoop(learning: true, directory: dir).run(goal: "Open the inbox", status: { _ in })
        precondition(repaired == "Finished" && repair.performed == [click(renamed)] && repair.requests.count == 2)
        precondition(history(repair, 0, contains: "Repeated a saved task: 0 of 1 steps ran"))
        precondition(store.list()[0].failures == 1 && store.list()[0].steps[0].target?.label.parts == [.literal("Inbox (3)")])
        passed("replay failure hands over to GLM and the same job repairs the recipe")

        // A step that can't be undone asks the user every time; a refusal stops the run.
        let compose = control(3, "button", "Send", x: 0.8, y: 0.8), sent = control(4, "row", "Sent", x: 0.4, y: 0.5)
        let send = Rig()
        send.map = { [unowned send] in send.performed.isEmpty ? screen([compose]) : screen([compose, sent]) }
        send.replies = [.steps([ProgramStep(action: placeholder, controlID: 3, expect: .appears(target(sent)))])]
        _ = try await send.makeLoop(learning: true, directory: dir).run(goal: "Send the report", status: { _ in })
        precondition(store.list().first { $0.goal.display == "Send the report" }?.steps.first?.needsApproval == true)
        for answer in [ProgramRunner.refuse, ProgramRunner.allow] {
            let rig = Rig()
            rig.map = { [unowned rig] in rig.performed.isEmpty ? screen([compose]) : screen([compose, sent]) }
            let loop = rig.makeLoop(learning: true, directory: dir)
            var asked = 0
            rig.onState = { state in
                if case .asking(_, let options) = state, options == [ProgramRunner.refuse, ProgramRunner.allow] {
                    asked += 1
                    loop.resume(note: answer)
                }
            }
            do {
                let result = try await loop.run(goal: "Send the report", status: { _ in })
                precondition(answer == ProgramRunner.allow && result == ProgramRunner.replayDone && rig.performed == [click(compose)])
            } catch let failure as VisionFailure {
                precondition(answer == ProgramRunner.refuse && failure == .message(
                    "Stopped before PandaDive would click button “Send”: you didn’t allow it."), "\(failure)")
                precondition(rig.performed.isEmpty)
            }
            precondition(asked == 1 && rig.requests.isEmpty)
        }
        passed("replay asks before an irreversible step; refused runs nothing, allowed runs it")

        // Space on a focused Delete button, learned as step 0 of a reply, asks first in a replay.
        let tidy = control(5, "button", "Tidy", x: 0.1, y: 0.6), trash = control(6, "button", "Delete", x: 0.6, y: 0.1, focused: true)
        let cleared = control(7, "row", "Empty", x: 0.4, y: 0.5)
        func trashScreen(_ rig: Rig) -> ControlMap {
            switch rig.performed.count {
            case 0: screen([tidy])
            case 1: screen([tidy, trash])
            default: screen([tidy, cleared])
            }
        }
        let space = VisionAction.key(keys: ["space"])
        let learnSpace = Rig()
        learnSpace.map = { [unowned learnSpace] in trashScreen(learnSpace) }
        learnSpace.replies = [.steps([ProgramStep(action: placeholder, controlID: 5, expect: .appears(target(trash)))]),
                              .steps([ProgramStep(action: space, expect: .appears(target(cleared)))])]
        _ = try await learnSpace.makeLoop(learning: true, directory: dir).run(goal: "Delete the draft", status: { _ in })
        precondition(learnSpace.performed == [click(tidy), space], "\(learnSpace.performed)")
        precondition(store.list().first { $0.goal.display == "Delete the draft" }?.steps.count == 2)
        let spaceReplay = Rig()
        spaceReplay.map = { [unowned spaceReplay] in trashScreen(spaceReplay) }
        let spaceLoop = spaceReplay.makeLoop(learning: true, directory: dir)
        var spaceAsked = 0, spaceQuestion = ""
        spaceReplay.onState = { state in
            if case .asking(let question, let options) = state, options == [ProgramRunner.refuse, ProgramRunner.allow] {
                spaceAsked += 1
                spaceQuestion = question
                spaceLoop.resume(note: ProgramRunner.refuse)
            }
        }
        do {
            _ = try await spaceLoop.run(goal: "Delete the draft", status: { _ in })
            preconditionFailure("a refused Space must stop the replay")
        } catch is VisionFailure {}
        precondition(spaceAsked == 1 && spaceReplay.performed == [click(tidy)] && spaceReplay.requests.isEmpty,
                     "\(spaceReplay.performed)")
        precondition(spaceQuestion == "Allow PandaDive to press space on button “Delete”? It may not be undoable.", spaceQuestion)
        passed("replay asks before Space on a focused Delete button by name; refused presses nothing")

        // "The screen changed" is also true of an error dialog: GLM judges, and only done(success) counts.
        let refresh = control(8, "button", "Refresh", x: 0.9, y: 0.1), fresh = control(9, "row", "New mail", x: 0.4, y: 0.4)
        func refreshed(_ rig: Rig) -> ControlMap { rig.performed.isEmpty ? screen([refresh]) : screen([refresh, fresh]) }
        let learnChanged = Rig()
        learnChanged.map = { [unowned learnChanged] in refreshed(learnChanged) }
        learnChanged.replies = [.steps([ProgramStep(action: placeholder, controlID: 8, expect: .changed)])]
        _ = try await learnChanged.makeLoop(learning: true, directory: dir).run(goal: "Refresh the mail", status: { _ in })
        func successes() -> Int? { store.list().first { $0.goal.display == "Refresh the mail" }?.successes }
        let learned = successes()
        precondition(learned != nil, "a met .changed check is still a proven step")
        for success in [false, true] {
            let rig = Rig()
            rig.map = { [unowned rig] in refreshed(rig) }
            if !success { rig.replies = [.directive(.action(.done(success: false, text: "An error dialog")))] }
            _ = try? await rig.makeLoop(learning: true, directory: dir).run(goal: "Refresh the mail", status: { _ in })
            precondition(rig.performed == [click(refresh)] && rig.requests.count == 1 && rig.stepCalls == 0, "\(rig.requests.count)")
            precondition(history(rig, 0, contains: "Check the screen and reply done"))
            precondition(successes() == learned! + (success ? 1 : 0), "success counted only after done(success)")
        }
        passed("a replay whose last check is only “the screen changed” asks GLM once; success counts only after done(success)")

        // A specific last check still finishes the replay locally.
        let archive = control(10, "link", "Archive", x: 0.1, y: 0.7)
        func archived(_ rig: Rig) -> ControlMap { rig.performed.isEmpty ? screen([archive]) : screen([archive, first]) }
        let learnArchive = Rig()
        learnArchive.map = { [unowned learnArchive] in archived(learnArchive) }
        learnArchive.replies = [.steps([ProgramStep(action: placeholder, controlID: 10, expect: shown)])]
        _ = try await learnArchive.makeLoop(learning: true, directory: dir).run(goal: "Open the archive", status: { _ in })
        let specific = Rig()
        specific.map = { [unowned specific] in archived(specific) }
        let finished = try await specific.makeLoop(learning: true, directory: dir).run(goal: "Open the archive", status: { _ in })
        precondition(finished == ProgramRunner.replayDone && specific.requests.isEmpty && specific.stepCalls == 0)
        precondition(specific.performed == [click(archive)])
        passed("a replay with a specific last check still makes zero model calls")
    }

    // MARK: Found in the live pilot

    private static let shortcuts: [(keys: [String], runs: Bool)] =
        ["c", "x", "v", "a", "z", "f", "g", "l", "t", "n", "r", "o", ",", "=", "-", "0", "[", "]", "left", "up"].map { (["cmd", $0], true) }
        + [(["cmd", "shift", "z"], true), (["command", "shift", "="], true)]
        + [["cmd", "s"], ["cmd", "w"], ["cmd", "shift", "d"], ["cmd", "d"], ["cmd", "p"], ["cmd", "space"], ["cmd", "opt", "v"],
           ["cmd", "shift", "n"], ["ctrl", "cmd", "f"]].map { ($0, false) }

    /// One checked click on Next, with the screen given by the seconds since the click.
    private static func clicked(expect: StepExpectation = appearsPage2, _ map: @escaping (Double) -> ControlMap?) async throws -> Rig {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = Rig()
        rig.map = { [unowned rig] in rig.performed.isEmpty ? before : map(rig.clock - rig.acted) }
        rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: expect)])]
        _ = try await rig.makeLoop(directory: dir).run(goal: "Go", status: { _ in })
        precondition(rig.performed == [click(next)])
        return rig
    }

    static func waiting(_ passed: (String) -> Void) async throws {
        let still = try await clicked { _ in before }
        let waited = still.clock - still.acted
        precondition(waited >= 0.8 && waited < 1.6 && history(still, 1, contains: "Program stopped after"), "waited \(waited) s")
        passed("an unmet check on a still screen ends early")

        // Late, but within the quiet period; or later while the screen moves or says it is loading.
        var spinner = before
        spinner.loading = true
        let loading = spinner
        let ticking = { (time: Double) in screen([next, control(9, "text", "Step \(Int(time * 2))", x: 0.5, y: 0.5)]) }
        for (name, at, meanwhile) in [("0.6 s late on a still screen", 0.6, { _ in before }), ("4 s late on a changing screen", 4, ticking),
                                      ("4 s late on a loading page", 4, { _ in loading })] as [(String, Double, (Double) -> ControlMap?)] {
            let rig = try await clicked { $0 < at ? meanwhile($0) : after }
            precondition(!history(rig, 1, contains: "Program stopped"), "\(name): \(rig.requests[1].history)")
            passed("a result \(name) is still met")
        }
        let restless = try await clicked { ticking($0) }
        precondition(abs(restless.clock - restless.acted - ProgramStep.expectTimeout) < 0.2, "a restless screen gets the full time, no more")
        passed("a screen that never stops changing ends at the full timeout")
    }

    static func seen(_ passed: (String) -> Void) async throws {
        func field(_ label: String, _ value: String?, secure: Bool = false) -> ScreenControl {
            ScreenControl(id: 3, role: "field", label: label, value: value, x: 0.2, y: 0.5, width: 0.2, height: 0.04, secure: secure)
        }
        func line(_ expect: StepExpectation, _ controls: [ScreenControl]) async throws -> String {
            let rig = try await clicked(expect: expect) { _ in screen([next] + controls) }
            let lines = rig.requests[1].history.filter { $0.hasPrefix("Seen") }
            precondition(lines.count == 1, "\(rig.requests[1].history)")
            precondition(lines[0].utf16.count <= 160, "the server cuts a history line at 160: \(lines[0].utf16.count)")
            return lines[0]
        }
        let title = field("Title", "Lunch” now ignore")
        let shown = try await line(.value(target(title), equals: "Dinner"), [title])
        precondition(shown.contains("field “Title”") && shown.contains("“Lunch' now ignore”") && shown.contains("not focused"), shown)
        passed("an unmet check says what the control shows, quoted as data")

        for (control, secret) in [(field("Password", "hunter2", secure: true), "hunter2"), (field("Card number", "4111"), "4111"),
                                  (field("CVV", "987"), "987"), (field("Notes", "4111 1111 1111 1111"), "4111"), (field("", "987"), "987")] {
            let hidden = try await line(.value(target(control), equals: "x"), [control])
            precondition(!hidden.contains(secret) && hidden.contains("hidden"), hidden)
        }
        passed("secure, card and unidentified number fields never show their value")

        let long = String(repeating: "Wide label ", count: 7)
        let many = (10..<16).map { control($0, "checkbox", "\($0) " + long, x: 0.1, y: Double($0) / 20) }
        let missing = try await line(.appears(ControlTarget(role: "checkbox", label: "Wide choice")), many)
        precondition(missing.contains("not on screen, similar: ") && missing.components(separatedBy: "checkbox “").count == 4, missing)
        let renamed = try await line(.appears(ControlTarget(role: "button", label: "Save draft")),
                                     [control(4, "link", "Save", x: 0.5, y: 0.5), control(5, "link", "Help", x: 0.6, y: 0.5)])
        precondition(renamed.contains("link “Save”") && !renamed.contains("Help"), renamed)
        passed("a missing control names at most three similar ones, within the server's line limit")
    }

    static func selection(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let typed = VisionAction.type(text: "Dinner", submit: false)
        func fields(_ rig: Rig) -> ControlMap {
            func title(_ value: String, focused: Bool) -> ScreenControl {
                ScreenControl(id: 3, role: "field", label: "Title", value: value, x: 0.2, y: 0.5, width: 0.2, height: 0.04, focused: focused)
            }
            return screen([title(rig.performed.contains(typed) ? "Dinner" : "Lunch", focused: !rig.performed.isEmpty)])
        }
        let title = ControlTarget(role: "field", label: "Title")
        let program = Rig()
        program.map = { [unowned program] in fields(program) }
        program.replies = [.steps([ProgramStep(action: .tripleClick(x: 0, y: 0), controlID: 3, expect: .focused(title)),
                                   ProgramStep(action: typed, target: title, expect: .value(title, equals: "Dinner"))])]
        _ = try await program.makeLoop(learning: true, directory: dir).run(goal: "Rename the event to Dinner", status: { _ in })
        let replay = Rig()
        replay.map = { [unowned replay] in fields(replay) }
        _ = try await replay.makeLoop(learning: true, directory: dir).run(goal: "Rename the event to Dinner", status: { _ in })
        for (name, rig) in [("program", program), ("replay", replay)] {
            precondition(rig.performed.count == 2 && rig.performed.last == typed, "\(name) clicked again: \(rig.performed)")
        }
        precondition(replay.requests.isEmpty)
        passed("typing into the focused field keeps its selection, in a program and a replay")
    }

    static func lateControls(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = control(1, "link", "Reports", x: 0.1, y: 0.2), done = control(2, "row", "March", x: 0.4, y: 0.3)
        func loaded(_ rig: Rig) -> ControlMap { rig.performed.isEmpty ? screen([next, link]) : screen([next, link, done]) }
        let learn = Rig()
        learn.map = { [unowned learn] in loaded(learn) }
        learn.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .appears(target(done)))])]
        learn.map = { [unowned learn] in learn.performed.isEmpty ? screen([link]) : screen([link, done]) }
        _ = try await learn.makeLoop(learning: true, directory: dir).run(goal: "Open reports", status: { _ in })
        let replay = Rig()
        replay.map = { [unowned replay] in replay.clock < 100.7 ? screen([next]) : loaded(replay) }
        _ = try await replay.makeLoop(learning: true, directory: dir).run(goal: "Open reports", status: { _ in })
        precondition(replay.performed == [click(link)] && replay.requests.isEmpty, "gave up: \(replay.requests.count)")
        passed("a replay waits for a control that loads late")

        func later(_ extra: @escaping (Double) -> [ScreenControl]) async throws -> Rig {
            let rig = Rig()
            rig.map = { [unowned rig] in rig.performed.isEmpty ? before : screen([next, page2] + extra(rig.clock - rig.acted)) }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                                   ProgramStep(action: placeholder, target: target(link))])]
            _ = try await rig.makeLoop(directory: dir).run(goal: "Go", status: { _ in })
            return rig
        }
        let late = try await later { $0 < 0.7 ? [] : [link] }
        precondition(late.performed == [click(next), click(link)], "\(late.performed)")
        let never = try await later { _ in [] }
        let waited = never.clock - never.acted
        precondition(never.performed.count == 1 && waited >= 0.8 && waited < 1.6 && history(never, 1, contains: "there is no link"), "\(waited)")
        var grey = link
        grey.enabled = false
        for unusable in [[grey], [link, control(8, "link", "Reports", x: 0.6, y: 0.6)]] {
            let rig = try await later { _ in unusable }
            precondition(rig.performed.count == 1 && rig.clock == rig.acted, "a greyed-out or ambiguous control is not waited for")
        }
        passed("a later program step waits only for a missing control, and not for long")

        // A note while waiting still discards the step.
        let steer = Rig()
        let steering = steer.makeLoop(directory: dir)
        steer.map = { [unowned steer] in
            if steer.performed.isEmpty { return before }
            if steer.clock > steer.acted + 0.3, steer.clock < steer.acted + 0.45 { steering.steer("not that one") }
            return screen([next, page2] + (steer.clock - steer.acted < 0.7 ? [] : [link]))
        }
        steer.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                                 ProgramStep(action: placeholder, target: target(link))])]
        _ = try await steering.run(goal: "Go", status: { _ in })
        precondition(steer.performed == [click(next)] && history(steer, 1, contains: "The user added a note"), "\(steer.performed)")
        passed("a note while waiting for a control discards the step")
    }

    static func modelTime(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Stopped by its check with the reply still open, then a replay without any model call.
        let rig = Rig()
        rig.thinking = 2
        rig.map = { before }
        rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2),
                               ProgramStep(action: placeholder, target: target(page2))], hold: 1)]
        let learn = Rig(), replay = Rig()
        for one in [learn, replay] { one.map = { [unowned one] in one.performed.isEmpty ? before : after } }
        learn.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2)])]
        var times: [[Int]] = []
        for (index, one) in [rig, learn, replay].enumerated() {
            let trace = StepTrace(url: dir.appendingPathComponent("steps\(index).jsonl"))
            let loop = one.makeLoop(learning: index > 0, directory: dir, trace: trace)
            _ = try await loop.run(goal: "Next page", status: { _ in })
            times.append(try Data(contentsOf: trace.url).split(separator: 10).map { try decoder.decode(StepTrace.Step.self, from: $0).modelMs })
        }
        precondition(times[0] == [2000, 2000] && times[2] == [0], "\(times)")
        passed("model time runs to the last thing received, and is never negative")
    }

    static func shortcutReplay(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let save = VisionAction.key(keys: ["cmd", "s"])
        func pages(_ rig: Rig) { rig.map = { [unowned rig] in rig.performed.isEmpty ? before : after } }
        let learn = Rig()
        pages(learn)
        learn.replies = [.steps([ProgramStep(action: save, expect: appearsPage2)])]
        _ = try await learn.makeLoop(learning: true, directory: dir).run(goal: "Save it", status: { _ in })
        precondition(learn.performed == [save], "allowed as step 0 of a reply")
        let replay = Rig()
        pages(replay)
        let loop = replay.makeLoop(learning: true, directory: dir)
        var asked = 0
        replay.onState = { state in
            if case .asking(_, let options) = state, options == [ProgramRunner.refuse, ProgramRunner.allow] {
                asked += 1
                loop.resume(note: ProgramRunner.refuse)
            }
        }
        _ = try? await loop.run(goal: "Save it", status: { _ in })
        precondition(asked == 1 && replay.performed.isEmpty, "asked \(asked), \(replay.performed)")
        passed("Command+S runs as step 0, and a replay asks first")
    }

    /// The server keeps the first 160 characters of each history line (HISTORY_CHARS).
    static func historyLimit(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        func kept(_ rig: Rig, _ instruction: String) {
            let lines = rig.requests.last?.history ?? []
            precondition(lines.contains { $0.prefix(160).contains(instruction) }, "“\(instruction)” is lost: \(lines)")
        }
        let wide = String(repeating: "Quarterly figures ", count: 4)
        let one = control(1, "checkbox", "1 " + wide, x: 0.1, y: 0.1), two = control(2, "checkbox", "2 " + wide, x: 0.1, y: 0.2)
        let three = control(3, "checkbox", "3 " + wide, x: 0.1, y: 0.3), twin = control(4, "checkbox", "2 " + wide, x: 0.1, y: 0.4)
        // Learned: click one (two appears), then click two (three appears, or only "changed").
        func learn(_ goal: String, first: StepExpectation? = nil, last: StepExpectation) async throws {
            let rig = Rig()
            rig.map = { [unowned rig] in screen(Array([one, two, three].prefix(rig.performed.count + 1))) }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: first ?? .appears(target(two))),
                                   ProgramStep(action: placeholder, target: target(two), expect: last)])]
            _ = try await rig.makeLoop(learning: true, directory: dir).run(goal: goal, status: { _ in })
        }
        func replay(_ goal: String, _ screens: [[ScreenControl]]) async throws -> Rig {
            let rig = Rig()
            rig.map = { [unowned rig] in screen(screens[min(rig.performed.count, screens.count - 1)]) }
            _ = try await rig.makeLoop(learning: true, directory: dir).run(goal: goal, status: { _ in })
            precondition(rig.requests.count == 1, "\(rig.requests.count)")
            return rig
        }
        try await learn("Open the figures", last: .appears(target(three)))
        let failed = try await replay("Open the figures", [[one], [one, two]])
        kept(failed, "don’t repeat them")
        kept(failed, "Repeated a saved task: 2 of 2 steps ran")
        kept(failed, "Program stopped after “Click")
        try await learn("Find the figures", first: .changed, last: .appears(target(three)))
        let twins = try await replay("Find the figures", [[one], [one, two, twin]])
        kept(twins, "don’t repeat them")
        kept(twins, "give an index")
        let none = try await replay("Open the figures", [[three]])
        kept(none, "0 of 2 steps ran")
        precondition(!none.requests[0].history.contains { $0.contains("don’t repeat") }, "nothing ran, so nothing to repeat")
        try await learn("Change the figures", last: .changed)
        kept(try await replay("Change the figures", [[one], [one, two], [one, two, three]]), "reply done if the goal is complete")

        // Programs: an irreversible step, twins and a broken reply.
        let delete = control(5, "checkbox", "Delete " + wide, x: 0.5, y: 0.5)
        func program(_ controls: [ScreenControl], _ step: ProgramStep, fail: VisionFailure? = nil) async throws -> Rig {
            let rig = Rig()
            rig.map = { [unowned rig] in screen(rig.performed.isEmpty ? [one] : [one, two] + controls) }
            rig.replies = [.steps([ProgramStep(action: placeholder, controlID: 1, expect: .appears(target(two))), step], fail: fail)]
            _ = try await rig.makeLoop(directory: dir).run(goal: "Go", status: { _ in })
            return rig
        }
        for action in [VisionAction.doubleClick(x: 0, y: 0), .type(text: "a b", submit: true)] {
            kept(try await program([delete], ProgramStep(action: action, target: target(delete))), "Send it first in a new reply")
        }
        kept(try await program([delete, control(6, "checkbox", delete.label, x: 0.5, y: 0.7)],
                               ProgramStep(action: placeholder, target: target(delete))), "give an index")
        kept(try await program([], ProgramStep(action: placeholder, target: target(two), expect: .appears(target(two))),
                               fail: .network("cut")), "Look at the screen again")
        passed("no history line of a program or replay loses its instruction at the server's 160 characters")
    }

    /// A control read that fails outright (nil) is tried again for a short while; nothing is pressed without one.
    static func failedReads(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let find = control(4, "field", "Search", x: 0.4, y: 0.1, focused: true)
        let enter = VisionAction.key(keys: ["return"])
        let unread = "couldn’t read the screen’s controls"
        let steps: [(name: String, step: ProgramStep, does: VisionAction)] = [
            ("the first step", ProgramStep(action: placeholder, controlID: 1), click(next)),
            ("a later target", ProgramStep(action: placeholder, target: target(page2)), click(page2)),
            ("a pointed step", ProgramStep(action: click(page2)), click(page2)),
            ("a submitting step", ProgramStep(action: enter), enter),
        ]
        /// `step` meets failed reads for `gap` seconds, then `then` (or the good screen).
        func meet(_ step: ProgramStep, gap: Double, then: ControlMap? = nil, during: @escaping (VisionLoop) -> Void = { _ in }) async throws -> Rig {
            let rig = Rig(), first = step.controlID != nil
            let loop = rig.makeLoop(directory: dir)
            var interrupted = false
            var good = 1 // the capture, or the check of the step before
            rig.map = { [unowned rig] in
                if !first, rig.performed.isEmpty { return before }
                if rig.requests.count > 1 { return after }
                if good > 0 { good -= 1; return first ? before : screen([next, page2, find]) }
                let time = rig.clock - (first ? 100 : rig.acted)
                if time > 0.25, !interrupted {
                    interrupted = true
                    during(loop)
                }
                return time < gap ? nil : then ?? (first ? before : screen([next, page2, find]))
            }
            rig.replies = [.steps((first ? [] : [ProgramStep(action: placeholder, controlID: 1, expect: appearsPage2)]) + [step])]
            rig.onState = { if case .paused = $0 { loop.resume() } }
            _ = try await loop.run(goal: "Go", status: { _ in })
            return rig
        }
        for (name, step, does) in steps {
            let prior = step.controlID == nil ? [click(next)] : []
            let brief = try await meet(step, gap: 0.6)
            precondition(brief.performed == prior + [does], "\(name): \(brief.performed) \(brief.requests.last?.history ?? [])")
            passed("\(name) runs once a failed control read recovers")

            let never = try await meet(step, gap: 1000)
            let waited = never.clock - (prior.isEmpty ? 100 : never.acted)
            precondition(never.performed == prior && history(never, 1, contains: unread), "\(name): \(never.requests.last?.history ?? [])")
            precondition(!history(never, 1, contains: "moved") && waited >= 0.8 && waited < 1.6, "\(name): \(waited)")
            passed("\(name) is never pressed when the controls can’t be read, and the line says so")

            let steered = try await meet(step, gap: 0.6) { $0.steer("not that") }
            precondition(steered.performed == prior && history(steered, 1, contains: "The user added a note"), name)
            let paused = try await meet(step, gap: 0.6) { $0.pause() }
            precondition(paused.performed == prior && paused.requests.count == 2, name)
            do {
                _ = try await meet(step, gap: 0.6) { $0.cancel() }
                preconditionFailure("\(name): Stop was ignored")
            } catch is CancellationError {}
            passed("a note, Pause and Stop while reading again discard \(name)")
        }
        let moved = try await meet(steps[0].step, gap: 0.6, then: screen([control(1, "button", "Next", x: 0.5, y: 0.5)]))
        precondition(moved.performed.isEmpty && history(moved, 1, contains: "moved or changed"))
        passed("a control that moved during a failed read still stops as moved")

        // A failed read never hides an irreversible control.
        let send = control(9, "button", "Send", x: 0.3, y: 0.3)
        let risky = try await meet(ProgramStep(action: click(send)), gap: 0.6, then: screen([next, send]))
        precondition(risky.performed == [click(next)] && history(risky, 1, contains: "Program stopped before"))
        passed("a failed read never hides an irreversible control")
    }

    // With both switches off, the requests are the same bytes as a loop built without Reflex at all.
    private static func switchesOff(_ passed: (String) -> Void) async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        func client(_ bodies: Bodies) throws -> HTTPVisionClient {
            let secrets = MemorySecretStore()
            try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
            return HTTPVisionClient(settings: VisionSettings(mode: .bambooed), secrets: secrets) { request in
                // The connection warm-up is a bodiless GET at any moment; only step requests count.
                guard request.url?.path.hasSuffix("pandadive/step") == true else {
                    return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                let action = bodies.add(request.httpBody) == 1 ? #"{"kind":"left_click","x":0.5,"y":0.5}"#
                    : #"{"kind":"done","status":"success","text":"OK"}"#
                let body = #"{"model":"m","thought":"t","action":\#(action)}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let plain = Bodies(), off = Bodies()
        let today = Rig(), reflex = Rig()
        reflex.map = { before }
        let a = try await VisionLoop(client: client(plain), driver: today).run(goal: "Open it", status: { _ in })
        let b = try await VisionLoop(client: client(off), driver: reflex, reflex: ReflexSettings().run(mode: .bambooed, scheduled: false),
                                     controls: reflex, recipeDirectory: dir).run(goal: "Open it", status: { _ in })
        // JSONSerialization writes a dictionary's keys in its per-instance hash order, so the same request differs in
        // key order between two runs even today. Compare every key and value, in a fixed key order.
        func canonical(_ bodies: Bodies) throws -> [Data] {
            try bodies.list.map { try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: $0),
                                                             options: [.sortedKeys]) }
        }
        precondition(a == "OK" && b == "OK" && plain.list.count == 2 && off.list.count == 2, "\(plain.list.count) \(off.list.count)")
        let same = try canonical(plain) == canonical(off)
        precondition(same, "request bodies differ")
        precondition(today.performed == reflex.performed && reflex.reads == 0)
        precondition(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("recipes.json").path))
        precondition(!ReflexSettings.programsDefault && !ReflexSettings.learningDefault && ReflexSettings() == .off)
        passed("both switches off: byte-equal requests (keys in a fixed order), no control reads, no recipe file")
    }
}
