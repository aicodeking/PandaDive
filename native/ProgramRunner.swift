import CoreGraphics
import Foundation

// Reflex in the run loop (team note spec-reflex-1225): checked programs and local recipes.
// VisionLoop keeps every guard and runs each action; this file decides which step runs next and whether it worked.

/// The two Reflex switches. Both stay off until the benchmark gate passes.
struct ReflexSettings: Equatable, Sendable {
    static let programsDefault = false
    static let learningDefault = false
    static let programsKey = "app.pandadive.reflex.programs"
    static let learningKey = "app.pandadive.reflex.learning"
    static let off = ReflexSettings()

    var programs = ReflexSettings.programsDefault
    var learning = ReflexSettings.learningDefault
    /// Only an attended Bambooed run may use either switch: never Local, harness, scheduled or paired-client runs.
    var attendedBambooed = false

    static func load(from defaults: UserDefaults) -> ReflexSettings {
        ReflexSettings(programs: defaults.object(forKey: programsKey) as? Bool ?? programsDefault,
                       learning: defaults.object(forKey: learningKey) as? Bool ?? learningDefault)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(programs, forKey: Self.programsKey)
        defaults.set(learning, forKey: Self.learningKey)
    }

    /// These switches for one run of the given kind.
    func run(mode: VisionProviderMode, scheduled: Bool) -> ReflexSettings {
        var settings = self
        settings.attendedBambooed = mode == .bambooed && !scheduled
        return settings
    }
}

/// How one action went through VisionLoop's guards.
enum VisionActFlow: Equatable {
    case ran
    /// Paused or stopped before or during the action.
    case ended
    /// The driver asked the user to take over; VisionLoop has set its prompt.
    case handedOff
    case finished(String)
}

enum ProgramTurnOutcome {
    /// A whole reply for today's path: answer, done, tools, ask_user or hand_off.
    case reply(VisionStepResult)
    /// Steps ran (maybe none); look at the screen again.
    case ran(last: VisionAction?)
    case handedOff
    case finished(String)
}

/// Step log fields for one program or replay. Labels only.
struct ProgramTrace: Equatable, Sendable {
    var length: Int?
    var ran = 0
    var ended: String?
    var recipe: String?
    var firstStepMs: Int?
    /// When the model last sent something, on the run's clock.
    var received: Double?
}

/// What the runner may use from VisionLoop's current run.
@MainActor struct ProgramHooks {
    let check: @MainActor () throws -> Void
    let running: @MainActor () -> Bool
    let notes: @MainActor () -> [String]
    /// One action through every guard of the run loop. The string is the thought for its history line.
    let act: @MainActor (VisionAction, String) async throws -> VisionActFlow
    /// The existing question prompt; returns the chosen option.
    let ask: @MainActor (String, [String]) async throws -> String?
    let note: @MainActor (String) -> Void
    let answered: @MainActor (String, VisionQuota?) -> Void
    let trace: @MainActor (ProgramTrace) -> Void
    let markLoose: @MainActor (StepCheck.Evidence) -> Void
    let now: @MainActor () -> Double
    let sleep: @MainActor (Double) async throws -> Void
}

@MainActor final class ProgramRunner {
    static let checks = RecipeChecks(resolve: { target, map in map.find(target).usable },
                                     irreversible: { action, control in ReflexRules.irreversible(action, control: control, map: nil) })
    static let focusTimeout = 1.0
    static let scrollLimit = 3
    /// A wait ends once the controls have stayed the same this long, counted after `minimumWait`.
    static let quietPeriod = 0.8, minimumWait = 0.5
    static let allow = "Allow", refuse = "Stop"
    static let replayDone = "Done. PandaDive repeated a task that worked before."

    let reader: any ControlReading
    private let client: (any ProgramClient)?
    let store: RecipeStore?
    private var recorder: RecipeRecorder?
    /// This turn's controls, read with the capture.
    private(set) var map: ControlMap?
    private var firstTurn = true
    /// Replies in a row that broke off after some of their steps ran.
    private var broken = 0
    /// A failed recipe step that GLM's next checked step may repair.
    private var repair: (call: RecipeCall, step: Int, failed: ProgramStep)?
    /// A full replay whose end GLM is judging.
    private var judging: String?
    private var trace = ProgramTrace()

    init?(goal: String, settings: ReflexSettings, client: any VisionClient, reader: (any ControlReading)?,
          recipeDirectory: URL?) {
        guard settings.attendedBambooed, let reader else { return nil }
        let programs = settings.programs ? client as? any ProgramClient : nil
        let store = settings.learning
            ? recipeDirectory.map { RecipeStore(directory: $0, checks: Self.checks) } ?? RecipeStore(checks: Self.checks) : nil
        guard programs != nil || store != nil else { return nil }
        self.reader = reader
        self.client = programs
        self.store = store
        recorder = store.map { _ in RecipeRecorder(goal: goal, mode: .bambooed, checks: Self.checks) }
    }

