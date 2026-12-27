import Foundation

private func control(_ id: Int, _ role: String, _ label: String, value: String? = nil, secure: Bool = false) -> ScreenControl {
    ScreenControl(id: id, role: role, label: label, value: value, x: 0.123456, y: 0.654321, width: 0.05, height: 0.02,
                  secure: secure)
}

private func screen(_ controls: [ScreenControl], app: String = "com.google.Chrome",
                    page: String? = "mail.test/inbox") -> ControlMap {
    ControlMap(controls: controls, activeApp: "Chrome", bundleID: app, windowTitle: "Mail", page: page)
}

private let checks = RecipeChecks(
    resolve: { target, map in
        let found = map.controls.filter { $0.role == target.role && $0.label == target.label }
        if let index = target.index { return found.indices.contains(index) ? found[index] : nil }
        return found.count == 1 ? found[0] : nil
    },
    irreversible: { _, control in ["send", "delete"].contains(control?.label.lowercased() ?? "") })

private let compose = control(1, "button", "Compose"), to = control(2, "field", "To"), body = control(3, "field", "Body")
private let send = control(4, "button", "Send"), secret = control(5, "field", "Password", secure: true)
private let row0 = control(6, "row", "Item"), row1 = control(7, "row", "Item"), blank = control(8, "button", "")
private let mail = screen([compose, to, body, send, secret, row0, row1, blank])
private let start = Date(timeIntervalSince1970: 1_798_200_000)

private func step(_ action: VisionAction, _ control: ScreenControl? = nil, expect: StepExpectation? = nil,
                  met: Bool? = nil, map: ControlMap = mail, protected: Bool = false) -> ExecutedStep {
    ExecutedStep(action: action, control: control, map: map, expect: expect,
                 met: met ?? (expect == nil ? nil : true), protected: protected)
}

private func click(_ control: ScreenControl?, expect: StepExpectation? = nil, met: Bool? = nil) -> ExecutedStep {
    step(.leftClick(x: 0.777123, y: 0.888321), control, expect: expect, met: met)
}

private func type(_ text: String, _ control: ScreenControl? = to, submit: Bool = false) -> ExecutedStep {
    step(.type(text: text, submit: submit), control)
}

private let success = VisionAction.done(success: true, text: "Sent it.")

private func compile(_ goal: String, _ steps: [ExecutedStep], ending: VisionAction? = success, id: String = "r1",
                     mode: VisionProviderMode = .bambooed, at date: Date = start) -> Result<Recipe, RecipeRejection> {
    steps.reduce(RecipeRecorder(goal: goal, mode: mode, checks: checks)) { $0.recording($1) }
        .compile(ending: ending, id: id, now: date)
}

private func reason(_ result: Result<Recipe, RecipeRejection>) -> RecipeRejection? {
    if case .failure(let reason) = result { return reason }
    return nil
}

private func error<T>(_ body: () throws -> T) -> RecipeError? {
    do { _ = try body(); return nil } catch { return error as? RecipeError }
}

