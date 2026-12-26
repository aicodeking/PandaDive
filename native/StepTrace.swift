import Foundation

/// How a settle wait ended: the browser said the page loaded, the screen held still, or the cap passed.
enum SettleOutcome: String, Codable, Sendable { case loaded, stillness, timeout }

struct SettleNote: Codable, Equatable, Sendable {
    let outcome: SettleOutcome
    let ms: Int
}

/// A driver that can say how its last settle wait ended, for the step trace.
@MainActor protocol SettleReporting: AnyObject {
    /// The newest settle since the last call, then forgets it.
    func takeSettle() -> SettleNote?
}

/// A private per-step log for diagnosing runs: ~/Library/Logs/PandaDive/steps.jsonl (folder 0700, file 0600),
/// moved to steps.1.jsonl at 2 MB. Labels only: no screenshots, no typed text, no tool output.
struct StepTrace: Sendable {
    struct Action: Codable, Equatable {
        let action: String
        let verdict: String // ok, note, warn, stop
        let ms: Int
        let settle: SettleNote?
    }

    struct Step: Codable, Equatable {
        let time: Date
        let run: String
        let goal: String
        let step: Int
        let thought: String
        let captureMs: Int
        let capture: SettleNote?
        let modelMs: Int
        let actions: [Action]
        let waitedMs: Int // consecutive model waits so far
        let stop: String?
        // Reflex programs and replays only; absent from older lines and plain steps.
        var program: Int? = nil // steps in the reply or recipe
        var ran: Int? = nil // steps that ran
        var ended: String? = nil // why the program ended, a fixed label
        var recipe: String? = nil
        var firstStepMs: Int? = nil // from the request to the first step starting
    }

    static let maxBytes = 2_000_000
    let url: URL

    static func standard() -> StepTrace {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/PandaDive")
        return StepTrace(url: logs.appendingPathComponent("steps.jsonl"))
    }

    /// The first `limit` characters with runs of whitespace collapsed.
    static func clip(_ text: String, _ limit: Int) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > limit ? String(words.prefix(limit - 1)) + "…" : words
    }

    /// A content-free action label: typed text becomes its length, a tool only its kind (commands can hold tokens).
    static func label(_ action: VisionAction) -> String {
        switch action {
        case let .type(text, submit): (submit ? "Type and submit" : "Type") + " (\(text.count) chars)"
        case let .appTool(name, _): "App tool " + name
        case let .tool(call): "Tool " + call.kind
        case .answer, .done: action.historyLabel
        default: clip(action.historyLabel, 80)
        }
    }

    func append(_ step: Step) throws {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if let size = try? files.attributesOfItem(atPath: url.path)[.size] as? Int, size >= Self.maxBytes {
            let old = url.deletingPathExtension().appendingPathExtension("1.jsonl")
            if files.fileExists(atPath: old.path) { try files.removeItem(at: old) }
            try files.moveItem(at: url, to: old)
        }
        if !files.fileExists(atPath: url.path),
           !files.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: encoder.encode(step) + Data("\n".utf8))
    }
}
