import AppKit
import Contacts
import EventKit
import Foundation

private struct AppleToolError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private typealias Args = [String: String]

struct ToolSpec {
    let name: String
    let title: String
    let description: String
    let confirm: Bool
    private let required: [String]
    private let optional: [String]
    private static let actions = ["play", "pause", "next", "previous"]
    private static let dates = ["from", "to", "start", "end", "due"]

    fileprivate init(_ name: String, _ title: String, _ description: String, _ required: [String] = [],
                     optional: [String] = [], confirm: Bool = false) {
        self.name = name
        self.title = title
        self.description = description
        self.required = required
        self.optional = optional
        self.confirm = confirm
    }

    private func limit(_ key: String) -> Int {
        switch key {
        case "text", "body": return 65_536
        case "url", "path", "goal": return 4096
        default: return 512
        }
    }

    private func isDate(_ key: String) -> Bool {
        Self.dates.contains(key) && name != "mail_compose_draft"
    }

    var inputSchema: [String: Any] {
        var properties = [String: Any]()
        for key in required + optional {
            var field: [String: Any] = ["type": "string", "minLength": 1, "maxLength": limit(key)]
            if isDate(key) { field["format"] = "date-time" }
            if key == "action" { field["enum"] = Self.actions }
            properties[key] = field
        }
        return ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    fileprivate func validate(_ input: [String: Any]) throws -> Args {
        guard Set(required).isSubset(of: input.keys), Set(input.keys).isSubset(of: required + optional) else {
            throw AppleToolError("Check the arguments for \(name). Required fields: \(required.joined(separator: ", ")).")
        }
        var args = Args()
        for (key, value) in input {
            guard let s = value as? String, s.utf8.count <= limit(key), !s.utf8.contains(0),
                  !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppleToolError("Provide nonempty text for \(key) up to \(limit(key)) bytes.")
            }
            if isDate(key), parseTimestamp(s) == nil {
                throw AppleToolError("Use an ISO-8601 date and time with time zone for \(key).")
            }
            args[key] = s
        }
        if let start = args["from"] ?? args["start"], let end = args["to"] ?? args["end"] {
            let interval = parseTimestamp(end)!.timeIntervalSince(parseTimestamp(start)!)
            guard interval > 0, interval <= 366 * 86400 else {
                throw AppleToolError("The end must follow the start by at most 366 days.")
            }
        }
        if let action = args["action"], !Self.actions.contains(action) {
            throw AppleToolError("Choose play, pause, next or previous.")
        }
        if let raw = args["url"] {
            guard let url = URL(string: raw, encodingInvalidCharacters: false),
                  ["http", "https"].contains(url.scheme?.lowercased()), url.host?.isEmpty == false,
                  url.user == nil, url.password == nil else { throw AppleToolError("Provide an HTTP or HTTPS URL.") }
        }
        if let value = args["name"], value.hasPrefix("-") || value.contains("/") || value.rangeOfCharacter(from: .controlCharacters) != nil {
            throw AppleToolError("Provide a name without flags or path components.")
        }
        if name == "mail_compose_draft", args["to"]?.range(of: #"^[^@\s,;<>]+@[^@\s,;<>]+$"#, options: .regularExpression) == nil {
            throw AppleToolError("Provide one email address.")
        }
        return args
    }
}

private func parseTimestamp(_ s: String) -> Date? {
    let pattern = #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])\z"#
    guard s.range(of: pattern, options: .regularExpression) != nil else { return nil }
    let parts = s.prefix(10).split(separator: "-").compactMap { Int($0) }
    let day = DateComponents(year: parts[0], month: parts[1], day: parts[2])
    guard day.isValidDate(in: Calendar(identifier: .gregorian)) else { return nil }
    let formatter = ISO8601DateFormatter()
    if s.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
    return formatter.date(from: s)
}

private extension ToolOutput {
    static func rows(_ rows: [String], _ card: ToolCard) -> ToolOutput {
        ToolOutput(text: rows.isEmpty ? "No matches." : rows.joined(separator: "\n"), card: card)
    }
    static func message(_ text: String, error: Bool = false) -> ToolOutput {
        ToolOutput(text: text, card: .text(text), isError: error)
    }
}