    var recording: Bool { recorder?.rejection == nil && recorder != nil }

    // MARK: Reading

    /// Captures, and reads the controls alongside when the display is already known. Always from the capture's display.
    func capture(display: CGRect?, displayed: (CGRect) -> Void,
                 _ capture: () async throws -> VisionObservation) async throws -> VisionObservation {
        let early = display == nil ? nil : Task { [reader] in await reader.controls() }
        let screen: VisionObservation
        do { screen = try await capture() } catch {
            early?.cancel()
            throw error
        }
        let shown = Self.display(of: screen)
        displayed(shown)
        if let early, display == shown {
            map = await early.value
        } else {
            early?.cancel()
            map = await reader.controls()
        }
        return screen
    }

    static func display(of screen: VisionObservation) -> CGRect {
        CGRect(x: screen.displayOriginX, y: screen.displayOriginY, width: Double(screen.screenWidth),
               height: Double(screen.screenHeight))
    }

    /// Before a later action of a plain batch, so the recorded step knows what it hit.
    func refreshForRecording() async {
        if recording { map = await reader.controls() }
    }

    // MARK: Recording

    func reject(_ reason: RecipeRejection) {
        recorder = recorder?.rejecting(reason)
    }

    /// A step from today's path: a plain reply or batch.
    func recordPlain(_ action: VisionAction) {
        guard recording else { return }
        switch action {
        case .tool, .appTool: return reject(.toolUse)
        case .wait, .answer, .done: return
        default: break
        }
        guard let map else { return reject(.noControl) }
        let control = ReflexRules.control(for: action, in: map)
        record(ExecutedStep(action: action, control: control, map: map, expect: nil, met: nil,
                            protected: ReflexRules.protected(action, control), untargeted: true))
    }

    private func record(_ step: ExecutedStep?) {
        guard recording else { return }
        if let step { recorder = recorder?.recording(step) } else { reject(.noControl) }
    }

    /// The run ended with `action`; only done(success) teaches anything.
    func finished(by action: VisionAction) {
        guard let store, case .done(success: true, _) = action else { return }
        if let judging {
            try? store.succeeded(judging, now: Date())
            self.judging = nil
        }
        guard let recorder, recorder.rejection == nil,
              case .success(let recipe) = recorder.compile(ending: action, id: UUID().uuidString, now: Date())
        else { return }
        do { try store.learn(recipe) } catch { NSLog("PandaDive recipe not saved: %@", "\(error)") }
    }

    // MARK: Turns

    /// Nil when today's path should ask the model: programs are off and there is nothing to replay.
    func turn(goal: String, screen: VisionObservation, priorJPEG: Data?, history: [String], stepNumber: Int,
              toolOutput: VisionToolOutput?, userNotes: [String], hooks: ProgramHooks) async throws -> ProgramTurnOutcome? {
        if !userNotes.isEmpty { reject(.userNote) }
        trace = ProgramTrace()
        let first = firstTurn
        firstTurn = false
        if first, let store, let call = store.exact(goal: goal) { return try await replay(call, hooks) }
        guard let client else { return nil }
        let offers = store?.offers(app: map?.bundleID, page: map?.page) ?? []
        let request = ProgramRequest(goal: goal, latest: screen, controls: map, priorJPEG: priorJPEG, history: history,
                                     stepNumber: stepNumber, toolOutput: toolOutput, userNotes: userNotes, recipes: offers)
        return try await program(client, request, hooks)
    }

    private enum Event: Sendable {
        case step(Int, ProgramStep)
        case reply(Result<ProgramReply, Error>)
    }

