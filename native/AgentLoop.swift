import Foundation

@MainActor
struct BrowserSearch {
    let resolve: @MainActor (String, URL) async throws -> URL?
    let open: @MainActor (URL) -> Bool
}

@MainActor
final class AgentLoop {
    private let policy: any AgentPolicy
    private let driver: any AgentDriver
    private let search: BrowserSearch?
    private var active: UUID?

    init(policy: any AgentPolicy, driver: any AgentDriver, search: BrowserSearch? = nil) {
        self.policy = policy
        self.driver = driver
        self.search = search
    }

    func cancel() {
        guard active != nil else { return }
        active = nil
        driver.cancel()
    }

    func run(goal: String, status: @escaping @MainActor (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        cancel()
        let token = UUID()
        active = token
        defer { if active == token { active = nil } }

        func check() throws {
            guard active == token else { throw CancellationError() }
            try Task.checkCancellation()
        }

        var remaining = 40
        func perform(_ action: AgentAction, on frame: AgentFrame?) async throws -> AgentFrame {
            try check()
            guard remaining > 0 else { throw AgentFailure.message("Reached the action limit.") }
            remaining -= 1
            let next = try await driver.perform(action, on: frame)
            try check()
            guard Set(next.items.map(\.id)).count == next.items.count else { throw AgentFailure.stale }
            if let frame {
                switch action {
                case .openApp, .openSite: break
                default:
                    guard frame.app == next.app else { throw AgentFailure.stale }
                    if case .scroll = action, frame.window != next.window { throw AgentFailure.stale }
                }
            }
            return next
        }

        var frame: AgentFrame?
        var history: [String] = []
        var consecutiveNoOps = 0
        var staleRecoveries = 0
        // Keep the last input across passive reads and scrolling. An unrelated update
        // may change the frame without establishing that the input took effect.
        var lastInput: (frame: AgentFrame, target: AgentItem, text: String?)?
        func recordInput(_ target: AgentItem, text: String? = nil) throws {
            guard let frame else { throw AgentFailure.stale }
            if let previous = lastInput, previous.frame.window == frame.window,
               previous.frame.url == frame.url, previous.text == text,
               sameContent(previous.target, target) {
                throw AgentFailure.message("The target is unchanged. I stopped before repeating the input.")
            }
            lastInput = (frame, target, text)
        }
        do {
            while true {
                try check()
                status("Thinking…")
                try check()
                var action = try await policy.next(goal: goal, frame: frame, history: history)
                try check()

                let line: String
                switch action {
                case .respond(let answer):
                    return try checked(answer)
                case .stop(let reason):
                    throw AgentFailure.message(try checked(reason))
                case .done(let id, let summary):
                    let evidence = try item(id, in: frame)
                    let details = [evidence.label, evidence.value, evidence.context]
                        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    guard let frame, !details.isEmpty else { throw AgentFailure.stale }
                    if let previous = lastInput, previous.frame.window == frame.window,
                       previous.frame.url == frame.url, sameContent(previous.target, evidence) {
                        throw AgentFailure.message("The unchanged target does not confirm the result.")
                    }
                    status("Checking the result…")
                    let current = try await perform(.observe, on: frame)
                    // The policy must cite a current ID. The verification read assigns new IDs.
                    guard current.app == frame.app,
                          current.items.contains(where: { sameContent($0, evidence) }) else {
                        throw AgentFailure.stale
                    }
                    return try checked(summary) + "\nEvidence: " + details.joined(separator: " | ")
                case .observe:
                    status("Observing…")
                    let current = try await perform(action, on: frame)
                    history.append("Observed \(current.app)")
                    frame = current
                    consecutiveNoOps = 0
                    continue
                case .openSite(let url):
                    guard let parts = URLComponents(string: try checked(url), encodingInvalidCharacters: false),
                          validAuthority(parts), let host = parts.host, let homepage = parts.url else {
                        throw AgentFailure.message("Expected an HTTPS address without credentials.")
                    }
                    // Only the initial launch can satisfy the entire goal by handoff.
                    if frame == nil, let search, parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
                       parts.query == nil, parts.fragment == nil {
                        try check()
                        let resolved = try await search.resolve(goal, homepage)
                        try check()
                        if let result = resolved {
                        guard result.baseURL == nil,
                              let target = URLComponents(url: result, resolvingAgainstBaseURL: false),
                              validAuthority(target), target.host?.lowercased() == host.lowercased(),
                              (target.port ?? 443) == (parts.port ?? 443), target.fragment == nil,
                              target.queryItems?.contains(where: {
                                  !$0.name.isEmpty && $0.value?.isEmpty == false
                              }) == true else {
                            throw AgentFailure.message("Invalid search address.")
                        }
                        try check()
                        guard search.open(result) else {
                            throw AgentFailure.message("Could not send the search to your browser.")
                        }
                        return "Sent the search to your browser."
                        }
                    }
                    line = "Opened \(url)"
                case .openApp(let name):
                    guard try checked(name).count <= 255, !name.contains("/"), !name.contains(":"),
                          name.rangeOfCharacter(from: .controlCharacters) == nil else {
                        throw AgentFailure.message("Expected an app name.")
                    }
                    line = "Opened \(name)"
                case .press(let id):
                    let target = try item(id, in: frame)
                    try recordInput(target)
                    line = "Pressed \(target.label) | \(target.context)"
                case .enter(let id, let text, let submit):
                    let target = try item(id, in: frame)
                    guard target.role == .field else { throw AgentFailure.stale }
                    try recordInput(target, text: text)
                    line = "Entered \(try checked(text)) in \(target.label)" + (submit ? " and pressed Return" : "")
                case .key(let raw):
                    guard frame != nil else { throw AgentFailure.stale }
                    guard let normalized = AgentKey.normalize(raw) else {
                        throw AgentFailure.message("Unsupported key or shortcut.")
                    }
                    action = .key(normalized)
                    line = "Pressed key \(normalized)"
                case .scroll(let direction):
                    guard frame != nil, direction == -1 || direction == 1 else { throw AgentFailure.stale }
                    line = direction == 1 ? "Scrolled down" : "Scrolled up"
                case .wait:
                    guard frame != nil else { throw AgentFailure.stale }
                    line = "Waited"
                }

                status(action == .wait ? "Waiting…" : "Taking the next step…")
                switch action {
                case .press, .enter, .scroll, .key:
                    guard let before = frame else { throw AgentFailure.stale }
                    let next: AgentFrame
                    do {
                        var observed = try await perform(action, on: before)
                        history.append(line)
                        // Give delayed updates two reads without replaying the input.
                        for _ in 0..<2 {
                            if changed(before, observed) { break }
                            observed = try await perform(.wait, on: observed)
                            history.append("Waited")
                        }
                        next = observed
                    } catch AgentFailure.stale where staleRecoveries < 2 {
                        try check()
                        staleRecoveries += 1
                        do {
                            frame = try await perform(.observe, on: nil)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw AgentFailure.stale
                        }
                        history.append("Window updated before: \(line)")
                        lastInput = nil
                        consecutiveNoOps = 0
                        continue
                    }
                    if changed(before, next) {
                        consecutiveNoOps = 0
                    } else {
                        consecutiveNoOps += 1
                        guard consecutiveNoOps < 3 else {
                            throw AgentFailure.message("The window did not respond after several tries.")
                        }
                        history.append("No visible change after: \(line)")
                    }
                    frame = next
                default:
                    let next = try await perform(action, on: frame)
                    history.append(line)
                    if action != .wait || frame.map({ changed($0, next) }) == true {
                        consecutiveNoOps = 0
                    }
                    frame = next
                }
            }
        } catch {
            try check()
            throw error
        }
    }

    private func validAuthority(_ parts: URLComponents) -> Bool {
        guard parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host, host.utf8.count <= 253, parts.percentEncodedHost == host,
              host.range(of: #"\A(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}\z"#,
                         options: .regularExpression) != nil,
              let suffix = host.split(separator: ".").last,
              !["localhost", "local", "internal", "lan", "home", "private", "arpa", "onion"].contains(suffix.lowercased()),
              let address = parts.string, let hostRange = parts.rangeOfHost,
              (1...65535).contains(parts.port ?? 443) else { return false }
        // An empty or overflowing explicit port must not be treated as omitted.
        let afterHost = address[hostRange.upperBound...]
        return !afterHost.hasPrefix(":") || parts.port != nil
    }

    private func item(_ id: Int, in frame: AgentFrame?) throws -> AgentItem {
        guard let target = frame?.items.first(where: { $0.id == id }) else { throw AgentFailure.stale }
        return target
    }

    private func checked(_ text: String) throws -> String {
        guard text.utf8.count <= 4096, !text.contains("\0"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentFailure.message("Invalid or oversized text.")
        }
        return text
    }

    private func changed(_ a: AgentFrame, _ b: AgentFrame) -> Bool {
        // IDs can be reassigned even if nothing visible changed.
        a.window != b.window || a.app != b.app || a.url != b.url || a.title != b.title ||
        !a.items.elementsEqual(b.items, by: sameContent)
    }

    private func sameContent(_ a: AgentItem, _ b: AgentItem) -> Bool {
        a.role == b.role && a.label == b.label && a.value == b.value && a.context == b.context
    }
}
