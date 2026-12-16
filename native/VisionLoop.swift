import Foundation

enum DiveActivity: Equatable, Sendable {
    case looking, thinking, clicking, doubleClicking, rightClicking, dragging
    case typing, pressingKey, scrolling, openingWebsite, openingApp, waiting
    case hovering, resuming, rethinking
    /// A long model wait, counting down whole seconds.
    case waitingToLoad(seconds: Int)
    case runningTool(String)

    var label: String {
        switch self {
        case .looking: "Looking at screen…"
        case .thinking: "Thinking…"
        case .clicking: "Clicking…"
        case .doubleClicking: "Double-clicking…"
        case .rightClicking: "Right-clicking…"
        case .dragging: "Dragging…"
        case .typing: "Typing…"
        case .pressingKey: "Pressing key…"
        case .scrolling: "Scrolling…"
        case .openingWebsite: "Opening website…"
        case .openingApp: "Opening app…"
        case .waiting: "Waiting…"
        case .hovering: "Moving pointer…"
        case .resuming: "Resuming…"
        case .rethinking: "Trying a different approach…"
        case .waitingToLoad(let seconds): "Waiting for it to load · \(seconds)s"
        case .runningTool(let label): label
        }
    }
}

@MainActor
final class VisionLoop {
    var onActivity: (DiveActivity) -> Void = { _ in }
    /// Called with each finished tool action and its result.
    var onTool: (SystemToolCall, SystemToolResult) -> Void = { _, _ in }
    /// Seconds on a monotonic clock; tests inject their own.
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }

    /// Waits never count as a loop; only this much waiting in a row stops the run.
    static let waitCap = 300.0
    static let waitCapMessage = "Stopped after waiting 5 minutes in a row for the screen to change."
    /// Waits up to this long go to the driver, which may end them early once the screen settles.
    /// Longer ones count down here in slices so Stop is immediate and the status shows the time left.
    static let shortWait = 3.0
    static let waitSlice = 1.0
    /// Sleeps for the given seconds; must throw on cancellation. Tests inject their own.
    var sleep: (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }

    private let client: any VisionClient
    private let driver: any ScreenDriver
    private let maxSteps: Int
    private let settleDelayNanoseconds: UInt64
    private let tools: SystemTools
    private let trace: StepTrace?
    private var active: UUID?
    private var toolTask: Task<SystemToolResult, Never>?

    // MacScreenDriver.capture waits for the screen to settle, so no fixed delay by default.
    init(client: any VisionClient, driver: any ScreenDriver, maxSteps: Int = 75,
         settleDelayNanoseconds: UInt64 = 0, tools: SystemTools = SystemTools(), trace: StepTrace? = nil) {
        self.client = client
        self.tools = tools
        self.trace = trace
        self.driver = driver
        self.maxSteps = maxSteps
        self.settleDelayNanoseconds = settleDelayNanoseconds
    }

    func cancel() {
        active = nil
        toolTask?.cancel()
        driver.cancel()
    }

    func run(goal: String, status: @escaping @MainActor (String) -> Void,
             onQuota: @escaping @MainActor (VisionQuota) -> Void = { _ in }) async throws -> String {
        try Task.checkCancellation()
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.utf8.count <= 4000, !goal.utf8.contains(0) else {
            throw VisionFailure.message("Enter a goal of up to 4000 bytes without null characters.")
        }

        if active != nil { cancel() }
        let token = UUID()
        active = token
        defer { if active == token { active = nil } }

        func check() throws {
            guard active == token else { throw CancellationError() }
            try Task.checkCancellation()
        }

        func report(_ activity: DiveActivity) throws {
            try check()
            status(activity.label)
            try check()
            onActivity(activity)
            try check()
        }

        var history: [String] = []
        var priorThumbnail: Data?
        var loops = LoopDetector()
        var toolOutput: VisionToolOutput?

        // Warm the HTTPS connection while the first frame is captured; never awaited, never fails the run.
        let warm = Task { await client.warmUp() }
        defer { warm.cancel() }

        let settles = driver as? SettleReporting
        let runID = String(UUID().uuidString.prefix(8))
        var waited = 0.0 // seconds of model waits in a row
        var nudged = false // the previous step was told it is looping: say so while the model thinks

        // A long wait: a live countdown each second, then "Resuming…".
        func waitOut(_ seconds: Double) async throws {
            var left = seconds
            while left > 0 {
                try report(.waitingToLoad(seconds: Int(left.rounded(.up))))
                let slice = min(Self.waitSlice, left)
                try await sleep(slice)
                try check()
                left -= slice
            }
            try report(.resuming)
        }

        do {
            for index in 0..<max(0, maxSteps) {
                try report(.looking)
                let captureStart = now()
                let obs = try await driver.capture()
                let captured = now()
                let captureSettle = settles?.takeSettle()
                try report(nudged ? .rethinking : .thinking)
                nudged = false
                let result = try await client.step(goal: goal, latest: obs, priorJPEG: priorThumbnail,
                                                   history: history, stepNumber: index + 1, toolOutput: toolOutput)
                let answered = now()
                toolOutput = nil
                try check()
                if let quota = result.quota {
                    onQuota(quota)
                    try check()
                }

                var traced: [StepTrace.Action] = []
                func record(stop: String? = nil) {
                    guard let trace else { return }
                    let step = StepTrace.Step(time: Date(), run: runID, goal: StepTrace.clip(goal, 80), step: index + 1,
                                              thought: StepTrace.clip(result.thought, 200),
                                              captureMs: Self.ms(captured - captureStart), capture: captureSettle,
                                              modelMs: Self.ms(answered - captured), actions: traced,
                                              waitedMs: Self.ms(waited), stop: stop)
                    do { try trace.append(step) } catch { NSLog("PandaDive step trace not written: %@", "\(error)") }
                }

                var last = result.action
                var nudge: String?
                for (offset, action) in Self.batch(result).enumerated() {
                    switch action {
                    case .answer, .done: record(stop: StepTrace.label(action))
                    default: break
                    }
                    if let finished = try Self.finish(action, thought: result.thought) { return finished }
                    let isWait: Bool
                    if case .wait = action { isWait = true } else { isWait = false }
                    let verdict = loops.record(action)
                    if !isWait { waited = 0 }
                    let refusal = verdict == .stop ? LoopDetector.stopMessage
                        : isWait && waited >= Self.waitCap ? Self.waitCapMessage : nil
                    if let refusal {
                        traced.append(StepTrace.Action(action: StepTrace.label(action), verdict: "stop", ms: 0, settle: nil))
                        record(stop: refusal)
                        throw VisionFailure.message(refusal)
                    }
                    try report(action.activity)
                    var entry = Self.historyEntry(step: index + 1, thought: offset == 0 ? result.thought : "",
                                                  action: action)
                    let started = now()
                    if case .tool(let call) = action {
                        let outcome = await runTool(call)
                        try check()
                        onTool(call, outcome)
                        toolOutput = VisionToolOutput(kind: call.kind, result: outcome)
                        entry += outcome.ok ? " → ok" : " → failed"
                    } else if case .wait(let seconds) = action, seconds > Self.shortWait {
                        try await waitOut(seconds)
                    } else {
                        try await driver.perform(action, on: obs)
                        try check()
                    }
                    let took = now() - started
                    if isWait { waited += took }
                    traced.append(StepTrace.Action(action: StepTrace.label(action), verdict: "\(verdict)",
                                                   ms: Self.ms(took), settle: settles?.takeSettle()))
                    history.append(entry)
                    if let line = LoopDetector.nudge(verdict) { nudge = line }
                    last = action
                    if case .tool = action { break } // a tool ends the batch; its result goes to the next step
                }
                record()
                // After the whole batch, so the nudge is the newest line the model reads.
                if let nudge {
                    history.append(nudge)
                    nudged = true
                }
                if history.count > 16 { history.removeFirst(history.count - 16) }
                priorThumbnail = obs.thumbnailJPEG

                // Waits and tools don't move the screen: no settle delay.
                if case .wait = last { continue }
                if case .tool = last { continue }
                if settleDelayNanoseconds > 0 {
                    try check()
                    try await Task.sleep(nanoseconds: settleDelayNanoseconds)
                    try check()
                }
            }
        } catch {
            // A cancelled or superseded operation may throw a driver or network error on its way out.
            try check()
            throw error
        }
        throw VisionFailure.message("Reached the step limit before finishing.")
    }

    static func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }

    // Runs in its own task so cancel() (the stop shortcut) kills it as well as Task cancellation.
    private func runTool(_ call: SystemToolCall) async -> SystemToolResult {
        let task = Task { [tools] in await tools.run(call) }
        toolTask = task
        defer { if toolTask == task { toolTask = nil } }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    // A valid batch of 1-3 actions runs in order; anything else falls back to the single action.
    static func batch(_ result: VisionStepResult) -> [VisionAction] {
        guard let actions = result.actions, (1...VisionStepResult.maxActions).contains(actions.count) else { return [result.action] }
        return actions
    }

    // answer and done end the run: the text to return, or a failure. nil for every other action.
    static func finish(_ action: VisionAction, thought: String) throws -> String? {
        switch action {
        case .answer(let text):
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answer.isEmpty { return answer }
            let thought = thought.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !thought.isEmpty else { throw VisionFailure.message("The model returned an empty answer.") }
            return thought
        case .done(let success, let text):
            let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard success else { throw VisionFailure.message(message.isEmpty ? "Stopped." : message) }
            return message.isEmpty ? "Done." : message
        default:
            return nil
        }
    }

    // "3. Search results are showing → Type and submit"; a step without a thought stays a bare label.
    static func historyEntry(step: Int, thought: String, action: VisionAction) -> String {
        let words = thought.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !words.isEmpty else { return action.historyLabel }
        let short = words.count > 120 ? words.prefix(119) + "…" : words
        return "\(step). \(short) → \(action.historyLabel)"
    }
}

