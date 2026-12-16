import Foundation
import FoundationModels

enum AssistantEvent: Sendable {
    case status(String), frame(Data), answer(String), source(String), finished, failure(String)
}

private enum AssistantError: Error {
    case invalidResponse, unavailable
}

private func site(_ address: String) -> String? {
    guard address.utf16.count <= 2048,
          let url = URL(string: address, encodingInvalidCharacters: false),
          url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
          url.port == nil || url.port == 443,
          let host = url.host?.lowercased(), !host.isEmpty else { return nil }
    return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

private struct DriverRequest: Encodable {
    struct Goal: Encodable {
        let mode = "web"
        let url: String
        let steps: [WebStep]
        let limit = 100
    }

    let type = "start"
    let goal: Goal
}

private struct DriverMessage: Decodable {
    let type: String
    let steps: [String]?
    let jpeg, message, url: String?
    let evidence: [String]?

    func events(host: String) throws -> [AssistantEvent] {
        switch type {
        case "running": return [.status("Browsing…")]
        case "plan":
            if let steps, !steps.isEmpty { return [.status(steps.joined(separator: " → "))] }
        case "step":
            if let message { return [.status(message)] }
        case "frame":
            if let jpeg, let data = Data(base64Encoded: jpeg), data.starts(with: [0xff, 0xd8]) {
                return [.frame(data)]
            }
        case "blocked", "error": return [.failure(message ?? "Browsing stopped.")]
        case "done":
            if let url, site(url) == host, let message, !message.isEmpty,
               let evidence, !evidence.isEmpty,
               evidence.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return [.answer(([message] + evidence).joined(separator: "\n\n")), .source(url), .finished]
            }
        default: break
        }
        throw AssistantError.invalidResponse
    }
}

// Serialize startup and shutdown separately from the blocking stdout reader.
private actor Driver {
    private let process: Process
    private var input: FileHandle?
    private var stopped = false

    init(_ process: Process) { self.process = process }

    static func bundled() throws -> Process {
        guard let resources = Bundle.main.resourceURL else { throw AssistantError.unavailable }
        let script = resources.appendingPathComponent("engine/pilot_driver.mjs")
        guard FileManager.default.isReadableFile(atPath: script.path) else { throw AssistantError.unavailable }
        let child = Process()
        child.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/node")
        child.currentDirectoryURL = script.deletingLastPathComponent()
        // Keep import.meta.url equivalent to argv[1] even under /tmp or another link.
        child.arguments = ["--preserve-symlinks-main", script.path]
        child.environment = [
            "PLAYWRIGHT_BROWSERS_PATH": resources.appendingPathComponent("browsers").path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        ]
        return child
    }

    func start(url: String, task: [WebStep]) throws -> FileHandle {
        guard !stopped, !Task.isCancelled else { throw CancellationError() }
        let request = DriverRequest(goal: .init(url: url, steps: task))
        let line = try JSONEncoder().encode(request) + Data([10])
        let stdin = Pipe(), stdout = Pipe()
        let writer = stdin.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw AssistantError.unavailable }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try process.run()
        input = writer
        try writer.write(contentsOf: line)
        return stdout.fileHandleForReading
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        guard let input else { return }
        try? input.write(contentsOf: Data("{\"type\":\"stop\"}\n".utf8))
        try? input.close()
        // Allow the driver's final capture and bounded browser teardown to finish.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [process] in
            if process.isRunning { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    nonisolated func read(url: String, task: [WebStep], host: String,
                          deliver: @MainActor ([AssistantEvent]) -> Void) async throws {
        let output = try await start(url: url, task: task)
        defer { try? output.close() }
        var line = Data()
        let decoder = JSONDecoder()
        // A pipe read must return as soon as a partial buffer is available.
        // Waiting for the full buffer would stall short status lines until EOF.
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = Darwin.read(output.fileDescriptor, &buffer, 65536)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            // Drain final frames during cancellation so the driver can close Chromium.
            if Task.isCancelled { continue }
            var rest = buffer.prefix(count)
            while let end = rest.firstIndex(of: 10) {
                if Task.isCancelled { break }
                line.append(contentsOf: rest[..<end])
                rest = rest[(end + 1)...]
                let message = try decoder.decode(DriverMessage.self, from: line)
                line.removeAll(keepingCapacity: true)
                let events = try message.events(host: host)
                await deliver(events)
                if ["done", "blocked", "error"].contains(message.type) { return }
            }
            if Task.isCancelled { continue }
            line.append(contentsOf: rest)
            guard line.count <= 8 * 1024 * 1024 else { throw AssistantError.invalidResponse }
        }
        throw AssistantError.invalidResponse
    }
}

