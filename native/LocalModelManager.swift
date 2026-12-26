import Foundation

/// A running child process the manager can stop.
@MainActor protocol LocalChild: AnyObject { func terminate() }

/// Installs the bundled local model and keeps its loopback server running.
@MainActor
final class LocalModelManager: ObservableObject {
    enum State: Equatable {
        case notInstalled, needsTools
        case installing(progress: Double, step: String)
        case installed, starting, ready
        case failed(String)
    }

    struct Launch {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let directory: URL
    }
    typealias Launcher = @MainActor (Launch, _ onLine: @escaping @MainActor (String) -> Void,
                                     _ onExit: @escaping @MainActor (Int32) -> Void) throws -> LocalChild

    static let model = "mPLUG/GUI-Owl-1.5-2B-Instruct"
    static let revision = "528ceaec795bbfbe6103bd79e03db849feadfb24"
    static let gigabyte: Int64 = 1_000_000_000

    @Published private(set) var state: State = .notInstalled
    @Published private(set) var external = false
    var url = VisionSettings.defaultLocalURL

    let root: URL
    let resources: URL
    private let launch: Launcher
    private let health: @MainActor (URL) async -> String?
    private let freeBytes: @MainActor () -> Int64?
    private let toolsAvailable: @MainActor () -> Bool
    private let snapshotCached: @MainActor () -> Bool
    private let pause: @MainActor () async -> Void
    private var installer: LocalChild?
    private var server: LocalChild?
    private var startTask: Task<Void, Never>?
    private var restarted = false
    private var lastLines: [String] = []
    /// Polls of `pause` before a start counts as failed (default 0.5 s × 600 = 5 min).
    var startLimit = 600

