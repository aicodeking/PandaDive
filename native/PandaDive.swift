import AppKit
import ScreenCaptureKit
import SwiftUI
import Carbon.HIToolbox

private class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingPanel!
    private var item: NSStatusItem!
    private var handler: EventHandlerRef?
    private let hotKeys = HotKeyRegistrar()
    private var escape: Any?
    private var screenEscape: Any?
    private var session: Session!
    private let checkSuite = "app.pandadive.check.\(UUID().uuidString)"
    private let keyID = EventHotKeyID(signature: HotKeyRegistrar.signature, id: HotKeyRegistrar.id)
    private var checking = false
    private var snapshot: String?
    private let overlay = ActivityOverlay()
    private var presentationEpoch = 0
    private var captureClose: ((@escaping () -> Void) -> Void)?
    private var preferredAnchor: CGPoint?
    private var lastFrame: CGRect?
    private var layoutPending = false

    private static let snapshots = ["--snapshot", "--snapshot-settings", "--snapshot-harness",
                                    "--snapshot-answer", "--snapshot-typing", "--snapshot-activity",
                                    "--snapshot-recovery", "--snapshot-assistant", "--snapshot-local",
                                    "--snapshot-onboarding", "--snapshot-suggestions", "--snapshot-general",
                                    "--snapshot-dictation", "--snapshot-privacy", "--snapshot-connections"]

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.dropFirst().first == "--check-assistant" {
            NSApp.setActivationPolicy(.accessory)
            Task { await checkAssistantLive(useCodex: args.contains("--codex")) }
            return
        }
        // `--update-from <dmg> --install-to <app>`: the real verify + install path for a local DMG, no relaunch.
        if args.count == 5, args[1] == "--update-from", args[3] == "--install-to" {
            NSApp.setActivationPolicy(.accessory)
            Task { exit(await Self.updateFromDMG(URL(fileURLWithPath: args[2]), installTo: URL(fileURLWithPath: args[4]))) }
            return
        }
        if args.dropFirst().first == "--check-local-install" {
            NSApp.setActivationPolicy(.accessory)
            Task { exit(await Self.checkLocalInstall()) }
            return
        }
        // `--check-transcribe <wav> [model]`: the real TranscriberClient + bundled helper path.
        if args.count >= 3, args[1] == "--check-transcribe" {
            NSApp.setActivationPolicy(.accessory)
            Task { exit(await Self.checkTranscribe(URL(fileURLWithPath: args[2]), model: args.count > 3 ? args[3] : nil)) }
            return
        }
        if args.dropFirst().first == "--bench-capture" {
            NSApp.setActivationPolicy(.accessory)
            Task { exit(await Self.benchCapture()) }
            return
        }
        snapshot = args.first { Self.snapshots.contains($0) }
        let snapshotHarness = snapshot == "--snapshot-harness"
        checking = args.contains("--self-test") || args.contains("--check-agent")
            || snapshot != nil
        if checking {
            let driver = Fixture()
            // Checks never install or launch Python: an always-healthy external server stands in.
            let snapshotLocal = snapshot == "--snapshot-local"
            let local = LocalModelManager(root: FileManager.default.temporaryDirectory
                                            .appendingPathComponent("pandadive-check-\(UUID().uuidString)"),
                                          health: { _ in snapshotLocal ? nil : "mps" },
                                          toolsAvailable: { true }, snapshotCached: { false })
            // Checks never touch the real conversation.
            let conversation = ConversationStore(directory: FileManager.default.temporaryDirectory
                                                    .appendingPathComponent("pandadive-chat-\(UUID().uuidString)"))
            let pairing = MCPPairing(directory: conversation.directory.appendingPathComponent("MCP"))
            if args.contains("--self-test") {
                let discovery = HarnessDiscovery(searchDirectories: ["/fixture"]) { $0 == "/fixture/claude" }
                session = Session(defaults: UserDefaults(suiteName: checkSuite)!, secrets: MemorySecretStore(),
                                  harnessDiscovery: discovery, harnessRunner: { try await Self.fixtureChat($0) },
                                  localModel: local, conversation: conversation, pairing: pairing)
                session.makeClient = { _, _ in driver }
            } else {
                session = Session(defaults: UserDefaults(suiteName: checkSuite)!,
                                  secrets: MemorySecretStore(), transport: Fixture.transport,
                                  harnessDiscovery: Fixture.discovery,
                                  harnessRunner: { await driver.harnessReply($0) }, localModel: local,
                                  conversation: conversation, pairing: pairing)
            }
            session.makeDriver = { driver }
            // Fresh installs default to Bambooed; the existing checks were written against Local.
            if snapshotHarness { session.settings.mode = .harness }
            else if snapshotLocal || args.contains("--self-test") || args.contains("--check-agent") {
                session.settings.mode = .local
            }
            session.showSettings = snapshotHarness || snapshotLocal || args.contains("--snapshot-settings")
        } else {
            session = Session()
        }
        NSApp.setActivationPolicy(.accessory)
        panel = FloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        // Exercise real window ordering in CLI checks without flashing panels over other apps.
        if checking && snapshot == nil {
            panel.alphaValue = 0
            overlay.hideForChecks()
        }
        let host = NSHostingView(rootView: DivePanel(state: session))
        host.sizingOptions = []
        panel.contentView = host
        session.resize = { [weak self] in self?.requestLayout() }
        session.dismiss = { [weak self] in self?.dismissPanel() }
        overlay.onPause = { [weak self] in self?.session.pause() }
        overlay.onResume = { [weak self] in self?.session.resume($0) }
        overlay.onSteer = { [weak self] in self?.session.steer($0) }
        overlay.onStop = { [weak self] in self?.stop() }
        session.onVisionState = { [weak self] state, steering in
            guard let self, snapshot == nil else { return }
            overlay.updateState(state, allowsSteering: steering)
        }
        session.onActivity = { [weak self] activity in
            guard let self, snapshot == nil else { return }
            overlay.update(activity, shortcut: session.shortcut, anchor: orbCenter)
        }
        session.onClick = { [weak self] point in
            guard let self, session.running, snapshot == nil else { return }
            overlay.click(at: point)
        }
        session.reveal = { [weak self] in self?.presentPanel() }
        layout()
        let menu = NSMenu()
        let edit = NSMenu(title: "Edit")
        for (name, key, action) in [("Undo","z","undo:"),("Cut","x","cut:"),("Copy","c","copy:"),
                                    ("Paste","v","paste:"),("Select All","a","selectAll:")] {
            edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        menu.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu
        escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == kVK_Escape,
                  self.session.running || (event.window == self.panel && self.session.presented),
                  event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return event }
            self.session.close()
            return nil
        }
        if !checking || args.contains("--self-test") || args.contains("--check-agent") { bindShortcut(register: !args.contains("--check-agent")) }
        if !checking {
            session.dictateAnywhere.start { [weak self] in self?.session.launchShortcut ?? .default }
            session.connectPairedClients()
            let bar = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item = bar
            let logo = NSApp.applicationIconImage.copy() as! NSImage
            logo.size = NSSize(width: 20, height: 20)
            let actions = NSMenu()
            let toggleItem = actions.addItem(withTitle: "", action: #selector(toggle), keyEquivalent: "")
            toggleItem.target = self
            let stopItem = actions.addItem(withTitle: "Stop task", action: #selector(stop), keyEquivalent: "")
            stopItem.target = self
            let settingsItem = actions.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
            settingsItem.target = self
            let routinesItem = actions.addItem(withTitle: "Routines…", action: #selector(openRoutines), keyEquivalent: "")
            routinesItem.target = self
            // Only the real app checks for updates; --self-test, checks and snapshots never reach this branch.
            let updater = Updater(repo: Bundle.main.object(forInfoDictionaryKey: "PandaDiveUpdateRepo") as? String,
                                  environment: .live())
            // A user-requested install may close an open panel; automatic ones wait until it is hidden.
            updater.isIdle = { [weak self] userAsked in
                guard let session = self?.session else { return false }
                return !session.busy && (userAsked || !session.presented)
            }
            session.updater = updater
            updater.start()
            session.activityChanged = { [weak self] in
                guard let self else { return }
                updater.installIfIdle()
                let busy = session.busy
                monitorScreenEscape(session.running)
                if !busy { session.routines.tick() }
                routinesItem.isHidden = busy
                settingsItem.isHidden = busy
                toggleItem.isHidden = busy
                stopItem.isHidden = !busy
                toggleItem.title = "Toggle PandaDive     \(session.shortcut)"
                stopItem.title = "Stop task     \(session.shortcut)"
                bar.button?.image = busy ? NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop task") : logo
                bar.button?.toolTip = busy ? "PandaDive working · Stop with \(session.shortcut)" : "PandaDive · \(session.shortcut)"
            }
            session.routines.start()
            session.activityChanged()
            actions.addItem(.separator())
            actions.addItem(withTitle: "Quit PandaDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            bar.menu = actions
            show()
        } else {
            DispatchQueue.main.async { self.verify(args) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }
    private var orbCenter: CGPoint {
        CGPoint(x: panel.frame.minX + 44,
                y: session.sheetBelow ? panel.frame.maxY - 42 : panel.frame.minY + 42)
    }

    private static func placement(anchor: CGPoint, size: CGSize, in bounds: CGRect) -> (CGRect, Bool) {
        let width = min(size.width, bounds.width)
        let height = min(size.height, bounds.height)
        let above = bounds.maxY - anchor.y
        let below = anchor.y - bounds.minY
        let sheetBelow = above < height - 42 && below > above
        let origin = CGPoint(x: anchor.x - 44, y: anchor.y - (sheetBelow ? height - 42 : 42))
        let frame = CGRect(x: max(bounds.minX, min(origin.x, bounds.maxX - width)),
                           y: max(bounds.minY, min(origin.y, bounds.maxY - height)),
                           width: width, height: height)
        return (frame, sheetBelow)
    }

    // A synchronous setFrame during a published edit forces SwiftUI to lay out
    // the glass controls again before their insertion transaction has finished.
    private func requestLayout() {
        guard !layoutPending else { return }
        layoutPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self, layoutPending else { return }
            layoutPending = false
            if session.presented { layout() }
        }
    }

    private func layout() {
        layoutPending = false
        // Remember drags, but don't turn temporary edge clamping into a permanent move.
        if let lastFrame, panel.frame != lastFrame { preferredAnchor = orbCenter }
        let location = preferredAnchor ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(location) } ?? panel.screen ?? NSScreen.main
        guard let bounds = screen?.visibleFrame else { return }
        let anchor = preferredAnchor ?? CGPoint(x: bounds.midX - session.width / 2 + 44,
                                                y: bounds.minY + bounds.height * 0.28)
        preferredAnchor = anchor
        let (frame, below) = Self.placement(anchor: anchor,
            size: CGSize(width: session.width, height: session.height), in: bounds)
        if session.sheetBelow != below { session.sheetBelow = below }
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        lastFrame = panel.frame
    }

    private var animatePanel: Bool {
        !checking && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func dismissPanel() {
        presentationEpoch += 1
        let epoch = presentationEpoch
        panel.ignoresMouseEvents = true
        guard !session.running, panel.isVisible, session.presented else {
            panel.orderOut(nil)
            session.presented = false
            return
        }
        panel.resignKey()
        let finish = { [weak self] in
            guard let self, epoch == presentationEpoch, !session.presented else { return }
            panel.orderOut(nil)
        }
        if let captureClose {
            session.presented = false
            captureClose(finish)
        } else if animatePanel {
            withAnimation(.easeIn(duration: 0.18), completionCriteria: .removed) {
                session.presented = false
            } completion: { finish() }
        } else {
            session.presented = false
            finish()
        }
    }
    // Keep Escape active across model waits, approvals and pauses, even while
    // a different app is key. Ignore keystrokes generated by the driver.
    private func monitorScreenEscape(_ enabled: Bool) {
        if !enabled {
            if let screenEscape { NSEvent.removeMonitor(screenEscape) }
            screenEscape = nil
        } else if screenEscape == nil, !checking, AXIsProcessTrusted() {
            screenEscape = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == kVK_Escape,
                      event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()),
                      let self, self.screenEscape != nil else { return }
                self.stop()
            }
        }
    }

    @objc private func stop() {
        if session.busy { session.close() }
    }
    @objc private func openRoutines() { session.openRoutines() }
    @objc private func openSettings() {
        guard !session.busy else { return }
        session.showSettings = true
        presentPanel()
    }
    private func show() {
        guard !session.busy else { return }
        presentPanel()
    }
    private func presentPanel() {
        guard snapshot == nil else { return }
        if !checking && !session.presented {
            session.loadSuggestions(for: NSWorkspace.shared.frontmostApplication)
        }
        presentationEpoch += 1
        layout()
        panel.ignoresMouseEvents = false
        if !panel.isVisible { panel.contentView?.layoutSubtreeIfNeeded() }
        panel.makeKeyAndOrderFront(nil)
        session.focus += 1
        guard !session.presented else { return }
        withAnimation(animatePanel ? .spring(duration: 0.30, bounce: 0.04) : nil) {
            session.presented = true
        }
    }
    @objc func toggle() {
        if session.busy || session.presented { session.close() } else { show() }
    }
    private func bindShortcut(register: Bool) {
        var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == HotKeyRegistrar.signature, id.id == HotKeyRegistrar.id else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue().toggle()
            }
            return noErr
        }, 1, &kind, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard register else { return }
        session.changeShortcut = { [weak self] in self?.changeShortcut($0) }
        // The saved choice first, then the default and ⌃⌥⇧Space. Checks use their own defaults suite, so they see the default.
        let saved = LaunchShortcut.load(session.defaults)
        if status == noErr {
            for candidate in [saved, .default, .fallback] {
                if case .success(let label) = hotKeys.apply(candidate) {
                    session.launchShortcut = candidate
                    session.shortcut = label
                    return
                }
            }
        }
        session.shortcut = "Menu bar"
        session.detail = "Shortcut unavailable. Use the panda icon."
    }
    /// The old binding stays registered until the new one succeeds, so a failure leaves everything as it was.
    private func changeShortcut(_ shortcut: LaunchShortcut) -> String? {
        if let conflict = session.dictateAnywhere.launchConflict(shortcut) { return conflict }
        switch hotKeys.apply(shortcut) {
        case .failure(let error):
            return error.localizedDescription
        case .success(let label):
            shortcut.save(session.defaults)
            session.launchShortcut = shortcut
            session.shortcut = label
            if session.detail == "Shortcut unavailable. Use the panda icon." { session.detail = "" }
            session.activityChanged()
            return nil
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        guard session != nil else { return }
        session.shutdown()
        monitorScreenEscape(false)
        session.dictateAnywhere.shutdown()
        session.pairing.stop()
        session.localModel.stop()
        presentationEpoch += 1
        overlay.update(nil, shortcut: session.shortcut, anchor: orbCenter)
        if let handler { RemoveEventHandler(handler) }
        if let escape { NSEvent.removeMonitor(escape) }
    }

    // Exercise this app's Carbon handler in-process. No keys go to any other app.
    private func pressShortcut() -> Bool {
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                          0, 0, &event) == noErr, let event else { return false }
        defer { ReleaseEvent(event) }
        var id = keyID
        guard SetEventParameter(event, EventParamName(kEventParamDirectObject),
                                EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id) == noErr else { return false }
        return SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr
    }
    @MainActor
    private final class Fixture: VisionClient, ScreenDriver {
        static let goal = "Open Google Flights and check the destination."
        static let answer = "Google Flights is ready."
        static let actions: [VisionAction] = [
            .openURL("https://www.google.com/travel/flights"), .leftClick(x: 0.52, y: 0.4)
        ]
        nonisolated static let initialQuota = VisionQuota(plan: "Plus", monthlyLimit: 600, monthlyUsed: 10,
            monthlyRemaining: 590, dailyLimit: 60, dailyUsed: 2, dailyRemaining: 58)
        static let updatedQuota = VisionQuota(plan: "Plus", monthlyLimit: 600, monthlyUsed: 13,
            monthlyRemaining: 587, dailyLimit: 60, dailyUsed: 5, dailyRemaining: 55)
        nonisolated static let transport: HTTPTransport = { request in
            guard let url = request.url else { exit(10) }
            let data: Data
            switch url.absoluteString {
            case "http://127.0.0.1:8877/healthz":
                guard request.value(forHTTPHeaderField: "Authorization") == nil else { exit(11) }
                data = Data(#"{"model":"fixture","device":"CPU","ok":true}"#.utf8)
            case "https://api.bambooed.ai/v1/pandadive/quota":
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key" else { exit(12) }
                data = try JSONEncoder().encode(Fixture.initialQuota)
            default: exit(13)
            }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let observation = VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data([2]),
            screenWidth: 1024, screenHeight: 768, displayOriginX: 0, displayOriginY: 0,
            activeApp: "Browser", windowTitle: "Fixture")
        var actions: [VisionAction] = []
        var captures = 0
        var cancelled = false
        var denied: VisionFailure?
        var quota: VisionQuota?
        var suspend: ((CheckedContinuation<Void, Never>) -> Void)?

        static let discovery = HarnessDiscovery(searchDirectories: ["/fixture"]) { $0 == "/fixture/dsh" }
        static let ready = "DSH ready (fixture · OCR spatial mode)"

        func harnessReply(_ invocation: HarnessInvocation) -> String {
            guard invocation.executablePath == "/fixture/dsh", invocation.arguments == ["--profile", "acp"],
                  invocation.conversation != nil else { exit(30) }
            switch captures {
            case 0: return Self.ready
            case 1: return #"{"action":"open_url","url":"https://www.google.com/travel/flights"}"#
            case 2: return #"{"action":"answer","text":"Google Flights is ready."}"#
            default: exit(31)
            }
        }

        func capture() async throws -> VisionObservation {
            if denied == .screenRecording { throw VisionFailure.screenRecording }
            captures += 1
            return observation
        }

        func step(goal: String, latest: VisionObservation, priorJPEG: Data?,
                  history: [String], stepNumber: Int) async throws -> VisionStepResult {
            guard goal == Self.goal, latest == observation, stepNumber == actions.count + 1,
                  stepNumber == captures, history == actions.map(\.historyLabel),
                  priorJPEG == (stepNumber == 1 ? nil : observation.thumbnailJPEG) else { exit(14) }
            if let suspend { await withCheckedContinuation { suspend($0) } }
            let action = actions.count == Self.actions.count ? .answer(Self.answer) : Self.actions[actions.count]
            return VisionStepResult(model: "fixture", thought: "", action: action, quota: quota)
        }

        func perform(_ action: VisionAction, on observation: VisionObservation) async throws {
            guard observation == self.observation else { exit(15) }
            if let denied, case .leftClick = action { throw denied }
            actions.append(action)
        }

        func cancel() { cancelled = true }
    }

    private func checkAgent() async {
        func start(_ fixture: Fixture) -> Task<Void, Never> {
            session.makeClient = { _, _ in fixture }
            session.makeDriver = { fixture }
            show()
            guard panel.isVisible else { exit(16) }
            session.input = Fixture.goal
            session.submit()
            guard !panel.isVisible, !session.showSettings, session.running, let task = session.task else { exit(17) }
            return task
        }

        let account = HTTPVisionClient.bambooedKeyAccount
        guard let secrets = session.secrets as? MemorySecretStore else { exit(18) }
        openSettings()
        guard panel.isVisible, session.showSettings, panel.frame.size == CGSize(width: session.width, height: session.height),
              session.settings.mode == .local else { exit(19) }
        session.settings.localURL = "http://127.0.0.1:8877"
        session.testLocal()
        await session.settingsTask?.value
        guard session.health == "fixture · CPU" else { exit(20) }

        session.settings.mode = .harness
        session.settings.harnessKind = .codex
        session.settings.harnessModel = "fixture-model"
        guard session.providerLabel == "Codex", VisionSettings.load(from: session.defaults) == session.settings,
              session.harnessStatuses.map(\.kind) == HarnessKind.allCases,
              session.harnessStatuses.filter(\.installed).map(\.kind) == [.dsh] else { exit(32) }
        session.settings.harnessKind = .dsh
        session.testHarness()
        guard session.checkingHarness else { exit(36) }
        await session.settingsTask?.value
        guard session.providerLabel == "DSH", VisionSettings.load(from: session.defaults) == session.settings,
              !session.checkingHarness, session.harnessStatusText == Fixture.ready,
              let driver = session.makeDriver() as? Fixture else { exit(33) }
        // DSH remains the vision provider inside computer_use.
        let tools = SystemTools(approve: ToolApproval.gate(defaults: session.defaults) { call in
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = "Allow PandaDive to run \(call.kind)?"
                alert.informativeText = String(SystemToolSpec.input(call).prefix(2000))
                alert.addButton(withTitle: "Allow")
                alert.addButton(withTitle: "Deny")
                NSApp.activate()
                return alert.runModal() == .alertFirstButtonReturn
            }
        })
        let vision = VisionLoop(client: session.makeClient(session.settings, secrets), driver: driver, tools: tools)
        let result = try? await vision.run(goal: Fixture.goal, status: { _ in })
        guard driver.captures == 2, driver.actions == [Fixture.actions[0]], result == Fixture.answer else { exit(34) }
        openSettings()
        session.settings.mode = .local
        guard session.providerLabel == "Local", session.harnessStatusText.isEmpty, !session.checkingHarness,
              session.settings.harnessKind == .dsh, session.settings.harnessModel == "fixture-model",
              session.makeClient(session.settings, secrets) is HTTPVisionClient,
              VisionSettings.load(from: session.defaults) == session.settings else { exit(35) }
        print("PASS CLI discovery, selection and model persistence, mock DSH health, openURL → answer and return to Local")

        session.settings.mode = .bambooed
        session.settings.bambooedURL = "https://api.bambooed.ai"
        session.apiKey = " fixture-key "
        session.saveKey(session.apiKey)
        await session.settingsTask?.value
        guard VisionSettings.load(from: session.defaults) == session.settings,
              (try? secrets.read(account: account)) == "fixture-key", session.apiKey.isEmpty,
              session.signedIn, session.quota == Fixture.initialQuota else { exit(21) }
        print("PASS Settings, local health, provider persistence, in-memory sign-in and quota")

        let success = Fixture()
        success.quota = Fixture.updatedQuota
        await start(success).value
        guard success.captures == 3, success.actions == Fixture.actions, panel.isVisible,
              !session.busy, !session.error, session.detail == "Done", session.response == Fixture.answer,
              session.quota == Fixture.updatedQuota, panel.frame.size == CGSize(width: session.width, height: session.height),
              session.input.isEmpty, session.submittedRequest == Fixture.goal, !overlay.isVisible
        else { exit(22) }
        print("PASS hidden three-step vision run, ordered actions, quota update and visible answer")

        openSettings()
        session.signOut()
        guard !session.signedIn, session.quota == nil, (try? secrets.read(account: account)) == nil else { exit(23) }
        session.settings.mode = .local
        guard VisionSettings.load(from: session.defaults) == session.settings else { exit(24) }
        print("PASS sign-out, cleared key and quota, switch back to Local Model")

        var events: [String] = []
        session.requestScreenAccess = { events.append("screen") }
        session.requestAccessibilityAccess = { events.append("accessibility") }
        session.openURL = { events.append($0.absoluteString) }
        session.relaunchApp = { events.append("relaunch") }
        for (denial, label, url) in [
            (VisionFailure.screenRecording, "Open Screen Recording Settings",
             "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
            (.accessibility, "Open Accessibility Settings",
             "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        ] {
            let fixture = Fixture()
            fixture.denied = denial
            await start(fixture).value
            guard panel.isVisible, session.error, session.ready, session.input == Fixture.goal, !overlay.isVisible, session.response == denial.localizedDescription,
                  session.recoveryLabel == label, session.offersRelaunch == (denial == .screenRecording),
                  events.isEmpty else { exit(25) }
            session.openRecovery()
            session.relaunch()
            let expected = denial == .screenRecording ? ["screen", url, "relaunch"] : ["accessibility", url]
            guard events == expected else { exit(25) }
            events.removeAll()
        }
        for issue in [VisionFailure.notConfigured(""), .authRequired(""), .paymentRequired(""), .quotaExceeded("")] {
            guard Session.Recovery(issue) == .settings else { exit(26) }
        }
        print("PASS Screen Recording and Accessibility requests and links, screen-only Relaunch, account and configuration recovery")

        let paused = Fixture()
        paused.quota = Fixture.updatedQuota
        let (stream, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        paused.suspend = { signal.yield($0); signal.finish() }
        let stopped = start(paused)
        var iterator = stream.makeAsyncIterator()
        guard let pending = await iterator.next(), !panel.isVisible, session.running, session.detail == "Thinking…",
              overlay.isVisible, overlay.isPassThrough, !session.presented,
              session.shortcut == "⌃⌥Space", pressShortcut(), !overlay.isVisible, paused.cancelled, !panel.isVisible, !session.busy,
              session.input.isEmpty, session.recovery == nil else { exit(27) }
        session.input = "Replacement draft"
        pending.resume()
        await stopped.value
        guard paused.actions.isEmpty, paused.captures == 1, !overlay.isVisible, !panel.isVisible, session.quota == nil,
              session.input == "Replacement draft", !session.busy, !session.expanded,
              session.detail.isEmpty, !session.error else { exit(28) }
        print("PASS hidden ⌃⌥Space cancellation and stale step suppression")
    }

    private func checkPresentation() {
        let bounds = CGRect(x: -1280, y: 80, width: 1280, height: 800)
        for size in [CGSize(width: 508, height: 84), CGSize(width: 568, height: 320),
                     CGSize(width: 668, height: 500)] {
            for y in [bounds.minY + 42, bounds.maxY - 42] {
                let anchor = CGPoint(x: bounds.minX + 108, y: y)
                let (frame, below) = Self.placement(anchor: anchor, size: size, in: bounds)
                guard bounds.contains(frame), frame.minX + 44 == anchor.x,
                      (below ? frame.maxY - 42 : frame.minY + 42) == y else { exit(37) }
            }
            let (edge, _) = Self.placement(anchor: CGPoint(x: bounds.maxX, y: bounds.midY), size: size, in: bounds)
            guard bounds.contains(edge), edge.maxX == bounds.maxX else { exit(38) }
        }
        var stale: (() -> Void)?
        captureClose = { stale = $0 }
        toggle()
        guard let stale, panel.isVisible, panel.ignoresMouseEvents, !session.presented else { exit(39) }
        captureClose = nil
        toggle()
        stale()
        guard panel.isVisible, session.presented, !panel.ignoresMouseEvents else { exit(40) }
        print("PASS anchored placement, instant reversal and obsolete close completion")
    }

    private func verify(_ args: [String]) {
        if args.contains("--check-agent") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(29) }
            Task {
                await checkAgent()
                session.defaults.removePersistentDomain(forName: checkSuite)
                exit(0)
            }
            return
        }
        if args.contains("--self-test") {
            guard hotKeys.current != nil, !panel.isVisible, pressShortcut(), panel.isVisible,
                  panel.level == .floating, panel.collectionBehavior.contains(.canJoinAllSpaces),
                  panel.collectionBehavior.contains(.fullScreenAuxiliary) else { exit(2) }
            checkPresentation()
            session.input = "temporary request"
            guard pressShortcut(), !panel.isVisible, session.input.isEmpty, !session.running,
                  !session.listening, !session.expanded else { exit(3) }
            print("PASS \(session.shortcut) registered. In-process key events showed and dismissed the floating panel. Session cleanup passed.")
            // Live change: an invalid choice is refused, a valid one re-registers and persists, reset restores the default.
            let invalid = LaunchShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
            let f19 = LaunchShortcut(keyCode: UInt32(kVK_F19), carbonModifiers: 0)
            guard session.changeShortcut(invalid) != nil, session.shortcut == "⌃⌥Space",
                  session.changeShortcut(f19) == nil, session.shortcut == "F19",
                  LaunchShortcut.load(session.defaults) == f19, pressShortcut(), panel.isVisible, pressShortcut(),
                  session.changeShortcut(.default) == nil, session.shortcut == "⌃⌥Space",
                  session.defaults.data(forKey: LaunchShortcut.defaultsKey) == nil else { exit(53) }
            print("PASS launch shortcut changes live, persists and resets")
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(42) }
            Task {
                await checkAssistant()
                session.defaults.removePersistentDomain(forName: checkSuite)
                exit(0)
            }
            return
        }
        guard let snapshot, let i = args.firstIndex(of: snapshot), i + 1 < args.count,
              !args[i + 1].hasPrefix("--") else { exit(7) }
        let path = args[i + 1]
        Task {
            await renderSnapshot(snapshot, dark: args.contains("--dark"), path: path)
            exit(0)
        }
    }

    private func renderSnapshot(_ mode: String, dark: Bool, path: String) async {
        switch mode {
        case "--snapshot-onboarding":
            session.setup.reopen()
        case "--snapshot-suggestions":
            session.suggestions = Suggestions.chips(bundleID: "com.apple.Safari", selected: true)
        case "--snapshot-general", "--snapshot-dictation", "--snapshot-privacy", "--snapshot-connections":
            session.showSettings = true
            session.settingsTab = SettingsTab.allCases.first { "--snapshot-" + $0.rawValue.lowercased() == mode } ?? .provider
        case "--snapshot-assistant":
            session.settings.mode = .harness
            session.settings.harnessKind = .claude
            session.settings.harnessModel = "sonnet"
            session.submittedRequest = "What’s next, and what’s playing?"
            let start = Calendar.current.startOfDay(for: Date()).addingTimeInterval(10 * 3600)
            session.events = [
                .init(id: "calendar", tool: "calendar_events", title: "Calendar", arguments: "{}", status: .succeeded,
                      card: .events([.init(title: "Design review", start: start, end: start + 1800,
                                           calendar: "Studio", location: "Room 4")])),
                .init(id: "reminders", tool: "reminders_list", title: "Reminders", arguments: "{}", status: .succeeded,
                      card: .reminders([.init(title: "Share the latest proofs", due: nil, done: false, list: "Studio")])),
                .init(id: "music", tool: "music_now_playing", title: "Music", arguments: "{}", status: .succeeded,
                      card: .music(.init(title: "Pacific Light", artist: "Low Tide", album: "Postcards", playing: true)))
            ]
            session.running = true
            session.response = "### Before the review"
            await Task.yield()
            session.response += "\n\nSend the **proofs** before your 10 AM meeting in **Room 4**.\n\n*Pacific Light* is playing now."
        case "--snapshot-typing":
            session.input = "Find my latest proposal"
        case "--snapshot-answer":
            session.submittedRequest = "Find my latest proposal"
            session.response = "I found Proposal v4.pages in Documents. You last edited it today at 10:42 AM."
            session.detail = "Done"
        case "--snapshot-recovery":
            let denied = Fixture()
            denied.denied = .screenRecording
            session.makeDriver = { denied }
            session.makeClient = { _, _ in denied }
            session.input = "Find my latest proposal"
            session.submit()
            await session.task?.value
            guard session.error, session.recovery == .screenRecording else { exit(41) }
        default: break
        }
        session.presented = true
        session.defaults.removePersistentDomain(forName: checkSuite)
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // Mount the settled state in a fresh host before ordering the panel in.
        // A neutral in-window backdrop gives the material a consistent sample
        // when capturing this window in isolation from the desktop.
        let backdrop = LinearGradient(colors: dark ? [Color(white: 0.12), Color(white: 0.36)] :
                                                    [Color(white: 0.93), Color(white: 0.68)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing)
        if mode == "--snapshot-activity" {
            let pill = ActivityPill(activity: .clicking, shortcut: session.shortcut)
                .frame(width: 340, height: 64).background(backdrop)
            let host = NSHostingView(rootView: pill)
            host.sizingOptions = []
            panel.contentView = host
            panel.setContentSize(CGSize(width: 340, height: 64))
        } else {
            layout()
            let host = NSHostingView(rootView: DivePanel(state: session).background(backdrop))
            host.sizingOptions = []
            panel.contentView = host
        }
        guard let view = panel.contentView else { exit(4) }
        view.layoutSubtreeIfNeeded()
        // Let SwiftUI publish the measured card and Markdown height to the panel.
        if session.expanded {
            try? await Task.sleep(for: .milliseconds(350))
            layout()
            view.layoutSubtreeIfNeeded()
        }
        // cacheDisplay omits composited glass. Capture only this process's panel,
        // with no desktop pixels, cursor, or input interception.
        panel.ignoresMouseEvents = true
        if mode == "--snapshot-activity" { panel.orderFrontRegardless() }
        else { panel.makeKeyAndOrderFront(nil) }
        panel.displayIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        guard let content = try? await SCShareableContent.currentProcess,
              let window = content.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) })
        else { exit(5) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(view.bounds.width * panel.backingScaleFactor)
        config.height = Int(view.bounds.height * panel.backingScaleFactor)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        else { exit(5) }
        panel.orderOut(nil)
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let png = bitmap.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)) != nil else { exit(6) }
    }
}

