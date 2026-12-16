import Foundation

@MainActor
private final class Fixture: AgentPolicy, AgentDriver {
    var plan: [AgentAction]
    var frames: [AgentFrame]
    var actions: [AgentAction] = []
    var histories: [[String]] = []
    var current: AgentFrame?
    var cancellations = 0
    var suspendOnce = false
    var pending: CheckedContinuation<Void, Never>?
    var search: BrowserSearch?
    lazy var loop = AgentLoop(policy: self, driver: self, search: search)
    var goal = "Zed / 91 Ω — keep this entire request"

    init(_ plan: [AgentAction], _ frames: [AgentFrame] = []) {
        self.plan = plan
        self.frames = frames
    }

    func next(goal: String, frame: AgentFrame?, history: [String]) async throws -> AgentAction {
        precondition(goal == self.goal && frame == current)
        if histories.isEmpty { precondition(history.isEmpty && frame == nil) }
        histories.append(history)
        let action = plan.removeFirst()
        if suspendOnce {
            suspendOnce = false
            await withCheckedContinuation { pending = $0 }
        }
        return action
    }

    func perform(_ action: AgentAction, on frame: AgentFrame?) async throws -> AgentFrame {
        precondition(frame == current)
        actions.append(action)
        if !frames.isEmpty { current = frames.removeFirst() }
        guard let current else { throw AgentFailure.accessibility }
        return current
    }

    func cancel() { cancellations += 1 }

    func run() async throws -> String {
        try await loop.run(goal: goal) { _ in }
    }

    func expectFailure(_ expected: String, calls: Int) async throws {
        do {
            _ = try await run()
            fatalError("Unexpected success")
        } catch let failure as AgentFailure {
            switch failure {
            case .accessibility: precondition(expected == "permission")
            case .stale: precondition(expected == "stale")
            case .message(let message): precondition(message.contains(expected), message)
            }
            precondition(actions.count == calls)
        }
    }
}

