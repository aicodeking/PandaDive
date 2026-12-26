import Foundation
import Combine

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

enum VisionRunState: Equatable, Sendable {
    case running, pausing
    case paused(reason: String)
    case asking(question: String, options: [String])
    case finished
}

@MainActor
final class VisionLoop: ObservableObject {
    @Published private(set) var state: VisionRunState = .finished {
        didSet { onStateChange(state) }
    }
    var onStateChange: (VisionRunState) -> Void = { _ in }
    private var suspended: CheckedContinuation<String?, Never>?
    private var userNotes: [String] = []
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
    typealias AppTool = @MainActor (String, Data) async -> SystemToolResult
    private let offeredTools: Set<String>
    private let appTool: AppTool?
    private let tools: SystemTools
    // Only the Bambooed session supplies an app dispatcher. Scheduled runs
    // have an additional read-only RoutinePolicy on both executors.
    private var scheduledBambooed: Bool { appTool != nil && tools.policy != nil }

    // The step endpoint requires a valid image even for a tool-only request.
    // This fixed gray PNG contains no pixels or metadata from the user's Mac.
    private static let blank = VisionObservation(
        imageJPEG: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAAAAACPAi4CAAAAOGVYSWZNTQAqAAAACAABh2kABAAAAAEAAAAaAAAAAAACoAIABAAAAAEAAABAoAMABAAAAAEAAABAAAAAAGWZYIoAAABFSURBVFgJ7dSxDQAgDMTAh/2nZQKEokyQhuLoQ2G9vU5mb8/OEx9g8DZkBxjYQdWUC1zgAheKABe4wAUuNAE90INfenABfOsBcmjSomgAAAAASUVORK5CYII=")!,
        thumbnailJPEG: Data(), screenWidth: 64, screenHeight: 64, displayOriginX: 0, displayOriginY: 0,
        activeApp: "", windowTitle: "Scheduled routine. No screen available. Use read-only tools and answer.")
    private let trace: StepTrace?
    private var lifecycleOwner: UUID?
    private var active: UUID?
    private var toolTask: Task<SystemToolResult, Never>?
    private let reflex: ReflexSettings
    private let controlSource: (any ControlReading)?
    private let recipeDirectory: URL?
    /// The display of the newest capture, in global points. A control reader must read this display.
    private(set) var captureDisplay: CGRect?

    // MacScreenDriver.capture waits for the screen to settle, so no fixed delay by default.
    init(client: any VisionClient, driver: any ScreenDriver, maxSteps: Int? = nil,
         settleDelayNanoseconds: UInt64 = 0, tools: SystemTools = SystemTools(), trace: StepTrace? = nil,
         offeredTools: Set<String> = [], appTool: AppTool? = nil,
         reflex: ReflexSettings = .off, controls: (any ControlReading)? = nil, recipeDirectory: URL? = nil) {
        self.reflex = reflex
        controlSource = controls
        self.recipeDirectory = recipeDirectory
        self.client = client
        self.tools = tools
        self.offeredTools = offeredTools
        self.appTool = appTool
        self.trace = trace
        self.driver = driver
        self.maxSteps = maxSteps ?? client.taskLimit
        self.settleDelayNanoseconds = settleDelayNanoseconds
    }

    func pause() {
        guard state == .running else { return }
        state = .pausing
    }

    func steer(_ note: String) {
        guard active != nil else { return }
        userNotes = VisionNotes.bounded(userNotes + [note])
    }

    /// Asking requires an answer. A manual pause or hand-off can resume without a note.
    func resume(note: String? = nil) {
        guard let suspended else { return }
        let notes = VisionNotes.bounded([note ?? ""])
        if case .asking = state, notes.isEmpty { return }
        self.suspended = nil
        state = .running
        suspended.resume(returning: notes.first)
    }

    func cancel() {
        active = nil
        toolTask?.cancel()
        driver.cancel()
        let wake = suspended
        suspended = nil
        userNotes.removeAll()
        if state != .finished { state = .finished }
        wake?.resume(returning: nil)
    }

