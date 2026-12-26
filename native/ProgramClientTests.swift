import Foundation

/// A reply body supplied by the test, piece by piece.
private final class Wire: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false, sent: [URLRequest] = []
    private let body: AsyncThrowingStream<Data, Error>
    let feed: AsyncThrowingStream<Data, Error>.Continuation
    private let status: Int, type: String

    init(status: Int = 200, type: String = "application/x-ndjson; charset=utf-8") {
        (body, feed) = AsyncThrowingStream<Data, Error>.makeStream()
        self.status = status
        self.type = type
    }
    var isClosed: Bool { lock.withLock { closed } }
    var requests: [URLRequest] { lock.withLock { sent } }
    func open(_ request: URLRequest) -> HTTPStream {
        lock.withLock { sent.append(request) }
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                   headerFields: ["Content-Type": type])!
        return HTTPStream(response: http, body: body) { [self] in lock.withLock { closed = true } }
    }
}

@MainActor private final class Steps {
    var all: [ProgramStep] = []
    nonisolated init() {}
    func add(_ index: Int, _ step: ProgramStep) {
        precondition(index == all.count, "onStep out of order")
        all.append(step)
    }
}

@MainActor enum ProgramClientTests {
    private static var passed = 0
    private static var lastBodySize = 0
    private static let click = #"{"action":{"kind":"left_click"},"id":7}"#
    private static let type = #"{"action":{"kind":"type","text":"café 🐼"},"target":{"role":"field","label":"Search"},"expect":{"changed":true}}"#
    private static let clickStep = ProgramStep(action: .leftClick(x: 0, y: 0), controlID: 7)
    private static let typeStep = ProgramStep(action: .type(text: "café 🐼", submit: false),
                                              target: ControlTarget(role: "field", label: "Search"), expect: .changed)
    private static let head = #""model":"m","thought":"t","quota":null"#
    nonisolated private static let recipe = RecipeOffer(id: "r-1", goal: "Search", slots: ["query"])

    static func run() async throws -> Int {
        try await streaming()
        try await steps()
        try await rejections()
        try await errors()
        try await cancellation()
        try await fallback()
        try await requestBody()
        try await modes()
        return passed
    }