@main
@MainActor
private struct AgentLoopTests {
    static func main() async throws {
        func screen(_ items: AgentItem...) -> AgentFrame {
            AgentFrame(window: "w", app: "Quartz", items: items)
        }
        let before = screen(AgentItem(2, .button, "Subscribe", context: "Luna"))
        let after = screen(AgentItem(9, .button, "Subscribed", context: "Luna", value: "on"))
        let refreshed = AgentItem(15, .button, "Subscribed", context: "Luna", value: "on")
        let field = screen(AgentItem(7, .field, "Rho"))
        let opaque = screen(AgentItem(8, .link, "ξ", context: "M4"))
        let complete = AgentAction.done(9, "OK")
        var count = 0
        func passed(_ name: String) {
            count += 1
            print("PASS \(name)")
        }

        let delayed = Fixture([.observe, .press(2), complete], [before, before, before, after])
        let result = try await delayed.run()
        precondition(result == "OK\nEvidence: Subscribed | on | Luna")
        precondition(delayed.actions == [.observe, .press(2), .wait, .wait, .observe])
        precondition(delayed.histories.last == ["Observed Quartz", "Pressed Subscribe | Luna", "Waited", "Waited"])
        passed("delayed press, current evidence and no replay")

        let site = "https://sample.invalid/x"
        let flow = Fixture([.openApp("Quartz"), .enter(7, "δ", true), .press(8), .scroll(-1),
                            .scroll(1), .openSite(site), .wait, complete],
                           [field, field, opaque, before, opaque, field, after, after])
        _ = try await flow.run()
        precondition(flow.histories.last == ["Opened Quartz", "Entered δ in Rho and pressed Return",
            "Waited", "Pressed ξ | M4", "Scrolled up", "Scrolled down", "Opened \(site)", "Waited"])
        precondition(flow.actions.filter { $0 == .enter(7, "δ", true) }.count == 1)
        passed("opaque controls, delayed entry, scroll and open history")

        let home = URL(string: "https://sample.invalid/")!
        let launch = AgentAction.openSite(home.absoluteString)
        let results = URL(string: "https://sample.invalid/find?q=aicodeking")!
        var opened: [URL] = []
        var goals: [String] = []
        func browser(_ target: URL?, accepts: Bool = true) -> BrowserSearch {
            BrowserSearch(resolve: { goal, url in
                precondition(url == home)
                goals.append(goal)
                return target
            }, open: { url in
                opened.append(url)
                return accepts
            })
        }
        let direct = Fixture([launch])
        direct.goal = "go to youtube and search for aicodeking"
        direct.search = browser(results)
        let receipt = try await direct.run()
        precondition(receipt == "Sent the search to your browser.")
        precondition(goals == [direct.goal] && opened == [results] && direct.actions.isEmpty)
        passed("exact request handed off once without driver input")

        goals.removeAll()
        opened.removeAll()
        let fallback = Fixture([launch, .enter(7, "δ", true), launch, complete], [field, opaque, after])
        fallback.search = browser(nil)
        _ = try await fallback.run()
        precondition(goals == [fallback.goal] && opened.isEmpty)
        precondition(fallback.actions == [launch, .enter(7, "δ", true), launch, .observe])
        passed("full goal preserved and nil resolution resumes multi-step flow only once")

        goals.removeAll()
        let deepLink = Fixture([.openSite(site), complete], [after])
        deepLink.search = browser(results)
        _ = try await deepLink.run()
        precondition(goals.isEmpty && opened.isEmpty)
        passed("non-homepage bypasses search")

        for address in ["https://other.invalid/?q=x", "https://sample.invalid:8443/?q=x",
                        "https://a:b@sample.invalid/?q=x", "http://sample.invalid/?q=x",
                        "https://sample.invalid:/?q=x", "https://sample.invalid/find", "https://sample.invalid/?q=",
                        "https://sample.invalid/?q=x#fragment", "/find?q=x"] {
            let invalid = Fixture([launch])
            invalid.search = browser(URL(string: address)!)
            try await invalid.expectFailure("Invalid search address", calls: 0)
            precondition(opened.isEmpty)
            passed("reject search target \(address)")
        }
        let refused = Fixture([launch])
        refused.search = browser(results, accepts: false)
        try await refused.expectFailure("Could not send", calls: 0)
        precondition(opened == [results])
        passed("failed browser handoff stops without retry or input")

        opened.removeAll()
        _ = try await Fixture([.observe, complete], [after]).run()
        passed("already satisfied")
        _ = try await Fixture([.observe, complete], [after, screen(refreshed)]).run()
        passed("fresh evidence IDs")
        let answer = try await Fixture([.respond("42")]).run()
        precondition(answer == "42")
        passed("local response")
        let noop = Fixture([.observe, .press(2), .done(2, "OK")],
                           [before, screen(AgentItem(3, .button, "Subscribe", context: "Luna"))])
        try await noop.expectFailure("No visible change", calls: 5)
        precondition(noop.actions == [.observe, .press(2), .wait, .wait, .wait])
        passed("unchanged press despite renumbering")

        let unrelated = screen(AgentItem(12, .button, "Subscribe", context: "Luna"), AgentItem(13, .text, "4"))
        try await Fixture([.observe, .press(2), .wait, .press(12)], [before, unrelated])
            .expectFailure("repeating", calls: 3)
        passed("unrelated update cannot authorize another press")
        try await Fixture([.observe, .press(2), .done(12, "OK")], [before, unrelated])
            .expectFailure("unchanged target", calls: 2)
        passed("unchanged target cannot prove completion")
        try await Fixture([.observe, .enter(7, "δ", true), .enter(7, "δ", true)],
                          [field, screen(field.items[0], AgentItem(13, .text, "4"))])
            .expectFailure("repeating", calls: 2)
        passed("unrelated update cannot authorize duplicate entry")
        let first = screen(AgentItem(1, .button, "K", value: "0"))
        let second = screen(AgentItem(2, .button, "K", value: "1"))
        _ = try await Fixture([.observe, .press(1), .press(2), complete], [first, second, after]).run()
        passed("changed target permits intentional second press")

        let failures: [(String, [AgentAction], [AgentFrame], String, Int)] = [
            ("missing permission", [.observe], [], "permission", 1),
            ("stop", [.stop("Need input")], [], "Need input", 0),
            ("late response", [.observe, .respond("ok")], [before], "Missing evidence", 1),
            ("premature completion", [complete], [], "stale", 0),
            ("missing evidence", [.observe, complete], [before], "stale", 1),
            ("empty evidence", [.observe, complete], [screen(AgentItem(9, .text, ""))], "stale", 1),
            ("changed evidence", [.observe, complete], [after, screen(AgentItem(9, .button, "Off"))], "stale", 2),
            ("ambiguous evidence", [.observe, complete], [after, screen(after.items[0], refreshed)], "stale", 2),
            ("duplicate ID", [.observe, .press(2)], [screen(before.items[0], before.items[0])], "stale", 1),
            ("stale target", [.observe, .press(9)], [before], "stale", 1),
            ("wrong press role", [.observe, .press(7)], [field], "stale", 1),
            ("wrong enter role", [.observe, .enter(2, "x", false)], [before], "stale", 1),
            ("scroll range", [.observe, .scroll(0)], [before], "stale", 1),
            ("oversized entry", [.observe, .enter(7, String(repeating: "x", count: 4097), false)], [field], "oversized", 1),
            ("scheme", [.openSite("http://sample.invalid")], [], "HTTPS", 0),
            ("credentials", [.openSite("https://a:b@sample.invalid")], [], "HTTPS", 0),
            ("missing host", [.openSite("https:///x")], [], "HTTPS", 0),
            ("action limit", Array(repeating: .observe, count: 41), [before], "action limit", 40)
        ]
        for (name, plan, frames, message, calls) in failures {
            try await Fixture(plan, frames).expectFailure(message, calls: calls)
            passed(name)
        }

        for (phase, replace) in [("policy", false), ("policy", true),
                                 ("search resolution", false), ("search resolution", true)] {
            let fixture = Fixture([phase == "policy" ? .openApp("Quartz") : launch, .respond("New")])
            fixture.suspendOnce = phase == "policy"
            fixture.search = BrowserSearch(resolve: { _, _ in
                await withCheckedContinuation { fixture.pending = $0 }
                return results
            }, open: { opened.append($0); return true })
            let task = Task { try await fixture.run() }
            while fixture.pending == nil { await Task.yield() }
            if replace {
                let new = try await fixture.run()
                precondition(new == "New")
            } else {
                fixture.loop.cancel()
            }
            fixture.pending?.resume()
            do {
                _ = try await task.value
                fatalError("Cancelled run completed")
            } catch is CancellationError {}
            precondition(opened.isEmpty && fixture.actions.isEmpty && fixture.cancellations == 1)
            passed((replace ? "replacement" : "cancel") + " during " + phase)
        }
        print("\(count) run, \(count) passed, 0 failed, 0 skipped, 0 filtered")
    }
}