    private func program(_ client: any ProgramClient, _ request: ProgramRequest,
                         _ hooks: ProgramHooks) async throws -> ProgramTurnOutcome {
        let (events, feed) = AsyncStream<Event>.makeStream()
        let started = hooks.now()
        // Steps run as they arrive; the reply keeps streaming meanwhile.
        let call = Task {
            @MainActor func received() {
                if !Task.isCancelled { trace.received = hooks.now() }
            }
            do {
                let reply = try await client.program(request) {
                    received()
                    feed.yield(.step($0, $1))
                }
                received()
                feed.yield(.reply(.success(reply)))
            } catch {
                received()
                feed.yield(.reply(.failure(error)))
            }
            feed.finish()
        }
        // Stopping early discards the rest of the program.
        defer { call.cancel() }
        let notes = hooks.notes()
        var last: VisionAction?
        var checked = false // the reply uses controls or checks, so it is not an old server's plain batch
        var unchecked = false // an unchecked step ran: nothing after it runs, but the reply's end still counts
        for await event in events {
            switch event {
            case .step(let index, let step):
                if unchecked {
                    end("unchecked", nil, hooks)
                    return .ran(last: last)
                }
                if index == 0 { trace.firstStepMs = VisionLoop.ms(hooks.now() - started) }
                last = step.action
                checked = checked || step.controlID != nil || step.target != nil || step.expect != nil
                switch try await run(step, index: index, sent: request.controls, notes: notes, program: nil,
                                     approved: false, hooks) {
                case .ran(nil):
                    // An unchecked step is today's single action: settle and ask again. Old plain batches run on.
                    if checked && step.expect == nil { unchecked = true }
                case .ran(let stop?), .stopped(let stop):
                    end(stop.reason, stop.line, hooks)
                    if let seen = stop.seen { hooks.note(seen) }
                    return .ran(last: last)
                case .handedOff:
                    end("handoff", nil, hooks)
                    return .handedOff
                case .refused:
                    return .ran(last: last) // only replays ask
                }
            case .reply(.success(let reply)):
                broken = 0
                switch reply.body {
                case .directive(let directive):
                    return .reply(VisionStepResult(model: reply.model, thought: reply.thought, directive: directive,
                                                   quota: reply.quota))
                case .recipe(let recipe):
                    hooks.answered(reply.thought, reply.quota)
                    return try await replay(recipe, hooks)
                case .steps(let steps):
                    hooks.answered(reply.thought, reply.quota)
                    trace.length = steps.count
                }
            case .reply(.failure(let error)):
                try hooks.check()
                guard trace.ran > 0 else { throw error }
                broken += 1
                guard broken < 2 else { throw error }
                end("reply_error", "The reply broke off after \(trace.ran) step\(trace.ran == 1 ? "" : "s"). "
                    + "Those steps already ran: don’t repeat them. Look at the screen again.", hooks)
                return .ran(last: last)
            }
        }
        try hooks.check()
        end(unchecked ? "unchecked" : "complete", nil, hooks)
        return .ran(last: last)
    }

    private func end(_ reason: String, _ line: String?, _ hooks: ProgramHooks) {
        trace.ended = reason
        hooks.trace(trace)
        if let line { hooks.note(line) }
    }

    // MARK: Replay

    private func replay(_ call: RecipeCall, _ hooks: ProgramHooks) async throws -> ProgramTurnOutcome {
        guard let store else { return .ran(last: nil) }
        recorder = nil // a replayed run teaches nothing new
        trace.recipe = call.id
        let program: RecipeProgram
        do { program = try store.program(for: call) } catch {
            end("recipe_unusable", "Continue without the saved task \(call.id): it can’t be used.", hooks)
            return .ran(last: nil)
        }
        guard program.context.matches(app: map?.bundleID, page: map?.page) else {
            end("context", Self.contextStop.line, hooks)
            return .ran(last: nil)
        }
        trace.length = program.steps.count
        let notes = hooks.notes()
        var last: VisionAction?
        for (index, step) in program.steps.enumerated() {
            last = step.action
            let flow = try await run(step, index: index, sent: map, notes: notes, program: program,
                                     approved: false, approve: program.needsApproval.contains(index), hooks)
            switch flow {
            case .ran(nil):
                continue
            case .ran(let stop?), .stopped(let stop):
                guard stop.failure else {
                    end(stop.reason, stop.line, hooks)
                    return .ran(last: last)
                }
                try? store.failed(call.id, step: index, now: Date())
                repair = (call, index, step)
                if trace.ran > 0 {
                    hooks.note("The saved task’s steps above already ran: don’t repeat them. Continue from the current screen.")
                }
                end(stop.reason, "Repeated a saved task: \(trace.ran) of \(program.steps.count) steps ran. "
                    + (stop.line ?? ""), hooks)
                if let seen = stop.seen { hooks.note(seen) }
                return .ran(last: last)
            case .handedOff:
                end("handoff", nil, hooks)
                return .handedOff
            case .refused(let what):
                end("refused", nil, hooks)
                throw VisionFailure.message("Stopped before PandaDive would \(what): you didn’t allow it.")
            }
        }
        // Every check passed, and the last one says the task got where it should. "The screen changed" is also
        // true of an error dialog, so GLM judges that one.
        if let expect = program.steps.last?.expect, expect != .changed {
            try? store.succeeded(call.id, now: Date())
            end("recipe_done", nil, hooks)
            return .finished(Self.replayDone)
        }
        judging = call.id
        end("recipe_check", "Repeated a saved task in \(program.steps.count) steps. "
            + "Check the screen and reply done if the goal is complete.", hooks)
        return .ran(last: last)
    }

    // MARK: One step

    private struct Stop {
        let reason: String
        let line: String?
        /// What the screen shows instead. A line of its own, because the server cuts each one at 160 characters.
        var seen: String?
        /// The step itself went wrong, rather than the user stepping in.
        var failure = true
    }

    private static let contextStop = Stop(reason: "context", line: "Saved task stopped: the app, site or focus changed. Plan from the current screen.", failure: false)