@main struct RecipesTests {
    static func main() async throws {
        var passed = 0
        func check(_ condition: Bool, _ note: String = "", line: Int = #line) {
            if !condition { print("FAIL line \(line) \(note)"); exit(1) }
            passed += 1
        }
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("recipes-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        func store(_ name: String) -> RecipeStore {
            RecipeStore(directory: root.appendingPathComponent(name), checks: checks)
        }
        func mode(_ url: URL) -> Int { (try? files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1 }
        func saved(_ store: RecipeStore) -> String { (try? String(contentsOf: store.fileURL, encoding: .utf8)) ?? "" }

        // MARK: every rejection
        let goal = "Email bob@x.com about lunch"
        let bad: [(String, [ExecutedStep], RecipeRejection)] = [
            ("raw click", [click(nil)], .noControl),
            ("raw scroll", [step(.scroll(x: 0.5, y: 0.5, dy: 3))], .noControl),
            ("raw move", [step(.move(x: 0.5, y: 0.5))], .noControl),
            ("typing into nothing known", [type("bob@x.com", nil)], .noControl),
            ("control not in map", [click(control(99, "button", "Elsewhere"))], .noControl),
            ("unlabelled button", [click(blank)], .noControl),
            ("drag", [step(.drag(x: 0, y: 0, toX: 1, toY: 1), row0)], .rawCoordinates),
            ("shell", [step(.tool(SystemToolCall(kind: "shell", command: "ls")))], .toolUse),
            ("applescript", [step(.tool(SystemToolCall(kind: "applescript")))], .toolUse),
            ("app tool", [step(.appTool(name: "calendar", arguments: Data()))], .toolUse),
            ("answer as a step", [step(.answer("x"))], .toolUse),
            ("secure click", [click(secret)], .protectedField),
            ("secure type", [type("bob@x.com", secret)], .protectedField),
            ("payment field", [step(.type(text: "lunch", submit: false), to, protected: true)], .protectedField),
            ("typed text not in goal", [type("hunter2-private")], .typedTextNotInGoal),
            ("typed with other case", [type("BOB@x.com")], .typedTextNotInGoal),
            ("blank text", [type("  ")], .typedTextNotInGoal),
            ("typing by single keys", [step(.key(keys: ["h"]))], .typedTextNotInGoal),
            ("typing by shifted keys", [step(.key(keys: ["shift", "h"]))], .typedTextNotInGoal),
            ("typing by option keys", [step(.key(keys: ["opt", "h"]))], .typedTextNotInGoal),
            ("bad key", [step(.key(keys: ["cmd", "q"]))], .badAction),
            ("unmet expectation", [click(compose, expect: .changed, met: false)], .unmetExpectation),
            ("unchecked expectation", [ExecutedStep(action: .key(keys: ["tab"]), control: nil, map: mail,
                                                    expect: .changed, met: nil, protected: false)], .unmetExpectation),
            ("query", [step(.openURL("https://x.com/a?token=1"))], .unstorableURL),
            ("empty query", [step(.openURL("https://x.com/a?"))], .unstorableURL),
            ("fragment", [step(.openURL("https://x.com/a#b"))], .unstorableURL),
            ("user info", [step(.openURL("https://me:pw@x.com/a"))], .unstorableURL),
            ("page query", [step(.key(keys: ["tab"]), map: screen([], page: "x.com/a?b=1"))], .unstorableURL),
            ("page user info", [step(.key(keys: ["tab"]), map: screen([], page: "me@x.com/a"))], .unstorableURL),
            ("page expectation query", [click(compose, expect: .page(contains: "x.com/?q"))], .unstorableURL),
            ("only waits", [step(.wait(seconds: 1))], .noSteps),
            ("nothing", [], .noSteps)
        ]
        for (name, steps, expected) in bad {
            check(reason(compile(goal, steps)) == expected, "\(name): \(String(describing: reason(compile(goal, steps))))")
            // One bad step rejects the whole recipe, wherever it is.
            if expected != .noSteps {
                check(reason(compile(goal, [click(compose)] + steps + [click(send)])) != nil, "whole: \(name)")
            }
        }
        for ending: VisionAction? in [nil, .done(success: false, text: ""), .answer("Done")] {
            check(reason(compile(goal, [click(compose)], ending: ending)) == .notSuccessful)
        }
        for why: RecipeRejection in [.askedUser, .handedOff, .tookOver, .userNote] {
            let recorder = RecipeRecorder(goal: goal, mode: .bambooed, checks: checks)
                .recording(click(compose)).rejecting(why).recording(click(send))
            check(reason(recorder.compile(ending: success, id: "r", now: start)) == why)
            check(recorder.steps.isEmpty, "a rejected run keeps nothing in memory")
        }
        check(reason(compile("  \n ", [click(compose)])) == .noGoal)
        check(reason(compile(goal, [click(compose)], id: "../x")) == .badID)
        check(reason(compile(goal, [click(compose)], mode: .local)) == .localMode)
        check(RecipeRecorder(goal: goal, mode: .local, checks: checks).recording(click(compose)).steps.isEmpty)
        check(reason(compile("Type " + String(repeating: "a", count: 2001), [type(String(repeating: "a", count: 2001))]))
              == .invalidSlotText)
        let words = (1...9).map { "word\($0)" }
        check(reason(compile("Type " + words.joined(separator: " "), words.map { type($0) })) == .tooManySlots)
        check(reason(compile("Type " + words.prefix(8).joined(separator: " "), words.prefix(8).map { type($0) })) == nil)

        // Typed text that leaks into a place that can't hold a slot.
        let leaks: [(String, ExecutedStep)] = [
            ("url", step(.openURL("https://x.com/zebra%20crossing"))),
            ("url dashes", step(.openURL("https://x.com/Zebra-Crossing"))),
            ("app", step(.openApp("Zebra Crossing"))),
            ("page", step(.key(keys: ["tab"]), map: screen([], page: "x.com/zebra_crossing"))),
            ("bundle", step(.key(keys: ["tab"]), map: screen([], app: "com.zebra crossing.app"))),
            ("other case", click(compose, expect: .window(contains: "ZEBRA CROSSING")))
        ]
        for (name, leak) in leaks {
            check(reason(compile("Find zebra crossing", [leak, type("zebra crossing")])) == .privateText, "leak \(name)")
        }
        let long = "My very private message that is far longer than the eighty characters that a control label can ever hold"
        check(reason(compile("Send \(long)", [type(long),
            click(compose, expect: .value(.init(role: "field", label: "To"), equals: String(long.prefix(80))))])) == .privateText,
              "a clipped copy of typed text")

        // MARK: a good run
        let good = [
            step(.wait(seconds: 2)),
            click(compose, expect: .appears(.init(role: "field", label: "To"))),
            step(.type(text: "bob@x.com", submit: false), to,
                 expect: .value(.init(role: "field", label: "To"), equals: "bob@x.com")),
            step(.type(text: "lunch", submit: true), body, expect: .window(contains: "Draft lunch to bob@x.com")),
            step(.scroll(x: 0.1, y: 0.2, dy: 3), row1),
            step(.wait(seconds: 1), expect: .selected(.init(role: "row", label: "Item", index: 1), true)),
            click(send, expect: .gone(.init(role: "button", label: "Send")))
        ]
        let first = try compile("  Email bob@x.com\n about   lunch ", good).get()
        check(first.offer == RecipeOffer(id: "r1", goal: "Email {text_1} about {text_2}", slots: ["text_1", "text_2"]))
        check(first.steps.count == 6, "pure wait dropped, checked wait kept")
        check(first.steps.map(\.needsApproval) == [false, false, false, false, false, true])
        check(first.app == "com.google.Chrome" && first.page == "mail.test/inbox")
        check(first.steps[3].target?.index == 1 && first.steps[0].target?.index == nil)

        let main = store("PandaDive")
        check(main.list().isEmpty && main.isLearning && !files.fileExists(atPath: main.directory.path), "reading creates nothing")
        check(try main.learn(first))
        check(mode(main.directory) == 0o700 && mode(main.fileURL) == 0o600)
        let bytes = saved(main)
        for text in ["bob", "lunch", "x.com", "0.777123", "0.888321", "0.123456", "Sent it"] {
            check(!bytes.contains(text), "\(text) was saved")
        }
        check(main.list() == [first], "round trip")

        // MARK: exact
        let call = main.exact(goal: "Email bob@x.com about lunch")
        check(call == RecipeCall(id: "r1", values: ["text_1": "bob@x.com", "text_2": "lunch"]))
        check(main.exact(goal: "\n Email  bob@x.com about\tlunch ") == call)
        for other in ["email bob@x.com about lunch", "Email amy@x.com about lunch", "Email bob@x.com about lunch!",
                      "Email bob@x.co about mlunch", "Please email bob@x.com about lunch", ""] {
            check(main.exact(goal: other) == nil, other)
        }

        // MARK: filling
        let program = try main.program(for: call!)
        check(program.steps.count == 6 && program.needsApproval == [5])
        check(program.steps[0] == ProgramStep(action: .leftClick(x: 0, y: 0), target: .init(role: "button", label: "Compose"),
                                              expect: .appears(.init(role: "field", label: "To"))))
        check(program.steps[1].action == .type(text: "bob@x.com", submit: false))
        check(program.steps[1].expect == .value(.init(role: "field", label: "To"), equals: "bob@x.com"))
        check(program.steps[2].expect == .window(contains: "Draft lunch to bob@x.com"))
        check(program.steps[3] == ProgramStep(action: .scroll(x: nil, y: nil, dy: 3),
                                              target: .init(role: "row", label: "Item", index: 1)))
        check(program.steps.allSatisfy { $0.controlID == nil })
        let tricky = "{text_2} \\{text_1} 👩‍👩‍👧 \"é\" {\"slot\":\"text_2\"}\n\tend"
        let filled = try main.program(for: RecipeCall(id: "r1", values: ["text_1": tricky, "text_2": "{text_1}"]))
        check(filled.steps[1].action == .type(text: tricky, submit: false), "one pass")
        check(filled.steps[2].expect == .window(contains: "Draft {text_1} to " + tricky))
        func fill(_ values: [String: String], id: String = "r1") -> RecipeError? {
            error { try main.program(for: RecipeCall(id: id, values: values)) }
        }
        check(fill(["text_1": "a"]) == .wrongSlots && fill([:]) == .wrongSlots)
        check(fill(["text_1": "a", "text_2": "b", "text_3": "c"]) == .wrongSlots)
        check(fill(["text_1": "a", "text_2": "b"], id: "nope") == .notFound)
        for value in ["", "a\u{0}", "a\r", "\u{1B}[0m", "\u{7F}", "\u{85}", String(repeating: "a", count: 2001)] {
            check(fill(["text_1": "a", "text_2": value]) == .invalidValue("text_2"))
        }
        check(fill(["text_1": "a", "text_2": String(repeating: "a", count: 2000)]) == nil)

        // MARK: slot round trips
        let trips: [(String, [String])] = [
            ("Type {text_1} and {text_2}", ["{text_1}"]),
            ("Type {text_1} and {text_2}", ["{text_2}", "{text_1}"]),
            ("Type {} then }{ now", ["{}", "}{"]),
            ("Add 15 to 5", ["15", "5"]), ("Add 5 to 15", ["5", "15"]),
            ("Write new york, not york", ["york", "new york"]),
            ("Say hi and hi again", ["hi"]),
            ("Schreibe 你好 👩‍👩‍👧 an Zoë", ["你好 👩‍👩‍👧", "Zoë"]),
            ("e\u{301} is not é", ["é"]), ("abab", ["ab"]), ("x", ["x"])
        ]
        for (index, (goal, typed)) in trips.enumerated() {
            let trip = store("trip-\(index)")
            let recipe = try compile(goal, typed.map { type($0) }).get()
            try trip.learn(recipe)
            let found = trip.exact(goal: goal)
            check(found != nil, goal)
            let actions = try trip.program(for: found!).steps.map(\.action)
            check(actions == typed.map { .type(text: $0, submit: false) }, "\(goal): \(actions)")
            check(!recipe.slots.contains { goal.contains("{\($0)}") }, "markers never clash with the goal")
        }
        check(reason(compile("Add 15", [type("15"), type("5")])) == .typedTextNotInGoal, "only inside another slot")
        check(reason(compile("Go to new york city", [type("new york"), type("york city")])) == .typedTextNotInGoal)
        check(reason(compile("Put e\u{301}", [type("e")])) == .typedTextNotInGoal, "never splits a character")
        check(reason(compile("Put e\u{301}", [type("\u{e9}")])) == .typedTextNotInGoal, "verbatim means the same bytes")

        // A label holding a slot follows the new value, and gets approval when the value makes it irreversible.
        let named = control(1, "row", "Report"), people = screen([named])
        let open = try compile("Open Report", [step(.type(text: "Report", submit: false), to),
                                               step(.leftClick(x: 0, y: 0), named, map: people)], id: "open").get()
        let labels = store("labels")
        try labels.learn(open)
        let renamed = try labels.program(for: RecipeCall(id: "open", values: ["text_1": "Budget"]))
        check(renamed.steps[1].target?.label == "Budget" && renamed.needsApproval.isEmpty)
        check(try labels.program(for: RecipeCall(id: "open", values: ["text_1": "Delete"])).needsApproval == [1])

        // MARK: approval survives everything
        let encoded = try JSONEncoder().encode(first)
        check(try JSONDecoder().decode(Recipe.self, from: encoded) == first)
        // Remove the key from the parsed object: where it sits in the text depends on key order.
        var tree = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        check(try JSONDecoder().decode(Recipe.self, from: JSONSerialization.data(withJSONObject: tree)) == first,
              "the rewritten text still decodes while the flag is there")
        var stored = tree["steps"] as! [[String: Any]]
        let flagged = stored.indices.filter { stored[$0]["needsApproval"] as? Bool == true }
        for index in flagged { stored[index].removeValue(forKey: "needsApproval") }
        tree["steps"] = stored
        let stripped = try JSONSerialization.data(withJSONObject: tree)
        check(!flagged.isEmpty && (try? JSONDecoder().decode(Recipe.self, from: stripped)) == nil,
              "a missing flag is an error, not false")
        try main.repair(call!, step: 5, with: click(compose), now: start)
        check(main.list()[0].steps[5].target?.label.parts == [.literal("Compose")] && main.list()[0].steps[5].needsApproval)
        check(try main.program(for: call!).needsApproval == [5])
        // The same button learned again when the check no longer flags it.
        let lax = RecipeChecks(resolve: checks.resolve, irreversible: { _, _ in false })
        let sends = store("sends")
        try sends.learn(try compile("Send it", [click(send)]).get())
        let unflagged = try RecipeRecorder(goal: "Send it", mode: .bambooed, checks: lax)
            .recording(click(compose)).recording(click(send)).compile(ending: success, id: "r2", now: start).get()
        check(unflagged.steps.map(\.needsApproval) == [false, false])
        try sends.learn(unflagged)
        check(sends.list().map { $0.steps.map(\.needsApproval) } == [[false, true]] && sends.list()[0].id == "r1")

        // A step that newly needs approval gets it through a repair and through a second run.
        let gains = store("gains")
        try gains.learn(try compile("Do it", [click(compose)]).get())
        try gains.repair(RecipeCall(id: "r1", values: [:]), step: 0, with: click(send), now: start)
        check(gains.list()[0].steps.map(\.needsApproval) == [true])
        try gains.learn(try compile("Do it", [click(compose), click(control(4, "button", "Send"))]).get())
        try gains.learn(try compile("Do that", [click(compose)], id: "r3").get())
        try gains.learn(try compile("Do that", [click(compose), click(send)], id: "r4").get())
        check(gains.list().allSatisfy { $0.steps.map(\.needsApproval) == [false, true] } && gains.list().count == 2)

        // MARK: repair
        let before = main.list()[0]
        try main.repair(call!, step: 1, with: step(.type(text: "bob@x.com", submit: true), body), now: start)
        let after = main.list()[0]
        check(after.steps[1].action == .type(text: RecipeText(parts: [.slot("text_1")]), submit: true))
        check(after.steps.indices.filter { after.steps[$0] != before.steps[$0] } == [1], "only that step")
        check(after.goal == before.goal && after.successes == before.successes)
        let repairs: [(ExecutedStep, RecipeRejection)] = [
            (type("amy"), .typedTextNotInGoal), (click(nil), .noControl), (click(secret), .protectedField),
            (step(.wait(seconds: 1)), .noSteps), (step(.tool(SystemToolCall(kind: "shell"))), .toolUse)
        ]
        for (fix, why) in repairs {
            do { try main.repair(call!, step: 1, with: fix, now: start); check(false) } catch {
                check(error as? RecipeRejection == why, "\(error)")
            }
        }
        check(error { try main.repair(call!, step: 6, with: click(compose), now: start) } == .badStep)
        do {
            try main.repair(RecipeCall(id: "r1", values: ["text_1": "a", "text_2": "a"]), step: 1, with: type("a"), now: start)
            check(false)
        } catch { check(error as? RecipeRejection == .invalidSlotText, "equal values can't be told apart") }
        check(main.list() == [after], "a refused repair changes nothing")

        // MARK: trust
        check(error { try main.failed("r1", step: 6, now: start) } == .badStep)
        check(error { try main.failed("nope", step: 0, now: start) } == .notFound)
        try main.failed("r1", step: 0, now: start)
        check(main.list()[0].lastFailedStep == 0 && !main.list()[0].isDisabled)
        try main.succeeded("r1", now: start + 1)
        try main.failed("r1", step: 0, now: start + 2)
        check(!main.list()[0].isDisabled && main.exact(goal: goal) != nil, "a success between resets the count")
        try main.failed("r1", step: 3, now: start + 3)
        check(main.list()[0].isDisabled && main.exact(goal: goal) == nil && main.offers(app: nil, page: nil).isEmpty)
        check(fill(["text_1": "a", "text_2": "b"]) == .disabled)
        try main.repair(call!, step: 3, with: click(row0), now: start)
        try main.succeeded("r1", now: start + 4)
        check(main.list()[0].isDisabled, "only a fresh run brings it back")
        // A fresh run of the same task with other text: same recipe, both goals exact.
        try main.learn(try compile("Email amy@x.com about golf", [click(compose), type("amy@x.com"), type("golf", body), click(send)],
                                   id: "r9", at: start + 5).get())
        check(main.list().count == 1 && main.list()[0].id == "r1" && !main.list()[0].isDisabled)
        check(main.exact(goal: "Email amy@x.com about golf")?.values == ["text_1": "amy@x.com", "text_2": "golf"])
        check(main.exact(goal: goal) == call && main.exact(goal: "Email bob@x.com about golf") == nil)
        check(!saved(main).contains("amy") && !saved(main).contains("golf") && !saved(main).contains("bob"))

        // MARK: offers
        let ranked = store("offers")
        func learn(_ id: String, app: String, page: String?, at seconds: Double, goal: String? = nil) throws {
            let map = screen([compose], app: app, page: page)
            try ranked.learn(try compile(goal ?? "Goal \(id)", [step(.leftClick(x: 0, y: 0), compose, map: map)],
                                         id: id, at: start + seconds).get())
        }
        try learn("page", app: "chrome", page: "a.com/x", at: 1)
        try learn("host", app: "chrome", page: "a.com/y", at: 2)
        try learn("app", app: "chrome", page: "b.com/x", at: 3)
        try learn("old", app: "notes", page: nil, at: 4)
        try learn("new", app: "notes", page: nil, at: 5)
        try learn("flaky", app: "notes", page: nil, at: 6)
        try ranked.failed("flaky", step: 0, now: start + 7)
        check(ranked.offers(app: "chrome", page: "a.com/x").map(\.id) == ["page", "host"])
        check(ranked.offers(app: "notes", page: nil).map(\.id).prefix(3) == ["new", "old", "flaky"])
        // Saved without a site: only where there is no site now either.
        check(ranked.offers(app: "notes", page: "a.com/x").isEmpty, "a recipe without a site is not offered on one")
        let siteless = RecipeContext(app: "chrome", page: nil)
        check(!siteless.matches(app: "chrome", page: "a.com/x") && siteless.matches(app: "chrome", page: nil)
              && !siteless.matches(app: "notes", page: nil))
        try learn("long", app: "notes", page: nil, at: 8, goal: String(repeating: "g", count: 301))
        check(!ranked.offers(app: "notes", page: nil).contains { $0.id == "long" }, "over the wire limit")
        check(ranked.exact(goal: String(repeating: "g", count: 301))?.id == "long")
        for index in 0..<5 { try learn("more\(index)", app: "x", page: nil, at: 9) }
        check(ranked.offers(app: nil, page: nil).isEmpty)
        check(ranked.offers(app: "chrome", page: nil).isEmpty)
        let capped = store("capped")
        for index in 0..<10 {
            try capped.learn(try compile("Another \(index)", [click(compose)], id: "id\(index)").get())
        }
        check(capped.offers(app: mail.bundleID, page: mail.page).count == 8)

        // MARK: delete and learning switch
        try ranked.delete("page")
        check(!ranked.list().contains { $0.id == "page" } && ranked.list().count == 11)
        try ranked.setLearning(false)
        check(!RecipeStore(directory: ranked.directory, checks: checks).isLearning)
        check(try ranked.learn(first) == false && ranked.list().count == 11)
        try ranked.repair(RecipeCall(id: "new", values: [:]), step: 0, with: step(.key(keys: ["tab"])), now: start)
        check(ranked.list().first { $0.id == "new" }?.steps[0].target != nil, "no repairs are learned while off")
        try ranked.deleteAll()
        check(ranked.list().isEmpty && !ranked.isLearning, "delete all keeps the choice")
        try ranked.setLearning(true)
        check(try ranked.learn(first) && ranked.isLearning)

        // MARK: unreadable files
        for (index, junk) in ["{\"learning\":true,\"recip", "", "{\"version\":2,\"learning\":true,\"recipes\":[],\"new\":1}",
                              "{\"learning\":false,\"recipes\":[{\"goal\""].enumerated() {
            let broken = store("broken-\(index)")
            try files.createDirectory(at: broken.directory, withIntermediateDirectories: true)
            try Data(junk.utf8).write(to: broken.fileURL)
            check(broken.list().isEmpty)
            func asides() throws -> [URL] {
                try files.contentsOfDirectory(at: broken.directory, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(RecipeStore.asidePrefix) }
            }
            check(try asides().count == 1)
            check(try Data(contentsOf: asides()[0]) == Data(junk.utf8) && mode(asides()[0]) == 0o600, "kept as it was")
            check(broken.isLearning == (index != 3), "learning stays off after damage")
            try broken.setLearning(true)
            try broken.learn(first)
            check(try broken.list() == [first] && asides().count == 1)
            try broken.deleteAll()
            check(try asides().isEmpty, "delete all removes set-aside copies too")
        }
        // Can't move the file aside: nothing is overwritten.
        let stuck = store("stuck")
        try files.createDirectory(at: stuck.fileURL, withIntermediateDirectories: true)
        check(stuck.list().isEmpty && !stuck.isLearning)
        check((try? stuck.learn(first)) == nil && files.fileExists(atPath: stuck.fileURL.path))

        // Loose permissions are tightened on the next save.
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: main.directory.path)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: main.fileURL.path)
        try main.succeeded("r1", now: start + 6)
        check(mode(main.directory) == 0o700 && mode(main.fileURL) == 0o600)

