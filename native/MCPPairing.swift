import Combine
import CryptoKit
import Darwin
import Foundation
import Security

// Only the relay needs to read a bearer credential. The registry stores SHA-256 digests.
struct MCPFiles {
    static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PandaDive/MCP", isDirectory: true)
    let root: URL
    var socketPath: String { root.appendingPathComponent("mcp.sock").path }
    var registry: URL { root.appendingPathComponent("clients.json") }

    func checkDirectory(create: Bool = false) throws {
        if create {
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if mkdir(root.path, 0o700) != 0 && errno != EEXIST { try LocalSocket.check(-1) }
        }
        var info = stat()
        try LocalSocket.check(lstat(root.path, &info))
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o777 == 0o700 else { throw POSIXError(.EACCES) }
    }

    func tokenPath(_ id: String) throws -> String {
        guard UUID(uuidString: id)?.uuidString == id else { throw POSIXError(.EINVAL) }
        return root.appendingPathComponent(id + ".token").path
    }

    func newToken(_ id: String) throws -> Data {
        var token = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &token) == errSecSuccess else { throw POSIXError(.EIO) }
        // A binary marker also keeps the credential out of UTF-8 file readers.
        try writePrivate(Data([0xff, 0]) + token, to: tokenPath(id))
        return Data(token)
    }

    func saveRegistry(_ data: Data) throws {
        let staging = root.appendingPathComponent(UUID().uuidString + ".tmp").path
        try writePrivate(data, to: staging)
        defer { unlink(staging) }
        try LocalSocket.check(rename(staging, registry.path))
    }

    private func writePrivate(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        try LocalSocket.check(fd)
        defer { close(fd) }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        } catch {
            unlink(path)
            throw error
        }
    }

    func readToken(_ id: String) throws -> Data {
        let fd = open(try tokenPath(id), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        try LocalSocket.check(fd)
        defer { close(fd) }
        var info = stat()
        try LocalSocket.check(fstat(fd, &info))
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o777 == 0o600, info.st_size == 34 else { throw POSIXError(.EACCES) }
        var bytes = [UInt8](repeating: 0, count: 34)
        guard read(fd, &bytes, 34) == 34, bytes.starts(with: [0xff, 0]) else { throw POSIXError(.EIO) }
        return Data(bytes.dropFirst(2))
    }

    func removeToken(_ id: String) throws {
        if unlink(try tokenPath(id)) != 0 && errno != ENOENT { try LocalSocket.check(-1) }
    }
}

enum MCPGroup: String, CaseIterable, Codable {
    case appleRead, appleChange, filesRead, filesWrite, web, shell, appleScript, computerUse

    // Positive list: adding a tool to the harness never grants it to existing clients.
    static func group(for name: String) -> Self? {
        switch name {
        case "calendar_events", "reminders_list", "contacts_search", "notes_search", "notes_read",
             "mail_recent", "mail_search", "music_now_playing", "shortcuts_list", "system_info",
             "clipboard_read", "screen_read", "mail_selected", "browser_tab": .appleRead
        case "calendar_create_event", "reminders_create", "reminders_complete", "notes_create",
             "calendar_update", "calendar_delete", "message_draft", "mail_compose_draft",
             "music_control", "shortcuts_run", "open_app", "open_url", "clipboard_write": .appleChange
        case "file_read_text", "files_search", "pdf_search", "read_file", "glob", "grep", "list_dir": .filesRead
        case "write_file", "edit_file": .filesWrite
        case "web_fetch": .web
        case "shell": .shell
        case "applescript": .appleScript
        case "computer_use": .computerUse
        default: nil
        }
    }

    var mutates: Bool { self != .appleRead && self != .filesRead && self != .web }
}

struct MCPClient: Identifiable, Codable {
    let id: String
    let name: String
    fileprivate let digest: Data
    var groups: Set<MCPGroup> = [.appleRead]
    var lastUsed: Date?

    func configuration(executable: String) throws -> String {
        let config = ["mcpServers": ["pandadive": ["command": executable, "args": ["--mcp-client", id]] as [String: Any]]]
        return String(decoding: try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]),
                      as: UTF8.self)
    }
}

@MainActor
final class MCPPairing: ObservableObject {
    static let shared = MCPPairing()
    typealias Approval = @MainActor (_ client: String, _ tool: String, _ arguments: String) async -> Bool
    typealias ComputerUse = @MainActor (String, SystemTools) async throws -> (steps: [String], result: String)

    private struct Registry: Codable {
        var enabled = false
        var clients = [MCPClient]()
    }
    @Published private var state = Registry()
    @Published private(set) var problem: String?
    var clients: [MCPClient] { state.clients }
    var enabled: Bool { state.enabled }
    var running: Bool { listener != nil }
    var screenBusy: @MainActor () -> Bool = { false }
    var screenText: @MainActor () async throws -> String = { throw POSIXError(.ENOTSUP) }
    var computerUse: ComputerUse = { _, _ in throw POSIXError(.ENOTSUP) }
    fileprivate var toolFiles: ToolFilePrivacy {
        let parent = files.root.deletingLastPathComponent()
        return ToolFilePrivacy(extra: parent.lastPathComponent == "PandaDive" ? parent : files.root)
    }
    private let files: MCPFiles
    private let approval: Approval
    @Published private var listener: DispatchSourceRead?
    private var lock: Int32 = -1
    private var peers = [Int32: MCPPeer]()
    private var prompts = [String: [ContinuousClock.Instant]]()
    private var pending = Set<String>()
    private var loadFailed = false