    private static func line(_ index: Int, _ step: String) -> String { #"{"type":"step","index":\#(index),"step":\#(step)}"# + "\n" }
    private static func final(_ steps: [String]) -> String {
        #"{"type":"final",\#(head),"action":{"kind":"wait","seconds":1},"steps":[\#(steps.joined(separator: ","))]}"# + "\n"
    }
    private static func final(action: String) -> String { #"{"type":"final",\#(head),"action":\#(action)}"# + "\n" }

    nonisolated private static func control(_ id: Int, value: String? = nil, secure: Bool = false) -> ScreenControl {
        ScreenControl(id: id, role: "field", label: "Search", value: value, x: 0.1, y: 0.2, width: 0.3, height: 0.05, secure: secure)
    }
    nonisolated private static func map(_ controls: [ScreenControl], page: String? = nil) -> ControlMap {
        ControlMap(controls: controls, activeApp: "Safari", bundleID: "b", windowTitle: "W", page: page)
    }
    private static func request(_ controls: ControlMap? = map([control(7)]), recipes: [RecipeOffer] = [recipe]) -> ProgramRequest {
        let latest = VisionObservation(imageJPEG: Data([255, 1]), thumbnailJPEG: Data(), screenWidth: 1920, screenHeight: 1080,
                                       displayOriginX: 0, displayOriginY: 0, activeApp: "Safari", windowTitle: "W")
        return ProgramRequest(goal: "g", latest: latest, controls: controls, priorJPEG: Data([2]),
                              history: (1...13).map(String.init), stepNumber: 4,
                              toolOutput: VisionToolOutput(kind: "shell", result: SystemToolResult(ok: true, output: "out")),
                              userNotes: ["note"], recipes: recipes)
    }
    private static func client(_ wire: Wire, mode: VisionProviderMode = .bambooed) throws -> HTTPVisionClient {
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let client = HTTPVisionClient(settings: VisionSettings(mode: mode), secrets: secrets) { _ in fatalError("Wrong transport") }
        client.streaming = { wire.open($0) }
        return client
    }
    /// The whole body at once.
    private static func reply(_ body: String, wire: Wire = Wire(), steps: Steps = Steps()) async throws -> ProgramReply {
        wire.feed.yield(Data(body.utf8))
        wire.feed.finish()
        defer { precondition(wire.isClosed, "Connection left open") }
        return try await client(wire).program(request(), onStep: steps.add)
    }
    private static func fails(_ body: String, delivered: Int = 0, _ name: String,
                              _ matches: (VisionFailure) -> Bool = { if case .message = $0 { true } else { false } }) async throws {
        let steps = Steps()
        do {
            _ = try await reply(body, steps: steps)
            fatalError("Accepted: \(name)")
        } catch let failure as VisionFailure { precondition(matches(failure), "\(name): \(failure)") }
        precondition(steps.all.count == delivered, "\(name): \(steps.all.count) steps delivered")
        passed += 1
    }

    private static func streaming() async throws {
        let wire = Wire()
        let (events, seen) = AsyncStream<Int>.makeStream()
        let steps = Steps()
        let client = try client(wire)
        let run = Task { try await client.program(request()) { steps.add($0, $1); seen.yield($0) } }
        var iterator = events.makeAsyncIterator()
        wire.feed.yield(Data(line(0, click).utf8))
        // Nothing else has been supplied, so this can only come from the first line.
        let first = await iterator.next()
        precondition(first == 0 && steps.all == [clickStep] && !wire.isClosed)
        passed += 1
        // One byte at a time splits every multi-byte character.
        for byte in Data((line(1, type) + final([click, type])).utf8) { wire.feed.yield(Data([byte])) }
        wire.feed.finish()
        let reply = try await run.value
        precondition(steps.all == [clickStep, typeStep] && wire.isClosed)
        precondition(reply == ProgramReply(model: "m", thought: "t", body: .steps([clickStep, typeStep])))
        passed += 1
        // No newline at the end, CRLF, and steps that only appear in the final reply.
        let late = Steps()
        _ = try await Self.reply(line(0, click).replacingOccurrences(of: "\n", with: "\r\n")
            + String(final([click, type]).dropLast()), steps: late)
        precondition(late.all == [clickStep, typeStep])
        passed += 1
        print("PASS first step runs before later bytes exist; split UTF-8; final-only steps")
    }

    private static func steps() async throws {
        let before = passed
        let target = ControlTarget(role: "button", label: "Go", index: 1)
        let wire = #"{"role":"button","label":"Go","index":1}"#
        let expectations: [(String, StepExpectation)] = [
            (#"{"appears":\#(wire)}"#, .appears(target)), (#"{"gone":\#(wire)}"#, .gone(target)),
            (#"{"focused":\#(wire)}"#, .focused(target)),
            (#"{"value":{"target":\#(wire),"equals":""}}"#, .value(target, equals: "")),
            (#"{"selected":{"target":\#(wire),"is":false}}"#, .selected(target, false)),
            (#"{"window":"Inbox"}"#, .window(contains: "Inbox")), (#"{"app":"Mail"}"#, .app("Mail")),
            (#"{"page":"example.com/a"}"#, .page(contains: "example.com/a")), (#"{"changed":true}"#, .changed)
        ]
        for (json, expected) in expectations {
            let result = try await reply(final([#"{"action":{"kind":"key","keys":["Return"]},"expect":\#(json)}"#]))
            guard case .steps(let steps) = result.body else { fatalError("No steps for \(json)") }
            precondition(steps.count == 1 && steps[0].expect == expected, json)
            passed += 1
        }
        let raw = #"{"action":{"kind":"left_click","x":0.25,"y":0.5}}"#
        let placed = #"{"action":{"kind":"left_click","x":0.25,"y":0.5},"target":\#(wire)}"#
        let mixed = try await reply(final([raw, placed]))
        precondition(mixed.body == .steps([ProgramStep(action: .leftClick(x: 0.25, y: 0.5)),
                                           ProgramStep(action: .leftClick(x: 0.25, y: 0.5), target: target)]))
        passed += 1
        let call = try await reply(final(action: #"{"kind":"run_recipe","id":"r-1","values":{"query":"pandas"}}"#))
        precondition(call.body == .recipe(RecipeCall(id: "r-1", values: ["query": "pandas"])))
        passed += 1
        let ask = try await reply(final(action: #"{"kind":"ask_user","question":"Which?","options":[]}"#))
        precondition(ask.body == .directive(.askUser(question: "Which?", options: [])))
        passed += 1
        print("PASS \(passed - before) expectations, points, recipes and prompts")
    }

    private static func rejections() async throws {
        let before = passed
        func action(_ json: String) -> String { #"{"action":\#(json)}"# }
        let wait = action(#"{"kind":"wait","seconds":1}"#)
        try await fails(line(1, click), "index starts at 1")
        try await fails(line(0, click) + line(0, type), delivered: 1, "repeated index")
        try await fails(line(0, click) + line(2, type), delivered: 1, "skipped index")
        try await fails(line(0, click) + final([type]), delivered: 1, "final differs from delivered")
        try await fails(line(0, click) + line(1, type) + final([click]), delivered: 2, "final shorter than delivered")
        try await fails(line(0, click) + final(action: #"{"kind":"answer","text":"x"}"#), delivered: 1, "final without steps")
        try await fails(final([click]) + final([click]), "second final")
        try await fails(final([click]) + "\n", "blank line after final")
        try await fails(line(0, click) + final([click]) + line(1, type), delivered: 1, "step after final")
        try await fails(#"{"type":"ping"}"# + "\n", "unknown type")
        try await fails("not json\n", "not JSON")
        try await fails((0...8).map { line($0, wait) }.joined(), delivered: 8, "ninth step")
        try await fails(final(Array(repeating: wait, count: 9)), "nine steps in final")
        try await fails(final([]), "no steps")
        try await fails(String(repeating: " ", count: 65_537) + "\n", "long line")
        try await fails(String(repeating: " ", count: 65_537), "long unfinished line")
        try await fails(String(repeating: " ", count: 1_048_577), "reply over 1 MB")
        for body in ["", line(0, click)] {
            try await fails(body, delivered: body.isEmpty ? 0 : 1, "missing final") { if case .network = $0 { true } else { false } }
        }
        let shell = action(#"{"kind":"shell","command":"ls"}"#)
        for (name, bad) in [
            ("shell", shell), ("answer", action(#"{"kind":"answer","text":"x"}"#)),
            ("done", action(#"{"kind":"done","status":"success","text":"x"}"#)),
            ("ask", action(#"{"kind":"ask_user","question":"?","options":[]}"#)),
            ("app tool", action(#"{"kind":"app_tool","name":"mail_search","arguments":{}}"#)),
            ("recipe", action(#"{"kind":"run_recipe","id":"r-1","values":{"query":"a"}}"#)),
            ("plain http", action(#"{"kind":"open_url","url":"http://example.com"}"#)),
            ("quit key", action(#"{"kind":"key","keys":["cmd","q"]}"#)),
            ("modifier", action(#"{"kind":"left_click","x":0.5,"y":0.5,"modifiers":["Hyper"]}"#)),
            ("off screen", action(#"{"kind":"left_click","x":2,"y":0.5}"#)),
            ("no point", action(#"{"kind":"left_click"}"#)),
            ("half a point", #"{"action":{"kind":"left_click","x":0.5},"id":7}"#),
            ("unknown id", #"{"action":{"kind":"left_click"},"id":8}"#),
            ("id and target", #"{"action":{"kind":"left_click"},"id":7,"target":{"role":"a","label":"b"}}"#),
            ("id on a key", #"{"action":{"kind":"key","keys":["a"]},"id":7}"#),
            ("empty target", #"{"action":{"kind":"left_click"},"target":{"role":"a","label":""}}"#),
            ("negative index", #"{"action":{"kind":"left_click"},"target":{"role":"a","label":"b","index":-1}}"#),
            ("two expectations", #"{"action":{"kind":"wait","seconds":1},"expect":{"changed":true,"app":"a"}}"#),
            ("unknown expectation", #"{"action":{"kind":"wait","seconds":1},"expect":{"magic":true}}"#),
            ("changed false", #"{"action":{"kind":"wait","seconds":1},"expect":{"changed":false}}"#)
        ] {
            try await fails(line(0, bad), name)
            try await fails(final([bad]), name + " in final")
        }
        for later in [click, action(#"{"kind":"left_click","x":0.5,"y":0.5}"#), action(#"{"kind":"scroll","dy":3,"x":0.5,"y":0.5}"#),
                      #"{"action":{"kind":"drag","x2":0.5,"y2":0.5},"target":{"role":"a","label":"b"}}"#] {
            try await fails(line(0, wait) + line(1, later), delivered: 1, "stale point \(later)")
        }
        for values in [#"{}"#, #"{"query":""}"#, #"{"query":"a","extra":"b"}"#, #"{"query":1}"#] {
            try await fails(final(action: #"{"kind":"run_recipe","id":"r-1","values":\#(values)}"#), "recipe \(values)")
        }
        try await fails(final(action: #"{"kind":"run_recipe","id":"r-2","values":{"query":"a"}}"#), "recipe not offered")
        print("PASS \(passed - before) malformed, oversized, reordered or unsafe programs rejected")
    }

    private static func errors() async throws {
        let before = passed
        let envelope = #""error":{"message":"denied","code":"x"}"#
        for (status, expected) in [(401, VisionFailure.authRequired("denied")), (402, .paymentRequired("denied")),
                                   (429, .quotaExceeded("denied")), (502, .network("denied"))] {
            try await fails(line(0, click) + #"{"type":"error","status":\#(status),\#(envelope)}"# + "\n", delivered: 1, "line \(status)") { $0 == expected }
            do {
                _ = try await reply("{\(envelope)}", wire: Wire(status: status, type: "application/json"))
                fatalError("Accepted HTTP \(status)")
            } catch let failure as VisionFailure { precondition(failure == expected) }
            passed += 1
        }
        try await fails(#"{"type":"error","status":200,\#(envelope)}"#, "error with a success status")
        let dropped = Wire(), steps = Steps()
        dropped.feed.yield(Data(line(0, click).utf8))
        dropped.feed.finish(throwing: URLError(.networkConnectionLost))
        do {
            _ = try await client(dropped).program(request(), onStep: steps.add)
            fatalError("Accepted a dropped connection")
        } catch VisionFailure.network { precondition(steps.all == [clickStep] && dropped.isClosed) }
        passed += 1
        print("PASS \(passed - before) error lines, HTTP errors and a dropped connection")
    }

    private static func cancellation() async throws {
        let wire = Wire(), steps = Steps()
        let (events, seen) = AsyncStream<Int>.makeStream()
        let client = try client(wire)
        let run = Task { try await client.program(request()) { steps.add($0, $1); seen.yield($0) } }
        var iterator = events.makeAsyncIterator()
        wire.feed.yield(Data(line(0, click).utf8))
        _ = await iterator.next()
        run.cancel()
        precondition(wire.isClosed, "Cancelling must close the connection before anything else runs")
        do { _ = try await run.value; fatalError("Cancellation ignored") } catch is CancellationError { passed += 1 }

        // Stopping from inside onStep drops steps that already arrived.
        let batch = Wire(), kept = Steps()
        batch.feed.yield(Data((line(0, click) + line(1, type) + final([click, type])).utf8))
        let second = try Self.client(batch)
        let stopped = Task {
            try await second.program(request()) { index, step in
                kept.add(index, step)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await stopped.value; fatalError("Stop ignored") } catch is CancellationError {}
        precondition(kept.all == [clickStep] && batch.isClosed)
        passed += 1
        print("PASS cancellation closes the connection at once and delivers nothing more")
    }

    private static func fallback() async throws {
        let before = passed
        let click = #"{"kind":"left_click","x":0.5,"y":0.25}"#, key = #"{"kind":"key","keys":["Return"]}"#
        let answer = #"{"kind":"answer","text":"OK"}"#
        let clicked = VisionAction.leftClick(x: 0.5, y: 0.25), pressed = VisionAction.key(keys: ["return"])
        func plain(_ action: String, _ batch: [String]? = nil) async throws -> (ProgramReply.Body, [ProgramStep]) {
            let steps = Steps()
            let actions = batch.map { #","actions":[\#($0.joined(separator: ","))]"# } ?? ""
            let result = try await reply(#"{\#(head),"action":\#(action)\#(actions)}"#, wire: Wire(type: "application/json"), steps: steps)
            return (result.body, steps.all)
        }
        let cases: [(String, [String]?, ProgramReply.Body)] = [
            (click, nil, .directive(.action(clicked))), (click, [click], .directive(.action(clicked))),
            (answer, nil, .directive(.action(.answer("OK")))),
            (#"{"kind":"shell","command":"pwd"}"#, nil, .directive(.action(.tool(SystemToolCall(kind: "shell", command: "pwd"))))),
            (click, [click, key, click], .steps([clicked, pressed, clicked].map { ProgramStep(action: $0) })),
            (click, [click, key, answer], .steps([clicked, pressed].map { ProgramStep(action: $0) })),
            (click, [click, answer], .directive(.action(clicked)))
        ]
        for (action, batch, expected) in cases {
            let (body, delivered) = try await plain(action, batch)
            precondition(body == expected, "\(batch ?? [action]) gave \(body)")
            if case .steps(let steps) = expected { precondition(delivered == steps) } else { precondition(delivered.isEmpty) }
            passed += 1
        }
        // A server that knows programs but doesn't stream.
        let steps = Steps()
        let whole = try await reply(#"{\#(head),"action":\#(click),"steps":[\#(Self.click),\#(type)]}"#,
                                    wire: Wire(type: "application/json"), steps: steps)
        precondition(whole.body == .steps([clickStep, typeStep]) && steps.all == [clickStep, typeStep])
        passed += 1
        // An injected one-shot transport also serves program().
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let json = #"{\#(head),"action":\#(answer)}"#
        let injected = HTTPVisionClient(settings: VisionSettings(mode: .bambooed), secrets: secrets) {
            (Data(json.utf8), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let old = try await injected.program(request()) { _, _ in fatalError("No steps here") }
        precondition(old.body == .directive(.action(.answer("OK"))))
        passed += 1
        print("PASS \(passed - before) plain JSON replies from older servers")
    }

    private static func body(_ request: ProgramRequest, tools: [[String: String]] = []) async throws -> [String: Any] {
        let wire = Wire()
        wire.feed.yield(Data(final([#"{"action":{"kind":"wait","seconds":1}}"#]).utf8))
        wire.feed.finish()
        let client = try client(wire)
        client.appTools = tools
        _ = try await client.program(request) { _, _ in }
        let sent = wire.requests[0]
        precondition(wire.requests.count == 1 && sent.httpMethod == "POST")
        precondition(sent.url?.absoluteString == "https://bambooed.ai/v1/pandadive/step")
        precondition(sent.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        lastBodySize = sent.httpBody!.count
        return try JSONSerialization.jsonObject(with: sent.httpBody!) as! [String: Any]
    }

    private static func requestBody() async throws {
        let before = passed
        let secret = "hunter2-secret"
        var password = control(9, value: secret, secure: true)
        password.enabled = false
        password.focused = true
        var box = control(7, value: String(repeating: "v", count: 90))
        box.selected = false
        let offer = ["name": "mail_search", "summary": "Find email", "args": "query"]
        let sent = try await body(request(map([box, password], page: "example.com/a?token=1#x")), tools: [offer])
        let expected: [String: Any] = [
            "goal": "g", "image_b64": "/wE=", "prior_image_b64": "Ag==", "history": (2...13).map(String.init), "step": 4,
            "screen": ["width": 1920, "height": 1080], "active_app": "Safari", "window_title": "W",
            "handoff": true, "user_notes": ["note"], "max_actions": 3, "tools": true, "actions_v2": true,
            "app_tools": [offer], "tool_output": ["kind": "shell", "ok": true, "output": "out"],
            "program": 1, "stream": true, "page": "example.com/a",
            "controls": [
                ["id": 7, "role": "field", "label": "Search", "value": String(repeating: "v", count: 80),
                 "box": [0.1, 0.2, 0.3, 0.05], "state": ["unselected"]],
                ["id": 9, "role": "field", "label": "Search", "box": [0.1, 0.2, 0.3, 0.05],
                 "state": ["disabled", "focused", "secure"]]
            ],
            "recipes": [["id": "r-1", "goal": "Search", "slots": ["query"]]]
        ]
        func bytes(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: .sortedKeys) }
        let actual = try bytes(sent), wanted = try bytes(expected)
        precondition(actual == wanted, String(decoding: actual, as: UTF8.self))
        precondition(!String(decoding: actual, as: UTF8.self).contains(secret))
        passed += 1

        let bare = try await body(request(nil, recipes: []))
        precondition(bare["controls"] == nil && bare["page"] == nil && bare["recipes"] == nil && bare["program"] as? Int == 1)
        passed += 1
        let many = try await body(request(map((0..<200).map { control($0) }, page: "user:pw@example.com/a")))
        precondition((many["controls"] as! [Any]).count == 120 && many["page"] == nil)
        passed += 1
        let wide = (0..<120).map {
            ScreenControl(id: $0, role: "row", label: String(repeating: "🐼", count: 90), value: nil,
                          x: -1, y: 0.5, width: 9, height: 0.1)
        }
        let kept = try await body(request(map(wide)))["controls"] as! [[String: Any]]
        let extra = lastBodySize
        _ = try await body(request(map([])))
        precondition(extra - lastBodySize <= ControlMap.maxBytes && kept.count > 30 && kept.count < 120)
        precondition((kept[0]["label"] as! String).unicodeScalars.count == 80 && kept[0]["box"] as! [Double] == [0, 0.5, 1, 0.1])
        passed += 1
        let offers = [RecipeOffer(id: "bad id", goal: "g", slots: []), RecipeOffer(id: "s", goal: "g", slots: ["Bad"]),
                      RecipeOffer(id: "ok\n", goal: "g", slots: [])]
            + (0..<9).map { RecipeOffer(id: "r\($0)", goal: "g", slots: []) }
        let recipes = try await body(request(recipes: offers))["recipes"] as! [[String: Any]]
        precondition(recipes.map { $0["id"] as! String } == (0..<8).map { "r\($0)" })
        passed += 1
        let unused = Wire()
        do {
            _ = try await client(unused).program(request(map([control(1), control(1)]))) { _, _ in }
            fatalError("Repeated control id sent")
        } catch VisionFailure.message { precondition(unused.requests.isEmpty) }
        passed += 1
        print("PASS \(passed - before) exact request body, bounds and no secure values")
    }

    private static func modes() async throws {
        for mode in VisionProviderMode.allCases where mode != .bambooed {
            let wire = Wire()
            do {
                _ = try await client(wire, mode: mode).program(request()) { _, _ in }
                fatalError("Program ran in \(mode)")
            } catch VisionFailure.notConfigured { precondition(wire.requests.isEmpty) }
            passed += 1
        }
        print("PASS programs are Bambooed only")
    }
}