@MainActor
final class AppleToolbox {
    typealias Native = @MainActor (String, [String: String]) async throws -> ToolOutput
    typealias Command = @MainActor (String, [String], String?) async throws -> String
    typealias ComputerUse = @MainActor (String) async throws -> (steps: [String], result: String)

    let specs: [ToolSpec] = [
        .init("calendar_events", "Checking your calendar", "List events in an ISO-8601 time range.", ["from", "to"]),
        .init("calendar_create_event", "Adding a calendar event", "Add to the default calendar using ISO-8601 times.",
              ["title", "start", "end"], optional: ["location"], confirm: true),
        .init("reminders_list", "Checking reminders", "List incomplete reminders and IDs.", optional: ["list"]),
        .init("reminders_create", "Creating a reminder", "Create a reminder with optional ISO-8601 due time.",
              ["title"], optional: ["due", "list"], confirm: true),
        .init("reminders_complete", "Completing a reminder", "Complete an item by ID from reminders_list.", ["id"], confirm: true),
        .init("contacts_search", "Searching contacts", "Find names, phone numbers and email addresses by name.", ["query"]),
        .init("notes_search", "Searching Notes", "Find notes by title or text, returning IDs.", ["query"]),
        .init("notes_read", "Reading a note", "Read plain text by ID from notes_search.", ["id"]),
        .init("notes_create", "Creating a note", "Create a plain text note.", ["title", "body"], confirm: true),
        .init("mail_recent", "Checking your inbox", "Read the latest ten inbox messages."),
        .init("mail_search", "Searching Mail", "Search inbox subjects and senders.", ["query"]),
        .init("mail_compose_draft", "Preparing a draft", "Open a visible Mail draft for review. Never sends.",
              ["to", "subject", "body"], confirm: true),
        .init("music_now_playing", "Checking what’s playing", "Show the current Music track and playback state."),
        .init("music_control", "Controlling Music", "Control playback in Music.", ["action"]),
        .init("shortcuts_list", "Listing shortcuts", "List available Apple Shortcuts."),
        .init("shortcuts_run", "Running a shortcut", "Run an Apple Shortcut by name after approval.", ["name"], confirm: true),
        .init("files_search", "Finding files", "Find up to 20 files under your home directory by name.", ["query"]),
        .init("file_read_text", "Reading a file", "Read a regular UTF-8 text file under home, at most 64 KiB.", ["path"]),
        .init("open_app", "Opening an app", "Open an installed app by name.", ["name"]),
        .init("open_url", "Opening a link", "Open an HTTP or HTTPS URL in the default browser.", ["url"]),
        .init("clipboard_read", "Reading your clipboard", "Read clipboard text."),
        .init("clipboard_write", "Updating your clipboard", "Replace the clipboard with text.", ["text"], confirm: true),
        .init("system_info", "Checking your Mac", "Get date, time, battery, volume, appearance and frontmost app."),
        .init("screen_read", "Reading the screen", "Read visible screen text without interacting."),
        .init("computer_use", "Using your Mac", "LAST RESORT: interact with the Mac only when no other tool can do it.",
              ["goal"], confirm: true)
    ]

    private let screenText: @MainActor () async throws -> String
    private let computerUse: ComputerUse
    private let confirm: @MainActor (ToolCallEvent) async -> Bool
    private let native: Native
    private let command: Command
    private let home: URL

    init(screenText: @escaping @MainActor () async throws -> String = { throw AppleToolError("Screen reading unavailable.") },
         computerUse: @escaping ComputerUse = { _ in throw AppleToolError("Computer use unavailable.") },
         confirm: @escaping @MainActor (ToolCallEvent) async -> Bool = { _ in false },
         native: Native? = nil, command: Command? = nil, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.screenText = screenText
        self.computerUse = computerUse
        self.confirm = confirm
        self.native = native ?? NativeServices().perform
        self.command = command ?? runCommand
        self.home = home.resolvingSymlinksInPath()
    }

    func call(_ name: String, _ args: [String: Any]) async -> ToolOutput {
        await call(name, args, id: UUID().uuidString, onEvent: { _ in })
    }

