import Foundation

private struct LocalReview: LocalizedError, RecoverableError {
    let allow: @MainActor @Sendable () -> Void
    var errorDescription: String? { "Approve this one action?" }
    var recoveryOptions: [String] { ["I’ve handled it, continue", "Allow once"] }
    func attemptRecovery(optionIndex: Int) -> Bool {
        guard optionIndex == 1 else { return false }
        MainActor.assumeIsolated { allow() }
        return true
    }
}

@MainActor
private final class Fixture: VisionClient, ScreenDriver, SettleReporting {
    enum Stage { case capture, step, perform }

    struct Request {
        let goal: String
        let latest: VisionObservation
        let prior: Data?
        let history: [String]
        let step: Int
    }

    let plan: [VisionAction]
    let limit: Int
    var tools = SystemTools()
    var settle: UInt64 = 0
    var toolOutputs: [VisionToolOutput?] = []
    var notes: [[String]] = []
    var directives: [Int: VisionDirective] = [:]
    var states: [VisionRunState] = []
    let (changes, events) = AsyncStream<VisionRunState>.makeStream()
    var trace: StepTrace?
    var clock = 0.0 // advanced by model waits only
    var settleNote: SettleNote? // reported after each perform
    private var pendingNote: SettleNote?
    lazy var loop: VisionLoop = {
        let loop = VisionLoop(client: self, driver: self, maxSteps: limit, settleDelayNanoseconds: settle,
                              tools: tools, trace: trace, offeredTools: SystemTools.kinds)
        loop.onStateChange = { [unowned self] state in
            states.append(state)
            events.yield(state)
        }
        loop.now = { [unowned self] in clock }
        loop.sleep = { [unowned self] seconds in
            sleeps.append(seconds)
            clock += seconds
        }
        return loop
    }()
    var thought = ""
    var thoughts: [String] = []
    var quotas: [VisionQuota] = []
    var failure: (Stage, VisionFailure)?
    var observations: [VisionObservation] = []
    var requests: [Request] = []
    var actions: [VisionAction] = []
    var statuses: [String] = []
    var updates: [VisionQuota] = []
    var cancellations = 0
    var batches: [Int: [VisionAction]] = [:] // request index -> actions batch
    var failAction: (VisionAction, VisionFailure)?
    var sameFrame = false
    var beforePerform: (VisionAction) throws -> Void = { _ in }
    var onPerform: (VisionAction) -> Void = { _ in }
    var fastStepMode = false
    var lifecycle = [String]()
    func beginRun(goal: String) async { lifecycle.append(goal) }
    func endRun() async { lifecycle.append("end") }
    var warmUps = 0
    var sleeps: [Double] = [] // long-wait slices

    private var pauseAt: Stage?
    private var ready: CheckedContinuation<Void, Never>?
    private var pending: [CheckedContinuation<Void, Never>] = []

    init(_ plan: [VisionAction], limit: Int = 25) {
        self.plan = plan
        self.limit = limit
    }

    func run(_ goal: String = "Inspect screen") async throws -> String {
        try await loop.run(goal: goal, status: { self.statuses.append($0) },
                           onQuota: { self.updates.append($0) })
    }

    // The test resumes only once the selected dependency is suspended.
    func startPaused(at stage: Stage) async -> Task<String, Error> {
        pauseAt = stage
        let task = Task { try await run() }
        await withCheckedContinuation { ready = $0 }
        return task
    }

    func waitForPrompt() async -> VisionRunState {
        for await state in changes {
            switch state {
            case .paused, .asking: return state
            case .finished: fatalError("Run finished before pausing")
            default: continue
            }
        }
        fatalError("No user prompt")
    }

    func resumeNext() {
        pending.removeFirst().resume()
    }

    private func checkpoint(_ stage: Stage) async throws {
        if pauseAt == stage {
            pauseAt = nil
            await withCheckedContinuation { continuation in
                pending.append(continuation)
                ready!.resume()
                ready = nil
            }
        }
        if let (source, error) = failure, source == stage { throw error }
    }

    func capture() async throws -> VisionObservation {
        if let tap = LiveFrameTap.current {
            tap.detach = { self.lifecycle.append("detach") }
        }
        let n = UInt8(sameFrame ? 1 : observations.count + 1)
        let obs = VisionObservation(imageJPEG: Data([1, n]), thumbnailJPEG: Data([2, n]),
                                    screenWidth: 1440, screenHeight: 900,
                                    displayOriginX: -1440, displayOriginY: 0,
                                    activeApp: "Browser", windowTitle: "Page \(n)")
        observations.append(obs)
        try await checkpoint(.capture)
        return obs
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
              history: [String], stepNumber: Int) async throws -> VisionStepResult {
        let i = requests.count
        requests.append(Request(goal: goal, latest: latest, prior: priorJPEG, history: history, step: stepNumber))
        try await checkpoint(.step)
        precondition(i < plan.count, "Unexpected model request")
        return VisionStepResult(model: "fixture", thought: i < thoughts.count ? thoughts[i] : thought,
                                directive: directives[i] ?? .action(plan[i]),
                                quota: i < quotas.count ? quotas[i] : nil, actions: batches[i])
    }

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
              stepNumber: Int, toolOutput: VisionToolOutput?, userNotes: [String]) async throws -> VisionStepResult {
        notes.append(userNotes)
        toolOutputs.append(toolOutput)
        return try await step(goal: goal, latest: latest, priorJPEG: priorJPEG, history: history, stepNumber: stepNumber)
    }

    func warmUp() async { warmUps += 1 }

    func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
        let i = requests.count - 1
        let batch = batches[i].flatMap { (1...3).contains($0.count) ? $0 : nil } ?? [plan[i]]
        precondition(observation == requests.last?.latest && batch.contains(action))
        try beforePerform(action)
        actions.append(action)
        if case .wait(let seconds) = action { clock += seconds }
        pendingNote = settleNote
        onPerform(action)
        if let (failing, error) = failAction, failing == action { throw error }
        try await checkpoint(.perform)
    }

    func cancel() { cancellations += 1 }

    func takeSettle() -> SettleNote? {
        defer { pendingNote = nil }
        return pendingNote
    }

    func expectFailure(_ expected: VisionFailure, goal: String = "Inspect screen") async throws {
        do {
            _ = try await run(goal)
            fatalError("Expected \(expected)")
        } catch let failure as VisionFailure {
            precondition(failure == expected, "Got \(failure), expected \(expected)")
        }
    }
}

@main
@MainActor
private struct VisionLoopTests {
    static func expectCancelled(_ task: Task<String, Error>) async throws {
        do {
            _ = try await task.value
            fatalError("Cancelled run returned a result")
        } catch is CancellationError {}
    }

