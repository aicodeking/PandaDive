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
    var busy: Bool { running || listening }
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
    @Published var showSettings = false {
        didSet {
            guard showSettings != oldValue else { return }
            if showSettings {
                harnessStatuses = harnessDiscovery.discover()
                loadAccount()
            } else { cancelSettingsWork() }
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
    let secrets: any SecretStore
    let conversation: ConversationStore
    @Published private(set) var newChatStarted = false
    let localModel: LocalModelManager
    let dictation: DictationModels
    private let transport: HTTPTransport?
    private let harnessDiscovery: HarnessDiscovery
    private let makeHarnessClient: @MainActor (VisionSettings) -> CLIVisionClient
    private let connector = BambooedConnect()
    private(set) var settingsTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, secrets: any SecretStore = FileSecretStore(),
         transport: HTTPTransport? = nil, harnessDiscovery: HarnessDiscovery = .default,
         harnessRunner: HarnessProcessRunner? = nil, localModel: LocalModelManager? = nil,
         conversation: ConversationStore = ConversationStore()) {
        self.defaults = defaults
        self.conversation = conversation
        self.localModel = localModel ?? LocalModelManager()
        self.localModel.url = VisionSettings.load(from: defaults).localURL
        dictation = DictationModels(defaults: defaults)
        self.secrets = secrets
        self.transport = transport
        self.harnessDiscovery = harnessDiscovery
        self.harnessRunner = harnessRunner
        harnessStatuses = harnessDiscovery.discover()
        settings = VisionSettings.load(from: defaults)
        makeHarnessClient = { CLIVisionClient(settings: $0, discovery: harnessDiscovery, runner: harnessRunner) }
        makeClient = { [makeHarnessClient] settings, secrets in
            switch settings.mode {
            case .harness: return makeHarnessClient(settings)
            case .local, .bambooed: return HTTPVisionClient(settings: settings, secrets: secrets, transport: transport)
            }
        }
        dictation.onSelect = { [weak self] in self?.objectWillChange.send() }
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
        let tools = events.map { $0.chipLabel + ($0.status == .succeeded ? " ✓" : $0.status == .failed ? " ✕" : "") }
        do {
            try conversation.append(mode: settings.mode.rawValue, user: submittedRequest, assistant: answer,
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

    var makeClient: @MainActor (VisionSettings, any SecretStore) -> any VisionClient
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
    func decide(_ id: String, _ allow: Bool) { run?.decide(id, allow: allow) }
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

    var expanded: Bool { !response.isEmpty || !events.isEmpty || (running && settings.mode == .harness) }
    var editing: Bool { !input.isEmpty || listening }
    @Published private(set) var editingRow = false
    var rowWidth: CGFloat {
        if editingRow || (expanded && settings.mode == .harness) { return 520 }
        return expanded && !showSettings && !error ? 348 : 460
    }
    var width: CGFloat { 48 + (showSettings ? 620 : expanded ? 520 : rowWidth) }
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
        if showSettings { return settings.mode == .harness ? 334 : 302 }
        return expanded ? responseHeight : 0
    }
    var height: CGFloat { 84 + (showSettings || expanded ? 20 + sheetHeight : 0) }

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
        if running && !submittedRequest.isEmpty {
            let streamed = segments.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n\n")
            record(streamed.isEmpty ? response : streamed, .cancelled)
        }
        clearing = true
        defer { clearing = false }
        generation += 1
        foldingSettings = nil
        narrowingRow = nil
        onActivity(nil)
        submittedRequest = ""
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
    func close() {
        // Leave the host at its current size during retraction. AppDelegate
        // lays out the cleared state before the next summon.
        clearRun(clearInput: true)
        dismiss()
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
        let request = input
        reset()
        let stamp = generation
        submittedRequest = request
        let submission = AssistantSession(panel: self, discovery: harnessDiscovery, runner: harnessRunner)
        run = submission
        running = true
        detail = "Working…"
        if settings.mode == .harness { layoutChanged() } else { dismiss() }
        guard generation == stamp else { return }
        let previous = conversation.recent()
        let local = settings.mode == .local ? localModel : nil
        task = Task { [weak self] in
            do {
                if let local {
                    self?.detail = "Starting local model…"
                    try await local.ensureReady()
                    self?.detail = "Working…"
                }
                let answer = try await submission.run(request, history: previous)
                self?.finish(answer, stamp: stamp)
            } catch {
                self?.finish(error.localizedDescription, stamp: stamp, failure: error)
            }
        }
    }

    private func finish(_ message: String, stamp: Int, failure: Error? = nil) {
        guard generation == stamp, running, !Task.isCancelled else { return }
        task = nil
        run = nil
        for i in events.indices where events[i].status == .running || events[i].status == .needsConfirmation {
            events[i].status = .cancelled
        }
        record(message, failure == nil ? .ok : failure is CancellationError ? .cancelled : .failed)
        error = failure != nil
        recovery = Recovery(failure as? VisionFailure)
        if !error && input == submittedRequest { input = "" }
        response = message
        detail = error ? "Stopped" : "Done"
        running = false
        guard generation == stamp else { return }
        onActivity(nil)
        guard generation == stamp else { return }
        reveal()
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

private struct DiveButton: ButtonStyle {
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
                if state.running {
                    ProgressView().controlSize(.small)
                } else if state.recovery == nil {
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
                            AnswerTimeline(segments: answer, events: state.events, onConfirm: state.decide)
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

private struct SettingField: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 12).frame(height: 32)
            .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10), fallback: DiveColor.raised))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(contrast == .increased ? DiveColor.secondary : DiveColor.line))
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 12).stroke(DiveColor.raised, lineWidth: 4).padding(-2)
                    RoundedRectangle(cornerRadius: 13).stroke(DiveColor.accent, lineWidth: 2).padding(-3)
                }
            }
    }
}

