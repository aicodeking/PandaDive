import ScreenCaptureKit
import AppKit
import SwiftUI

@main @MainActor
struct RenderTests {
    private static var passed = 0
    private static var failed = 0
    private static var rendered = 0
    private static let directory = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }

    static func check(_ ok: Bool, _ name: String) {
        if ok { passed += 1 }
        else { failed += 1; print("FAIL \(name)") }
    }

    private static func parserTests() {
        let parse = MarkdownBlock.parse
        check(parse("").isEmpty, "Empty stream")
        check(parse("# Title\n## Today\n### Plans") == [.heading(1, "Title"), .heading(2, "Today"),
                                                        .heading(3, "Plans")], "Heading levels")
        check(parse("one\r\ntwo\r\n\r\nthree") == [.paragraph("one\ntwo"), .paragraph("three")], "CRLF")
        check(parse("- one\n  2. two\n    * three") == [.list([
            .init(marker: .bullet, text: "one", nested: false),
            .init(marker: .number("2."), text: "two", nested: true),
            .init(marker: .bullet, text: "three", nested: true)
        ])], "One level of nesting")
        check(parse("- [ ] open\n- [X] done") == [.list([
            .init(marker: .task(false), text: "open", nested: false),
            .init(marker: .task(true), text: "done", nested: false)
        ])], "Task state")
        check(parse("```swift\n  let x =") == [.code(language: "swift", source: "  let x =")], "Partial fence")
        check(parse("```") == [.code(language: "", source: "")], "Empty fence")
        check(parse("~~~~sh\n~~~\n~~~~\ntext") == [.code(language: "sh", source: "~~~"), .paragraph("text")],
              "Matching fence")
        check(parse("> Yes\n> Later\n---") == [.quote("Yes\nLater"), .rule], "Quote and rule")
        check(parse("- item\n* * *") == [.list([.init(marker: .bullet, text: "item", nested: false)]), .rule],
              "Rule after list")
        check(parse("> 🐼\n> 設計") == [.quote("🐼\n設計")], "Unicode quote")
        check(parse("| Name | Time |\n| :--- | ---: |\n| A | 9 |\n| B |") ==
              [.table(header: ["Name", "Time"], rows: [["A", "9"], ["B"]])], "Partially received table")
        check(parse("A | B\n--- | ---\nx\\|y | z") ==
              [.table(header: ["A", "B"], rows: [["x\\|y", "z"]])], "Table with escaped pipe")
        check(parse("a | b\nx | y") == [.paragraph("a | b\nx | y")], "Pipe prose")
        check(parse("**Hi** [there](https://example.org)") ==
              [.paragraph("**Hi** [there](https://example.org)")], "Preserve inline source")
        for end in markdown.indices { _ = parse(String(markdown[..<end])) }
        check(parse(markdown).count == 9, "Complete streaming sample")
    }

    private static let markdown = """
    # Studio schedule

    Your **two sessions** are booked for Tuesday. [Open the brief](https://example.org) for the *latest* notes.

    ## Before the review
    - [x] Reserve the studio
    - [ ] Prepare exports
      1. Check `cover.pdf`
      2. Share proofs

    > Bring both paper samples to the afternoon review.

    ---

    ### Sessions
    | Time | Session | Location |
    | :--- | --- | --- |
    | 9:30 | Design review | Studio B |
    | 14:00 | Print test | Workshop |

    ```swift
    let sessions = ["Design review", "Print test"]
    for title in sessions { print(title) }
    ```
    """

    private static var samples: [ToolCallEvent] {
        let start = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 9, minute: 30))!
        let cards: [(String, String, ToolCard)] = [
            ("calendar_events", "Checking your calendar", .events([
                .init(title: "Design review", start: start, end: start + 2700, calendar: "Studio", location: "Room B"),
                .init(title: "Print test", start: start + 16200, end: start + 18000, calendar: "Projects", location: "Workshop")
            ])),
            ("reminders_list", "Checking reminders", .reminders([
                .init(title: "Reserve the studio", due: nil, done: true, list: "Work"),
                .init(title: "Prepare exports", due: start, done: false, list: "Work")
            ])),
            ("notes_search", "Searching Notes", .notes([
                .init(title: "Paper samples", snippet: "Try a warmer stock for the foldout and a matte finish on the cover.", folder: "Studio")
            ])),
            ("files_search", "Finding files", .files([
                .init(name: "Cover.pdf", path: "/tmp/Studio/Cover.pdf", kind: "pdf", modified: start),
                .init(name: "Proof.png", path: "/tmp/Studio/Proof.png", kind: "png", modified: nil)
            ])),
            ("contacts_search", "Searching contacts", .contacts([
                .init(name: "Mina Lee", detail: "mina@example.org"), .init(name: "Alex Hill", detail: "alex@example.org")
            ])),
            ("mail_recent", "Checking your inbox", .mail([
                .init(subject: "Studio booking", sender: "Mina Lee", date: start, snippet: "Room B is booked for Tuesday."),
                .init(subject: "Your proofs", sender: "Alex Hill", date: start - 3600, snippet: "The new samples are ready.")
            ])),
            ("music_now_playing", "Checking what’s playing", .music(
                .init(title: "Pacific Light", artist: "Low Tide", album: "Postcards", playing: true))),
            ("shortcuts_list", "Listing shortcuts", .shortcuts(["Start focus", "Resize images", "Make PDF"])),
            ("system_info", "Checking your Mac", .facts(title: "MacBook Pro", rows: [
                .init(label: "Battery", value: "86%"), .init(label: "Volume", value: "40%")
            ])),
            ("screen_read", "Reading the screen", .screen(summary: "Preview is showing page 2 of Cover.pdf at 100%.")),
            ("computer_use", "Using your Mac", .computerUse(steps: ["Opened Preview", "Selected the second page"],
                                                           result: "The spread is ready for review.")),
            ("clipboard_read", "Reading your clipboard", .text("Please bring the paper samples."))
        ]
        return cards.map { tool, title, card in
            ToolCallEvent(id: tool, tool: tool, title: title, arguments: "{}", status: .succeeded, card: card)
        }
    }

    static func snapshot<V: View>(_ view: V, _ name: String, _ scheme: ColorScheme,
                                          width: CGFloat? = 440) async throws {
        let filename = "\(name)-\(scheme == .dark ? "dark" : "light").png"
        // ImageRenderer omits native glass and its child views. Host the real view hierarchy.
        let live = directory != nil && ProcessInfo.processInfo.environment["PANDADIVE_LIVE_RENDER"] == "1"
        let palette = AnswerPalette(scheme: scheme)
        let content = view.scrollDisabled(true).frame(width: width).padding(16)
            .background {
                palette.surface
                if live {
                    HStack(spacing: 8) {
                        ForEach(0..<10) { index in
                            Rectangle().fill(palette.accent.opacity(index.isMultiple(of: 3) ? 0.21 : 0.06))
                        }
                    }.rotationEffect(.degrees(28)).scaleEffect(2).clipped()
                }
            }
            .environment(\.colorScheme, scheme)
            .environment(\.appearsActive, live)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        window.center()
        window.display()
        if live, let directory {
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(300))
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
                check(false, "Missing test window for " + filename)
                return
            }
            let config = SCStreamConfiguration()
            config.width = Int(host.bounds.width * window.backingScaleFactor)
            config.height = Int(host.bounds.height * window.backingScaleFactor)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: target), configuration: config)
            let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            try data?.write(to: directory.appendingPathComponent("live-" + filename))
            check(data != nil && hasContent(image), "live-" + filename)
            rendered += 1
            return
        }
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        // Always 2x: a caching bitmap follows the display, and a 1x runner would halve every size below.
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int((host.bounds.width * 2).rounded(.up)),
            pixelsHigh: Int((host.bounds.height * 2).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            check(false, filename)
            return
        }
        bitmap.size = host.bounds.size
        if let native = host.bitmapImageRepForCachingDisplay(in: host.bounds),
           min(native.pixelsWide, native.pixelsHigh) <= 64 {
            print("SCALE \(filename) display \(window.backingScaleFactor)x, \(host.bounds.size) pt: "
                + "\(native.pixelsWide)x\(native.pixelsHigh) px, now \(bitmap.pixelsWide)x\(bitmap.pixelsHigh) px")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let image = bitmap.cgImage, image.width > 64, image.height > 64,
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
              data.count > 256, hasContent(image) else { check(false, filename); return }
        if let directory { try data.write(to: directory.appendingPathComponent(filename), options: .atomic) }
        rendered += 1
        check(true, filename)
    }

    private static func hasContent(_ image: CGImage) -> Bool {
        guard let bytes = image.dataProvider?.data, let base = CFDataGetBytePtr(bytes) else { return false }
        let stride = image.bitsPerPixel / 8
        for y in 0..<image.height {
            let row = base.advanced(by: y * image.bytesPerRow)
            for x in 0..<image.width where memcmp(base, row.advanced(by: x * stride), stride) != 0 {
                return true
            }
        }
        return false
    }

    private static func historySettingsTests() {
        let suite = "HistoryTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = ConversationStore(directory: root)
        let local = LocalModelManager(root: root, health: { _ in nil })
        func session() -> Session {
            Session(defaults: defaults, secrets: MemorySecretStore(), transport: { _ in fatalError("Network") },
                    localModel: local, conversation: store)
        }
        let first = session()
        check(!first.shareChatsBetweenModes, "Sharing defaults to off")
        first.shareChatsBetweenModes = true
        VisionSettings(mode: .local).save(to: defaults)
        let state = session()
        check(state.shareChatsBetweenModes, "Sharing persists across sessions")
        state.input = "Local request"
        state.submit()
        state.settings.mode = .bambooed
        state.reset()
        check(store.turns().map(\.mode) == ["local"], "Cancellation records the original mode")
        check(store.recent(scope: .init(mode: "bambooed", shareChats: true)).isEmpty,
              "Switching modes during a request cannot expose Local history")
        state.shareChatsBetweenModes = false
        check(!session().shareChatsBetweenModes, "Disabling sharing persists")
    }

    private final class MockScreen: ScreenDriver {
        var captures = 0
        func capture() async throws -> VisionObservation {
            captures += 1
            return VisionObservation(imageJPEG: Data([1]), thumbnailJPEG: Data([2]), screenWidth: 100, screenHeight: 100,
                                     displayOriginX: 0, displayOriginY: 0, activeApp: "Fixture", windowTitle: "")
        }
        func perform(_ action: VisionAction, on observation: VisionObservation) async throws { fatalError("Unexpected input") }
        func cancel() {}
    }

    private static func pairedScreenTests() async throws {
        let suite = "PairedTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let pairing = MCPPairing(directory: root.appendingPathComponent("MCP"))
        let store = ConversationStore(directory: root)
        try store.append(mode: "bambooed", user: "Private request", assistant: "Private answer", status: .ok)
        let secrets = MemorySecretStore()
        try secrets.write("fixture", account: HTTPVisionClient.bambooedKeyAccount)
        let state = Session(defaults: defaults, secrets: secrets, transport: { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            guard let data = request.httpBody else { return (Data(), response) } // warm-up
            let body = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(body["conversation"] == nil)
            let action: String
            switch body["step"] as? Int {
            case 1: action = #"{"kind":"conversation_history"}"#
            case 2:
                precondition((body["tool_output"] as? [String: Any])?["output"] as? String == "No conversation history available.")
                action = #"{"kind":"read_file","path":"~/fixture"}"#
            case 3:
                precondition((body["tool_output"] as? [String: Any])?["output"] as? String == "Denied by user.")
                action = #"{"kind":"answer","text":"Ready"}"#
            default: fatalError("Unexpected step")
            }
            return (Data(#"{"model":"fixture","thought":"","action":\#(action)}"#.utf8), response)
        }, conversation: store, pairing: pairing)
        state.connectPairedClients()
        let mac = MacScreenDriver()
        state.makeDriver = { mac }
        _ = state.guardedDriver(localRun: true)
        check(mac.isLocal, "Local driver can use the privacy exception")
        _ = state.guardedDriver()
        check(!mac.isLocal, "External and OCR drivers always reset the Local exception")
        let screen = MockScreen()
        state.makeDriver = { screen }
        let tools = SystemTools(approve: { _ in false })
        state.running = true
        do {
            _ = try await pairing.computerUse("Read screen", tools)
            check(false, "Busy panel accepted a paired request")
        } catch VisionFailure.message { check(screen.captures == 0 && pairing.screenBusy(), "Busy refusal before capture") }
        state.running = false
        for _ in 0..<2 {
            let reply = try await pairing.computerUse("Read screen", tools)
            check(reply.result == "Ready" && reply.steps.isEmpty && !state.busy, "Fresh scoped paired run")
        }
        check(screen.captures == 6 && store.turns().count == 1, "Paired calls never save turns")
        let audit = ConversationStore(directory: root.appendingPathComponent("MCP/Runs")).turns()
        check(audit.map(\.mode) == ["bambooed", "bambooed"] && audit.allSatisfy {
            $0.status == .ok && $0.assistant.isEmpty && $0.user == "computer_use"
        }, "Isolated paired run metadata records provider without prompts or answers")
        _ = try await pairing.screenText()
        check(screen.captures == 7 && !state.busy, "Paired OCR uses the same guarded driver")
    }

    private static func pickerTests(_ scheme: ColorScheme) async throws {
        let installed = Set(HarnessKind.allCases).subtracting([.agy, .kimi])
        let models: (HarnessKind) -> [HarnessModelChoice] = { _ in
            [.init(id: "", label: "Default"), .init(id: "sonnet", label: "Sonnet"), .init(id: "opus", label: "Opus")]
        }
        let picker = HarnessPicker(mode: .constant(.harness), kind: .constant(.claude),
                                   model: .constant("sonnet"), installed: installed, models: models)
        try await snapshot(HStack(spacing: 8) {
            HarnessPicker(mode: .constant(.local), kind: .constant(.dsh), model: .constant(""),
                          installed: installed, models: models)
            picker
            HarnessPicker(mode: .constant(.harness), kind: .constant(.gemini), model: .constant("long-custom-model-id"),
                          installed: installed, models: models)
            HarnessPicker(mode: .constant(.harness), kind: .constant(.codex), model: .constant(""),
                          installed: installed, models: models, compact: true)
        }, "picker", scheme)
        let menu = HarnessMenu(mode: .constant(.harness), kind: .constant(.claude), model: .constant("sonnet"),
                               installed: installed, models: models, expanded: .claude, close: {})
        try await snapshot(menu, "menu", scheme, width: nil)
        let closed = HarnessMenu(mode: .constant(.bambooed), kind: .constant(.claude), model: .constant(""),
                                 installed: installed, models: models, expanded: nil, close: {})
        try await snapshot(closed, "menu-best", scheme, width: nil)
        let suite = "RenderTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let state = Session(defaults: defaults, secrets: MemorySecretStore(), transport: { _ in fatalError("Network") },
                            harnessDiscovery: HarnessDiscovery(searchDirectories: []) { _ in false },
                            conversation: ConversationStore(directory: temp),
                            pairing: MCPPairing(directory: temp.appendingPathComponent("MCP")))
        state.presented = true
        check(state.showingSetup, "First launch opens setup")
        for step in ["provider", "permissions", "demo"] {
            try await snapshot(DivePanel(state: state).frame(width: state.width, height: state.height),
                               "setup-" + step, scheme, width: nil)
            state.setup.advance()
        }
        check(!state.hasSheet, "Completed setup returns to the composer")
        state.suggestions = Suggestions.chips(bundleID: "com.apple.Safari", selected: true)
        check(state.showingSuggestions, "Empty composer shows suggestions")
        try await snapshot(DivePanel(state: state).frame(width: state.width, height: state.height),
                           "suggestions", scheme, width: nil)
        state.choose(state.suggestions.last!)
        check(!state.running && !state.input.isEmpty && !state.hasSheet, "Draft suggestion stays editable")
        state.input = ""
        state.suggestionsEnabled = false
        check(defaults.bool(forKey: Suggestions.enabledKey) == false, "Suggestions switch persists")
        state.showSettings = true
        state.presented = true
        state.updateQuota(VisionQuota(plan: "pro", monthlyLimit: 6000, monthlyUsed: 0, monthlyRemaining: 6000))
        let client = state.makeClient(state.settings, state.secrets)
        check(client is HTTPVisionClient && client.taskLimit == 75, "Bambooed task limit and client")
        let controls = NSHostingView(rootView: ProviderSettings(state: state).providerControls
            .padding(.horizontal, 20).padding(.top, 16).frame(width: state.width - 48).fixedSize(horizontal: false, vertical: true))
        let needed = controls.fittingSize.height
        check(state.providerLabel == "Bambooed" && needed > 0 && needed <= state.sheetHeight,
              "Bambooed controls need \(needed) points within \(state.sheetHeight)")
        try await snapshot(DivePanel(state: state).frame(width: state.width, height: state.height),
                           "settings-bambooed", scheme, width: nil)
        for tab in SettingsTab.allCases where tab != .provider {
            state.settingsTab = tab
            try await snapshot(DivePanel(state: state).frame(width: state.width, height: state.height),
                               "settings-" + tab.rawValue.lowercased(), scheme, width: nil)
        }
        try await snapshot(BestTag(), "best-tag", scheme, width: nil)
        try await snapshot(BestTag(inverted: true).padding(4).background(AnswerPalette(scheme: scheme).accent),
                           "best-tag-selected", scheme, width: nil)
        for kind in HarnessKind.allCases {
            try await snapshot(HarnessLogo(kind: kind, size: 32), "logo-\(kind.rawValue)", scheme, width: nil)
        }
        try await snapshot(HarnessLogo(kind: nil, size: 32), "logo-panda", scheme, width: nil)
    }

    // Sky-style tool calls: chips, approval tabs, calendar timeline and an interleaved answer.
    static let skyStart = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 19))!
    static var skyAdd: ToolCallEvent {
        ToolCallEvent(id: "add", tool: "calendar_create_event", title: "Adding a calendar event",
                      arguments: #"{"end":"2026-12-17T01:00:00Z","location":"Trick Dog","start":"2026-12-17T00:00:00Z","title":"Drinks with Ari & Conrad"}"#,
                      status: .needsConfirmation,
                      card: .events([.init(title: "Dinner with Ari & Conrad", start: skyStart + 3600, end: skyStart + 3 * 3600,
                                           calendar: "Home", location: "Mijote", color: "#34AADC"),
                                     .init(title: "Drinks with Ari & Conrad", start: skyStart, end: skyStart + 3600,
                                           calendar: "Personal", location: "Trick Dog", color: "#1BADF8", isProposed: true)]))
    }
    static let skyMail = ToolCallEvent(id: "mail", tool: "mail_compose_draft", title: "Preparing a draft",
                                       arguments: #"{"body":"Does 7 at Trick Dog work before dinner?","subject":"Tonight","to":"ari@example.org"}"#,
                                       status: .needsConfirmation)

    static func skyTests(_ scheme: ColorScheme) async throws {
        let running = ToolCallEvent(id: "maps", tool: "maps_search", title: "Searching Maps", arguments: #"{"query":"bars"}"#, status: .running)
        var done = running
        done.status = .succeeded
        var failed = ToolCallEvent(id: "files", tool: "files_search", title: "Finding files", arguments: "{}", status: .failed)
        failed.error = "Allow Full Disk Access in System Settings."
        var added = skyAdd
        added.status = .succeeded
        var sent = skyMail
        sent.status = .succeeded
        check(ToolChip(events: [added, sent]).events.map(\.chipLabel) == ["Add Event", "Draft Email"], "Chip labels")
        check(added.appBundleID == "com.apple.iCal" && running.chipLabel == "Search Maps", "Chip icon ids")
        try await snapshot(ToolCallStack(events: [running]), "chip-running", scheme, width: nil)
        try await snapshot(ToolCallStack(events: [done]), "chip-done", scheme, width: nil)
        try await snapshot(ToolCallStack(events: [failed]), "chip-failed", scheme, width: nil)
        try await snapshot(ToolCallStack(events: [added, sent]), "chip-merged", scheme, width: nil)
        try await snapshot(ToolCallStack(events: [skyMail]), "approval", scheme, width: 480)
        try await snapshot(ToolCallStack(events: [added, skyMail]), "approval-tabs", scheme, width: 480)
        try await snapshot(ToolCallStack(events: [skyAdd, skyMail]), "calendar-timeline", scheme, width: 480)
        try await snapshot(AnswerTimeline(segments: skySegments, events: [done]), "interleaved", scheme, width: 480)
    }

    static let skySegments: [AnswerSegment] = [
        .text("Let me look for bars near Mijote."), .tools(["maps"]),
        .text("Two good options nearby:\n\n- **Trick Dog**, craft cocktails\n- True Laurel, seasonal menu")
    ]

    private static func png(_ image: NSImage) -> (CGImage, Data)? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return nil }
        return (cg, data)
    }

    /// Share of fully transparent pixels: the panda has no disc behind it.
    private static func clearShare(_ image: CGImage) -> Double {
        guard image.alphaInfo != .none, image.bitsPerPixel == 32,
              let bytes = image.dataProvider?.data, let base = CFDataGetBytePtr(bytes) else { return 0 }
        let alpha = [.premultipliedFirst, .first].contains(image.alphaInfo) ? 0 : 3
        var clear = 0
        for y in 0..<image.height {
            for x in 0..<image.width where base[y * image.bytesPerRow + x * 4 + alpha] == 0 { clear += 1 }
        }
        return Double(clear) / Double(image.width * image.height)
    }

    /// README art: a 512 px transparent hero and a strip of moods, both from the offscreen renderer.
    private static func readmeArt() {
        guard let (hero, heroData) = png(PandaRig.snapshot(.idle, points: 256, scale: 2, overflow: DiveOrb.overflow)) else {
            check(false, "panda-hero"); return
        }
        let corner = clearShare(hero.cropping(to: CGRect(x: 0, y: 0, width: 4, height: 4))!)
        check(hero.width >= 512 && corner == 1, "panda-hero is 512 px with clear corners")
        let moods: [PandaMood] = [.idle, .listening, .thinking, .runningTool, .done, .error]
        let tile: CGFloat = 160
        let px = Int(tile * 2)
        guard let ctx = CGContext(data: nil, width: px * moods.count, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { check(false, "panda-moods"); return }
        for (i, mood) in moods.enumerated() {
            guard let frame = png(PandaRig.snapshot(mood, points: tile, scale: 2, overflow: DiveOrb.overflow))?.0 else { continue }
            ctx.draw(frame, in: CGRect(x: px * i, y: 0, width: px, height: px))
        }
        guard let stripImage = ctx.makeImage(),
              let stripData = NSBitmapImageRep(cgImage: stripImage).representation(using: .png, properties: [:])
        else { check(false, "panda-moods"); return }
        check(hasContent(stripImage) && clearShare(stripImage) > 0.3, "panda-moods strip is transparent")
        rendered += 2
        if let directory {
            try? heroData.write(to: directory.appendingPathComponent("panda-hero.png"))
            try? stripData.write(to: directory.appendingPathComponent("panda-moods.png"))
        }
    }

    // The 3D panda: a deterministic posed frame per state, rendered offscreen.
    private static func pandaTests() async {
        let points = 40 * DiveOrb.overflow
        var frames = [PandaMood: Data]()
        for mood in PandaMood.allCases {
            let gaze = mood == .hover ? CGPoint(x: 90, y: -12) : nil
            guard let (image, data) = png(PandaRig.snapshot(mood, gaze: gaze, points: points, scale: 4,
                                                             overflow: DiveOrb.overflow)) else {
                check(false, "panda-\(mood.rawValue)"); continue
            }
            let clear = clearShare(image)
            check(image.width == Int(points * 4) && hasContent(image) && clear > 0.3 && clear < 0.9,
                  "panda-\(mood.rawValue) has a transparent backdrop (\(Int(clear * 100))% clear)")
            frames[mood] = data
            if let directory { try? data.write(to: directory.appendingPathComponent("panda-\(mood.rawValue).png")) }
            rendered += 1
        }
        check(Set(frames.values).count == PandaMood.allCases.count, "Every panda state looks different")
        readmeArt()
        // The GPU may round a handful of samples differently; allow off-by-one.
        let pixels = { () -> [UInt8] in
            let image = png(PandaRig.snapshot(.thinking, points: points, overflow: DiveOrb.overflow))?.0
            return image?.dataProvider?.data.map { [UInt8]($0 as Data) } ?? []
        }
        let first = pixels(), second = pixels()
        check(!first.isEmpty && first.count == second.count && zip(first, second).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
              "Panda frames are deterministic")
        if let (image, data) = png(PandaRig.snapshot(.idle, contrast: true, points: points, scale: 4, overflow: DiveOrb.overflow)) {
            check(data != frames[.idle] && clearShare(image) < (frames[.idle].flatMap { NSBitmapImageRep(data: $0)?.cgImage }.map(clearShare) ?? 0),
                  "Increase Contrast widens the silhouette")
            if let directory { try? data.write(to: directory.appendingPathComponent("panda-idle-contrast.png")) }
        }
        let done = PandaPose.of(.done, t: 1, local: 0.21, gaze: nil)
        let error = PandaPose.of(.error, t: 1, local: 0.21, gaze: nil)
        check(done.lift > 0.2 && done.squint == 1 && error.head.x > 0.2 && error.earDroop > 0.5, "Done hops, error droops")
        check(PandaPose.of(.done, t: 1, local: 3, gaze: nil).lift == 0, "Done hop settles")
        check(PandaPose.of(.idle, t: 3.9 * 4 + 0.08, local: 9, gaze: nil).eyeOpen < 0.1, "Idle blinks")

        let rig = PandaRig()
        rig.settle(.idle, local: 5, at: 10)
        rig.mood = .thinking
        rig.update(at: 10.05)
        let midway = Float(rig.parts.dots.opacity)
        for step in 1...40 { rig.update(at: 10.05 + Double(step) * 0.05) }
        check(midway > 0.05 && midway < 0.6 && rig.parts.dots.opacity > 0.99, "Moods blend smoothly (\(midway))")
        let gaze = PandaGaze()
        let watcher = PandaRig(gaze: gaze)
        watcher.settle(.idle, local: 5, at: 10)
        gaze.point = CGPoint(x: 200, y: 0)
        for step in 1...30 { watcher.update(at: 10 + Double(step) * 0.05) }
        check(watcher.parts.eyes[0].position.x > -0.3 && watcher.parts.neck.eulerAngles.y > 0.2,
              "Hover: head and eyes follow the pointer")

        let view = PandaSceneView(rig: PandaRig())
        view.active = true
        check(!view.isPlaying && view.hitTest(.zero) == nil, "Panda renders only on screen and never takes the mouse")
        let idleRate = view.preferredFramesPerSecond
        view.rig.mood = .thinking
        view.rig.update(at: 50)
        // onShown enqueues the frame-rate change on the main queue. Yield
        // until that block runs even when this test resumes on the same queue.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        check(idleRate == PandaSceneView.idleRate && view.preferredFramesPerSecond == 30, "Idle renders at a lower frame rate")
        let size = NSHostingView(rootView: DiveOrb(diameter: 40)).fittingSize
        let pill = NSHostingView(rootView: DiveOrb(diameter: 26, mood: .thinking)).fittingSize
        check(size == CGSize(width: 40, height: 40) && pill == CGSize(width: 26, height: 26), "Orb layout boxes unchanged")
    }

    static func main() async throws {
        _ = NSApplication.shared
        if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        parserTests()
        func approvalHeight(_ lines: Int) throws -> CGFloat {
            let command = Array(repeating: "echo visible", count: lines).joined(separator: "\n")
            let args = try JSONEncoder().encode(["command": command])
            let event = ToolCallEvent(id: "approval", tool: "shell", title: "Shell",
                                      arguments: String(decoding: args, as: UTF8.self), status: .needsConfirmation)
            return NSHostingView(rootView: ApprovalCard(events: [event]).frame(width: 440)).fittingSize.height
        }
        check(try approvalHeight(13) > approvalHeight(12), "Approval exposes command past line 12")
        historySettingsTests()
        try await pairedScreenTests()
        try await sessionTests()
        await pandaTests()
        for kind in HarnessKind.allCases {
            check(HarnessLogo.marks[kind]?.isValid == true, "\(kind.rawValue) vector")
        }
        for scheme in [ColorScheme.light, .dark] {
            try await snapshot(MarkdownView(markdown: markdown), "markdown", scheme)
            try await snapshot(MarkdownView(markdown: "```swift\nlet id = \"\(String(repeating: "a", count: 120))"),
                         "streaming", scheme)
            for event in samples { try await snapshot(ToolCallView(event: event), event.tool, scheme) }
            let confirm = ToolCallEvent(id: "create", tool: "mail_compose_draft", title: "Preparing a draft",
                                        arguments: #"{"to":"mina@example.org","subject":"Studio","body":"See you at 9:30."}"#,
                                        status: .needsConfirmation)
            let running = ToolCallEvent(id: "run", tool: "notes_search", title: "Searching Notes", arguments: "{}",
                                        status: .running)
            let failed = ToolCallEvent(id: "fail", tool: "files_search", title: "Finding files", arguments: "{}",
                                       status: .failed, card: .text("No access"), error: "No access")
            let cancelled = ToolCallEvent(id: "cancel", tool: "calendar_create_event", title: "Adding an event",
                                          arguments: "{}", status: .cancelled, error: "Cancelled")
            try await snapshot(ToolCallStack(events: [running, failed, cancelled]), "statuses", scheme)
            try await snapshot(ToolCallStack(events: samples + [confirm]), "stack", scheme)
            try await skyTests(scheme)
            for seconds in [12, 120] {
                let pill = { (cap: CGFloat) in
                    NSHostingView(rootView: ActivityPill(activity: .waitingToLoad(seconds: seconds), shortcut: "⌃⌥Space",
                                                         maxWidth: cap).environment(\.colorScheme, scheme)).fittingSize.width
                }
                let capped = pill(380), natural = pill(10_000)
                check(capped == natural, "Waiting \(seconds)s label fits untruncated (\(capped) vs \(natural))")
            }
            let long = NSHostingView(rootView: ActivityPill(activity: .runningTool(String(repeating: "Long tool ", count: 12)),
                                                            shortcut: "⌃⌥Space")).fittingSize.width
            check(long <= 380 + 24, "Long tool labels stay capped (\(long))")
            // Glass-only view: cacheDisplay renders it blank, so only the live README render captures it.
            if ProcessInfo.processInfo.environment["PANDADIVE_LIVE_RENDER"] == "1" {
                try await snapshot(ActivityPill(activity: .waitingToLoad(seconds: 12), shortcut: "⌃⌥Space"),
                               "activity-waiting", scheme, width: nil)
            }
            try await pickerTests(scheme)
        }
        print("\(passed) passed, \(failed) failed (\(rendered) PNGs)")
        if failed != 0 { exit(1) }
    }
}
