import AppKit
import SwiftUI

@MainActor
final class Session: ObservableObject {
    @Published var presented = false
    @Published var sheetBelow = false
    @Published var submittedRequest = ""
    @Published var input = "" {
        didSet { if input.isEmpty != oldValue.isEmpty { syncEditing() } }
    }
    @Published var listening = false {
        didSet {
            activityChanged()
            if listening != oldValue { syncEditing() }
        }
    }
    @Published var running = false { didSet { activityChanged() } }
    var externalScreen: ExternalScreenRun?
    @Published private var dictatingAnywhere = false
    var busy: Bool { running || listening || dictatingAnywhere }
    var activityChanged: () -> Void = {}
    var reveal: () -> Void = {}
    @Published var detail = ""
    @Published var response = "" {
        didSet { if response.isEmpty != oldValue.isEmpty { layoutChanged() } }
    }
    @Published var error = false
    /// Nil in checks and snapshots, which never touch the network.
    var updater: Updater?
    @Published var shortcut = "⌃⌥Space"
    /// The registered launch hotkey; `shortcut` is its label (or "Menu bar" when none registered).
    @Published var launchShortcut = LaunchShortcut.default
    /// Registers, persists and publishes a new launch shortcut. Returns a user-facing error or nil.
    var changeShortcut: (LaunchShortcut) -> String? = { _ in "The shortcut can't be changed right now." }
    @Published var focus = 0
    @Published var settings: VisionSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            cancelSettingsWork()
            localModel.url = settings.localURL
            if settings.mode == .local && (oldValue.mode != .local || settings.localURL != oldValue.localURL) {
                localModel.stop()
                localModel.start()
            }
            if oldValue.mode != settings.mode {
                loadAccount()
                if showSettings { layoutChanged() }
            }
        }
    }
    @Published var settingsTab = SettingsTab.provider
    @Published var showSettings = false {
        didSet {
            guard showSettings != oldValue else { return }
            if showSettings {
                harnessStatuses = harnessDiscovery.discover()
                loadAccount()
            } else { cancelSettingsWork(); settingsTab = .provider; routineDraft = nil }
            layoutChanged()
        }
    }
    @Published private(set) var signedIn = false
    @Published private(set) var quota: VisionQuota?
    @Published private(set) var connecting = false
    @Published private(set) var checking = false
    @Published private(set) var settingsError = ""
    @Published private(set) var health = ""
    @Published private(set) var harnessStatuses: [HarnessStatus]
    @Published private(set) var harnessStatusText = ""
    @Published private(set) var checkingHarness = false
    @Published var apiKey = ""

    let defaults: UserDefaults
    /// "Fast programs" and "Remember tasks that worked". Off unless the user turns them on.
    @Published var reflex: ReflexSettings {
        didSet { if reflex != oldValue { reflex.save(to: defaults) } }
    }
    /// One reader for the app's lifetime; it reads the display of the run's newest capture.
    lazy var controlReader: ControlReader<AXControlNode> = ControlReader(display: { [weak self] in
        self?.visionLoop?.captureDisplay
    })
    /// Tasks that worked, on this Mac only.
    let recipes = RecipeStore(checks: ProgramRunner.checks)
    private static let sharingKey = "app.pandadive.shareChatsBetweenModes"
    @Published var shareChatsBetweenModes: Bool {
        didSet { defaults.set(shareChatsBetweenModes, forKey: Self.sharingKey) }
    }
    let secrets: any SecretStore
    let conversation: ConversationStore
    @Published private(set) var newChatStarted = false
    let localModel: LocalModelManager
    let dictation: DictationModels
    let dictateAnywhere: DictateAnywhere
    let setup: OnboardingState
    let pairing: MCPPairing
    @Published var suggestions: [SuggestionChip] = [] {
        didSet { if suggestions.isEmpty != oldValue.isEmpty { layoutChanged() } }
    }
    private var suggestionTask: Task<Void, Never>?
    @Published var suggestionsEnabled: Bool {
        didSet {
            defaults.set(suggestionsEnabled, forKey: Suggestions.enabledKey)
            if !suggestionsEnabled { clearSuggestions() }
        }
    }
    private let transport: HTTPTransport?
    private let harnessDiscovery: HarnessDiscovery
    private let makeHarnessClient: @MainActor (VisionSettings) -> CLIVisionClient
    private let connector = BambooedConnect()
    private(set) var settingsTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, secrets: any SecretStore = FileSecretStore(),
         transport: HTTPTransport? = nil, harnessDiscovery: HarnessDiscovery = .default,
         harnessRunner: HarnessProcessRunner? = nil, localModel: LocalModelManager? = nil,
         conversation: ConversationStore = ConversationStore(), pairing: MCPPairing? = nil) {
        self.defaults = defaults
        self.pairing = pairing ?? .shared
        dictateAnywhere = DictateAnywhere(defaults: defaults)
        suggestionsEnabled = defaults.object(forKey: Suggestions.enabledKey) as? Bool ?? true
        shareChatsBetweenModes = defaults.bool(forKey: Self.sharingKey)
        self.conversation = conversation
        self.localModel = localModel ?? LocalModelManager()
        self.localModel.url = VisionSettings.load(from: defaults).localURL
        dictation = DictationModels(defaults: defaults)
        self.secrets = secrets
        self.transport = transport
        self.harnessDiscovery = harnessDiscovery
        self.harnessRunner = harnessRunner
        let discovered = harnessDiscovery.discover()
        harnessStatuses = discovered
        settings = VisionSettings.load(from: defaults)
        reflex = ReflexSettings.load(from: defaults)
        setup = OnboardingState(hasSavedKey: (try? secrets.read(account: HTTPVisionClient.bambooedKeyAccount)) != nil,
                                hasHarness: discovered.contains(where: \.installed),
                                hasConversations: FileManager.default.fileExists(atPath: conversation.fileURL.path),
                                defaults: defaults)
        makeHarnessClient = { CLIVisionClient(settings: $0, discovery: harnessDiscovery, runner: harnessRunner) }
        setup.onChange = { [weak self] in
            self?.objectWillChange.send()
            self?.layoutChanged()
        }
        dictation.onSelect = { [weak self] in self?.objectWillChange.send() }
        dictateAnywhere.activityChanged = { [weak self] active in
            self?.dictatingAnywhere = active
            self?.activityChanged()
        }
    }

    func clearSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = nil
        suggestions = []
    }

    func loadSuggestions(for app: NSRunningApplication?) {
        clearSuggestions()
        guard suggestionsEnabled, setup.step == .done, !busy, !showSettings, !expanded, !editing else { return }
        suggestionTask = Task { [weak self] in
            let chips = await Suggestions.load(for: app)
            guard let self, !Task.isCancelled, presented, !busy, !showSettings, !editing, !expanded else { return }
            suggestions = chips
        }
    }

    func choose(_ chip: SuggestionChip) {
        guard !busy else { return }
        clearSuggestions()
        input = settings.mode == .bambooed ? chip.bambooedPrompt ?? chip.prompt : chip.prompt
        if chip.submit { submit() } else { focus += 1 }
    }

    func openSetupProvider(connect: Bool) {
        if connect { settings.mode = .bambooed }
        settingsTab = .provider
        showSettings = true
        if connect && !signedIn { signIn() }
    }

    var providerLabel: String {
        switch settings.mode {
        case .local: "Local"
        case .bambooed: "Bambooed"
        case .harness: settings.harnessKind.shortLabel
        }
    }

    private func cancelSettingsWork() {
        settingsTask?.cancel()
        settingsTask = nil
        connector.cancel()
        connecting = false
        checking = false
        checkingHarness = false
        harnessStatusText = ""
        apiKey = ""
        settingsError = ""
        health = ""
        newChatStarted = false
    }

    /// Archives the stored conversation; the next message starts without earlier turns.
    func newChat() {
        guard !running else { return }
        do {
            try conversation.archive()
            settingsError = ""
            newChatStarted = true
        } catch {
            settingsError = "Couldn’t start a new chat (\(error.localizedDescription))."
        }
    }

    /// Saves a finished turn. Chips are the tool calls shown with the answer.
    private func record(_ answer: String, _ status: ConversationTurn.Status) {
        guard let run else { return }
        let tools = events.map { $0.chipLabel + ($0.status == .succeeded ? " ✓" : $0.status == .failed ? " ✕" : "") }
        do {
            try conversation.append(mode: run.scope.mode, user: submittedRequest, assistant: answer,
                                    status: status, tools: tools)
        } catch {
            NSLog("PandaDive couldn’t save the conversation: %@", error.localizedDescription)
        }
    }

    private func loadAccount() {
        guard showSettings, settings.mode == .bambooed else { return }
        do {
            signedIn = try secrets.read(account: HTTPVisionClient.bambooedKeyAccount) != nil
            if signedIn { refreshQuota() }
        } catch {
            settingsError = error.localizedDescription
        }
    }

    func testLocal() {
        let client = HTTPVisionClient(settings: settings, secrets: secrets, transport: transport)
        cancelSettingsWork()
        checking = true
        settingsTask = Task {
            let result = await client.checkHealth()
            guard !Task.isCancelled else { return }
            checking = false
            switch result {
            case .success(let model): health = model
            case .failure(let failure): settingsError = failure.localizedDescription
            }
        }
    }

    func testHarness() {
        let client = makeHarnessClient(settings)
        cancelSettingsWork()
        checkingHarness = true
        settingsTask = Task {
            let result = await client.checkHealth()
            guard !Task.isCancelled else { return }
            checkingHarness = false
            switch result {
            case .success(let message): harnessStatusText = message
            case .failure(let failure): settingsError = failure.localizedDescription
            }
        }
    }

    func cancelSignIn() { cancelSettingsWork() }

    func signIn() {
        cancelSettingsWork()
        connecting = true
        settingsTask = Task {
            do {
                let key = try await connector.connect(bambooedURL: settings.bambooedURL)
                guard !Task.isCancelled else { return }
                connecting = false
                saveKey(key)
            } catch {
                guard !Task.isCancelled else { return }
                connecting = false
                settingsError = error.localizedDescription
            }
        }
    }

    func saveKey(_ value: String) {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            settingsError = "Enter a valid API key."
            return
        }
        guard VisionURLValidator.validateServerURL(settings.bambooedURL, allowLoopbackHTTP: true) != nil else {
            settingsError = "Check the Bambooed server URL."
            return
        }
        do {
            try secrets.write(key, account: HTTPVisionClient.bambooedKeyAccount)
            signedIn = true
            routines.updateMeetingDefault(hasBambooedKey: true)
            refreshQuota()
        } catch {
            settingsError = error.localizedDescription
        }
    }

    func refreshQuota() {
        guard signedIn else { return }
        let client = HTTPVisionClient(settings: settings, secrets: secrets, transport: transport)
        cancelSettingsWork()
        checking = true
        settingsTask = Task {
            do {
                let limits = try await client.fetchQuota()
                guard !Task.isCancelled else { return }
                quota = limits
            } catch {
                guard !Task.isCancelled else { return }
                settingsError = error.localizedDescription
            }
            checking = false
        }
    }

    func signOut() {
        cancelSettingsWork()
        do {
            try secrets.delete(account: HTTPVisionClient.bambooedKeyAccount)
            routines.updateMeetingDefault(hasBambooedKey: false)
            signedIn = false
            quota = nil
        } catch {
            settingsError = error.localizedDescription
        }
    }

    enum Recovery: Equatable {
        case screenRecording, accessibility
        case settings

        init?(_ failure: VisionFailure?) {
            switch failure {
            case .screenRecording:
                self = .screenRecording
            case .accessibility:
                self = .accessibility
            case .notConfigured, .authRequired, .paymentRequired, .quotaExceeded: self = .settings
            default: return nil
            }
        }
    }

    @Published private(set) var recovery: Recovery?
    var requestScreenAccess: () -> Void = MacPermissions.requestScreen
    var requestAccessibilityAccess: () -> Void = MacPermissions.requestAccessibility
    var openURL: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }
    var relaunchApp: () throws -> Void = {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundleURL.path]
        try process.run()
        NSApp.terminate(nil)
    }

    var offersRelaunch: Bool { recovery == .screenRecording }
    var recoveryLabel: String? {
        switch recovery {
        case .screenRecording: "Open Screen Recording Settings"
        case .accessibility: "Open Accessibility Settings"
        case .settings: "Open Settings"
        case nil: nil
        }
    }

    func openRecovery() {
        switch recovery {
        case .screenRecording:
            requestScreenAccess()
            openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        case .accessibility:
            requestAccessibilityAccess()
            openURL(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        case .settings: showSettings = true
        case nil: break
        }
    }

    func relaunch() {
        guard offersRelaunch else { return }
        do { try relaunchApp() }
        catch {
            detail = "Couldn’t relaunch PandaDive. Quit and reopen it manually."
            response = detail
        }
    }

    lazy var makeClient: @MainActor (VisionSettings, any SecretStore) -> any VisionClient = {
        [makeHarnessClient, transport] settings, secrets in
        if settings.mode == .harness { return makeHarnessClient(settings) }
        return HTTPVisionClient(settings: settings, secrets: secrets, transport: transport)
    }
    var appNative: AppleToolbox.Native?
    var appCommand: AppleToolbox.Command?
    var makeDriver: @MainActor () -> any ScreenDriver = { MacScreenDriver() }
    private let harnessRunner: HarnessProcessRunner?
    private var run: AssistantSession?
    @Published var events: [ToolCallEvent] = [] {
        didSet {
            // Every new call joins the answer at its point in the stream.
            let placed = segments.placing(events.map(\.id))
            if placed != segments { segments = placed }
            if events.isEmpty != oldValue.isEmpty { layoutChanged() }
        }
    }
    /// Ordered answer: streamed text and tool groups (ids into `events`).
    @Published private(set) var segments: [AnswerSegment] = []
    func apply(_ parts: [ChatPart]) {
        let (next, merged) = parts.applied(to: segments, events: events)
        segments = next
        if merged != events { events = merged }
    }
    /// What the reply shows: the ordered answer, with `response` as its text when nothing streamed.
    var answer: [AnswerSegment] {
        let tools = segments.filter { if case .tools = $0 { true } else { false } }
        if error { return tools + (response.isEmpty ? [] : [.text(response)]) }
        let streamed = tools.count != segments.count
        return streamed || response.isEmpty ? segments : segments + [.text(response)]
    }
    func receive(_ event: ToolCallEvent) {
        if let i = events.firstIndex(where: { $0.id == event.id }) { events[i] = event }
        else { events.append(event) }
    }

    // The same approval queue owns live tool calls and post-run undo. Never
    // block the main actor with a modal alert while the screen loop is waiting.
    @Published private var approvals = [String: CheckedContinuation<Bool, Never>]()
    private var hideAfterApproval = false
    func confirm(_ event: ToolCallEvent) async -> Bool {
        guard running, !Task.isCancelled, approvals[event.id] == nil else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if approvals.isEmpty { hideAfterApproval = !presented && visionState != .finished }
                approvals[event.id] = continuation
                if !presented { reveal() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.decide(event.id, false) }
        }
    }
    func cancelApprovals() {
        let pending = approvals
        approvals.removeAll()
        hideAfterApproval = false
        for decision in pending.values { decision.resume(returning: false) }
    }
    func decide(_ id: String, _ allow: Bool) {
        guard let decision = approvals.removeValue(forKey: id) else { return }
        if let index = events.firstIndex(where: { $0.id == id }) {
            events[index].status = allow ? .running : .cancelled
        }
        if approvals.isEmpty && hideAfterApproval {
            hideAfterApproval = false
            dismiss()
        }
        decision.resume(returning: allow)
    }

    private var receiptPolicy: RoutinePolicy?
    func requestUndo(_ change: RunReceipt.Change) {
        guard !busy, let undo = change.undo, !undo.done, !undo.busy,
              events.contains(where: { $0.receipt.changes.contains(change) }) else { return }
        let inverse: String
        switch change.tool {
        case "calendar_create_event": inverse = "calendar_delete"
        case "calendar_delete": inverse = "calendar_create_event"
        case "calendar_update": inverse = "calendar_update"
        case "notes_create": inverse = "notes_delete"
        case "reminders_create": inverse = "reminders_delete"
        default: return
        }
        do { try receiptPolicy?.require(inverse, ["id": change.itemID]) }
        catch { undo.deny(error.localizedDescription); return }
        let args = (try? JSONEncoder().encode(["change": change.summary])) ?? Data()
        let event = ToolCallEvent(id: "undo:\(UUID())", tool: "undo", title: "Undo",
                                  arguments: String(decoding: args, as: UTF8.self),
                                  status: .needsConfirmation, bundleID: change.bundleID)
        let stamp = generation
        running = true
        receive(event)
        task = Task {
            let approved = await confirm(event)
            guard generation == stamp, !Task.isCancelled else { return }
            if approved { await undo.perform() } // inverse re-reads the live revision after approval
            guard generation == stamp else { return }
            events.removeAll { $0.id == event.id }
            task = nil
            running = false
        }
    }

    private weak var visionLoop: VisionLoop?
    @Published private(set) var visionState: VisionRunState = .finished
    private(set) var allowsSteering = false
    var onVisionState: (VisionRunState, Bool) -> Void = { _, _ in }
    func follow(_ loop: VisionLoop, mode: VisionProviderMode) {
        visionLoop = loop
        allowsSteering = mode == .bambooed
        loop.onStateChange = { [weak self, weak loop] state in
            guard let self, let loop, visionLoop === loop else { return }
            let previous = visionState
            visionState = state
            onVisionState(state, allowsSteering)
            // A synchronous observer may stop or supersede the run.
            guard visionLoop === loop, visionState == state else { return }
            if case .asking = state {
                if !presented { reveal() }
            } else if case .asking = previous, approvals.isEmpty, presented {
                dismiss()
            }
            layoutChanged()
        }
    }
    func detach(_ loop: VisionLoop) {
        guard visionLoop === loop else { return }
        visionLoop = nil
        loop.onStateChange = { _ in }
        visionState = .finished
        allowsSteering = false
        onVisionState(.finished, false)
    }
    func pause() { visionLoop?.pause() }
    func resume(_ note: String?) {
        if case .asking = visionState { visionLoop?.resume(note: note) }
        else { visionLoop?.resume(note: allowsSteering ? note : nil) }
    }
    func steer(_ note: String) {
        if allowsSteering && visionState == .running { visionLoop?.steer(note) }
    }
    var showingControls: Bool { visionState != .finished && approvals.isEmpty }

    lazy var routines = RoutineScheduler(store: RoutineStore(directory: conversation.directory),
        hasBambooedKey: (try? secrets.read(account: HTTPVisionClient.bambooedKeyAccount)).map(validBearer) == true,
        isBusy: { [weak self] in
            guard let self, !shuttingDown else { return true }
            // Keep a draft, open settings or a just-finished answer on screen.
            return busy || (presented && !(showSettings && settingsTab == .routines))
        },
        runner: { [weak self] request in
            guard let self else { throw CancellationError() }
            return try await runRoutine(request)
        }, openResult: { [weak self] result in self?.openRoutineResult(result) })
    var routineDraft: Routine?
    private var pendingResult: RoutineResult?
    @Published private(set) var resultMode: VisionProviderMode?
    @Published private(set) var canSaveRoutine = false
    func openRoutines(save: Bool = false) {
        guard !busy else { return }
        routineDraft = nil
        if save, canSaveRoutine, let resultMode {
            routineDraft = Routine(name: String(submittedRequest.prefix(48)), prompt: submittedRequest, mode: resultMode)
        }
        settingsTab = .routines
        showSettings = true
        reveal()
    }
    func openRoutineResult(_ result: RoutineResult) {
        guard !busy else { pendingResult = result; return }
        reset()
        resultMode = result.mode
        submittedRequest = result.name
        response = result.text
        error = result.failed
        detail = result.failed ? "Routine failed" : "Done"
        reveal()
    }
    func runRoutine(_ request: RoutineRun) async throws -> String {
        try Task.checkCancellation()
        guard !busy else { throw RoutineError("PandaDive is busy.") }
        var outcome: Result<String, Error>?
        start(request.prompt, routine: request) { outcome = $0 }
        guard let task else { throw CancellationError() }
        await task.value
        guard let outcome, !task.isCancelled else { throw CancellationError() }
        return try outcome.get()
    }
    func updateQuota(_ limits: VisionQuota) { quota = limits }
    private(set) var task: Task<Void, Never>?
    var onActivity: (DiveActivity?) -> Void = { _ in }
    var onClick: (CGPoint) -> Void = { _ in }
    var resize: () -> Void = {}
    var dismiss: () -> Void = {}
    private lazy var voice = VoiceInput(makeSession: { [weak self] in
        VoiceInput.session(for: self?.dictation.selected ?? .standard)
    })
    private var generation = 0
    private var heard = false
    private var voiceLimit: Task<Void, Never>?

    var expanded: Bool { showingControls || !response.isEmpty || !events.isEmpty || (running && resultMode == .harness) }
    var editing: Bool { !input.isEmpty || listening }
    @Published private(set) var editingRow = false
    var rowWidth: CGFloat {
        if editingRow || (expanded && settings.mode == .harness) { return 520 }
        return expanded && !showSettings && !error ? 348 : 460
    }
    var showingSetup: Bool { !showSettings && !busy && !expanded && !editing && setup.step != .done }
    var showingSuggestions: Bool {
        !showSettings && !busy && !expanded && !editing && !showingSetup && !suggestions.isEmpty
    }
    var hasSheet: Bool { showSettings || expanded || showingSetup || showingSuggestions }
    var width: CGFloat { 48 + (showSettings ? 620 : expanded || showingSetup || showingSuggestions ? 520 : rowWidth) }
    @Published private var contentHeight: CGFloat = 46
    func measureReply(_ height: CGFloat) {
        guard expanded, !showSettings else { return }
        let next = min(460, max(46, ceil(height)))
        guard next != contentHeight else { return }
        contentHeight = next
        layoutChanged()
    }
    var responseHeight: CGFloat { 64 + contentHeight + (recovery == nil ? 0 : 52) }
    var sheetHeight: CGFloat {
        if showSettings { return 430 }
        if showingControls { return contentHeight }
        if showingSetup { return setup.step == .permissions ? 250 : 198 }
        if showingSuggestions { return 32 }
        return expanded ? responseHeight : 0
    }
    var height: CGFloat { 84 + (hasSheet ? 20 + sheetHeight : 0) }

    // Collapse only after the departing settings sheet or composer row has finished
    // its transition. A new request, edit, reset or reopen invalidates pending shrinks.
    private var foldingSettings: UUID?
    private var narrowingRow: UUID?
    private var clearing = false
    private func layoutChanged() {
        if showSettings { foldingSettings = nil }
        if editing || showSettings || expanded { narrowingRow = nil }
        if !clearing && foldingSettings == nil && narrowingRow == nil { resize() }
    }
    private func syncEditing() {
        let next = editing
        guard next != editingRow else {
            layoutChanged()
            return
        }
        if !next && presented && !clearing && !showSettings && !expanded
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let shrink = UUID()
            narrowingRow = shrink
            withAnimation(.easeOut(duration: 0.16)) {
                editingRow = false
            } completion: { [weak self] in
                guard let self, narrowingRow == shrink else { return }
                narrowingRow = nil
                layoutChanged()
            }
        } else {
            narrowingRow = nil
            editingRow = next
            layoutChanged()
        }
    }
    func toggleSettings(reduceMotion: Bool) {
        guard showSettings, !reduceMotion else { showSettings.toggle(); return }
        let fold = UUID()
        foldingSettings = fold
        withAnimation(.easeOut(duration: 0.26)) {
            showSettings = false
        } completion: { [weak self] in
            guard let self, foldingSettings == fold else { return }
            foldingSettings = nil
            layoutChanged()
        }
    }

    var ready: Bool {
        !busy && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private func clearRun(clearInput: Bool) {
        if running && run != nil && !submittedRequest.isEmpty {
            let streamed = segments.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n\n")
            record(streamed.isEmpty ? response : streamed, .cancelled)
        }
        clearing = true
        clearSuggestions()
        defer { clearing = false }
        generation += 1
        foldingSettings = nil
        narrowingRow = nil
        onActivity(nil)
        submittedRequest = ""
        resultMode = nil
        canSaveRoutine = false
        receiptPolicy = nil
        cancelApprovals()
        if let visionLoop { detach(visionLoop) }
        externalScreen?.cancel()
        externalScreen = nil
        task?.cancel()
        task = nil
        run?.stop()
        run = nil
        events.removeAll()
        segments.removeAll()
        contentHeight = 46
        recovery = nil
        showSettings = false
        voiceLimit?.cancel()
        voiceLimit = nil
        voice.cancel()
        listening = false
        running = false
        response = ""
        detail = ""
        error = false
        if clearInput { input = "" }
        editingRow = editing
    }
    func reset() {
        clearRun(clearInput: false)
        resize()
    }
    private var shuttingDown = false
    func shutdown() {
        shuttingDown = true
        activityChanged = {}
        pendingResult = nil
        reset()
    }

    func close() {
        if dictatingAnywhere { dictateAnywhere.cancel() }
        // Leave the host at its current size during retraction. AppDelegate
        // lays out the cleared state before the next summon.
        clearRun(clearInput: true)
        dismiss()
        if let result = pendingResult {
            pendingResult = nil
            openRoutineResult(result)
        }
    }
    func dictate() {
        if listening { voice.stop(); return }
        reset()
        let stamp = generation
        let prefix = input.trimmingCharacters(in: .whitespacesAndNewlines)
        heard = false
        listening = true
        let hint = "Listening · tap the waveform to finish"
        detail = hint
        voiceLimit = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, self.generation == stamp else { return }
            self.voice.stop()
        }
        voice.start(onText: { [weak self] text in
            guard let self, generation == stamp else { return }
            heard = !text.isEmpty
            input = prefix.isEmpty ? text : prefix + " " + text
        }, onEnd: { [weak self] issue in
            guard let self, generation == stamp else { return }
            voiceLimit?.cancel()
            voiceLimit = nil
            listening = false
            detail = issue ?? (heard ? "Edit or press Return to run" : "No speech detected")
            error = issue != nil
            if error { response = detail; detail = "Voice unavailable" }
            focus += 1
            layoutChanged()
        }, onStatus: { [weak self] status in
            guard let self, generation == stamp else { return }
            detail = status.isEmpty ? hint : status
        })
    }
    func submit() {
        guard ready else { return }
        start(input, routine: nil)
    }

    private func start(_ request: String, routine: RoutineRun?,
                       completion: @escaping (Result<String, Error>) -> Void = { _ in }) {
        reset()
        let stamp = generation
        submittedRequest = request
        let mode = routine?.mode ?? settings.mode
        resultMode = mode
        let submission = AssistantSession(panel: self, discovery: harnessDiscovery, runner: harnessRunner, routine: routine)
        run = submission
        running = true
        detail = "Working…"
        if mode == .harness {
            layoutChanged()
            if routine?.policy == nil && !presented { reveal() }
        } else { dismiss() }
        guard generation == stamp else { return }
        let local = mode == .local ? localModel : nil
        task = Task { [weak self] in
            do {
                if mode == .local { try routine?.policy?.require("computer_use", ["goal": request]) }
                if let local {
                    self?.detail = "Starting local model…"
                    try await local.ensureReady()
                    try Task.checkCancellation()
                    self?.detail = "Working…"
                }
                let answer = try await submission.run(request)
                completion(.success(answer))
                self?.finish(answer, stamp: stamp)
            } catch {
                completion(.failure(error))
                self?.finish(error.localizedDescription, stamp: stamp, failure: error)
            }
        }
    }

    private func finish(_ message: String, stamp: Int, failure: Error? = nil) {
        guard generation == stamp, running, !Task.isCancelled else { return }
        task = nil
        for i in events.indices where events[i].status == .running || events[i].status == .needsConfirmation {
            events[i].status = .cancelled
        }
        record(message, failure == nil ? .ok : failure is CancellationError ? .cancelled : .failed)
        receiptPolicy = run?.policy
        canSaveRoutine = failure == nil && !submittedRequest.isEmpty
        run = nil
        error = failure != nil
        recovery = Recovery(failure as? VisionFailure)
        if !error && input == submittedRequest { input = "" }
        response = message
        detail = error ? "Stopped" : "Done"
        running = false
        guard generation == stamp else { return }
        onActivity(nil)
        guard generation == stamp else { return }
        if receiptPolicy == nil || presented || events.contains(where: { !$0.receipt.changes.isEmpty }) { reveal() }
        if let result = pendingResult, !presented {
            pendingResult = nil
            openRoutineResult(result)
        }
    }
}

