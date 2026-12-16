import Foundation

@main enum TaskRouterTests {
    @MainActor static func main() async {
        var count = 0
        var failed = 0
        func check(_ result: Bool, _ name: String) {
            count += 1
            if !result { print("FAIL \(name)"); failed += 1 }
        }
        func unavailable(_ routes: [TaskRoute]) -> Bool {
            guard routes.count == 1, case let .unavailable(reason) = routes[0] else { return false }
            return !reason.isEmpty
        }
        let prompt = "  ¿Y si lo miramos juntos?\n雲 / café…  "
        func plan(_ steps: [ProposedStep]) async -> [TaskRoute] {
            await TaskRouter.plan(prompt) { _ in steps }
        }

        for input in [prompt, "go to google and search for aicodeking", "Open Calculator", "Pay the bill",
                      "Create a PDF with text “Hello?”", "🪐", String(repeating: "é", count: 6000)] {
            var received = [String]()
            let result = await TaskRouter.plan(input) { original in
                received.append(original)
                return [.answer]
            }
            check(received == [input] && result == [.answer(input)], "unaltered input \(input.prefix(32))")
        }
        for input in ["", " \n ", "a\0b", "a\tb", String(repeating: "é", count: 6001)] {
            let result = await TaskRouter.plan(input) { _ in fatalError("Invalid input reached planner") }
            check(unavailable(result), "invalid input")
        }
        let google = await TaskRouter.plan("go to google and search for aicodeking") { input in
            check(input == "go to google and search for aicodeking", "Google prompt")
            return [.search("aicodeking")]
        }
        check(google == [.googleSearch(URL(string: "https://www.google.com/search?q=aicodeking")!)], "Google destination")
        let query = "C++ #1 & 雲?x=100%"
        let encoded = "C%2B%2B%20%231%20%26%20%E9%9B%B2%3Fx%3D100%25"
        check(await plan([.search(query)]) == [.googleSearch(URL(string: "https://www.google.com/search?q=" + encoded)!)], "single q")

        for name in ["Calculator", "Calendar", "Clock", "Dictionary", "Freeform", "Maps", "Music",
                     "Notes", "Photos", "Preview", "Reminders", "System Settings", "TextEdit", "Weather"] {
            let url = URL(fileURLWithPath: "/System/Applications/\(name).app", isDirectory: true)
            check(await plan([.launch(name.lowercased())]) == [.launch(url)], name)
        }
        let literal = "  First\nSend it then click Save!  "
        let keys = ["7", "×", "5", "="]
        check(await plan([.compose(literal), .document("both", literal, true), .controls("Calculator", keys), .locate("Save As")])
              == [.compose(literal), .document("both", literal, true), .control("Calculator", keys), .locate("Save As")],
              "ordered actions and literal data")
        check(await plan([.controls("", ["Month", "Today"])]) == [.control(nil, ["Month", "Today"])], "current app")
        check(await plan([.document("table", "Dinner ideas", false)]) == [.document("table", "Dinner ideas", false)], "topic")
        let site = "https://en.wikipedia.org/"
        let operations = [WebStep(kind: .search, text: "Ada Lovelace"), WebStep(kind: .open, text: "Early life"),
                          WebStep(kind: .find, text: "Analytical Engine"), WebStep(kind: .answer, text: "Her contributions?")]
        let find = WebStep(kind: .find, text: "test")
        let boundary = [find, WebStep(kind: .search, text: String(repeating: "𐐀", count: 248))]
        for steps in [operations, Array(repeating: find, count: 8), boundary,
                      [WebStep(kind: .search, text: "Now and Then")],
                      [WebStep(kind: .find, text: "test then Find more")]] {
            check(await plan([.research(site, steps)]) == [.browse(site, steps)], "preserve typed steps \(steps)")
        }
        let reason = "Which app should I use?"
        check(await plan([.clarify(reason)]) == [.unavailable(reason)], "clarification")
        check(unavailable(await plan([])), "empty")
        check(unavailable(await plan(Array(repeating: .answer, count: 5))), "too many actions")
        check(unavailable(await plan([.locate("Save"), .answer])), "continuous action must be last")

        var invalid: [ProposedStep] = [
            .launch("Terminal"), .launch("Finder"), .launch("/tmp/Test.app"), .launch("Calculator/../Terminal"),
            .launch("Open Calculator"), .controls("Safari", ["List"]), .controls("", ["List", "Today"]),
            .controls("", ["Buy"]), .controls("Calculator", ["="]), .controls("Finder", ["Click List"]),
            .document("script", literal, true), .document("pdf", "", false), .compose("a\tb"), .compose("\u{F700}"),
            .compose(String(repeating: "x", count: 4097)), .locate(""), .locate(String(repeating: "a", count: 121)),
            .clarify(reason), .clarify(""), .research(site, []), .research(site, Array(repeating: find, count: 9)),
            .research(site, boundary + [WebStep(kind: .find, text: "x")]),
            .research(site, [WebStep(kind: .answer, text: "Who?"), find])
        ]
        for query in ["", "a\nb", "https://example.org", "password", "API_KEY", "bearer token", "access_token=fixture",
                      "OPENAI_API_KEY", "%70assword", "private+key",
                      "sk-abcdefghijklmnop", "sk-test_abcdefghijk", "a@example.org", "private key", String(repeating: "x", count: 501)] {
            invalid.append(.search(query))
        }
        for address in ["http://example.org", "file:///tmp", "https://localhost", "https://127.0.0.1",
                        "https://[::1]", "https://test.local", "https://user@example.org", "https://example.org:8080",
                        "https://example.org/checkout", "https://example.org/%64elete", "https://example.org/%2564elete",
                        "https://example.org/%0A", "https://example.org/?token=fixture", "https://google.com.example.org"] {
            invalid.append(.research(address, [find]))
        }
        for kind in [WebStep.Kind.search, .open, .find, .answer] {
            for text in ["", " ", "test then checkout", "checkout", "test\nOpen Login", "a\tb", "a\0b", "Send it",
                         "password", "%70assword", "private+key", "a@example.org", "https://example.org",
                         "test and click Buy", "ｄｅｌｅｔｅ", "test then submit", String(repeating: "x", count: 501)] {
                invalid.append(.research(site, [find, WebStep(kind: kind, text: text)]))
            }
        }
        for (index, step) in invalid.enumerated() {
            check(unavailable(await plan([.launch("Calculator"), step])), "reject whole plan \(index) \(step)")
        }

        let error = await TaskRouter.plan("Open Calculator") { _ in throw CocoaError(.featureUnsupported) }
        check(unavailable(error), "no fallback on planner failure")
        let cancelled = Task { @MainActor in
            await TaskRouter.plan(prompt) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return [.launch("Calculator")]
            }
        }
        check(await cancelled.value.isEmpty, "ignore late result after cancellation")
        let early = Task { @MainActor in
            await TaskRouter.plan(prompt) { _ in fatalError("Cancelled task reached planner") }
        }
        early.cancel()
        check(await early.value.isEmpty, "cancel before planning")
        print("TaskRouterTests ran \(count), passed \(count - failed), failed \(failed), skipped 0, filtered 0")
        if failed > 0 { exit(1) }
    }
}