    func call(_ name: String, _ args: [String: Any], id: String,
              onEvent: @MainActor (ToolCallEvent) -> Void) async -> ToolOutput {
        let spec = specs.first { $0.name == name }
        let json = JSONSerialization.isValidJSONObject(args) ?
            try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes]) : nil
        var event = ToolCallEvent(id: id, tool: name, title: spec?.title ?? "Unknown tool",
                                  arguments: String(decoding: json ?? Data(), as: UTF8.self), status: .running,
                                  startedAt: Date())
        onEvent(event)
        let output: ToolOutput
        do {
            try Task.checkCancellation()
            guard let spec else { throw AppleToolError("Unknown tool: \(name)") }
            let values = try spec.validate(args)
            if spec.confirm {
                event.status = .needsConfirmation
                if name == "calendar_create_event" { event.card = await calendarPreview(values) }
                onEvent(event)
                guard await confirm(event) else { throw CancellationError() }
            }
            try Task.checkCancellation()
            output = try await execute(name, values)
        } catch is CancellationError {
            event.status = .cancelled
            output = .message("Cancelled.", error: true)
        } catch {
            output = .message(error.localizedDescription, error: true)
        }
        if event.status != .cancelled { event.status = output.isError ? .failed : .succeeded }
        event.card = output.card
        event.error = output.isError ? output.text : nil
        event.endedAt = Date()
        onEvent(event)
        return output
    }

    /// The proposed event plus that day's saved events, for the approval timeline. Read-only.
    private func calendarPreview(_ args: Args) async -> ToolCard {
        let proposed = ToolCard.Event(title: args["title"] ?? "", start: parseTimestamp(args["start"] ?? "") ?? Date(),
                                      end: parseTimestamp(args["end"] ?? "") ?? Date(), calendar: "",
                                      location: args["location"], isProposed: true)
        if case .events(let list)? = try? await native("calendar_preview", args).card, list.contains(where: \.isProposed) {
            return .events(list)
        }
        return .events([proposed])
    }

    private func execute(_ name: String, _ args: Args) async throws -> ToolOutput {
        switch name {
        case "screen_read":
            let text = try await screenText()
            return ToolOutput(text: text, card: .screen(summary: text))
        case "computer_use":
            let result = try await computerUse(args["goal"]!)
            return ToolOutput(text: result.result, card: .computerUse(steps: result.steps, result: result.result))
        case "notes_read", "notes_search", "notes_create": return try await notes(name, args)
        case "mail_recent", "mail_search", "mail_compose_draft": return try await mail(name, args)
        case "music_now_playing", "music_control": return try await music(args["action"] ?? "")
        case "shortcuts_list", "shortcuts_run":
            let parameters = args["name"].map { ["run", $0] } ?? ["list"]
            let result = try await command("/usr/bin/shortcuts", parameters, nil)
            let lines = result.split(separator: "\n").map(String.init)
            return .rows(lines.isEmpty && name == "shortcuts_run" ? ["Shortcut finished."] : lines,
                         .shortcuts(args["name"].map { [$0] } ?? lines))
        case "files_search":
            let paths = try await command("/usr/bin/mdfind", ["-0", "-onlyin", home.path, "-name", args["query"]!], nil)
            let files = paths.split(separator: "\0").filter { $0.hasPrefix(home.path + "/") }.prefix(20).map {
                fileCard(URL(fileURLWithPath: String($0)))
            }
            return .rows(files.map(\.path), .files(files))
        case "file_read_text": return try await readText(args["path"]!, home: home)
        case "system_info":
            let battery = try await command("/usr/bin/pmset", ["-g", "batt"], nil)
            let volume = try await script("return output volume of (get volume settings)", [])
            let info = try await native(name, args)
            guard case let .facts(title, rows) = info.card else { return info }
            return facts(title, rows + [.init(label: "Battery", value: battery), .init(label: "Volume", value: volume + "%")])
        default: return try await native(name, args)
        }
    }

    // Only static script fragments go into the program. All variable data travels via argv.
    private func script(_ source: String, _ argv: [String]) async throws -> String {
        let program = """
        use framework "Foundation"
        use scripting additions
        on jsonRows(theRows)
            set payload to current application's NSJSONSerialization's dataWithJSONObject:theRows options:0 |error|:(missing value)
            return (current application's NSString's alloc()'s initWithData:payload encoding:4) as text
        end jsonRows
        on isoDate(d)
            return (current application's NSISO8601DateFormatter's new()'s stringFromDate:d) as text
        end isoDate
        on run argv
        \(source)
        end run
        """
        return try await command("/usr/bin/osascript", ["-"] + argv, program)
    }

    private func rows(_ source: String, _ argv: [String], fields: Int) async throws -> [[String]] {
        let value = try await script(source, argv)
        guard let rows = try? JSONDecoder().decode([[String]].self, from: Data(value.utf8)),
              rows.allSatisfy({ $0.count == fields }) else { throw AppleToolError("Couldn’t read the app’s response.") }
        return rows
    }

    private func notes(_ name: String, _ args: Args) async throws -> ToolOutput {
        if let body = args["body"], let title = args["title"] {
            let html = body.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\n", with: "<br>")
            let folder = try await script("""
                set {noteTitle, noteHTML} to argv
                tell application "Notes"
                    set f to default folder of default account
                    make new note at f with properties {name:noteTitle, body:noteHTML}
                    return name of f
                end tell
                """, [title, html])
            return ToolOutput(text: "Created \(title) in \(folder).",
                              card: .notes([.init(title: title, snippet: String(body.prefix(200)), folder: folder)]))
        }
        let result = try await rows("""
            set {operation, q} to argv
            set matchesList to {}
            tell application "Notes"
                if operation is "notes_read" then
                    set foundNotes to {note id q}
                else
                    set foundNotes to (every note whose name contains q or plaintext contains q)
                end if
                repeat with n in foundNotes
                    set t to plaintext of n
                    if operation is "notes_search" and length of t > 200 then set t to text 1 thru 200 of t
                    if length of t > 65536 then set t to text 1 thru 65536 of t
                    set end of matchesList to {name of n, t, name of container of n, id of n}
                    if length of matchesList ≥ 20 then exit repeat
                end repeat
            end tell
            return my jsonRows(matchesList)
            """, [name, args["id"] ?? args["query"]!], fields: 4)
        let notes = result.map { ToolCard.Note(title: $0[0], snippet: $0[1], folder: $0[2]) }
        return .rows(result.map { "\($0[0]) (\($0[2]), id: \($0[3]))\n\($0[1])" }, .notes(notes))
    }

    private func mail(_ name: String, _ args: Args) async throws -> ToolOutput {
        if name == "mail_compose_draft" {
            let to = args["to"]!, subject = args["subject"]!, body = args["body"]!
            _ = try await script("""
                set {addr, subj, msg} to argv
                tell application "Mail"
                    set draftMessage to make new outgoing message with properties {subject:subj, content:msg, visible:true}
                    tell draftMessage to make new to recipient at end of to recipients with properties {address:addr}
                    activate
                end tell
                """, [to, subject, body])
            return ToolOutput(text: "Opened a draft to \(to) for review.",
                              card: .mail([.init(subject: subject, sender: "To: \(to)", date: nil, snippet: body)]))
        }
        let result = try await rows("""
            set q to item 1 of argv
            set matchesList to {}
            tell application "Mail"
                if q is "" then
                    set n to count of messages of inbox
                    if n is 0 then return "[]"
                    if n > 10 then set n to 10
                    set foundMessages to messages 1 thru n of inbox
                else
                    set foundMessages to (every message of inbox whose sender contains q or subject contains q)
                end if
                repeat with m in foundMessages
                    set t to content of m as text
                    if length of t > 500 then set t to text 1 thru 500 of t
                    set dt to my isoDate(date received of m)
                    set end of matchesList to {subject of m, sender of m, dt as text, t}
                    if length of matchesList ≥ 10 then exit repeat
                end repeat
            end tell
            return my jsonRows(matchesList)
            """, [args["query"] ?? ""], fields: 4)
        let mail = result.map { ToolCard.Mail(subject: $0[0], sender: $0[1],
            date: parseTimestamp($0[2]), snippet: $0[3]) }
        return .rows(mail.map { "\($0.date?.ISO8601Format() ?? "") \($0.sender): \($0.subject)\n\($0.snippet)" }, .mail(mail))
    }

    private func music(_ action: String) async throws -> ToolOutput {
        let result = try await rows("""
            set operation to item 1 of argv
            tell application "Music"
                if operation is "" and (it is not running) then return "[]"
                if operation is "play" then play
                if operation is "pause" then pause
                if operation is "next" then next track
                if operation is "previous" then previous track
                if player state is stopped then return "[]"
                set song to current track
                set summaryRow to {name of song, artist of song, album of song, (player state is playing) as text}
            end tell
            return my jsonRows({summaryRow})
            """, [action], fields: 4)
        let r = result.first ?? ["Nothing playing", "", "", "false"]
        let track = ToolCard.NowPlaying(title: r[0], artist: r[1], album: r[2], playing: r[3] == "true")
        return ToolOutput(text: "\(track.playing ? "Playing" : "Idle"): \(r[0]) \(r[1]) \(r[2])", card: .music(track))
    }
}