// MARK: - Native surfaces

enum DiveColor {
    private static func pair(_ light: Int, _ dark: Int, alpha: (CGFloat, CGFloat) = (1, 1)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: isDark ? alpha.1 : alpha.0)
        })
    }

    static let ink = pair(0x1D1D1F, 0xF5F5F7)
    static let secondary = pair(0x6E6E73, 0xA1A1A6)
    static let line = pair(0xD2D2D7, 0x3A3A3C)
    static let raised = pair(0xFFFFFF, 0x2C2C2E)
    static let surface = pair(0xF2F2F7, 0x1C1C1E)
    static let accent = pair(0x1D1D1F, 0xE5E5EA)
    static let glassTint = pair(0x3A3A3C, 0x000000, alpha: (0.25, 0.35))
    static let highlight = pair(0xC7C7CC, 0x8E8E93)
    static let issue = pair(0x983913, 0xFFB890)
}

struct DiveGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var fallback = DiveColor.surface
    var interactive = false
    var active = true
    var prominent = false
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let solid = active && (opaque || contrast == .increased)
        // Inactive panels mute the glass tint without dimming the label.
        let muted = prominent && !appearsActive ? DiveColor.accent.opacity(0.8) : Color.clear
        let glass = Glass.regular.tint(prominent ? DiveColor.accent : tint).interactive(interactive)
        content
            .background(solid ? (prominent ? DiveColor.accent : fallback) : muted, in: shape)
            .glassEffect(!active || solid ? .identity : glass, in: shape)
            .overlay {
                if solid {
                    shape.strokeBorder(contrast == .increased ? DiveColor.ink : DiveColor.line)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct DiveButton: ButtonStyle {
    enum Kind { case glass, lit, plain, compact, secondary, primary }
    var kind: Kind = .secondary

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, kind: kind)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        @Environment(\.isFocused) private var focused
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var still

        private var tool: Bool { kind == .glass || kind == .lit }
        private var prominent: Bool { kind == .lit || kind == .primary }
        private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: tool ? 16 : 10) }

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1).foregroundStyle(prominent ? DiveColor.surface : DiveColor.ink)
                .padding(.horizontal, tool || kind == .plain ? 0 : kind == .compact ? 6 : 12)
                .frame(minWidth: 32, minHeight: 32)
                .clipShape(shape)
                .modifier(DiveGlass(shape: shape, fallback: DiveColor.raised, interactive: enabled,
                                    active: kind != .plain, prominent: prominent))
                .overlay {
                    if focused {
                        shape.inset(by: -2).stroke(DiveColor.raised, lineWidth: 4)
                        shape.inset(by: -3).stroke(DiveColor.accent, lineWidth: 2)
                    }
                }
                .contentShape(shape)
                .opacity(!enabled ? 0.65 : configuration.isPressed ? 0.78 : 1)
                .scaleEffect(configuration.isPressed && !still ? 0.94 : 1)
                .animation(still || configuration.isPressed ? nil : .easeOut(duration: 0.12),
                           value: configuration.isPressed)
        }
    }
}

