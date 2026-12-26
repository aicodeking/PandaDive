import Foundation
import CoreGraphics

enum VisionProviderMode: String, Codable, CaseIterable, Sendable {
    case bambooed, local, harness

    var title: String {
        switch self {
        case .bambooed: "Bambooed"
        case .local: "Local model"
        case .harness: "CLI harness"
        }
    }

    /// One line on what each provider brings; shown in the picker, Settings and README.
    var benefit: String {
        switch self {
        case .bambooed: "Web search, system tools and screen actions."
        case .local: "Private and offline. Free, 4 GB download, slower."
        case .harness: "Use your Claude Code, Codex or Gemini subscription."
        }
    }
}

enum HarnessKind: String, Codable, CaseIterable, Sendable {
    case dsh, codex, claude, opencode, gemini, kimi, agy

    var executableName: String { rawValue }

    var displayName: String {
        switch self {
        case .dsh: "DSH (DeepSeek)"
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .gemini: "Gemini CLI"
        case .kimi: "Kimi Code"
        case .agy: "Antigravity"
        }
    }

    var shortLabel: String {
        switch self {
        case .dsh: "DSH"
        case .claude: "Claude"
        case .gemini: "Gemini"
        case .kimi: "Kimi"
        default: displayName
        }
    }
}

enum BambooedEngine: String, Codable, CaseIterable, Sendable {
    case standard, superFast

    var title: String { self == .standard ? "Standard" : "Super Fast" }
    var wireMode: String { self == .standard ? "standard" : "fast" }
    var benefit: String {
        self == .standard ? "Smartest · web search, memory & system tools"
            : "Live H100 streaming · instant actions & low latency"
    }
}

struct VisionSettings: Equatable, Codable, Sendable {
    static let defaultLocalURL = "http://127.0.0.1:8788"
    static let defaultBambooedURL = "https://bambooed.ai"
    private static let settingsKey = "app.pandadive.visionSettings.v1"

    var mode: VisionProviderMode = .bambooed
    var bambooedEngine: BambooedEngine = .standard
    var superFast: Bool { false }
    var localURL = defaultLocalURL
    var bambooedURL = defaultBambooedURL
    var harnessKind: HarnessKind = .dsh
    var harnessModel: String = ""

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: settingsKey),
              let settings = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.settingsKey)
        }
    }
}

// Keep the synthesized memberwise initializer for callers and migrate v1 settings in place.
extension VisionSettings {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mode = try fields.decode(VisionProviderMode.self, forKey: .mode)
        // The streaming engine is retired. Keep the rest of an existing profile intact.
        bambooedEngine = .standard
        localURL = try fields.decode(String.self, forKey: .localURL)
        bambooedURL = try fields.decode(String.self, forKey: .bambooedURL)
        harnessKind = try fields.decodeIfPresent(HarnessKind.self, forKey: .harnessKind) ?? .dsh
        harnessModel = try fields.decodeIfPresent(String.self, forKey: .harnessModel) ?? ""
    }
}

protocol SecretStore: Sendable {
    func read(account: String) throws -> String?
    func write(_ value: String, account: String) throws
    func delete(account: String) throws
}

/// Secrets as a JSON object {account: value} in a 0600 file inside a 0700 directory.
/// ponytail: plain file, not Keychain, so ad-hoc-signed rebuilds never trigger Keychain prompts.
final class FileSecretStore: SecretStore, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PandaDive", isDirectory: true)) {
        self.directory = directory
    }

    var fileURL: URL { directory.appendingPathComponent("secrets.json") }

    /// A missing, unreadable or corrupt file reads as empty (signed out).
    private func load() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let values = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return values
    }

    private func save(_ values: [String: String]) throws {
        let manager = FileManager.default
        let temp = directory.appendingPathComponent(".secrets-\(UUID().uuidString).json")
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let data = try JSONEncoder().encode(values)
            guard manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard rename(temp.path, fileURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? manager.removeItem(at: temp)
            throw VisionFailure.message("PandaDive couldn’t save your sign-in (\(error.localizedDescription)).")
        }
    }

    func read(account: String) throws -> String? { lock.withLock { load()[account] } }

    func write(_ value: String, account: String) throws {
        try lock.withLock {
            var values = load()
            values[account] = value
            try save(values)
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            var values = load()
            guard values.removeValue(forKey: account) != nil else { return }
            try save(values)
        }
    }
}

