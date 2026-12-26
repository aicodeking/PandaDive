import AppKit
import SwiftUI

// Only fixture drivers, temporary stores and injected transports are used here.
extension RenderTests {
    private final class Script: VisionClient, ScreenDriver {
        var directives: [VisionDirective] = []
        var captures = 0
        var notes: [[String]] = []
        var outputs: [VisionToolOutput] = []

        func capture() async throws -> VisionObservation {
            captures += 1
            return VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data([2]), screenWidth: 100,
                screenHeight: 100, displayOriginX: 0, displayOriginY: 0, activeApp: "Fixture", windowTitle: "")
        }
        func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
            fatalError("Unexpected screen input")
        }
        func cancel() {}
        func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
                  stepNumber: Int) async throws -> VisionStepResult { fatalError("Missing note context") }
        func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
                  stepNumber: Int, toolOutput: VisionToolOutput?, userNotes: [String]) async throws -> VisionStepResult {
            notes.append(userNotes)
            if let toolOutput { outputs.append(toolOutput) }
            let next = directives.isEmpty ? .action(.answer("Ready")) : directives.removeFirst()
            return VisionStepResult(model: "fixture", thought: "", directive: next)
        }
    }

    static func sessionTests() async throws {
        let suite = "SessionTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try await appToolTests(defaults: defaults, root: root.appendingPathComponent("app-tools"))
        let store = ConversationStore(directory: root)
        let state = Session(defaults: defaults, secrets: MemorySecretStore(),
            transport: { _ in fatalError("Unexpected network request") },
            harnessDiscovery: HarnessDiscovery(searchDirectories: ["/fixture"]) { _ in true },
            harnessRunner: { invocation in
                let args = invocation.arguments
                if args.contains("--restricted") {
                    precondition(args.contains("--strict-mcp-config") && args[args.firstIndex(of: "--tools")! + 1].isEmpty)
                } else {
                    precondition(args.contains("read-only") && args.contains("shell_tool") && args.contains("--ignore-user-config"))
                }
                precondition(args.last?.contains("Local secret") == false)
                return "Restricted reply"
            }, localModel: LocalModelManager(root: root, health: { _ in "mps" }), conversation: store,
            pairing: MCPPairing(directory: root.appendingPathComponent("MCP")))
        let fixture = Script()
        state.makeDriver = { fixture }
        state.makeClient = { _, _ in fixture }
        state.dismiss = { [weak state] in state?.presented = false }
        state.reveal = { [weak state] in state?.presented = true }

        var activity = [Bool]()
        state.activityChanged = { [weak state] in activity.append(state?.busy == true) }
        state.dictateAnywhere.activityChanged(true)
        check(state.busy, "Dictate Anywhere blocks idle installs and routines")
        state.dictateAnywhere.activityChanged(false)
        check(!state.busy && activity == [true, false], "Finishing dictation rechecks queued work")
        state.activityChanged = {}

        let question = "Which studio should I reserve?"
        let options = ["Studio A", "Studio B"]
        let ask = VisionDirective.askUser(question: question, options: options)
        let handOff = VisionDirective.handOff(reason: "login", message: "Sign in to continue.")
        let asking = VisionRunState.asking(question: question, options: options)
        func submit(_ directive: VisionDirective) {
            state.presented = true
            fixture.directives = [directive]
            state.input = "Reserve the studio"
            state.submit()
        }
        for target in [VisionRunState.running, .pausing, .paused(reason: "Paused"),
                       .paused(reason: "Sign in to continue."), asking] {
            var stopped = false
            state.onVisionState = { [weak state] value, _ in
                if value == target {
                    stopped = true
                    state?.close()
                } else if value == .running && (target == .pausing || target == .paused(reason: "Paused")) {
                    state?.pause()
                }
            }
            submit(target == asking ? ask : handOff)
            await state.task?.value
            check(stopped && !state.busy && state.visionState == .finished && !state.presented,
                  "Stop clears \(target)")
        }
        let (questions, notify) = AsyncStream<Void>.makeStream()
        state.onVisionState = { [weak state] value, steering in
            if value == .running && steering { state?.steer("Keep it under $100") }
            if value == asking { notify.yield(()) }
        }
        var iterator = questions.makeAsyncIterator()
        submit(ask)
        check(!state.presented, "Panel hides during screen work")
        await iterator.next()
        check(state.showingControls && state.presented && state.visionState == asking, "Hidden question opens panel")
        try await snapshot(RunControls(state: asking, allowsSteering: true, inPanel: true, pause: {}, stop: {}, send: { _ in }),
                           "session-question", .light, width: nil)
        state.resume("Studio B")
        check(!state.presented, "Answer dismisses panel before recapture")
        await state.task?.value
        check(fixture.notes.last?.contains("Studio B") == true && fixture.notes.last?.first == "Keep it under $100",
              "Steering and option arrive with the next frame")
        check(state.canSaveRoutine && !state.busy, "Successful run offers saving")
        state.openRoutines(save: true)
        check(state.routineDraft?.prompt == "Reserve the studio" && state.routineDraft?.mode == .bambooed &&
              state.settingsTab == .routines, "Save routine uses original request and mode")
        state.close()

        let routine = Routine(name: "Private", prompt: "Local secret", mode: .local)
        check(state.routines.save(routine), "Save fixture routine")
        submit(ask)
        await iterator.next()
        state.routines.run(routine.id)
        await state.routines.tick().value
        check(state.routines.queued(routine.id) && state.visionState == asking, "User retains control while routine is queued")
        let previous = state.task
        state.close()
        await previous?.value
        await state.routines.tick().value
        let result = state.routines.routines.first { $0.id == routine.id }?.lastResult
        check(result?.text == "Ready" && store.turns().last?.mode == "local" && state.settings.mode == .bambooed,
              "Queued routine runs under its own mode")
        check(fixture.notes.last == [], "Local runs never accept steering")
        state.routines.showResult(result!.id)
        check(state.resultMode == .local && state.response == "Ready" && state.presented && !state.canSaveRoutine,
              "Notification opens a result without resubmitting")

        state.shareChatsBetweenModes = true
        let policy = RoutinePolicy()
        func request(_ mode: VisionProviderMode, _ policy: RoutinePolicy) -> RoutineRun {
            RoutineRun(id: UUID(), name: "Test", prompt: "Test", mode: mode, policy: policy)
        }
        for kind in HarnessKind.allCases {
            state.settings.harnessKind = kind
            let supported = kind == .claude || kind == .codex
            do {
                let reply = try await state.runRoutine(request(.harness, policy))
                check(supported && reply == "Restricted reply", "Restricted \(kind) invocation")
            } catch {
                check(!supported && error.localizedDescription.contains("cannot enforce"), "Refused \(kind) before launch")
            }
        }
        let captures = fixture.captures
        do {
            _ = try await state.runRoutine(request(.local, policy))
            check(false, "Unauthorized screen capture")
        } catch {
            check(error.localizedDescription.contains("computer_use") && fixture.captures == captures &&
                  store.turns().last?.mode == "local", "Scheduled vision denied before capture, failure stays Local")
        }
        do {
            _ = try await state.runRoutine(request(.local, RoutinePolicy(allowedTools: ["computer_use"])))
            check(false, "Legacy grant must not start scheduled Local")
        } catch {
            check(error.localizedDescription.contains("computer_use") && fixture.captures == captures,
                  "Saved grant cannot enable scheduled Local capture")
        }
        let tools = SystemTools(approve: { _ in fatalError("Unexpected approval") }, conversation: store,
                                scope: ConversationScope(mode: "harness", shareChats: true), policy: policy)
        let malformed = await tools.run(.init(kind: "conversation_history", command: "unexpected"))
        check(!malformed.ok && malformed.output.contains("scheduled routine"), "Typed history checks policy before lookup")
        let apple = AppleToolbox(policy: policy, confirm: { _ in fatalError("Unexpected approval") })
        let plan = await apple.call("propose_plan", ["reminders": [["title": "Blocked"]]])
        check(plan.isError && plan.text.contains("scheduled routine"), "Scheduled plan denied before review")
        fixture.directives = [.action(.tool(.init(kind: "shell", command: "echo blocked")))]
        _ = try await state.runRoutine(request(.bambooed, RoutinePolicy(allowedTools: ["computer_use"])))
        check(fixture.outputs.last?.result.output.contains("scheduled routine") == true, "Screen grant cannot grant shell")
        let blocked = RunReceipt.Change(tool: "calendar_create_event", itemID: "fixture", summary: "Blocked",
            bundleID: "test", undo: .init { fatalError("Unauthorized undo") })
        state.receive(.init(id: "blocked", tool: blocked.tool, title: "Event", arguments: "{}",
                            status: .succeeded, receipt: .init(changes: [blocked])))
        state.requestUndo(blocked)
        check(!state.busy && blocked.undo?.error?.contains("calendar_delete") == true, "Undo needs permission for inverse")
        state.reset()
        try await receiptTests(state)

        submit(ask)
        await iterator.next()
        let task = state.task
        state.shutdown()
        await task?.value
        notify.finish()
        check(!state.busy && state.visionState == .finished && state.events.isEmpty, "Quit releases the waiting question")
    }

    @MainActor private final class Steps {
        var actions: [String] = []
        var bodies: [[String: Any]] = []
        func reply(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/healthz" { return (Data(), http) }
            precondition(request.url?.path == "/v1/pandadive/step")
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            bodies.append(body)
            let action = actions.isEmpty ? #"{"kind":"answer","text":"Ready"}"# : actions.removeFirst()
            return (Data(#"{"model":"fixture","thought":"","action":\#(action)}"#.utf8), http)
        }
    }

    private static func appToolTests(defaults: UserDefaults, root: URL) async throws {
        let steps = Steps(), driver = Script(), keys = MemorySecretStore()
        try keys.write("fixture", account: HTTPVisionClient.bambooedKeyAccount)
        let state = Session(defaults: defaults, secrets: keys, transport: { try await steps.reply($0) },
            harnessDiscovery: HarnessDiscovery(searchDirectories: []) { _ in false },
            conversation: ConversationStore(directory: root), pairing: MCPPairing(directory: root.appendingPathComponent("MCP")))
        state.makeDriver = { driver }
        state.dismiss = { [weak state] in state?.presented = false }
        let scheduler = state.routines
        let prep = scheduler.routines[0]
        check(prep.mode == .bambooed && !prep.enabled, "Saved key defaults to Bambooed meeting prep")
        scheduler.updateMeetingDefault(hasBambooedKey: false)
        check(scheduler.routines[0].mode == .harness, "No key defaults to Harness")
        check(scheduler.save(prep), "Save meeting prep choice")
        scheduler.updateMeetingDefault(hasBambooedKey: false)
        scheduler.reload()
        check(scheduler.routines[0].mode == .bambooed && scheduler.meetingPrep.mode == .harness,
              "Changing account never changes a saved provider")

        let selected = #"{"kind":"app_tool","name":"mail_selected","arguments":{}}"#
        let plan = #"{"kind":"app_tool","name":"propose_plan","arguments":{"reminders":[{"title":"Review"}]}}"#
        let calendar = #"{"kind":"app_tool","name":"calendar_events","arguments":{"from":"2026-12-22T12:00:00Z","to":"2026-12-22T14:00:00Z"}}"#
        let chip = Suggestions.chips(bundleID: "com.apple.mail")[1]
        let change = RunReceipt.Change(tool: "reminders_create", itemID: "1", summary: "Edited", bundleID: "test")
        var saved = 0
        state.appNative = { name, fields in
            if name == "calendar_events" { return ToolOutput(text: "Available", card: .events([])) }
            precondition(name == "reminders_create" && fields["title"] == "Edited")
            saved += 1
            return ToolOutput(text: "Saved", card: .text("Saved"), receipt: .init(changes: [change]))
        }
        state.appCommand = { _, _, script in
            precondition(script?.contains("set chosen to selection") == true)
            // Mail caps at 16 KB. More than 8,000 scalars must survive that
            // first cap, even though there are fewer than 8,000 graphemes.
            let content = String(repeating: "e\u{301}", count: 6000)
            return #"[["Brief","Taylor","2026-12-22T12:00:00Z","\#(content)"]]"#
        }
        for decision: Bool? in [false, nil, true] {
            steps.bodies = []
            steps.actions = [selected, plan]
            var asked = false
            state.reveal = { [weak state] in
                guard let state else { return }
                state.presented = true
                guard state.running, let event = state.events.last, event.status == .needsConfirmation else { return }
                asked = true
                check(!state.showingControls && event.plan?.items.first?.fields["title"] == "Review",
                      "Hidden panel presents the plan instead of screen controls")
                event.plan?.items[0].fields["title"] = "Edited"
                guard let decision else { state.close(); return }
                state.decide(event.id, decision)
                check(!state.presented, "Approval panel hides before next capture")
            }
            state.choose(chip)
            await state.task?.value
            check(asked && !state.busy && saved == (decision == true ? 1 : 0), "Only edited and approved plans run")
            let first = steps.bodies[0]
            let goal = first["goal"] as! String
            check(goal.contains("mail_selected") && goal.contains("propose_plan"), "Mail suggestion requests review")
            let offers = first["app_tools"] as! [[String: String]]
            let names = Set(offers.compactMap { $0["name"] })
            let size = try JSONSerialization.data(withJSONObject: offers).count
            check(first["tools"] as? Bool == true && offers.count <= 48 && names.count == offers.count && size <= 8192,
                  "Cloud catalog is bounded and unique")
            check(names.isDisjoint(with: SystemTools.kinds.union(["computer_use", "screen_read", "screen_text"])) &&
                  names.isSuperset(of: ["mail_selected", "notes_search", "calendar_events", "reminders_list", "browser_tab", "propose_plan"]),
                  "App catalog includes Mac tools only")
            check(offers.first { $0["name"] == "propose_plan" }?["args"]?.contains("reminders?: [{title, due?, list?}]") == true,
                  "Offer explains nested plan arguments")
            let email = steps.bodies[1]["tool_output"] as! [String: Any]
            check(email["kind"] as? String == "app_tool" && email["name"] as? String == "mail_selected" &&
                  email["ok"] as? Bool == true && (email["output"] as? String)?.unicodeScalars.count == 8000,
                  "Named untrusted output capped on next step")
            guard let decision else {
                check(steps.bodies.count == 2 && state.events.isEmpty, "Stop cancels pending approval")
                continue
            }
            let result = steps.bodies[2]["tool_output"] as! [String: Any]
            check(result["name"] as? String == "propose_plan" && result["ok"] as? Bool == decision &&
                  state.events.last?.status == (decision ? .succeeded : .cancelled), "Approval result round trips")
            check(state.events.count == 2 && state.events.first?.card != nil &&
                  state.events.last?.receipt.changes == (decision ? [change] : []), "Cards and receipts preserved")
        }
        steps.actions = [#"{"kind":"app_tool","name":"reminders_create","arguments":{"title":true}}"#]
        state.input = "Invalid reminder"
        state.submit()
        await state.task?.value
        check(saved == 1 && state.events.last?.status == .failed &&
              (steps.bodies.last?["tool_output"] as? [String: Any])?["ok"] as? Bool == false,
              "Invalid arguments fail before approval")

        let request = RoutineRun(id: prep.id, name: prep.name, prompt: try prep.render(["meeting": "Fixture"]),
            mode: .bambooed, policy: RoutinePolicy(allowedTools: RoutinePolicy.approvable))
        steps.bodies = []
        let captures = driver.captures
        steps.actions = [calendar, #"{"kind":"write_file","path":"/invalid"}"#]
        let result = try await state.runRoutine(request)
        let scheduled = steps.bodies[0]["app_tools"] as! [[String: String]]
        check(result == "Ready" && state.events.first?.card == .events([]) &&
              scheduled.contains { $0["name"] == "calendar_events" } &&
              scheduled.allSatisfy { RoutinePolicy().allows(tool: $0["name"]!) }, "Meeting prep offers only policy reads")
        check(steps.bodies.allSatisfy { body in
            body["prior_image_b64"] == nil && body["active_app"] as? String == "" &&
            (body["image_b64"] as? String)?.hasPrefix("iVBOR") == true
        }, "No user pixels or window metadata on scheduled steps")
        let denied = steps.bodies.last?["tool_output"] as? [String: Any]
        check(denied?["ok"] as? Bool == false && (denied?["output"] as? String)?.contains("scheduled routine") == true,
              "Scheduled policy blocks write_file even with old grants")
        steps.actions = [calendar.replacingOccurrences(of: #""from":"#, with: #""title":"Blocked","from":"#)]
        _ = try await state.runRoutine(request)
        check(state.events.last?.status == .failed && state.events.last?.error?.contains("scheduled routine") == true,
              "Policy rechecks arguments of an advertised app read at dispatch")
        for action in [plan, #"{"kind":"click","x":0.5,"y":0.5}"#] {
            steps.actions = [action]
            do { _ = try await state.runRoutine(request); check(false, "Unexpected scheduled action") }
            catch { check(driver.captures == captures && saved == 1, "No scheduled screen or plan access") }
        }

        steps.actions = [calendar]
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        var cancelled = false
        state.appNative = { _, _ in
            signal.yield(())
            for await _ in waiting {}
            cancelled = Task.isCancelled
            throw CancellationError()
        }
        state.input = "Stop during calendar lookup"
        state.submit()
        let task = state.task
        for await _ in started { break }
        let count = steps.bodies.count
        state.close()
        await task?.value
        signal.finish()
        release.finish()
        check(cancelled && !state.busy && state.events.isEmpty && steps.bodies.count == count,
              "Stop reaches the native operation and prevents another step")
    }

    private static func receiptTests(_ state: Session) async throws {
        let undo = RunReceipt.Undo {}
        let change = RunReceipt.Change(tool: "reminders_create", itemID: "sample", summary: "Reserve Studio B",
                                       bundleID: "com.apple.reminders", undo: undo)
        state.running = true
        let toolbox = AppleToolbox(confirm: { event in
            check(event.plan?.items.count == 2, "Review contains both items")
            event.plan?.items[0].fields["title"] = change.summary
            return true
        }, native: { _, fields in
            guard fields["title"] == change.summary else { throw RoutineError("List unavailable") }
            return ToolOutput(text: "Created", card: .text("Created"), receipt: .init(changes: [change]))
        })
        let output = await toolbox.call("propose_plan", ["reminders": [["title": "Room"], ["title": "Print proofs"]]],
                                        id: "plan", onEvent: state.receive)
        state.running = false
        check(output.isError && state.events.last?.receipt.changes == [change], "Partial failure preserves change and undo")
        try await snapshot(VStack(alignment: .leading, spacing: 16) {
            Text("Meeting prep").font(.title3.bold())
            AnswerTimeline(segments: [.tools(["plan"]), .text("I added a reminder to reserve **Studio B**. The print reminder needs a different list.")],
                           events: state.events)
        }, "session-receipt", .light, width: 460)
        for allowed in [false, true] {
            let (prompts, notify) = AsyncStream<Void>.makeStream()
            var iterator = prompts.makeAsyncIterator()
            state.presented = false
            state.reveal = { [weak state] in state?.presented = true; notify.yield(()) }
            state.requestUndo(change)
            await iterator.next()
            let approval = state.events.last!
            check(approval.status == .needsConfirmation && !undo.done, "Undo prompts before applying inverse")
            state.decide(approval.id, allowed)
            await state.task?.value
            notify.finish()
            check(undo.done == allowed && !state.busy, "Undo honors approval")
        }
        state.reveal = { [weak state] in state?.presented = true }
    }
}