    init(directory: URL = MCPFiles.directory, approval: @escaping Approval = MCPApprovalPanel.ask) {
        self.approval = approval
        files = MCPFiles(root: directory)
        do {
            try files.checkDirectory()
            state = try JSONDecoder().decode(Registry.self, from: Data(contentsOf: files.registry))
            guard Set(clients.map(\.id)).count == clients.count,
                  clients.allSatisfy({ UUID(uuidString: $0.id)?.uuidString == $0.id && $0.digest.count == 32 })
            else { throw POSIXError(.EINVAL) }
        } catch POSIXError.ENOENT {
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            state = Registry()
            loadFailed = true
            problem = "Cannot read the private MCP directory or client list. Check permissions in Application Support."
        }
    }

    isolated deinit { stop() }

    private func save(_ next: Registry) throws {
        guard !loadFailed else { throw POSIXError(.EACCES) }
        try files.checkDirectory(create: true)
        try files.saveRegistry(JSONEncoder().encode(next))
        state = next
    }

    func startIfEnabled() {
        guard enabled else { return }
        do { try start() }
        catch { problem = "Could not start the MCP server. \(error.localizedDescription)" }
    }

    func setEnabled(_ value: Bool) throws {
        var next = state
        next.enabled = value
        if value {
            try start()
            do { try save(next) } catch { stop(); throw error }
        } else {
            stop()
            try save(next)
        }
        problem = nil
    }

    @discardableResult
    func add(name: String) throws -> MCPClient {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil,
              !clients.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame })
        else { throw POSIXError(.EINVAL) }
        try files.checkDirectory(create: true)
        let id = UUID().uuidString
        let digest = SHA256.hash(data: try files.newToken(id))
        let client = MCPClient(id: id, name: name, digest: Data(digest))
        var next = state
        next.clients.append(client)
        do { try save(next) } catch { try? files.removeToken(id); throw error }
        return client
    }

    func setGroups(_ groups: Set<MCPGroup>, for id: String) throws {
        guard let i = clients.firstIndex(where: { $0.id == id }) else { throw POSIXError(.ENOENT) }
        var next = state
        next.clients[i].groups = groups
        try save(next)
        disconnect(id)
    }

    func revoke(_ id: String) throws {
        guard clients.contains(where: { $0.id == id }) else { throw POSIXError(.ENOENT) }
        var next = state
        next.clients.removeAll { $0.id == id }
        // Disconnect before touching disk. A storage error must never leave a
        // previously authenticated session (or its pending approval) active.
        disconnect(id)
        prompts[id] = nil
        do { try save(next) } catch {
            state = next
            problem = "Access revoked for this session only. Check the private MCP directory before restarting PandaDive."
            throw error
        }
        try files.removeToken(id)
    }

    private func disconnect(_ id: String) {
        for peer in peers.values.filter({ $0.clientID == id }) { peer.closeConnection() }
    }

    private func start() throws {
        guard listener == nil else { return }
        guard !loadFailed else { throw POSIXError(.EACCES) }
        try files.checkDirectory(create: true)
        // Serialize stale socket cleanup with any other copy of the app.
        let lock = open(files.root.appendingPathComponent("server.lock").path,
                        O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try LocalSocket.check(lock)
        let fd: Int32
        do {
            let path = files.socketPath
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw POSIXError(.EEXIST) }
                try LocalSocket.check(unlink(path))
            }
            fd = try LocalSocket.open(path, listenForClients: true)
            if chmod(path, 0o600) != 0 {
                close(fd)
                unlink(path)
                throw POSIXError(.EACCES)
            }
        } catch {
            close(lock)
            throw error
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.acceptClients(fd) }
        }
        source.setCancelHandler { close(fd) }
        self.lock = lock
        listener = source
        source.activate()
    }

    func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        for peer in Array(peers.values) { peer.closeConnection() }
        unlink(files.socketPath)
        close(lock)
        lock = -1
    }

    private func acceptClients(_ fd: Int32) {
        guard listener?.handle == UInt(fd) else { return }
        for _ in 0..<16 {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard peers.count < 32, LocalSocket.sameUser(client), (try? LocalSocket.configure(client)) != nil else {
                close(client)
                continue
            }
            let peer = MCPPeer(fd: client, pairing: self) { [weak self] in self?.peers[client] = nil }
            peers[client] = peer
            peer.start()
        }
    }

    func authenticate(_ hello: [String: String]) -> MCPAccess? {
        guard running, enabled, hello.count == 2, let id = hello["client"], let encoded = hello["token"] else { return nil }
        let token = Data(base64Encoded: encoded) ?? Data()
        let digest = Data(SHA256.hash(data: token))
        let index = clients.firstIndex { $0.id == id }
        let expected = index.map { clients[$0].digest } ?? Data(repeating: 0, count: 32)
        let equal = digest.withUnsafeBytes { a in
            expected.withUnsafeBytes { b in timingsafe_bcmp(a.baseAddress!, b.baseAddress!, 32) == 0 }
        }
        guard equal, token.count == 32, let index else { return nil }
        markUsed(index)
        return MCPAccess(pairing: self, clientID: id)
    }

    fileprivate func markUsed(_ index: Int) {
        // Coalesce reconnects and bursts of tool calls into one disk write per minute.
        guard (clients[index].lastUsed ?? .distantPast).timeIntervalSinceNow <= -60 else { return }
        var next = state
        next.clients[index].lastUsed = Date()
        do { try save(next) } catch { problem = "Could not save the last use of this MCP client." }
    }

    fileprivate func approve(_ client: MCPClient, _ tool: String, _ arguments: String) async -> String? {
        let id = client.id
        guard !pending.contains(id) else { return "Approval already open for this client. Wait for a decision." }
        let now = ContinuousClock.now
        var recent = (prompts[id] ?? []).filter { $0 > now - .seconds(60) }
        guard recent.count < 10 else { return "Approval limit reached (10 per minute). Try again later." }
        recent.append(now)
        prompts[id] = recent
        pending.insert(id)
        defer { pending.remove(id) }
        guard await approval(client.name, tool, arguments), !Task.isCancelled else { return "Denied by user." }
        return nil
    }
}

