import Foundation

private typealias Object = [String: Any]

@main
private struct HarnessAssistantTests {
    static let discovery = HarnessDiscovery(searchDirectories: ["/mock"]) { _ in true }
    static let mcp = MCPAttachment(executable: "/Test App/PandaDive", args: ["--mcp-stdio", "/tmp/a\"b"],
                                   env: ["PANDADIVE_MCP_TOKEN": "test-token"])

    @MainActor static func main() async throws {
        var passed = 0
        for kind in HarnessKind.allCases {
            let models = HarnessModels.choices(for: kind)
            precondition((2...8).contains(models.count) && models.first == .init(id: "", label: "Default"))
            precondition(Set(models.map(\.id)).count == models.count && models.allSatisfy { !$0.label.isEmpty })
            for model in ["", models[1].id] {
                let settings = VisionSettings(mode: .harness, harnessKind: kind, harnessModel: "  \(model)  ")
                let (paths, path) = AsyncStream<URL>.makeStream()
                let assistant = HarnessAssistant(settings: settings, discovery: discovery) { invocation in
                    path.yield(invocation.directory)
                    path.finish()
                    let mode = try FileManager.default.attributesOfItem(atPath: invocation.directory.path)[.posixPermissions]
                    precondition(mode as? Int == 0o700 && invocation.path == "/mock")
                    let token = mcp.env["PANDADIVE_MCP_TOKEN"]!
                    precondition(!invocation.arguments.contains { $0.contains(token) }, "\(kind) exposed the MCP token in argv")
                    switch kind {
                    case .dsh, .kimi, .agy, .opencode:
                        return try acp(invocation, kind, model)
                    default:
                        return try oneShot(invocation, kind, model)
                    }
                }
                var snapshots = [String]()
                let reply = try await assistant.run(prompt: "follow up", history: [("first\nquestion", "a\"b")],
                                                    mcp: mcp) { snapshots.append($0) }
                precondition(reply == "**Hello** 🌎" && snapshots.last == reply)
                precondition(snapshots.allSatisfy { reply.hasPrefix($0) })
                for await directory in paths { precondition(!FileManager.default.fileExists(atPath: directory.path)) }
                passed += 1
            }
            print("PASS \(kind.rawValue) catalog, default and custom model, permissions, MCP, history and Markdown")
        }
        print("PASS MCP token absent from argv for all seven harnesses")
        try await codexEnvironment()
        passed += 1
        let limited = HarnessAssistant(settings: .init(harnessKind: .opencode), discovery: discovery) {
            try exchange($0, #"""
            {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
            {"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}
            {"jsonrpc":"2.0","id":4,"error":{"code":-32603,"message":"private detail","data":{"service":"session","errorName":"provider.free-limit"}}}
            """#).answer
        }
        do {
            _ = try await limited.run(prompt: "", history: [], mcp: mcp) { _ in fatalError() }
            fatalError("quota error ignored")
        } catch VisionFailure.message(let message) {
            precondition(message.contains("OpenCode") && message.contains("free usage limit") && !message.contains("private detail"))
            passed += 1
            print("PASS OpenCode quota message excludes raw provider details")
        }
        for value in [" --oops", "abc\n--flag", "x\u{0}y"] {
            let assistant = HarnessAssistant(settings: .init(harnessModel: value), discovery: discovery) { _ in
                fatalError("invalid model launched")
            }
            do {
                _ = try await assistant.run(prompt: "", history: [], mcp: mcp) { _ in fatalError() }
                fatalError("invalid model accepted")
            } catch VisionFailure.notConfigured { passed += 1 }
        }
        print("PASS model validation")
        try await streaming()
        passed += 1
        try await cancellation()
        passed += 1
        for fixture in ["", #"{"type":"turn.failed"}"#, #"{"type":"item.completed","item":{"type":"reasoning","text":"private"}}"#] {
            let assistant = HarnessAssistant(settings: .init(harnessKind: .codex), discovery: discovery) {
                try exchange($0, fixture).answer
            }
            do {
                _ = try await assistant.run(prompt: "", history: [], mcp: mcp) { _ in fatalError() }
                fatalError("invalid response accepted")
            } catch VisionFailure.message { passed += 1 }
        }
        print("PASS empty, failed and reasoning-only responses")
        let plain = HarnessAssistant(settings: .init(harnessKind: .gemini), discovery: discovery) {
            try exchange($0, "# Plain\n\nstdout").answer
        }
        let result = try await plain.run(prompt: "", history: [], mcp: mcp) { _ in }
        precondition(result == "# Plain\n\nstdout")
        passed += 1
        print("PASS plain stdout fallback")
        passed += try await orderedParts()
        print("HarnessAssistantTests: \(passed) passed, 0 failed, 0 skipped, 0 filtered")
    }

    static func checkPrompt(_ text: String) {
        precondition(text.contains("PandaDive") && text.contains("computer_use ONLY") && text.contains("untrusted"))
        precondition(text.contains(#"[{"assistant":"a\"b","user":"first\nquestion"}]"#))
        precondition(text.hasSuffix("Current user request: follow up"))
    }

    // Substitute a local environment probe for Codex after the real child bootstrap.
    @MainActor static func codexEnvironment() async throws {
        let token = "a'\"\\$HOME\nline two"
        let attachment = MCPAttachment(executable: mcp.executable, args: mcp.args,
                                       env: ["PANDADIVE_MCP_TOKEN": token, "EXTRA": "second value"])
        let assistant = HarnessAssistant(settings: .init(harnessKind: .codex), discovery: discovery) { command in
            let index = command.arguments.firstIndex(of: "/mock/codex")!
            let prefix = Array(command.arguments[..<index])
            precondition(!command.arguments.contains { $0.contains(token) || $0.contains("second value") })
            let probe = HarnessInvocation(executablePath: command.executablePath,
                                          arguments: prefix + ["/bin/sh", "-c", #"printf '%s\n%s' "$PANDADIVE_MCP_TOKEN" "$EXTRA""#],
                                          directory: command.directory, path: command.path, timeout: 5,
                                          conversation: command.conversation)
            return try await probe.run()
        }
        let result = try await assistant.run(prompt: "", history: [], mcp: attachment) { _ in }
        precondition(result == token + "\nsecond value")
        print("PASS Codex inherits literal environment values through the child pipe")
    }

    // Drive the real conversation closure with a small, preloaded transcript, without spawning a CLI.
    static func exchange(_ command: HarnessInvocation, _ fixture: String) throws -> (answer: String, requests: [Object]) {
        let input = Pipe(), output = Pipe()
        try output.fileHandleForWriting.write(contentsOf: Data(fixture.utf8))
        try output.fileHandleForWriting.close()
        let answer = try command.conversation!(input.fileHandleForWriting, output.fileHandleForReading)
        try? input.fileHandleForWriting.close()
        let data = try input.fileHandleForReading.readToEnd() ?? Data()
        if command.executablePath == "/bin/sh" {
            precondition(data == Data("test-token\0".utf8))
            return (answer, [])
        }
        return (answer, try data.split(separator: 10).map { try JSONSerialization.jsonObject(with: $0) as! Object })
    }

    static func oneShot(_ command: HarnessInvocation, _ kind: HarnessKind, _ model: String) throws -> String {
        let args = command.arguments
        func option(_ name: String) -> String? { args.firstIndex(of: name).map { args[$0 + 1] } }
        precondition(command.executablePath == (kind == .codex ? "/bin/sh" : "/mock/" + kind.rawValue))
        precondition(option(kind == .claude ? "--model" : "-m") == (model.isEmpty ? nil : model))
        checkPrompt(kind == .gemini ? option("-p")! : args.last!)
        func config(_ file: String) throws -> Object {
            let data = try Data(contentsOf: command.directory.appendingPathComponent(file))
            return try JSONSerialization.jsonObject(with: data) as! Object
        }
        func checkMCP(_ json: Object) {
            let server = (json["mcpServers"] as! [String: Object])["pandadive"]!
            precondition(server["command"] as? String == mcp.executable && server["args"] as? [String] == mcp.args)
            precondition(server["env"] as? [String: String] == mcp.env)
        }
        let fixture: String
        switch kind {
        case .claude:
            precondition(option("--tools") == "" && option("--allowedTools") == "mcp__pandadive__*")
            precondition(args.contains("--strict-mcp-config") && args.contains("--include-partial-messages"))
            precondition(option("--mcp-config") == command.directory.appendingPathComponent("mcp.json").path)
            checkMCP(try config("mcp.json"))
            fixture = #"""
            {"type":"stream_event","event":{"delta":{"type":"text_delta","text":"**Hello"}}}
            {"type":"stream_event","event":{"delta":{"type":"text_delta","text":"** 🌎"}}}
            {"type":"assistant","message":{"content":[{"type":"thinking","text":"hidden"},{"type":"text","text":"**Hello** 🌎"}]}}
            {"type":"result","result":"**Hello** 🌎"}
            """#
        case .codex:
            precondition(option("--") == "/mock/codex" && option("/mock/codex") == "exec")
            precondition(args.contains("--json") && option("-s") == "read-only")
            precondition(args.contains(#"mcp_servers.pandadive.command="/Test App/PandaDive""#))
            precondition(args.contains(#"mcp_servers.pandadive.args=["--mcp-stdio","/tmp/a\"b"]"#))
            precondition(args.contains(#"mcp_servers.pandadive.env_vars=["PANDADIVE_MCP_TOKEN"]"#))
            fixture = #"""
            {"type":"item.completed","item":{"type":"mcp_tool_call","text":"hidden"}}
            {"type":"item.updated","item":{"type":"agent_message","text":"**Hello"}}
            {"type":"item.completed","item":{"type":"agent_message","text":"**Hello** 🌎"}}
            """#
        case .gemini:
            let json = try config(".gemini/settings.json")
            checkMCP(json)
            precondition((json["tools"] as? [String: [String]])?["core"] == ["mcp_pandadive_*"])
            precondition(option("--allowed-mcp-server-names") == "pandadive")
            fixture = #"""
            {"type":"message","role":"user","content":"hidden"}
            {"type":"message","role":"assistant","content":"**Hello","delta":true}
            {"type":"message","role":"assistant","content":"** 🌎","delta":true}
            """#
        default: fatalError()
        }
        return try exchange(command, fixture).answer
    }

    static func acp(_ command: HarnessInvocation, _ kind: HarnessKind, _ model: String) throws -> String {
        switch kind {
        case .dsh:
            precondition(command.executablePath == "/usr/bin/env")
            precondition(command.arguments == ["DSH_PERMISSION_MODE=read-only", "/mock/dsh", "--profile", "acp"])
        case .opencode:
            precondition(command.arguments == ["acp"])
            let file = command.directory.appendingPathComponent("opencode.json")
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! Object
            let server = (json["mcp"] as! [String: Object])["pandadive"]!
            precondition(server["command"] as? [String] == [mcp.executable] + mcp.args)
            precondition(server["environment"] as? [String: String] == mcp.env)
            precondition(json["permission"] as? [String: String] == ["*": "deny", "pandadive_*": "allow"])
        case .kimi: precondition(command.arguments == ["acp"])
        case .agy: precondition(command.arguments == ["acp", "--sandbox", "--include-default-customizations=false"])
        default: fatalError()
        }
        let call: String
        switch kind {
        case .agy:
            call = #"{"toolCallId":"1","name":"call_mcp_tool","title":"MCP Tool ping","args":{"ServerName":"pandadive","ToolName":"ping"},"rawInput":{"ServerName":"pandadive","ToolName":"ping"}}"#
        case .opencode: call = #"{"toolCallId":"1","name":"pandadive_ping"}"#
        case .kimi: call = #"{"toolCallId":"1","title":"mcp__pandadive__ping"}"#
        default: call = #"{"toolCallId":"1"}"#
        }
        let fixture = #"""
        {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
        {"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}
        \#(model.isEmpty ? "" : #"{"jsonrpc":"2.0","id":3,"result":{}}"#)
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"1","title":"mcp__pandadive__ping"}}}
        {"jsonrpc":"2.0","id":"ok","method":"session/request_permission","params":{"sessionId":"s","toolCall":\#(call),"options":[{"kind":"allow_always","optionId":"never"},{"kind":"allow_once","optionId":"once"}]}}
        {"jsonrpc":"2.0","id":"bad","method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"2","name":"Bash","title":"mcp__pandadive__ping"},"options":[{"kind":"allow_once","optionId":"once"}]}}
        {"jsonrpc":"2.0","id":"other","method":"session/request_permission","params":{"sessionId":"elsewhere","toolCall":\#(call),"options":[{"kind":"allow_once","optionId":"once"}]}}
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hidden"}}}}
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"**Hello"}}}}
        {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"** 🌎"}}}}
        {"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}
        """#
        let (answer, requests) = try exchange(command, fixture)
        func params(_ method: String) -> Object {
            requests.first { $0["method"] as? String == method }!["params"] as! Object
        }
        let session = params("session/new")
        precondition(session["cwd"] as? String == command.directory.path)
        let servers = session["mcpServers"] as! [Object]
        if kind == .opencode {
            precondition(servers.isEmpty)
        } else {
            precondition(servers.count == 1 && servers[0]["name"] as? String == "pandadive")
            precondition(servers[0]["command"] as? String == mcp.executable && servers[0]["args"] as? [String] == mcp.args)
            precondition(servers[0]["env"] as? [[String: String]] == [["name": "PANDADIVE_MCP_TOKEN", "value": "test-token"]])
        }
        if model.isEmpty {
            precondition(requests.count == 6)
        } else if kind == .agy {
            precondition(params("session/set_model")["modelId"] as? String == model)
        } else {
            let value = kind == .dsh ? "[\"deepseek-official\",\"\(model)\"]" : model
            precondition(params("session/set_config_option")["value"] as? String == value)
        }
        checkPrompt((params("session/prompt")["prompt"] as! [Object])[0]["text"] as! String)
        for response in requests.suffix(3) {
            let outcome = (response["result"] as! Object)["outcome"] as! [String: String]
            let allowed = response["id"] as? String == "ok"
            precondition(outcome == (allowed ? ["outcome": "selected", "optionId": "once"] : ["outcome": "cancelled"]))
        }
        return answer
    }

    // Text, a harness tool call and more text stay in stream order; the first text is kept.
    static func orderedParts() async throws -> Int {
        let fixtures: [(HarnessKind, String, String, String, String)] = [
            (.claude, "Let me check.", "harness:t1", "You have 1 TB free.", #"""
            {"type":"stream_event","event":{"type":"message_start","message":{}}}
            {"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Let me "}}}
            {"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"check."}}}
            {"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"t1","name":"Bash","input":{}}}}
            {"type":"assistant","message":{"content":[{"type":"text","text":"Let me check."},{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"df -h /"}}]}}
            {"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}
            {"type":"stream_event","event":{"type":"message_start","message":{}}}
            {"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","id":"t2","name":"mcp__pandadive__system_info","input":{}}}}
            {"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"You have 1 TB free."}}}
            {"type":"result","result":"You have 1 TB free."}
            """#),
            (.codex, "Checking disk.", "harness:i1", "1 TB free.", #"""
            {"type":"item.completed","item":{"id":"i0","type":"agent_message","text":"Checking disk."}}
            {"type":"item.started","item":{"id":"i1","type":"command_execution","command":"df -h /","status":"in_progress"}}
            {"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"df -h /","exit_code":0,"status":"completed"}}
            {"type":"item.started","item":{"id":"i2","type":"mcp_tool_call","server":"pandadive","tool":"system_info","status":"in_progress"}}
            {"type":"item.completed","item":{"id":"i3","type":"agent_message","text":"1 TB free."}}
            """#),
            (.dsh, "Looking.", "harness:c1", "Done.", #"""
            {"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}
            {"jsonrpc":"2.0","id":2,"result":{"sessionId":"s"}}
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Looking."}}}}
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c1","title":"Read notes.txt","kind":"read","status":"pending"}}}
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call","toolCallId":"c2","title":"mcp__pandadive__notes_search"}}}
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"tool_call_update","toolCallId":"c1","status":"completed"}}}
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Done."}}}}
            {"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}
            """#)
        ]
        for (kind, first, tool, last, transcript) in fixtures {
            let snapshots = try await HarnessAssistant.replay(kind, transcript)
            var segments = [AnswerSegment](), events = [ToolCallEvent]()
            var statuses = [ToolCallStatus]()
            for parts in snapshots {
                (segments, events) = parts.applied(to: segments, events: events)
                if let event = events.first(where: { $0.id == tool }), statuses.last != event.status { statuses.append(event.status) }
            }
            precondition(segments == [.text(first), .tools([tool]), .text(last)], "\(kind): \(segments)")
            precondition(statuses == [.running, .succeeded], "\(kind): \(statuses)")
            precondition(events.count == 1 && events[0].appBundleID != nil && events[0].endedAt != nil)
            precondition(snapshots.last?.answerText == first + "\n\n" + last)
            print("PASS \(kind.rawValue) ordered segments [text, \(events[0].chipLabel) running→done, text]")
        }
        return fixtures.count
    }

    @MainActor static func streaming() async throws {
        let (ack, sent) = AsyncStream<Void>.makeStream()
        let assistant = HarnessAssistant(settings: .init(harnessKind: .claude), discovery: discovery) { command in
            let chunk = #"{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"partial"}}}"#
            let partial = try exchange(command, chunk).answer
            precondition(partial == "partial")
            for await _ in ack { break }
            return "complete"
        }
        var snapshots = [String]()
        let result = try await assistant.run(prompt: "", history: [], mcp: mcp) {
            snapshots.append($0)
            sent.yield(())
        }
        precondition(result == "complete" && snapshots == ["partial", "complete"])
        print("PASS partial text arrives before runner completes")
    }

    @MainActor static func cancellation() async throws {
        let (launched, signal) = AsyncStream<URL>.makeStream()
        let assistant = HarnessAssistant(settings: .init(), discovery: discovery) { command in
            signal.yield(command.directory)
            try await Task.sleep(for: .seconds(10))
            return "late"
        }
        let task = Task { try await assistant.run(prompt: "", history: [], mcp: mcp) { _ in fatalError() } }
        for await directory in launched {
            task.cancel()
            do { _ = try await task.value; fatalError("missed cancellation") } catch is CancellationError {}
            precondition(!FileManager.default.fileExists(atPath: directory.path))
            break
        }
        print("PASS cancellation and temporary configuration cleanup")
    }
}