private struct UpdateSettings: View {
    @ObservedObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Toggle("Install updates automatically", isOn: $updater.autoInstall)
                    .toggleStyle(.switch).controlSize(.small).foregroundStyle(DiveColor.ink)
                    .disabled(!updater.enabled)
                Spacer(minLength: 0)
                Button(updater.checking ? "Checking…" : "Check now") { updater.checkNow() }
                    .controlSize(.small).disabled(!updater.enabled || updater.checking)
            }
            Text(verbatim: updater.status).font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ProviderSettings: View {
    @ObservedObject var state: Session
    @Namespace private var selection
    @FocusState private var focusedProvider: VisionProviderMode?
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(ToolApproval.key) private var askBeforeTools = false
    private var local: Bool { state.settings.mode == .local }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("Settings").font(.system(size: 15, weight: .semibold))
                    Text("· Provider").foregroundStyle(DiveColor.secondary)
                    Spacer(minLength: 0)
                    Button(state.newChatStarted ? "New chat started" : "New chat") { state.newChat() }
                        .controlSize(.small).disabled(state.running || state.newChatStarted)
                        .help("Archive this conversation and start fresh")
                }
                GlassEffectContainer {
                    HStack(spacing: 0) {
                        provider(.bambooed, "Bambooed")
                        provider(.local, "Local Model")
                        provider(.harness, "CLI Harness")
                    }
                }
                .padding(2)
                .background(DiveColor.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .contain).accessibilityLabel("Model provider")
                Text(verbatim: state.settings.mode.benefit).font(.system(size: 12))
                    .foregroundStyle(DiveColor.secondary).fixedSize(horizontal: false, vertical: true)
                Toggle("Ask before running commands and changing files", isOn: $askBeforeTools)
                    .toggleStyle(.switch).controlSize(.small).foregroundStyle(DiveColor.ink)
                    .help("When off, shell, AppleScript and file edits run without asking.")
                if state.settings.mode == .harness {
                    harnessControls
                } else {
                    if local {
                        localControls
                    } else {
                        serverControls
                        bambooedControls
                    }
                }
                DictationSettings(store: state.dictation)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Launch shortcut").foregroundStyle(DiveColor.ink)
                    Spacer(minLength: 0)
                    ShortcutRecorderField(shortcut: state.launchShortcut, onChange: state.changeShortcut)
                }
                if let updater = state.updater { UpdateSettings(updater: updater) }
            }
            .font(.system(size: 13, weight: .medium)).buttonStyle(DiveButton())
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .onAppear { focusedProvider = state.settings.mode }
        .onChange(of: state.focus) { focusedProvider = state.settings.mode }
    }

    private func provider(_ mode: VisionProviderMode, _ title: String) -> some View {
        let selected = mode == state.settings.mode
        return Button { state.settings.mode = mode } label: {
            HStack(spacing: 5) {
                Text(title).minimumScaleFactor(0.8)
                if mode == .bambooed { BestTag(inverted: selected) }
            }
                .foregroundStyle(selected ? DiveColor.surface : DiveColor.ink)
                .frame(maxWidth: .infinity, minHeight: 32)
                .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 8), interactive: true,
                                    active: selected, prominent: selected))
                .glassEffectID(selected ? "provider" : nil, in: selection)
        }
        .buttonStyle(DiveButton(kind: .plain))
        .focused($focusedProvider, equals: mode)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(mode.benefit)
    }

    private var serverControls: some View {
        HStack(spacing: 8) {
            Text(local ? "Local URL" : "Bambooed URL").foregroundStyle(DiveColor.secondary)
            // A saved bearer token must never follow edits to the server address.
            TextField(local ? "Local URL" : "Bambooed URL",
                      text: local ? $state.settings.localURL : $state.settings.bambooedURL)
                .font(.system(size: 13, design: .monospaced)).modifier(SettingField())
                .disabled(!local && state.signedIn)
                .help(!local && state.signedIn ? "Sign out to change the server" : "Server URL")
            if local {
                Button("Test") { state.testLocal() }.disabled(state.checking)
            }
        }
    }

    private func harnessChoice(_ item: HarnessStatus) -> some View {
        let selected = item.kind == state.settings.harnessKind
        let outline = contrast == .increased ? DiveColor.secondary : DiveColor.line
        return Button { state.settings.harnessKind = item.kind } label: {
            HStack(spacing: 8) {
                Circle().strokeBorder(selected ? DiveColor.accent : DiveColor.secondary,
                                      lineWidth: selected ? 4 : 1.5).frame(width: 14, height: 14)
                Text(item.kind.shortLabel).foregroundStyle(DiveColor.ink)
                Spacer(minLength: 0)
                if item.installed {
                    Image(systemName: "checkmark").font(.system(size: 10, weight: .bold))
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10),
                                tint: selected ? DiveColor.glassTint : nil, fallback: DiveColor.raised, interactive: true))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? DiveColor.accent : outline))
        }
        .buttonStyle(DiveButton(kind: .plain))
        .accessibilityLabel(item.kind.displayName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(item.installed ? "Installed" : "Not installed")
        .help(item.executablePath ?? "\(item.kind.displayName) is not installed")
    }

    @ViewBuilder private var harnessControls: some View {
        let kind = state.settings.harnessKind
        let path = state.harnessStatuses.first { $0.kind == kind }?.executablePath
        let location = path ?? "Install \(kind.displayName) (\(kind.executableName)) and reopen Settings."
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], spacing: 8) {
            ForEach(state.harnessStatuses, id: \.kind) { harnessChoice($0) }
        }
        Text(verbatim: location).lineLimit(1).truncationMode(.middle).help(location)
            .font(.system(size: 13, design: path == nil ? .default : .monospaced))
            .foregroundStyle(DiveColor.secondary).textSelection(.enabled)
        HStack(spacing: 8) {
            Text("Model").frame(width: 52, alignment: .leading).foregroundStyle(DiveColor.secondary)
            TextField(kind == .dsh ? "ACP profile default" : "Default harness model", text: $state.settings.harnessModel)
                .modifier(SettingField())
            Button("Test") { state.testHarness() }.disabled(state.checkingHarness || path == nil)
        }
        let hint = kind == .dsh ? "DSH uses the model configured in its ACP profile." :
            "Leave Model blank to use the harness default."
        status(state.checkingHarness ? "Checking \(kind.shortLabel)…" :
                state.harnessStatusText.isEmpty ? hint : state.harnessStatusText,
               connected: !state.harnessStatusText.isEmpty)
            .padding(.leading, 60)
    }

    private func status(_ message: String, connected: Bool = false) -> some View {
        let issue = !state.settingsError.isEmpty
        let text = issue ? state.settingsError : message
        return HStack(spacing: 7) {
            if state.checking || state.checkingHarness {
                ProgressView().controlSize(.mini)
            } else if issue || connected {
                Image(systemName: issue ? "exclamationmark.triangle" : "checkmark.circle.fill")
            }
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(.system(size: 13))
        .foregroundStyle(issue ? DiveColor.issue : connected ? DiveColor.accent : DiveColor.secondary)
    }

    @ViewBuilder private var localControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Local model · GUI-Owl 1.5 + owl_lora").font(.system(size: 13, weight: .semibold))
            LocalModelStatus(manager: state.localModel)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 12), fallback: DiveColor.raised))
        DisclosureGroup("Advanced") {
            VStack(alignment: .leading, spacing: 8) {
                serverControls
                status(state.checking ? "Checking local model…" :
                        state.health.isEmpty ? "Point at another loopback server, or test this one." : state.health,
                       connected: !state.health.isEmpty)
            }.padding(.top, 6)
        }
        .foregroundStyle(DiveColor.secondary)
    }

    @ViewBuilder private var bambooedControls: some View {
        if state.signedIn {
            HStack {
                Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(DiveColor.accent)
                Spacer()
                Button("Refresh") { state.refreshQuota() }.disabled(state.checking)
                Button("Sign out") { state.signOut() }
            }
            status(state.checking ? "Checking limits…" : state.quota?.summaryLine ?? "Checking limits…")
        } else {
            HStack {
                Button(state.connecting ? "Cancel sign-in" : "Sign in with Bambooed") {
                    if state.connecting { state.cancelSignIn() } else { state.signIn() }
                }.buttonStyle(DiveButton(kind: .primary))
                if state.connecting {
                    Text("Continue in your browser…").foregroundStyle(DiveColor.secondary)
                } else if !state.settingsError.isEmpty {
                    status("")
                }
            }
            HStack {
                SecureField("Or paste API key", text: $state.apiKey).modifier(SettingField())
                    .onSubmit { state.saveKey(state.apiKey) }
                Button("Save") { state.saveKey(state.apiKey) }.disabled(state.apiKey.isEmpty)
            }.disabled(state.connecting)
        }
        Text("Included limits: Plus 1,800/mo · Pro 6,000/mo · Studio 18,000/mo · API $0.015/step")
            .font(.system(size: 12.5)).foregroundStyle(DiveColor.secondary)
    }
}

