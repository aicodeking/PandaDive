import Foundation

// Live model and production loop. No AX driver is linked. Even a bad choice can
// only consume the next fixture, and an unexpected action fails the test.
@MainActor
private final class Scenario: AgentDriver {
    struct Step {
        let allowed: [AgentAction]
        let result: AgentFrame
        init(_ action: AgentAction, _ result: AgentFrame, alternative: AgentAction? = nil) {
            allowed = [action] + (alternative.map { [$0] } ?? [])
            self.result = result
        }
    }
    var remaining: ArraySlice<Step>
    var previous: AgentFrame?
    init(_ steps: [Step]) { remaining = steps[...] }
    func cancel() {}
    func perform(_ action: AgentAction, on frame: AgentFrame?) async throws -> AgentFrame {
        print("  ", action)
        guard frame == previous, let step = remaining.first, step.allowed.contains(action) else {
            throw AgentFailure.message("Unexpected action or stale observation.")
        }
        remaining.removeFirst()
        previous = step.result
        return step.result
    }
}

@main @MainActor
struct AgentIntegrationTests {
    static func main() async {
        var failures = 0
        func run(_ goal: String, _ steps: [Scenario.Step], _ evidence: String) async {
            print(goal)
            let driver = Scenario(steps)
            do {
                let answer = try await AgentLoop(policy: AgentModel(), driver: driver)
                    .run(goal: goal, status: { _ in })
                guard driver.remaining.isEmpty, answer.contains("\nEvidence: " + evidence) else {
                    throw AgentFailure.message("Unverified result: " + answer)
                }
                print("PASS", answer)
            } catch {
                print("FAIL", error.localizedDescription, driver.remaining.count, "expected steps left")
                failures += 1
            }
        }

        let goal = "go to youtube and search for aicodeking and hit subscribe please"
        let home = "https://www.youtube.com/"
        let start = AgentFrame(window: "tab", app: "Safari", title: "YouTube", url: home, items: [
            .init(8, .link, "Home", context: "Page | Search"),
            .init(14, .field, "Search", context: "Page | Home | Search"),
            .init(15, .button, "Search", context: "Page | Home | Search"),
            .init(30, .field, "Address", context: "Browser chrome", value: home)
        ])
        func results(_ state: String) -> AgentFrame {
            AgentFrame(window: "tab", app: "Safari", title: "aicodeking - YouTube",
                       url: home + "results?search_query=aicodeking", items: [
                .init(14, .field, "Search", context: "Page | Search", value: "aicodeking"),
                .init(15, .button, "Search", context: "Page | Search | Byte Lab"),
                .init(63, .link, "Byte Lab", context: "Page | Search | Search | Subscribe"),
                .init(31, .button, "Subscribe", context: "Page | Search | Byte Lab | AI Code King"),
                .init(50, .link, "AI Code King", context: "Page | Byte Lab | Subscribe | @aicodeking"),
                .init(28, .text, "@aicodeking", context: "Page | Subscribe | AI Code King | " + state),
                .init(76, .button, state, context: "Page | AI Code King | @aicodeking")
            ])
        }
        let final = results("Subscribed")
        let opening = Scenario.Step(.openSite(home), start, alternative: .openSite("https://youtube.com/"))
        for already in [false, true] {
            var flow = [opening, Scenario.Step(.enter(14, "aicodeking", true), already ? final : results("Subscribe"))]
            if !already { flow.append(.init(.press(76), final)) }
            flow.append(.init(.observe, final))
            await run(goal, flow, "Subscribed | Page | AI Code King | @aicodeking")
        }

        let first = AgentFrame(window: "pane", app: "Orchard", items: [
            .init(68, .field, "Search", context: "Toolbar | Filters")
        ])
        func pins(_ state: String) -> AgentFrame {
            AgentFrame(window: "pane", app: "Orchard", items: [
                .init(68, .field, "Search", context: "Toolbar | Filters", value: "Blue Pine"),
                .init(32, .button, "Pin", context: "Window | Blue Oak"),
                .init(82, .button, state, context: "Window | Blue Pine")
            ])
        }
        await run("Open the Mac app Orchard, search for Blue Pine and pin it", [
            .init(.openApp("Orchard"), first), .init(.enter(68, "Blue Pine", true), pins("Pin")),
            .init(.press(82), pins("Pinned")), .init(.observe, pins("Pinned"))
        ], "Pinned | Window | Blue Pine")
        print(3 - failures, "passed,", failures, "failed, 0 skipped")
        if failures != 0 { exit(1) }
    }
}
