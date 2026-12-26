import Foundation

@MainActor
private final class FakeChild: LocalChild {
    let spec: LocalModelManager.Launch
    let onLine: @MainActor (String) -> Void
    let onExit: @MainActor (Int32) -> Void
    var terminated = false
    init(_ spec: LocalModelManager.Launch, _ onLine: @escaping @MainActor (String) -> Void,
         _ onExit: @escaping @MainActor (Int32) -> Void) {
        self.spec = spec; self.onLine = onLine; self.onExit = onExit
    }
    func terminate() { terminated = true }
}

@MainActor
private final class Rig {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pd-local-\(UUID().uuidString)")
    var children: [FakeChild] = []
    var healthy = false
    var free: Int64? = 100 * LocalModelManager.gigabyte
    var tools = true
    var cached = true
    lazy var manager: LocalModelManager = {
        let m = LocalModelManager(
            root: root, resources: URL(fileURLWithPath: "/fixture"),
            launch: { [weak self] spec, line, exit in
                let child = FakeChild(spec, line, exit)
                self?.children.append(child)
                return child
            },
            health: { [weak self] _ in self?.healthy == true ? "mps" : nil },
            freeBytes: { [weak self] in self?.free },
            toolsAvailable: { [weak self] in self?.tools ?? false },
            snapshotCached: { [weak self] in self?.cached ?? false },
            pause: { await Task.yield() })
        m.startLimit = 50
        return m
    }()

    /// Pretends the setup script finished writing the venv and marker.
    func markInstalled() throws {
        let bin = root.appendingPathComponent(".venv-local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin.appendingPathComponent("python").path, contents: Data(),
                                       attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: root.appendingPathComponent(".installed").path, contents: Data())
    }

    func settle() async { for _ in 0..<20 { await Task.yield() } }
    deinit { try? FileManager.default.removeItem(at: root) }
}