// MARK: - Dictation models

@MainActor
final class DictationModels: ObservableObject {
    enum Availability: Equatable { case unknown, missing, downloading(Double), downloaded }

    @Published private(set) var selected: DictationModel
    @Published private(set) var custom: [DictationModel]
    @Published private(set) var availability: [String: Availability] = [:]
    @Published private(set) var issue = ""
    var onSelect: () -> Void = {}
    private let defaults: UserDefaults
    private let transcriber: SpeechTranscribing
    private var refreshing = false

    init(defaults: UserDefaults = .standard, transcriber: SpeechTranscribing? = nil,
         availability: [String: Availability] = [:]) {
        self.defaults = defaults
        self.transcriber = transcriber ?? TranscriberClient.shared
        self.availability = availability
        let current = DictationPreferences.selected(defaults)
        var saved = DictationPreferences.customModels(defaults)
        if current.custom && !saved.contains(current) { saved.append(current) }
        selected = current
        custom = saved
    }

    /// Helper models first, then custom Whisper names, then Apple.
    var models: [DictationModel] {
        DictationModel.catalog.filter { $0.engine != .apple } + custom + DictationModel.catalog.filter { $0.engine == .apple }
    }

    func state(_ model: DictationModel) -> Availability { availability[model.id] ?? .unknown }

