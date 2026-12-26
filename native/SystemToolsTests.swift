import Foundation

@main struct SystemToolsTests {
    static func main() async throws {
        var passed = 0
        func check(_ condition: Bool, _ note: String = "", line: Int = #line) {
            if !condition { print("FAIL line \(line) \(note)"); exit(1) }
            passed += 1
        }
        let tools = SystemTools()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("st-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func run(_ c: SystemToolCall) async -> SystemToolResult { await tools.run(c) }

        // wire keys
        let json = #"{"kind":"edit_file","path":"a","old":"x","new":"y","replace_all":true,"timeout":5}"#
        let decoded = try JSONDecoder().decode(SystemToolCall.self, from: Data(json.utf8))
        check(decoded == SystemToolCall(kind: "edit_file", path: "a", old: "x", new: "y", timeout: 5, replace_all: true))
        check(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("\"replace_all\":true"))

        // validation / unknown
        check(await run(SystemToolCall(kind: "nope")).ok == false)
        for k in ["shell", "applescript", "read_file", "write_file", "edit_file", "glob", "grep", "web_fetch"] {
            check(await run(SystemToolCall(kind: k)).ok == false, k)
        }

        // A missing executable makes any spawn attempt observable without running a command.
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SystemTools.process([dir + "/missing"], timeout: 1)
        }
        do {
            _ = try await stopped.value
            check(false, "Stopped process returned success")
        } catch {
            check(error is CancellationError, "Stop before launch must skip spawn: \(error)")
        }

        // shell
        var r = await run(SystemToolCall(kind: "shell", command: "echo hi; echo err >&2; pwd"))
        check(r.ok && r.output.contains("hi") && r.output.contains("err") && r.output.contains(NSHomeDirectory()) && r.output.contains("[exit 0]"), r.output)
        r = await run(SystemToolCall(kind: "shell", command: "exit 3"))
        check(!r.ok && r.output.contains("[exit 3]"), r.output)
        var t0 = Date()
        r = await run(SystemToolCall(kind: "shell", command: "sleep 30; echo x", timeout: 1))
        check(!r.ok && r.output.contains("Timed out") && Date().timeIntervalSince(t0) < 3, r.output)
        t0 = Date()
        let task = Task { await tools.run(SystemToolCall(kind: "shell", command: "sleep 30 | cat")) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        r = await task.value
        check(!r.ok && r.output.contains("Cancelled") && Date().timeIntervalSince(t0) < 3, r.output)
        r = await run(SystemToolCall(kind: "shell", command: "yes | head -c 20000"))
        check(r.output.contains("[output truncated") && r.output.count < 8200)

        // applescript
        r = await run(SystemToolCall(kind: "applescript", script: "return 1 + 2"))
        check(r.ok && r.output.hasPrefix("3"), r.output)
        r = await run(SystemToolCall(kind: "applescript", script: "this is not applescript ("))
        check(!r.ok)

        // write / read / edit
        let file = dir + "/sub/a.txt"
        r = await run(SystemToolCall(kind: "write_file", path: file, content: "one\ntwo\ntwo\nfour"))
        check(r.ok, r.output)
        r = await run(SystemToolCall(kind: "read_file", path: file, offset: 1, limit: 2))
        check(r.ok && r.output == "     2\ttwo\n     3\ttwo", r.output)
        check(await run(SystemToolCall(kind: "read_file", path: dir + "/missing")).ok == false)
        check(await run(SystemToolCall(kind: "write_file", path: "/dev/null/x", content: "")).ok == false)
        r = await run(SystemToolCall(kind: "edit_file", path: file, old: "two", new: "2"))
        check(!r.ok && r.output.contains("2 times"), r.output)
        check(await run(SystemToolCall(kind: "edit_file", path: file, old: "zzz", new: "2")).ok == false)
        check(await run(SystemToolCall(kind: "edit_file", path: file, old: "one", new: "1")).ok)
        check(await run(SystemToolCall(kind: "edit_file", path: file, old: "two", new: "2", replace_all: true)).ok)
        check(try String(contentsOfFile: file, encoding: .utf8) == "1\n2\n2\nfour")
        let tilde = await run(SystemToolCall(kind: "list_dir", path: "~"))
        check(tilde.ok && !tilde.output.isEmpty)

        // glob / list_dir / grep
        _ = await run(SystemToolCall(kind: "write_file", path: dir + "/b.swift", content: "let needle = 1\n"))
        _ = await run(SystemToolCall(kind: "write_file", path: dir + "/sub/deep/c.swift", content: "nothing\n"))
        r = await run(SystemToolCall(kind: "glob", path: dir, pattern: "**/*.swift"))
        check(r.ok && r.output.contains("b.swift") && r.output.contains("deep/c.swift"), r.output)
        r = await run(SystemToolCall(kind: "glob", path: dir, pattern: "*.md"))
        check(r.ok && r.output == "No matches.")
        check(await run(SystemToolCall(kind: "glob", path: dir + "/missing", pattern: "*")).ok == false)
        r = await run(SystemToolCall(kind: "list_dir", path: dir))
        check(r.ok && r.output == "b.swift\nsub/", r.output)
        check(await run(SystemToolCall(kind: "list_dir", path: dir + "/missing")).ok == false)
        r = await run(SystemToolCall(kind: "grep", path: dir, pattern: "need+le"))
        check(r.ok && r.output.contains("b.swift:1:"), r.output)
        r = await run(SystemToolCall(kind: "grep", path: dir, pattern: "absent_token"))
        check(r.ok && r.output == "No matches.", r.output)

        check(await run(SystemToolCall(kind: "grep", path: dir + "/missing", pattern: "x")).ok == false)

        // web_fetch
        r = await run(SystemToolCall(kind: "web_fetch", url: "file:///etc/hosts"))
        check(!r.ok && r.output.contains("http"), r.output)
        check(await run(SystemToolCall(kind: "web_fetch", url: "http://127.0.0.1:1/")).ok == false)
        check(SystemTools.htmlToText("<html><style>x{}</style><script>bad()</script><p>Hi &amp; bye</p><div>Two</div></html>") == "Hi & bye\nTwo")

        // Search user and assistant text for every source/destination pair. The model
        // cannot opt itself into sharing or choose Local by adding fields to the wire call.
        let chat = ConversationStore(directory: URL(fileURLWithPath: dir).appendingPathComponent("chat"))
        let modes = ["local", "bambooed", "harness"]
        for source in modes {
            try chat.append(mode: source, user: "ask-\(source)", assistant: "reply-\(source)", status: .ok)
        }
        for sharing in [false, true] {
            for destination in modes {
                let scoped = SystemTools(approve: { _ in false }, conversation: chat,
                                         scope: .init(mode: destination, shareChats: sharing))
                for source in modes {
                    let json = #"{"kind":"conversation_history","query":"reply-\#(source)","mode":"local","shareChats":true}"#
                    let call = try JSONDecoder().decode(SystemToolCall.self, from: Data(json.utf8))
                    let result = await scoped.run(call)
                    let visible = source == destination || (sharing && source != "local")
                    let matches = result.output.contains("ask-\(source)") && result.output.contains("reply-\(source)")
                    check(result.ok && (visible ? matches : result.output == ConversationStore.empty),
                          "\(source) → \(destination), sharing \(sharing)")
                }
            }
        }

        // approval
        let denied = SystemTools(approve: { _ in false })
        r = await denied.run(SystemToolCall(kind: "write_file", path: dir + "/no.txt", content: "x"))
        check(r == SystemToolResult(ok: false, output: "Denied by user.") && !FileManager.default.fileExists(atPath: dir + "/no.txt"))

        print("PASS SystemTools \(passed) passed, 0 failed")
    }
}