final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func read(account: String) throws -> String? { lock.withLock { values[account] } }
    func write(_ value: String, account: String) throws { lock.withLock { values[account] = value } }
    func delete(account: String) throws { lock.withLock { values[account] = nil } }
}

struct VisionQuota: Equatable, Codable, Sendable {
    struct FastQuota: Equatable, Codable, Sendable {
        var available, metered: Bool?
        var monthlyLimit, monthlyUsed, monthlyRemaining, rpmLimit, maxStepsPerTask: Int?
        var pricePerStepUSD: Double?
        var gpuCapReached: Bool?

        enum CodingKeys: String, CodingKey {
            case available, metered
            case monthlyLimit = "monthly_limit", monthlyUsed = "monthly_used", monthlyRemaining = "monthly_remaining"
            case rpmLimit = "rpm_limit", maxStepsPerTask = "max_steps_per_task"
            case pricePerStepUSD = "price_per_step_usd", gpuCapReached = "gpu_cap_reached"
        }
    }

    let plan: String
    let monthlyLimit, monthlyUsed, monthlyRemaining: Int
    // Server mirrors monthly values here for old clients; daily caps are gone.
    var dailyLimit, dailyUsed, dailyRemaining: Int?
    var metered = false
    var creditsUSD = 0.0
    var gpuCapReached = false
    var fast: FastQuota?
    var starterStepsRemaining: Int?

    enum CodingKeys: String, CodingKey {
        case plan, metered, fast
        case starterStepsRemaining = "starter_steps_remaining"
        case monthlyLimit = "monthly_limit", monthlyUsed = "monthly_used", monthlyRemaining = "monthly_remaining"
        case dailyLimit = "daily_limit", dailyUsed = "daily_used", dailyRemaining = "daily_remaining"
        case creditsUSD = "credits_usd", gpuCapReached = "gpu_cap_reached"
    }

    func summaryLine(for engine: BambooedEngine) -> String {
        guard engine == .superFast else { return summaryLine }
        if fast?.gpuCapReached ?? gpuCapReached { return "\(plan) · Monthly GPU limit reached" }
        if fast?.metered ?? metered { return "\(plan) · \(String(format: "$%.2f", creditsUSD)) in credits" }
        if fast?.available == false { return "\(plan) · Super Fast unavailable" }
        guard let left = fast?.monthlyRemaining else { return "\(plan) · Super Fast limits unavailable" }
        return "\(plan) · \(left.formatted(.number.locale(Locale(identifier: "en_US")))) Super Fast steps left this month"
    }

    var summaryLine: String {
        if gpuCapReached { return "\(plan) · Monthly GPU limit reached" }
        if metered { return "\(plan) · \(String(format: "$%.2f", creditsUSD)) in credits" }
        return "\(plan) · \(monthlyRemaining) steps left this month"
    }
}

extension VisionQuota {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        starterStepsRemaining = try fields.decodeIfPresent(Int.self, forKey: .starterStepsRemaining)
        fast = try fields.decodeIfPresent(FastQuota.self, forKey: .fast)
        plan = try fields.decode(String.self, forKey: .plan)
        monthlyLimit = try fields.decode(Int.self, forKey: .monthlyLimit)
        monthlyUsed = try fields.decode(Int.self, forKey: .monthlyUsed)
        monthlyRemaining = try fields.decode(Int.self, forKey: .monthlyRemaining)
        dailyLimit = try fields.decodeIfPresent(Int.self, forKey: .dailyLimit)
        dailyUsed = try fields.decodeIfPresent(Int.self, forKey: .dailyUsed)
        dailyRemaining = try fields.decodeIfPresent(Int.self, forKey: .dailyRemaining)
        metered = try fields.decodeIfPresent(Bool.self, forKey: .metered) ?? false
        creditsUSD = try fields.decodeIfPresent(Double.self, forKey: .creditsUSD) ?? 0
        gpuCapReached = try fields.decodeIfPresent(Bool.self, forKey: .gpuCapReached) ?? false
    }
}

