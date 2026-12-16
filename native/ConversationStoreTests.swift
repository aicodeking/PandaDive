import Foundation

@main struct ConversationStoreTests {
    static func main() async throws {
        var passed = 0
        func check(_ condition: Bool, _ note: String = "", line: Int = #line) {
            if !condition { print("FAIL line \(line) \(note)"); exit(1) }
            passed += 1
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cs-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("PandaDive")
        let store = ConversationStore(directory: dir)
        func mode(_ path: String) -> Int { (try? fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? -1 }

        // Empty store.
        check(store.turns().isEmpty && store.recent().isEmpty)
        check(store.history(query: nil, before: nil, limit: nil) == (true, ConversationStore.empty))

        // Append and reload; failed and cancelled turns are saved; ids are sequential; private permissions.
        let date = Date(timeIntervalSince1970: 1_797_400_000)
        let first = try store.append(mode: "harness", user: "Add dentist Friday", assistant: "Added.",
                                     status: .ok, tools: ["Add Event ✓"], at: date)
        check(first.id == 1 && first.time == "2026-12-16T05:46:40Z", first.time)
        try store.append(mode: "bambooed", user: "Open flights", assistant: "Couldn’t reach the vision server.", status: .failed)
        try store.append(mode: "local", user: "Stop me", assistant: "", status: .cancelled)
        check(mode(dir.path) == 0o700 && mode(store.fileURL.path) == 0o600, "\(mode(dir.path)) \(mode(store.fileURL.path))")
        let reloaded = ConversationStore(directory: dir).turns()
        check(reloaded.map(\.id) == [1, 2, 3] && reloaded[0] == first)
        check(reloaded.map(\.status) == [.ok, .failed, .cancelled] && reloaded.map(\.mode) == ["harness", "bambooed", "local"])
        // A corrupt line is skipped, not fatal.
        let handle = try FileHandle(forWritingTo: store.fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{not json\n".utf8))
        try handle.close()
        check(store.turns().count == 3)
        check(try store.append(mode: "local", user: "after", assistant: "x", status: .ok).id == 4)

        // Last 10, oldest first, cut to 2000 chars each side; full text stays stored.
        let long = String(repeating: "é", count: 2500)
        for i in 5...14 { try store.append(mode: "harness", user: "question \(i) " + long, assistant: "answer \(i) " + long, status: .ok) }
        let recent = store.recent()
        check(recent.map(\.id) == Array(5...14))
        check(recent.allSatisfy { $0.user.count == 2000 && $0.assistant.count == 2000 })
        check(store.turns().last!.assistant.count == "answer 14 ".count + 2500)

        // Default before = oldest auto-included turn (5): returns 4...1, newest first.
        var result = store.history(query: nil, before: nil, limit: nil)
        check(result.ok && result.output.hasPrefix("#4 "), result.output)
        check(result.output.contains("#1 2026-12-16T05:46:40Z [ok]\nUser: Add dentist Friday\nPandaDive: Added."), result.output)
        check(result.output.contains("#2 ") && result.output.contains("[failed]") && result.output.contains("[cancelled]"))
        check(result.output.range(of: "#4 ")!.lowerBound < result.output.range(of: "#1 ")!.lowerBound)
        // before and limit.
        result = store.history(query: nil, before: 3, limit: 1)
        check(result.output.hasPrefix("#2 ") && !result.output.contains("#1 "), result.output)
        check(store.history(query: nil, before: 1, limit: nil).output == ConversationStore.empty)
        // Query: case-insensitive over user and assistant, all turns by default, newest first.
        result = store.history(query: "DENTIST", before: nil, limit: nil)
        check(result.output.hasPrefix("#1 ") && !result.output.contains("#2 "), result.output)
        result = store.history(query: "vision SERVER", before: nil, limit: nil)
        check(result.output.hasPrefix("#2 "), result.output)
        result = store.history(query: "question", before: nil, limit: 1)
        check(result.output.hasPrefix("#14 ") && !result.output.contains("#13 "))
        result = store.history(query: "E", before: 5, limit: 3) // short turns: 4, 3, 2 fit uncut
        check(result.output.hasPrefix("#4 ") && result.output.contains("\n\n#3 ") && result.output.contains("\n\n#2 ")
              && !result.output.contains("#1 "), result.output)
        check(store.history(query: "question", before: 6, limit: nil).output.hasPrefix("#5 "))
        check(store.history(query: "nothing like this", before: nil, limit: nil) == (true, ConversationStore.empty))

        // Caps: limit clamps to 1...20, output ≤ 8000, query ≤ 200.
        check(store.history(query: "question", before: nil, limit: 0).output.components(separatedBy: "\nUser: ").count == 2)
        result = store.history(query: "question", before: nil, limit: 50)
        check(result.ok && result.output.count == ConversationStore.outputCap, "\(result.output.count)")
        check(store.history(query: String(repeating: "q", count: 201), before: nil, limit: nil).ok == false)
        check(store.history(query: String(repeating: "q", count: 200), before: nil, limit: nil).ok)

        // SystemTools runs conversation_history without asking, even with a denying approver.
        let tools = SystemTools(approve: { _ in false }, conversation: store)
        let viaTool = await tools.run(SystemToolCall(kind: "conversation_history", query: "dentist"))
        check(viaTool.ok && viaTool.output.hasPrefix("#1 "), viaTool.output)
        let none = await SystemTools().run(SystemToolCall(kind: "conversation_history"))
        check(!none.ok)
        let wire = #"{"kind":"conversation_history","query":"x","before":3,"limit":5}"#
        check(try JSONDecoder().decode(SystemToolCall.self, from: Data(wire.utf8))
              == SystemToolCall(kind: "conversation_history", limit: 5, query: "x", before: 3))

        // New chat archives the file and starts fresh at id 1; the archive keeps every turn.
        try store.archive(at: date)
        check(store.turns().isEmpty && !fm.fileExists(atPath: store.fileURL.path))
        let archived = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("conversation-") }
        check(archived.count == 1 && archived[0].hasSuffix(".jsonl") && !archived[0].contains(":"), "\(archived)")
        check(ConversationStore(directory: dir).turns().isEmpty)
        let archivedLines = try String(contentsOf: dir.appendingPathComponent(archived[0]), encoding: .utf8)
        check(archivedLines.split(separator: "\n").count == 15)
        check(try store.append(mode: "harness", user: "fresh", assistant: "hi", status: .ok).id == 1)
        try store.archive(at: date + 1) // a second New chat keeps both archives
        check(try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("conversation-") }.count == 2)
        try store.archive() // nothing to archive is fine

        print("PASS \(passed) ConversationStore append, reload, failed/cancelled turns, last 10, before/query/limit, caps, permissions, tool and New chat")
    }
}