extension VisionAction {
    static let toolVerbs = ["read_file": "Reading", "write_file": "Writing", "edit_file": "Editing", "glob": "Searching",
                            "grep": "Searching", "list_dir": "Listing", "web_fetch": "Fetching",
                            "conversation_history": "Searching history"]

    var activity: DiveActivity {
        switch self {
        case .leftClick, .tripleClick, .middleClick: .clicking
        case .doubleClick: .doubleClicking
        case .rightClick: .rightClicking
        case .move: .hovering
        case .drag: .dragging
        case .type: .typing
        case .key: .pressingKey
        case .scroll: .scrolling
        case .openURL: .openingWebsite
        case .openApp: .openingApp
        case .wait, .answer, .done: .waiting
        case .tool(let call):
            if call.kind == "applescript" { .runningTool("AppleScript") } else {
                .runningTool((Self.toolVerbs[call.kind] ?? "Running") + ": " + call.summary)
            }
        }
    }
}

// Spots the agent going round in circles: near-identical actions repeating in cycles of 1-3 steps. Waits are skipped.
// Detections escalate while the loop goes on: a note, then a firm warning, then the run stops.
// Any non-looping action starts over.
struct LoopDetector {
    enum Verdict: Equatable { case ok, note, warn, stop }

    static let note = "Note: you are repeating the same steps and the screen is not changing. If the goal is already "
        + "visible on screen, reply done now. If something is loading, use wait (up to 60 seconds). "
        + "Otherwise try a different approach."
    static let warning = "Warning: you have repeated the same action several times and the screen is not changing. "
        + "Do NOT do it again. If something is loading, use wait (up to 60 seconds). Otherwise try a clearly "
        + "different approach, or reply done with status failure explaining what blocked you."
    static let stopMessage = "Stopped because PandaDive kept repeating the same steps."
    static let tolerance = 0.02