/// "#RRGGBB" in sRGB, for calendar colors.
private func hexColor(_ color: CGColor?) -> String? {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let rgb = color?.converted(to: space, intent: .defaultIntent, options: nil)?.components, rgb.count >= 3 else { return nil }
    let byte = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
    return String(format: "#%02X%02X%02X", byte(rgb[0]), byte(rgb[1]), byte(rgb[2]))
}

private func facts(_ title: String, _ rows: [ToolCard.Pair]) -> ToolOutput {
    .rows(rows.map { "\($0.label): \($0.value)" }, .facts(title: title, rows: rows))
}

private func fileCard(_ url: URL) -> ToolCard.File {
    let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    return .init(name: url.lastPathComponent, path: url.path, kind: url.pathExtension, modified: modified)
}

private func readText(_ path: String, home: URL) async throws -> ToolOutput {
    let full = path.hasPrefix("~/") ? home.path + path.dropFirst() : path
    let invalid = AppleToolError("Choose a regular text file under your home directory without symbolic links.")
    let prefix = (home.path + "/").utf8
    guard full.utf8.starts(with: prefix) else { throw invalid }
    let suffix = full.utf8.dropFirst(prefix.count)
    guard !suffix.isEmpty, suffix.first != 47,
          !suffix.split(separator: 47).contains(where: { $0.elementsEqual("..".utf8) }) else { throw invalid }
    let relative = String(decoding: suffix, as: UTF8.self)
    // Check the open descriptor, with symlinks blocked throughout lookup, to avoid path-swap races.
    let root = open(home.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
    guard root >= 0 else { throw invalid }
    defer { close(root) }
    let fd = openat(root, relative, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw invalid }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var meta = stat()
    guard fstat(fd, &meta) == 0, meta.st_mode & S_IFMT == S_IFREG else { throw invalid }
    let tooLarge = AppleToolError("Choose a file no larger than 64 KiB.")
    guard meta.st_size <= 65_536 else { throw tooLarge }
    let data = try handle.read(upToCount: 65_537) ?? Data()
    guard data.count <= 65_536 else { throw tooLarge }
    guard !data.contains(where: { $0 < 32 && ![9, 10, 13].contains($0) }),
          let text = String(data: data, encoding: .utf8) else { throw AppleToolError("This isn’t UTF-8 text.") }
    return ToolOutput(text: text, card: .files([fileCard(URL(fileURLWithPath: full))]))
}

private func runCommand(_ path: String, _ args: [String], _ source: String?) async throws -> String {
    let process = Process(), output = Pipe(), input = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    process.standardInput = source == nil ? FileHandle.nullDevice : input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try Task.checkCancellation()
    _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try process.run()
    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
    defer { timeout.cancel() }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    if let source {
                        try input.fileHandleForWriting.write(contentsOf: Data(source.utf8))
                        try input.fileHandleForWriting.close()
                    }
                    let handle = output.fileHandleForReading
                    var data = Data()
                    while let chunk = try handle.read(upToCount: 32_768), !chunk.isEmpty {
                        data.append(chunk)
                        if data.count > 1_048_576 {
                            if path == "/usr/bin/mdfind" { try handle.close(); break }
                            throw AppleToolError("Too many results. Try a narrower search.")
                        }
                    }
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 || data.count > 1_048_576 else {
                        throw AppleToolError("Couldn’t run \(URL(fileURLWithPath: path).lastPathComponent). Check access in System Settings → Privacy & Security.")
                    }
                    continuation.resume(returning: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
                } catch {
                    if process.isRunning { process.terminate() }
                    continuation.resume(throwing: error)
                }
            }
        }
    } onCancel: { if process.isRunning { process.terminate() } }
}

