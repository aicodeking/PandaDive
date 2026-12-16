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

final class SystemTools: Sendable {
    static let kinds: Set<String> = ["shell", "applescript", "read_file", "write_file", "edit_file",
                                     "glob", "grep", "list_dir", "web_fetch", "conversation_history"]
    static let outputCap = 8000
    static let matchCap = 200

    private let approve: @Sendable (SystemToolCall) async -> Bool
    private let conversation: ConversationStore?

    init(approve: @escaping @Sendable (SystemToolCall) async -> Bool = { _ in true },
         conversation: ConversationStore? = nil) {
        self.approve = approve
        self.conversation = conversation
    }

    func run(_ call: SystemToolCall) async -> SystemToolResult {
        guard Self.kinds.contains(call.kind) else {
            return SystemToolResult(ok: false, output: "Unknown tool kind: \(call.kind).")
        }
        if call.kind == "conversation_history" { // read-only, never asks
            guard let conversation else { return SystemToolResult(ok: false, output: "No conversation history available.") }
            let (ok, output) = conversation.history(query: call.query, before: call.before, limit: call.limit)
            return SystemToolResult(ok: ok, output: output)
        }
        guard await approve(call) else { return SystemToolResult(ok: false, output: "Denied by user.") }
        do {
            let (ok, out) = try await dispatch(call)
            return SystemToolResult(ok: ok, output: Self.cap(out))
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
            return try await Self.process(["/bin/zsh", "-lc", need(c.command, "command", "shell")], timeout: timeout)
        case "applescript":
            return try await Self.process(["/usr/bin/osascript", "-e", need(c.script, "script", "applescript")], timeout: timeout)
        case "read_file": return (true, try readFile(c))
        case "write_file": return (true, try writeFile(c))
        case "edit_file": return (true, try editFile(c))
        case "glob": return (true, try glob(c))
        case "grep": return try await grep(c)
        case "list_dir": return (true, try listDir(c))
        default: return (true, try await webFetch(c))
        }
    }

    // MARK: files

    private func readFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "read_file"))
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw ToolError("Cannot read \(path) (missing or not UTF-8 text).")
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let start = max(c.offset ?? 0, 0), limit = max(c.limit ?? 2000, 1)
        guard start < lines.count else { return "" }
        return lines[start..<min(start + limit, lines.count)].enumerated()
            .map { String(format: "%6d\t", start + $0.offset + 1) + $0.element }.joined(separator: "\n")
    }

    private func writeFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "write_file"))
        guard let content = c.content else { throw ToolError("write_file requires \"content\".") }
        do {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        } catch { throw ToolError("Cannot write \(path): \(error.localizedDescription)") }
        return "Wrote \(content.utf8.count) bytes to \(path)."
    }

    private func editFile(_ c: SystemToolCall) throws -> String {
        let path = Self.expand(try need(c.path, "path", "edit_file"))
        let old = try need(c.old, "old", "edit_file")
        guard let new = c.new else { throw ToolError("edit_file requires \"new\".") }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw ToolError("Cannot read \(path) (missing or not UTF-8 text).")
        }
        let count = text.components(separatedBy: old).count - 1
        if count == 0 { throw ToolError("old text not found in \(path).") }
        if count > 1 && c.replace_all != true {
            throw ToolError("old text matches \(count) times in \(path); make it unique or set replace_all.")
        }
        let updated = c.replace_all == true ? text.replacingOccurrences(of: old, with: new)
            : text.replacingCharacters(in: text.range(of: old)!, with: new)
        do { try updated.write(toFile: path, atomically: true, encoding: .utf8) }
        catch { throw ToolError("Cannot write \(path): \(error.localizedDescription)") }
        return "Replaced \(c.replace_all == true ? count : 1) occurrence(s) in \(path)."
    }

    private func glob(_ c: SystemToolCall) throws -> String {
        let pattern = try need(c.pattern, "pattern", "glob")
        let root = Self.expand(c.path ?? "~")
        guard let e = FileManager.default.enumerator(atPath: root) else { throw ToolError("Cannot list \(root).") }
        let short = pattern.hasPrefix("**/") ? String(pattern.dropFirst(3)) : nil
        func match(_ p: String, _ s: String) -> Bool { fnmatch(p, s, 0) == 0 }
        var hits: [String] = []
        // ponytail: fnmatch without FNM_PATHNAME, so `*` also crosses `/`; fine for agent use.
        while let rel = e.nextObject() as? String {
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
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            throw ToolError("Cannot list \(path).")
        }
        return items.sorted().map { name -> String in
            var dir: ObjCBool = false
            FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(name), isDirectory: &dir)
            return dir.boolValue ? name + "/" : name
        }.joined(separator: "\n")
    }

    private func grep(_ c: SystemToolCall) async throws -> (Bool, String) {
        let pattern = try need(c.pattern, "pattern", "grep")
        let path = Self.expand(c.path ?? "~")
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { throw ToolError("No such path: \(path).") }
        let env = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let rg = (env.split(separator: ":").map { "\($0)/rg" } + ["/opt/homebrew/bin/rg"])
            .first { fm.isExecutableFile(atPath: $0) }
        let argv = rg.map { [$0, "-n", "--no-heading", "--max-count", "\(Self.matchCap)", "-e", pattern, path] }
            ?? ["/usr/bin/grep", "-rnE", "-e", pattern, path]
        let (_, out) = try await Self.process(argv, timeout: min(max(c.timeout ?? 30, 1), 300), exitNote: false)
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
        func set(_ p: pid_t) -> Bool { lock.withLock { pid = p; return !dead } }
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
    static func process(_ argv: [String], timeout: Int, exitNote: Bool = true) async throws -> (Bool, String) {
        let box = Pid()
        let result: (Int32, String) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                DispatchQueue.global().async {
                    do { cont.resume(returning: try spawnAndWait(argv, timeout: timeout, box: box)) }
                    catch { cont.resume(throwing: error) }
                }
            }
        } onCancel: { box.kill(timeout: false) }
        if Task.isCancelled { throw ToolError("Cancelled.\n\(result.1)") }
        if box.timedOut { throw ToolError("Timed out after \(timeout) s.\n\(result.1)") }
        let out = exitNote ? result.1 + (result.1.isEmpty ? "" : "\n") + "[exit \(result.0)]" : result.1
        return (result.0 == 0, out)
    }

    private static func spawnAndWait(_ argv: [String], timeout: Int, box: Pid) throws -> (Int32, String) {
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
        posix_spawn_file_actions_addchdir(&fa, NSHomeDirectory())
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        let cargs = argv.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, argv[0], &fa, &attr, cargs, environ)
        close(fds[1])
        guard rc == 0 else { close(fds[0]); throw ToolError("Cannot start \(argv[0]): \(String(cString: strerror(rc))).") }
        if !box.set(pid) { box.kill(timeout: false) }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(timeout)) { box.kill(timeout: true) }
        let handle = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        var data = Data()
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            if data.count < 1_000_000 { data.append(chunk) } // keep draining, stop storing
        }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        box.finish()
        let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return (code, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }
}