@main
enum PandaDive {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.dropFirst().first == "--mcp-client" {
            guard args.count == 3 else { exit(64) }
            exit(MCPRelay.run(clientID: args[2]))
        }
        if args.dropFirst().first == "--mcp-stdio" {
            guard args.count == 3 else { exit(64) }
            exit(MCPRelay.run(socketPath: args[2],
                              token: ProcessInfo.processInfo.environment["PANDADIVE_MCP_TOKEN"] ?? ""))
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

private extension AppDelegate {
    /// Runs Updater.check() against a local DMG. Only the release lookup and download are replaced;
    /// staging, the signature check against this binary's designated requirement and the bundle checks are the live ones.
    static func updateFromDMG(_ dmg: URL, installTo app: URL) async -> Int32 {
        var env = UpdaterEnvironment.live()
        env.installedApp = app
        let fakeURL = "https://github.com/local/releases/download/local/\(Updater.assetName)"
        env.fetch = { _ in
            // The tag comes from the DMG's own bundle; Updater still requires it to be newer than this build.
            let probe = FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-probe-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: probe) }
            let staged = try await UpdaterEnvironment.stageFromDMG(dmg, into: probe)
            let info = NSDictionary(contentsOf: staged.appendingPathComponent("Contents/Info.plist"))
            let version = info?["CFBundleShortVersionString"] as? String ?? "0.0.0"
            let release: [String: Any] = ["tag_name": "v\(version)",
                                          "assets": [["name": Updater.assetName, "browser_download_url": fakeURL]]]
            return try JSONSerialization.data(withJSONObject: release)
        }
        env.download = { _ in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let copy = dir.appendingPathComponent(Updater.assetName)
            try FileManager.default.copyItem(at: dmg, to: copy)
            return copy
        }
        var installed = false
        env.install = { staged, target in
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            installed = true
        }
        let updater = Updater(repo: "local/PandaDive", defaults: UserDefaults(suiteName: "app.pandadive.update-cli")!, environment: env)
        guard updater.enabled else { print("FAIL \(updater.status)"); return 1 }
        await updater.check()
        print(installed ? "PASS installed into \(app.path)" : "FAIL \(updater.status)")
        return installed ? 0 : 1
    }