    private func waitForUser(_ prompt: VisionRunState, token: UUID) async throws -> String? {
        // Between operations the driver's cancel drops the live stream and its cached frame.
        // The next capture starts a new stream, including through RecordingDriver.
        driver.cancel()
        let note: String? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard active == token, !Task.isCancelled else { continuation.resume(returning: nil); return }
                suspended = continuation
                state = prompt // observers may resume or stop synchronously
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.active == token else { return }
                self.cancel()
            }
        }
        guard active == token else { throw CancellationError() }
        try Task.checkCancellation()
        return note
    }

    func run(goal: String, status: @escaping @MainActor (String) -> Void,
             onQuota: @escaping @MainActor (VisionQuota) -> Void = { _ in }) async throws -> String {
        try Task.checkCancellation()
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, goal.utf8.count <= 4000, !goal.utf8.contains(0) else {
            throw VisionFailure.message("Enter a goal of up to 4000 bytes without null characters.")
        }

        if !scheduledBambooed { try tools.policy?.require("computer_use", ["goal": goal]) }
        if active != nil { cancel() }
        let token = UUID()
        active = token
        state = .running
        defer {
            if active == token {
                active = nil
                userNotes.removeAll()
                state = .finished
            }
        }

        guard active == token else { throw CancellationError() }
        lifecycleOwner = token
        await client.beginRun(goal: goal)
        let tap = client.fastStepMode ? LiveFrameTap { [weak self] jpeg, width, height in
            Task { @MainActor in
                guard let self, self.active == token, self.state == .running else { return }
                await self.client.pushLiveFrame(jpeg, width: width, height: height)
            }
        } : nil
        let outcome: Result<String, Error>
        do {
            outcome = .success(try await LiveFrameTap.$current.withValue(tap) {
                try await execute(goal: goal, token: token, status: status, onQuota: onQuota)
            })
        } catch {
            outcome = .failure(error)
        }
        tap?.detach()
        // A superseded run must not close the replacement run's connection.
        if lifecycleOwner == token {
            lifecycleOwner = nil
            await client.endRun()
        }
        return try outcome.get()
    }

    private func execute(goal: String, token: UUID, status: @escaping @MainActor (String) -> Void,
                         onQuota: @escaping @MainActor (VisionQuota) -> Void) async throws -> String {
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
        let warm = Task {
            guard state == .running || state == .finished else { return }
            await client.warmUp()
        }
        defer { warm.cancel() }

        let settles = driver as? SettleReporting
        let runID = String(UUID().uuidString.prefix(8))
        var waited = 0.0 // seconds of model waits in a row
        var nudged = false // the previous step was told it is looping: say so while the model thinks

        // A long wait: a live countdown each second, then "Resuming…".
        func waitOut(_ seconds: Double) async throws {
            var left = seconds
            while left > 0, state == .running {
                try report(.waitingToLoad(seconds: Int(left.rounded(.up))))
                guard state == .running else { return }
                let slice = min(Self.waitSlice, left)
                try await sleep(slice)
                try check()
                left -= slice
            }
            if state == .running { try report(.resuming) }
        }

        func resetAfterResume() {
            priorThumbnail = nil
            loops = LoopDetector()
            waited = 0
            nudged = false
            history.append("The user resumed the run and may have changed the screen. Check the new frame.")
            history = Array(history.suffix(16))
        }

        // Checked programs and recipes: attended Bambooed screen runs with a switch on only.
        let runner = scheduledBambooed ? nil : ProgramRunner(goal: goal, settings: reflex, client: client,
                                                             reader: controlSource, recipeDirectory: recipeDirectory)
        var step = 0
        var prompt: VisionRunState?
        var screen = Self.blank
        // The step log line for the current model request.
        var line = TraceLine()
        var traced: [StepTrace.Action] = []
        var nudge: String?
        var firstEntry: (index: Int, action: VisionAction)?

        func record(stop: String? = nil) {
            guard let trace else { return }
            let program = line.program
            // A program can stop before its reply ends, and a replay asks no model at all.
            let answered = program?.received ?? line.answered
            let entry = StepTrace.Step(time: Date(), run: runID, goal: StepTrace.clip(goal, 80), step: step,
                                       thought: StepTrace.clip(line.thought, 200),
                                       captureMs: Self.ms(line.captured - line.captureStart), capture: line.captureSettle,
                                       modelMs: max(0, Self.ms(answered - line.captured)), actions: traced,
                                       waitedMs: Self.ms(waited), stop: stop, program: program?.length,
                                       ran: program?.ran, ended: program?.ended, recipe: program?.recipe,
                                       firstStepMs: program?.firstStepMs)
            do { try trace.append(entry) } catch { NSLog("PandaDive step trace not written: %@", "\(error)") }
        }

        // One action through every guard: loop detector, wait caps, tools, hand-offs, the driver's input review.
        func act(_ action: VisionAction, thought entryThought: String) async throws -> VisionActFlow {
            guard state == .running else { return .ended }
            switch action {
            case .answer, .done: record(stop: StepTrace.label(action))
            default: break
            }
            if let finished = try Self.finish(action, thought: line.thought) {
                runner?.finished(by: action)
                return .finished(finished)
            }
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
            guard state == .running else { return .ended }
            var entry = Self.historyEntry(step: step, thought: entryThought, action: action)
            let started = now()
            if case .tool(let call) = action {
                let outcome = await runTool { [tools] in await tools.run(call) }
                try check()
                onTool(call, outcome)
                toolOutput = VisionToolOutput(kind: call.kind, result: outcome)
                entry += outcome.ok ? " → ok" : " → failed"
            } else if case .appTool(let name, let arguments) = action {
                guard let appTool else { throw VisionFailure.message("App tools are unavailable in this run.") }
                let outcome = await runTool { await appTool(name, arguments) }
                try check()
                toolOutput = VisionToolOutput(kind: "app_tool", result: outcome, name: name)
                entry += outcome.ok ? " → ok" : " → failed"
            } else if scheduledBambooed {
                throw RoutineError("Scheduled Bambooed routines cannot control the screen.")
            } else if case .wait(let seconds) = action, seconds > Self.shortWait {
                try await waitOut(seconds)
            } else {
                try tools.policy?.require("computer_use")
                do {
                    try await driver.perform(action, on: screen)
                } catch let request as RecoverableError & LocalizedError {
                    try check()
                    traced.append(.init(action: "Hand off", verdict: "ok", ms: Self.ms(now() - started), settle: nil))
                    record()
                    runner?.reject(.handedOff)
                    guard state == .running else { return .handedOff }
                    let reason = request.errorDescription ?? "Please take over this step."
                    let options = request.recoveryOptions
                    guard options.count == 2 else {
                        prompt = .paused(reason: reason)
                        return .handedOff
                    }
                    // Local choices are never steering notes. Discard the remainder of this
                    // batch even on approval and never ask a provider to repeat the action.
                    let choice = try await waitForUser(.asking(question: reason, options: options), token: token)
                    resetAfterResume()
                    guard state == .running, choice == options[1] else { return .handedOff }
                    try tools.policy?.require("computer_use")
                    let fresh = try await driver.capture()
                    try check()
                    guard state == .running else { return .handedOff }
                    guard fresh == screen, request.attemptRecovery(optionIndex: 1) else {
                        prompt = .paused(reason: "The screen changed. Finish this step yourself before continuing.")
                        return .handedOff
                    }
                    do {
                        try await driver.perform(action, on: fresh)
                        try check()
                        history.append(action.historyLabel)
                    } catch let changed as RecoverableError & LocalizedError {
                        prompt = .paused(reason: changed.errorDescription ?? "Please take over this step.")
                    }
                    return .handedOff
                }
                try check()
            }
            let took = now() - started
            if isWait { waited += took }
            traced.append(StepTrace.Action(action: StepTrace.label(action), verdict: "\(verdict)",
                                           ms: Self.ms(took), settle: settles?.takeSettle()))
            if firstEntry == nil { firstEntry = (history.count, action) }
            history.append(entry)
            if let note = LoopDetector.nudge(verdict) { nudge = note }
            return .ran
        }

        // After a batch or program: log it, then prepare the next request.
        func endTurn(last: VisionAction?) async throws {
            record()
            try check()
            guard state == .running else { return }
            // After the whole batch, so the nudge is the newest line the model reads.
            if let nudge {
                history.append(nudge)
                nudged = true
            }
            if history.count > 16 { history.removeFirst(history.count - 16) }
            priorThumbnail = scheduledBambooed || client.fastStepMode ? nil : screen.thumbnailJPEG

            // Waits and tools don't move the screen: no settle delay.
            if case .wait = last { return }
            if toolOutput != nil { return }
            if !client.fastStepMode && settleDelayNanoseconds > 0 {
                try check()
                try await Task.sleep(nanoseconds: settleDelayNanoseconds)
                try check()
            }
        }

        let hooks = ProgramHooks(
            check: check, running: { [unowned self] in state == .running }, notes: { [unowned self] in userNotes },
            act: { try await act($0, thought: $1) },
            ask: { [unowned self] question, options in
                try await waitForUser(.asking(question: question, options: options), token: token)
            },
            note: { history.append($0) },
            answered: { [unowned self] thought, quota in
                line.thought = thought
                line.answered = now()
                // The first step ran before its thought arrived.
                if let first = firstEntry, history.indices.contains(first.index) {
                    history[first.index] = Self.historyEntry(step: step, thought: thought, action: first.action)
                }
                if let quota { onQuota(quota) }
            },
            trace: { line.program = $0 },
            markLoose: { evidence in
                guard let last = traced.popLast() else { return }
                traced.append(.init(action: last.action + " [loose: \(evidence.rawValue)]", verdict: last.verdict,
                                    ms: last.ms, settle: last.settle))
            },
            now: { [unowned self] in now() },
            sleep: { [unowned self] in try await sleep($0) })

        do {
            steps: while true {
                try check()
                if state == .pausing || prompt != nil {
                    if let note = try await waitForUser(prompt ?? .paused(reason: "Paused"), token: token) {
                        steer(note)
                    }
                    runner?.reject(.tookOver)
                    prompt = nil
                    resetAfterResume()
                    continue
                }
                guard step < maxSteps else { break }
                if !scheduledBambooed { try report(.looking) }
                guard state == .running else { continue }
                line = TraceLine(captureStart: now())
                traced = []
                nudge = nil
                firstEntry = nil
                if scheduledBambooed {
                    screen = Self.blank
                } else {
                    try tools.policy?.require("computer_use")
                    if let runner {
                        screen = try await runner.capture(display: captureDisplay, displayed: { captureDisplay = $0 }) {
                            try await driver.capture()
                        }
                    } else {
                        screen = try await driver.capture()
                    }
                }
                line.captured = now()
                line.captureSettle = settles?.takeSettle()
                guard state == .running else { continue }
                try report(nudged ? .rethinking : .thinking)
                guard state == .running else { continue }
                nudged = false
                step += 1 // count model requests, including replies discarded after a pause
                let result: VisionStepResult
                do {
                    if let runner, let outcome = try await runner.turn(
                        goal: goal, screen: screen, priorJPEG: priorThumbnail, history: history, stepNumber: step,
                        toolOutput: toolOutput, userNotes: userNotes, hooks: hooks) {
                        switch outcome {
                        case .reply(let reply): result = reply
                        case .ran(let last):
                            toolOutput = nil
                            try await endTurn(last: last)
                            continue
                        case .handedOff:
                            toolOutput = nil
                            continue
                        case .finished(let text):
                            record(stop: "Done")
                            return text
                        }
                    } else {
                        result = try await client.step(goal: goal, latest: screen, priorJPEG: priorThumbnail,
                                                       history: history, stepNumber: step, toolOutput: toolOutput,
                                                       userNotes: userNotes)
                    }
                } catch let failure as VisionFailure where Self.unsupportedStep(failure) && !scheduledBambooed {
                    // Legacy providers cannot decode ask_user/hand_off. Their parsers report the
                    // same rejection for malformed actions. Never guess an action or a reply.
                    try check()
                    prompt = .paused(reason: "The model returned a step PandaDive can’t use. Take over, then continue.")
                    continue
                }
                line.answered = now()
                line.thought = result.thought
                toolOutput = nil
                try check()
                if let quota = result.quota {
                    onQuota(quota)
                    try check()
                }

                guard state == .running else { record(); continue }
                let actions: [VisionAction]
                if scheduledBambooed && result.directive.action == nil {
                    throw RoutineError("This routine needs your input. Run it manually to continue.")
                }
                switch result.directive {
                case .askUser(let question, let options):
                    prompt = .asking(question: question, options: options)
                    history.append("Asked the user: " + question)
                    traced.append(.init(action: "Ask user", verdict: "ok", ms: 0, settle: nil))
                    runner?.reject(.askedUser)
                    record()
                    continue
                case .handOff(let reason, let message):
                    prompt = .paused(reason: message)
                    history.append("Handed control to the user (\(reason)).")
                    traced.append(.init(action: "Hand off", verdict: "ok", ms: 0, settle: nil))
                    runner?.reject(.handedOff)
                    record()
                    continue
                case .action(let primary):
                    // Preflight the entire response before even the first click.
                    for action in [primary] + (result.actions ?? []) {
                        switch action {
                        case .tool(let call):
                            guard SystemTools.kinds.contains(call.kind), offeredTools.contains(call.kind) else {
                                throw VisionFailure.message("This system tool was not offered.")
                            }
                        case .appTool(let name, _):
                            guard appTool != nil, offeredTools.contains(name), !SystemTools.kinds.contains(name) else {
                                throw VisionFailure.message("This app tool was not offered.")
                            }
                        case .openURL: try tools.policy?.require("open_url")
                        case .openApp: try tools.policy?.require("open_app")
                        default: break
                        }
                    }
                    actions = Self.batch(result.actions, fallback: primary)
                }
                batch: for (offset, action) in actions.enumerated() {
                    if offset > 0 { await runner?.refreshForRecording() }
                    switch try await act(action, thought: offset == 0 ? result.thought : "") {
                    case .ran:
                        runner?.recordPlain(action)
                        if toolOutput != nil { break batch } // a tool ends the batch; its result goes to the next step
                    case .ended: break batch
                    case .handedOff: continue steps
                    case .finished(let text): return text
                    }
                }
                try await endTurn(last: actions.last)
            }
        } catch {
            // A cancelled or superseded operation may throw a driver or network error on its way out.
            try check()
            throw error
        }
        throw VisionFailure.message("Reached the step limit before finishing.")
    }

    // Match only the existing HTTP/stream and CLI action parser rejections.
    private static func unsupportedStep(_ failure: VisionFailure) -> Bool {
        failure == .message("The vision model returned an invalid step or an unsupported action.") ||
            failure == .message("The CLI returned an invalid or unsafe computer action.")
    }

    static func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }

    // Runs in its own task so cancel() (the stop shortcut) kills it as well as Task cancellation.
    private func runTool(_ operation: @escaping @MainActor () async -> SystemToolResult) async -> SystemToolResult {
        let task = Task { await operation() }
        toolTask = task
        defer { if toolTask == task { toolTask = nil } }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    // A valid batch of 1-3 actions runs in order; anything else falls back to the single action.
    static func batch(_ actions: [VisionAction]?, fallback: VisionAction) -> [VisionAction] {
        guard let actions, (1...VisionStepResult.maxActions).contains(actions.count) else { return [fallback] }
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
        case .appTool(let name, _): .runningTool(name.replacingOccurrences(of: "_", with: " ").capitalized)
        case .tool(let call):
            if call.kind == "applescript" { .runningTool("AppleScript") } else {
                .runningTool((Self.toolVerbs[call.kind] ?? "Running") + ": " + call.summary)
            }
        }
    }
}

/// The step log line being built for one model request.
private struct TraceLine {
    var captureStart = 0.0, captured = 0.0, answered = 0.0
    var captureSettle: SettleNote?
    var thought = ""
    var program: ProgramTrace?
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
