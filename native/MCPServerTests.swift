import Darwin
import Foundation

private typealias JSON = [String: Any]

private func line(_ object: JSON) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self) + "\n"
}

private func packet(_ method: String, _ id: Any, _ params: JSON = [:]) -> String {
    line(["jsonrpc": "2.0", "method": method, "id": id, "params": params])
}

private func decode(_ data: Data) -> JSON {
    let message = try! JSONSerialization.jsonObject(with: data) as! JSON
    precondition(message["jsonrpc"] as? String == "2.0")
    return message
}

// The test client builds its sockaddr and wire format independently of the server.
private func transact(_ launch: MCPLaunch, _ body: String, token: String? = nil, clientID: String? = nil) -> [JSON] {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    precondition(fd >= 0)
    defer { close(fd) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    address.sun_len = UInt8(size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: launch.socketPath.utf8) }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
    }
    precondition(result == 0)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    let length = socklen_t(MemoryLayout.size(ofValue: timeout))
    precondition(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, length) == 0)
    var hello = ["token": token ?? launch.token]
    hello["client"] = clientID
    let request = line(hello) + body
    let data = Data(request.utf8)
    let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    precondition(written == data.count)
    shutdown(fd, SHUT_WR)
    var response = Data(), chunk = [UInt8](repeating: 0, count: 8192)
    while true {
        let count = read(fd, &chunk, chunk.count)
        if count == 0 || (count < 0 && errno == ECONNRESET) { break }
        precondition(count > 0, "Socket read failed, errno \(errno)")
        response.append(contentsOf: chunk.prefix(count))
    }
    return response.split(separator: 10).map { decode(Data($0)) }
}

private func handshake(_ launch: MCPLaunch, _ version: String) {
    let request = packet("initialize", 1, ["protocolVersion": version])
        + line(["jsonrpc": "2.0", "method": "notifications/initialized"])
        + packet("ping", "check") + packet("tools/list", 3)
    let replies = transact(launch, request)
    precondition(replies.count == 3)
    let handshake = replies[0]["result"] as! JSON
    precondition(handshake["protocolVersion"] as? String == version)
    precondition((handshake["capabilities"] as! JSON)["tools"] != nil)
    precondition(replies[1]["id"] as? String == "check" && (replies[1]["result"] as! JSON).isEmpty)
    let tools = (replies[2]["result"] as! JSON)["tools"] as! [JSON]
    let additions = ["browser_tab", "mail_selected", "pdf_search", "calendar_update", "calendar_delete", "message_draft", "propose_plan"]
    precondition(tools.count == 35 + additions.count && Set(additions).isSubset(of: tools.compactMap { $0["name"] as? String }))
    let system = ["shell", "applescript", "read_file", "write_file", "edit_file", "glob", "grep", "list_dir", "web_fetch",
                  "conversation_history"]
    for name in system {
        let tool = tools.first { $0["name"] as? String == name }!
        let schema = tool["inputSchema"] as! JSON
        let properties = schema["properties"] as! [String: JSON]
        precondition(schema["type"] as? String == "object" && schema["additionalProperties"] as? Bool == false)
        precondition(Set(schema["required"] as! [String]).isSubset(of: properties.keys) && !(tool["description"] as! String).isEmpty)
        precondition(properties.values.allSatisfy { ["string", "integer", "boolean"].contains($0["type"] as? String) })
    }
    let shell = (tools.first { $0["name"] as? String == "shell" }!["inputSchema"] as! JSON)
    precondition(shell["required"] as? [String] == ["command"] && ((shell["properties"] as! JSON)["timeout"] as! JSON)["type"] as? String == "integer")
    let calendar = tools.first { $0["name"] as? String == "calendar_events" }!
    let schema = calendar["inputSchema"] as! JSON
    precondition(schema["required"] as? [String] == ["from", "to"])
    precondition(schema["type"] as? String == "object" && schema["additionalProperties"] as? Bool == false)
    precondition(((schema["properties"] as! JSON)["from"] as! JSON)["format"] as? String == "date-time")
}