private struct CopyButton: View {
    let value: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(value, forType: .string)
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}

private struct Reply: View {
    @ObservedObject var state: Session

    private var heading: String {
        switch state.recovery {
        case .screenRecording: "Screen Recording is off"
        case .accessibility: "Accessibility is off"
        case .settings: "Check your settings"
        case nil: state.error ? state.detail : state.submittedRequest
        }
    }

    private var actions: some View {
        GlassEffectContainer(spacing: 4) { recoveryButtons }
    }

    private var recoveryButtons: some View {
        HStack(spacing: 8) {
            if let label = state.recoveryLabel {
                Button(action: state.openRecovery) {
                    Label(label, systemImage: "arrow.up.right.square")
                }.buttonStyle(DiveButton(kind: .primary)).help(label)
            }
            if state.offersRelaunch {
                Button(action: state.relaunch) { Label("Relaunch", systemImage: "arrow.clockwise") }
                    .help("Relaunch")
            }
            CopyButton(value: state.response).help("Copy")
        }.buttonStyle(DiveButton()).fixedSize()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: state.error ? "exclamationmark.triangle" : "bubble.left")
                    .foregroundStyle(state.error ? DiveColor.issue : DiveColor.secondary)
                Text(verbatim: heading).lineLimit(1).truncationMode(.tail).help(heading)
                Spacer(minLength: 0)
                if let mode = state.resultMode, mode != state.settings.mode {
                    Text(mode.title).font(.caption)
                }
                if state.running {
                    ProgressView().controlSize(.small)
                } else if state.recovery == nil {
                    if state.canSaveRoutine {
                        Button { state.openRoutines(save: true) } label: {
                            Label("Save as routine", systemImage: "clock.arrow.circlepath")
                        }.buttonStyle(DiveButton(kind: .compact)).help("Save as routine")
                    }
                    CopyButton(value: state.response).buttonStyle(DiveButton(kind: .compact)).padding(.horizontal, -6)
                }
            }
            .font(.system(size: state.error ? 15 : 13, weight: state.error ? .semibold : .medium))
            .foregroundStyle(state.error ? DiveColor.ink : DiveColor.secondary)
            .frame(height: 28)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        let answer = state.answer
                        if answer.isEmpty {
                            Text(state.detail).font(.system(size: 13))
                        } else {
                            AnswerTimeline(segments: answer, events: state.events, onConfirm: state.decide,
                                           showReceipt: !state.running, onUndo: state.requestUndo)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        state.measureReply(height)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: state.events.last(where: { $0.status == .needsConfirmation })?.id) { _, id in
                    if let id { reader.scrollTo(id, anchor: .top) }
                }
            }
            if state.recovery != nil {
                ViewThatFits(in: .horizontal) {
                    actions
                    actions.labelStyle(.iconOnly)
                }.padding(.top, 10)
            }
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
    }
}

