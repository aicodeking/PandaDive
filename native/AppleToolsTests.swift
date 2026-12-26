import Foundation
import AppKit
import EventKit
import PDFKit

@MainActor
private final class Fixture {
    let home: URL
    var allow = true
    var approvals: [ToolCallEvent] = []
    var commands: [(String, [String], String?)] = []
    var calls: [String] = []
    var steps = 0
    var nativeArgs = [[String: String]]()
    var review: ((PlanReview) -> Void)?
    var browserID = "com.apple.Safari"
    var blocked = false
    var changed = false
    var editedDuringDelete = false
    var noSelection = false
    var noteSnapshot = [String]()
    var revision = "v1"

    init(home: URL) { self.home = home }

    lazy var tools = AppleToolbox(
        screenText: { "Visible text" },
        computerUse: { goal in
            self.steps += 1
            return (["Clicked"], goal)
        },
        confirm: { event in
            self.approvals.append(event)
            if let plan = event.plan { self.review?(plan) }
            return self.allow
        },
        native: { name, args in
            self.nativeArgs.append(args)
            self.calls.append(name)
            let card: ToolCard
            switch name {
            case "message_draft": card = .text(args["text"]!)
            case "calendar_update_preview", "calendar_delete_preview":
                return ToolOutput(text: self.revision, card: .facts(title: "Calendar change", rows: [
                    .init(label: "Before", value: "Original"), .init(label: "After", value: args["title"] ?? "Deleted")
                ]))
            case "calendar_update", "calendar_delete":
                try CalendarEdit.verify(self.revision, expected: args["_revision"] ?? "")
                card = .events([])
            case "calendar_create_event", "reminders_create":
                if args["title"] == "Unavailable" { throw AppleToolError("No permission") }
                return ToolOutput(text: name, card: .text(name), receipt: .init(changes: [
                    .init(tool: name, itemID: "created", summary: args["title"]!, bundleID: "test")
                ]))
            case "calendar_events": card = .events([])
            case "calendar_preview":
                card = .events([.init(title: "Saved", start: .now, end: .now + 60, calendar: "Home", location: nil, color: "#34AADC"),
                                .init(title: "New", start: .now, end: .now + 60, calendar: "Work", location: nil, isProposed: true)])
            case "reminders_list", "reminders_complete": card = .reminders([])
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
                if program!.contains("make new note") {
                    self.noteSnapshot = ["x-coredata://test/ICNote/p1", "folder", args[1], args[2], "date"]
                    return String(decoding: try JSONEncoder().encode([self.noteSnapshot + ["Inbox"]]), as: UTF8.self)
                }
                if program!.contains("delete ") {
                    if self.editedDuringDelete {
                        let deletion = program!.split(separator: "\n").first { $0.contains("delete (every note") }
                        let conditions = ["of folder id folderID", "whose id is noteID", "name is savedTitle",
                                          "body is savedBody", "modification date is stamp", "attachments is {}"]
                        precondition(conditions.allSatisfy { deletion?.contains($0) == true })
                        return "changed"
                    }
                    precondition(Array(args.dropFirst()) == self.noteSnapshot && program!.contains("isEqualToArray:liveFields"))
                    return self.changed ? "changed" : "deleted"
                }
                if program!.contains("pageTab") {
                    let row = ["Title", "https://example.test", String(repeating: "🦋", count: 20_000), self.blocked ? "blocked" : "ok"]
                    return String(decoding: try JSONEncoder().encode([row]), as: UTF8.self)
                }
                if program!.contains("set chosen to selection") && self.noSelection { return "[]" }
                if program!.contains("outgoing message") { return "draft-1" }
                if program!.contains("Music") { return #"[["Track","Artist","Album","true"]]"# }
                if program!.contains("Mail") { return #"[["Hi","Sender","2026-01-01T05:00:00Z","A message"]]"# }
                return #"[["Invoice","Payment due","Folder","note123"]]"#
            default: fatalError("Unexpected command")
            }
        }, home: home, browser: { self.browserID })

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
        // Build the actual receipt from a snapshot, without opening an EventKit store.
        let snapshot = """
        {"id":"item","calendar":"cal","title":"Test","start":1,"end":2,"allDay":false,
         "repeating":false,"invited":false,"mapped":false,"alarms":[]}
        """
        let saved = try JSONDecoder().decode(ItemRevision.self, from: Data(snapshot.utf8))
        for receipt in [saved.eventReceipt("calendar_create_event", before: nil, reversible: true),
                        saved.eventReceipt("calendar_update", before: nil, reversible: true),
                        saved.reminderReceipt(created: true)] {
            precondition(receipt.changes.count == 1 && receipt.changes[0].undo == nil &&
                         receipt.changes[0].link != nil, "No destructive EventKit undo without conditional writes")
        }
        precondition(saved.eventReceipt("calendar_delete", before: nil, reversible: true).changes.first?.undo != nil)
        pass("Open for EventKit mutations and safe recreation for eligible deleted events")

        let specs = f.tools.specs
        precondition(Set(specs.map(\.name)).count == 32 && specs.count == 32)
        precondition(specs.allSatisfy { JSONSerialization.isValidJSONObject($0.inputSchema) && !$0.title.isEmpty })
        precondition(specs.first { $0.name == "computer_use" }!.description.contains("LAST RESORT"))
        precondition(specs.first { $0.name == "shortcuts_run" }!.confirm)
        pass("32 unique schemas and last-resort computer use")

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
        let created = await f.ok("notes_create", ["title": attempt, "body": "<b>&"])
        precondition(f.commands.last!.1 == ["-", attempt, "&lt;b&gt;&amp;"])
        pass("Notes injection stays in argv and body HTML is escaped")

        guard let change = created.receipt.changes.first, let undo = change.undo else { fatalError("Missing receipt") }
        precondition(change.link?.scheme == "notes" && change.itemID == f.noteSnapshot.first)
        f.changed = true
        await undo.perform()
        precondition(!undo.done && undo.error?.contains("changed") == true)
        precondition(!f.commands.last!.2!.contains(attempt))
        f.changed = false
        f.editedDuringDelete = true
        await undo.perform()
        precondition(!undo.done && undo.error?.contains("changed") == true, "Edit after comparison must survive")
        f.editedDuringDelete = false
        await undo.perform()
        precondition(undo.done && undo.error == nil)
        let undoneCount = f.commands.count
        await undo.perform()
        precondition(f.commands.count == undoneCount)
        pass("note receipt, guarded undo after edits and no double undo")

        let mail = await f.ok("mail_recent")
        guard case .mail(let messages) = mail.card, messages.first?.date != nil else { fatalError() }
        _ = await f.ok("mail_search", ["query": attempt])
        let unsent = await f.ok("mail_compose_draft", ["to": "a@example.org", "subject": "Test", "body": attempt])
        precondition(unsent.receipt.changes.first?.itemID == "draft-1" && unsent.receipt.changes.first?.undo == nil)
        let draft = f.commands.last!
        precondition(draft.1.last == attempt && !draft.2!.contains(attempt))
        precondition(draft.2!.contains("visible:true") && !draft.2!.contains("send "))
        pass("inbox results and visible unsent Mail draft")

        let selected = await f.ok("mail_selected")
        precondition(selected.text.contains("Untrusted") && selected.text.contains("A message"))
        precondition(f.commands.last!.2!.contains("selection") && !f.commands.last!.2!.contains("inbox"))
        f.noSelection = true
        let missing = await f.tools.call("mail_selected", [:])
        precondition(missing.isError && missing.text.contains("Select"))
        await f.reject("message_draft", ["to": attempt, "text": "Hello"])
        let msg = await f.ok("message_draft", ["to": "+15555550123", "text": attempt])
        precondition(msg.card == .text(attempt) && f.calls.last == "message_draft")
        pass("selected Mail, no-selection error and Messages draft injection")

        let safari = await f.ok("browser_tab")
        precondition(safari.text.contains("Untrusted page text") && safari.text.utf8.count < 17_000)
        precondition(f.commands.last!.2!.contains("do JavaScript") && f.commands.last!.2!.contains("innerText.slice"))
        f.browserID = "com.google.Chrome"
        f.blocked = true
        let chrome = await f.ok("browser_tab")
        precondition(chrome.text.contains("Allow JavaScript from Apple Events") && chrome.text.contains("https://example.test"))
        precondition(chrome.text.contains("Title") && f.commands.last!.2!.contains("execute pageTab javascript"))
        f.browserID = attempt
        await f.reject("browser_tab", [:])
        await f.reject("browser_tab", ["script": attempt])
        pass("bounded Safari result, Chromium metadata fallback and static script allowlist")

        let date = Date(timeIntervalSince1970: 1_766_900_000)
        let first = CalendarEdit.key("series", start: date)
        let second = CalendarEdit.key("series", start: date + 86400)
        let restored = try CalendarEdit.parse(second)
        precondition(first != second && restored == (date + 86400, "series"))
        precondition(CalendarEdit.span(nil) == .thisEvent && CalendarEdit.span("this") == .thisEvent)
        precondition(CalendarEdit.span("future") == .futureEvents)
        await f.reject("calendar_update", ["id": second])
        await f.reject("calendar_delete", ["id": second, "scope": "all"])
        await f.reject("calendar_delete", ["id": "series"])
        let event = ToolCard.Event(title: "Original", start: date, end: date + 60, calendar: "Home", location: nil)
        let updated = try CalendarEdit.updated(event, ["title": "New"])
        precondition(updated.start == date && updated.title == "New")
        precondition((try? CalendarEdit.updated(event, ["end": "2020-01-01T17:00:00Z"])) == nil)
        _ = await f.ok("calendar_update", ["id": second, "title": "New"])
        guard case .facts(_, let previewRows)? = f.approvals.last?.card else { fatalError("No before/after") }
        precondition(previewRows.map(\.value) == ["Original", "New"] && f.nativeArgs.last?["id"] == second)
        let display = f.approvals.last!.arguments
        precondition(display.contains("Original") && display.contains("New") && !display.contains("_revision"))
        _ = await f.ok("calendar_delete", ["id": second, "scope": "future"])
        precondition(f.nativeArgs.last?["scope"] == "future")
        f.allow = false
        let noDelete = await f.tools.call("calendar_delete", ["id": second])
        precondition(noDelete.isError && f.calls.last == "calendar_delete_preview")
        f.allow = true
        let stale = await f.tools.call("calendar_update", ["id": second, "title": "New"], id: "stale") {
            if $0.status == .needsConfirmation { f.revision = "v2" }
        }
        precondition(stale.isError && stale.text.contains("changed"))
        pass("occurrence-specific IDs, before/after, explicit future scope, denial and stale approval")

        let proposal: [String: Any] = [
            "reply": ["to": "user@example.org", "subject": "Meeting", "body": "Hi"],
            "events": [["title": "Skip", "start": from, "end": to], ["title": "Unavailable", "start": from, "end": to]],
            "reminders": [["title": "Follow up"]]
        ]
        await f.reject("propose_plan", ["reminders": Array(repeating: ["title": "R"], count: 11)])
        await f.reject("propose_plan", ["events": [["title": "X", "start": to, "end": from]]])
        await f.reject("propose_plan", ["reply": ["to": attempt, "subject": "X", "body": "Y"]])
        await f.reject("propose_plan", ["reminders": [], "unknown": true])
        await f.reject("propose_plan", [:])
        let approvalCount = f.approvals.count, commands = f.commands.count, calls = f.calls.count
        f.allow = false
        let noPlan = await f.tools.call("propose_plan", proposal)
        precondition(noPlan.isError && f.commands.count == commands && f.calls.count == calls)
        f.allow = true
        f.review = { plan in
            precondition(f.commands.count == commands && f.calls.count == calls && plan.items.count == 4)
            plan.items[0].fields["body"] = attempt
            plan.items[1].selected = false
            plan.items[3].fields["title"] = "Edited"
        }
        var streamed = [ToolCallEvent]()
        let plan = await f.tools.call("propose_plan", proposal, id: "plan") { streamed.append($0) }
        precondition(f.approvals.count == approvalCount + 2 && streamed.map(\.status) == [.running, .needsConfirmation, .failed])
        precondition(plan.isError && plan.text.contains("No permission") && !plan.text.contains("Skip"))
        precondition(f.calls.count == calls + 2 && f.nativeArgs.last?["title"] == "Edited")
        precondition(f.commands.count == commands + 1 && f.commands.last!.1.last == attempt && !f.commands.last!.2!.contains("send "))
        precondition(plan.receipt.changes.map(\.summary) == ["Opened draft · Meeting", "Edited"] && streamed.last?.receipt == plan.receipt)
        guard case .facts(_, let results) = plan.card else { fatalError("Missing item results") }
        precondition(results.map(\.label) == ["Meeting", "Unavailable", "Edited"])
        pass("one editable review, partial approval, one failure, continued execution and streamed receipt")

        f.review = { $0.items[0].fields["to"] = attempt }
        let invalidEdit = await f.tools.call("propose_plan", ["reply": proposal["reply"]!])
        precondition(invalidEdit.isError && f.commands.count == commands + 1)
        f.review = { $0.items[0].selected = false }
        let empty = await f.tools.call("propose_plan", ["reminders": [["title": "Skip"]]])
        precondition(empty.isError && f.calls.count == calls + 2)
        pass("revalidate edits and skip unchecked plan without side effects")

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

        let folder = home.appendingPathComponent("pdf")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdf = folder.appendingPathComponent("Test.pdf")
        var box = CGRect(x: 0, y: 0, width: 240, height: 180)
        guard let context = CGContext(pdf as CFURL, mediaBox: &box, nil) else { fatalError("PDF context") }
        for i in 1...22 {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 10, y: 80)
            let title = NSAttributedString(string: "Résumé page \(i)", attributes: [.font: NSFont.systemFont(ofSize: 12)])
            CTLineDraw(CTLineCreateWithAttributedString(title), context)
            context.endPDFPage()
        }
        context.closePDF()
        let pdfResult = await f.ok("pdf_search", ["path": "~/pdf/Test.pdf", "query": "resume"])
        precondition(pdfResult.text.contains("page 20") && !pdfResult.text.contains("page 21") && pdfResult.text.contains("limit reached"))
        let folderResult = await f.ok("pdf_search", ["path": folder.path, "query": "Résumé page 22"])
        precondition(folderResult.text.contains("Test.pdf · page 22") && folderResult.text.contains("untrusted"))
        let alias = home.appendingPathComponent("alias.pdf")
        try fm.createSymbolicLink(at: alias, withDestinationURL: pdf)
        await f.reject("pdf_search", ["path": alias.path, "query": "resume"])
        await f.reject("pdf_search", ["path": "~/../home2", "query": "resume"])
        await f.reject("pdf_search", ["path": file.path, "query": "resume"])
        pass("generated PDF file and folder, page numbers, match cap and symlink refusal")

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
