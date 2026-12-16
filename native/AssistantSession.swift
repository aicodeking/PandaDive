import AppKit
import Foundation

// One submission owns its listener, approvals and any in-progress screen work.
@MainActor
final class AssistantSession {
    private let settings: VisionSettings
    private let conversation: ConversationStore
    /// The last turns at submission, sent as context; the current turn is not stored yet.
    private var context = [ConversationTurn]()
    private let chat: HarnessAssistant
    private weak var panel: Session?
    private var server: MCPServer?
    private var approvals = [String: CheckedContinuation<Bool, Never>]()
    private var loop: VisionLoop?
    private var screenReader: (any ScreenDriver)?
    private var active = true
    // One instance for MCP and the vision loop, so both honor the approval switch.
    private lazy var tools = SystemTools(approve: ToolApproval.gate { [weak self] call in
        await self?.approve(call) ?? false
    }, conversation: conversation)

    init(panel: Session, discovery: HarnessDiscovery, runner: HarnessProcessRunner?) {
        self.panel = panel
        settings = panel.settings
        conversation = panel.conversation
        chat = HarnessAssistant(settings: panel.settings, discovery: discovery, runner: runner)
    }

    func stop() {
        guard active else { return }
        active = false
        server?.stop()
        server = nil
        loop?.cancel()
        screenReader?.cancel()
        for decision in approvals.values { decision.resume(returning: false) }
        approvals.removeAll()
    }

    func decide(_ id: String, allow: Bool) {
        guard let decision = approvals.removeValue(forKey: id) else { return }
        if let panel, let index = panel.events.firstIndex(where: { $0.id == id }) {
            panel.events[index].status = allow ? .running : .cancelled
        }
        decision.resume(returning: allow)
    }

    private func confirm(_ event: ToolCallEvent) async -> Bool {
        guard active, !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { approvals[event.id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in self?.decide(event.id, allow: false) }
        }
    }

    private func approve(_ call: SystemToolCall) async -> Bool {
        guard active, !Task.isCancelled, let panel else { return false }
        // The panel is hidden while the screen is driven, so ask with an alert there.
        guard settings.mode == .harness, loop == nil else { return Self.alert(call) }
        // Ask on the call's own chip when MCPServer already shows it, so it becomes one approval tab.
        if let i = panel.events.lastIndex(where: { $0.tool == call.kind && $0.status == .running && $0.card == nil && !$0.id.hasPrefix("harness:") }) {
            panel.events[i].status = .needsConfirmation
            return await confirm(panel.events[i])
        }
        let json = (try? JSONEncoder().encode(call)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let title = SystemToolSpec.all.first { $0.name == call.kind }?.title ?? call.kind
        let event = ToolCallEvent(id: "approve:\(UUID().uuidString)", tool: call.kind, title: title,
                                  arguments: json, status: .needsConfirmation)
        panel.events.append(event)
        let allowed = await confirm(event)
        self.panel?.events.removeAll { $0.id == event.id } // the tool's own card shows the result
        return allowed
    }

    private static func alert(_ call: SystemToolCall) -> Bool {
        let alert = NSAlert()
        alert.messageText = call.kind == "shell" || call.kind == "applescript"
            ? "Allow PandaDive to run this \(call.kind == "shell" ? "command" : "AppleScript")?"
            : "Allow PandaDive to change this file?"
        alert.informativeText = String(SystemToolSpec.input(call).prefix(2000))
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Deny")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    func run(_ request: String, history: [ConversationTurn]) async throws -> String {
        defer { stop() }
        try Task.checkCancellation()
        context = history
        if settings.mode != .harness { return try await vision(request).result }
        let toolbox = AppleToolbox(screenText: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await readScreen()
        }, computerUse: { [weak self] goal in
            guard let self else { throw CancellationError() }
            return try await vision(goal)
        }, confirm: { [weak self] event in await self?.confirm(event) ?? false })
        let listener = MCPServer(toolbox: toolbox, systemTools: tools) { [weak self] event in
            guard let self, active, let panel else { return }
            if let i = panel.events.firstIndex(where: { $0.id == event.id }) {
                panel.events[i] = event
            } else {
                panel.events.append(event)
            }
        }
        server = listener
        let attachment = try Self.attach(listener)
        // A failed or cancelled reply is marked so the model doesn't take it as an answer it gave.
        let prior = history.map { (user: $0.user, assistant: $0.status == .ok ? $0.assistant : "[\($0.status.rawValue)] \($0.assistant)") }
        return try await chat.run(prompt: request, history: prior, mcp: attachment, onText: { [weak self] text in
            guard let self, active else { return }
            panel?.response = text
        }, onParts: { [weak self] parts in
            guard let self, active else { return }
            panel?.apply(parts)
        })
    }