    private enum StepFlow {
        /// The step ran; a stop ends the program after it.
        case ran(Stop?)
        /// The step did not run.
        case stopped(Stop)
        case handedOff
        case refused(String)
    }

    private func run(_ step: ProgramStep, index: Int, sent: ControlMap?, notes: [String], program: RecipeProgram?,
                     approved: Bool, approve: Bool = false, _ hooks: ProgramHooks) async throws -> StepFlow {
        try hooks.check()
        if let stop = interruption(notes, hooks) { return .stopped(stop) }
        hooks.trace(trace)
        let replay = program != nil
        if replay, approve, !approved {
            let what = ReflexRules.describe(step.action, target: step.target ?? program?.focus[index])
            guard try await hooks.ask("Allow PandaDive to \(what)? It may not be undoable.", [Self.refuse, Self.allow])
                    == Self.allow else { return .refused(what) }
            return try await run(step, index: index, sent: sent, notes: notes, program: program, approved: true, hooks)
        }

        // Re-read after any approval, including before untargeted shortcuts.
        func matches(_ map: ControlMap?) -> Bool {
            guard let program else { return true }
            guard let map, program.context.matches(app: map.bundleID, page: map.page) else { return false }
            guard let wanted = program.focus[index] else { return true }
            guard let found = map.find(wanted).usable, found.focused, !found.secure else { return false }
            return map.controls.filter(\.focused) == [found]
        }

        /// Runs one action. A replayed one is checked again by the driver, after its own waits and before every event.
        /// Nil: the app, site or `field`'s focus changed, and nothing more was sent.
        func act(_ action: VisionAction, typingIn field: ControlTarget? = nil) async throws -> VisionActFlow? {
            guard replay else { return try await hooks.act(action, "") }
            let guarded = ReplayGuard(needsFocus: (field ?? program?.focus[index]) != nil) { [reader] in
                let map = await reader.controls()
                guard matches(map) else { return false }
                guard let field else { return true }
                guard let found = map?.find(field).usable else { return false }
                return found.focused && !found.secure
            }
            do {
                return try await ReplayGuard.$current.withValue(guarded) { try await hooks.act(action, "") }
            } catch is ReplayGuard.Changed {
                try hooks.check()
                return nil
            }
        }

        // Find the control again on the current screen.
        var before = index == 0 ? sent : nil
        var control: ScreenControl?
        var target = step.target
        if let id = step.controlID {
            guard index == 0, let sent, let chosen = sent.controls.first(where: { $0.id == id }) else {
                return .stopped(Stop(reason: "missing", line: "Program stopped: control \(id) is not on the screen PandaDive sent."))
            }
            let wanted = ReflexRules.target(for: chosen, in: sent)
            let (read, stop) = try await freshMap(notes, hooks)
            if let stop { return .stopped(stop) }
            guard let fresh = read else { return .stopped(Self.unreadable("to find " + ReflexRules.name(chosen))) }
            guard case .found(let again) = fresh.find(wanted), again.samePlace(as: chosen) else {
                return .stopped(Stop(reason: "moved", line: "Program stopped: \(ReflexRules.name(chosen)) moved or "
                                     + "changed before PandaDive could use it."))
            }
            (control, before, target) = (again, fresh, wanted)
        } else if let wanted = step.target {
            // It may still be loading.
            let (read, stop) = try await freshMap(notes, hooks) { $0.find(wanted) != .notFound }
            if let stop { return .stopped(stop) }
            guard matches(read) else { return .stopped(Self.contextStop) }
            guard let fresh = read else { return .stopped(Self.unreadable("to find " + ReflexRules.name(wanted))) }
            switch fresh.find(wanted) {
            case .found(let found): control = found
            case .disabled:
                return .stopped(Stop(reason: "disabled", line: "Program stopped: \(ReflexRules.name(wanted)) is greyed out."))
            case .ambiguous(let count):
                return .stopped(Stop(reason: "ambiguous", line: "Program stopped: \(count) controls match "
                                     + "\(ReflexRules.name(wanted, limit: 40)); give an index."))
            case .notFound:
                return .stopped(Stop(reason: "missing", line: "Program stopped: there is no \(ReflexRules.name(wanted)) on screen."))
            }
            before = fresh
        } else if replay {
            before = await reader.controls()
            try hooks.check()
            if let stop = interruption(notes, hooks) { return .stopped(stop) }
            guard matches(before) else { return .stopped(Self.contextStop) }
        } else if case .scroll = step.action, case .appears = step.expect {
            // A model reply may take seconds. Compare movement to the list immediately before the wheel.
            let (read, stop) = try await freshMap(notes, hooks)
            if let stop { return .stopped(stop) }
            guard let read else { return .stopped(Self.unreadable("before scrolling")) }
            before = read
        } else if index > 0, ReflexRules.submits(step.action) || ReflexRules.pointed(step.action)
                    || ReflexRules.pressesFocus(step.action) {
            let (read, stop) = try await freshMap(notes, hooks)
            if let stop { return .stopped(stop) }
            guard let read else {
                return .stopped(Self.unreadable("before “\(ReflexRules.describe(step.action, target: nil))”"))
            }
            before = read
        } else if index > 0, step.expect != nil {
            // Only the check after the step needs this one.
            before = await reader.controls()
            try hooks.check()
        }

        // Act on the control's centre, never on placeholder coordinates.
        var action = step.action
        if let control {
            guard let placed = ReflexRules.place(step.action, at: control) else {
                return .stopped(Stop(reason: "unsupported", line: "Program stopped: “\(StepTrace.label(step.action))” "
                                     + "can’t be aimed at a control."))
            }
            action = placed
        }
        let field = control ?? before.flatMap { ReflexRules.control(for: action, in: $0) }

        // Steps that can't be undone run only first in a reply, which GLM chose from this very screen.
        let irreversible = ReflexRules.irreversible(action, control: field, map: before)
        if irreversible {
            if replay, !approved {
                return try await run(step, index: index, sent: sent, notes: notes, program: program, approved: false,
                                     approve: true, hooks)
            }
            if !replay, index > 0 {
                return .stopped(Stop(reason: "irreversible", line: "Program stopped before "
                                     + "“\(ReflexRules.describe(action, target: target, limit: 40))”: "
                                     + "it may not be undoable. Send it first in a new reply."))
            }
        }

        if case .type = action, let control, control.role != "field" {
            return .stopped(Stop(reason: "unsupported", line: "Program stopped: PandaDive can only type into a text field."))
        }
        // A click into the field that already has the focus would only drop its selection.
        if case .type = action, let control, let before, !control.focused {
            let wanted = target ?? ReflexRules.target(for: control, in: before)
            switch try await act(.leftClick(x: Double(control.center.x), y: Double(control.center.y))) {
            case nil: return .stopped(Self.contextStop)
            case .ran: break
            case .handedOff: return .handedOff
            case .ended, .finished: return .stopped(Stop(reason: "paused", line: nil, failure: false))
            }
            let focus = try await StepExpectation.focused(wanted).waitUntilMet(
                before: nil, timeout: Self.focusTimeout, read: { await self.reader.controls() }, now: hooks.now,
                sleep: { try await hooks.sleep($0); try hooks.check() })
            if replay, !matches(focus.map) { return .ran(Self.contextStop) }
            guard focus.verdict == .met else {
                trace.ran += 1
                return .ran(Stop(reason: "focus", line: "Program stopped: PandaDive clicked \(ReflexRules.name(wanted)) "
                                 + "but it didn’t take the typing focus."))
            }
            guard hooks.running(), hooks.notes() == notes else {
                trace.ran += 1
                return .ran(Stop(reason: "paused", line: nil, failure: false))
            }
        }
        // Keep the original wheel point even as rows move out from underneath it. Every wheel event goes
        // through the normal action guards. The next program step must resolve its own target from scratch.
        let seeking: Bool
        if case .scroll = action, case .appears(let wanted) = step.expect {
            // The result can already be visible by the time the model replies. Never scroll past it.
            if let before, before.find(wanted).control != nil {
                trace.ran += 1
                hooks.note("Skipped scroll: the requested control was already visible.")
                reject(.noControl)
                repair = nil
                return .ran(nil)
            }
            seeking = true
        } else { seeking = false }
        let allowLoose = !replay && !irreversible && (seeking || field.map(IrreversibleControl.saves) != true)
        var typingIn: ControlTarget?
        if case .type = action, let control, let before { typingIn = target ?? ReflexRules.target(for: control, in: before) }
        var origin = before
        var deadline: Double?
        var attempts = 0
        var met: Bool?
        var stop: Stop?
        repeat {
            try hooks.check()
            if let stop = interruption(notes, hooks) { return .stopped(stop) }
            if replay, attempts > 0, !matches(origin) { return .ran(Self.contextStop) }
            switch try await act(action, typingIn: typingIn) {
            case nil: return .ran(Self.contextStop)
            case .ran: break
            case .handedOff: return .handedOff
            case .ended, .finished: return .stopped(Stop(reason: "paused", line: nil, failure: false))
            }
            if attempts == 0 { trace.ran += 1 }
            attempts += 1
            guard let expect = step.expect else { break }
            let end = deadline ?? (hooks.now() + ProgramStep.expectTimeout)
            deadline = end
            let check = try await wait(for: expect, before: origin, actedOn: control, allowLoose: allowLoose,
                                       timeout: max(0, end - hooks.now()), hooks)
            if let evidence = check.loose {
                hooks.markLoose(evidence)
                reject(.unmetExpectation)
                repair = nil
            }
            let verdict = check.verdict
            met = verdict == .met
            if verdict == .met { break }
            if seeking, attempts < Self.scrollLimit, verdict == .notMet, hooks.now() < end,
               let latest = check.map, latest.scrolled(from: origin) {
                origin = latest
                continue
            }
            stop = Stop(reason: "expectation", line: "Program stopped after “\(StepTrace.label(action))”: expected "
                        + ReflexRules.describe(expect) + (verdict == .notMet ? ", but it didn’t happen."
                                                           : ", but PandaDive couldn’t confirm it."),
                        seen: check.map.flatMap { ReflexRules.seen(expect, in: $0) })
            if case .scroll = action, let latest = check.map,
               StepExpectation.changed.evaluate(before: origin, after: latest) == .notMet {
                hooks.note("The controls did not move. Check the end of the list or aim the scroll at a control inside it.")
            }
            break
        } while seeking
        let executed = before.map {
            ExecutedStep(action: action, control: field, map: $0, expect: step.expect, met: met,
                         protected: ReflexRules.protected(action, field), untargeted: control == nil)
        }
        if !replay {
            record(executed)
            if let pending = repair, step.expect != nil {
                repair = nil
                if let executed, ReflexRules.sameJob(pending.failed, executed) {
                    do { try store?.repair(pending.call, step: pending.step, with: executed, now: Date()) } catch {
                        NSLog("PandaDive recipe not repaired: %@", "\(error)")
                    }
                }
            }
        }
        return .ran(stop)
    }

