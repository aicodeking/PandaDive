import Foundation

struct SystemToolCall: Codable, Equatable, Sendable {
    var kind: String
    var command, script, path, content, old, new, pattern, url: String?
    var offset, limit, timeout: Int?
    var replace_all: Bool?
    var query: String? = nil  // conversation_history
    var before: Int? = nil    // conversation_history

    init(kind: String, command: String? = nil, script: String? = nil, path: String? = nil,
         content: String? = nil, old: String? = nil, new: String? = nil, pattern: String? = nil,
         url: String? = nil, offset: Int? = nil, limit: Int? = nil, timeout: Int? = nil,
         replace_all: Bool? = nil, query: String? = nil, before: Int? = nil) {
        self.kind = kind; self.command = command; self.script = script; self.path = path
        self.content = content; self.old = old; self.new = new; self.pattern = pattern
        self.url = url; self.offset = offset; self.limit = limit; self.timeout = timeout
        self.replace_all = replace_all; self.query = query; self.before = before
    }
}

struct SystemToolResult: Equatable, Sendable {
    var ok: Bool
    var output: String
}

private struct ToolError: Error { let message: String; init(_ m: String) { message = m } }

struct RoutineError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Apply before dispatch, independently of interactive approval preferences.
/// The normal tool schema still validates arguments after this check.
struct RoutinePolicy: Sendable {
    // Allow only known read parameters. Some native executors choose read vs.
    // write by the presence of a field (e.g. reminder ID or calendar title).
    private static let readOnly: [String: Set<String>] = [
        "calendar_events": ["from", "to"], "reminders_list": ["list"],
        "contacts_search": ["query"], "notes_search": ["query"], "notes_read": ["id"],
        "mail_recent": [], "mail_search": ["query"], "music_now_playing": [], "shortcuts_list": [],
        "files_search": ["query"], "file_read_text": ["path"], "clipboard_read": [],
        "system_info": [], "read_file": ["path", "offset", "limit"],
        "glob": ["path", "pattern"], "grep": ["path", "pattern"], "list_dir": ["path"],
        "conversation_history": ["query", "before", "limit"], "mail_selected": [],
        "pdf_search": ["path", "query"], "browser_tab": []
    ]
    static let approvable: Set<String> = [
        "calendar_create_event", "reminders_create", "reminders_complete", "notes_create",
        "mail_compose_draft", "music_control", "shortcuts_run", "open_app", "open_url",
        "clipboard_write", "write_file", "edit_file", "web_fetch",
        "calendar_update", "calendar_delete", "message_draft"
    ]
    let allowedTools: Set<String>

    init(allowedTools: Set<String> = []) {
        self.allowedTools = allowedTools.intersection(Self.approvable)
    }

    func allows(tool: String, arguments: [String: Any] = [:]) -> Bool {
        // Never let a payload select a different operation in a shared executor.
        if let kind = arguments["kind"], kind as? String != tool { return false }
        if let keys = Self.readOnly[tool] {
            return arguments.keys.allSatisfy { $0 == "kind" || keys.contains($0) }
        }
        return allowedTools.contains(tool)
    }

    /// Every scheduled dispatch uses this gate, including typed calls from the
    /// vision protocol. Interactive approvals are a separate, additional check.
    func require(_ name: String, _ arguments: [String: Any] = [:]) throws {
        guard allows(tool: name, arguments: arguments) else {
            if name == "computer_use" || name == "screen_read" {
                throw RoutineError("This scheduled routine cannot use \(name). Run it manually for screen access.")
            }
            throw RoutineError("This scheduled routine cannot use \(name). Review its tool permissions in Routines.")
        }
    }

    func require(_ call: SystemToolCall) throws {
        let data = try JSONEncoder().encode(call)
        guard let arguments = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RoutineError("Invalid scheduled tool arguments.")
        }
        try require(call.kind, arguments)
    }
}