@main
@MainActor
private struct LocalModelManagerTests {
    static func main() async throws {
        var count = 0
        func passed(_ name: String) { count += 1; print("PASS \(name)") }

        // Progress parsing
        precondition(LocalModelManager.parseProgress("PROGRESS 0.15 Installing PyTorch…")! == (0.15, "Installing PyTorch…"))
        precondition(LocalModelManager.parseProgress("PROGRESS 1.5 nope") == nil)
        precondition(LocalModelManager.parseProgress("Collecting torch") == nil)
        precondition(LocalModelManager.parseProgress("PROGRESS x y") == nil)
        passed("progress parsing")

        // Initial states
        do {
            let rig = Rig()
            precondition(rig.manager.state == .notInstalled)
            precondition(rig.manager.downloadLabel == "0.8 GB")
            rig.cached = false
            precondition(rig.manager.downloadLabel == "4.3 GB")
            let none = Rig(); none.tools = false
            precondition(none.manager.state == .needsTools)
            none.manager.install()
            precondition(none.manager.state == .needsTools && none.children.isEmpty)
            passed("initial states and missing Python")
        }

        // Disk check
        do {
            let rig = Rig()
            rig.cached = false
            rig.free = 4 * LocalModelManager.gigabyte
            rig.manager.install()
            precondition(rig.manager.state == .failed("Needs 5 GB free disk space.") && rig.children.isEmpty)
            rig.cached = true
            rig.manager.install()
            precondition(rig.children.count == 1)
            passed("free disk space check")
        }

        // Install → progress → installed → auto-start → ready
        do {
            let rig = Rig()
            rig.manager.install()
            let installer = rig.children[0]
            precondition(installer.spec.arguments == ["/fixture/setup-local-model.sh", "--target", rig.root.path])
            installer.onLine("PROGRESS 0.4 Installing…")
            precondition(rig.manager.state == .installing(progress: 0.4, step: "Installing…"))
            try rig.markInstalled()
            installer.onExit(0)
            precondition(rig.manager.state == .starting)
            await rig.settle()
            precondition(rig.children.count == 2)
            let server = rig.children[1]
            precondition(server.spec.arguments == ["-B", "local_vmodel.py", "--port", "8788"])
            precondition(server.spec.environment["HF_HUB_OFFLINE"] == "1")
            rig.healthy = true
            await rig.settle()
            precondition(rig.manager.state == .ready && !rig.manager.external)
            rig.manager.stop()
            precondition(server.terminated && rig.manager.state == .installed)
            passed("install, progress, auto-start and stop")
        }

        // Install failure keeps the last output line, cancel returns to notInstalled
        do {
            let rig = Rig()
            rig.manager.install()
            rig.children[0].onLine("error: no space")
            rig.children[0].onExit(1)
            precondition(rig.manager.state == .failed("error: no space"))
            rig.manager.install()
            rig.manager.cancelInstall()
            precondition(rig.children[1].terminated && rig.manager.state == .notInstalled)
            rig.children[1].onExit(15)
            precondition(rig.manager.state == .notInstalled)
            passed("install failure and cancel")
        }

        do {
            let rig = Rig()
            rig.healthy = true
            rig.manager.url = "https://example.com"
            do { try await rig.manager.ensureReady(); preconditionFailure() } catch VisionFailure.notConfigured {}
            rig.manager.start()
            await rig.settle()
            precondition(!rig.manager.external && rig.children.isEmpty)
            passed("reject remote Local URLs before a health request")
        }

        // External server: used, not owned
        do {
            let rig = Rig()
            rig.healthy = true
            try await rig.manager.ensureReady()
            precondition(rig.manager.state == .ready && rig.manager.external && rig.children.isEmpty)
            rig.manager.stop()
            precondition(rig.children.isEmpty)
            passed("external server detection")
        }

        // Not installed: ensureReady asks for an install
        do {
            let rig = Rig()
            do { try await rig.manager.ensureReady(); preconditionFailure() } catch let failure as VisionFailure {
                guard case .notConfigured = failure else { preconditionFailure() }
            }
            precondition(rig.manager.state == .notInstalled && rig.children.isEmpty)
            passed("request without install")
        }

        // Restart once on crash, then fail
        do {
            let rig = Rig()
            try rig.markInstalled()
            precondition(rig.manager.state == .installed)
            let waiting = Task { try await rig.manager.ensureReady() }
            await rig.settle()
            rig.healthy = true
            try await waiting.value
            precondition(rig.children.count == 1)
            rig.healthy = false
            rig.children[0].onExit(9)
            await rig.settle()
            precondition(rig.children.count == 2 && rig.manager.state == .starting)
            rig.healthy = true
            await rig.settle()
            precondition(rig.manager.state == .ready)
            rig.healthy = false
            rig.children[1].onLine("RuntimeError: MPS out of memory")
            rig.children[1].onExit(1)
            await rig.settle()
            precondition(rig.children.count == 2 && rig.manager.state == .failed("RuntimeError: MPS out of memory"))
            rig.manager.retry()
            await rig.settle()
            precondition(rig.children.count == 3)
            passed("restart once on crash, then Retry")
        }

        // Start timeout
        do {
            let rig = Rig()
            try rig.markInstalled()
            rig.manager.start()
            await rig.settle()
            for _ in 0..<200 { await Task.yield() }
            precondition(rig.manager.state == .failed("The local model did not become ready."))
            precondition(rig.children[0].terminated)
            passed("start timeout stops the child")
        }

        // Real line splitting
        let buffer = LocalModelManager.LineBuffer()
        precondition(buffer.append(Data("PROGRESS 0.1 A\nhal".utf8)) == ["PROGRESS 0.1 A"])
        precondition(buffer.append(Data("f\r\n".utf8)) == ["half", ""])
        passed("line buffer")

        print("LocalModelManager: \(count) passed, 0 failed, 0 skipped, 0 filtered")
    }
}
