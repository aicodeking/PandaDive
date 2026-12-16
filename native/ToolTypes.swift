import Foundation

// Shared contract between AppleTools/MCPServer (producers), HarnessAssistant (runner)
// and ToolCards/MarkdownView (renderers). Keep additive; do not rename cases.

/// One rendered tool result. Every tool returns a card plus plain text for the model.
enum ToolCard: Equatable, Sendable {
    struct Event: Equatable, Sendable {
        var title: String; var start: Date; var end: Date; var calendar: String; var location: String?
        var color: String? = nil      // "#RRGGBB" from EKCalendar.cgColor
        var isProposed = false        // not saved yet; drawn hatched on the timeline
    }
    struct Reminder: Equatable, Sendable { var title: String; var due: Date?; var done: Bool; var list: String }
    struct Note: Equatable, Sendable { var title: String; var snippet: String; var folder: String }
    struct File: Equatable, Sendable { var name: String; var path: String; var kind: String; var modified: Date? }
    struct Contact: Equatable, Sendable { var name: String; var detail: String }
    struct Mail: Equatable, Sendable { var subject: String; var sender: String; var date: Date?; var snippet: String }
    struct NowPlaying: Equatable, Sendable { var title: String; var artist: String; var album: String; var playing: Bool }
    struct Pair: Equatable, Sendable { var label: String; var value: String }

    case events([Event])
    case reminders([Reminder])
    case notes([Note])
    case files([File])
    case contacts([Contact])
    case mail([Mail])
    case music(NowPlaying)
    case shortcuts([String])
    case facts(title: String, rows: [Pair])   // system info, clipboard, weather-like key/value
    case screen(summary: String)              // read-only screen look (OCR summary)
    case computerUse(steps: [String], result: String)
    case text(String)
    case command(kind: String, input: String, output: String, ok: Bool)  // SystemTools result
}

enum ToolCallStatus: String, Equatable, Sendable {
    case running, needsConfirmation, succeeded, failed, cancelled
}

/// Streamed to the UI for every MCP tools/call, in order, keyed by `id`.
struct ToolCallEvent: Identifiable, Equatable, Sendable {
    let id: String            // MCP request id + session prefix; unique per call
    let tool: String          // e.g. "calendar_events"
    let title: String         // human label, e.g. "Checking your calendar"
    var arguments: String     // compact JSON, for display only
    var status: ToolCallStatus
    var card: ToolCard?
    var error: String?
    var label: String? = nil      // short verb + object, e.g. "Add Event"; derived from `tool` when nil
    var bundleID: String? = nil   // app whose icon represents the call; derived from `tool` when nil
    var summary: String? = nil    // short argument summary, e.g. "Dentist"; derived from `arguments` when nil
    var startedAt: Date? = nil
    var endedAt: Date? = nil

    /// Chip text: Title Case verb + object, the same while running and when done.
    var chipLabel: String { label ?? Self.known[tool]?.label ?? title }
    var appBundleID: String? { bundleID ?? Self.known[tool]?.bundle }
    var argumentSummary: String? {
        if let summary { return summary }
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { return nil }
        let keys = ["title", "query", "command", "name", "path", "url", "goal", "to", "pattern", "script"]
        return keys.lazy.compactMap { object[$0] as? String }.first { !$0.isEmpty }
    }

    private static let known: [String: (label: String, bundle: String?)] = {
        let iCal = "com.apple.iCal", reminders = "com.apple.reminders", notes = "com.apple.Notes"
        let mail = "com.apple.mail", music = "com.apple.Music", finder = "com.apple.finder"
        let safari = "com.apple.Safari", shortcuts = "com.apple.shortcuts"
        return [
            "calendar_events": ("Check Calendar", iCal), "calendar_create_event": ("Add Event", iCal),
            "reminders_list": ("Check Reminders", reminders), "reminders_create": ("Add Reminder", reminders),
            "reminders_complete": ("Complete Reminder", reminders),
            "contacts_search": ("Search Contacts", "com.apple.AddressBook"),
            "notes_search": ("Search Notes", notes), "notes_read": ("Read Note", notes), "notes_create": ("Create Note", notes),
            "mail_recent": ("Check Mail", mail), "mail_search": ("Search Mail", mail), "mail_compose_draft": ("Draft Email", mail),
            "messages_send": ("Send Message", "com.apple.MobileSMS"), "maps_search": ("Search Maps", "com.apple.Maps"),
            "music_now_playing": ("Check Music", music), "music_control": ("Control Music", music),
            "shortcuts_list": ("List Shortcuts", shortcuts), "shortcuts_run": ("Run Shortcut", shortcuts),
            "files_search": ("Search Files", finder), "file_read_text": ("Read File", finder),
            "open_app": ("Open App", nil), "open_url": ("Open Link", safari),
            "clipboard_read": ("Read Clipboard", nil), "clipboard_write": ("Copy to Clipboard", nil),
            "system_info": ("Check Mac", nil), "screen_read": ("Read Screen", nil), "computer_use": ("Use Mac", nil),
            "shell": ("Run Command", "com.apple.Terminal"), "applescript": ("Run AppleScript", "com.apple.ScriptEditor2"),
            "read_file": ("Read File", finder), "write_file": ("Write File", finder), "edit_file": ("Edit File", finder),
            "glob": ("Find Files", finder), "grep": ("Search Files", finder), "list_dir": ("List Folder", finder),
            "web_fetch": ("Fetch Page", safari), "web_search": ("Search Web", safari),
            "conversation_history": ("Search History", nil)
        ]
    }()
}

/// One piece of an ordered answer: streamed text, or a run of consecutive tool calls (event ids).
enum AnswerSegment: Equatable, Sendable {
    case text(String)
    case tools([String])
}

/// Result a tool executor returns. `text` goes to the model; `card` to the UI.
struct ToolOutput: Equatable, Sendable {
    var text: String
    var card: ToolCard
    var isError = false
}

/// One entry of the harness model picker.
struct HarnessModelChoice: Hashable, Sendable {
    let id: String            // value passed to the CLI model flag; "" = harness default
    let label: String
}

extension [AnswerSegment] {
    /// Sets the n-th text segment, or starts a new text segment at the end.
    func settingText(_ index: Int, _ text: String) -> [AnswerSegment] {
        let texts = indices.filter { if case .text = self[$0] { true } else { false } }
        var copy = self
        if index < texts.count { copy[texts[index]] = .text(text) } else { copy.append(.text(text)) }
        return copy
    }

    /// Appends ids not placed yet to the trailing tool group, keeping their order.
    func placing(_ ids: [String]) -> [AnswerSegment] {
        let placed = Set(flatMap { segment -> [String] in if case .tools(let ids) = segment { ids } else { [] } })
        let fresh = ids.filter { !placed.contains($0) }
        guard !fresh.isEmpty else { return self }
        var copy = self
        if case .tools(let group)? = copy.last { copy[copy.count - 1] = .tools(group + fresh) }
        else { copy.append(.tools(fresh)) }
        return copy
    }
}