    /// The user paused or added a note: the rest of the program is dropped.
    private func interruption(_ notes: [String], _ hooks: ProgramHooks) -> Stop? {
        guard hooks.running() else { return Stop(reason: "paused", line: nil, failure: false) }
        guard hooks.notes() == notes else {
            return Stop(reason: "note", line: "The user added a note, so the rest of the plan was dropped.", failure: false)
        }
        return nil
    }

    private static func unreadable(_ purpose: String) -> Stop {
        Stop(reason: "unreadable", line: "Program stopped: PandaDive couldn’t read the screen’s controls \(purpose).")
    }

    /// Reads the controls until `ready`, for as long as the screen isn't quiet. A failed read is usually a passing
    /// timeout or a page redrawing, so it is tried again too. No map means the last read failed: don't act.
    private func freshMap(_ notes: [String], _ hooks: ProgramHooks,
                          until ready: (ControlMap) -> Bool = { _ in true }) async throws -> (map: ControlMap?, stop: Stop?) {
        let end = hooks.now() + ProgramStep.expectTimeout
        var quiet = QuietWatch(start: hooks.now())
        while true {
            let map = await reader.controls()
            try hooks.check()
            if let stop = interruption(notes, hooks) { return (nil, stop) }
            let left = end - hooks.now()
            if map.map(ready) == true || left <= 0 || quiet.isOver(map, at: hooks.now()) { return (map, nil) }
            try await hooks.sleep(min(StepExpectation.pollInterval, left))
            try hooks.check()
        }
    }