// One instance per authenticated connection. A peer serializes its calls. Prompt
// accounting lives on MCPPairing so opening more connections never resets it.
@MainActor
final class MCPAccess {
    let clientID: String
    private weak var pairing: MCPPairing?
    private(set) var denial: String?
    private var client: MCPClient? {
        guard !Task.isCancelled, let pairing, pairing.running, pairing.enabled else { return nil }
        return pairing.clients.first { $0.id == clientID }
    }

    init(pairing: MCPPairing, clientID: String) {
        self.pairing = pairing
        self.clientID = clientID
    }

    func allows(_ name: String) -> Bool {
        guard let group = MCPGroup.group(for: name) else { return false }
        return client?.groups.contains(group) == true
    }

    lazy var systemTools = SystemTools(files: pairing?.toolFiles ?? .init(), approve: { [weak self] call in
        await self?.authorize(call) ?? false
    })

    lazy var toolbox = AppleToolbox(files: pairing?.toolFiles ?? .init(), screenText: { [weak self] in
        guard let self, allows("screen_read"), let pairing else { throw CancellationError() }
        return try await pairing.screenText()
    }, computerUse: { [weak self] goal in
        guard let self, allows("computer_use"), let pairing else { throw CancellationError() }
        return try await pairing.computerUse(goal, systemTools)
    }, confirm: { [weak self] event in
        await self?.ask(event.tool, event.arguments) ?? false
    })

    func prepare(_ name: String, _ args: [String: Any]) async -> Bool {
        denial = nil
        guard allows(name), let pairing, let i = pairing.clients.firstIndex(where: { $0.id == clientID }) else { return false }
        if (name == "computer_use" || name == "screen_read") && pairing.screenBusy() {
            denial = "PandaDive is busy. Try again later."
            return false
        }
        pairing.markUsed(i)
        // SystemTools asks after decoding, including calls nested inside computer_use.
        if SystemTools.kinds.contains(name) { return true }
        guard let spec = toolbox.specs.first(where: { $0.name == name }) else { return false }
        if ["file_read_text", "pdf_search"].contains(name), !pairing.toolFiles.visible(SystemTools.expand(args["path"] as? String ?? "~")) { return false }
        // AppleToolbox confirms most writes itself after validation. Some actions
        // (e.g. music_control, open_app, open_url) do not normally prompt.
        if !spec.confirm, MCPGroup.group(for: name)?.mutates == true {
            guard let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes])
            else { return false }
            return await ask(name, String(decoding: data, as: UTF8.self))
        }
        return true
    }

    private func authorize(_ call: SystemToolCall) async -> Bool {
        guard allows(call.kind), let group = MCPGroup.group(for: call.kind), let pairing else { return false }
        if group == .filesRead || group == .filesWrite {
            let path = SystemTools.expand(call.path ?? "~")
            guard path.hasPrefix("/"), pairing.toolFiles.visible(path) else { return false }
            if call.kind == "read_file", let limit = call.limit, limit > Int.max - max(0, call.offset ?? 0) { return false }
        }
        guard group.mutates else { return true }
        guard let data = try? JSONEncoder().encode(call) else { return false }
        return await ask(call.kind, String(decoding: data, as: UTF8.self))
    }

    private func ask(_ name: String, _ arguments: String) async -> Bool {
        guard let client, allows(name), let pairing else { return false }
        denial = await pairing.approve(client, name, arguments)
        return denial == nil && allows(name)
    }
}