final class SystemTools: Sendable {
    static let kinds: Set<String> = ["shell", "applescript", "read_file", "write_file", "edit_file",
                                     "glob", "grep", "list_dir", "web_fetch", "conversation_history"]
    static let outputCap = 8000
    static let matchCap = 200

    let policy: RoutinePolicy?
    private let files: ToolFilePrivacy
    private let approve: @Sendable (SystemToolCall) async -> Bool
    private let history: (store: ConversationStore, scope: ConversationScope)?

    init(files: ToolFilePrivacy = .init(), approve: @escaping @Sendable (SystemToolCall) async -> Bool = { _ in true }) {
        self.files = files
        self.approve = approve
        policy = nil
        history = nil
    }

    init(approve: @escaping @Sendable (SystemToolCall) async -> Bool = { _ in true },
         conversation: ConversationStore, scope: ConversationScope, policy: RoutinePolicy? = nil) {
        files = ToolFilePrivacy(extra: conversation.directory)
        self.policy = policy
        self.approve = approve
        history = (conversation, scope)
    }

    func run(_ call: SystemToolCall) async -> SystemToolResult {
        guard Self.kinds.contains(call.kind) else {
            return SystemToolResult(ok: false, output: "Unknown tool kind: \(call.kind).")
        }
        do { try policy?.require(call) }
        catch { return SystemToolResult(ok: false, output: error.localizedDescription) }
        if call.kind == "conversation_history" { // read-only, never asks
            guard let history else { return SystemToolResult(ok: false, output: "No conversation history available.") }
            let (ok, output) = history.store.history(scope: history.scope, query: call.query, before: call.before, limit: call.limit)
            return SystemToolResult(ok: ok, output: output)
        }
        guard await approve(call) else { return SystemToolResult(ok: false, output: "Denied by user.") }
        do {
            try Task.checkCancellation()
            let (ok, out) = try await dispatch(call)
            return SystemToolResult(ok: ok, output: Self.cap(out))
        } catch is CancellationError {
            return SystemToolResult(ok: false, output: "Cancelled.")
        } catch let e as ToolError {
            return SystemToolResult(ok: false, output: Self.cap(e.message))
        } catch {
            return SystemToolResult(ok: false, output: Self.cap("Error: \(error.localizedDescription)"))
        }
    }

    static func cap(_ s: String) -> String {
        guard s.count > outputCap else { return s }
        return String(s.prefix(outputCap)) + "\n[output truncated: \(s.count) chars, showing first \(outputCap)]"
    }

    static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

    private func need(_ v: String?, _ name: String, _ kind: String) throws -> String {
        guard let v, !v.isEmpty else { throw ToolError("\(kind) requires \"\(name)\".") }
        return v
    }

    private func dispatch(_ c: SystemToolCall) async throws -> (Bool, String) {
        let timeout = min(max(c.timeout ?? 30, 1), 300)
        switch c.kind {
        case "shell":
            return try await Self.process(files.sandbox(["/bin/zsh", "-lc", need(c.command, "command", "shell")]), timeout: timeout)
        case "applescript":
            return try await Self.process(files.sandbox(["/usr/bin/osascript", "-e", need(c.script, "script", "applescript")]), timeout: timeout)
        case "read_file": return (true, try readFile(c))
        case "write_file": return (true, try writeFile(c))
        case "edit_file": return (true, try editFile(c))
        case "glob": return (true, try glob(c))
        case "grep": return try await grep(c, using: Self.ripgrep)
        case "list_dir": return (true, try listDir(c))
        default: return (true, try await webFetch(c))
        }
    }

    // MARK: files