@MainActor final class AssistantEngine {
    typealias Emit = @MainActor (AssistantEvent) -> Void
    private let makeProcess: () throws -> Process
    private var work: Task<Void, Never>?
    private var callback: Emit?
    private var current = UUID()

    init() { makeProcess = Driver.bundled }
    init(testProcess: @escaping () throws -> Process) { makeProcess = testProcess }
    deinit { work?.cancel() }

    func cancel() {
        work?.cancel()
        send(.failure("Cancelled."), current)
    }

    private func send(_ event: AssistantEvent, _ id: UUID) {
        guard current == id, let callback else { return }
        switch event {
        case .failure, .finished:
            self.callback = nil
            work = nil
        default: break
        }
        callback(event)
    }

    private func begin(_ emit: @escaping Emit) -> UUID? {
        let previous = callback
        work?.cancel()
        work = nil
        let id = UUID()
        current = id
        callback = emit
        previous?(.failure("Cancelled."))
        // A terminal callback may synchronously start or cancel another request.
        return current == id && callback != nil ? id : nil
    }

    func ask(_ prompt: String, emit: @escaping Emit) {
        guard let id = begin(emit) else { return }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return send(.failure("Enter a question."), id)
        }
        work = Task { [weak self] in
            guard !Task.isCancelled else { return }
            switch SystemLanguageModel.default.availability {
            case .available: break
            case .unavailable(.appleIntelligenceNotEnabled):
                self?.send(.failure("Enable Apple Intelligence in System Settings for local answers."), id)
                return
            case .unavailable(.modelNotReady):
                self?.send(.failure("The on-device model is still preparing. Try again later."), id)
                return
            default:
                self?.send(.failure("Apple Intelligence is unavailable on this Mac."), id)
                return
            }
            do {
                let session = LanguageModelSession()
                var answer = ""
                for try await snapshot in session.streamResponse(to: prompt) {
                    try Task.checkCancellation()
                    answer = snapshot.content
                    self?.send(.answer(answer), id)
                }
                guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AssistantError.invalidResponse
                }
                self?.send(.finished, id)
            } catch {
                self?.send(.failure("Couldn’t answer on this Mac. Try a shorter or different question."), id)
            }
        }
        send(.status("Thinking on this Mac…"), id)
    }

    func browse(url: String, task: [WebStep], emit: @escaping Emit) {
        guard let id = begin(emit) else { return }
        guard let host = site(url), (1...8).contains(task.count),
              task.reduce(0, { $0 + $1.text.utf16.count }) <= 500,
              task.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !task.dropLast().contains(where: { $0.kind == .answer }) else {
            return send(.failure("Use a public HTTPS URL and 1–8 nonempty steps totaling up to 500 characters. Put any answer step last."), id)
        }
        guard let process = try? makeProcess() else {
            return send(.failure("The bundled browser engine is missing."), id)
        }
        let driver = Driver(process)
        work = Task { [weak self] in
            await withTaskCancellationHandler {
                do {
                    try await driver.read(url: url, task: task, host: host) { events in
                        for event in events { self?.send(event, id) }
                    }
                } catch {
                    self?.send(.failure("Couldn’t verify a result from the bundled browser."), id)
                }
                await driver.stop()
            } onCancel: {
                Task { await driver.stop() }
            }
        }
        send(.status("Starting browser…"), id)
    }
}