        // MARK: concurrent saves from separate stores on one folder
        let busy = root.appendingPathComponent("busy")
        let made = try (0..<40).map { try compile("Goal \($0)", [click(compose)], id: "c\($0)").get() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for recipe in made {
                group.addTask {
                    let mine = RecipeStore(directory: busy, checks: checks)
                    try mine.learn(recipe)
                    try mine.succeeded(recipe.id, now: start)
                }
            }
            try await group.waitForAll()
        }
        let survivors = RecipeStore(directory: busy, checks: checks).list()
        check(Set(survivors.map(\.id)) == Set(made.map(\.id)) && survivors.allSatisfy { $0.successes == 2 }, "no lost update")
        check(try files.contentsOfDirectory(atPath: busy.path) == ["recipes.json"], "no temporary files left")

        // MARK: eviction
        let full = store("full")
        for index in 0..<200 {
            try full.learn(try compile("Goal \(index)", [click(compose)], id: "e\(index)", at: start + Double(index)).get())
        }
        try full.succeeded("e0", now: start + 500)
        try full.learn(try compile("Goal 200", [click(compose)], id: "e200", at: start + 501).get())
        let ids = Set(full.list().map(\.id))
        check(ids.count == 200 && ids.contains("e0") && ids.contains("e200") && !ids.contains("e1"))
        // A clock that went back must not evict what was just learned.
        try full.learn(try compile("Goal 201", [click(compose)], id: "e201", at: start - 9999).get())
        check(full.list().count == 200 && full.list().contains { $0.id == "e201" } && !full.list().contains { $0.id == "e2" })

        if CommandLine.arguments.contains("--example") { print(bytes) }
        print("\(passed) passed, 0 failed")
    }
}