enum VisionAction: Equatable, Sendable {
    /// Seconds a single wait may last; longer requests are clamped.
    static let maxWaitSeconds = 60.0
    static let minWaitSeconds = 0.2
    /// Most intermediate points a drag path may have.
    static let maxPathPoints = 20

    static func clampWait(_ seconds: Double) -> Double { min(maxWaitSeconds, max(minWaitSeconds, seconds)) }

    // Modifiers are canonical names (cmd, ctrl, opt, shift), held during the click or drag.
    case leftClick(x: Double, y: Double, modifiers: [String] = [])
    case doubleClick(x: Double, y: Double, modifiers: [String] = [])
    case rightClick(x: Double, y: Double, modifiers: [String] = [])
    case tripleClick(x: Double, y: Double, modifiers: [String] = [])
    case middleClick(x: Double, y: Double)
    /// Moves the pointer without clicking (hover).
    case move(x: Double, y: Double)
    /// Press at (x, y), pass through `path` in order, release at (toX, toY).
    case drag(x: Double, y: Double, toX: Double, toY: Double, path: [CGPoint] = [], modifiers: [String] = [])
    case type(text: String, submit: Bool)
    case key(keys: [String])
    /// dy positive is down, dx positive is right.
    case scroll(x: Double?, y: Double?, dy: Int, dx: Int = 0)
    case openURL(String)
    case openApp(String)
    case wait(seconds: Double)
    case answer(String)
    case done(success: Bool, text: String)
    /// A Bambooed system tool (shell, read_file, ...); runs through SystemTools, never the ScreenDriver.
    case tool(SystemToolCall)
    /// Canonical JSON keeps heterogeneous arguments Sendable and comparable for loop detection.
    case appTool(name: String, arguments: Data)

    // Keep typed contents and URL paths and queries out of step history.
    var historyLabel: String {
        func held(_ modifiers: [String]) -> String { modifiers.isEmpty ? "" : " holding " + modifiers.joined(separator: "+") }
        return switch self {
        case let .leftClick(x, y, m): "Click (\(x), \(y))" + held(m)
        case let .doubleClick(x, y, m): "Double-click (\(x), \(y))" + held(m)
        case let .rightClick(x, y, m): "Right-click (\(x), \(y))" + held(m)
        case let .tripleClick(x, y, m): "Triple-click (\(x), \(y))" + held(m)
        case let .middleClick(x, y): "Middle-click (\(x), \(y))"
        case let .move(x, y): "Hover (\(x), \(y))"
        case let .drag(x, y, toX, toY, path, m):
            "Drag (\(x), \(y)) → (\(toX), \(toY))" + (path.isEmpty ? "" : " via \(path.count) points") + held(m)
        case let .type(_, submit): submit ? "Type and submit" : "Type"
        case let .key(keys): "Press " + keys.joined(separator: "+")
        case let .scroll(_, _, dy, dx): dx == 0 ? "Scroll \(dy)" : dy == 0 ? "Scroll sideways \(dx)" : "Scroll \(dy), sideways \(dx)"
        case let .openURL(raw): "Open " + (URL(string: raw)?.host ?? "URL")
        case let .openApp(name): "Open \(name)"
        case let .wait(seconds): "Wait \(seconds)s"
        case .answer: "Answer"
        case let .done(success, _): success ? "Done" : "Stopped"
        case let .appTool(name, _): "App tool: \(name)"
        case let .tool(call): "\(call.kind): \(call.summary)"
        }
    }
}

enum VisionURLValidator {
    static func validatePublicHTTPS(_ raw: String) -> URL? {
        validated(raw, allowLoopbackHTTP: false)
    }