    /// Over once the controls have stayed the same for the quiet period and nothing says it is loading.
    @MainActor private struct QuietWatch {
        private var map: ControlMap?
        private var since: Double

        init(start: Double) { since = start + ProgramRunner.minimumWait }

        mutating func isOver(_ latest: ControlMap?, at now: Double) -> Bool {
            if latest != map || latest?.loading == true {
                map = latest
                since = max(since, now)
            }
            return now - since >= ProgramRunner.quietPeriod
        }
    }

    private struct Decided: Error {}

    /// waitUntilMet, but it ends early once more waiting won't change the answer: the check can never be known,
    /// or the screen has gone quiet and nothing on it says it is loading.
    private func wait(for expect: StepExpectation, before: ControlMap?, actedOn: ScreenControl?, allowLoose: Bool,
                      timeout: Double, _ hooks: ProgramHooks) async throws -> StepCheck {
        var last: ControlMap?
        var blind = 0
        var quiet = QuietWatch(start: hooks.now())
        do {
            return try await expect.waitUntilMet(before: before, timeout: timeout, actedOn: actedOn, allowLoose: allowLoose, read: {
                last = await self.reader.controls()
                return last
            }, now: hooks.now, sleep: { seconds in
                if ReflexRules.neverKnown(expect, before: before) { throw Decided() }
                blind = ReflexRules.blind(expect, after: last) ? blind + 1 : 0
                if blind >= 2 { throw Decided() }
                if quiet.isOver(last, at: hooks.now()) { throw Decided() }
                try await hooks.sleep(seconds)
                try hooks.check()
            })
        } catch is Decided {
            return expect.checked(before: before, after: last, actedOn: actedOn, allowLoose: allowLoose)
        }
    }
}

extension ControlMap {
    /// A change of focus, selection, ID or value alone is not evidence of scroll progress.
    fileprivate func scrolled(from prior: ControlMap?) -> Bool {
        guard let prior, sameContext(as: prior), !truncated, !prior.truncated, !loading, !prior.loading,
              !controls.isEmpty, !prior.controls.isEmpty else { return false }
        return !controls.elementsEqual(prior.controls) {
            $0.role == $1.role && $0.label == $1.label && $0.x == $1.x && $0.y == $1.y
        }
    }
}