    func select(_ model: DictationModel) {
        guard model != selected else { return }
        selected = model
        DictationPreferences.select(model, defaults)
        onSelect()
    }

    @discardableResult func addCustom(_ name: String) -> Bool {
        guard let model = DictationModel.custom(name) else {
            issue = "Use a WhisperKit model folder name: letters, numbers, dots, dashes and underscores."
            return false
        }
        issue = ""
        if model.custom && !custom.contains(model) {
            custom.append(model)
            DictationPreferences.setCustomModels(custom, defaults)
        }
        select(model)
        return true
    }

    func remove(_ model: DictationModel) {
        custom.removeAll { $0 == model }
        DictationPreferences.setCustomModels(custom, defaults)
        if selected == model { select(.standard) }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        Task {
            defer { refreshing = false }
            for model in models where model.engine != .apple {
                if case .downloading = state(model) { continue }
                do {
                    let status = try await transcriber.status(model)
                    if case .downloading = state(model) { continue }
                    availability[model.id] = status.downloaded ? .downloaded : .missing
                } catch {
                    issue = error.localizedDescription
                    return
                }
            }
        }
    }

    func download(_ model: DictationModel) {
        if case .downloading = state(model) { return }
        issue = ""
        availability[model.id] = .downloading(0)
        Task {
            do {
                try await transcriber.download(model) { value in
                    self.availability[model.id] = .downloading(value)
                }
                availability[model.id] = .downloaded
            } catch {
                availability[model.id] = .missing
                issue = error.localizedDescription
            }
        }
    }