    static func validateServerURL(_ raw: String, allowLoopbackHTTP: Bool) -> URL? {
        guard let url = validated(raw, allowLoopbackHTTP: allowLoopbackHTTP),
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    static func localServerURL(_ raw: String) -> URL? {
        guard let url = validateServerURL(raw, allowLoopbackHTTP: true),
              let host = url.host(percentEncoded: true)?.lowercased(),
              ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else { return nil }
        return url
    }

    private static func validated(_ raw: String, allowLoopbackHTTP: Bool) -> URL? {
        guard raw.utf8.count <= 4096,
              let decoded = raw.removingPercentEncoding,
              !decoded.contains("\\"),
              decoded.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              let url = URL(string: raw, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(),
              let parsedHost = url.host(percentEncoded: true)?.lowercased(),
              url.user == nil, url.password == nil,
              raw.lowercased().hasPrefix(scheme + "://") else { return nil }

        // Match the authority verbatim so escapes or malformed ports cannot change its meaning.
        let host = parsedHost == "::1" ? "[::1]" : parsedHost
        let authority = raw.dropFirst(scheme.count + 3).prefix { !"/?#".contains($0) }.lowercased()
        if let port = url.port {
            guard (1...65535).contains(port), authority == "\(host):\(port)" else { return nil }
        } else if authority != host { return nil }

        if allowLoopbackHTTP, ["localhost", "127.0.0.1", "[::1]"].contains(host) {
            return scheme == "http" || scheme == "https" ? url : nil
        }

        // Require DNS names, excluding IP literals and alternate numeric address spellings.
        // This is a syntax check only. It cannot predict DNS answers or redirects.
        guard scheme == "https", host.utf8.count <= 253,
              host.range(of: #"\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z"#,
                         options: .regularExpression) != nil,
              let suffix = host.split(separator: ".").last,
              !["localhost", "local", "internal", "lan", "home", "invalid", "test", "example",
                "onion", "arpa", "private", "localdomain"].contains(suffix) else { return nil }
        return url
    }
}

enum VisionKeyValidator {
    private static let aliases = [
        "command": "cmd", "control": "ctrl", "option": "opt", "alt": "opt",
        "enter": "return", "esc": "escape", "delete": "forwarddelete", "forward_delete": "forwarddelete",
        "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down"
    ]
    private static let namedKeys: Set<String> = [
        "return", "escape", "tab", "space", "backspace", "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown", "forwarddelete",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"
    ]
    static let modifierNames: Set<String> = ["cmd", "ctrl", "opt", "shift"]

    /// Held modifiers for a click or drag: 0-4 distinct names, canonical order-preserving; nil if any is unknown.
    static func normalizeModifiers(_ raw: [String]) -> [String]? {
        let names = raw.map {
            let name = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return aliases[name] ?? name
        }
        guard names.count <= 4, names.allSatisfy(modifierNames.contains), Set(names).count == names.count else { return nil }
        return names
    }

    static func normalizeCombo(_ rawKeys: [String]) -> (modifiers: [String], key: String)? {
        guard (1...5).contains(rawKeys.count) else { return nil }
        let keys = rawKeys.map {
            let name = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return aliases[name] ?? name
        }
        let modifiers = Array(keys.dropLast())
        guard let key = keys.last,
              namedKeys.contains(key) ||
                (key.utf8.count == 1 && "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./\u{60}".contains(key)),
              modifiers.allSatisfy(modifierNames.contains),
              Set(modifiers).count == modifiers.count else { return nil }
        // Also reject supersets and permutations of quit, logout, lock and force-quit.
        if modifiers.contains("cmd") && (key == "q" || (key == "escape" && modifiers.contains("opt"))) {
            return nil
        }
        return (modifiers, key)
    }
}

struct VisionObservation: Equatable, Sendable {
    let imageJPEG, thumbnailJPEG: Data
    let screenWidth, screenHeight: Int
    let displayOriginX, displayOriginY: Double
    let activeApp, windowTitle: String
    // Screen dimensions are in points. PDV3 headers describe the encoded pixels.
    var jpegWidth, jpegHeight: Int?
}

extension SystemToolCall {
    /// The main argument on one short line, e.g. the command or path.
    var summary: String {
        let raw = switch kind {
        case "shell": command
        case "applescript": "AppleScript"
        case "glob", "grep": [pattern, path].compactMap { $0 }.joined(separator: " in ")
        case "web_fetch": url
        case "conversation_history": query ?? "earlier messages"
        default: path
        }
        let words = (raw ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > 80 ? words.prefix(79) + "…" : words
    }
}

/// The previous tool action's result, sent with the next Bambooed step.
struct VisionToolOutput: Equatable, Sendable {
    static let cap = 8000
    let kind: String
    let result: SystemToolResult
    var name: String? = nil // only for app_tool
}

/// Only executable actions can enter a ScreenDriver batch. A request for the user
/// owns the whole step, even if the server also returns a batch.
enum VisionDirective: Equatable, Sendable {
    case action(VisionAction)
    case askUser(question: String, options: [String])
    case handOff(reason: String, message: String)

    var action: VisionAction? {
        if case .action(let value) = self { return value }
        return nil
    }
}

enum VisionNotes {
    static func bounded(_ notes: [String]) -> [String] {
        let cleaned = notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return cleaned.filter { !$0.isEmpty }.suffix(5).map { note in
            // Match Bambooed's code-point limit, including non-BMP characters.
            String(note.unicodeScalars.prefix(500))
        }
    }
}

struct VisionStepResult: Equatable, Sendable {
    let model: String
    let thought: String
    let directive: VisionDirective
    var action: VisionAction? { directive.action }
    var quota: VisionQuota? = nil
    /// Optional batch (1-3 actions, run in order); nil means run `action` alone.
    var actions: [VisionAction]? = nil

    static let maxActions = 3
}

extension VisionStepResult {
    init(model: String, thought: String, action: VisionAction, quota: VisionQuota? = nil, actions: [VisionAction]? = nil) {
        self.init(model: model, thought: thought, directive: .action(action), quota: quota, actions: actions)
    }
}

enum VisionFailure: LocalizedError, Equatable {
    case screenRecording, accessibility
    case notConfigured(String), authRequired(String), paymentRequired(String), quotaExceeded(String)
    case network(String), message(String)

    var errorDescription: String? {
        switch self {
        case .screenRecording:
            "Allow PandaDive in System Settings → Privacy & Security → Screen & System Audio Recording, then click Relaunch."
        case .accessibility:
            "Allow PandaDive in System Settings → Privacy & Security → Accessibility."
        case .notConfigured(let detail): "Check your PandaDive settings. \(detail)"
        case .authRequired(let detail): "Sign in to Bambooed. \(detail)"
        case .paymentRequired(let detail): "Check your Bambooed subscription or credits. \(detail)"
        case .quotaExceeded(let detail): "Bambooed usage limit reached. \(detail)"
        case .network(let detail): "Couldn’t reach the vision server. \(detail)"
        case .message(let detail): detail
        }
    }
}

@MainActor protocol VisionClient: AnyObject {
    var fastStepMode: Bool { get }
    var taskLimit: Int { get }
    func beginRun(goal: String) async
    func pushLiveFrame(_ jpeg: Data, width: Int, height: Int) async
    func endRun() async
    func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
              history: [String], stepNumber: Int) async throws -> VisionStepResult
    /// Bambooed also receives the previous tool result and instructions entered mid-run.
    func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
              stepNumber: Int, toolOutput: VisionToolOutput?, userNotes: [String]) async throws -> VisionStepResult
    /// Opens the connection ahead of the first step. Must never throw or block the task.
    func warmUp() async
}

extension VisionClient {
    var fastStepMode: Bool { false }
    var taskLimit: Int { fastStepMode ? 100 : 75 }
    func beginRun(goal: String) async {}
    func pushLiveFrame(_ jpeg: Data, width: Int, height: Int) async {}
    func endRun() async {}
    func warmUp() async {}

    func step(goal: String, latest: VisionObservation, priorJPEG: Data?, history: [String],
              stepNumber: Int, toolOutput: VisionToolOutput?, userNotes: [String]) async throws -> VisionStepResult {
        try await step(goal: goal, latest: latest, priorJPEG: priorJPEG, history: history, stepNumber: stepNumber)
    }
}

// Carry a run's tap through capture decorators (including RecordingDriver).
@MainActor final class LiveFrameTap {
    typealias Handler = @Sendable (Data, Int, Int) -> Void
    @TaskLocal static var current: LiveFrameTap?
    let forward: Handler
    var detach: () -> Void = {}
    init(_ forward: @escaping Handler) { self.forward = forward }
}

@MainActor protocol ScreenDriver: AnyObject {
    func capture() async throws -> VisionObservation
    /// Waits for the screen to settle after the previous action, then runs the held-input guard and acts.
    func perform(_ action: VisionAction, on observation: VisionObservation) async throws
    func cancel()
}
