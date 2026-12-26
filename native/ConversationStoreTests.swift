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

        let sharedLocal = ConversationScope(mode: "local", shareChats: true)
        // Empty store.
        check(store.turns().isEmpty && store.recent(scope: sharedLocal).isEmpty)
        check(store.history(scope: sharedLocal, query: nil, before: nil, limit: nil) == (true, ConversationStore.empty))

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
        // Each destination sees only its own mode unless sharing is enabled.
        let visibility: [(String, [Int], [Int])] = [
            ("harness", [1], [1, 2]), ("bambooed", [2], [1, 2]), ("local", [3], [1, 2, 3])
        ]
        for (destination, isolated, shared) in visibility {
            for sharing in [false, true] {
                let scope = sharing ? ConversationScope(mode: destination, shareChats: true) : ConversationScope(mode: destination)
                let expected = sharing ? shared : isolated
                check(store.recent(scope: scope).map(\.id) == expected, "context \(destination), sharing \(sharing)")
                let page = store.history(scope: scope, query: nil, before: 4, limit: nil)
                for id in 1...3 {
                    check(page.ok && page.output.contains("#\(id) ") == expected.contains(id),
                          "page \(id) → \(destination), sharing \(sharing)")
                }
            }
        }
        check(store.recent(scope: .init(mode: "unknown", shareChats: true)).isEmpty,
              "Unknown destinations cannot opt into shared chats")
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
        let recent = store.recent(scope: sharedLocal)
        check(recent.map(\.id) == Array(5...14))
        check(recent.allSatisfy { $0.user.count == 2000 && $0.assistant.count == 2000 })
        check(store.turns().last!.assistant.count == "answer 14 ".count + 2500)

        let accents = ConversationStore(directory: root.appendingPathComponent("accents"))
        let decomposed = String(repeating: "e\u{301}", count: 5100)
        try accents.append(mode: "bambooed", user: decomposed, assistant: decomposed, status: .ok)
        let bounded = accents.recent(scope: .init(mode: "bambooed"))[0]
        check(bounded.user.unicodeScalars.count == 2000 && bounded.assistant.unicodeScalars.count == 2000,
              "both context fields bounded by Unicode scalars")
        check(accents.turns()[0].user.unicodeScalars.count == 10200, "stored history intact")
        check(accents.history(scope: sharedLocal, query: nil, before: 2, limit: nil).output.unicodeScalars.count == 8000)

        // Hidden turns must not take context slots or shift the default pagination boundary.
        let mixed = ConversationStore(directory: root.appendingPathComponent("mixed"))
        for index in 1...11 {
            try mixed.append(mode: "harness", user: "public \(index)", assistant: "", status: .ok)
            try mixed.append(mode: "local", user: "private", assistant: "private reply", status: .ok)
        }
        try mixed.append(mode: "unknown", user: "private", assistant: "", status: .ok)
        let cloud = ConversationScope(mode: "harness", shareChats: true)
        check(mixed.recent(scope: cloud).map(\.id) == Array(stride(from: 3, through: 21, by: 2)))
        let older = mixed.history(scope: cloud, query: nil, before: nil, limit: nil)
        check(older.output.hasPrefix("#1 ") && !older.output.contains("#3 ") && !older.output.contains("private"))
        check(mixed.history(scope: cloud, query: "private", before: nil, limit: nil).output == ConversationStore.empty)

        // Default before = oldest auto-included turn (5): returns 4...1, newest first.
        var result = store.history(scope: sharedLocal, query: nil, before: nil, limit: nil)
        check(result.ok && result.output.hasPrefix("#4 "), result.output)
        check(result.output.contains("#1 2026-12-16T05:46:40Z [ok]\nUser: Add dentist Friday\nPandaDive: Added."), result.output)
        check(result.output.contains("#2 ") && result.output.contains("[failed]") && result.output.contains("[cancelled]"))
        check(result.output.range(of: "#4 ")!.lowerBound < result.output.range(of: "#1 ")!.lowerBound)
        // before and limit.
        result = store.history(scope: sharedLocal, query: nil, before: 3, limit: 1)
        check(result.output.hasPrefix("#2 ") && !result.output.contains("#1 "), result.output)
        check(store.history(scope: sharedLocal, query: nil, before: 1, limit: nil).output == ConversationStore.empty)
        // Query: case-insensitive over user and assistant, all turns by default, newest first.
        result = store.history(scope: sharedLocal, query: "DENTIST", before: nil, limit: nil)
        check(result.output.hasPrefix("#1 ") && !result.output.contains("#2 "), result.output)
        result = store.history(scope: sharedLocal, query: "vision SERVER", before: nil, limit: nil)
        check(result.output.hasPrefix("#2 "), result.output)
        result = store.history(scope: sharedLocal, query: "question", before: nil, limit: 1)
        check(result.output.hasPrefix("#14 ") && !result.output.contains("#13 "))
        result = store.history(scope: sharedLocal, query: "E", before: 5, limit: 3) // short turns: 4, 3, 2 fit uncut
        check(result.output.hasPrefix("#4 ") && result.output.contains("\n\n#3 ") && result.output.contains("\n\n#2 ")
              && !result.output.contains("#1 "), result.output)
        check(store.history(scope: sharedLocal, query: "question", before: 6, limit: nil).output.hasPrefix("#5 "))
        check(store.history(scope: sharedLocal, query: "nothing like this", before: nil, limit: nil) == (true, ConversationStore.empty))

        // Caps: limit clamps to 1...20, output ≤ 8000, query ≤ 200.
        check(store.history(scope: sharedLocal, query: "question", before: nil, limit: 0).output.components(separatedBy: "\nUser: ").count == 2)
        result = store.history(scope: sharedLocal, query: "question", before: nil, limit: 50)
        check(result.ok && result.output.count == ConversationStore.outputCap, "\(result.output.count)")
        check(store.history(scope: sharedLocal, query: String(repeating: "q", count: 201), before: nil, limit: nil).ok == false)
        check(store.history(scope: sharedLocal, query: String(repeating: "q", count: 200), before: nil, limit: nil).ok)

        // SystemTools runs conversation_history without asking, even with a denying approver.
        let tools = SystemTools(approve: { _ in false }, conversation: store, scope: .init(mode: "harness"))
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