/// Plain rules about steps and controls. Screen text is data, never instructions.
enum ReflexRules {
    /// `limit` 40 keeps an instruction after the name within the server's 160 characters of a history line.
    static func name(_ target: ControlTarget, limit: Int = 60) -> String {
        "\(ControlText.clean(target.role, limit: 12)) “\(ControlText.clean(target.label, limit: limit))”" + (target.index.map { " #\($0 + 1)" } ?? "")
    }

    static func name(_ control: ScreenControl) -> String {
        "\(control.role) “\(ControlText.clean(control.label, limit: 60))”"
    }

    /// The target that finds this control in `map`, with an index only when it has twins.
    static func target(for control: ScreenControl, in map: ControlMap) -> ControlTarget {
        let key = ControlText.key(control.label)
        let twins = map.controls.filter { $0.role == control.role && ControlText.key($0.label) == key }
        return ControlTarget(role: control.role, label: control.label,
                             index: twins.count > 1 ? twins.firstIndex { $0.id == control.id } : nil)
    }

    /// The action aimed at the control's centre. Nil for actions that can't be aimed.
    static func place(_ action: VisionAction, at control: ScreenControl) -> VisionAction? {
        let x = Double(control.center.x), y = Double(control.center.y)
        return switch action {
        case .leftClick(_, _, let held): .leftClick(x: x, y: y, modifiers: held)
        case .doubleClick(_, _, let held): .doubleClick(x: x, y: y, modifiers: held)
        case .rightClick(_, _, let held): .rightClick(x: x, y: y, modifiers: held)
        case .tripleClick(_, _, let held): .tripleClick(x: x, y: y, modifiers: held)
        case .middleClick: .middleClick(x: x, y: y)
        case .move: .move(x: x, y: y)
        case .scroll(_, _, let dy, let dx): .scroll(x: x, y: y, dy: dy, dx: dx)
        case .type: action
        default: nil
        }
    }

    /// The control an action hits: under the pointer, or the focused one for typing and keys.
    static func control(for action: VisionAction, in map: ControlMap) -> ScreenControl? {
        switch action {
        case let .leftClick(x, y, _), let .doubleClick(x, y, _), let .rightClick(x, y, _), let .tripleClick(x, y, _),
             let .middleClick(x, y), let .move(x, y), let .scroll(x?, y?, _, _):
            return map.controls.filter { x >= $0.x && x <= $0.x + $0.width && y >= $0.y && y <= $0.y + $0.height }
                .min { $0.width * $0.height < $1.width * $1.height }
        case .type, .key:
            return map.controls.first(where: \.focused)
        default:
            return nil
        }
    }

    /// Raw coordinates that no control replaces.
    static func pointed(_ action: VisionAction) -> Bool {
        switch action {
        case .leftClick, .doubleClick, .rightClick, .tripleClick, .middleClick, .move, .drag: true
        case .scroll(let x, let y, _, _): x != nil || y != nil
        default: false
        }
    }

    static func submits(_ action: VisionAction) -> Bool {
        switch action {
        case .type(_, let submit): submit
        case .key(let keys): VisionKeyValidator.normalizeCombo(keys).map(isReturn) ?? false
        default: false
        }
    }

    /// Return itself, or Ctrl+M and Ctrl+J, which a terminal reads as Return.
    private static func isReturn(_ combo: (modifiers: [String], key: String)) -> Bool {
        combo.key == "return" || (combo.modifiers.contains("ctrl") && ["m", "j"].contains(combo.key))
    }

    /// Keys whose effect depends on what has focus.
    static func pressesFocus(_ action: VisionAction) -> Bool {
        if case .type(let text, _) = action { return text.contains(where: \.isWhitespace) }
        guard case .key(let keys) = action, let key = VisionKeyValidator.normalizeCombo(keys)?.key else { return false }
        return ["space", "backspace", "forwarddelete"].contains(key)
    }

    /// Copy, paste, undo, find, zoom, moving around and the like. "=" is the plus key.
    private static let harmlessCommands: Set<String> = [
        "c", "x", "v", "a", "z", "f", "g", "l", "t", "n", "r", "o", ",", "=", "-", "0", "[", "]", "left", "right", "up", "down",
    ]

    /// Any other Command shortcut may send, save or close something.
    private static func harmlessCommand(_ combo: (modifiers: [String], key: String)) -> Bool {
        switch Set(combo.modifiers) {
        case ["cmd"]: harmlessCommands.contains(combo.key)
        case ["cmd", "shift"]: ["z", "="].contains(combo.key)
        default: false
        }
    }

