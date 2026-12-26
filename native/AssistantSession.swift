import AppKit
import Foundation

// One submission owns its listener, approvals and any in-progress screen work.
@MainActor
final class AssistantSession {
    private let settings: VisionSettings
    private let conversation: ConversationStore
    let scope: ConversationScope
    /// The last turns at submission, sent as context; the current turn is not stored yet.
    private let context: [ConversationTurn]
    private let chat: HarnessAssistant
    private weak var panel: Session?
    private var server: MCPServer?
    let policy: RoutinePolicy?
    private var loop: VisionLoop?
    private var screenReader: (any ScreenDriver)?
    private var active = true
    // One instance for MCP and the vision loop, so both honor the approval switch.
    private lazy var tools = SystemTools(approve: ToolApproval.gate(defaults: panel?.defaults ?? .standard) { [weak self] call in
        await self?.approve(call) ?? false
    }, conversation: conversation, scope: scope, policy: policy)

    init(panel: Session, discovery: HarnessDiscovery, runner: HarnessProcessRunner?,
         routine: RoutineRun? = nil) {
        self.panel = panel
        var config = panel.settings
        if let routine { config.mode = routine.mode }
        settings = config
        // Scheduled Bambooed runs are read-only even for imported routines
        // with old screen or write grants. Manual runs retain normal approvals.
        policy = config.mode == .bambooed && routine?.policy != nil ? RoutinePolicy() : routine?.policy
        conversation = panel.conversation
        scope = ConversationScope(mode: settings.mode.rawValue, shareChats: panel.shareChatsBetweenModes)
        context = conversation.recent(scope: scope)
        chat = HarnessAssistant(settings: settings, discovery: discovery, runner: runner)
    }

    func stop() {
        guard active else { return }
        active = false
        server?.stop()
        server = nil
        loop?.cancel()
        screenReader?.cancel()
        panel?.cancelApprovals()
    }

    private func confirm(_ event: ToolCallEvent) async -> Bool {
        guard active, !Task.isCancelled, let panel else { return false }
        return await panel.confirm(event)
    }

    private func approve(_ call: SystemToolCall) async -> Bool {
        guard active, !Task.isCancelled, let panel else { return false }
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

    func run(_ request: String) async throws -> String {
        defer { stop() }
        try Task.checkCancellation()
        guard active else { throw CancellationError() }
        if settings.mode == .local { return try await vision(request).result }
        if settings.mode == .harness && policy != nil { try settings.harnessKind.checkScheduledSupport() }
        let toolbox = AppleToolbox(policy: policy, screenText: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await readScreen()
        }, computerUse: { [weak self] goal in
            guard let self else { throw CancellationError() }
            return try await vision(goal)
        }, confirm: { [weak self] event in await self?.confirm(event) ?? false },
           native: panel?.appNative, command: panel?.appCommand)
        if settings.mode == .bambooed { return try await vision(request, toolbox: toolbox).result }
        let listener = MCPServer(toolbox: toolbox, systemTools: tools) { [weak self] event in
            self?.receive(event)
        }
        server = listener
        let attachment = try Self.attach(listener)
        // A failed or cancelled reply is marked so the model doesn't take it as an answer it gave.
        let prior = context.map { (user: $0.user, assistant: $0.status == .ok ? $0.assistant : "[\($0.status.rawValue)] \($0.assistant)") }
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
        let driver = panel.guardedDriver()
        screenReader = driver
        defer { screenReader = nil }
        return try await Session.recognizeScreen(using: driver)
    }

    private func receive(_ event: ToolCallEvent) {
        guard active, let panel else { return }
        panel.receive(event)
    }

    private func vision(_ goal: String, toolbox: AppleToolbox? = nil) async throws -> (steps: [String], result: String) {
        guard active, let panel else { throw CancellationError() }
        guard loop == nil, screenReader == nil else { throw VisionFailure.message("Screen in use.") }
        if settings.mode == .local, VisionURLValidator.localServerURL(settings.localURL) == nil {
            throw VisionFailure.notConfigured("Local Model needs a loopback URL.")
        }
        let driver = panel.guardedDriver(localRun: settings.mode == .local)
        let recorder = RecordingDriver(driver)
        let client = panel.makeClient(settings, panel.secrets)
        (client as? CLIVisionClient)?.scheduled = policy != nil
        var offeredTools = Set<String>()
        var appTool: VisionLoop.AppTool?
        if settings.mode == .bambooed, let toolbox {
            let offers = toolbox.stepTools
            let names = Set(offers.compactMap { $0["name"] })
            offeredTools = names.union(SystemTools.kinds)
            if let http = client as? HTTPVisionClient {
                http.conversation = context
                http.appTools = offers
            }
            appTool = { [weak self] name, data in
                guard let self, active, !Task.isCancelled, names.contains(name), data.count <= 8192,
                      let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return SystemToolResult(ok: false, output: "Invalid or unavailable app tool.")
                }
                let output = await toolbox.call(name, args, id: "app:\(UUID())", onEvent: receive)
                return SystemToolResult(ok: !output.isError, output: String(output.text.unicodeScalars.prefix(VisionToolOutput.cap)))
            }
        }
        // Trace only real screen runs (not the self-test's fixture driver).
        // Reflex reads controls only on the real screen, and only attended Bambooed runs may use it.
        let screen = driver is MacScreenDriver
        let agent = VisionLoop(client: client, driver: recorder, tools: tools,
                               trace: screen ? .standard() : nil,
                               offeredTools: offeredTools, appTool: appTool,
                               reflex: panel.reflex.run(mode: settings.mode, scheduled: policy != nil),
                               controls: screen ? panel.controlReader : nil)
        loop = agent
        panel.follow(agent, mode: settings.mode)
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
            panel.detach(agent)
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

// A paired client never uses AssistantSession, the personal transcript, or the
// Local privacy exemption. Both kinds of screen work share the panel's busy flag.
@MainActor
final class ExternalScreenRun {
    let driver: any ScreenDriver
    var loop: VisionLoop?
    init(driver: any ScreenDriver) { self.driver = driver }
    func cancel() {
        if let loop { loop.cancel() } else { driver.cancel() }
    }
}

extension Session {
    func guardedDriver(localRun: Bool = false) -> any ScreenDriver {
        let driver = makeDriver()
        (driver as? MacScreenDriver)?.isLocal = localRun
        return driver
    }

