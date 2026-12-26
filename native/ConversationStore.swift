import Foundation

/// One finished exchange, stored as one JSON line.
struct ConversationTurn: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case ok, failed, cancelled }
    var id: Int
    var time: String // ISO 8601
    var mode: String // "harness" | "bambooed" | "local"
    var user: String
    var assistant: String
    var status: Status
    var tools: [String]

    /// The same turn with user and assistant cut for automatic prompt context.
    var forContext: ConversationTurn {
        var copy = self
        copy.user = String(user.unicodeScalars.prefix(ConversationStore.contextChars))
        copy.assistant = String(assistant.unicodeScalars.prefix(ConversationStore.contextChars))
        return copy
    }
}

/// Fixed by the app at submission. Tool arguments cannot select a mode or widen access.
struct ConversationScope: Sendable {
    let mode: String
    let shareChats: Bool

    init(mode: String, shareChats: Bool = false) {
        self.mode = mode
        self.shareChats = shareChats
    }

    func allows(_ turn: ConversationTurn) -> Bool {
        if turn.mode == mode { return true }
        guard shareChats, mode == "local" || mode == "bambooed" || mode == "harness" else { return false }
        // Only known cloud modes can be shared. Local stays local even with sharing on.
        return turn.mode == "bambooed" || turn.mode == "harness"
    }
}

/// Append-only conversation.jsonl in a 0700 directory, file 0600. Never holds credentials.
/// ponytail: reads the whole file per call; index or tail-read if it ever grows to many MB.
final class ConversationStore: @unchecked Sendable {
    static let contextTurns = 10, contextChars = 2000, outputCap = 8000, queryCap = 200, maxLimit = 20
    static let empty = "No earlier messages."

    let directory: URL
    private let lock = NSLock()

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PandaDive", isDirectory: true)) {
        self.directory = directory
    }

    var fileURL: URL { directory.appendingPathComponent("conversation.jsonl") }

    /// Every stored turn, oldest first. Unreadable lines are skipped.
    func turns() -> [ConversationTurn] { lock.withLock { load() } }

    /// The last 10 visible turns, oldest first, each cut to 2000 Unicode scalars per side.
    func recent(scope: ConversationScope) -> [ConversationTurn] {
        turns().filter(scope.allows).suffix(Self.contextTurns).map(\.forContext)
    }

    @discardableResult
    func append(mode: String, user: String, assistant: String, status: ConversationTurn.Status,
                tools: [String] = [], at date: Date = Date()) throws -> ConversationTurn {
        try lock.withLock {
            let turn = ConversationTurn(id: (load().last?.id ?? 0) + 1, time: date.ISO8601Format(), mode: mode,
                                        user: user, assistant: assistant, status: status, tools: tools)
            var line = try JSONEncoder().encode(turn)
            line.append(10)
            try prepareDirectory()
            let manager = FileManager.default
            if !manager.fileExists(atPath: fileURL.path) {
                guard manager.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            return turn
        }
    }

    /// "New chat": moves the file aside as conversation-<time>.jsonl; the next turn starts at id 1.
    func archive(at date: Date = Date()) throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let stamp = format.string(from: date).replacingOccurrences(of: ":", with: "-")
            let target = directory.appendingPathComponent("conversation-\(stamp).jsonl")
            try FileManager.default.moveItem(at: fileURL, to: target)
        }
    }

    /// The conversation_history tool. Without a query: turns before `before` (default: the oldest
    /// auto-included turn). With a query: case-insensitive substring over user and assistant.
    /// Newest first, at most `limit` (1-20, default 10), output at most 8000 chars.
    func history(scope: ConversationScope, query: String?, before: Int?, limit: Int?) -> (ok: Bool, output: String) {
        let query = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard query.count <= Self.queryCap else { return (false, "query must be at most \(Self.queryCap) characters.") }
        let all = turns().filter(scope.allows)
        let limit = min(Self.maxLimit, max(1, limit ?? Self.contextTurns))
        let cutoff = before ?? (query.isEmpty ? all.suffix(Self.contextTurns).first?.id ?? 1 : Int.max)
        let found = all.reversed().filter { turn in
            turn.id < cutoff && (query.isEmpty || turn.user.localizedCaseInsensitiveContains(query)
                                 || turn.assistant.localizedCaseInsensitiveContains(query))
        }.prefix(limit)
        guard !found.isEmpty else { return (true, Self.empty) }
        let text = found.map { "#\($0.id) \($0.time) [\($0.status.rawValue)]\nUser: \($0.user)\nPandaDive: \($0.assistant)" }
            .joined(separator: "\n\n")
        return (true, String(text.unicodeScalars.prefix(Self.outputCap)))
    }

    private func load() -> [ConversationTurn] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 10).compactMap { try? decoder.decode(ConversationTurn.self, from: $0) }
    }

    private func prepareDirectory() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
}