private func relay(_ launch: MCPLaunch) throws {
    let command = launch.command(appBinary: CommandLine.arguments[0])
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = URL(fileURLWithPath: command.executable)
    child.environment = command.env
    child.arguments = command.args
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    let watchdog = DispatchWorkItem { if child.isRunning { child.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
    defer { watchdog.cancel() }
    let first = packet("initialize", 1, ["protocolVersion": "2025-06-18"])
    try input.fileHandleForWriting.write(contentsOf: Data(first.utf8))
    let initialized = decode(output.fileHandleForReading.availableData)
    precondition(initialized["id"] as? Int == 1)
    let next = line(["jsonrpc": "2.0", "method": "notifications/initialized"])
        + packet("tools/call", "relay", ["name": "screen_read"]) + packet("ping", 3)
    try input.fileHandleForWriting.write(contentsOf: Data(next.utf8))
    try input.fileHandleForWriting.close()
    let all = try output.fileHandleForReading.readToEnd()!
    child.waitUntilExit()
    precondition(child.terminationStatus == 0)
    let replies = all.split(separator: 10).map { decode(Data($0)) }
    precondition(replies.count == 2 && replies.last?["id"] as? Int == 3)
    let content = (replies[0]["result"] as! JSON)["content"] as! [JSON]
    precondition(content.first?["text"] as? String == "Fixture OCR\nsecond line")
}

private func pairedRelay(_ files: MCPFiles, id: String, absent: Bool) throws {
    let child = Process(), input = Pipe(), output = Pipe()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.environment = ["TEST_MCP_DIRECTORY": files.root.path]
    child.arguments = ["--mcp-client", id]
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    let watchdog = DispatchWorkItem { if child.isRunning { child.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
    defer { watchdog.cancel() }
    let request = packet("initialize", "paired", ["protocolVersion": "2025-06-18"])
    try input.fileHandleForWriting.write(contentsOf: Data(request.utf8))
    try input.fileHandleForWriting.close()
    let response = decode(try output.fileHandleForReading.readToEnd()!)
    child.waitUntilExit()
    precondition(response["id"] as? String == "paired")
    if absent {
        precondition(child.terminationStatus == 1)
        let error = response["error"] as! JSON
        precondition(error["code"] as? Int == -32001 && (error["message"] as! String).contains("not running"))
    } else {
        precondition(child.terminationStatus == 0 && response["result"] != nil)
    }
}

private struct PairedFixture: Sendable {
    let id: String
    let launch: MCPLaunch

    init(_ client: MCPClient, _ files: MCPFiles) throws {
        id = client.id
        launch = MCPLaunch(socketPath: files.socketPath, token: try files.readToken(id).base64EncodedString())
    }

    func send(_ body: String, as other: String? = nil, token: String? = nil) async -> [JSON] {
        await Task.detached { transact(launch, body, token: token, clientID: other ?? id) }.value
    }

    func tools() async -> Set<String> {
        let reply = await send(packet("tools/list", 1))
        let specs = (reply[0]["result"] as! JSON)["tools"] as! [JSON]
        return Set(specs.map { $0["name"] as! String })
    }

    func call(_ name: String, _ arguments: JSON = [:], error: Bool = true) async -> String {
        let replies = await send(packet("tools/call", 1, ["name": name, "arguments": arguments]))
        let result = replies[0]["result"] as! JSON
        precondition(result["isError"] as? Bool == error)
        return (result["content"] as! [JSON])[0]["text"] as! String
    }
}

private actor Counter {
    var value = 0
    func bump() { value += 1 }
}

@main @MainActor
private struct MCPServerTests {
    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--mcp-client" {
            let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TEST_MCP_DIRECTORY"]!)
            exit(MCPRelay.run(clientID: CommandLine.arguments[2], directory: root))
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--mcp-stdio" {
            exit(MCPRelay.run(socketPath: CommandLine.arguments[2],
                              token: ProcessInfo.processInfo.environment["PANDADIVE_MCP_TOKEN"] ?? ""))
        }
        var count = 0
        func pass(_ name: String) {
            count += 1
            print("PASS \(name)")
        }
        var events: [ToolCallEvent] = []
        var confirms: [ToolCallEvent] = []
        var invocations = 0
        var entered: CheckedContinuation<Void, Never>?
        let toolbox = AppleToolbox(screenText: { "Fixture OCR\nsecond line" }, computerUse: { goal in
            invocations += 1
            if goal == "Wait" {
                entered?.resume()
                entered = nil
                try await Task.sleep(for: .seconds(30))
            }
            return (["Click"], goal)
        }, confirm: { event in
            confirms.append(event)
            return event.tool != "shortcuts_run"
        }, native: { _, _ in fatalError("Live call attempted") }, command: { _, _, _ in fatalError("Live command attempted") })
        let server = MCPServer(toolbox: toolbox) { events.append($0) }
        let launch = try server.start()
        defer { server.stop() }
        let fm = FileManager.default
        let directory = (launch.socketPath as NSString).deletingLastPathComponent
        let attributes = try fm.attributesOfItem(atPath: directory)
        precondition(attributes[.posixPermissions] as? Int == 0o700)
        let command = launch.command(appBinary: "/a b/PandaDive")
        precondition(command.executable == "/a b/PandaDive" && command.args == ["--mcp-stdio", launch.socketPath])
        precondition(command.env == ["PANDADIVE_MCP_TOKEN": launch.token] && !launch.token.isEmpty)
        pass("private socket directory and token only in relay environment")

        await Task.detached {
            let bad = transact(launch, packet("tools/call", 2, ["name": "screen_read"]), token: "wrong")
            precondition(bad.isEmpty)
        }.value
        precondition(events.isEmpty)
        pass("wrong token closes the connection before dispatch")

        let current = Task.detached { handshake(launch, "2025-06-18") }
        let legacy = Task.detached { handshake(launch, "2024-11-05") }
        await current.value
        await legacy.value
        pass("concurrent handshakes, initialized notification, ping and tools/list schema")

        await Task.detached {
            let malformed = "{bad JSON\n" + packet("missing", 2) + packet("tools/call", "abc") + packet("ping", 4)
            let replies = transact(launch, malformed)
            let codes = replies.prefix(3).map { ($0["error"] as! JSON)["code"] as! Int }
            precondition(codes == [-32700, -32601, -32602] && replies.last?["id"] as? Int == 4)
        }.value
        precondition(events.map(\.status) == [.running, .failed])
        events.removeAll()
        pass("JSON-RPC errors and continued service after malformed input")

        await Task.detached {
            let request = packet("tools/call", 5, ["name": "computer_use", "arguments": ["goal": "Inspect"]])
                + packet("tools/call", 6, ["name": "open_url", "arguments": ["url": "file:///secret"]])
                + packet("tools/call", 7, ["name": "shortcuts_run", "arguments": ["name": "Test"]])
                + packet("tools/call", 8, ["name": "screen_read"])
            let replies = transact(launch, request)
            let errors = replies.map { ($0["result"] as! JSON)["isError"] as! Bool }
            precondition(errors == [false, true, true, false])
        }.value
        precondition(events.map(\.status) == [
            .running, .needsConfirmation, .succeeded, .running, .failed,
            .running, .needsConfirmation, .cancelled, .running, .succeeded
        ])
        precondition(confirms == [events[1], events[6]] && invocations == 1)
        precondition(events[2].card == .computerUse(steps: ["Click"], result: "Inspect") && events[4].error != nil)
        precondition(Set(events.map(\.id)).count == 4 && events[0].id == events[2].id)
        pass("tool cards and ordered success, validation failure and confirmation cancellation")

        await Task.detached {
            let goal = String(repeating: "a", count: 4096)
            let padded = String(repeating: " ", count: 40_000)
            let request = packet("tools/call", "long", ["name": "computer_use", "arguments": ["goal": goal]])
            let replies = transact(launch, padded + request)
            let content = (replies.first!["result"] as! JSON)["content"] as! [JSON]
            precondition(content[0]["text"] as? String == goal)
        }.value
        pass("a single request spanning multiple socket reads")

        try await Task.detached { try relay(launch) }.value
        precondition(events.last?.card == .screen(summary: "Fixture OCR\nsecond line"))
        pass("child stdio relay round trip and EOF drain")

        let pending = Task.detached {
            let replies = transact(launch, packet("tools/call", 9, ["name": "computer_use", "arguments": ["goal": "Wait"]]))
            precondition(replies.isEmpty)
        }
        await withCheckedContinuation { entered = $0 }
        await Task.detached { handshake(launch, "2025-06-18") }.value
        server.stop()
        await pending.value
        for _ in 0..<100 where events.last?.status != .cancelled { try await Task.sleep(for: .milliseconds(5)) }
        precondition(events.last?.status == .cancelled && !fm.fileExists(atPath: directory))
        pass("second client remains responsive, stop cancels a live tool and removes the socket")

        let again = try server.start()
        precondition(again.token != launch.token && again.socketPath != launch.socketPath)
        await Task.detached { handshake(again, "2025-06-18") }.value
        server.stop()
        server.stop()
        pass("fresh credentials on restart and idempotent stop")

        // System tools: shell, failure, files, approval.
        func call(_ launch: MCPLaunch, _ name: String, _ args: [String: Any]) async -> (text: String, error: Bool) {
            let request = packet("tools/call", 1, ["name": name, "arguments": args])
            let reply = await Task.detached { transact(launch, request) }.value
            let result = reply.first!["result"] as! JSON
            return ((result["content"] as! [JSON])[0]["text"] as! String, result["isError"] as! Bool)
        }
        events.removeAll()
        let open = MCPServer(toolbox: toolbox) { events.append($0) }
        let freeLaunch = try open.start()
        let hi = await call(freeLaunch, "shell", ["command": "echo hi"])
        precondition(hi.text == "hi\n[exit 0]" && !hi.error, "shell: \(hi)")
        precondition(events.last?.card == .command(kind: "shell", input: "echo hi", output: "hi\n[exit 0]", ok: true))
        precondition(events.map(\.status) == [.running, .succeeded])
        pass("tools/call shell echo hi returns hi with a command card")

        let failed = await call(freeLaunch, "shell", ["command": "echo oops >&2; exit 3"])
        precondition(failed.error && events.last?.status == .failed, "failure: \(failed)")
        let badArgs = await call(freeLaunch, "shell", ["command": "echo hi", "bogus": "x"])
        precondition(badArgs.error)
        pass("a failing command and bad arguments set isError")

        let temp = fm.temporaryDirectory.appendingPathComponent("pd-mcp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        let file = temp.appendingPathComponent("sub/note.txt").path
        let wrote = await call(freeLaunch, "write_file", ["path": file, "content": "alpha\nbeta"])
        precondition(!wrote.error, "write: \(wrote)")
        let read = await call(freeLaunch, "read_file", ["path": file, "offset": 1])
        precondition(!read.error && read.text.hasSuffix("2\tbeta") && !read.text.contains("alpha"), "read: \(read)")
        open.stop()
        pass("write_file then read_file in a temp dir")

        let suite = "PandaDive.MCPServerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: ToolApproval.key)
        let asked = Counter()
        let chat = ConversationStore(directory: temp.appendingPathComponent("chat"))
        try chat.append(mode: "harness", user: "Where is Lisbon?", assistant: "Portugal.", status: .ok)
        let guarded = MCPServer(toolbox: toolbox, systemTools: SystemTools(approve: ToolApproval.gate(defaults: defaults) { _ in
            await asked.bump()
            return false
        }, conversation: chat, scope: .init(mode: "harness"))) { events.append($0) }
        let guardedLaunch = try guarded.start()
        let denied = await call(guardedLaunch, "shell", ["command": "echo hi"])
        precondition(denied.text == "Denied by user." && denied.error, "denied: \(denied)")
        let allowedRead = await call(guardedLaunch, "read_file", ["path": file])
        precondition(!allowedRead.error && allowedRead.text.contains("alpha"))
        let askedOnce = await asked.value
        precondition(askedOnce == 1)
        defaults.set(false, forKey: ToolApproval.key)
        let off = await call(guardedLaunch, "shell", ["command": "echo hi"])
        let askedAfter = await asked.value
        precondition(off.text.hasPrefix("hi\n") && !off.error && askedAfter == 1)
        pass("approval switch denies shell, never asks for reads, and runs freely when off")

        defaults.set(true, forKey: ToolApproval.key)
        let history = await call(guardedLaunch, "conversation_history", ["query": "LISBON", "limit": 5])
        let askedHistory = await asked.value
        precondition(!history.error && askedHistory == 1, "history: \(history)")
        precondition(history.text.hasPrefix("#1 ") && history.text.hasSuffix("[ok]\nUser: Where is Lisbon?\nPandaDive: Portugal."))
        precondition(events.last?.chipLabel == "Search History" && events.last?.status == .succeeded)
        let earlier = await call(guardedLaunch, "conversation_history", [:])
        precondition(!earlier.error && earlier.text == ConversationStore.empty, "earlier: \(earlier)")
        let wrong = await call(guardedLaunch, "conversation_history", ["before": "x"])
        precondition(wrong.error)
        guarded.stop()
        pass("conversation_history is listed, answers without approval, and rejects bad arguments")
        defaults.set(false, forKey: ToolApproval.key)
        let policy = RoutinePolicy()
        let scheduled = SystemTools(approve: { _ in fatalError("Approval before policy") },
                                    conversation: chat, scope: .init(mode: "harness"), policy: policy)
        let restricted = MCPServer(toolbox: AppleToolbox(policy: policy,
            confirm: { _ in fatalError("Unexpected approval") },
            native: { _, _ in fatalError("Unexpected dispatch") }), systemTools: scheduled) { events.append($0) }
        let policyLaunch = try restricted.start()
        for (tool, args): (String, JSON) in [
            ("open_url", ["url": "https://example.test"]), ("open_app", ["name": "Fake"]),
            ("music_control", ["action": "pause"]), ("applescript", ["script": "return 1"]),
            ("write_file", ["path": file, "content": "no"]), ("edit_file", ["path": file, "old": "x", "new": "y"]),
            ("shell", ["command": "echo blocked"]), ("computer_use", ["goal": "test"]),
            ("clipboard_write", ["text": "blocked"]), ("propose_plan", ["reminders": [["title": "Test"]]]),
            ("conversation_history", ["query": "Lisbon", "kind": "shell"])
        ] {
            let result = await call(policyLaunch, tool, args)
            precondition(result.error && result.text.contains("scheduled routine") && events.last?.status == .failed)
        }
        let valid = await call(policyLaunch, "conversation_history", ["query": "Lisbon"])
        precondition(!valid.error && valid.text.contains("Portugal"))
        restricted.stop()
        pass("scheduled MCP rejects system, screen, Apple, plan and malformed history calls before dispatch")
        try await external(pass)
        print("\(count) passed, 0 failed")
    }

    static func external(_ pass: (String) -> Void) async throws {
        let fm = FileManager.default
        let temp = URL(fileURLWithPath: "/tmp/pd-pair-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("PandaDive/MCP", isDirectory: true)
        let files = MCPFiles(root: root)
        var prompts: [String] = [], actions = [String]()
        var suspended: CheckedContinuation<Bool, Never>?
        var waiting: CheckedContinuation<Void, Never>?
        let service = MCPPairing(directory: root) { client, tool, arguments in
            prompts.append(client + "/" + tool)
            if arguments.contains("hold") {
                return await withCheckedContinuation { suspended = $0; waiting?.resume(); waiting = nil }
            }
            return tool == "computer_use"
        }
        service.screenText = { "Fake screen" }
        service.computerUse = { goal, tools in
            actions.append(goal)
            let nested = await tools.run(SystemToolCall(kind: "shell", command: "echo nested"))
            precondition(!nested.ok)
            return ([], goal)
        }
        defer { service.stop() }
        service.startIfEnabled()
        precondition(!service.running && !service.enabled && !fm.fileExists(atPath: root.path))
        try service.setEnabled(true)
        let a = try service.add(name: "Claude Desktop"), b = try service.add(name: "Cursor")
        let first = try PairedFixture(a, files), second = try PairedFixture(b, files)
        let config = try a.configuration(executable: "/Some App/PandaDive")
        let data = try Data(contentsOf: files.registry)
        let token = try files.readToken(a.id)
        precondition(token.count == 32 && first.launch.token != second.launch.token)
        precondition(!config.contains(first.launch.token) && !String(decoding: data, as: UTF8.self).contains(first.launch.token))
        let servers = (try JSONSerialization.jsonObject(with: Data(config.utf8)) as! JSON)["mcpServers"] as! JSON
        let entry = servers["pandadive"] as! JSON
        precondition(entry.count == 2 && entry["args"] as? [String] == ["--mcp-client", a.id])
        precondition(entry["command"] as? String == "/Some App/PandaDive")
        precondition((try? files.readToken("../clients.json")) == nil)
        pass("opt-in pairing, separate 256-bit credentials and token-free config and registry")

        func mode(_ path: String) throws -> Int { try fm.attributesOfItem(atPath: path)[.posixPermissions] as! Int }
        let path = try files.tokenPath(a.id)
        let modes = try [mode(root.path), mode(path), mode(files.socketPath), mode(files.registry.path)]
        precondition(modes == [0o700, 0o600, 0o600, 0o600])
        precondition(chmod(path, 0o644) == 0 && (try? files.readToken(a.id)) == nil && chmod(path, 0o600) == 0)
        let duplicate = MCPPairing(directory: root)
        duplicate.startIfEnabled()
        precondition(!duplicate.running && duplicate.problem != nil)
        pass("private directory, credential and socket modes, reject unsafe token and second listener")

        let ping = packet("ping", 1)
        var wrong = token
        wrong[31] ^= 1
        let bad = await first.send(ping, token: wrong.base64EncodedString())
        let unknown = await first.send(ping, as: UUID().uuidString)
        let swapped = await first.send(ping, as: b.id)
        precondition(bad.isEmpty && unknown.isEmpty && swapped.isEmpty && service.clients.allSatisfy { $0.lastUsed == nil })
        pass("wrong, unknown and cross-client credentials rejected before activity")

        let allowed = await first.tools()
        precondition(allowed.contains("calendar_events") && allowed.contains("screen_read"))
        precondition(allowed.allSatisfy { MCPGroup.group(for: $0) == .appleRead })
        let screen = await first.call("screen_read", error: false)
        precondition(screen == "Fake screen")
        for name in ["conversation_history", "shell", "applescript", "write_file", "open_app", "music_control", "computer_use"] {
            let denied = await first.call(name)
            precondition(denied.contains("not permitted"))
        }
        precondition(prompts.isEmpty && actions.isEmpty && service.clients[0].lastUsed != nil)
        pass("read-only defaults apply to listing and direct calls, fake read and last used")

        try service.setGroups(Set(MCPGroup.allCases), for: a.id)
        try service.setGroups([.computerUse], for: b.id)
        let all = await first.tools(), onlyComputer = await second.tools()
        precondition(!all.contains("conversation_history") && all.isSuperset(of: ["write_file", "shell", "applescript", "computer_use"]))
        precondition(onlyComputer == ["computer_use"])
        let history = await first.call("conversation_history")
        let credential = await first.call("read_file", ["path": path])
        let historyPath = temp.appendingPathComponent("PandaDive/conversation.jsonl")
        try Data("fixture".utf8).write(to: historyPath)
        let privateFile = await first.call("read_file", ["path": historyPath.path])
        precondition(history.contains("not permitted") && credential.contains("Denied") && privateFile.contains("Denied"))
        for (name, arguments) in [("shell", ["command": "echo no"]), ("applescript", ["script": "return 0"]),
                                  ("write_file", ["path": temp.appendingPathComponent("denied").path, "content": "no"]),
                                  ("open_url", ["url": "https://example.test"]), ("music_control", ["action": "pause"]),
                                  ("edit_file", ["path": temp.appendingPathComponent("denied").path, "old": "a", "new": "b"]),
                                  ("open_app", ["name": "Fake"]), ("clipboard_write", ["text": "fake"])] {
            let result = await first.call(name, arguments)
            precondition(result.contains("Denied") && prompts.last == "Claude Desktop/" + name)
        }
        let result = await second.call("computer_use", ["goal": "fixture"], error: false)
        precondition(result == "fixture" && actions == ["fixture"] && prompts.last == "Cursor/computer_use")
        pass("independent scopes, history and credential isolation, labelled approvals and nested system tool guard")

        let request = packet("tools/call", 1, ["name": "computer_use", "arguments": ["goal": "hold"]])
        let pending = Task { await second.send(request) }
        await withCheckedContinuation { waiting = $0 }
        let busy = await second.call("computer_use", ["goal": "extra"])
        let other = await first.call("shell", ["command": "echo denied"])
        precondition(busy.contains("already open") && other.contains("Denied") && prompts.count == 11)
        pass("one open approval per client across connections, second client remains responsive")

        try service.revoke(b.id)
        let dropped = await pending.value
        suspended?.resume(returning: true)
        suspended = nil
        let revoked = await second.send(ping)
        precondition(dropped.isEmpty && revoked.isEmpty && actions == ["fixture"] && (try? files.readToken(b.id)) == nil)
        pass("revocation drops a pending connection, cancels work, removes credential and rejects replay")

        _ = await first.call("shell", ["command": "echo denied"])
        let limited = await first.call("shell", ["command": "echo denied"])
        precondition(limited.contains("10 per minute") && prompts.filter { $0.hasPrefix("Claude Desktop/") }.count == 10)
        pass("ten prompts per rolling minute across reconnects")

        let malformed = await first.send("{bad JSON\n" + ping)
        precondition((malformed[0]["error"] as! JSON)["code"] as? Int == -32700 && malformed[1]["result"] != nil)
        let oversized = await first.send(String(repeating: " ", count: 1_048_577) + "\n" + ping)
        let healthy = await first.send(ping)
        precondition(oversized.isEmpty && healthy.count == 1)
        pass("paired malformed request recovery, oversized frame disconnect and continued service")

        try await Task.detached { try pairedRelay(files, id: a.id, absent: false) }.value
        service.stop()
        precondition(!fm.fileExists(atPath: files.socketPath))
        try await Task.detached { try pairedRelay(files, id: a.id, absent: true) }.value
        pass("child --mcp-client relay and absent app JSON-RPC error with original ID")

        let reloaded = MCPPairing(directory: root)
        defer { reloaded.stop() }
        reloaded.startIfEnabled()
        let restored = await first.send(ping)
        precondition(restored.count == 1 && reloaded.clients.count == 1 && reloaded.clients[0].lastUsed != nil)
        precondition(reloaded.clients[0].groups == Set(MCPGroup.allCases))
        try reloaded.setEnabled(false)
        precondition(!reloaded.running && !MCPPairing(directory: root).enabled)
        pass("pairing, scopes, last use, revocation and opt-out persist across restarts")

        try service.setEnabled(true)
        let third = try PairedFixture(service.add(name: "Claude Code"), files)
        try service.setGroups([.computerUse], for: third.id)
        let held = Task { await third.send(request) }
        await withCheckedContinuation { waiting = $0 }
        try service.setGroups([.appleRead], for: third.id)
        let closed = await held.value
        suspended?.resume(returning: true)
        suspended = nil
        let restricted = await third.tools()
        precondition(closed.isEmpty && restricted == allowed && actions == ["fixture"])
        try service.revoke(third.id)
        pass("permission changes cancel pending actions and apply on reconnect")

        precondition(chmod(root.path, 0o755) == 0)
        let unsafe = MCPPairing(directory: root)
        unsafe.startIfEnabled()
        precondition(!unsafe.running && unsafe.problem != nil)
        do { try service.revoke(a.id); preconditionFailure("Unsafe registry write") }
        catch { precondition(service.clients.isEmpty && service.problem != nil) }
        precondition(chmod(root.path, 0o700) == 0)
        let replay = await first.send(ping)
        precondition(replay.isEmpty)
        pass("unsafe directory refused and failed persistence cannot restore access in memory")
    }
}
