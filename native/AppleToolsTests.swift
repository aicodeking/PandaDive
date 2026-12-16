import Foundation

@MainActor
private final class Fixture {
    let home: URL
    var allow = true
    var approvals: [ToolCallEvent] = []
    var commands: [(String, [String], String?)] = []
    var calls: [String] = []
    var steps = 0

    init(home: URL) { self.home = home }

    lazy var tools = AppleToolbox(
        screenText: { "Visible text" },
        computerUse: { goal in
            self.steps += 1
            return (["Clicked"], goal)
        },
        confirm: { event in
            self.approvals.append(event)
            return self.allow
        },
        native: { name, _ in
            self.calls.append(name)
            let card: ToolCard
            switch name {
            case "calendar_events", "calendar_create_event": card = .events([])
            case "calendar_preview":
                card = .events([.init(title: "Saved", start: .now, end: .now + 60, calendar: "Home", location: nil, color: "#34AADC"),
                                .init(title: "New", start: .now, end: .now + 60, calendar: "Work", location: nil, isProposed: true)])
            case "reminders_list", "reminders_create", "reminders_complete": card = .reminders([])
            case "contacts_search": card = .contacts([])
            case "open_app", "open_url": card = .text("Opened")
            case "system_info", "clipboard_read", "clipboard_write": card = .facts(title: name, rows: [])
            default: fatalError("Unexpected native call")
            }
            return ToolOutput(text: name, card: card)
        },
        command: { path, args, program in
            self.commands.append((path, args, program))
            switch path {
            case "/usr/bin/shortcuts": return args == ["list"] ? "Light\nDark" : "Done"
            case "/usr/bin/pmset": return "90%"
            case "/usr/bin/mdfind":
                let paths = (0..<25).map { self.home.path + "/item\($0)" }
                return (["/outside"] + paths).joined(separator: "\0")
            case "/usr/bin/osascript":
                precondition(args.first == "-" && program!.contains("on run argv"))
                if program!.contains("output volume") { return "54" }
                if program!.contains("make new note") { return "Inbox" }
                if program!.contains("outgoing message") { return "" }
                if program!.contains("Music") { return #"[["Track","Artist","Album","true"]]"# }
                if program!.contains("Mail") { return #"[["Hi","Sender","2026-01-01T05:00:00Z","A message"]]"# }
                return #"[["Invoice","Payment due","Folder","note123"]]"#
            default: fatalError("Unexpected command")
            }
        }, home: home)

    func ok(_ name: String, _ args: [String: Any] = [:]) async -> ToolOutput {
        let before = approvals.count
        let value = await tools.call(name, args)
        precondition(!value.isError, "\(name) failed: \(value.text)")
        let confirm = tools.specs.first { $0.name == name }!.confirm
        precondition(approvals.count == before + (confirm ? 1 : 0))
        if confirm { precondition(approvals.last?.tool == name && approvals.last?.status == .needsConfirmation) }
        return value
    }

    func reject(_ name: String, _ args: [String: Any]) async {
        let count = approvals.count + calls.count + commands.count + steps
        let value = await tools.call(name, args)
        precondition(value.isError && !value.text.isEmpty, "Unexpected success: \(name)")
        precondition(count == approvals.count + calls.count + commands.count + steps)
    }
}

@main @MainActor
private struct AppleToolsTests {
    static func main() async throws {
        var count = 0
        func pass(_ name: String) {
            count += 1
            print("PASS \(name)")
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let home = base.appendingPathComponent("home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let f = Fixture(home: home)
        let specs = f.tools.specs
        precondition(Set(specs.map(\.name)).count == 25 && specs.count == 25)
        precondition(specs.allSatisfy { JSONSerialization.isValidJSONObject($0.inputSchema) && !$0.title.isEmpty })
        precondition(specs.first { $0.name == "computer_use" }!.description.contains("LAST RESORT"))
        precondition(specs.first { $0.name == "shortcuts_run" }!.confirm)
        pass("25 unique schemas and last-resort computer use")

        await f.reject("bogus", [:])
        await f.reject("calendar_events", ["from": false])
        await f.reject("reminders_create", ["title": "  "])
        await f.reject("contacts_search", ["query": 12])
        await f.reject("notes_read", ["id": Date()])
        await f.reject("mail_recent", ["unexpected": "1"])
        await f.reject("mail_compose_draft", ["to": "x\nbcc:bad@example.com", "subject": "A", "body": "B"])
        await f.reject("clipboard_write", ["text": String(repeating: "a", count: 65_537)])
        await f.reject("shortcuts_run", ["name": "--help"])
        await f.reject("open_app", ["name": "x/y"])
        await f.reject("notes_search", ["query": "ab\0c"])
        await f.reject("music_control", ["action": "quit"])
        pass("invalid arguments rejected before confirmation or execution")

        let from = "2026-01-05T11:30:00.000-05:00", to = "2026-01-05T17:00:00Z"
        for date in ["today", "2026-02-30T12:00:00Z", "2026-01-05T24:00:00Z", "2026-01-05T12:00:00+25:00", to] {
            await f.reject("calendar_events", ["from": date, "to": to])
        }
        await f.reject("reminders_create", ["title": "Test", "due": "2026-02-30T12:00:00Z"])
        await f.reject("calendar_create_event", ["title": "Test", "start": to, "end": from])
        _ = await f.ok("calendar_events", ["from": from, "to": to])
        _ = await f.ok("calendar_create_event", ["title": "Test", "start": from, "end": to])
        guard case .events(let preview)? = f.approvals.last?.card else { fatalError("missing calendar preview") }
        precondition(preview.map(\.isProposed) == [false, true] && preview[0].color == "#34AADC")
        precondition(f.calls.suffix(2) == ["calendar_preview", "calendar_create_event"])
        _ = await f.ok("reminders_list")
        _ = await f.ok("reminders_create", ["title": "Rent", "due": to])
        _ = await f.ok("reminders_complete", ["id": "123"])
        _ = await f.ok("contacts_search", ["query": "Ali"])
        pass("ISO-8601 dates, calendar, reminders and contacts routing")

        for url in ["file:///tmp/a", "javascript:alert(1)", "ftp://example.com", "https://", "http:foo"] {
            await f.reject("open_url", ["url": url])
        }
        _ = await f.ok("open_url", ["url": "https://example.com"])
        _ = await f.ok("open_app", ["name": "TextEdit"])
        _ = await f.ok("clipboard_read")
        _ = await f.ok("clipboard_write", ["text": "Test"])
        pass("web-only URLs, app and clipboard routing")

        let attempt = "\"\nend tell\ndo shell script \"echo injected\"\n--"
        let notes = await f.ok("notes_search", ["query": attempt])
        precondition(f.commands.last!.1 == ["-", "notes_search", attempt])
        precondition(!f.commands.last!.2!.contains(attempt) && notes.text.contains("note123"))
        _ = await f.ok("notes_read", ["id": "note123"])
        _ = await f.ok("notes_create", ["title": attempt, "body": "<b>&"])
        precondition(f.commands.last!.1 == ["-", attempt, "&lt;b&gt;&amp;"])
        pass("Notes injection stays in argv and body HTML is escaped")

        let mail = await f.ok("mail_recent")
        guard case .mail(let messages) = mail.card, messages.first?.date != nil else { fatalError() }
        _ = await f.ok("mail_search", ["query": attempt])
        _ = await f.ok("mail_compose_draft", ["to": "a@example.org", "subject": "Test", "body": attempt])
        let draft = f.commands.last!
        precondition(draft.1.last == attempt && !draft.2!.contains(attempt))
        precondition(draft.2!.contains("visible:true") && !draft.2!.contains("send "))
        pass("inbox results and visible unsent Mail draft")

        _ = await f.ok("music_now_playing")
        for action in ["play", "pause", "next", "previous"] {
            let output = await f.ok("music_control", ["action": action])
            guard case .music(let track) = output.card, track.playing else { fatalError() }
        }
        let info = await f.ok("system_info")
        precondition(info.text.contains("90%") && info.text.contains("54%"))
        _ = await f.ok("shortcuts_list")
        _ = await f.ok("shortcuts_run", ["name": "Dark"])
        precondition(f.commands.last!.1 == ["run", "Dark"])
        pass("Music, system facts and Shortcuts")

        let search = await f.ok("files_search", ["query": "item"])
        guard case .files(let files) = search.card else { fatalError() }
        precondition(files.count == 20 && files.allSatisfy { $0.path.hasPrefix(home.path + "/") })
        precondition(f.commands.last!.1 == ["-0", "-onlyin", home.path, "-name", "item"])
        pass("Spotlight home scope and 20-result cap")

        let file = home.appendingPathComponent("file")
        let other = base.appendingPathComponent("home2")
        try Data("private".utf8).write(to: other)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        for path in [file.path, other.path, "~/../home2", "~/.", "relative"] {
            await f.reject("file_read_text", ["path": path])
        }
        try fm.removeItem(at: file)
        for data in [Data([255, 254]), Data([0, 65]), Data(repeating: 65, count: 65_537)] {
            try data.write(to: file)
            await f.reject("file_read_text", ["path": file.path])
        }
        try Data(repeating: 65, count: 65_536).write(to: file)
        let read = await f.ok("file_read_text", ["path": "~/file"])
        precondition(read.text.count == 65_536)
        pass("file boundaries, symlinks, directories, binary and 64 KiB limit")

        let visible = await f.ok("screen_read")
        precondition(visible.card == .screen(summary: "Visible text") && f.steps == 0)
        let use = await f.ok("computer_use", ["goal": "Go"])
        precondition(use.card == .computerUse(steps: ["Clicked"], result: "Go") && f.steps == 1)
        pass("read-only screen and injected computer use")

        f.allow = false
        let before = f.commands.count
        let cancelled = await f.tools.call("shortcuts_run", ["name": "Light"])
        precondition(cancelled.isError && cancelled.text == "Cancelled." && before == f.commands.count)
        let denied = await f.tools.call("computer_use", ["goal": "Go"])
        precondition(denied.isError && f.steps == 1)
        pass("declined confirmation prevents actions")
        print("\(count) passed, 0 failed")
    }
}
