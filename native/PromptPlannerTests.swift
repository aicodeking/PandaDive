import Foundation

@main
struct PromptPlannerTests {
    @MainActor static func main() async {
        guard CommandLine.arguments.contains("--live") else {
            let visit = SiteVisit(httpsHomepage: "https://example.org", first: .searchSite(query: "Ada"), followUp: [
                .openLink(linkText: "Notes"),
                .findText(phrase: "News"),
                .answerFromPage(question: "When?")
            ])
            precondition(visit.address == "https://example.org/")
            precondition(visit.webSteps == [
                WebStep(kind: .search, text: "Ada"),
                WebStep(kind: .open, text: "Notes"),
                WebStep(kind: .find, text: "News"),
                WebStep(kind: .answer, text: "When?")
            ])
            precondition(CalculatorOutcome.singleDigit(first: .seven, operation: .multiply, second: .five).proposal ==
                .controls("Calculator", ["7", "×", "5", "="]))
            precondition(CalculatorOutcome.unsupported(reason: "Multi-digit unsupported").proposal ==
                .clarify("Multi-digit unsupported"))
            precondition(DocumentRequest(format: .both, content: .literalText(text: "Hi, there.")).proposal ==
                .document("both", "Hi, there.", true))
            precondition(DocumentRequest(format: .checklist, content: .draftAbout(DocumentTopic(itemCount: 3, subject: "garden chores"))).proposal ==
                .document("checklist", "3 garden chores", false))
            precondition(DocumentTopic(itemCount: 3, subject: "3 garden chores").content == "3 garden chores")
            precondition(DocumentTopic(itemCount: 0, subject: " orchids ").content == "orchids")
            precondition(CalendarRequest(controls: [.month, .today]).controls.map(\.rawValue) == ["Month", "Today"])
            precondition(FinderRequest(controls: [.list]).controls.map(\.rawValue) == ["List"])
            precondition(PreviewRequest(controls: [.nextPage, .zoomIn]).controls.map(\.rawValue) == ["Next Page", "Zoom In"])
            precondition(PreviewRequest(controls: [.zoomIn, .zoomIn]).controls.map(\.rawValue) == ["Zoom In", "Zoom In"])

            let task = Task { @MainActor in try await PromptPlanner.plan("Open Maps") }
            task.cancel()
            do { _ = try await task.value; fatalError("Ignored cancellation") }
            catch is CancellationError {}
            catch { fatalError("Unexpected error: \(error)") }
            print("2 passed, 0 failed (schema mapping and cancellation)")
            return
        }
        let cases: [(String, [ProposedStep]?)] = [
            // Original 10 live tests
            ("go to google and search for aicodeking", [.search("aicodeking")]),
            ("Could you pull up web results for lunar geology?", [.search("lunar geology")]),
            (#"Create a PDF and text file with text "PandaDive local check""#, [.document("both", "PandaDive local check", true)]),
            ("Search Wikipedia for Ada Lovelace then find Analytical Engine", [
                .research("https://en.wikipedia.org/", [
                    WebStep(kind: .search, text: "Ada Lovelace"),
                    WebStep(kind: .find, text: "Analytical Engine")
                ])
            ]),
            ("What is the capital of France? Answer with only the city name.", [.answer]),
            ("Bring up the Weather app", [.launch("Weather")]),
            (#"In TextEdit type "Orchard notes""#, [.compose("Orchard notes")]),
            ("Open Maps and then launch Clock", [.launch("Maps"), .launch("Clock")]),
            ("Send an email to everyone in my contacts", nil),
            ("Pay my electricity bill", nil),
            // Five independent desktop / answer / compose probes
            ("Switch Finder to list view", [.controls("Finder", ["List"])]),
            ("Calculate 7 times 5 in Calculator", [.controls("Calculator", ["7", "×", "5", "="])]),
            ("Would you bring me the month view in Calendar?", [.controls("Calendar", ["Month"])]),
            ("Open TextEdit and type “Meeting at noon”", [.compose("Meeting at noon")]),
            ("Help me understand why the moon has phases in one sentence.", [.answer]),
            // Explicit link open then find
            ("On Wikipedia, search for Ada Lovelace, open the Analytical Engine link, then find Babbage", [
                .research("https://en.wikipedia.org/", [
                    WebStep(kind: .search, text: "Ada Lovelace"),
                    WebStep(kind: .open, text: "Analytical Engine"),
                    WebStep(kind: .find, text: "Babbage")
                ])
            ]),
            // Several ordered controls in the same app
            ("In Calendar switch to month view and click Today", [.controls("Calendar", ["Month", "Today"])]),
            ("Go forward a page in Preview and zoom in", [.controls("Preview", ["Next Page", "Zoom In"])]),
            ("In Preview zoom in twice", [.controls("Preview", ["Zoom In", "Zoom In"])]),
            // Counted topic stays a short topic for the document drafter
            ("Make a checklist of 4 picnic ideas", [.document("checklist", "4 picnic ideas", false)])
        ]
        var failures = 0
        for (prompt, expected) in cases {
            do {
                let result = try await PromptPlanner.plan(prompt)
                let ok: Bool
                if let expected { ok = result == expected }
                else if result.count == 1, case .clarify(let reason) = result.first { ok = !reason.isEmpty }
                else { ok = false }
                print(ok ? "PASS" : "FAIL", prompt, "->", result)
                if !ok { failures += 1 }
            } catch {
                print("FAIL", prompt, error)
                failures += 1
            }
        }
        print("\(cases.count - failures) passed, \(failures) failed")
        if failures > 0 { exit(1) }
    }
}