    init(root: URL = LocalModelManager.defaultRoot, resources: URL = LocalModelManager.bundledResources,
         launch: @escaping Launcher = LocalModelManager.spawn,
         health: @escaping @MainActor (URL) async -> String? = LocalModelManager.probe,
         freeBytes: @escaping @MainActor () -> Int64? = LocalModelManager.homeFreeBytes,
         toolsAvailable: @escaping @MainActor () -> Bool = LocalModelManager.hasPython,
         snapshotCached: @escaping @MainActor () -> Bool = LocalModelManager.hasCachedSnapshot,
         pause: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(500)) }) {
        self.root = root
        self.resources = resources
        self.launch = launch
        self.health = health
        self.freeBytes = freeBytes
        self.toolsAvailable = toolsAvailable
        self.snapshotCached = snapshotCached
        self.pause = pause
        refresh()
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".installed").path)
            && FileManager.default.isExecutableFile(atPath: python) && snapshotCached()
    }
    var downloadLabel: String { snapshotCached() ? "0.8 GB" : "4.3 GB" }
    private var python: String { root.appendingPathComponent(".venv-local/bin/python").path }
    private var requiredBytes: Int64 { (snapshotCached() ? 2 : 5) * Self.gigabyte }

    func refresh() {
        guard installer == nil, server == nil else { return }
        state = isInstalled ? .installed : toolsAvailable() ? .notInstalled : .needsTools
    }

    // MARK: Install

    func install() {
        guard installer == nil else { return }
        if case .ready = state { return }
        guard toolsAvailable() else { state = .needsTools; return }
        if let free = freeBytes(), free < requiredBytes {
            let need = Double(requiredBytes) / Double(Self.gigabyte)
            state = .failed(String(format: "Needs %.0f GB free disk space.", need))
            return
        }
        lastLines = []
        state = .installing(progress: 0, step: "Preparing…")
        let script = resources.appendingPathComponent("setup-local-model.sh").path
        do {
            installer = try launch(Launch(executable: "/bin/sh", arguments: [script, "--target", root.path],
                                          environment: Self.environment, directory: resources),
                                   { [weak self] line in self?.installerLine(line) },
                                   { [weak self] code in self?.installerExit(code) })
        } catch {
            state = .failed("Could not start the installer: \(error.localizedDescription)")
        }
    }

    func cancelInstall() {
        guard let installer else { return }
        self.installer = nil
        installer.terminate()
        refresh()
    }

    /// Parses `PROGRESS <0..1> <step>` lines from setup-local-model.sh.
    static func parseProgress(_ line: String) -> (Double, String)? {
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count == 3, parts[0] == "PROGRESS", let value = Double(parts[1]),
              (0...1).contains(value) else { return nil }
        return (value, String(parts[2]))
    }

    private func installerLine(_ line: String) {
        guard installer != nil else { return }
        if let (progress, step) = Self.parseProgress(line) {
            state = .installing(progress: progress, step: step)
        } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
            lastLines = Array((lastLines + [line]).suffix(3))
        }
    }

    private func installerExit(_ code: Int32) {
        guard installer != nil else { return }  // Cancelled.
        installer = nil
        if code == 0 && isInstalled {
            state = .installed
            start()
        } else {
            state = .failed(lastLines.last ?? "Install failed (exit \(code)).")
        }
    }

    // MARK: Server

    /// Starts the server unless one already answers. No-op while installing or running.
    func start() {
        guard startTask == nil, installer == nil else { return }
        if case .ready = state { return }
        state = .starting
        startTask = Task { [weak self] in await self?.boot() }
    }

    func retry() {
        restarted = false
        if isInstalled { start() } else { install() }
    }

    private func boot() async {
        // A crash restart replaces startTask; the cancelled run must not clear its successor.
        defer { if !Task.isCancelled { startTask = nil } }
        guard let base = VisionURLValidator.localServerURL(url) else {
            state = .failed("The local model URL is not a loopback address.")
            return
        }
        if server == nil, await health(base) != nil {
            external = true
            state = .ready
            return
        }
        external = false
        guard isInstalled else { refresh(); return }
        guard let host = base.host, ["127.0.0.1", "localhost"].contains(host) else {
            state = .failed("The local model URL is not a loopback address.")
            return
        }
        if server == nil {
            lastLines = []
            do {
                server = try launch(Launch(executable: python,
                                           arguments: ["-B", "local_vmodel.py", "--port", String(base.port ?? 8788)],
                                           environment: Self.environment.merging(["HF_HUB_OFFLINE": "1"]) { $1 },
                                           directory: root),
                                    { [weak self] line in self?.serverLine(line) },
                                    { [weak self] code in self?.serverExit(code) })
            } catch {
                state = .failed("Could not start the local model: \(error.localizedDescription)")
                return
            }
        }
        for _ in 0..<startLimit {
            guard !Task.isCancelled, server != nil, state == .starting else { return }
            if await health(base) != nil, server != nil, state == .starting {
                state = .ready
                return
            }
            await pause()
        }
        guard state == .starting else { return }
        stop()
        state = .failed("The local model did not become ready.")
    }

    private func serverLine(_ line: String) {
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { lastLines = Array((lastLines + [line]).suffix(3)) }
    }

    private func serverExit(_ code: Int32) {
        guard server != nil else { return }  // Stopped on purpose.
        server = nil
        startTask?.cancel()
        startTask = nil
        if !restarted {
            restarted = true
            state = .installed
            start()
        } else {
            state = .failed(lastLines.last ?? "The local model stopped (exit \(code)).")
        }
    }

    /// Stops an owned server. External servers are left alone.
    func stop() {
        startTask?.cancel()
        startTask = nil
        let child = server
        server = nil
        child?.terminate()
        if let installer {
            self.installer = nil
            installer.terminate()
        }
        refresh()
    }

    /// Waits until the server answers, starting it if needed.
    func ensureReady() async throws {
        guard let base = VisionURLValidator.localServerURL(url) else {
            throw VisionFailure.notConfigured("Local Model needs a loopback URL.")
        }
        if case .ready = state, external, await health(base) == nil {
            external = false
            state = .installed
        }
        if state == .ready { return }
        if installer == nil, startTask == nil {
            if case .failed = state { restarted = false }
            start()
        }
        // ponytail: polls state; switch to continuations if 0.5 s latency matters.
        while true {
            try Task.checkCancellation()
            switch state {
            case .ready: return
            case .notInstalled, .installed:
                throw VisionFailure.notConfigured("Install the local model from the model menu, then try again.")
            case .needsTools:
                throw VisionFailure.notConfigured("Install the Command Line Tools to set up the local model.")
            case .failed(let message): throw VisionFailure.notConfigured(message)
            case .installing, .starting: await pause()
            }
        }
    }

    // MARK: Real dependencies

    nonisolated static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PandaDive/LocalModel", isDirectory: true)
    }

    /// Contents/Resources/LocalModel in the app; the source tree for swiftc test runs.
    nonisolated static var bundledResources: URL {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("LocalModel"),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("setup-local-model.sh").path) {
            return bundled
        }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private static let searchPaths = [NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin",
                                      "/opt/homebrew/bin", "/usr/local/bin"]
    static let environment: [String: String] = [
        "PATH": (searchPaths + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":"),
        "HOME": NSHomeDirectory(), "PYTHONUNBUFFERED": "1", "PYTORCH_ENABLE_MPS_FALLBACK": "1"
    ].merging(ProcessInfo.processInfo.environment.filter { ["HF_HOME", "HF_HUB_CACHE", "TMPDIR"].contains($0.key) }) { $1 }

    static func hasPython() -> Bool {
        // /usr/bin/python3 is only a stub until the Command Line Tools are installed.
        let candidates = searchPaths.flatMap { ["\($0)/uv", "\($0)/python3"] } + [
            "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/python3"]
        return candidates.contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func installCommandLineTools() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["--install"]
        try? process.run()
    }

    static func hasCachedSnapshot() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let hub = env["HF_HUB_CACHE"] ?? (env["HF_HOME"].map { $0 + "/hub" }
            ?? NSHomeDirectory() + "/.cache/huggingface/hub")
        let snapshot = "\(hub)/models--\(model.replacingOccurrences(of: "/", with: "--"))/snapshots/\(revision)"
        return ["config.json", "tokenizer.json", "preprocessor_config.json", "model.safetensors"]
            .allSatisfy { FileManager.default.fileExists(atPath: "\(snapshot)/\($0)") }
    }

    static func homeFreeBytes() -> Int64? {
        let values = try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Returns the device reported by /healthz, or nil if nothing healthy answers.
    static func probe(_ base: URL) async -> String? {
        var request = URLRequest(url: base.appendingPathComponent("healthz"), timeoutInterval: 2)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["ok"] as? Bool != false, json["model"] is String else { return nil }
        return json["mode"] as? String ?? json["device"] as? String ?? "ready"
    }

    final class Child: LocalChild {
        let process: Process
        init(_ process: Process) { self.process = process }
        func terminate() {
            // The child leads its own process group, so pip/uv grandchildren stop too.
            if process.isRunning { kill(-process.processIdentifier, SIGTERM) }
        }
    }

    static func spawn(_ spec: Launch, onLine: @escaping @MainActor (String) -> Void,
                      onExit: @escaping @MainActor (Int32) -> Void) throws -> LocalChild {
        let process = Process()
        // setpgrp lets terminate() signal the whole tree; exec keeps the pid.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "setpgrp(0,0); exec @ARGV or die $!", spec.executable] + spec.arguments
        process.environment = spec.environment
        process.currentDirectoryURL = spec.directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            for line in buffer.append(data) { Task { @MainActor in onLine(line) } }
        }
        process.terminationHandler = { process in
            let code = process.terminationStatus
            Task { @MainActor in onExit(code) }
        }
        try process.run()
        return Child(process)
    }

    final class LineBuffer: @unchecked Sendable {
        private var pending = Data()
        private let lock = NSLock()
        func append(_ data: Data) -> [String] {
            lock.lock(); defer { lock.unlock() }
            pending.append(data)
            var lines: [String] = []
            while let end = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                lines.append(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                pending.removeSubrange(pending.startIndex...end)
            }
            return lines
        }
    }
}