    /// The history line for a verdict, nil when there is nothing to say.
    static func nudge(_ verdict: Verdict) -> String? {
        switch verdict {
        case .note: note
        case .warn: warning
        case .ok, .stop: nil
        }
    }

    private var recent: [VisionAction] = []
    private var strikes = 0

    mutating func record(_ action: VisionAction) -> Verdict {
        // Waiting for a page is not going round in circles: waits are invisible here (VisionLoop caps them by time).
        if case .wait = action { return .ok }
        recent = Array((recent + [action]).suffix(6))
        // One action must occur three times in a row (Tab, Tab is fine); 2- and 3-step cycles must occur twice.
        let looping = (1...3).contains { period in
            let window = period == 1 ? 3 : period * 2
            guard recent.count >= window else { return false }
            let tail = Array(recent.suffix(window))
            return (period..<window).allSatisfy { Self.same(tail[$0], tail[$0 - period]) }
        }
        strikes = looping ? strikes + 1 : 0
        return switch strikes {
        case 0: .ok
        case 1: .note
        case 2: .warn
        default: .stop
        }
    }

    static func same(_ a: VisionAction, _ b: VisionAction) -> Bool {
        func near(_ p: Double?, _ q: Double?) -> Bool {
            switch (p, q) {
            case (nil, nil): true
            case let (p?, q?): abs(p - q) <= tolerance
            default: false
            }
        }
        func text(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        func host(_ raw: String) -> String { URL(string: raw)?.host?.lowercased() ?? text(raw) }

        switch (a, b) {
        case let (.leftClick(x1, y1, m1), .leftClick(x2, y2, m2)), let (.doubleClick(x1, y1, m1), .doubleClick(x2, y2, m2)),
             let (.rightClick(x1, y1, m1), .rightClick(x2, y2, m2)), let (.tripleClick(x1, y1, m1), .tripleClick(x2, y2, m2)):
            return Set(m1) == Set(m2) && near(x1, x2) && near(y1, y2)
        case let (.middleClick(x1, y1), .middleClick(x2, y2)), let (.move(x1, y1), .move(x2, y2)):
            return near(x1, x2) && near(y1, y2)
        case let (.drag(x1, y1, tx1, ty1, p1, m1), .drag(x2, y2, tx2, ty2, p2, m2)):
            return Set(m1) == Set(m2) && near(x1, x2) && near(y1, y2) && near(tx1, tx2) && near(ty1, ty2)
                && p1.count == p2.count && zip(p1, p2).allSatisfy { near(Double($0.x), Double($1.x)) && near(Double($0.y), Double($1.y)) }
        case let (.type(t1, s1), .type(t2, s2)): return s1 == s2 && text(t1) == text(t2)
        case let (.key(k1), .key(k2)): return k1.map(text) == k2.map(text)
        case let (.scroll(x1, y1, d1, h1), .scroll(x2, y2, d2, h2)):
            return d1 == d2 && h1 == h2 && near(x1, x2) && near(y1, y2)
        case let (.openURL(u1), .openURL(u2)): return host(u1) == host(u2)
        case let (.openApp(n1), .openApp(n2)): return text(n1) == text(n2)
        default: return a == b
        }
    }
}
