import Foundation

private func response(_ request: URLRequest, _ body: String, status: Int = 200) -> (Data, HTTPURLResponse) {
    (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}

private func envelope(_ action: String, quota: String = "null") -> String {
    #"{"model":"pandadive-v1","thought":"next","action":\#(action),"quota":\#(quota)}"#
}

@MainActor private final class SocketFixture: WebSocketTransport {
    var replies: [String]
    var sent: [URLSessionWebSocketTask.Message] = []
    var closed = false
    init(_ replies: [String]) { self.replies = replies }
    func open(_ request: URLRequest) throws {
        precondition(request.url?.absoluteString == "wss://bambooed.ai/v1/pandadive/stream")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { sent.append(message) }
    func receive() async throws -> Data {
        guard !replies.isEmpty else { throw URLError(.networkConnectionLost) }
        return Data(replies.removeFirst().utf8)
    }
    func close() { closed = true }
}

@main
@MainActor
private struct VisionClientTests {
    static var passed = 0

    static func main() async throws {
        try defaultMode()
        try await localActions()
        try await invalidActions()
        try await bambooed()
        try await handoff()
        try await streaming()
        try await batching()
        try await tools()
        try await appTools()
        try await healthAndErrors()
        try await callback()
        try await cancellation()
        try fileSecrets()
        passed += try await ProgramClientTests.run()
        print("VisionClientTests: \(passed) passed, 0 failed, 0 skipped, 0 filtered")
    }

    static func defaultMode() throws {
        precondition(VisionSettings().mode == .bambooed)
        precondition(VisionProviderMode.allCases.first == .bambooed)
        let saved = #"{"mode":"local","localURL":"http://127.0.0.1:8788","bambooedURL":"https://bambooed.ai"}"#
        let decoded = try JSONDecoder().decode(VisionSettings.self, from: Data(saved.utf8))
        precondition(decoded.mode == .local && decoded.bambooedEngine == .standard)
        let fast = VisionSettings(bambooedEngine: .superFast, harnessKind: .codex, harnessModel: "saved")
        let roundTrip = try JSONDecoder().decode(VisionSettings.self, from: JSONEncoder().encode(fast))
        precondition(!fast.superFast && !roundTrip.superFast)
        precondition(roundTrip == VisionSettings(bambooedEngine: .standard, harnessKind: .codex, harnessModel: "saved"))
        let suite = "VisionClientTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(VisionSettings.load(from: defaults).mode == .bambooed)
        fast.save(to: defaults)
        precondition(VisionSettings.load(from: defaults) == roundTrip)
        passed += 1
        print("PASS saved Super Fast profiles migrate to Standard and retain other settings")
        VisionSettings(mode: .local).save(to: defaults)
        precondition(VisionSettings.load(from: defaults).mode == .local)
        passed += 4
        print("PASS fresh installs default to Bambooed; saved Local stays Local")
    }

    static func step(_ client: any VisionClient, prior: Data? = nil) async throws -> VisionStepResult {
        let latest = VisionObservation(imageJPEG: Data([255, 1]), thumbnailJPEG: Data([2]),
                                       screenWidth: 1920, screenHeight: 1080, displayOriginX: -100, displayOriginY: 0,
                                       activeApp: "Safari", windowTitle: "Flights")
        return try await client.step(goal: "Look up a flight", latest: latest, priorJPEG: prior,
                                     history: (1...15).map(String.init), stepNumber: 16)
    }

    static func localActions() async throws {
        let flights = "https://www.google.com/travel/flights?q=SFO%20to%20NYC&hl=en"
        let actions: [(String, VisionAction)] = [
            (#"{"kind":"left_click","x":0,"y":1}"#, .leftClick(x: 0, y: 1)),
            (#"{"kind":"double_click","x":0.2,"y":0.3}"#, .doubleClick(x: 0.2, y: 0.3)),
            (#"{"kind":"right_click","x":0.8,"y":0.1}"#, .rightClick(x: 0.8, y: 0.1)),
            (#"{"kind":"drag","x":0.1,"y":0.2,"x2":1,"y2":0}"#, .drag(x: 0.1, y: 0.2, toX: 1, toY: 0)),
            (#"{"kind":"type","text":"café"}"#, .type(text: "café", submit: false)),
            (#"{"kind":"type","text":"fly","submit":true}"#, .type(text: "fly", submit: true)),
            (#"{"kind":"key","keys":["Command","L"]}"#, .key(keys: ["cmd", "l"])),
            (#"{"kind":"scroll","dy":-5000}"#, .scroll(x: nil, y: nil, dy: -2000)),
            (#"{"kind":"scroll","dy":2100,"x":0.1,"y":0.9}"#, .scroll(x: 0.1, y: 0.9, dy: 2000)),
            (#"{"kind":"open_url","url":"\#(flights)"}"#, .openURL(flights)),
            (#"{"kind":"open_app","name":"TextEdit"}"#, .openApp("TextEdit")),
            (#"{"kind":"wait","seconds":0}"#, .wait(seconds: 0.2)),
            (#"{"kind":"wait","seconds":12}"#, .wait(seconds: 12)),
            (#"{"kind":"wait","seconds":600}"#, .wait(seconds: 60)),
            (#"{"kind":"triple_click","x":0.4,"y":0.6}"#, .tripleClick(x: 0.4, y: 0.6)),
            (#"{"kind":"middle_click","x":0.1,"y":0.2}"#, .middleClick(x: 0.1, y: 0.2)),
            (#"{"kind":"move","x":0.3,"y":0.7}"#, .move(x: 0.3, y: 0.7)),
            (#"{"kind":"left_click","x":0.5,"y":0.5,"modifiers":["Command","Shift"]}"#,
             .leftClick(x: 0.5, y: 0.5, modifiers: ["cmd", "shift"])),
            (#"{"kind":"double_click","x":0.5,"y":0.5,"modifiers":["Option"]}"#,
             .doubleClick(x: 0.5, y: 0.5, modifiers: ["opt"])),
            (#"{"kind":"right_click","x":0.5,"y":0.5,"modifiers":["Control"]}"#,
             .rightClick(x: 0.5, y: 0.5, modifiers: ["ctrl"])),
            (#"{"kind":"triple_click","x":0.5,"y":0.5,"modifiers":[]}"#, .tripleClick(x: 0.5, y: 0.5)),
            (#"{"kind":"drag","x":0.1,"y":0.2,"x2":0.9,"y2":0.8,"path":[[0.5,0.2],[0.5,0.8]],"modifiers":["Shift"]}"#,
             .drag(x: 0.1, y: 0.2, toX: 0.9, toY: 0.8, path: [CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.5, y: 0.8)],
                   modifiers: ["shift"])),
            (#"{"kind":"scroll","dx":-300}"#, .scroll(x: nil, y: nil, dy: 0, dx: -300)),
            (#"{"kind":"scroll","dy":40,"dx":9000,"x":0.5,"y":0.5}"#, .scroll(x: 0.5, y: 0.5, dy: 40, dx: 2000)),
            (#"{"kind":"key","keys":["F5"]}"#, .key(keys: ["f5"])),
            (#"{"kind":"key","keys":["Shift","F12"]}"#, .key(keys: ["shift", "f12"])),
            (#"{"kind":"key","keys":["Delete"]}"#, .key(keys: ["forwarddelete"])),
            (#"{"kind":"key","keys":["Backspace"]}"#, .key(keys: ["backspace"])),
            (#"{"kind":"key","keys":["Command","Option","Control","Shift","/"]}"#, .key(keys: ["cmd", "opt", "ctrl", "shift", "/"])),
            (#"{"kind":"key","keys":["Command","`"]}"#, .key(keys: ["cmd", "`"])),
            (#"{"kind":"answer","text":"$321"}"#, .answer("$321")),
            (#"{"kind":"done","status":"success","text":"OK"}"#, .done(success: true, text: "OK")),
            (#"{"kind":"done","status":"failure","text":"No"}"#, .done(success: false, text: "No")),
            (#"{"kind":"click","x":1,"y":0}"#, .leftClick(x: 1, y: 0)),
            (#"{"kind":"wait","time":1.5}"#, .wait(seconds: 1.5)),
            (#"{"kind":"open_app","app":"Safari"}"#, .openApp("Safari"))
        ]
        let secrets = MemorySecretStore()
        try secrets.write("cloud-only", account: HTTPVisionClient.bambooedKeyAccount)
        for (action, expected) in actions {
            let client = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: secrets) { request in
                precondition(request.url?.absoluteString == "http://127.0.0.1:8788/v1/pandadive/step")
                precondition(request.httpMethod == "POST" && request.timeoutInterval == 60)
                precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(body["image_b64"] as? String == "/wE=" && body["prior_image_b64"] as? String == "Aw==")
                precondition(body["goal"] as? String == "Look up a flight" && body["step"] as? Int == 16)
                precondition(body["history"] as? [String] == (4...15).map(String.init))
                precondition(body["screen"] as? [String: Int] == ["width": 1920, "height": 1080])
                precondition(body["active_app"] as? String == "Safari" && body["window_title"] as? String == "Flights")
                precondition(body["max_actions"] == nil, "local mode never opts in to batches")
                return response(request, envelope(action))
            }
            let result = try await step(client, prior: Data([3]))
            precondition(result == VisionStepResult(model: "pandadive-v1", thought: "next", action: expected), action)
            passed += 1
        }
        print("PASS \(actions.count) local requests and action variants")
    }

    static func invalidActions() async throws {
        let long = String(repeating: "a", count: 4097)
        let invalid = [
            #"{"kind":"left_click","x":1.01,"y":0}"#,
            #"{"kind":"double_click","x":0,"y":-1}"#,
            #"{"kind":"right_click","x":true,"y":0}"#,
            #"{"kind":"left_click","x":1e999,"y":0}"#,
            #"{"kind":"left_click","x":0}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":1.2,"y2":0}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":0.5}"#,
            #"{"kind":"drag","x":-0.1,"y":0.2,"x2":0.5,"y2":0.5}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":"0.5","y2":0.5}"#,
            #"{"kind":"type","text":""}"#,
            #"{"kind":"type","text":"\#(long.prefix(1025))"}"#,
            #"{"kind":"type","text":"a","submit":1}"#,
            #"{"kind":"key","keys":["cmd","q"]}"#,
            #"{"kind":"key","keys":["Command","Option","esc"]}"#,
            #"{"kind":"key","keys":["Command","Option","Escape"]}"#,
            #"{"kind":"key","keys":["Command","Q"]}"#,
            #"{"kind":"key","keys":["Shift","Command","Q"]}"#,
            #"{"kind":"key","keys":["Control","Command","Q"]}"#,
            #"{"kind":"key","keys":["F13"]}"#,
            #"{"kind":"key","keys":["Hyper","a"]}"#,
            #"{"kind":"triple_click","x":1.5,"y":0}"#,
            #"{"kind":"triple_click","x":0.5}"#,
            #"{"kind":"middle_click","x":0.5,"y":-0.1}"#,
            #"{"kind":"move","x":"0.5","y":0.5}"#,
            #"{"kind":"left_click","x":0.5,"y":0.5,"modifiers":["Hyper"]}"#,
            #"{"kind":"left_click","x":0.5,"y":0.5,"modifiers":["Shift","shift"]}"#,
            #"{"kind":"left_click","x":0.5,"y":0.5,"modifiers":"Shift"}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":0.5,"y2":0.5,"path":[[0.5]]}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":0.5,"y2":0.5,"path":[[0.5,1.5]]}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":0.5,"y2":0.5,"path":\#(Array(repeating: [0.5, 0.5], count: 21))}"#,
            #"{"kind":"drag","x":0.1,"y":0.2,"x2":0.5,"y2":0.5,"modifiers":["Fn"]}"#,
            #"{"kind":"scroll"}"#,
            #"{"kind":"scroll","dy":0,"dx":0}"#,
            #"{"kind":"scroll","dx":1.5}"#,
            #"{"kind":"scroll","dy":0}"#,
            #"{"kind":"scroll","dy":0.3}"#,
            #"{"kind":"scroll","dy":2,"y":2}"#,
            #"{"kind":"scroll","dy":2,"x":"NaN"}"#,
            #"{"kind":"open_url","url":"file:///tmp/test"}"#,
            #"{"kind":"open_url","url":"http://example.com"}"#,
            #"{"kind":"open_url","url":"https://localhost/"}"#,
            #"{"kind":"open_url","url":"https://jack@example.com"}"#,
            #"{"kind":"open_app","name":"/Applications/App"}"#,
            #"{"kind":"open_app","name":"bad\nname"}"#,
            #"{"kind":"open_app","name":""}"#,
            #"{"kind":"open_app","name":"\#(long.prefix(121))"}"#,
            #"{"kind":"wait","seconds":"Infinity"}"#,
            #"{"kind":"answer","text":""}"#,
            #"{"kind":"answer","text":"\#(long)"}"#,
            #"{"kind":"done","status":true,"text":"OK"}"#,
            #"{"kind":"unknown"}"#
        ].map { envelope($0) } + ["not JSON", "{}", envelope(#"{"kind":"wait","seconds":1}"#, quota: "{}")]
        for body in invalid {
            let client = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: MemorySecretStore()) {
                response($0, body)
            }
            do {
                _ = try await step(client)
                fatalError("Accepted invalid response: \(body.prefix(100))")
            } catch VisionFailure.message { passed += 1 }
        }
        print("PASS \(invalid.count) malformed or unsafe responses rejected")
    }

    static func handoff() async throws {
        let before = passed
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let latest = VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data(), screenWidth: 10, screenHeight: 10,
                                       displayOriginX: 0, displayOriginY: 0, activeApp: "", windowTitle: "")
        let long = String(repeating: "x", count: 499)
        func send(_ wire: String, mode: VisionProviderMode = .bambooed) async throws -> VisionStepResult {
            let client = HTTPVisionClient(settings: VisionSettings(mode: mode), secrets: secrets) { request in
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                if mode == .bambooed {
                    precondition(body["handoff"] as? Bool == true)
                    precondition(body["user_notes"] as? [String] == ["two", "3", "4", "5", long + "🐼"])
                } else {
                    precondition(body["handoff"] == nil && body["user_notes"] == nil)
                }
                return response(request, envelope(wire))
            }
            return try await client.step(goal: "g", latest: latest, priorJPEG: nil, history: [], stepNumber: 1,
                                         toolOutput: nil, userNotes: ["one", " two ", "3", "4", "5", " ", long + "🐼!"])
        }

        let question = #"{"kind":"ask_user","question":"Where?","options":["Here","There"]}"#
        let handoff = #"{"kind":"hand_off","reason":"two_factor","message":"Enter your code in Safari."}"#
        let answer = #"{"kind":"answer","text":"OK"}"#
        let ask = try await send(question)
        precondition(ask.directive == .askUser(question: "Where?", options: ["Here", "There"]) && ask.action == nil)
        let pause = try await send(handoff)
        precondition(pause.directive == .handOff(reason: "two_factor", message: "Enter your code in Safari."))
        passed += 2
        let mixed = try HTTPVisionClient.decodeStep(Data(
            #"{"model":"m","thought":"","action":\#(answer),"actions":[\#(answer),\#(question)]}"#.utf8),
            allowHandoff: true)
        precondition(mixed.directive == ask.directive && mixed.actions == nil)
        passed += 1
        for mode in VisionProviderMode.allCases {
            let legacy = try await send(answer, mode: mode)
            precondition(legacy.action == .answer("OK"))
            passed += 1
        }
        let unicode = String(repeating: "🐼", count: 300)
        let open = try await send(#"{"kind":"ask_user","question":"\#(unicode)","options":[]}"#)
        precondition(open.directive == .askUser(question: unicode, options: []))
        passed += 1
        for invalid in [#"{"kind":"ask_user","question":" ","options":[]}"#,
                        #"{"kind":"ask_user","question":"?"}"#,
                        #"{"kind":"ask_user","question":"\#(long)","options":[]}"#,
                        #"{"kind":"ask_user","question":"?","options":["a","b","c","d","e"]}"#,
                        #"{"kind":"ask_user","question":"?","options":["\#(long)"]}"#,
                        #"{"kind":"hand_off","reason":"unknown","message":"test"}"#,
                        #"{"kind":"hand_off","reason":"login","message":"\#(long)"}"#] {
            do { _ = try await send(invalid); fatalError("Invalid user prompt accepted") }
            catch VisionFailure.message { passed += 1 }
        }
        do { _ = try await send(question, mode: .local); fatalError("Local prompt accepted") }
        catch VisionFailure.message { passed += 1 }
        print("PASS \(passed - before) handoff actions, note limits, mode isolation and legacy replies")
    }

    static func streaming() async throws {
        let settings = VisionSettings(bambooedEngine: .superFast)
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let http = HTTPVisionClient(settings: settings, secrets: secrets) { request in
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(body["mode"] == nil && body["session_id"] == nil)
            precondition(body["handoff"] as? Bool == true && body["tools"] as? Bool == true)
            return response(request, envelope(#"{"kind":"answer","text":"fallback"}"#))
        }
        let ack = #"{"type":"goal_ack","id":1}"#
        let quota = """
        {"plan":"pro","monthly_limit":6000,"monthly_used":0,"monthly_remaining":6000,
        "fast":{"available":true,"metered":false,"monthly_limit":10000,"monthly_used":0,
        "monthly_remaining":10000,"rpm_limit":60,"max_steps_per_task":120,"price_per_step_usd":0.008,"gpu_cap_reached":false}}
        """
        let reply = #"{"type":"step","id":2,"thought":"ok","action":{"kind":"answer","text":"live"},"quota":\#(quota)}"#
        let ws = SocketFixture([ack, #"{"type":"telemetry"}"#, #"{"type":"step","id":99}"#, reply])
        let client = StreamVisionClient(settings: settings, secrets: secrets, httpFallback: http, transport: ws)
        let goal = "Look up a flight"
        await client.beginRun(goal: goal)
        await client.pushLiveFrame(Data([255, 1]), width: 1920, height: 1080)
        let result = try await step(client)
        precondition(result.action == .answer("live") && result.thought == "ok")
        precondition(result.quota?.summaryLine(for: .superFast) == "pro · 10,000 Super Fast steps left this month")
        precondition(result.quota?.fast?.maxStepsPerTask == 120 && result.quota?.fast?.pricePerStepUSD == 0.008)
        precondition(result.quota?.fast?.rpmLimit == 60 && result.quota?.fast?.monthlyLimit == 10000)
        guard ws.sent.count == 3, case .string(let start) = ws.sent[0], case .data(let packet) = ws.sent[1],
              case .string(let request) = ws.sent[2] else { fatalError("Expected one frame between RPCs") }
        let begin = try JSONSerialization.jsonObject(with: Data(start.utf8)) as! [String: Any]
        let rpc = try JSONSerialization.jsonObject(with: Data(request.utf8)) as! [String: Any]
        precondition(begin["type"] as? String == "set_goal" && begin["goal"] as? String == goal && begin["id"] as? Int == 1)
        precondition(rpc["type"] as? String == "step_now" && rpc["active_app"] as? String == "Safari")
        precondition(rpc["window_title"] as? String == "Flights" && rpc["id"] as? Int == 2)
        func header(_ packet: Data, _ magic: String, _ payload: Data) throws -> [String: Any] {
            precondition(packet.prefix(4) == Data(magic.utf8))
            let end = 8 + packet[4..<8].reduce(0) { $0 * 256 + Int($1) }
            precondition(packet.dropFirst(end) == payload)
            return try JSONSerialization.jsonObject(with: packet[8..<end]) as! [String: Any]
        }
        let video = try header(packet, "PDV3", Data([255, 1]))
        precondition(video["codec"] as? String == "jpeg" && video["frame_id"] as? Int == 1 && video["t_ms"] is Int)
        precondition(video["w"] as? Int == 1920 && video["h"] as? Int == 1080)
        let pcm = Data([1, 0, 255, 255])
        let audio = try header(StreamPacket.audio(pcm), "PDA3", pcm)
        precondition(audio["final"] as? Bool == false)
        precondition(audio["rate"] as? Int == 16000 && audio["channels"] as? Int == 1)
        precondition(audio["format"] as? String == "s16le" && audio["samples"] as? Int == 2)
        // Drop during a step, then stay on HTTP for the remainder of the run.
        let retry = try await step(client)
        precondition(retry.action == .answer("fallback") && ws.closed)
        _ = try await step(client)
        await client.endRun()
        let offline = StreamVisionClient(settings: settings, secrets: secrets, httpFallback: http)
        await offline.beginRun(goal: goal)
        _ = try await step(offline)
        await offline.endRun()
        let failedOpen = SocketFixture([])
        let unavailable = StreamVisionClient(settings: settings, secrets: secrets, httpFallback: http, transport: failedOpen)
        await unavailable.beginRun(goal: goal)
        let recovered = try await step(unavailable)
        precondition(failedOpen.closed && recovered.action == .answer("fallback"))
        await unavailable.endRun()
        let cases: [(String, VisionFailure)] = [
            (#""status":429"#, .quotaExceeded("stop")), (#""status":402"#, .paymentRequired("stop")),
            (#""code":"auth_required""#, .authRequired("stop"))]
        for (field, expected) in cases {
            let socket = SocketFixture([ack, #"{"type":"error","id":2,"message":"stop",\#(field)}"#])
            let denied = StreamVisionClient(settings: settings, secrets: secrets, httpFallback: http, transport: socket)
            await denied.beginRun(goal: goal)
            do { _ = try await step(denied); fatalError("Denied step accepted") }
            catch let failure as VisionFailure { precondition(failure == expected) }
            await denied.endRun()
            precondition(socket.closed)
        }
        passed += 1
        print("PASS legacy stream packets, quota, RPC matching, denial and standard HTTP fallback")
    }

    static func bambooed() async throws {
        let before = passed
        let settings = VisionSettings(mode: .bambooed)
        let secrets = MemorySecretStore()
        let quota = """
        {"plan":"pro","monthly_limit":2000,"monthly_used":150,"monthly_remaining":1850,
         "starter_steps_remaining":12,"daily_limit":200,"daily_used":9,"daily_remaining":191,"metered":true,"credits_usd":2.5,"gpu_cap_reached":true}
        """
        let expected = VisionQuota(plan: "pro", monthlyLimit: 2000, monthlyUsed: 150, monthlyRemaining: 1850,
                                   dailyLimit: 200, dailyUsed: 9, dailyRemaining: 191,
                                   metered: true, creditsUSD: 2.5, gpuCapReached: true, starterStepsRemaining: 12)
        let client = HTTPVisionClient(settings: settings, secrets: secrets) { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
            if request.url?.absoluteString == "https://bambooed.ai/v1/pandadive/quota" {
                precondition(request.httpMethod == "GET" && request.httpBody == nil)
                return response(request, quota)
            }
            precondition(request.url?.absoluteString == "https://bambooed.ai/v1/pandadive/step")
            precondition(request.httpMethod == "POST")
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            precondition(body["prior_image_b64"] == nil && body["mode"] == nil && body["session_id"] == nil)
            return response(request, envelope(#"{"kind":"answer","text":"OK"}"#, quota: quota))
        }
        for key in [nil, "", " ", "bad\r\nkey"] {
            if let key { try secrets.write(key, account: "bambooed-api-key") }
            do {
                _ = try await step(client)
                fatalError("Invalid key accepted")
            } catch let failure as VisionFailure {
                precondition(failure == .authRequired("Sign in with Bambooed in Settings to use the cloud model."))
                passed += 1
            }
        }
        try secrets.write("test-key", account: "bambooed-api-key")
        let result = try await step(client)
        precondition(result.quota == expected && result.action == .answer("OK"))
        passed += 1
        let fetched = try await client.fetchQuota()
        precondition(fetched == expected)
        passed += 1
        let noDaily = try JSONDecoder().decode(VisionQuota.self, from: Data("""
        {"plan":"pro","monthly_limit":2000,"monthly_used":150,"monthly_remaining":1850}
        """.utf8))
        precondition(noDaily.starterStepsRemaining == nil && noDaily.fast == nil && noDaily.dailyRemaining == nil && noDaily.monthlyRemaining == 1850)
        precondition(noDaily.summaryLine == "pro · 1850 steps left this month")
        precondition(!noDaily.summaryLine.contains("today"))
        passed += 1
        let cases: [(Int, VisionFailure)] = [
            (401, .authRequired("denied")), (402, .paymentRequired("denied")),
            (429, .quotaExceeded("denied")), (500, .network("denied")), (503, .network("denied"))
        ]
        let dev = VisionSettings(mode: .bambooed, bambooedURL: "http://127.0.0.1:3000/")
        for (code, expectedError) in cases {
            let rejected = HTTPVisionClient(settings: dev, secrets: secrets) { request in
                precondition(request.url?.absoluteString == "http://127.0.0.1:3000/v1/pandadive/step")
                precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
                let body = code == 503 ? #"{"error":"denied"}"# : #"{"error":{"message":"denied"}}"#
                return response(request, body, status: code)
            }
            do {
                _ = try await step(rejected)
                fatalError("Expected HTTP failure")
            } catch let failure as VisionFailure {
                precondition(failure == expectedError)
                passed += 1
            }
        }
        print("PASS \(passed - before) Bambooed authorization, quota and HTTP errors")
    }

    static func batching() async throws {
        let before = passed
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        func client(_ reply: String, warmFails: Bool = false,
                    seen: @escaping @Sendable (URLRequest) -> Void = { _ in }) -> HTTPVisionClient {
            HTTPVisionClient(settings: VisionSettings(mode: .bambooed), secrets: secrets) { request in
                seen(request)
                if request.url?.path == "/healthz" {
                    if warmFails { throw URLError(.notConnectedToInternet) }
                    return response(request, #"{"ok":true}"#)
                }
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                precondition(body["max_actions"] as? Int == 3, "Bambooed requests opt in to 3-action batches")
                precondition(body["actions_v2"] as? Bool == true, "Bambooed requests opt in to the v2 action kinds")
                return response(request, reply)
            }
        }
        let click = #"{"kind":"left_click","x":0.5,"y":0.25}"#
        let type = #"{"kind":"type","text":"pandas","submit":true}"#
        let head = #"{"model":"m","thought":"t","action":\#(click)"#

        // A valid batch decodes in order, unknown fields are ignored.
        var result = try await step(client(head + #","actions":[\#(click),\#(type)],"future":{"x":1}}"#))
        precondition(result.action == .leftClick(x: 0.5, y: 0.25))
        precondition(result.actions == [.leftClick(x: 0.5, y: 0.25), .type(text: "pandas", submit: true)])
        passed += 1
        // Old servers: no actions (and no quota) field.
        result = try await step(client(head + "}"))
        precondition(result.actions == nil && result.quota == nil && result.action == .leftClick(x: 0.5, y: 0.25))
        passed += 1
        // Malformed, empty, too long, or with one invalid entry: the batch is dropped, the single action stays.
        let bad = [#""click""#, "null", "[]", "[\(click),\(click),\(click),\(click)]",
                   #"[\#(click),{"kind":"teleport"}]"#, #"[\#(click),{"kind":"left_click","x":2,"y":0}]"#, "{}"]
        for actions in bad {
            result = try await step(client(head + #","actions":\#(actions)}"#))
            precondition(result.actions == nil && result.action == .leftClick(x: 0.5, y: 0.25), actions)
            passed += 1
        }
        for prompt in [#"{"kind":"ask_user","question":"Which?","options":[]}"#,
                       #"{"kind":"hand_off","reason":"payment","message":"Take over"}"#,
                       #"{"kind":"ask_user"}"#, #"{"kind":"hand_off"}"#] {
            for actions in ["[\(click),\(type),\(click),\(prompt)]", "[null,\(prompt)]",
                            "[\(prompt),{}]", prompt] {
                do {
                    _ = try await step(client(head + #","actions":\#(actions)}"#))
                    fatalError("Unsafe fallback to click for \(actions)")
                } catch is VisionFailure { passed += 1 }
            }
        }
        // An invalid single action still fails even if the batch is valid.
        do {
            _ = try await step(client(#"{"model":"m","thought":"t","action":{"kind":"x"},"actions":[\#(click)]}"#))
            fatalError("Invalid single action accepted")
        } catch let failure as VisionFailure {
            precondition(failure == .message("The vision model returned an invalid step or an unsupported action."))
            passed += 1
        }
        // The server's invalid-reply fallback is a 0.2 s wait; the client keeps it at 0.2 s.
        result = try await step(client(#"{"model":"m","thought":"unsupported","action":{"kind":"wait","seconds":0.2}}"#))
        precondition(result.action == .wait(seconds: 0.2))
        passed += 1

        // Warm-up: one unauthenticated GET /healthz; failures are swallowed; other modes do nothing.
        final class Seen: @unchecked Sendable { var requests: [URLRequest] = [] }
        let seen = Seen()
        await client("{}", seen: { seen.requests.append($0) }).warmUp()
        precondition(seen.requests.count == 1)
        let warm = seen.requests[0]
        precondition(warm.url?.absoluteString == "https://bambooed.ai/healthz" && warm.httpMethod == "GET")
        precondition(warm.value(forHTTPHeaderField: "Authorization") == nil && warm.httpBody == nil)
        passed += 1
        await client("{}", warmFails: true).warmUp()
        passed += 1
        let local = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: secrets) { _ in fatalError("local warm-up") }
        await local.warmUp()
        let broken = HTTPVisionClient(settings: VisionSettings(mode: .bambooed, bambooedURL: "ftp://x"), secrets: secrets) { _ in
            fatalError("invalid URL warm-up")
        }
        await broken.warmUp()
        passed += 1
        print("PASS \(passed - before) batch decoding, max_actions opt-in and warm-up")
    }

    static func appTools() async throws {
        let before = passed
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        let offer = ["name": "mail_search", "summary": "Find email", "args": "query"]
        let wire = #"{"kind":"app_tool","name":"mail_search","arguments":{"query":"invoice"}}"#
        let click = #"{"kind":"click","x":0.5,"y":0.5}"#
        for mode in [VisionProviderMode.bambooed, .local] {
            let client = HTTPVisionClient(settings: VisionSettings(mode: mode), secrets: secrets) { request in
                // Foundation does not guarantee object key order. Compare every byte after sorting keys.
                var expected: [String: Any] = [
                    "goal": "Look up a flight", "image_b64": "/wE=", "history": (4...15).map(String.init),
                    "step": 16, "screen": ["width": 1920, "height": 1080],
                    "active_app": "Safari", "window_title": "Flights"
                ]
                if mode == .bambooed {
                    expected.merge(["handoff": true, "user_notes": [String](), "max_actions": 3,
                                    "tools": true, "actions_v2": true]) { _, new in new }
                }
                let body = try JSONSerialization.jsonObject(with: request.httpBody!)
                let bytes = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
                let legacy = try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys)
                precondition(bytes == legacy)
                return response(request, envelope(wire))
            }
            if mode == .local { client.appTools = [offer] }
            do { _ = try await step(client); fatalError("Unadvertised app tool ran") }
            catch VisionFailure.message { passed += 1 }
        }
        func decode(_ action: String, batch: [String]? = nil) throws -> VisionStepResult {
            let actions = batch.map { #","actions":[\#($0.joined(separator: ","))]"# } ?? ""
            let body = #"{"model":"m","thought":"","action":\#(action)\#(actions)}"#
            return try HTTPVisionClient.decodeStep(Data(body.utf8), appNames: ["mail_search"])
        }
        let accepted = try decode(click, batch: [click, wire])
        let search = VisionAction.appTool(name: "mail_search", arguments: Data(#"{"query":"invoice"}"#.utf8))
        precondition(accepted.actions == [.leftClick(x: 0.5, y: 0.5), search])
        passed += 1
        let max = String(repeating: "🐼", count: 2046)
        func app(_ args: String) -> String { #"{"kind":"app_tool","name":"mail_search","arguments":\#(args)}"# }
        _ = try decode(app(#"{"q":"\#(max)"}"#))
        _ = try decode(app(#"{"q":[false,0.5,{"nested":true}]}"#))
        passed += 2
        for invalid in [wire.replacingOccurrences(of: "mail_search", with: "computer_use"),
                        app("[]"), app("null"), app(#"{"q":[null]}"#), app(#"{"q":"\#(max)x"}"#),
                        #"{"kind":"app_tool","name":"mail_search"}"#] {
            do { _ = try decode(invalid); fatalError("Malformed app tool accepted") }
            catch VisionFailure.message { passed += 1 }
            do { _ = try decode(click, batch: [click, invalid]); fatalError("Malformed app tool batch accepted") }
            catch VisionFailure.message { passed += 1 }
        }
        do { _ = try decode(wire, batch: [wire, click]); fatalError("Action after app tool") }
        catch VisionFailure.message { passed += 1 }
        print("PASS \(passed - before) app tool wire checks, legacy bodies, Local isolation, argument bounds and batches")
    }

    static func tools() async throws {
        let before = passed
        let secrets = MemorySecretStore()
        try secrets.write("test-key", account: HTTPVisionClient.bambooedKeyAccount)
        final class Bodies: @unchecked Sendable { var all: [[String: Any]] = [] }
        func client(_ mode: VisionProviderMode, _ reply: String, bodies: Bodies = Bodies()) -> HTTPVisionClient {
            HTTPVisionClient(settings: VisionSettings(mode: mode), secrets: secrets) { request in
                bodies.all.append(try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])
                return response(request, reply)
            }
        }
        let latest = VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data([2]), screenWidth: 10, screenHeight: 10,
                                       displayOriginX: 0, displayOriginY: 0, activeApp: "", windowTitle: "")
        func step(_ client: any VisionClient, _ output: VisionToolOutput? = nil) async throws -> VisionStepResult {
            try await client.step(goal: "g", latest: latest, priorJPEG: nil, history: [], stepNumber: 1, toolOutput: output, userNotes: [])
        }
        let click = envelope(#"{"kind":"left_click","x":0.5,"y":0.25}"#)

        // Bambooed opts in with tools:true; tool_output only when given, output capped at 8000 chars.
        let bodies = Bodies()
        let bambooed = client(.bambooed, click, bodies: bodies)
        _ = try await step(bambooed)
        let long = String(repeating: "é", count: 9000)
        _ = try await step(bambooed, VisionToolOutput(kind: "shell", result: SystemToolResult(ok: false, output: long)))
        precondition(bodies.all.count == 2 && bodies.all.allSatisfy { $0["tools"] as? Bool == true })
        precondition(bodies.all[0]["tool_output"] == nil)
        let sent = bodies.all[1]["tool_output"] as! [String: Any]
        precondition(sent["kind"] as? String == "shell" && sent["ok"] as? Bool == false)
        precondition((sent["output"] as? String) == String(repeating: "é", count: 8000))
        passed += 1
        let accented = String(repeating: "e\u{301}", count: 5000)
        _ = try await step(bambooed, VisionToolOutput(kind: "shell", result: .init(ok: true, output: accented)))
        let output = bodies.all[2]["tool_output"] as! [String: Any]
        precondition((output["output"] as! String).unicodeScalars.count == 8000)
        passed += 1
        do {
            _ = try await bambooed.step(goal: accented, latest: latest, priorJPEG: nil, history: [], stepNumber: 1)
            fatalError("Never send an over-limit goal or silently truncate user instructions")
        } catch is VisionFailure {
            precondition(bodies.all.count == 3)
            passed += 1
        }
        // Local mode: no tools field and no tool_output, even when one is passed.
        let localBodies = Bodies()
        _ = try await step(client(.local, click, bodies: localBodies),
                           VisionToolOutput(kind: "shell", result: SystemToolResult(ok: true, output: "x")))
        precondition(localBodies.all[0]["tools"] == nil && localBodies.all[0]["tool_output"] == nil)
        passed += 1

        // Bambooed sends the last 10 turns (each side cut to 2000 chars) on every step; Local sends none.
        let padding = String(repeating: "x", count: 2500)
        let turns = (1...12).map {
            ConversationTurn(id: $0, time: "t", mode: "bambooed", user: "u\($0)" + padding, assistant: "a\($0)",
                             status: $0 == 12 ? .failed : .ok, tools: ["Search History ✓"])
        }
        let talking = Bodies()
        let withChat = client(.bambooed, click, bodies: talking)
        withChat.conversation = turns
        _ = try await step(withChat)
        _ = try await step(withChat, VisionToolOutput(kind: "conversation_history", result: SystemToolResult(ok: true, output: "#1")))
        for body in talking.all {
            let sentTurns = body["conversation"] as! [[String: Any]]
            precondition(sentTurns.map { $0["id"] as! Int } == Array(3...12))
            precondition(sentTurns.allSatisfy { Set($0.keys) == ["id", "user", "assistant", "status"] })
            precondition(sentTurns.allSatisfy { ($0["user"] as! String).count == 2000 })
            precondition(sentTurns[0]["assistant"] as? String == "a3" && sentTurns[9]["status"] as? String == "failed")
        }
        precondition((talking.all[1]["tool_output"] as? [String: Any])?["kind"] as? String == "conversation_history")
        precondition(bodies.all.allSatisfy { $0["conversation"] == nil }) // no turns, no field
        let localChat = Bodies()
        let local = client(.local, click, bodies: localChat)
        local.conversation = turns
        _ = try await step(local)
        precondition(localChat.all[0]["conversation"] == nil)
        passed += 1

        // Every tool kind decodes with its fields; unknown fields are ignored.
        let kinds: [(String, SystemToolCall)] = [
            (#"{"kind":"shell","command":"ls ~/Desktop","timeout":30,"future":[1]}"#,
             SystemToolCall(kind: "shell", command: "ls ~/Desktop", timeout: 30)),
            (#"{"kind":"applescript","script":"beep"}"#, SystemToolCall(kind: "applescript", script: "beep")),
            (#"{"kind":"read_file","path":"~/a.txt","offset":2,"limit":10}"#,
             SystemToolCall(kind: "read_file", path: "~/a.txt", offset: 2, limit: 10)),
            (#"{"kind":"write_file","path":"~/a.txt","content":"hi"}"#,
             SystemToolCall(kind: "write_file", path: "~/a.txt", content: "hi")),
            (#"{"kind":"edit_file","path":"~/a.txt","old":"a","new":"b","replace_all":true}"#,
             SystemToolCall(kind: "edit_file", path: "~/a.txt", old: "a", new: "b", replace_all: true)),
            (#"{"kind":"glob","pattern":"*.md","path":"~"}"#, SystemToolCall(kind: "glob", path: "~", pattern: "*.md")),
            (#"{"kind":"grep","pattern":"todo"}"#, SystemToolCall(kind: "grep", pattern: "todo")),
            (#"{"kind":"list_dir","path":"~/Desktop"}"#, SystemToolCall(kind: "list_dir", path: "~/Desktop")),
            (#"{"kind":"web_fetch","url":"https://example.com"}"#,
             SystemToolCall(kind: "web_fetch", url: "https://example.com")),
            (#"{"kind":"conversation_history","query":"flights","before":7,"limit":10}"#,
             SystemToolCall(kind: "conversation_history", limit: 10, query: "flights", before: 7))
        ]
        precondition(Set(kinds.map(\.1.kind)) == SystemTools.kinds)
        for (wire, call) in kinds {
            let result = try await step(client(.bambooed, envelope(wire)))
            precondition(result.action == .tool(call), wire)
            passed += 1
        }
        // A tool decodes inside a batch; a wrong-typed tool field drops the batch like any invalid action.
        let shell = #"{"kind":"shell","command":"pwd"}"#
        var result = try await step(client(.bambooed, #"{"model":"m","thought":"t","action":\#(shell),"actions":[\#(shell)]}"#))
        precondition(result.actions == [.tool(SystemToolCall(kind: "shell", command: "pwd"))])
        result = try await step(client(.bambooed,
            #"{"model":"m","thought":"t","action":\#(shell),"actions":[{"kind":"shell","command":1}]}"#))
        precondition(result.actions == nil && result.action == .tool(SystemToolCall(kind: "shell", command: "pwd")))
        passed += 1
        for bad in [#"{"kind":"shell","timeout":"30"}"#, #"{"kind":"rm_rf","path":"~"}"#] {
            do {
                _ = try await step(client(.bambooed, envelope(bad)))
                fatalError("Invalid tool action accepted: \(bad)")
            } catch let failure as VisionFailure {
                precondition(failure == .message("The vision model returned an invalid step or an unsupported action."))
                passed += 1
            }
        }
        print("PASS \(passed - before) tools opt-in, tool_output and tool decoding")
    }

    static func healthAndErrors() async throws {
        let before = passed
        let secrets = MemorySecretStore()
        for field in ["mode", "device"] {
            let health = HTTPVisionClient(settings: VisionSettings(mode: .bambooed), secrets: secrets) { request in
                precondition(request.url?.absoluteString == "http://127.0.0.1:8788/healthz")
                precondition(request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == nil)
                return response(request, #"{"ok":true,"model":"pandadive-v1","\#(field)":"mps"}"#)
            }
            let summary = await health.checkHealth()
            precondition(summary == .success("pandadive-v1 · mps"))
            passed += 1
        }
        for mode in VisionProviderMode.allCases {
            let bad = VisionSettings(mode: mode, localURL: "http://example.com", bambooedURL: "file:///foo")
            let client = HTTPVisionClient(settings: bad, secrets: secrets) { _ in fatalError("Invalid URL sent") }
            do {
                _ = try await step(client)
                fatalError("Expected invalid URL")
            } catch VisionFailure.notConfigured { passed += 1 }
        }
        let remote = VisionSettings(mode: .local, localURL: "https://example.com")
        let unsafe = HTTPVisionClient(settings: remote, secrets: secrets) { _ in fatalError("Local data left the Mac") }
        do {
            _ = try await step(unsafe)
            fatalError("Expected a loopback-only Local URL")
        } catch VisionFailure.notConfigured { passed += 1 }
        for code in [URLError.cannotConnectToHost, .notConnectedToInternet] {
            let offline = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: secrets) { _ in throw URLError(code) }
            let health = await offline.checkHealth()
            precondition(health == .failure(.notConfigured("Local PandaDive model is not running at http://127.0.0.1:8788. Run ./PandaDive/setup-local-model.sh or switch to Bambooed in Settings.")))
            passed += 1
        }
        let malformed = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: secrets) { response($0, "{}") }
        guard case .failure(.network) = await malformed.checkHealth() else { fatalError("Invalid health accepted") }
        passed += 1
        try secrets.write("test", account: HTTPVisionClient.bambooedKeyAccount)
        do {
            _ = try await malformed.fetchQuota()
            fatalError("Invalid quota accepted")
        } catch VisionFailure.network { passed += 1 }
        let cancelled = HTTPVisionClient(settings: VisionSettings(mode: .local), secrets: secrets) { _ in throw URLError(.cancelled) }
        do {
            _ = try await step(cancelled)
            fatalError("Cancellation ignored")
        } catch is CancellationError { passed += 1 }
        print("PASS \(passed - before) health, configuration, offline and cancellation cases")
    }

    static func callback() async throws {
        let before = passed
        let (urls, opened) = AsyncStream<URL>.makeStream()
        let connector = BambooedConnect { url in opened.yield(url); return true }
        let signIn = Task {
            defer { opened.finish() }
            return try await connector.connect(bambooedURL: VisionSettings.defaultBambooedURL)
        }
        defer { connector.cancel() }
        var iterator = urls.makeAsyncIterator()
        guard let url = await iterator.next(), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, items.count == 3,
              let state = items.first(where: { $0.name == "state" })?.value,
              let port = items.first(where: { $0.name == "port" })?.value.flatMap(UInt16.init) else {
            fatalError("No valid sign-in URL")
        }
        precondition(url.scheme == "https" && url.host == "bambooed.ai" && url.path == "/connect")
        precondition(items.contains(URLQueryItem(name: "client", value: "pandadive")))
        precondition(port >= 1024 && state.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil)
        passed += 1

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let base = "http://127.0.0.1:\(port)/bambooed/callback?"
        let wrong = (state.first == "a" ? "b" : "a") + state.dropFirst()
        for query in ["state=\(wrong)&key=fake", "key=fake", "state=\(state)&key=", "state=\(state)&key=a&key=b"] {
            let (data, http) = try await session.data(from: URL(string: base + query)!)
            precondition((http as? HTTPURLResponse)?.statusCode == 400)
            precondition(!String(decoding: data, as: UTF8.self).contains(state))
            passed += 1
        }
        let callback = URL(string: base + "state=\(state)&key=test%2Bkey%3D")!
        let (data, http) = try await session.data(from: callback)
        precondition((http as? HTTPURLResponse)?.statusCode == 200)
        precondition(String(decoding: data, as: UTF8.self).contains("PandaDive is connected to Bambooed. You can close this tab."))
        let key = try await signIn.value
        precondition(key == "test+key=")
        passed += 1
        do {
            _ = try await session.data(from: callback)
            fatalError("Listener still responding after sign-in")
        } catch let error as URLError {
            precondition(error.code == .cannotConnectToHost)
            passed += 1
        }
        print("PASS \(passed - before) real loopback sign-in, rejected callbacks and listener shutdown")
    }

    static func cancellation() async throws {
        let before = passed
        let base = VisionSettings.defaultBambooedURL
        for explicit in [true, false] {
            let (urls, opened) = AsyncStream<URL>.makeStream()
            let connector = BambooedConnect { url in opened.yield(url); return true }
            let signIn = Task {
                defer { opened.finish() }
                return try await connector.connect(bambooedURL: base)
            }
            var iterator = urls.makeAsyncIterator()
            guard await iterator.next() != nil else { fatalError("No browser request") }
            if explicit { connector.cancel() } else { signIn.cancel() }
            do {
                _ = try await signIn.value
                fatalError("Unexpected sign-in")
            } catch is CancellationError { passed += 1 }
            connector.cancel()
        }
        let timed = BambooedConnect(timeout: 0) { _ in true }
        do {
            _ = try await timed.connect(bambooedURL: base)
            fatalError("Expected timeout")
        } catch VisionFailure.message(let detail) {
            precondition(detail.contains("timed out"))
            passed += 1
        }
        let refused = BambooedConnect { _ in false }
        do {
            _ = try await refused.connect(bambooedURL: base)
            fatalError("Expected browser failure")
        } catch VisionFailure.message(let detail) {
            precondition(detail.contains("browser"))
            passed += 1
        }
        print("PASS \(passed - before) sign-in cancellation, timeout and browser failure cases")
    }

    static func fileSecrets() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("pd-secrets-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let dir = root.appendingPathComponent("PandaDive")
        let store = FileSecretStore(directory: dir)
        let empty = try store.read(account: "a")
        precondition(empty == nil)
        try store.delete(account: "missing")
        try store.write("one", account: "a")
        try store.write("two", account: "b")
        try store.write("uno", account: "a")
        let reopened = try FileSecretStore(directory: dir).read(account: "a")
        let other = try store.read(account: "b")
        precondition(reopened == "uno" && other == "two")
        let fileMode = try manager.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        let dirMode = try manager.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        precondition(fileMode == 0o600 && dirMode == 0o700)
        try store.delete(account: "a")
        try store.delete(account: "a")
        let deleted = try store.read(account: "a")
        let kept = try store.read(account: "b")
        precondition(deleted == nil && kept == "two")
        try Data("{not json".utf8).write(to: store.fileURL)
        let corrupt = try store.read(account: "b")
        precondition(corrupt == nil)
        try store.write("fresh", account: "b")
        let fresh = try store.read(account: "b")
        let files = try manager.contentsOfDirectory(atPath: dir.path)
        precondition(fresh == "fresh" && files == ["secrets.json"])
        passed += 1
    }
}