@MainActor
private final class NativeServices {
    private let personal = PersonalStore()

    func perform(_ name: String, _ args: Args) async throws -> ToolOutput {
        switch name {
        case "calendar_events", "calendar_create_event": return try await personal.calendar(args)
        case "calendar_preview": return try await personal.preview(args)
        case "reminders_list", "reminders_create", "reminders_complete": return try await personal.reminders(args)
        case "contacts_search": return try await personal.contacts(args["query"]!)
        case "open_app": return try await openApp(args["name"]!)
        case "open_url":
            guard let url = URL(string: args["url"]!), NSWorkspace.shared.open(url) else {
                throw AppleToolError("Couldn’t open the URL.")
            }
            return .message("Opened \(url.absoluteString).")
        case "clipboard_read":
            guard let text = NSPasteboard.general.string(forType: .string) else { throw AppleToolError("No clipboard text.") }
            return facts("Clipboard", [.init(label: "Text", value: String(text.prefix(65_536)))])
        case "clipboard_write":
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(args["text"]!, forType: .string) else {
                throw AppleToolError("Couldn’t update the clipboard.")
            }
            return facts("Clipboard", [.init(label: "Copied", value: args["text"]!)])
        case "system_info":
            let dark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return facts("Your Mac", [
                .init(label: "Time", value: Date.now.formatted(date: .complete, time: .standard) + " " + TimeZone.current.identifier),
                .init(label: "Appearance", value: dark ? "Dark" : "Light"),
                .init(label: "Frontmost app", value: NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unknown")
            ])
        default: throw AppleToolError("Unsupported operation.")
        }
    }

    private func openApp(_ name: String) async throws -> ToolOutput {
        let workspace = NSWorkspace.shared
        let running = workspace.runningApplications.first { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                     "/System/Library/CoreServices", NSHomeDirectory() + "/Applications"]
        let fileName = name.lowercased().hasSuffix(".app") ? name : name + ".app"
        let installed = roots.map { URL(fileURLWithPath: $0).appendingPathComponent(fileName) }
        let byID = name.contains(".") ? workspace.urlForApplication(withBundleIdentifier: name) : nil
        guard let url = running?.bundleURL ?? byID ?? installed.first(where: { Bundle(url: $0)?.executableURL != nil }) else {
            throw AppleToolError("Couldn’t find \(name). Try its bundle identifier.")
        }
        _ = try await workspace.openApplication(at: url, configuration: .init())
        return .message("Opened \(name).")
    }
}

// EventKit and Contacts queries can block. Keep their objects isolated away from AppKit.
private actor PersonalStore {
    private lazy var events = EKEventStore()
    private lazy var people = CNContactStore()

    func calendar(_ args: Args) async throws -> ToolOutput {
        guard try await events.requestFullAccessToEvents() else {
            throw AppleToolError("Allow Calendar access in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        let items: [EKEvent]
        if let title = args["title"] {
            guard let calendar = events.defaultCalendarForNewEvents else { throw AppleToolError("No default calendar.") }
            let event = EKEvent(eventStore: events)
            event.calendar = calendar
            event.title = title
            event.startDate = parseTimestamp(args["start"]!)
            event.endDate = parseTimestamp(args["end"]!)
            event.location = args["location"]
            try events.save(event, span: .thisEvent)
            items = [event]
        } else {
            let predicate = events.predicateForEvents(withStart: parseTimestamp(args["from"]!)!,
                                                       end: parseTimestamp(args["to"]!)!, calendars: nil)
            items = events.events(matching: predicate).sorted { $0.startDate < $1.startDate }
        }
        let cards = items.prefix(100).map {
            ToolCard.Event(title: $0.title ?? "Untitled", start: $0.startDate, end: $0.endDate,
                           calendar: $0.calendar.title, location: $0.location, color: hexColor($0.calendar.cgColor))
        }
        return .rows(cards.map {
            "\($0.title) (\($0.calendar)) \($0.start.ISO8601Format()) – \($0.end.ISO8601Format()) \($0.location ?? "")"
        }, .events(cards))
    }

    /// Saved events on the proposed event's day, plus the proposed one in the default calendar.
    func preview(_ args: Args) async throws -> ToolOutput {
        guard try await events.requestFullAccessToEvents(), let start = parseTimestamp(args["start"]!),
              let end = parseTimestamp(args["end"]!) else { throw AppleToolError("No calendar preview.") }
        let day = Calendar.current.startOfDay(for: start)
        let predicate = events.predicateForEvents(withStart: day, end: day.addingTimeInterval(86_400), calendars: nil)
        let saved = events.events(matching: predicate).filter { !$0.isAllDay }.prefix(50).map {
            ToolCard.Event(title: $0.title ?? "Untitled", start: $0.startDate, end: $0.endDate,
                           calendar: $0.calendar.title, location: $0.location, color: hexColor($0.calendar.cgColor))
        }
        let calendar = events.defaultCalendarForNewEvents
        let proposed = ToolCard.Event(title: args["title"]!, start: start, end: end, calendar: calendar?.title ?? "",
                                      location: args["location"], color: hexColor(calendar?.cgColor), isProposed: true)
        return ToolOutput(text: "", card: .events(saved + [proposed]))
    }

    func reminders(_ args: Args) async throws -> ToolOutput {
        guard try await events.requestFullAccessToReminders() else {
            throw AppleToolError("Allow Reminders access in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        var lists: [EKCalendar]?
        if let list = args["list"] {
            lists = events.calendars(for: .reminder).filter { $0.title.caseInsensitiveCompare(list) == .orderedSame }
            guard lists?.count == 1 else { throw AppleToolError("Choose a unique reminders list.") }
        }
        let items: [EKReminder]
        if let title = args["title"] {
            guard let list = lists?.first ?? events.defaultCalendarForNewReminders() else {
                throw AppleToolError("No default reminders list.")
            }
            let item = EKReminder(eventStore: events)
            item.title = title
            item.calendar = list
            if let due = args["due"].flatMap(parseTimestamp) {
                item.dueDateComponents = Calendar.current.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute], from: due)
            }
            try events.save(item, commit: true)
            items = [item]
        } else if let id = args["id"] {
            guard let item = events.calendarItem(withIdentifier: id) as? EKReminder else {
                throw AppleToolError("Reminder not found. Refresh the reminders list.")
            }
            item.isCompleted = true
            try events.save(item, commit: true)
            items = [item]
        } else {
            let predicate = events.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists)
            items = try await withCheckedThrowingContinuation { continuation in
                events.fetchReminders(matching: predicate) { result in
                    if let result { continuation.resume(returning: result) }
                    else { continuation.resume(throwing: AppleToolError("Couldn’t fetch reminders.")) }
                }
            }
        }
        let cards = items.prefix(100).map {
            ToolCard.Reminder(title: $0.title ?? "Untitled", due: $0.dueDateComponents.flatMap(Calendar.current.date),
                              done: $0.isCompleted, list: $0.calendar.title)
        }
        return .rows(zip(items, cards).map { item, card in
            "\(card.done ? "Done" : "Open"): \(card.title) (\(card.list)) \(card.due?.ISO8601Format() ?? "") id: \(item.calendarItemIdentifier)"
        }, .reminders(cards))
    }

    func contacts(_ query: String) async throws -> ToolOutput {
        guard try await people.requestAccess(for: .contacts) else {
            throw AppleToolError("Allow Contacts access in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        let keys: [CNKeyDescriptor] = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                                       CNContactPhoneNumbersKey as NSString, CNContactEmailAddressesKey as NSString]
        let matches = try people.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: query), keysToFetch: keys)
        let cards = matches.prefix(20).map { contact in
            let phones = contact.phoneNumbers.map { $0.value.stringValue }
            let emails = contact.emailAddresses.map { String($0.value) }
            return ToolCard.Contact(name: CNContactFormatter.string(from: contact, style: .fullName) ?? "Unnamed",
                                    detail: (phones + emails).joined(separator: ", "))
        }
        return .rows(cards.map { "\($0.name): \($0.detail)" }, .contacts(cards))
    }
}