    /// Send, delete, pay and the like. Errs towards true. `control` is the one clicked or typed into.
    static func irreversible(_ action: VisionAction, control: ScreenControl?, map: ControlMap?) -> Bool {
        switch action {
        case .leftClick, .doubleClick, .tripleClick, .middleClick:
            return control.map(IrreversibleControl.matches) ?? true
        case .key(let keys):
            guard let combo = VisionKeyValidator.normalizeCombo(keys) else { return true }
            if combo.modifiers.contains("cmd") { return !harmlessCommand(combo) }
            if isReturn(combo) { return submitIrreversible(field: control, map: map) }
            // Outside a text field, Space presses the focused control like a click, and Delete removes the selection.
            let inText = control?.role == "field"
            if combo.key == "space" { return !inText && (control.map(IrreversibleControl.matches) ?? true) }
            return ["backspace", "forwarddelete"].contains(combo.key) && !inText
        case .type(let text, let submit):
            if submit, submitIrreversible(field: control, map: map) { return true }
            // Typed spaces and line breaks press a focused control too, and a typed Tab moves on to an unknown one.
            if control?.role == "field" {
                return text.drop { $0 != "\t" }.dropFirst().contains(where: \.isWhitespace)
            }
            return text.contains(where: \.isWhitespace) && (control.map(IrreversibleControl.matches) ?? true)
        default:
            return false
        }
    }

    /// Return in anything but a clear search or address field might send or submit something.
    static func submitIrreversible(field: ScreenControl?, map: ControlMap?) -> Bool {
        guard let field, searchOrAddress(field) else { return true }
        // A recipe knows only the field; the run checks the app and page again before the step.
        guard let map else { return false }
        return IrreversibleControl.matchesSubmit(bundleID: map.bundleID, page: map.page, field: field)
    }

    private static let searchWords: Set<String> = [
        "search", "find", "query", "address", "url", "website", "suche", "suchen", "buscar", "busqueda", "rechercher",
        "recherche", "cerca", "cercar", "zoeken", "pesquisar", "pesquisa",
    ]
    private static let searchSymbols = ["検索", "搜索", "搜尋", "查找"]

    static func searchOrAddress(_ field: ScreenControl) -> Bool {
        guard field.role == "field", !field.secure else { return false }
        let folded = field.label.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let words = Set(folded.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        return !words.isDisjoint(with: searchWords) || searchSymbols.contains(where: folded.contains)
    }

    /// The card and payment guard's own checks, for the recipe recorder.
    @MainActor static func protected(_ action: VisionAction, _ control: ScreenControl?) -> Bool {
        control?.secure == true || InputReview.protects(action, label: control?.label)
    }

    /// GLM's step did the job a failed recipe step should have done: same kind of action, same check, met.
    static func sameJob(_ failed: ProgramStep, _ step: ExecutedStep) -> Bool {
        guard let expect = failed.expect, step.expect == expect, step.met == true else { return false }
        switch (failed.action, step.action) {
        case (.leftClick, .leftClick), (.doubleClick, .doubleClick), (.rightClick, .rightClick),
             (.tripleClick, .tripleClick), (.middleClick, .middleClick), (.move, .move), (.scroll, .scroll):
            return true
        default:
            return failed.action == step.action
        }
    }

    /// Before-and-after checks with no full map before the step can never be decided.
    static func neverKnown(_ expect: StepExpectation, before: ControlMap?) -> Bool {
        switch expect {
        case .gone, .changed: before?.truncated ?? true
        default: false
        }
    }

    /// This read can't decide the check either.
    static func blind(_ expect: StepExpectation, after: ControlMap?) -> Bool {
        guard let after else { return true }
        switch expect {
        case .gone, .changed: return after.truncated
        default: return false
        }
    }

    static func describe(_ expect: StepExpectation) -> String {
        switch expect {
        case .appears(let target): "\(name(target)) to appear"
        case .gone(let target): "\(name(target)) to go away"
        case .focused(let target): "\(name(target)) to have focus"
        case .value(let target, _): "\(name(target)) to hold the expected text"
        case .selected(let target, let on): "\(name(target)) to be \(on ? "selected" : "unselected")"
        case .window: "the window title to match"
        case .app(let app): "“\(ControlText.clean(app, limit: 60))” to be in front"
        case .page: "the page address to match"
        case .changed: "the screen to change"
        }
    }

    /// "click button “Send”", without any typed text.
    static func describe(_ action: VisionAction, target: ControlTarget?, limit: Int = 60) -> String {
        let on = target.map { " " + name($0, limit: limit) } ?? ""
        return switch action {
        case .leftClick, .middleClick: "click" + on
        case .doubleClick: "double-click" + on
        case .tripleClick: "triple-click" + on
        case .type(_, let submit): (submit ? "type and submit" : "type") + (on.isEmpty ? "" : " in" + on)
        case .key(let keys): "press " + keys.joined(separator: "+") + (on.isEmpty ? "" : " on" + on)
        default: StepTrace.label(action) + on
        }
    }
}