    // SystemTools is final: the approve closure records calls, denies, or blocks to stand in for a slow tool.
    final class Approvals: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [SystemToolCall] = []
        var seen: [SystemToolCall] { lock.withLock { calls } }
        func record(_ call: SystemToolCall) { lock.withLock { calls.append(call) } }
    }

    // Waiting for a page never trips the loop guard; only 5 minutes of waiting in a row stops the run.
    static func waitTests(_ passed: (String) -> Void) async throws {
        let pause = VisionAction.wait(seconds: 2)
        let patient = Fixture(Array(repeating: pause, count: 5) + [.answer("Loaded")])
        let loaded = try await patient.run()
        precondition(loaded == "Loaded" && patient.actions.count == 5)
        precondition(patient.requests.allSatisfy { !$0.history.contains(LoopDetector.warning) })
        passed("five waits in a row do not count as a loop")

        let click = VisionAction.leftClick(x: 0.4, y: 0.4)
        let retry = Fixture(Array(repeating: [click, pause], count: 4).flatMap { $0 } + [click, .answer("never")])
        try await retry.expectFailure(.message(LoopDetector.stopMessage))
        precondition(retry.actions == Array(repeating: [click, pause], count: 4).flatMap { $0 })
        precondition(retry.requests[5].history.last == LoopDetector.note)
        precondition(retry.requests[7].history.last == LoopDetector.warning)
        passed("the same click with waits between still notes, warns, then stops")

        let long = VisionAction.wait(seconds: 60)
        let endless = Fixture(Array(repeating: long, count: 7) + [.answer("never")])
        try await endless.expectFailure(.message(VisionLoop.waitCapMessage))
        precondition(endless.requests.count == 6 && endless.clock == 300 && endless.actions.isEmpty)
        precondition(VisionLoop.waitCapMessage.contains("5 minutes"))
        passed("5 minutes of waiting in a row stops the run")

        let reset = Fixture(Array(repeating: long, count: 4) + [click] + Array(repeating: long, count: 4) + [.answer("ok")])
        let ok = try await reset.run()
        precondition(ok == "ok" && reset.clock == 480)
        passed("another action resets the wait cap")

        // A long wait counts down in 1 s slices on the status line and overlay, then resumes.
        let loading = Fixture([.wait(seconds: 4.5), .answer("Loaded")])
        var shown: [DiveActivity] = []
        loading.loop.onActivity = { shown.append($0) }
        let loadedAnswer = try await loading.run()
        precondition(loadedAnswer == "Loaded")
        precondition(loading.sleeps == [1, 1, 1, 1, 0.5] && loading.actions.isEmpty)
        let countdown = (1...5).reversed().map { "Waiting for it to load · \($0)s" }
        precondition(loading.statuses.filter { $0.hasPrefix("Waiting for it to load") } == countdown)
        precondition(loading.statuses.contains("Resuming…")
                     && loading.statuses.firstIndex(of: "Resuming…")! > loading.statuses.firstIndex(of: countdown.last!)!)
        precondition(shown.contains(.waitingToLoad(seconds: 5)) && shown.contains(.resuming))
        precondition(DiveActivity.waitingToLoad(seconds: 42).label == "Waiting for it to load · 42s")
        passed("long waits count down each second, then resume")

        let quick = Fixture([.wait(seconds: 3), .answer("ok")])
        _ = try await quick.run()
        precondition(quick.actions == [.wait(seconds: 3)] && quick.sleeps.isEmpty)
        passed("short waits still go to the driver's settle wait")

        // Stop during a countdown ends the wait at the next slice, without a model request.
        let stopped = Fixture([.wait(seconds: 60), .answer("never")])
        stopped.loop.onActivity = { if $0 == .waitingToLoad(seconds: 57) { stopped.loop.cancel() } }
        do {
            _ = try await stopped.run()
            fatalError("Stopped wait continued")
        } catch is CancellationError {}
        precondition(stopped.sleeps.count == 3 && stopped.requests.count == 1)
        passed("cancel() ends a long wait at once")

        // Task cancellation interrupts the real sleep immediately.
        let real = Fixture([.wait(seconds: 60), .answer("never")])
        real.loop.sleep = { try await Task.sleep(for: .seconds($0)) }
        let started = Date()
        let waiting = Task { try await real.run() }
        while !real.statuses.contains(where: { $0.hasPrefix("Waiting for it to load") }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        waiting.cancel()
        try await expectCancelled(waiting)
        precondition(Date().timeIntervalSince(started) < 2)
        passed("Task cancellation interrupts a long wait")

        // Step trace: private file, labels only, rotation; written to a temp folder.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("logs/steps.jsonl")
        let secret = "hunter2-correct-horse-battery-staple-and-more-words"
        let traced = Fixture([.type(text: secret, submit: true), .openURL("https://mail.google.com/mail/u/0/?q=" + secret),
                              .tool(SystemToolCall(kind: "shell", command: "echo " + secret)), .answer("Sent " + secret)])
        traced.trace = StepTrace(url: url)
        traced.tools = SystemTools(approve: { _ in false })
        traced.settleNote = SettleNote(outcome: .loaded, ms: 1200)
        traced.thoughts = ["Type   the\nmessage", String(repeating: "t", count: 300)]
        _ = try await traced.run("Write an email to Ada saying hello " + String(repeating: "x", count: 100))
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let steps = try lines.map { try decoder.decode(StepTrace.Step.self, from: Data($0.utf8)) }
        precondition(steps.map(\.step) == [1, 2, 3, 4] && Set(steps.map(\.run)).count == 1)
        precondition(steps[0].goal.count == 80 && steps[0].goal.hasPrefix("Write an email to Ada"))
        precondition(steps[0].thought == "Type the message" && steps[1].thought.count == 200)
        precondition(steps[0].actions == [StepTrace.Action(action: "Type and submit (\(secret.count) chars)", verdict: "ok",
                                                          ms: 0, settle: SettleNote(outcome: .loaded, ms: 1200))])
        precondition(steps[1].actions.first?.action == "Open mail.google.com" && steps[3].stop == "Answer")
        precondition(steps[2].actions.first?.action == "Tool shell")
        precondition(!text.contains("hunter2"), "typed text, URLs, commands and answers stay out of the trace")
        let perms = { (path: String) in
            (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? -1
        }
        precondition(perms(url.path) == 0o600 && perms(url.deletingLastPathComponent().path) == 0o700)
        passed("step trace is private (0700/0600) and content-free")

        let stuck = Fixture([click, click, click, click, click, .answer("never")])
        stuck.trace = StepTrace(url: url)
        try await stuck.expectFailure(.message(LoopDetector.stopMessage))
        let last = try decoder.decode(StepTrace.Step.self, from: Data(try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n").last!.utf8))
        precondition(last.stop == LoopDetector.stopMessage && last.actions.map(\.verdict) == ["stop"])
        passed("loop stops are traced with their verdict")

        try Data(count: StepTrace.maxBytes).write(to: url)
        try StepTrace(url: url).append(steps[0])
        let rotated = dir.appendingPathComponent("logs/steps.1.jsonl")
        precondition(perms(rotated.path) == 0o600 && perms(url.path) == 0o600)
        let old = try Data(contentsOf: rotated), fresh = try String(contentsOf: url, encoding: .utf8)
        precondition(old.count == StepTrace.maxBytes && fresh.split(separator: "\n").count == 1)
        passed("step trace rotates at 2 MB")
    }

    static func toolTests(_ passed: (String) -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let note = dir.appendingPathComponent("note.txt").path
        try "hello".write(toFile: note, atomically: true, encoding: .utf8)
        let read = VisionAction.tool(SystemToolCall(kind: "read_file", path: note))
        let shell = VisionAction.tool(SystemToolCall(kind: "shell", command: "ls ~/Desktop"))
        let click = VisionAction.leftClick(x: 0.5, y: 0.5)

        for tail in [read, .appTool(name: "mail_search", arguments: Data())] {
            let unoffered = Fixture([click, .answer("ok")])
            unoffered.batches[0] = [click, tail]
            let loop = VisionLoop(client: unoffered, driver: unoffered)
            do { _ = try await loop.run(goal: "test", status: { _ in }) } catch is VisionFailure {}
            precondition(unoffered.actions.isEmpty, "Reject unoffered tools before any batch action")
        }
        passed("unoffered system and app tools reject the entire batch")

        for action in [VisionAction.openURL("https://example.test"), .openApp("Test")] {
            let scheduled = Fixture([action, .answer("ok")])
            scheduled.tools = SystemTools(conversation: ConversationStore(directory: dir), scope: .init(mode: "local"),
                                          policy: RoutinePolicy(allowedTools: ["computer_use"]))
            do { _ = try await scheduled.run() } catch is RoutineError {}
            precondition(scheduled.actions.isEmpty, "Screen grant must not grant open_url/open_app")
        }
        passed("scheduled screen actions require separate open_url and open_app grants")

        let legacy = Fixture([.type(text: "echo fixture", submit: true), .answer("ok")])
        legacy.tools = SystemTools(conversation: ConversationStore(directory: dir), scope: .init(mode: "local"),
                                   policy: RoutinePolicy(allowedTools: ["computer_use"]))
        do { _ = try await legacy.run() } catch is RoutineError {}
        precondition(legacy.actions.isEmpty && legacy.observations.isEmpty && legacy.requests.isEmpty,
                     "Saved screen permission must not allow terminal input or capture")
        passed("legacy scheduled computer_use denied before capture")

        // Runs through SystemTools, never the driver; result goes to the next step only; history line.
        let pause = VisionAction.wait(seconds: 0.2)
        let reading = Fixture([read, pause, .answer("ok")])
        reading.settle = 60_000_000_000 // a settle wait after the tool would hang the test
        reading.thought = "Check the note"
        var events: [DiveActivity] = []
        reading.loop.onActivity = { events.append($0) }
        let readingAnswer = try await reading.run()
        precondition(readingAnswer == "ok")
        precondition(reading.actions == [pause] && reading.toolOutputs.count == 3)
        precondition(reading.toolOutputs[0] == nil && reading.toolOutputs[2] == nil)
        let output = reading.toolOutputs[1]!
        precondition(output.kind == "read_file" && output.result.ok && output.result.output.contains("hello"))
        precondition(read.historyLabel.hasPrefix("read_file: /") && read.historyLabel.count <= 92)
        precondition(reading.requests[1].history == ["1. Check the note → \(read.historyLabel) → ok"])
        let label = read.activity.label
        precondition(label.hasPrefix("Reading: /") && events.contains(read.activity) && reading.statuses.contains(label))
        passed("tool runs via SystemTools, skips settle, history line and tool_output on the next step only")

        let approvals = Approvals()
        let denying = Fixture([shell, .answer("ok")])
        denying.tools = SystemTools(approve: { approvals.record($0); return false })
        var labels: [DiveActivity] = []
        denying.loop.onActivity = { labels.append($0) }
        let denyingAnswer = try await denying.run()
        precondition(denyingAnswer == "ok")
        precondition(approvals.seen == [SystemToolCall(kind: "shell", command: "ls ~/Desktop")])
        precondition(denying.toolOutputs[1] == VisionToolOutput(kind: "shell",
                                                                result: SystemToolResult(ok: false, output: "Denied by user.")))
        precondition(denying.requests[1].history == ["shell: ls ~/Desktop → failed"])
        precondition(labels.contains(.runningTool("Running: ls ~/Desktop")))
        precondition(VisionAction.tool(SystemToolCall(kind: "applescript", script: "beep")).activity == .runningTool("AppleScript"))
        passed("failed tool reports → failed and its output; shell and AppleScript activity labels")

        // conversation_history runs locally against the store, never asks, and goes back as tool_output.
        let chat = ConversationStore(directory: dir.appendingPathComponent("chat"))
        try chat.append(mode: "bambooed", user: "Book Lisbon", assistant: "Booked.", status: .ok)
        let lookup = VisionAction.tool(SystemToolCall(kind: "conversation_history", query: "lisbon"))
        let remembering = Fixture([lookup, .answer("ok")])
        remembering.tools = SystemTools(approve: { _ in false }, conversation: chat, scope: .init(mode: "bambooed"))
        var finished: [(SystemToolCall, SystemToolResult)] = []
        remembering.loop.onTool = { finished.append(($0, $1)) }
        var looked: [DiveActivity] = []
        remembering.loop.onActivity = { looked.append($0) }
        let remembered = try await remembering.run()
        precondition(remembered == "ok" && remembering.actions.isEmpty)
        let found = remembering.toolOutputs[1]!
        precondition(found.kind == "conversation_history" && found.result.ok)
        precondition(found.result.output == "#1 \(chat.turns()[0].time) [ok]\nUser: Book Lisbon\nPandaDive: Booked.")
        precondition(finished.count == 1 && finished[0].0.kind == "conversation_history" && finished[0].1 == found.result)
        precondition(looked.contains(.runningTool("Searching history: lisbon")))
        precondition(remembering.requests[1].history == ["conversation_history: lisbon → ok"])
        passed("conversation_history tool action reads the store and returns its output")

        let batch = Fixture([click, .answer("ok")])
        batch.tools = SystemTools(approve: { _ in false })
        batch.batches = [0: [click, shell, .type(text: "x", submit: false)]]
        let batchAnswer = try await batch.run()
        precondition(batchAnswer == "ok")
        precondition(batch.actions == [click] && batch.toolOutputs[1]?.kind == "shell")
        passed("a tool ends the batch")

        // Repeated identical tool calls are a loop: a note on the third, a warning on the fourth, stop on the fifth.
        let repeating = Fixture([shell, shell, shell, shell, shell, .answer("never")])
        repeating.tools = SystemTools(approve: { _ in false })
        try await repeating.expectFailure(.message(LoopDetector.stopMessage))
        precondition(repeating.requests.count == 5 && repeating.requests[3].history.last == LoopDetector.note
                     && repeating.requests[4].history.last == LoopDetector.warning)
        passed("loop detector stops repeated tool calls")

        // Cancellation reaches a running tool both through cancel() (stop shortcut) and Task cancellation.
        for viaStop in [true, false] {
            let blocked = Approvals()
            let slow = Fixture([shell, .answer("never")])
            slow.tools = SystemTools(approve: { call in
                blocked.record(call)
                try? await Task.sleep(for: .seconds(60))
                return !Task.isCancelled
            })
            let started = Date()
            let task = Task { try await slow.run() }
            while blocked.seen.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            if viaStop { slow.loop.cancel() } else { task.cancel() }
            try await expectCancelled(task)
            precondition(Date().timeIntervalSince(started) < 10 && slow.requests.count == 1)
            passed("\(viaStop ? "cancel()" : "Task cancellation") stops a running tool")
        }
    }

    static func inputReviewTests(_ passed: (String) -> Void) async throws {
        let pay = VisionAction.leftClick(x: 0.35, y: 0.4)
        let answer = VisionAction.answer("done")
        for fast in [false, true] {
            let f = Fixture([pay, pay, answer])
            f.sameFrame = true
            f.fastStepMode = fast
            f.batches[0] = [pay, .key(keys: ["return"]), .answer("stale")]
            var allowed = false
            f.beforePerform = { _ in
                if allowed { allowed = false; return }
                throw LocalReview { allowed = true }
            }
            let task = Task { try await f.run() }
            let prompt = await f.waitForPrompt()
            precondition(prompt == .asking(question: "Approve this one action?",
                                           options: ["I’ve handled it, continue", "Allow once"]))
            precondition(f.actions.isEmpty && f.requests.count == 1 && f.cancellations == 1)
            f.loop.resume()
            precondition(f.loop.state == prompt)
            f.loop.resume(note: "Allow once")
            f.loop.resume(note: "Allow once")
            let again = await f.waitForPrompt()
            precondition(again == prompt && f.actions == [pay] && !allowed)
            precondition(f.requests.count == 2 && f.observations.count == 3)
            f.loop.resume(note: "I’ve handled it, continue")
            let result = try await task.value
            precondition(result == "done" && f.actions == [pay] && !allowed)
            precondition(f.notes == [[], [], []] && f.requests.allSatisfy { $0.prior == nil })
            precondition(f.requests.allSatisfy { !$0.history.contains("Allow once") })
            passed("local approval retries only once, skips stale batch and keeps choices local (fast \(fast))")
        }

        let changed = Fixture([pay, answer])
        changed.beforePerform = { _ in throw LocalReview { fatalError("approved on a different screen") } }
        let task = Task { try await changed.run() }
        _ = await changed.waitForPrompt()
        changed.loop.resume(note: "Allow once")
        guard case .paused(let reason) = await changed.waitForPrompt(), reason.contains("screen changed")
        else { fatalError("changed screen must discard approval") }
        precondition(changed.actions.isEmpty && changed.requests.count == 1)
        changed.loop.resume()
        _ = try await task.value
        precondition(changed.actions.isEmpty && changed.observations.count == 3 && changed.notes.last == [])
        passed("a changed screen drops the permission before a retry")

        for stop in [true, false] {
            let f = Fixture([pay])
            f.beforePerform = { _ in throw LocalReview { fatalError("granted after stop") } }
            let stopped = Task { try await f.run() }
            _ = await f.waitForPrompt()
            if stop { f.loop.cancel() } else { stopped.cancel() }
            try await expectCancelled(stopped)
            f.loop.resume(note: "Allow once")
            precondition(f.loop.state == .finished && f.actions.isEmpty && f.observations.count == 1)
            passed("\(stop ? "stop" : "cancellation") while awaiting sensitive input cannot dispatch")
        }

        for message in ["The vision model returned an invalid step or an unsupported action.",
                        "The CLI returned an invalid or unsafe computer action."] {
            let f = Fixture([pay, answer])
            f.failure = (.step, .message(message))
            let pending = Task { try await f.run() }
            guard case .paused = await f.waitForPrompt() else { fatalError("expected a local pause") }
            precondition(f.actions.isEmpty && f.requests.count == 1)
            f.failure = nil
            f.loop.resume()
            _ = try await pending.value
            precondition(f.actions.isEmpty && f.requests.last?.prior == nil && f.requests.count == 2)
            passed("unsupported provider reply pauses locally before a fresh step")
        }
    }

    static func controlTests(_ passed: (String) -> Void) async throws {
        let click = VisionAction.leftClick(x: 0.2, y: 0.5)
        let answer = VisionAction.answer("fresh")
        for stage in [Fixture.Stage.capture, .step, .perform] {
            let f = Fixture(stage == .capture ? [answer] : [click, answer], limit: stage == .capture ? 1 : 2)
            if stage != .capture { f.batches[0] = [click, .key(keys: ["return"]), .answer("stale")] }
            let task = await f.startPaused(at: stage)
            f.loop.pause()
            f.loop.pause()
            precondition(f.loop.state == .pausing && f.cancellations == 0)
            f.resumeNext()
            let prompt = await f.waitForPrompt()
            precondition(prompt == .paused(reason: "Paused") && f.loop.state == prompt)
            precondition(f.cancellations == 1 && f.observations.count == 1)
            precondition(f.requests.count == (stage == .capture ? 0 : 1))
            precondition(f.actions == (stage == .perform ? [click] : []))
            f.loop.pause()
            f.loop.resume(note: "  Changed tabs ")
            f.loop.resume(note: "duplicate")
            let result = try await task.value
            precondition(result == "fresh" && f.observations.count == 2)
            precondition(f.requests.last?.latest == f.observations[1] && f.requests.last?.prior == nil)
            precondition(f.requests.last?.history.last?.contains("may have changed the screen") == true)
            precondition(f.requests.map(\.step) == (stage == .capture ? [1] : [1, 2]))
            precondition(f.actions == (stage == .perform ? [click] : []) && f.notes.last == ["Changed tabs"])
            precondition(f.states == [.running, .pausing, prompt, .running, .finished])
            passed("pause during \(stage) drops stale work, double pause/resume is safe")
        }

        let steer = Fixture([click, answer, answer])
        let running = await steer.startPaused(at: .step)
        for i in 1...6 { steer.loop.steer("note \(i)") }
        steer.loop.steer("  ")
        precondition(steer.loop.state == .running)
        steer.resumeNext()
        _ = try await running.value
        precondition(steer.notes == [[], (2...6).map { "note \($0)" }])
        precondition(steer.actions == [click] && steer.states == [.running, .finished])
        _ = try await steer.run()
        precondition(steer.notes.last == [])
        passed("running steer preserves the latest five notes in order for this run only")

        let ask = VisionDirective.askUser(question: "Which city?", options: ["Paris", "Kyoto"])
        let handOff = VisionDirective.handOff(reason: "login", message: "Sign in to continue.")
        let f = Fixture([click, click, click, answer])
        f.directives = [1: ask, 2: handOff]
        let task = Task { try await f.run() }
        let question = await f.waitForPrompt()
        precondition(question == .asking(question: "Which city?", options: ["Paris", "Kyoto"]))
        f.loop.resume()
        f.loop.resume(note: "   ")
        precondition(f.loop.state == question && f.observations.count == 2 && f.requests.count == 2)
        f.loop.resume(note: "Kyoto")
        let prompt = await f.waitForPrompt()
        precondition(prompt == .paused(reason: "Sign in to continue.") && f.requests.count == 3)
        precondition(f.requests[2].history.contains { $0.contains("Which city?") })
        precondition(f.notes[2] == ["Kyoto"] && f.requests[2].prior == nil)
        passed("ask_user requires a nonempty answer and sends it with a fresh frame")
        f.loop.resume()
        let done = try await task.value
        precondition(done == "fresh" && f.actions == [click])
        precondition(f.notes.last == ["Kyoto"] && f.requests[3].prior == nil && f.observations.count == 4)
        precondition(f.requests[3].history.contains { $0.contains("login") })
        passed("hand_off pauses with its message and can resume without an answer")

        for directive in [ask, handOff] {
            for stop in [true, false] {
                let cancelled = Fixture([click])
                cancelled.directives[0] = directive
                let task = Task { try await cancelled.run() }
                _ = await cancelled.waitForPrompt()
                if stop { cancelled.loop.cancel() } else { task.cancel() }
                try await expectCancelled(task)
                cancelled.loop.resume(note: "late")
                precondition(cancelled.loop.state == .finished && cancelled.lifecycle == ["Inspect screen", "end"])
                precondition(cancelled.requests.count == 1 && cancelled.observations.count == 1 && cancelled.actions.isEmpty)
                passed("\(stop ? "stop" : "Task cancellation") releases \(directive == ask ? "asking" : "paused")")
            }
        }

        let repeated = Fixture(Array(repeating: click, count: 6) + [answer])
        repeated.onPerform = { _ in if repeated.actions.count == 4 { repeated.loop.pause() } }
        let repeating = Task { try await repeated.run() }
        _ = await repeated.waitForPrompt()
        repeated.loop.resume()
        _ = try await repeating.value
        precondition(repeated.requests[4].prior == nil && repeated.actions.count == 6)
        precondition(!repeated.requests[4].history.contains(LoopDetector.warning))
        passed("resume clears prior thumbnail, repetition strikes and pending warning")

        let waits = Fixture(Array(repeating: .wait(seconds: 60), count: 6) + [answer])
        waits.loop.onActivity = { activity in
            if waits.requests.count == 5 && activity == .waitingToLoad(seconds: 30) { waits.loop.pause() }
        }
        let waiting = Task { try await waits.run() }
        _ = await waits.waitForPrompt()
        precondition(waits.clock == 270)
        waits.loop.resume()
        _ = try await waiting.value
        precondition(waits.clock == 330 && waits.requests.count == 7)
        passed("pause interrupts countdown and resets wait budget on resume")

        let limited = Fixture([click, answer], limit: 1)
        let pending = await limited.startPaused(at: .step)
        limited.loop.pause()
        limited.resumeNext()
        _ = await limited.waitForPrompt()
        limited.loop.resume()
        do { _ = try await pending.value; fatalError("Pause bypassed step limit") }
        catch VisionFailure.message(let message) { precondition(message.contains("step limit")) }
        precondition(limited.requests.count == 1 && limited.actions.isEmpty)
        passed("a discarded reply still counts against the step limit")
    }

    static func main() async throws {
        var count = 0
        func passed(_ name: String) {
            count += 1
            print("PASS \(name)")
        }

        let goal = "Find cheap flights on Google Flights"
        let summary = "The cheapest flight to Lisbon is $315 nonstop."
        let click = VisionAction.leftClick(x: 304, y: 216)
        let fast = Fixture([click, .answer("ok")])
        fast.fastStepMode = true
        _ = try await fast.run(goal)
        precondition(fast.lifecycle == [goal, "detach", "end"] && fast.requests.allSatisfy { $0.prior == nil })
        let broken = Fixture([])
        broken.fastStepMode = true
        broken.failure = (.capture, .screenRecording)
        try await broken.expectFailure(.screenRecording)
        precondition(broken.lifecycle == ["Inspect screen", "detach", "end"])
        passed("fast run begins, skips prior images and detaches before ending on success and failure")
        let flights = Fixture([.openURL("https://www.google.com/travel/flights?hl=en"), click,
                               .type(text: "Lisbon", submit: false), .key(keys: ["return"]),
                               .answer(" \(summary)\n")])
        flights.quotas = (1...5).map { used in
            VisionQuota(plan: "Plus", monthlyLimit: 500, monthlyUsed: used, monthlyRemaining: 500 - used,
                        dailyLimit: 50, dailyUsed: used, dailyRemaining: 50 - used)
        }
        let answer = try await flights.run("  \(goal)\n")
        precondition(answer == summary && flights.updates == flights.quotas)
        precondition(flights.requests.count == 5 && flights.observations.count == 5)
        precondition(flights.actions == Array(flights.plan.dropLast()))
        let history = ["Open www.google.com", "Click (304.0, 216.0)", "Type", "Press return"]
        for (i, request) in flights.requests.enumerated() {
            precondition(request.goal == goal && request.step == i + 1)
            precondition(request.latest == flights.observations[i])
            precondition(request.prior == (i == 0 ? nil : flights.observations[i - 1].thumbnailJPEG))
            precondition(request.history == Array(history.prefix(i)))
        }
        let observe = ["Looking at screen…", "Thinking…"]
        let progress = ["Opening website…", "Clicking…", "Typing…", "Pressing key…"]
        precondition(flights.statuses == progress.flatMap { observe + [$0] } + observe)
        passed("Google Flights actions, status, history, thumbnails, answer and quota")

        let all = Fixture([click, .doubleClick(x: 0.2, y: 0.3), .rightClick(x: 0.4, y: 0.5),
                           .drag(x: 0.1, y: 0.2, toX: 0.3, toY: 0.4),
                           .type(text: "private text", submit: true), .key(keys: ["cmd", "v"]),
                           .scroll(x: nil, y: nil, dy: 123), .openURL("https://example.org/private"),
                           .openApp("Private App"), .wait(seconds: 2), .answer("private answer")])
        all.thought = "private reasoning"
        let verbs: [DiveActivity] = [.clicking, .doubleClicking, .rightClicking, .dragging, .typing, .pressingKey,
                                     .scrolling, .openingWebsite, .openingApp, .waiting]
        let labels = ["Clicking…", "Double-clicking…", "Right-clicking…", "Dragging…", "Typing…", "Pressing key…",
                      "Scrolling…", "Opening website…", "Opening app…", "Waiting…"]
        var events: [DiveActivity] = []
        all.loop.onActivity = { activity in
            events.append(activity)
            precondition(all.statuses.count == events.count && all.statuses.last == activity.label)
            let completed = all.actions.count
            precondition(all.observations.count == completed + (activity == .looking ? 0 : 1))
            precondition(all.requests.count == completed + (activity == .looking || activity == .thinking ? 0 : 1))
        }
        _ = try await all.run("private prompt")
        precondition(events == verbs.flatMap { [.looking, .thinking, $0] } + [.looking, .thinking])
        precondition(all.statuses == labels.flatMap { observe + [$0] } + observe)
        passed("all activities precede their steps exactly once with content-free labels")

        let fallback = Fixture([.answer(" \n")])
        fallback.thought = "  The calendar is open.\n"
        let thought = try await fallback.run()
        precondition(thought == "The calendar is open." && fallback.actions.isEmpty)
        passed("answer falls back to trimmed thought")
        try await Fixture([.answer("")]).expectFailure(.message("The model returned an empty answer."))
        passed("empty answer and thought fail cleanly")

        for (text, expected) in [(" Saved. ", "Saved."), ("\n", "Done.")] {
            let done = Fixture([.done(success: true, text: text)])
            let message = try await done.run()
            precondition(message == expected && done.actions.isEmpty)
            passed("done returns \(expected)")
        }
        for (text, expected) in [(" Unavailable. ", "Unavailable."), (" ", "Stopped.")] {
            let stopped = Fixture([.done(success: false, text: text)])
            try await stopped.expectFailure(.message(expected))
            precondition(stopped.actions.isEmpty)
            passed("unsuccessful done reports \(expected)")
        }

        let hint = LoopDetector.note, warning = LoopDetector.warning
        let looping = VisionFailure.message("Stopped because PandaDive kept repeating the same steps.")
        let recovery = Fixture([click, click, click, .scroll(x: nil, y: nil, dy: -4), click, .answer("Found")])
        let recovered = try await recovery.run()
        precondition(recovered == "Found" && recovery.actions == Array(recovery.plan.dropLast()))
        precondition(recovery.requests[2].history == [history[1], history[1]])
        precondition(recovery.requests[3].history == [history[1], history[1], history[1], hint])
        precondition(recovery.requests[5].history.suffix(2) == ["Scroll -4", history[1]])
        precondition(recovery.statuses.contains("Trying a different approach…"))
        passed("third identical action notes, fourth step recovers and resets repeats")

        let stuck = Fixture([click, click, click, click, click, .answer("Unexpected")])
        try await stuck.expectFailure(looping)
        precondition(stuck.actions == [click, click, click, click] && stuck.requests.count == 5)
        precondition(stuck.requests[3].history.last == hint && stuck.requests[4].history.last == warning)
        precondition(stuck.requests[4].history.filter { $0 == hint || $0 == warning }.count == 2)
        precondition(stuck.observations.count == 5)
        passed("note, then warning, then the fifth identical action stops before execution")

        let near = [VisionAction.leftClick(x: 0.41, y: 0.22), .leftClick(x: 0.42, y: 0.23),
                    .leftClick(x: 0.405, y: 0.215), .leftClick(x: 0.415, y: 0.225), .leftClick(x: 0.41, y: 0.22)]
        let jitter = Fixture(near + [.answer("Unexpected")])
        try await jitter.expectFailure(looping)
        precondition(jitter.actions == Array(near.prefix(4)) && jitter.requests[3].history.last == hint
                     && jitter.requests[4].history.last == warning)
        passed("near-identical clicks note, warn, then stop")

        // The nudge is the newest history line even after 16-entry trimming.
        let busy = (1...20).map { VisionAction.leftClick(x: Double($0) / 40, y: 0.5) }
        let trimmed = Fixture(busy + [click, click, click, .answer("ok")])
        _ = try await trimmed.run()
        let nudged = trimmed.requests[23].history
        precondition(nudged.count == 16 && nudged.last == hint)
        passed("the note survives the 16-entry trim as the newest line")

        let after = Fixture([click, click, click, .answer("ok")])
        after.batches = [2: [click, .type(text: "x", submit: false)]]
        _ = try await after.run()
        precondition(after.requests[3].history.suffix(2) == ["Type", hint])
        passed("the nudge follows every action of its batch")

        let search = VisionAction.type(text: "Lisbon flights", submit: true)
        let pairs: [VisionAction] = [.openURL("https://www.google.com/"), search,
                                     .openURL("https://www.google.com/search?q=x"), search, .openURL("https://WWW.google.com/?hl=en")]
        let pair = Fixture(pairs + [search, .answer("Unexpected")])
        try await pair.expectFailure(looping)
        precondition(pair.actions == pairs && pair.requests[4].history.last == hint
                     && pair.requests[5].history.last == warning)
        precondition(pair.requests[3].history.allSatisfy { $0 != hint })
        passed("A,B,A,B cycle warns then stops")

        let triple: [VisionAction] = [.key(keys: ["cmd", "l"]), .type(text: "x", submit: true), .leftClick(x: 0.5, y: 0.5),
                                      .key(keys: ["CMD", "L"]), .type(text: "X ", submit: true), .leftClick(x: 0.51, y: 0.5),
                                      .key(keys: ["cmd", "l"])]
        let cycle = Fixture(triple + [.type(text: "x", submit: true), .answer("Unexpected")])
        try await cycle.expectFailure(looping)
        precondition(cycle.actions == triple && cycle.requests[6].history.last == hint
                     && cycle.requests[7].history.last == warning)
        passed("A,B,C cycle warns then stops")

        let tab = VisionAction.key(keys: ["tab"])
        let legit: [VisionAction] = [tab, tab, .type(text: "Ada", submit: false), tab, .type(text: "Lovelace", submit: false),
                                     .leftClick(x: 0.1, y: 0.1), .leftClick(x: 0.2, y: 0.1), .leftClick(x: 0.3, y: 0.1)]
        let form = Fixture(legit + [.answer("Filled")])
        let filled = try await form.run()
        precondition(filled == "Filled" && form.actions == legit)
        precondition(form.requests.allSatisfy { !$0.history.contains(hint) && !$0.history.contains(warning) })
        passed("Tab, Tab and distinct steps do not trip the loop guard")

        let narrated = Fixture([.openURL("https://www.google.com/search?q=secret"), .type(text: "secret", submit: true),
                                .leftClick(x: 0.3, y: 0.4), .answer("Done")])
        narrated.thoughts = ["  Need a\nsearch page ", String(repeating: "a", count: 200), ""]
        _ = try await narrated.run()
        precondition(narrated.requests[3].history == [
            "1. Need a search page → Open www.google.com",
            "2. " + String(repeating: "a", count: 119) + "… → Type and submit",
            "Click (0.3, 0.4)"])
        precondition(narrated.requests[3].history.allSatisfy { !$0.contains("secret") })
        passed("history entries carry trimmed thoughts and content-free labels")

        var detector = LoopDetector()
        let a = VisionAction.leftClick(x: 0.1, y: 0.1), b = VisionAction.scroll(x: nil, y: nil, dy: -3)
        let verdicts = [a, b, a, b, .key(keys: ["tab"]), a, b, a, b, a, b].map { detector.record($0) }
        precondition(verdicts == [.ok, .ok, .ok, .note, .ok, .ok, .ok, .ok, .note, .warn, .stop])
        var waiting = LoopDetector()
        precondition((1...8).allSatisfy { _ in waiting.record(.wait(seconds: 2)) == .ok })
        var interleaved = LoopDetector()
        let paced = [a, .wait(seconds: 1), a, .wait(seconds: 1), a, .wait(seconds: 2), a, .wait(seconds: 9), a]
            .map { interleaved.record($0) }
        precondition(paced == [.ok, .ok, .ok, .ok, .note, .ok, .warn, .ok, .stop])
        precondition(LoopDetector.nudge(.note) == hint && LoopDetector.nudge(.warn) == warning
                     && LoopDetector.nudge(.ok) == nil && LoopDetector.nudge(.stop) == nil)
        precondition(hint.hasPrefix("Note:") && warning.hasPrefix("Warning:") && warning.contains("wait (up to 60 seconds)"))
        precondition(LoopDetector.same(.tripleClick(x: 0.5, y: 0.5), .tripleClick(x: 0.51, y: 0.5))
                     && !LoopDetector.same(.tripleClick(x: 0.5, y: 0.5), .leftClick(x: 0.5, y: 0.5))
                     && !LoopDetector.same(.leftClick(x: 0.5, y: 0.5, modifiers: ["cmd"]), .leftClick(x: 0.5, y: 0.5))
                     && LoopDetector.same(.leftClick(x: 0.5, y: 0.5, modifiers: ["cmd", "shift"]),
                                          .leftClick(x: 0.5, y: 0.5, modifiers: ["shift", "cmd"]))
                     && LoopDetector.same(.middleClick(x: 0.2, y: 0.2), .middleClick(x: 0.21, y: 0.2))
                     && LoopDetector.same(.move(x: 0.2, y: 0.2), .move(x: 0.2, y: 0.19))
                     && !LoopDetector.same(.scroll(x: nil, y: nil, dy: 0, dx: 5), .scroll(x: nil, y: nil, dy: 0, dx: -5))
                     && !LoopDetector.same(.drag(x: 0, y: 0, toX: 1, toY: 1, path: [CGPoint(x: 0.5, y: 0)]),
                                           .drag(x: 0, y: 0, toX: 1, toY: 1)))
        precondition(!LoopDetector.same(a, .leftClick(x: 0.13, y: 0.1)) && !LoopDetector.same(a, .doubleClick(x: 0.1, y: 0.1)))
        precondition(!LoopDetector.same(.type(text: "Ada", submit: true), .type(text: "Ada", submit: false)))
        precondition(!LoopDetector.same(.openURL("https://a.com/x"), .openURL("https://b.com/x")))
        precondition(LoopDetector.same(.drag(x: 0, y: 0, toX: 1, toY: 1), .drag(x: 0.01, y: 0, toX: 1, toY: 0.99)))
        passed("LoopDetector skips waits, resets after a different step and compares kinds, text and hosts")

        try await controlTests(passed)
        try await inputReviewTests(passed)
        try await waitTests(passed)

        let limitError = VisionFailure.message("Reached the step limit before finishing.")
        let limited = Fixture([.openApp("Notes"), .doubleClick(x: 1, y: 2), .wait(seconds: 1), .answer("Late")],
                              limit: 3)
        try await limited.expectFailure(limitError)
        precondition(limited.actions == Array(limited.plan.prefix(3)) && limited.requests.count == 3)
        passed("three-step limit")
        let zero = Fixture([], limit: 0)
        try await zero.expectFailure(limitError)
        precondition(zero.observations.isEmpty)
        passed("zero-step limit")

        let clicks = (1...17).map { VisionAction.rightClick(x: Double($0), y: 1) }
        let bounded = Fixture(clicks + [click, click, click, .answer("Finished")])
        _ = try await bounded.run()
        precondition(bounded.requests.allSatisfy { $0.history.count <= 16 })
        let entries = bounded.actions.map(\.historyLabel) + [hint]
        precondition(bounded.requests.last?.history == Array(entries.suffix(16)))
        passed("history keeps latest 16 entries including repeat hint")

        let boundary = String(repeating: "é", count: 2000)
        let validation = Fixture([.answer("OK")])
        for invalid in ["", " \t\n", "a\0b", boundary + "x"] {
            do {
                _ = try await validation.run(invalid)
                fatalError("Invalid goal accepted")
            } catch VisionFailure.message {}
        }
        precondition(validation.statuses.isEmpty && validation.observations.isEmpty)
        _ = try await validation.run(boundary)
        precondition(validation.requests.first?.goal == boundary)
        passed("trimmed goal, null bytes and UTF-8 length boundary")

        for stage in [Fixture.Stage.capture, .step, .perform] {
            let cancelled = Fixture([click])
            cancelled.quotas = flights.quotas
            let task = await cancelled.startPaused(at: stage)
            cancelled.loop.cancel()
            precondition(cancelled.cancellations == 1)
            cancelled.resumeNext()
            try await expectCancelled(task)
            precondition(cancelled.observations.count == 1)
            precondition(cancelled.requests.count == (stage == .capture ? 0 : 1))
            precondition(cancelled.actions.count == (stage == .perform ? 1 : 0))
            precondition(cancelled.updates.count == (stage == .perform ? 1 : 0))
            passed("cancel during \(stage)")
        }

        let replacement = Fixture([click, .answer("Fresh")])
        replacement.quotas = flights.quotas
        var replacementEvents: [DiveActivity] = []
        replacement.loop.onActivity = { replacementEvents.append($0) }
        let old = await replacement.startPaused(at: .step)
        let fresh = await replacement.startPaused(at: .step)
        precondition(replacement.cancellations == 1)
        replacement.resumeNext()
        try await expectCancelled(old)
        precondition(replacement.actions.isEmpty && replacement.updates.isEmpty)
        replacement.resumeNext()
        let result = try await fresh.value
        precondition(result == "Fresh" && replacement.updates == [flights.quotas[1]])
        precondition(replacement.requests.allSatisfy { $0.step == 1 && $0.prior == nil && $0.history.isEmpty })
        precondition(replacementEvents == [.looking, .thinking, .looking, .thinking])
        passed("replacement run survives stale completion")

        let failed = Fixture([])
        failed.failure = (.step, .network("late error"))
        let task = await failed.startPaused(at: .step)
        task.cancel()
        failed.resumeNext()
        try await expectCancelled(task)
        passed("task cancellation takes precedence over late error")

        let callback = Fixture([click])
        callback.quotas = flights.quotas
        do {
            _ = try await callback.loop.run(goal: goal, status: { _ in }, onQuota: { _ in callback.loop.cancel() })
            fatalError("Quota callback cancellation ignored")
        } catch is CancellationError {}
        precondition(callback.actions.isEmpty && callback.cancellations == 1)
        passed("quota callback cancellation prevents action")

        let statusCancel = Fixture([click])
        var delivered: [DiveActivity] = []
        statusCancel.loop.onActivity = { delivered.append($0) }
        do {
            _ = try await statusCancel.loop.run(goal: goal, status: { message in
                if message == "Clicking…" { statusCancel.loop.cancel() }
            })
            fatalError("Status callback cancellation ignored")
        } catch is CancellationError {}
        precondition(statusCancel.actions.isEmpty && statusCancel.cancellations == 1)
        precondition(delivered == [.looking, .thinking])
        passed("status callback cancellation prevents activity and action")

        for target in [DiveActivity.looking, .thinking, .clicking] {
            let fixture = Fixture([click])
            fixture.loop.onActivity = { if $0 == target { fixture.loop.cancel() } }
            do {
                _ = try await fixture.run()
                fatalError("Activity callback cancellation ignored")
            } catch is CancellationError {}
            precondition(fixture.statuses.last == target.label && fixture.cancellations == 1)
            precondition(fixture.observations.count == (target == .looking ? 0 : 1))
            precondition(fixture.requests.count == (target == .clicking ? 1 : 0))
            precondition(fixture.actions.isEmpty)
            passed("activity cancellation before work at \(target)")
        }

        let errors: [(Fixture.Stage, VisionFailure)] = [
            (.step, .quotaExceeded("Daily limit")), (.step, .paymentRequired("Credits depleted")),
            (.step, .authRequired("Expired")), (.capture, .screenRecording), (.perform, .accessibility)
        ]
        for (stage, error) in errors {
            let fixture = Fixture([click])
            fixture.failure = (stage, error)
            try await fixture.expectFailure(error)
            precondition(fixture.observations.count == 1)
            precondition(fixture.requests.count == (stage == .capture ? 0 : 1))
            precondition(fixture.actions.count == (stage == .perform ? 1 : 0))
            passed("propagates \(error)")
        }

        // Batches: order, history and loop detector per action, early stops, fallback.
        let field = VisionAction.leftClick(x: 0.4, y: 0.1)
        let query = VisionAction.type(text: "pandas", submit: true)
        let batched = Fixture([field, .answer("Found")])
        batched.thought = "Search box is empty"
        batched.batches = [0: [field, query, .key(keys: ["tab"])]]
        var batchEvents: [DiveActivity] = []
        batched.loop.onActivity = { batchEvents.append($0) }
        let found = try await batched.run()
        precondition(found == "Found")
        precondition(batched.actions == [field, query, .key(keys: ["tab"])] && batched.requests.count == 2)
        precondition(batched.observations.count == 2, "one capture per model call, not per action")
        precondition(batched.requests[1].history == [
            VisionLoop.historyEntry(step: 1, thought: "Search box is empty", action: field),
            query.historyLabel, "Press tab"])
        precondition(batched.requests[1].prior == batched.observations[0].thumbnailJPEG)
        precondition(batchEvents == [.looking, .thinking, .clicking, .typing, .pressingKey, .looking, .thinking])
        await Task.yield() // the warm-up task is never awaited; it runs when the main actor is free
        precondition(batched.warmUps == 1)
        passed("batch runs every action in order with one capture, history entry each and warm-up once")

        let doneMid = Fixture([field])
        doneMid.batches = [0: [field, .done(success: true, text: "Searched"), query]]
        let searched = try await doneMid.run()
        precondition(searched == "Searched" && doneMid.actions == [field])
        passed("done inside a batch finishes the task and skips the rest")

        let failing = Fixture([field])
        failing.batches = [0: [field, query, .key(keys: ["return"])]]
        failing.failAction = (query, .accessibility)
        try await failing.expectFailure(.accessibility)
        precondition(failing.actions == [field, query])
        passed("a failed action stops the batch")

        let cancelling = Fixture([field])
        cancelling.batches = [0: [field, query]]
        cancelling.onPerform = { if $0 == field { cancelling.loop.cancel() } }
        do {
            _ = try await cancelling.run()
            fatalError("Cancelled batch continued")
        } catch is CancellationError {}
        precondition(cancelling.actions == [field])
        passed("cancel during a batch stops before the next action")

        // The loop detector counts every batched action: three identical clicks in one batch leave a note,
        // a fourth in the next batch is warned and a fifth stops before it runs.
        let repeating = Fixture([field, field, .answer("never")])
        repeating.batches = [0: [field, field, field], 1: [field, field]]
        try await repeating.expectFailure(.message(LoopDetector.stopMessage))
        precondition(repeating.actions == [field, field, field, field] && repeating.requests.count == 2)
        precondition(repeating.requests[1].history.last == LoopDetector.note)
        passed("loop detector sees every batched action")

        for invalid: [VisionAction]? in [nil, [], [field, field, field, field]] {
            let single = Fixture([field, .answer("ok")])
            single.batches = invalid.map { [0: $0] } ?? [:]
            let answer = try await single.run()
            precondition(answer == "ok" && single.actions == [field])
            passed("batch of \(invalid?.count ?? -1) falls back to the single action")
        }

        try await toolTests(passed)
        try await ProgramRunnerTests.run(passed)

        print("VisionLoop: \(count) passed, 0 failed, 0 skipped, 0 filtered")
    }
}
