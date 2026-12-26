import Foundation

@main
@MainActor
struct RoutinesTests {
    private static var count = 0
    private static func check(_ condition: Bool, _ note: String = "", line: Int = #line) {
        guard condition else { print("FAIL Routines line \(line) \(note)"); exit(1) }
        count += 1
    }

    private static func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    /// No live Calendar, Notification Center, timers, user data, or sleeps.
    @MainActor private final class Fixture {
        let store: RoutineStore
        var now = date("2026-01-05T08:00:00Z")
        var zone = TimeZone(secondsFromGMT: 0)!
        var events: [RoutineMeeting] = []
        var calendarDenied = false
        var busy = false
        var runs: [RoutineRun] = []
        var posted: [RoutineResult] = []
        var opened: [RoutineResult] = []
        var onRun: (() -> Void)?
        var inFlight = 0
        var peak = 0
        var fail = false

        init(_ root: URL) { store = RoutineStore(directory: root.appendingPathComponent(UUID().uuidString)) }

        func scheduler() -> RoutineScheduler {
            RoutineScheduler(store: store, now: { self.now }, timeZone: { self.zone }, meetings: { interval in
                if self.calendarDenied { throw RoutineError("Calendar denied") }
                return self.events.filter { interval.contains($0.start) }
            }, notifier: { self.posted.append($0) }, isBusy: { self.busy }, runner: { run in
                self.inFlight += 1
                defer { self.inFlight -= 1 }
                self.peak = max(self.peak, self.inFlight)
                self.runs.append(run)
                self.onRun?()
                await Task.yield()
                if self.fail { throw RoutineError("Run failed") }
                return "Answer \(self.runs.count)"
            }, openResult: { self.opened.append($0) })
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("routines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try templatesAndPolicy()
        try persistence(root)
        await daylightSaving(root)
        await calendarDays(root)
        await wakeAndQueue(root)
        await meetings(root)
        print("PASS Routines \(count) checks")
    }

    private static func templatesAndPolicy() throws {
        let item = Routine(name: "Report", prompt: "🍵 {{ topic }} {{when}} {{topic}}", mode: .local,
                           inputs: ["when": "today", "topic": "milk"])
        check(item.fields == ["topic", "when"])
        check(try item.render() == "🍵 milk today milk")
        check(try item.render(["topic": "{{when}}"]) == "🍵 {{when}} today {{when}}")
        check((try? item.render(["when": " "])) == nil)
        var blank = Routine(name: "A", prompt: "{{input}}", mode: .harness)
        check(blank.validationError == nil)
        blank.schedule.frequency = .weekly
        check(blank.validationError != nil)
        blank.enabled = false
        check(blank.validationError == nil)
        blank.schedule.minutesBefore = -1
        check(blank.validationError != nil)

        let legacy = RoutinePolicy(allowedTools: ["computer_use", "screen_read", "notes_create"])
        check(!RoutinePolicy.approvable.contains("computer_use") && !legacy.allows(tool: "computer_use")
              && !legacy.allows(tool: "screen_read") && legacy.allows(tool: "notes_create"), "legacy screen grant ignored")
        let safe = RoutinePolicy()
        let elevated = RoutinePolicy(allowedTools: RoutinePolicy.approvable.union(
            ["shell", "applescript", "propose_plan", "future", "messages_send", "*"]))
        for tool in ["mail_search", "notes_read", "calendar_events", "file_read_text", "read_file", "grep",
                     "browser_tab", "pdf_search", "mail_selected", "conversation_history", "system_info"] {
            check(safe.allows(tool: tool), tool)
        }
        for tool in RoutinePolicy.approvable {
            check(!safe.allows(tool: tool), tool)
            check(elevated.allows(tool: tool), tool)
        }
        for tool in ["shell", "applescript", "propose_plan", "future", "messages_send", "*", "Shell",
                     "SHELL", "computer_use ", "read_file\0shell"] {
            check(!elevated.allows(tool: tool), tool)
        }
        check(!safe.allows(tool: "read_file", arguments: ["kind": "write_file"]))
        check(!safe.allows(tool: "calendar_events", arguments: ["title": "write"]))
        check(!safe.allows(tool: "reminders_list", arguments: ["id": "would-complete"]))
        check(safe.allows(tool: "read_file", arguments: ["kind": "read_file", "path": "report", "limit": 50]))
        check(safe.allows(tool: "notes_read", arguments: ["id": "note-id"]))
        check(safe.allows(tool: "reminders_list", arguments: ["list": "work"]))
        check(!safe.allows(tool: "music_now_playing", arguments: ["action": "play"]))
        let single = RoutinePolicy(allowedTools: ["notes_create"])
        check(single.allows(tool: "notes_create", arguments: ["title": "test"]))
        check(!single.allows(tool: "reminders_create"))
    }

    private static func persistence(_ root: URL) throws {
        let f = Fixture(root), manager = FileManager.default
        let store = f.store
        let initial = try store.load()
        check(initial.routines == [.meetingPrep] && !initial.routines[0].enabled)
        check(!manager.fileExists(atPath: store.file.path))
        try store.save(initial)
        check(try manager.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int == 0o600)
        check(try manager.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int == 0o700)
        let reader = try FileHandle(forReadingFrom: store.file)
        try store.save(.init(routines: []))
        check(try store.load().routines.isEmpty)
        let previous = try JSONDecoder().decode(RoutineStore.Archive.self, from: reader.readToEnd()!)
        check(previous.routines == initial.routines, "atomic replacement preserves prior inode")
        try reader.close()
        check(try manager.contentsOfDirectory(atPath: store.directory.path) == ["routines.json"])
        var legacy = Routine.meetingPrep
        legacy.allowedTools = ["computer_use", "notes_create"]
        try store.save(.init(routines: [legacy]))
        check(try store.load().routines.first?.allowedTools == ["notes_create"], "retire only the saved screen grant")
        let newer = Data(#"{"version":99}"#.utf8)
        try newer.write(to: store.file)
        let s = f.scheduler()
        check(s.needsReload && s.errorMessage?.contains("99") == true)
        check(!s.save(.meetingPrep))
        check(try Data(contentsOf: store.file) == newer)
        let damaged = Data("{bad-json".utf8)
        try damaged.write(to: store.file)
        s.reload()
        let files = try manager.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        check(files.count == 1 && files[0].lastPathComponent.hasPrefix("routines-corrupt-"))
        check(try Data(contentsOf: files[0]) == damaged)
        let expectedPath = store.directory.appendingPathComponent(files[0].lastPathComponent).path
        check(try Data(contentsOf: URL(fileURLWithPath: expectedPath)) == damaged)
        check(s.needsReload && s.errorMessage?.contains(expectedPath) == true, s.errorMessage ?? "missing warning")
        check(!s.save(.meetingPrep))
        s.reload()
        check(!s.needsReload && s.routines == [.meetingPrep])
    }

    private static func daylightSaving(_ root: URL) async {
        let f = Fixture(root)
        f.zone = TimeZone(identifier: "America/New_York")!
        f.now = date("2026-03-08T06:59:59Z")
        let s = f.scheduler()
        var daily = Routine(name: "Daily", prompt: "Go", mode: .local,
                            schedule: .init(frequency: .daily, hour: 2, minute: 30))
        check(s.save(daily))
        await s.tick().value
        check(f.runs.isEmpty)
        f.now = date("2026-03-08T07:00:00Z")
        await s.tick().value
        check(f.runs.count == 1, "spring gap moves to 03:00")
        f.now = date("2026-03-09T06:29:59Z")
        await s.tick().value
        check(f.runs.count == 1)
        f.now = date("2026-03-09T06:30:00Z")
        await s.tick().value
        check(f.runs.count == 2, "resumes 02:30")
        f.now = date("2026-11-01T05:29:59Z")
        daily.schedule.hour = 1
        check(s.save(daily))
        await s.tick().value
        check(f.runs.count == 2)
        f.now = date("2026-11-01T05:30:00Z")
        await s.tick().value
        check(f.runs.count == 3, "first 01:30")
        f.now = date("2026-11-01T06:30:00Z")
        let restart = f.scheduler()
        await restart.tick().value
        check(f.runs.count == 3, "second 01:30 and restart")
        f.now = date("2026-11-01T05:32:00Z")
        await restart.tick().value
        check(f.runs.count == 3, "clock rollback")
        f.zone = TimeZone(identifier: "America/Los_Angeles")!
        f.now = date("2026-11-01T08:30:00Z")
        await restart.tick().value
        check(f.runs.count == 3, "travel within the same local day")
        f.now = date("2026-11-02T09:30:00Z")
        await restart.tick().value
        check(f.runs.count == 4, "next 01:30 Pacific")
    }

    private static func calendarDays(_ root: URL) async {
        let f = Fixture(root), s = f.scheduler()
        let weekdays = Routine(name: "Work", prompt: "Go", mode: .local, schedule: .init(frequency: .weekdays))
        let weekly = Routine(name: "Sat", prompt: "Go", mode: .local, schedule: .init(frequency: .weekly, weekday: 7))
        check(s.save(weekdays) && s.save(weekly))
        f.now = date("2026-01-09T09:00:00Z")
        await s.tick().value
        check(f.runs.map(\.name) == ["Work"])
        f.now = date("2026-01-10T09:00:00Z")
        await s.tick().value
        check(f.runs.map(\.name) == ["Work", "Sat"])
        f.now = date("2026-01-11T09:00:00Z")
        await s.tick().value
        check(f.runs.count == 2)
        let late = Routine(name: "Late", prompt: "Go", mode: .local,
                           schedule: .init(frequency: .daily, hour: 23, minute: 45))
        check(s.save(late))
        f.now = date("2026-01-12T00:30:00Z")
        await s.tick().value
        check(f.runs.last?.name == "Late", "catch-up crosses midnight")
    }

    private static func wakeAndQueue(_ root: URL) async {
        let f = Fixture(root), s = f.scheduler()
        let item = Routine(name: "Daily", prompt: "Hello {{who}}", mode: .local, inputs: ["who": "World"],
                           schedule: .init(frequency: .daily), allowedTools: ["notes_create", "shell"])
        let manual = Routine(name: "Manual", prompt: "Hi {{who}}", mode: .harness)
        check(s.save(item) && s.save(manual))
        check(s.routines.first { $0.id == item.id }?.allowedTools == ["notes_create"])
        f.now = date("2026-01-05T11:00:01Z")
        await s.tick().value
        check(f.runs.isEmpty, "too old")
        f.now = date("2026-01-06T11:00:00Z")
        f.busy = true
        await s.tick().value
        s.run(manual.id, inputs: ["who": "Sam"])
        s.run(manual.id, inputs: ["who": "Sam"])
        await s.tick().value
        check(f.runs.isEmpty && s.queued(item.id) && s.queued(manual.id))
        f.busy = false
        f.onRun = { [weak s] in s?.tick(); s?.tick() }
        await s.tick().value
        check(f.runs.map(\.prompt) == ["Hello World", "Hi Sam"], "inclusive 2h and only one manual")
        check(f.peak == 1 && s.running == nil)
        check(f.runs.first?.policy?.allows(tool: "notes_create") == true)
        check(f.runs.first?.mode == .local && f.runs.last?.mode == .harness && f.runs.last?.policy == nil)
        check(f.scheduler().routines.first { $0.id == item.id }?.lastResult?.text == "Answer 1")
        f.now = date("2026-01-07T09:00:00Z")
        f.busy = true
        await s.tick().value
        check(s.queued(item.id))
        f.now = date("2026-01-07T11:00:01Z")
        f.busy = false
        await s.tick().value
        check(f.runs.count == 2 && !s.queued(item.id), "expired while queued")
        f.now = date("2026-01-08T09:00:00Z")
        f.fail = true
        await s.tick().value
        await s.tick().value
        check(f.runs.count == 3 && s.routines.first { $0.id == item.id }?.lastResult?.failed == true)
        var disabled = item
        disabled.enabled = false
        check(s.save(disabled))
        f.now = date("2026-01-09T09:01:00Z")
        await s.tick().value
        check(s.save(item))
        await s.tick().value
        check(f.runs.count == 3, "no retroactive runs on enable")
    }

    private static func meetings(_ root: URL) async {
        let f = Fixture(root), s = f.scheduler()
        var prep = Routine.meetingPrep
        check(prep.schedule.minutesBefore == 10 && !prep.enabled && prep.mode == .harness)
        let start = date("2026-01-05T09:00:00Z")
        let first = RoutineMeeting(id: "a", start: start, title: "Review {{input}}", attendees: ["Lee"])
        f.events = [
            first, first,
            RoutineMeeting(id: "solo", start: start, title: "Solo", attendees: []),
            RoutineMeeting(id: "day", start: start, title: "Day", attendees: ["Dan"], allDay: true),
            RoutineMeeting(id: "b", start: start, title: "Next", attendees: ["Ari"])
        ]
        f.now = date("2026-01-05T08:49:59Z")
        prep.enabled = true
        check(s.save(prep))
        await s.tick().value
        check(f.runs.isEmpty)
        f.now = date("2026-01-05T08:50:00Z")
        f.calendarDenied = true
        await s.tick().value
        check(s.calendarError == "Calendar denied" && f.runs.isEmpty)
        f.calendarDenied = false
        f.busy = true
        await s.tick().value
        check(s.queued(prep.id))
        f.events.removeAll { $0.id == "b" }
        f.busy = false
        await s.tick().value
        check(s.calendarError == nil && f.runs.count == 1 && f.posted.count == 1)
        check(f.runs.first?.prompt.contains("Review {{input}}") == true && f.runs.first?.prompt.contains("Lee") == true)
        check(f.runs.first?.policy?.allowedTools.isEmpty == true)
        f.events.append(RoutineMeeting(id: "c", start: start, title: "Other", attendees: ["Ada"]))
        await s.tick().value
        check(f.runs.count == 2 && f.posted.count == 2)
        let restart = f.scheduler()
        restart.showResult(f.posted[0].id)
        check(f.opened == [f.posted[0]], "older notification opens its own result")
        await restart.tick().value
        check(f.runs.count == 2)
        f.events.append(RoutineMeeting(id: "d", start: start, title: "Too late", attendees: ["Lee"]))
        f.now = start
        await restart.tick().value
        check(f.runs.count == 2, "skip meetings already underway")
        restart.delete(prep.id)
        check(f.scheduler().routines.isEmpty)
        restart.showResult(f.posted[0].id)
        check(f.opened.count == 1 && restart.errorMessage != nil)
    }
}