// MARK: - Provider settings

// MARK: - Floating composer

// A shared reveal keeps the space between neighboring tools intact, including
// when AppDelegate reverses a dismissal midway through its animation.
private struct Summon: AnimatableModifier {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let amount = max(0, min(1, progress))
        content
            .mask {
                GeometryReader { geo in
                    let edge = (geo.size.width + 72) * amount
                    HStack(spacing: 0) {
                        Color.black.frame(width: edge)
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 48)
                    }
                    .padding(.vertical, -24).offset(x: -48)
                }
            }
            .scaleEffect(0.84 + amount * 0.16, anchor: .leading)
            .opacity(amount)
    }
}

struct DivePanel: View {
    @ObservedObject var state: Session
    @Namespace private var toolsNamespace
    @FocusState private var entry: Bool
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var gaze = PandaGaze()

    private var editor: some View {
        ZStack(alignment: .leading) {
            if state.input.isEmpty {
                Text(state.listening ? "Listening…" : "PandaDive")
                    .font(.system(size: 24, weight: .ultraLight)).tracking(0.67)
                    .lineLimit(1).minimumScaleFactor(0.7).padding(.leading, 5)
                    .transition(.asymmetric(insertion: .opacity.combined(with: .scale(scale: still ? 1 : 0.9, anchor: .leading)),
                                            removal: .identity))
                    .accessibilityHidden(true).allowsHitTesting(false)
                if !entry && !state.listening {
                    Capsule().fill(DiveColor.ink).frame(width: 2, height: 26)
                        .shadow(color: DiveColor.highlight, radius: 3).allowsHitTesting(false)
                }
            }
            TextField("", text: $state.input)
                .textFieldStyle(.plain).font(.system(size: 21)).lineLimit(1)
                .tint(DiveColor.accent)
                .focused($entry).onSubmit { state.submit() }
                .allowsHitTesting(!state.busy)
                .disabled(state.busy)
                .accessibilityLabel("Your request")
                .accessibilityHint(state.listening ? "Listening. Finish dictation to review." : "Press Return to send.")
        }
        .foregroundStyle(DiveColor.ink).frame(maxWidth: .infinity, alignment: .leading).frame(height: 30)
        .help(state.detail.isEmpty ? "Return to send · Esc to close · \(state.shortcut) to toggle" : state.detail)
    }