    func delete(_ model: DictationModel) {
        issue = ""
        Task {
            do {
                try await transcriber.delete(model)
                availability[model.id] = .missing
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct RecommendedTag: View {
    var body: some View {
        Text("Recommended").font(.system(size: 10, weight: .bold))
            .foregroundStyle(DiveColor.surface)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(DiveColor.accent, in: Capsule())
            .fixedSize()
    }
}

/// Hex-style picker: pick, download and delete on-device speech models.
struct DictationSettings: View {
    @ObservedObject var store: DictationModels
    @State private var customName = ""
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Dictation").font(.system(size: 13, weight: .semibold)).foregroundStyle(DiveColor.ink)
                Text("· Speech to text runs on this Mac").foregroundStyle(DiveColor.secondary)
            }
            VStack(spacing: 6) {
                ForEach(store.models) { row($0) }
            }
            HStack(spacing: 8) {
                TextField("Custom Whisper model, e.g. openai_whisper-medium", text: $customName)
                    .font(.system(size: 13, design: .monospaced)).modifier(SettingField())
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(customName.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help("Add a model folder from argmaxinc/whisperkit-coreml")
            }
            if !store.issue.isEmpty {
                Label { Text(verbatim: store.issue).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
                    icon: { Image(systemName: "exclamationmark.triangle") }
                    .font(.system(size: 12)).foregroundStyle(DiveColor.issue)
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Dictation model")
        .onAppear { store.refresh() }
    }

    private func add() {
        if store.addCustom(customName) {
            customName = ""
            store.refresh()
        }
    }

    private func row(_ model: DictationModel) -> some View {
        let selected = model == store.selected
        let outline = contrast == .increased ? DiveColor.secondary : DiveColor.line
        return HStack(spacing: 10) {
            Button { store.select(model) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selected ? DiveColor.accent : DiveColor.secondary).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(verbatim: model.name).foregroundStyle(DiveColor.ink).truncationMode(.middle)
                            if model.recommended { RecommendedTag() }
                        }
                        Text(verbatim: "\(model.size) · \(model.languages)")
                            .font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                        Text(verbatim: model.blurb).font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(DiveButton(kind: .plain))
            .accessibilityLabel(model.recommended ? "\(model.name), recommended" : model.name)
            .accessibilityValue("\(model.size), \(model.languages). \(model.blurb)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(model.id)
            trailing(model)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .modifier(DiveGlass(shape: RoundedRectangle(cornerRadius: 10),
                            tint: selected ? DiveColor.glassTint : nil, fallback: DiveColor.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? DiveColor.accent : outline))
    }

    @ViewBuilder private func trailing(_ model: DictationModel) -> some View {
        HStack(spacing: 6) {
            switch (model.engine, store.state(model)) {
            case (.apple, _):
                Text("Built in").font(.system(size: 12)).foregroundStyle(DiveColor.secondary)
            case let (_, .downloading(progress)):
                ProgressView(value: progress).progressViewStyle(.linear).tint(DiveColor.accent).frame(width: 72)
                    .accessibilityLabel("Downloading \(model.name)")
                    .accessibilityValue("\(Int(progress * 100)) percent")
                Text(verbatim: "\(Int(progress * 100))%").font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(DiveColor.secondary).frame(width: 34, alignment: .trailing)
            case (_, .downloaded):
                Button("Delete") { store.delete(model) }.controlSize(.small)
                    .accessibilityLabel("Delete \(model.name)").help("Remove the downloaded files")
            case (_, .missing), (_, .unknown):
                Button("Download") { store.download(model) }.controlSize(.small)
                    .accessibilityLabel("Download \(model.name)").help("Download \(model.size)")
            }
            if model.custom {
                Button { store.remove(model) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(DiveButton(kind: .compact))
                .accessibilityLabel("Remove \(model.name)").help("Remove from the list")
            }
        }
    }
}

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
            if state.showSettings {
                ProviderSettings(state: state)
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
                        if state.showSettings || state.expanded {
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