    private func readFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "read_file"))
        guard let text = try? files.text(path) else {
            throw ToolError("Cannot read \(path) (missing or not UTF-8 text).")
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let start = max(c.offset ?? 0, 0), limit = max(c.limit ?? 2000, 1)
        guard start < lines.count else { return "" }
        return lines[start..<(start + min(limit, lines.count - start))].enumerated()
            .map { String(format: "%6d\t", start + $0.offset + 1) + $0.element }.joined(separator: "\n")
    }

    private func writeFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "write_file"))
        guard let content = c.content else { throw ToolError("write_file requires \"content\".") }
        do {
            try files.write(content, to: path)
        } catch { throw ToolError("Cannot write \(path): \(error.localizedDescription)") }
        return "Wrote \(content.utf8.count) bytes to \(path)."
    }

    private func editFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "edit_file"))
        let old = try need(c.old, "old", "edit_file")
        guard let new = c.new else { throw ToolError("edit_file requires \"new\".") }
        guard let text = try? files.text(path) else {
            throw ToolError("Cannot read \(path) (missing or not UTF-8 text).")
        }
        let count = text.components(separatedBy: old).count - 1
        if count == 0 { throw ToolError("old text not found in \(path).") }
        if count > 1 && c.replace_all != true {
            throw ToolError("old text matches \(count) times in \(path); make it unique or set replace_all.")
        }
        let updated = c.replace_all == true ? text.replacingOccurrences(of: old, with: new)
            : text.replacingCharacters(in: text.range(of: old)!, with: new)
        do { try files.write(updated, to: path) }
        catch { throw ToolError("Cannot write \(path): \(error.localizedDescription)") }
        return "Replaced \(c.replace_all == true ? count : 1) occurrence(s) in \(path)."
    }

    private func glob(_ c: SystemToolCall) throws -> String {
        let pattern = try need(c.pattern, "pattern", "glob")
        let root = Self.expand(c.path ?? "~")
        let (directory, meta) = try files.openFile(root, flags: O_RDONLY | O_DIRECTORY)
        defer { try? directory.close() }
        let resolved = try files.checkedPath(directory.fileDescriptor, meta)
        guard let e = FileManager.default.enumerator(atPath: resolved) else { throw ToolError("Cannot list \(root).") }
        let short = pattern.hasPrefix("**/") ? String(pattern.dropFirst(3)) : nil
        func match(_ p: String, _ s: String) -> Bool { fnmatch(p, s, 0) == 0 }
        var hits: [String] = []
        // ponytail: fnmatch without FNM_PATHNAME, so `*` also crosses `/`; fine for agent use.
        while let rel = e.nextObject() as? String {
            guard files.visible((resolved as NSString).appendingPathComponent(rel)) else {
                e.skipDescendants()
                continue
            }
            let ok = pattern.contains("/")
                ? match(pattern, rel) || (short.map { match($0, rel) } ?? false)
                : match(pattern, (rel as NSString).lastPathComponent)
            if ok { hits.append((root as NSString).appendingPathComponent(rel)) }
            if hits.count > Self.matchCap { break }
        }
        if hits.isEmpty { return "No matches." }
        let extra = hits.count > Self.matchCap ? "\n[more than \(Self.matchCap) matches, list cut]" : ""
        return hits.prefix(Self.matchCap).joined(separator: "\n") + extra
    }

    private func listDir(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(c.path ?? "~")
        let (directory, info) = try files.openFile(path, flags: O_RDONLY | O_DIRECTORY)
        defer { try? directory.close() }
        let resolved = try files.checkedPath(directory.fileDescriptor, info)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: resolved) else {
            throw ToolError("Cannot list \(path).")
        }
        return items.sorted().compactMap { name -> String? in
            guard files.visible((resolved as NSString).appendingPathComponent(name)) else { return nil }
            var dir: ObjCBool = false
            FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(name), isDirectory: &dir)
            return dir.boolValue ? name + "/" : name
        }.joined(separator: "\n")
    }

    private static var ripgrep: String? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return (env.split(separator: ":").map { "\($0)/rg" } + ["/opt/homebrew/bin/rg"])
            .first { fm.isExecutableFile(atPath: $0) }
    }

    func grep(_ c: SystemToolCall, using rg: String?) async throws -> (Bool, String) {
        let pattern = try need(c.pattern, "pattern", "grep")
        let path = Self.expand(c.path ?? "~")
        let fm = FileManager.default
        let (root, info) = try files.openFile(path)
        defer { try? root.close() }
        let resolved = try files.checkedPath(root.fileDescriptor, info)
        let deadline = Date().addingTimeInterval(Double(min(max(c.timeout ?? 30, 1), 300)))
        func remaining() throws -> Int {
            guard deadline.timeIntervalSinceNow > 0 else { throw ToolError("Search timed out.") }
            return Int(ceil(deadline.timeIntervalSinceNow))
        }
        // A recursive grep would follow hard links outside the protected roots.
        // Let sandboxed rg discover names (respecting ignore files), then search
        // only batches of checked descriptors, never reopening the names.
        var batch = [(String, FileHandle)]()
        var out = ""
        var truncated = false
        func flush() async throws {
            guard !batch.isEmpty else { return }
            defer { batch.removeAll() }
            let argv = rg.map { [$0, "--no-config", "-nH", "--no-heading", "--max-count", "\(Self.matchCap)", "-e", pattern] }
                ?? ["/usr/bin/grep", "-HnE", "-e", pattern]
            let names = batch.map { "/dev/fd/\($0.1.fileDescriptor)" }
            let (_, result) = try await Self.process(files.sandbox(argv + names), timeout: remaining(),
                                                      exitNote: false, inherit: batch.map { $0.1 })
            let labels = Dictionary(uniqueKeysWithValues: zip(names, batch.map(\.0)))
            for line in result.split(separator: "\n") {
                let prefix = line.prefix { $0 != ":" }
                out += (labels[String(prefix)] ?? String(prefix)) + line.dropFirst(prefix.count) + "\n"
                if out.utf8.count > Self.outputCap * 4 { break }
            }
        }
        if info.st_mode & S_IFMT == S_IFREG {
            batch.append((path, root))
        } else if info.st_mode & S_IFMT == S_IFDIR {
            func add(_ candidate: String) async throws -> Bool {
                try Task.checkCancellation()
                guard let (handle, stat) = try? files.openFile(candidate, flags: O_RDONLY | O_NOFOLLOW),
                      stat.st_mode & S_IFMT == S_IFREG else { return true }
                batch.append((candidate, handle))
                if batch.count == 80 { try await flush() }
                return out.utf8.count <= Self.outputCap * 4
            }
            if let rg {
                let (_, paths) = try await Self.process(files.sandbox([rg, "--no-config", "--no-messages", "--files", "-0", resolved]),
                                                       timeout: remaining(), exitNote: false, outputLimit: 16_777_216)
                truncated = paths.utf8.count >= 16_777_216
                for item in paths.split(separator: "\0", omittingEmptySubsequences: false).dropLast() {
                    if try await !add(String(item)) { break }
                }
            } else if let entries = fm.enumerator(atPath: resolved) {
                while let rel = entries.nextObject() as? String {
                    let candidate = (resolved as NSString).appendingPathComponent(rel)
                    guard files.visible(candidate) else { entries.skipDescendants(); continue }
                    if try await !add(candidate) { break }
                }
            }
        } else { throw ToolError("Choose a regular file or directory.") }
        try await flush()
        if truncated { out += "[Large directory, partial search. Try a narrower path.]" }
        let lines = out.split(separator: "\n")
        if lines.isEmpty { return (true, "No matches.") }
        let extra = lines.count > Self.matchCap ? "\n[\(lines.count) lines, showing \(Self.matchCap)]" : ""
        return (true, lines.prefix(Self.matchCap).joined(separator: "\n") + extra)
    }

    // MARK: web

    private func webFetch(_ c: SystemToolCall) async throws -> String {
        let raw = try need(c.url, "url", "web_fetch")
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { throw ToolError("web_fetch needs an http or https URL.") }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("PandaDive", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let body = String(decoding: data, as: UTF8.self)
        let text = (resp.mimeType ?? "").contains("html") || body.contains("<html") ? Self.htmlToText(body) : body
        guard (200..<400).contains(status) else { throw ToolError("HTTP \(status)\n\(text)") }
        return text
    }

    static func htmlToText(_ html: String) -> String {
        var s = html
        for (p, r) in [("(?is)<(script|style|noscript)\\b.*?</\\1>", " "), ("(?is)<!--.*?-->", " "),
                       ("(?i)<(br|/p|/div|/li|/h[1-6]|/tr)\\b[^>]*>", "\n"), ("(?s)<[^>]+>", " ")] {
            s = s.replacingOccurrences(of: p, with: r, options: .regularExpression)
        }
        for (e, r) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: e, with: r)
        }
        return s.split(separator: "\n").map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    // MARK: processes

    private final class Pid: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var dead = false
        private var finished = false
        private(set) var timedOut = false
        func finish() { lock.withLock { finished = true } }
        // Stop either prevents launch or sees the published process group.
        func launch(_ spawn: (inout pid_t) -> Int32) throws -> (pid_t, Int32) {
            try lock.withLock {
                guard !dead else { throw CancellationError() }
                var child: pid_t = 0
                let result = spawn(&child)
                if result == 0 { pid = child }
                return (child, result)
            }
        }
        func kill(timeout: Bool) {
            lock.withLock {
                dead = true
                if finished { return }
                if timeout { timedOut = true }
                if pid > 0 { _ = Darwin.kill(-pid, SIGKILL) }
            }
        }
    }

    /// Runs argv in its own process group with cwd home; kills the group on timeout or cancellation.
    static func process(_ argv: [String], timeout: Int, exitNote: Bool = true,
                        inherit: [FileHandle] = [], outputLimit: Int = 1_000_000) async throws -> (Bool, String) {
        let box = Pid()
        let result: (Int32, String) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global().async {
                    do { cont.resume(returning: try spawnAndWait(argv, timeout: timeout, box: box, inherit: inherit, outputLimit: outputLimit)) }
                    catch { cont.resume(throwing: error) }
                }
            }
        } onCancel: { box.kill(timeout: false) }
        if Task.isCancelled { throw ToolError("Cancelled.\n\(result.1)") }
        if box.timedOut { throw ToolError("Timed out after \(timeout) s.\n\(result.1)") }
        let out = exitNote ? result.1 + (result.1.isEmpty ? "" : "\n") + "[exit \(result.0)]" : result.1
        return (result.0 == 0, out)
    }

    private static func spawnAndWait(_ argv: [String], timeout: Int, box: Pid, inherit: [FileHandle], outputLimit: Int) throws -> (Int32, String) {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ToolError("pipe failed.") }
        var fa: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&fa); posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
        posix_spawn_file_actions_adddup2(&fa, fds[1], 2)
        posix_spawn_file_actions_addclose(&fa, fds[0])
        posix_spawn_file_actions_addclose(&fa, fds[1])
        for handle in inherit { posix_spawn_file_actions_addinherit_np(&fa, handle.fileDescriptor) }
        posix_spawn_file_actions_addchdir(&fa, NSHomeDirectory())
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        let cargs = argv.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        let handle = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let (pid, rc) = try {
            defer { close(fds[1]) }
            return try box.launch { child in
                posix_spawn(&child, argv[0], &fa, &attr, cargs, environ)
            }
        }()
        guard rc == 0 else { throw ToolError("Cannot start \(argv[0]): \(String(cString: strerror(rc))).") }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) { box.kill(timeout: true) }
        var data = Data()
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            if data.count < outputLimit { data.append(chunk) } // keep draining, stop storing
        }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        box.finish()
        let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (code, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }
}