    private func settingsButton(_ name: String, symbol: String, compact: Bool, hint: String) -> some View {
        Button { state.toggleSettings(reduceMotion: still) } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                if !compact {
                    Text(name).transition(.asymmetric(
                        insertion: still ? .identity : .opacity.animation(.easeOut(duration: 0.08).delay(0.1)),
                        removal: .identity))
                }
            }
            .padding(.horizontal, compact ? 0 : (state.providerLabel.count > 6 ? 6 : 12))
        }
        .buttonStyle(DiveButton(kind: state.showSettings && symbol == "gearshape" ? .lit : .glass))
        .glassEffectID("settings", in: toolsNamespace)
        .disabled(state.busy).help(hint).accessibilityLabel(hint)
    }

    private var microphone: some View {
        let label = state.listening ? "Finish dictation" : "Dictate on this Mac with \(state.dictation.selected.name)"
        return Button { state.dictate() } label: {
            Image(systemName: state.listening ? "waveform" : "mic")
                .font(.system(size: 16, weight: .medium))
                .symbolEffect(.variableColor.iterative, isActive: state.listening && !still)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(DiveButton(kind: state.listening ? .lit : .glass))
        .disabled(state.running).accessibilityLabel(label).help(label)
    }

    private func tools(compact: Bool) -> some View {
        HStack(spacing: 8) {
            HarnessPicker(mode: $state.settings.mode, kind: $state.settings.harnessKind,
                          model: $state.settings.harnessModel,
                          installed: Set(state.harnessStatuses.filter(\.installed).map(\.kind)),
                          models: HarnessModels.choices, compact: compact, local: state.localModel)
                .glassEffectID("picker", in: toolsNamespace)
                .disabled(state.busy)
            settingsButton("Settings", symbol: "gearshape", compact: compact || state.settings.mode == .harness, hint: "Settings")
            microphone
            HStack(spacing: 0) {
                // Grow a reserved slot with the arrow so it cannot cross Close.
                ZStack(alignment: .leading) {
                    if state.ready {
                        Button(action: state.submit) {
                            Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        }
                        .buttonStyle(DiveButton(kind: .lit)).help("Send (Return)").accessibilityLabel("Send request")
                        .glassEffectID("send", in: toolsNamespace)
                        .transition(.scale(scale: 0, anchor: .leading).combined(with: .opacity))
                    }
                }
                .frame(width: state.ready ? 40 : 0, alignment: .leading)
                Button(action: state.close) {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(DiveButton(kind: .glass))
                .glassEffectID("close", in: toolsNamespace)
                .help("Stop and close (Esc)").accessibilityLabel("Stop and close")
            }
        }.fixedSize()
    }

    private func row(width: CGFloat) -> some View {
        let visible = state.presented
        return HStack(spacing: 12) {
            DiveOrb(diameter: 40, mood: pandaMood, gaze: gaze, active: visible)
                .accessibilityHidden(true)
                .opacity(visible ? 1 : 0)
                .scaleEffect(visible || still ? 1 : 0.62)
                .zIndex(1)
            HStack(spacing: 8) {
                editor
                GlassEffectContainer(spacing: 4) {
                    tools(compact: width < 456 || (state.editingRow && state.settings.mode != .harness))
                }
            }
            .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
            .modifier(DiveGlass(shape: Capsule(), tint: DiveColor.glassTint))
            .padding(.leading, -12).padding(.trailing, -4).padding(.vertical, -4)
            .animation(still || !visible ? nil : .easeOut(duration: 0.16), value: state.editingRow)
            .animation(still || !visible ? nil : .easeOut(duration: 0.16), value: state.ready)
            .modifier(Summon(progress: visible ? 1 : 0))
        }
        .frame(width: width, height: 40, alignment: .leading)
        .onContinuousHover { phase in
            // The panda (centred at 20, 20 in the row) watches the pointer anywhere on the launcher.
            if case .active(let point) = phase { gaze.point = CGPoint(x: point.x - 20, y: point.y - 20) }
            else { gaze.point = nil }
        }
    }

    private var pandaMood: PandaMood {
        if state.listening { return .listening }
        if state.running { return .thinking }
        if state.error { return .error }
        return state.response.isEmpty ? .idle : .done
    }

    private var sheet: some View {
        let edge: UnitPoint = state.sheetBelow ? .topLeading : .bottomLeading
        return Group {
            if state.showingControls {
                ScrollView {
                    RunControls(state: state.visionState, allowsSteering: state.allowsSteering, inPanel: true,
                                pause: state.pause, stop: state.close) { note in
                        if state.visionState == .running {
                            if let note { state.steer(note) }
                        } else { state.resume(note) }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { state.measureReply($0) }
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else if state.showSettings {
                PanelSettings(state: state)
            } else {
                Reply(state: state)
            }
        }
        .foregroundStyle(DiveColor.ink).tint(DiveColor.accent)
        .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
        .scaleEffect(x: state.presented || still ? 1 : 0.95, y: state.presented || still ? 1 : 0.72, anchor: edge)
        .opacity(state.presented ? 1 : 0)
        .transition(.opacity.combined(with: .scale(scale: still ? 1 : 0.87, anchor: edge)))
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(0, proxy.size.width - 48)
            let height = min(state.sheetHeight, max(0, proxy.size.height - 104))
            let below = state.sheetBelow
            row(width: min(width, state.rowWidth))
                .frame(width: width, height: 40, alignment: .leading)
                .background(alignment: below ? .topLeading : .bottomLeading) {
                    ZStack {
                        if state.showingSetup {
                            OnboardingCard(state: state.setup,
                                           starterSteps: state.settings.mode == .bambooed ? state.quota?.starterStepsRemaining : nil,
                                           connect: { state.openSetupProvider(connect: true) },
                                           chooseProvider: { state.openSetupProvider(connect: false) },
                                           tryPrompt: { state.input = $0; state.submit() })
                                .frame(width: width, alignment: .leading)
                                .opacity(state.presented ? 1 : 0)
                        } else if state.showingSuggestions {
                            SuggestionRow(chips: state.suggestions, choose: state.choose)
                                .frame(width: width, height: height, alignment: .leading)
                                .opacity(state.presented ? 1 : 0)
                        } else if state.showSettings || state.expanded {
                            sheet.frame(width: min(width, state.width - 48), height: height)
                        }
                    }
                    .padding(below ? .top : .bottom, 52)
                    .animation(still ? nil : .easeOut(duration: state.presented ? 0.26 : 0.18), value: state.showSettings)
                    .animation(still ? nil : .easeOut(duration: state.presented ? 0.26 : 0.18), value: state.expanded)
                    .animation(still || !state.presented ? nil : .easeOut(duration: 0.16), value: state.responseHeight)
                }
            .position(x: proxy.size.width / 2, y: below ? 42 : proxy.size.height - 42)
        }
        .allowsHitTesting(state.presented)
        .onChange(of: state.focus, initial: true) {
            // A summon can be followed by submission or dismissal in the same
            // turn. Don't start AppKit's AutoFill key-view search for a field
            // that's already being disabled or hidden.
            DispatchQueue.main.async {
                entry = state.presented && !state.busy && !state.showSettings
            }
        }
        .onChange(of: state.showSettings) { entry = state.presented && !state.busy && !state.showSettings }
        .transaction { if still { $0.animation = nil; $0.disablesAnimations = true } }
    }
}