    static func attach(_ server: MCPServer) throws -> MCPAttachment {
        guard let binary = Bundle.main.executablePath else {
            throw VisionFailure.notConfigured("Cannot find the PandaDive executable.")
        }
        let command = try server.start().command(appBinary: binary)
        return MCPAttachment(executable: command.executable, args: command.args, env: command.env)
    }

    private func readScreen() async throws -> String {
        guard active, let panel else { throw CancellationError() }
        guard screenReader == nil, loop == nil else { throw VisionFailure.message("Screen in use.") }
        let driver = panel.makeDriver()
        screenReader = driver
        defer { screenReader = nil }
        let jpeg = try await driver.capture().imageJPEG
        try Task.checkCancellation()
        let text = await Task.detached(priority: .userInitiated) {
            ScreenOCR.recognize(jpeg).map(\.text).joined(separator: "\n")
        }.value
        try Task.checkCancellation()
        return text.isEmpty ? "No readable text found." : text
    }

    private func vision(_ goal: String) async throws -> (steps: [String], result: String) {
        guard active, let panel else { throw CancellationError() }
        guard loop == nil, screenReader == nil else { throw VisionFailure.message("Screen in use.") }
        let driver = panel.makeDriver()
        let recorder = RecordingDriver(driver)
        let client = panel.makeClient(settings, panel.secrets)
        if settings.mode == .bambooed { (client as? HTTPVisionClient)?.conversation = context }
        // Trace only real screen runs (not the self-test's fixture driver).
        let agent = VisionLoop(client: client, driver: recorder, tools: tools,
                               trace: driver is MacScreenDriver ? .standard() : nil)
        loop = agent
        agent.onTool = { [weak self] call, result in
            guard let self, active, call.kind == "conversation_history", let panel = self.panel else { return }
            let json = (try? JSONEncoder().encode(call)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            panel.events.append(ToolCallEvent(id: "history:\(UUID().uuidString)", tool: call.kind, title: "Searching history",
                                              arguments: json, status: result.ok ? .succeeded : .failed,
                                              card: .command(kind: call.kind, input: SystemToolSpec.input(call),
                                                             output: result.output, ok: result.ok)))
        }
        agent.onActivity = { [weak self] activity in
            guard let self, active, !Task.isCancelled else { return }
            self.panel?.onActivity(activity)
        }
        (driver as? MacScreenDriver)?.onClick = { [weak self] point in
            guard let self, active, !Task.isCancelled else { return }
            self.panel?.onClick(point)
        }
        if settings.mode == .harness { panel.dismiss() }
        defer {
            loop = nil
            if active && settings.mode == .harness {
                panel.onActivity(nil)
                panel.reveal()
            }
        }
        let answer = try await agent.run(goal: goal, status: { [weak self] status in
            guard let self, active else { return }
            self.panel?.detail = status
        }, onQuota: { [weak self] quota in
            guard let self, active else { return }
            self.panel?.updateQuota(quota)
        })
        return (recorder.steps, answer)
    }
}

// Report only completed actions. The underlying driver still checks every action.
@MainActor
private final class RecordingDriver: ScreenDriver, SettleReporting {
    private let base: any ScreenDriver
    private(set) var steps = [String]()
    init(_ base: any ScreenDriver) { self.base = base }
    func capture() async throws -> VisionObservation { try await base.capture() }
    func cancel() { base.cancel() }
    func takeSettle() -> SettleNote? { (base as? SettleReporting)?.takeSettle() }
    func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
        try await base.perform(action, on: observation)
        steps.append(action.historyLabel)
    }
}
