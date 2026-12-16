import Foundation
import CoreGraphics
import CoreText
import ImageIO
import Darwin

@main
@MainActor
private struct HarnessClientTests {
    static var passed = 0
    static let fm = FileManager.default
    static let jpeg = Data((0...255).map(UInt8.init))

    static func main() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        try settings()
        try discovery(root)
        ocr()
        try actions()
        try await injected()
        try await acp(root, kind: .dsh, vision: true)
        try await acp(root, kind: .dsh, vision: false)
        try await acp(root, kind: .kimi, vision: true)
        try await oneShots(root)
        try await cancellation(root)
        try await timeout(root)
        print("HarnessClientTests: \(passed) passed, 0 failed, 0 skipped, 0 filtered")
    }

    static func settings() throws {
        let old = #"{"mode":"bambooed","localURL":"http://localhost:9000","bambooedURL":"https://custom.com"}"#
        let decoded = try JSONDecoder().decode(VisionSettings.self, from: Data(old.utf8))
        precondition(decoded == VisionSettings(mode: .bambooed, localURL: "http://localhost:9000",
                                               bambooedURL: "https://custom.com", harnessKind: .dsh, harnessModel: ""))
        let suite = "HarnessTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let value = VisionSettings(mode: .harness, harnessKind: .claude, harnessModel: "custom")
        value.save(to: defaults)
        precondition(VisionSettings.load(from: defaults) == value)
        passed += 2
        print("PASS legacy settings and harness save/load")
    }

    static func discovery(_ root: URL) throws {
        let mock = HarnessDiscovery(searchDirectories: ["/first", "/second"]) {
            ["/first/dsh", "/second/dsh", "/second/kimi"].contains($0)
        }
        let statuses = mock.discover()
        precondition(statuses.count == 7 && statuses.filter(\.installed).map(\.kind) == [.dsh, .kimi])
        precondition(mock.status(for: .dsh).executablePath == "/first/dsh")
        precondition(mock.status(for: .kimi).executablePath == "/second/kimi")
        let nvm = root.appendingPathComponent(".nvm/versions/node")
        for version in ["v9.9.0", "v22.9.0", "v22.11.0"] {
            let bin = nvm.appendingPathComponent(version + "/bin")
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)
            try install(bin, .codex, "pass")
        }
        let directories = HarnessDiscovery.standardDirectories(home: root.path, path: "/bin:/usr/bin:/bin:.:")
        precondition(Array(directories.prefix(2)) == ["/bin", "/usr/bin"])
        precondition(!directories.contains(".") && directories.filter { $0 == "/bin" }.count == 1)
        for suffix in [".hermes/node/bin", ".kimi-code/bin", ".opencode/bin", ".local/bin"] {
            precondition(directories.contains(root.path + "/" + suffix))
        }
        let actual = HarnessDiscovery(searchDirectories: directories.filter { $0.hasPrefix(root.path) })
        precondition(actual.status(for: .codex).executablePath == nvm.path + "/v22.11.0/bin/codex")
        passed += 2
        print("PASS injected discovery and numeric NVM precedence")
    }

    static func ocr() {
        let context = CGContext(data: nil, width: 1400, height: 900, bitsPerComponent: 8, bytesPerRow: 5600,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1400, height: 900))
        context.setFillColor(gray: 0, alpha: 1)
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 72, nil)
        for (word, point) in [("Search", CGPoint(x: 100, y: 750)), ("Submit", CGPoint(x: 960, y: 100))] {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: word, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]))
            context.textPosition = point
            CTLineDraw(line, context)
        }
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let items = ScreenOCR.recognize(data as Data)
        precondition(items.contains { $0.text == "Search" && $0.x < 500 && $0.y < 500 }, "\(items)")
        precondition(items.contains { $0.text == "Submit" && $0.x > 500 && $0.y > 500 }, "\(items)")
        precondition(ScreenOCR.recognize(Data()).isEmpty)
        passed += 3
        print("PASS Vision OCR top-left Search, bottom-right Submit and empty data")
    }

    static func actions() throws {
        let tool = """
        Action: Select city
        <tool_call>
        {"name":"computer_use","arguments":{"action":"left_click","coordinate":[500,250]}}
        </tool_call>
        """
        let flights = "https://www.google.com/travel/flights?q=SFO%20to%20NYC&hl=en"
        let valid: [(String, VisionAction)] = [
            (tool, .leftClick(x: 0.5, y: 0.25)),
            ("```json\n" + #"{"name":"computer_use","arguments":{"kind":"click","x":0,"y":1}}"# + "\n```",
             .leftClick(x: 0, y: 1)),
            (#"{"kind":"double_click","x":1,"y":999.0}"#, .doubleClick(x: 0.001, y: 0.999)),
            (#"{"action":"right_click","coordinate":[0.5,0.85]}"#, .rightClick(x: 0.5, y: 0.85)),
            (#"{"kind":"left_click","coordinate":[100.5,0]}"#, .leftClick(x: 0.1005, y: 0)),
            (#"{"action":"left_click_drag","start_coordinate":[100,200],"coordinate":[900,1]}"#,
             .drag(x: 0.1, y: 0.2, toX: 0.9, toY: 0.001)),
            (#"{"action":"drag","start_coordinate":[0.25,0.5],"coordinate":[1,0]}"#,
             .drag(x: 0.25, y: 0.5, toX: 1, toY: 0)),
            (#"{"action":"type","text":"café","submit":true}"#, .type(text: "café", submit: true)),
            (#"{"action":"type","text":"fly"}"#, .type(text: "fly", submit: false)),
            (#"{"kind":"answer","text":"Time: \"12:30\""}"#, .answer("Time: \"12:30\"")),
            (#"{"kind":"key","keys":["Command","L"]}"#, .key(keys: ["cmd", "l"])),
            (#"{"action":"scroll","pixels":-3500,"coordinate":[100,800]}"#, .scroll(x: 0.1, y: 0.8, dy: 2000)),
            (#"{"action":"scroll","pixels":100}"#, .scroll(x: nil, y: nil, dy: -100)),
            (#"{"kind":"scroll","dy":-2700}"#, .scroll(x: nil, y: nil, dy: -2000)),
            (#"{"action":"open_url","url":"\#(flights)"}"#, .openURL(flights)),
            (#"{"action":"open_app","name":"Safari"}"#, .openApp("Safari")),
            (#"{"action":"wait","time":12}"#, .wait(seconds: 12)),
            (#"{"action":"wait","time":90}"#, .wait(seconds: 60)),
            (#"{"action":"triple_click","coordinate":[500,250]}"#, .tripleClick(x: 0.5, y: 0.25)),
            (#"{"action":"middle_click","coordinate":[500,250]}"#, .middleClick(x: 0.5, y: 0.25)),
            (#"{"action":"move","coordinate":[500,250]}"#, .move(x: 0.5, y: 0.25)),
            (#"{"action":"left_click","coordinate":[500,250],"modifiers":["Command"]}"#,
             .leftClick(x: 0.5, y: 0.25, modifiers: ["cmd"])),
            (#"{"action":"left_click_drag","start_coordinate":[100,200],"coordinate":[900,800],"path":[[500,200]],"modifiers":["Option"]}"#,
             .drag(x: 0.1, y: 0.2, toX: 0.9, toY: 0.8, path: [CGPoint(x: 0.5, y: 0.2)], modifiers: ["opt"])),
            (#"{"action":"scroll","dx":-300,"coordinate":[500,500]}"#, .scroll(x: 0.5, y: 0.5, dy: 0, dx: -300)),
            (#"{"action":"key","keys":["F2"]}"#, .key(keys: ["f2"])),
            (#"{"kind":"wait","seconds":-1}"#, .wait(seconds: 0.2)),
            (#"{"action":"wait"}"#, .wait(seconds: 1)),
            (#"{"action":"answer","text":"It costs $300."}"#, .answer("It costs $300.")),
            (#"{"action":"terminate","status":"failure","summary":"Lost"}"#, .done(success: false, text: "Lost")),
            (#"{"kind":"done","status":"success","text":"OK"}"#, .done(success: true, text: "OK")),
            (#"{"action":"terminate","status":"success"}"#, .done(success: true, text: "success"))
        ]
        for (raw, expected) in valid {
            let result = try HarnessActionParser.parse(raw)
            precondition(result.action == expected && result.thought == (raw == tool ? "Select city" : ""), raw)
            passed += 1
        }
        let long = String(repeating: "a", count: 4097)
        let invalid = [
            "I can click it!", "{}", tool + tool, "prose\n" + tool, tool + "\ncomment",
            #"{"name":"shell","arguments":{"action":"wait"}}"#,
            #"{"kind":"wait","action":"answer","text":"yes"}"#,
            #"{"action":"left_click","action":"wait"}"#,
            #"{"name":"computer_use","arguments":{"action":"wait","time":1,"time":3}}"#,
            #"{"kind":"key","keys":["cmd","q"]}"#, #"{"action":"key","keys":["cmd","opt","escape"]}"#,
            #"{"kind":"key","keys":["Command","Shift","Q"]}"#,
            #"{"kind":"open_url","url":"file:///tmp/foo"}"#, #"{"kind":"open_url","url":"http://example.com"}"#,
            #"{"kind":"open_url","url":"https://localhost/"}"#, #"{"kind":"open_url","url":"https://a@example.com"}"#,
            #"{"action":"left_click","coordinate":[1000,0]}"#, #"{"kind":"click","x":1,"y":-0.2}"#,
            #"{"kind":"click","coordinate":[true,1]}"#, #"{"kind":"click","coordinate":[1]}"#,
            #"{"kind":"click","x":1e999,"y":2}"#, #"{"kind":"click","x":1,"y":"0"}"#,
            #"{"kind":"click","x":1,"y":0,"coordinate":[1,1]}"#,
            #"{"action":"left_click_drag","start_coordinate":[100,200],"coordinate":[1000,1]}"#,
            #"{"action":"left_click_drag","start_coordinate":[-1,200],"coordinate":[10,1]}"#,
            #"{"action":"left_click_drag","coordinate":[10,1]}"#,
            #"{"action":"left_click_drag","start_coordinate":[1,2,3],"coordinate":[10,1]}"#,
            #"{"action":"drag","start_coordinate":[1,2],"coordinate":[10,true]}"#,
            #"{"action":"drag","start_coordinate":[1,2],"coordinate":[10,1],"x":1}"#,
            #"{"action":"scroll","pixels":0}"#, #"{"kind":"scroll","dy":0.3}"#,
            #"{"kind":"scroll","dy":true}"#, #"{"kind":"scroll","dy":1,"x":0}"#,
            #"{"kind":"type","text":""}"#, #"{"kind":"type","text":"\#(long)"}"#,
            #"{"kind":"type","text":"hi","submit":1}"#, #"{"kind":"answer","text":""}"#,
            #"{"kind":"answer","text":"\#(long)"}"#, #"{"kind":"open_app","name":" "}"#,
            #"{"kind":"open_app","app":"/bad"}"#, #"{"kind":"open_app","name":"bad\napp"}"#,
            #"{"action":"wait","time":true}"#, #"{"kind":"done","status":"yes"}"#, #"{"action":"shell"}"#,
            #"{"action":"middle_click","coordinate":[500,250],"modifiers":["Command"]}"#,
            #"{"action":"triple_click","coordinate":[500,250],"modifiers":["Fn"]}"#,
            #"{"action":"left_click_drag","start_coordinate":[1,2],"coordinate":[10,1],"path":[[1000,2]]}"#,
            #"{"action":"left_click_drag","start_coordinate":[1,2],"coordinate":[10,1],"path":[[1,2,3]]}"#,
            #"{"action":"scroll","dx":0}"#, #"{"action":"key","keys":["Control","Command","Q"]}"#
        ]
        for raw in invalid {
            do {
                _ = try HarnessActionParser.parse(raw)
                fatalError("Accepted \(raw.prefix(100))")
            } catch VisionFailure.message { passed += 1 }
        }
        print("PASS \(valid.count) valid actions and \(invalid.count) unsafe or malformed replies rejected")
    }

    static func install(_ root: URL, _ kind: HarnessKind, _ script: String) throws {
        let path = root.appendingPathComponent(kind.executableName)
        try ("#!/usr/bin/python3 -I\n" + script).write(to: path, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
    }

    static func client(_ root: URL, _ kind: HarnessKind, model: String = "", expectOCR: Bool) -> CLIVisionClient {
        CLIVisionClient(settings: VisionSettings(mode: .harness, harnessKind: kind, harnessModel: model),
                        discovery: HarnessDiscovery(searchDirectories: [root.path]), ocr: { data in
            precondition(expectOCR && data == Data((0...255).map(UInt8.init)))
            return [OCRItem(text: "Find", x: 250, y: 400)]
        })
    }

    static func step(_ client: CLIVisionClient) async throws -> VisionStepResult {
        let screen = VisionObservation(imageJPEG: jpeg, thumbnailJPEG: Data(), screenWidth: 1200, screenHeight: 800,
                                       displayOriginX: 0, displayOriginY: 0, activeApp: "Safari", windowTitle: "Trip")
        return try await client.step(goal: "Find flights", latest: screen, priorJPEG: nil,
                                     history: ["Loaded page"], stepNumber: 2)
    }

    static func injected() async throws {
        let settings = VisionSettings(mode: .harness, harnessKind: .codex)
        let missing = CLIVisionClient(settings: settings, discovery: HarnessDiscovery(searchDirectories: []))
        guard case .failure(.notConfigured) = await missing.checkHealth() else { fatalError("Missing executable") }
        let mock = HarnessDiscovery(searchDirectories: ["/fake"], isExecutable: { _ in true })
        let client = CLIVisionClient(settings: settings, discovery: mock, runner: { command in
            precondition(command.executablePath == "/fake/codex" && command.timeout == 90)
            precondition(!command.arguments.contains("-m"))
            return #"{"kind":"answer","text":"offline"}"#
        })
        let result = try await step(client)
        precondition(result.action == .answer("offline"))
        passed += 2
        print("PASS missing executable and injected runner without model override")
    }

    static let setup = #"""
    import os, sys, json, base64, pathlib
    root = pathlib.Path(__file__).parent
    cwd = root.parent / pathlib.Path.cwd().name
    assert cwd.samefile(pathlib.Path.cwd())
    args = sys.argv[1:]
    assert os.environ["PATH"] == str(root)
    assert cwd.stat().st_mode & 0o777 == 0o700
    (root / "directory").write_text(str(cwd))
    def check(text, ocr):
        for s in ("Find flights", "Loaded page", "Safari", "Trip", "computer_use", "Never run shell commands"):
            assert s in text, s
        assert ('[250, 400] "Find"' in text) == ocr
    """#

    static func checkCleanup(_ root: URL) throws {
        let marker = root.appendingPathComponent("directory")
        let path = try String(contentsOf: marker, encoding: .utf8)
        precondition(!fm.fileExists(atPath: path))
        try fm.removeItem(at: marker)
    }

    static func acp(_ root: URL, kind: HarnessKind, vision: Bool) async throws {
        let script = setup + "\n" + #"""
        vision = \#(vision ? "True" : "False")
        if args == ["--version"]:
            print("Kimi 1.0")
            sys.exit()
        assert args == \#(kind == .dsh ? #"["--profile","acp"]"# : #"["acp"]"#)
        def send(**fields):
            print(json.dumps(dict(jsonrpc="2.0", **fields)), flush=True)
        def receive():
            msg = json.loads(input())
            assert msg["jsonrpc"] == "2.0"
            return msg
        init = receive()
        assert init["method"] == "initialize"
        assert init["params"] == dict(protocolVersion=1, clientInfo=dict(name="PandaDive",version="0.9"),clientCapabilities={})
        send(id=init["id"],result=dict(agentInfo=dict(name="deepseek-harness-acp"),
            agentCapabilities=dict(promptCapabilities=dict(image=vision)),protocolVersion=1))
        new = receive()
        assert new["method"] == "session/new" and not new["params"]["mcpServers"]
        assert pathlib.Path(new["params"]["cwd"]).samefile(cwd)
        send(id=new["id"], result=dict(sessionId="test"))
        p = receive()
        assert p["method"] == "session/prompt" and p["params"]["sessionId"] == "test"
        blocks = p["params"]["prompt"]
        assert blocks[0]["type"] == "text"
        check(blocks[0]["text"], not vision)
        if vision:
            assert len(blocks) == 2
            assert blocks[1] == dict(type="image",mimeType="image/jpeg",data=base64.b64encode(bytes(range(256))).decode())
        else:
            assert len(blocks) == 1
        send(id=p["id"],method="session/request_permission",params={})
        denial = receive()
        assert denial["id"] == p["id"] and denial["result"]["outcome"]["outcome"] == "cancelled"
        send(id="tool",method="terminal/create",params={})
        denial = receive()
        assert denial["id"] == "tool" and denial["error"]["code"] == -32601
        def chunk(text, name="agent_message_chunk", sid="test"):
            send(method="session/update",params=dict(sessionId=sid,update=dict(sessionUpdate=name,
                 content=dict(type="text",text=text))))
        chunk("ignore", "agent_thought_chunk")
        chunk("ignore", sid="other")
        send(id=888,result={})
        chunk('Action: Select Find\n<tool_call>{"name":"computer_use","arguments":')
        chunk('{"action":"left_click","coordinate":[250,400]}}</tool_call>')
        send(id=p["id"],result=dict(stopReason="end_turn"))
        """#
        try install(root, kind, script)
        let client = client(root, kind, expectOCR: !vision)
        let health = try await client.checkHealth().get()
        let mode = vision ? "vision" : "OCR spatial mode"
        precondition(health == (kind == .dsh ? "DSH ready (deepseek-harness-acp · \(mode))" : "Kimi 1.0"))
        try checkCleanup(root)
        let result = try await step(client)
        precondition(result.thought == "Select Find" && result.action == .leftClick(x: 0.25, y: 0.4))
        try checkCleanup(root)
        passed += 2
        print("PASS \(kind.shortLabel) health, ACP \(mode), denied tools, chunk assembly and cleanup")
    }

    static func oneShots(_ root: URL) async throws {
        let script = setup + "\n" + #"""
        name = pathlib.Path(__file__).name
        if args == ["--version"]:
            print(name + " 1.2")
            sys.exit()
        if name == "kimi" and args == ["acp"]:
            (root / "attempt").touch()
            sys.exit(2)
        image = cwd / "img.jpg"
        out = cwd / "out.txt"
        if name != "kimi":
            assert image.read_bytes() == bytes(range(256))
        prompt = args[1] if name in ("gemini","kimi") else args[-1]
        check(prompt, name not in ("codex","opencode"))
        model = "custom model"
        if name == "codex":
            assert args == ["exec","-i",str(image),"--ephemeral","--skip-git-repo-check","-s","read-only",
                            "-o",str(out),"-m",model,prompt]
        if name == "claude":
            assert args == ["-p","--no-session-persistence","--output-format","text","--tools","Read",
                            "--allowedTools","Read","--add-dir",str(cwd),"--model",model,prompt]
            assert str(image) in prompt
        if name == "opencode":
            assert args == ["run","-f",str(image),"-m",model,prompt]
        if name == "gemini":
            assert args == ["-p",prompt,"--approval-mode","plan","-m",model] and "@img.jpg" in prompt
        if name == "agy":
            assert args == ["-p","--mode","plan","--output-format","text","--add-dir",str(cwd),"--model",model,prompt]
            assert str(image) in prompt
        if name == "kimi":
            assert (root / "attempt").exists() and args == ["-p",prompt,"--model",model]
        reply = json.dumps(dict(action="answer",text=name))
        if name == "codex":
            out.write_text(reply)
            print("ignored")
        else:
            print(reply)
        """#
        for kind in HarnessKind.allCases where kind != .dsh {
            try install(root, kind, script)
            let client = client(root, kind, model: "custom model", expectOCR: ![.codex, .opencode].contains(kind))
            let version = try await client.checkHealth().get()
            precondition(version == kind.rawValue + " 1.2")
            try checkCleanup(root)
            let result = try await step(client)
            precondition(result.action == .answer(kind.rawValue))
            try checkCleanup(root)
            passed += 2
            print("PASS \(kind.shortLabel) version, one-shot arguments, reply and cleanup")
        }
    }

    static func cancellation(_ root: URL) async throws {
        try install(root, .dsh, setup + "\n" + #"""
        import signal
        assert json.loads(input())["method"] == "initialize"
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        (root / "pid.tmp").write_text(str(os.getpid()))
        (root / "pid.tmp").rename(root / "pid")
        signal.pause()
        """#)
        let client = client(root, .dsh, expectOCR: false)
        let task = Task { try await step(client) }
        let pidFile = root.appendingPathComponent("pid")
        let deadline = ContinuousClock.now + .seconds(5)
        while !fm.fileExists(atPath: pidFile.path) {
            precondition(ContinuousClock.now < deadline, "No blocked child")
            await Task.yield()
        }
        let pid = try Int32(String(contentsOf: pidFile, encoding: .utf8))!
        precondition(kill(pid, 0) == 0)
        let start = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            fatalError("Expected cancellation")
        } catch is CancellationError {
            precondition(ContinuousClock.now - start < .seconds(2))
            precondition(kill(pid, 0) == -1 && errno == ESRCH)
            try checkCleanup(root)
        }
        passed += 1
        print("PASS cancellation reaped blocked child ignoring SIGTERM and removed temporary directory")
    }

    static func timeout(_ root: URL) async throws {
        try install(root, .dsh, "import signal\nsignal.pause()")
        let client = CLIVisionClient(settings: VisionSettings(mode: .harness, harnessKind: .dsh),
                                     discovery: HarnessDiscovery(searchDirectories: [root.path]),
                                     runner: { command in
            precondition(command.timeout == 10 && command.conversation != nil)
            var short = command
            short.timeout = 0.15
            return try await short.run()
        })
        let health = await client.checkHealth()
        guard case .failure(.message("The CLI timed out.")) = health else { fatalError("Unexpected \(health)") }
        passed += 1
        print("PASS shortened ACP handshake deadline terminates unresponsive subprocess")
    }
}