    /// Installs the bundled local model into a temp dir (reusing the cached snapshot), starts it on MPS, stops it.
    static func checkTranscribe(_ wav: URL, model id: String?) async -> Int32 {
        let model = DictationModel.resolve(id)
        let start = Date()
        do {
            let text = try await TranscriberClient.shared.transcribe(model, wav: wav)
            print("TRANSCRIPT \(model.id) \(String(format: "%.2f", Date().timeIntervalSince(start)))s: \(text)")
            TranscriberClient.shared.shutdown()
            return text.isEmpty ? 1 : 0
        } catch {
            print("FAIL transcribe: \(error.localizedDescription)")
            return 1
        }
    }

    static func checkLocalInstall() async -> Int32 {
        guard LocalModelManager.hasCachedSnapshot() else {
            print("FAIL no cached \(LocalModelManager.model) snapshot; download it once first")
            return 70
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-local-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = LocalModelManager(root: root)
        manager.url = "http://127.0.0.1:18788"  // Never collide with a dev server on 8788.
        let started = ContinuousClock.now
        manager.install()
        var last = ""
        while true {
            let line = "\(manager.state)"
            if line != last { print(line); last = line }
            switch manager.state {
            case .ready:
                break
            case .failed, .notInstalled, .needsTools, .installed:
                print("FAIL \(manager.state)")
                manager.stop()
                return 71
            case .installing, .starting:
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            break
        }
        guard let base = URL(string: manager.url), !manager.external,
              let device = await LocalModelManager.probe(base) else { manager.stop(); return 72 }
        print("ready on \(device) after \(started.duration(to: .now))")
        manager.stop()
        for _ in 0..<40 where await LocalModelManager.probe(base) != nil {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard await LocalModelManager.probe(base) == nil else { print("FAIL server still running"); return 73 }
        guard device == "mps" else { print("FAIL expected mps, got \(device)"); return 74 }
        print("PASS local install, MPS start and stop")
        return 0
    }

    // Capture latency only: one-shot screenshots vs the persistent stream. Needs Screen Recording, never clicks.
    static func benchCapture(count: Int = 50) async -> Int32 {
        func run(streaming: Bool) async -> [Double]? {
            let driver = MacScreenDriver()
            driver.streaming = streaming
            var times: [Double] = []
            for _ in 0..<count {
                let start = ContinuousClock.now
                do { _ = try await driver.capture() } catch {
                    print("capture failed: \(error.localizedDescription)")
                    return nil
                }
                times.append((ContinuousClock.now - start) / .milliseconds(1))
            }
            driver.cancel()
            return times
        }
        func line(_ name: String, _ times: [Double]) -> String {
            let sorted = times.sorted()
            func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.up)) - 1)] }
            return "\(name): n=\(times.count) " + String(format: "p50=%.1f ms p95=%.1f ms first=%.1f ms", pct(0.5), pct(0.95), times[0])
        }
        guard let old = await run(streaming: false), let new = await run(streaming: true) else { return 1 }
        print(line("one-shot", old))
        print(line("stream", new))
        return 0
    }

    // Exercise the generated Claude configuration and the signed app's actual relay.
    // Only the CLI and desktop driver are fakes. Pipe I/O stays off the main actor.
    nonisolated static func fixtureChat(_ invocation: HarnessInvocation) async throws -> String {
        typealias Object = [String: Any]
        guard invocation.executablePath == "/fixture/claude",
              let i = invocation.arguments.firstIndex(of: "--mcp-config") else { exit(43) }
        let data = try Data(contentsOf: URL(fileURLWithPath: invocation.arguments[i + 1]))
        guard let config = try JSONSerialization.jsonObject(with: data) as? Object,
              let servers = config["mcpServers"] as? Object, let server = servers["pandadive"] as? Object,
              let executable = server["command"] as? String, executable == Bundle.main.executablePath,
              let args = server["args"] as? [String], args.first == "--mcp-stdio",
              let env = server["env"] as? [String: String] else { exit(44) }
        if invocation.arguments.last?.hasSuffix("Follow up") == true {
            guard invocation.arguments.last?.contains("Google Flights is ready.") == true else { exit(45) }
            return "Remembered."
        }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"computer_use","arguments":{"goal":"Open Google Flights and check the destination."}}}"#
        try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
        try input.fileHandleForWriting.close()
        let result = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0, let reply = try JSONSerialization.jsonObject(with: result) as? Object,
              let value = reply["result"] as? Object, let content = value["content"] as? [Object],
              let text = content.first?["text"] as? String else { exit(46) }
        return text
    }

    func checkAssistant() async {
        guard let test = session, let driver = test.makeDriver() as? Fixture else { exit(55) }
        test.settings.mode = .harness
        test.settings.harnessKind = .claude
        func start() async -> String {
            show()
            test.input = Fixture.goal
            test.submit()
            while test.running && test.events.last?.status != .needsConfirmation {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard let call = test.events.last, call.status == .needsConfirmation,
                  call.tool == "computer_use", driver.captures == 0,
                  test.presented, panel.isVisible else { exit(47) }
            return call.id
        }
        let cancelled = await start()
        let task = test.task
        test.close()
        test.decide(cancelled, true)
        await task?.value
        guard !test.busy, test.events.isEmpty, driver.captures == 0 else { exit(48) }
        let denied = await start()
        test.decide(denied, false)
        await test.task?.value
        guard test.events.last?.status == .cancelled, driver.captures == 0 else { exit(49) }
        print("PASS stop during confirmation, stale approval ignored and denied computer use")
        let paused = Fixture()
        let (stream, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        paused.suspend = { signal.yield($0); signal.finish() }
        test.makeClient = { _, _ in paused }
        test.makeDriver = { paused }
        let active = await start()
        let activeTask = test.task
        test.decide(active, true)
        var iterator = stream.makeAsyncIterator()
        guard let pending = await iterator.next(), !panel.isVisible, overlay.isVisible,
              pressShortcut(), paused.cancelled, !overlay.isVisible else { exit(56) }
        pending.resume()
        await activeTask?.value
        guard !test.busy, paused.actions.isEmpty, !panel.isVisible, test.events.isEmpty else { exit(57) }
        print("PASS global shortcut stops hidden computer use, overlay and active relay")
        test.makeClient = { _, _ in driver }
        test.makeDriver = { driver }
        let allowed = await start()
        test.decide(allowed, true)
        await test.task?.value
        guard test.events.count == 1, test.events[0].status == .succeeded,
              test.events[0].card == .computerUse(steps: Fixture.actions.map(\.historyLabel), result: Fixture.answer),
              test.response == Fixture.answer, driver.actions == Fixture.actions,
              panel.isVisible, test.presented, !overlay.isVisible else { exit(50) }
        print("PASS HarnessAssistant fake CLI → app relay → MCP socket → approved VisionLoop and computer use card")
        test.input = "Follow up"
        test.submit()
        await test.task?.value
        guard test.response == "Remembered.", test.events.isEmpty, driver.captures == 3 else { exit(51) }
        let local = Fixture()
        test.settings.mode = .local
        test.makeClient = { _, _ in local }
        test.makeDriver = { local }
        test.input = Fixture.goal
        test.submit()
        await test.task?.value
        guard test.response == Fixture.answer, test.events.isEmpty, local.actions == Fixture.actions else { exit(52) }
        let turns = test.conversation.turns()
        guard turns.map(\.status) == [.cancelled, .ok, .cancelled, .ok, .ok, .ok],
              turns.map(\.id) == Array(1...6), turns[3].assistant == Fixture.answer, turns[3].tools == ["Use Mac ✓"],
              turns[4].user == "Follow up", turns[5].mode == "local" else {
            print(turns.map { "\($0.id) \($0.status) \($0.mode) \($0.tools)" })
            exit(58)
        }
        try? FileManager.default.removeItem(at: test.conversation.directory)
        print("PASS follow-up history without screen access, Local vision routing and every turn saved")
    }

    func checkAssistantLive(useCodex: Bool) async -> Never {
        let kind: HarnessKind = useCodex || !HarnessDiscovery.default.status(for: .claude).installed ? .codex : .claude
        let chat = HarnessAssistant(settings: VisionSettings(mode: .harness, harnessKind: kind))
        var success = false
        let server = MCPServer(toolbox: AppleToolbox()) { event in
            // The toolbox emits .running before checking cancellation and dispatching a tool.
            guard event.tool == "system_info" else {
                withUnsafeCurrentTask { $0?.cancel() }
                return
            }
            print("\(kind.shortLabel) \(event.tool) \(event.status.rawValue)")
            if event.status == .succeeded, case .facts = event.card { success = true }
        }
        do {
            let answer = try await chat.run(prompt: "What time is it? Call only system_info once. Answer with the local time.",
                                            history: [], mcp: AssistantSession.attach(server), onText: { _ in })
            server.stop()
            print(answer)
            exit(success ? 0 : 53)
        } catch {
            server.stop()
            print("\(kind.shortLabel): \(error.localizedDescription)")
            exit(54)
        }
    }
}