    static func recognizeScreen(using driver: any ScreenDriver) async throws -> String {
        defer { driver.cancel() }
        let jpeg = try await driver.capture().imageJPEG
        try Task.checkCancellation()
        let text = await Task.detached(priority: .userInitiated) {
            ScreenOCR.recognize(jpeg).map(\.text).joined(separator: "\n")
        }.value
        try Task.checkCancellation()
        return text.isEmpty ? "No readable text found." : text
    }

    func connectPairedClients() {
        pairing.screenBusy = { [weak self] in self?.busy ?? true }
        pairing.screenText = { [weak self] in
            guard let self else { throw CancellationError() }
            let screen = try beginExternalScreen()
            defer { endExternalScreen(screen) }
            let result = try await Session.recognizeScreen(using: screen.driver)
            guard externalScreen === screen else { throw CancellationError() }
            return result
        }
        pairing.computerUse = { [weak self] goal, tools in
            guard let self else { throw CancellationError() }
            return try await externalComputerUse(goal, tools: tools)
        }
        pairing.startIfEnabled()
    }

    private func beginExternalScreen() throws -> ExternalScreenRun {
        try Task.checkCancellation()
        guard !busy, externalScreen == nil else { throw VisionFailure.message("PandaDive is busy. Try again later.") }
        let screen = ExternalScreenRun(driver: guardedDriver())
        externalScreen = screen
        running = true
        return screen
    }

    private func endExternalScreen(_ screen: ExternalScreenRun, restorePanel: Bool = false) {
        guard externalScreen === screen else { return }
        screen.cancel()
        externalScreen = nil
        onActivity(nil)
        running = false
        if restorePanel { reveal() }
    }

    private func externalComputerUse(_ goal: String, tools: SystemTools) async throws -> (steps: [String], result: String) {
        let screen = try beginExternalScreen()
        let restorePanel = presented
        defer { endExternalScreen(screen, restorePanel: restorePanel) }
        let config = settings
        // Record only mode and outcome. Client data must never become personal
        // chat context, even when sharing is enabled between cloud providers.
        var outcome = ConversationTurn.Status.failed
        defer {
            let log = ConversationStore(directory: conversation.directory.appendingPathComponent("MCP/Runs"))
            let cancelled = Task.isCancelled || externalScreen !== screen
            do {
                try log.append(mode: config.mode.rawValue, user: "computer_use", assistant: "",
                               status: cancelled ? .cancelled : outcome)
            } catch { NSLog("Couldn’t record paired run: %@", error.localizedDescription) }
        }
        if restorePanel { dismiss() }
        if config.mode == .local {
            guard VisionURLValidator.localServerURL(config.localURL) != nil else {
                throw VisionFailure.notConfigured("Local Model needs a loopback URL.")
            }
            try await localModel.ensureReady()
        }
        try Task.checkCancellation()
        guard externalScreen === screen else { throw CancellationError() }
        let driver = RecordingDriver(screen.driver)
        let client = makeClient(config, secrets)
        let loop = VisionLoop(client: client, driver: driver, tools: tools,
                              offeredTools: config.mode == .bambooed ? SystemTools.kinds : [])
        screen.loop = loop
        follow(loop, mode: config.mode)
        defer { detach(loop) }
        loop.onActivity = { [weak self, weak screen] activity in
            guard let self, let screen, externalScreen === screen, !Task.isCancelled else { return }
            onActivity(activity)
        }
        (screen.driver as? MacScreenDriver)?.onClick = { [weak self, weak screen] point in
            guard let self, let screen, externalScreen === screen, !Task.isCancelled else { return }
            onClick(point)
        }
        let result = try await loop.run(goal: goal, status: { _ in })
        try Task.checkCancellation()
        guard externalScreen === screen else { throw CancellationError() }
        outcome = .ok
        return (driver.steps, result)
    }
}
