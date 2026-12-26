import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ToolCallEvent {
    // Fallback when no app represents the tool (shell output, screen, computer use).
    fileprivate var symbol: String {
        switch tool.split(separator: "_").first {
        case "calendar": "calendar"
        case "propose": "checklist"
        case "reminders": "list.bullet.circle"
        case "notes": "note.text"
        case "file", "files": "folder"
        case "contacts": "person.crop.circle"
        case "mail": "envelope"
        case "music": "music.note"
        case "shortcuts": "square.stack.3d.up"
        case "clipboard": "doc.on.clipboard"
        case "screen": "viewfinder"
        case "computer": "cursorarrow.click"
        case "system": "desktopcomputer"
        case "open": tool == "open_url" ? "link" : "app"
        case "shell", "applescript": "terminal"
        case "read", "write", "edit": "doc.text"
        case "glob", "grep", "list": "magnifyingglass"
        case "web": "globe"
        default: "wrench.and.screwdriver"
        }
    }

    fileprivate var finished: Bool { status == .succeeded || status == .failed || status == .cancelled }
}

/// Real app icons by bundle id, looked up once.
@MainActor
private enum AppIcon {
    private static var cache = [String: NSImage?]()

    static func image(_ bundleID: String) -> NSImage? {
        if let hit = cache[bundleID] { return hit }
        let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[bundleID] = image
        return image
    }
}

private struct ToolIcon: View {
    let event: ToolCallEvent
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let id = event.appBundleID, let image = AppIcon.image(id) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 14, height: 14)
        } else {
            let palette = AnswerPalette(scheme: scheme)
            Image(systemName: event.symbol).font(.system(size: 8, weight: .semibold)).foregroundStyle(palette.raised)
                .frame(width: 14, height: 14)
                .background(palette.secondary, in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
        }
    }
}

/// ✓ when done, red ✕ on failure, gray ✕ when cancelled; nothing while running (no spinner).
private struct StatusMark: View {
    let events: [ToolCallEvent]
    let palette: AnswerPalette

    var body: some View {
        Group {
            if events.contains(where: { $0.status == .failed }) {
                Image(systemName: "xmark").foregroundStyle(palette.danger).accessibilityLabel("Failed")
            } else if events.contains(where: { $0.status == .cancelled }) {
                Image(systemName: "xmark").foregroundStyle(palette.secondary).accessibilityLabel("Cancelled")
            } else if events.allSatisfy({ $0.status == .succeeded }) {
                Image(systemName: "checkmark").accessibilityLabel("Done")
            }
        }
        .font(.system(size: 10, weight: .bold))
        .transition(.scale(scale: 0.5).combined(with: .opacity))
    }
}

/// Icons of a merged chip: the first in front, each next one peeking out 5 pt to the right.
private struct StackedIcons: View {
    let events: [ToolCallEvent]

    var body: some View {
        var seen = Set<String>()
        let unique = events.filter { seen.insert($0.appBundleID ?? $0.symbol).inserted }.prefix(3)
        ZStack(alignment: .leading) {
            ForEach(Array(unique.enumerated()).reversed(), id: \.offset) { index, event in
                ToolIcon(event: event).offset(x: CGFloat(index) * 5)
            }
        }
        .frame(width: 14 + CGFloat(max(unique.count - 1, 0)) * 5, height: 14, alignment: .leading)
        .accessibilityHidden(true)
    }
}

private extension AnswerPalette {
    var chip: Color { ink.opacity(scheme == .dark ? 0.12 : 0.07) }
    var inset: Color { ink.opacity(scheme == .dark ? 0.10 : 0.055) }
    var danger: Color { color(0xD70015, 0xFF6961) }
    var action: Color { color(0x0A64FF, 0x2F7BFF) }
}

/// Compact Sky-style chip for one or more finished or running calls.
struct ToolChip: View {
    let events: [ToolCallEvent]
    var expanded = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        var seen = Set<String>()
        let label = events.map(\.chipLabel).filter { seen.insert($0).inserted }.joined(separator: ", ")
        HStack(spacing: 5) {
            StackedIcons(events: events)
            Text(verbatim: label).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
            StatusMark(events: events, palette: palette)
            if expanded {
                Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold)).foregroundStyle(palette.secondary)
            }
        }
        .foregroundStyle(palette.ink.opacity(0.82))
        .padding(.leading, 7).padding(.trailing, 9).frame(height: 23)
        .background(palette.chip, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help(events.compactMap(\.argumentSummary).joined(separator: "\n"))
    }
}

/// The detail card behind a chip: header plus the tool's result card, low padding.
struct ToolCallView: View {
    let event: ToolCallEvent
    var onConfirm: (Bool) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if event.status == .needsConfirmation {
            ApprovalCard(events: [event]) { _, allow in onConfirm(allow) }
        } else {
            let palette = AnswerPalette(scheme: scheme)
            let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    ToolIcon(event: event).accessibilityHidden(true)
                    Text(verbatim: event.chipLabel).font(.system(size: 12, weight: .semibold))
                    if let summary = event.argumentSummary {
                        Text(verbatim: summary).font(.system(size: 12)).foregroundStyle(palette.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    StatusMark(events: [event], palette: palette)
                }
                if let card = event.card, card != event.error.map(ToolCard.text) {
                    CardContents(card: card, palette: palette).textSelection(.enabled)
                }
                if let error = event.error, !error.isEmpty {
                    Text(verbatim: error).font(.system(size: 11))
                        .foregroundStyle(event.status == .cancelled ? palette.secondary : palette.danger)
                        .textSelection(.enabled)
                }
            }
            .font(.system(size: 12)).foregroundStyle(palette.ink)
            .padding(8)
            .background(palette.inset, in: shape)
            .overlay { if contrast == .increased { shape.strokeBorder(palette.secondary) } }
        }
    }
}

private struct CardContents: View {
    let card: ToolCard
    let palette: AnswerPalette

    private func detail(_ text: String) -> some View {
        Text(verbatim: text).font(.system(size: 12)).foregroundStyle(palette.secondary)
    }

    private func rows<T, Row: View>(_ values: [T], @ViewBuilder row: @escaping (T) -> Row) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if values.isEmpty { detail("No matches") }
            ForEach(Array(values.enumerated()), id: \.offset) { index, item in
                if index > 0 { Divider() }
                row(item)
            }
        }
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    @ViewBuilder var body: some View {
        switch card {
        case .events(let events): agenda(events.sorted { $0.start < $1.start })
        case .reminders(let reminders):
            rows(reminders) { reminder in
                HStack(spacing: 8) {
                    Image(systemName: reminder.done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17)).foregroundStyle(palette.accent)
                        .accessibilityLabel(reminder.done ? "Complete" : "Incomplete")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: reminder.title).strikethrough(reminder.done)
                        detail([reminder.list, reminder.due.map(dateLabel)].compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }
        case .notes(let notes):
            if notes.isEmpty { detail("No matches") }
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: note.title).fontWeight(.medium)
                        Spacer()
                        detail(note.folder)
                    }
                    detail(note.snippet).lineLimit(4).help(note.snippet)
                }
                .padding(8).background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .leading) { Capsule().fill(.orange).frame(width: 3).padding(.vertical, 7) }
            }
        case .files(let files):
            rows(files) { file in
                HStack(spacing: 8) {
                    Image(nsImage: fileIcon(file))
                        .resizable().scaledToFit().frame(width: 24, height: 24).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: file.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        detail(file.path).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if let modified = file.modified { detail(modified.formatted(date: .abbreviated, time: .omitted)).fixedSize() }
                }.help(file.path)
            }
        case .contacts(let contacts):
            rows(contacts) { person in
                HStack(spacing: 8) {
                    let initials = person.name.split(whereSeparator: \.isWhitespace).prefix(2).compactMap(\.first)
                    Text(verbatim: String(initials).uppercased()).font(.system(size: 12, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.6).foregroundStyle(palette.ink)
                        .frame(width: 24, height: 24)
                        .glassEffect(.regular.tint(palette.glassTint), in: .circle)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: person.name).fontWeight(.medium)
                        detail(person.detail)
                    }
                }
            }
        case .mail(let mail):
            rows(mail) { message in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(verbatim: message.sender).fontWeight(.semibold).lineLimit(1)
                        Spacer()
                        if let date = message.date { detail(dateLabel(date)).fixedSize() }
                    }
                    Text(verbatim: message.subject).lineLimit(2)
                    detail(message.snippet).lineLimit(2)
                }
            }
        case .music(let track):
            HStack(spacing: 8) {
                Image(systemName: "music.note").font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white).frame(width: 32, height: 32)
                    .background(Color.pink.gradient, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: track.title).fontWeight(.semibold)
                    detail([track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                Spacer()
                if track.playing { Equalizer().accessibilityLabel("Playing") }
                else { Image(systemName: "pause.fill").accessibilityLabel("Paused") }
            }
        case .shortcuts(let names):
            if names.isEmpty { detail("No matches") }
            AnswerScroll(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "square.stack.3d.up.fill").foregroundStyle(palette.accent)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                    }
                }
            }
        case .facts(let title, let values):
            if !title.isEmpty { Text(verbatim: title).fontWeight(.semibold) }
            Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, pair in
                    GridRow {
                        Text(verbatim: pair.label).foregroundStyle(palette.secondary).fontWeight(.medium)
                        Text(verbatim: pair.value).monospacedDigit()
                    }
                }
            }
        case .screen(let summary):
            Text(verbatim: summary).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
                .padding(8).background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
        case .computerUse(let steps, let result):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: 8) {
                        Text(verbatim: "\(index + 1)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .foregroundStyle(palette.accent).frame(minWidth: 20, minHeight: 20)
                            .background(palette.surface, in: Capsule())
                        Text(verbatim: step).padding(.top, 2)
                    }
                    .padding(.bottom, 8)
                    .background(alignment: .leading) {
                        if index + 1 < steps.count {
                            Rectangle().fill(palette.line).frame(width: 1).padding(.leading, 10)
                        }
                    }
                }
                if !result.isEmpty { Text(verbatim: result).fontWeight(.medium) }
            }
        case .text(let text): Text(verbatim: text).lineSpacing(3)
        case .command(_, let input, let output, let ok): CommandCard(input: input, output: output, ok: ok, palette: palette)
        }
    }

    private func fileIcon(_ file: ToolCard.File) -> NSImage {
        if let type = UTType(filenameExtension: file.kind) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(forFile: file.path)
    }

    private func agenda(_ events: [ToolCard.Event]) -> some View {
        let calendar = Calendar.current
        let colors: [Color] = [palette.accent, palette.secondary, palette.highlight]
        let calendars = Set(events.map(\.calendar)).sorted()
        return VStack(alignment: .leading, spacing: 6) {
            if events.isEmpty { detail("No events") }
            ForEach(Array(events.enumerated()), id: \.offset) { index, item in
                if index == 0 || !calendar.isDate(events[index - 1].start, inSameDayAs: item.start) {
                    Text(item.start, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(palette.secondary)
                }
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(item.start, style: .time).fontWeight(.medium)
                        detail(item.end.formatted(date: calendar.isDate(item.start, inSameDayAs: item.end)
                                                 ? .omitted : .abbreviated, time: .shortened))
                    }.monospacedDigit().frame(minWidth: 62, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.title).fontWeight(.medium)
                        detail([item.calendar, item.location].compactMap { $0 }.joined(separator: " · "))
                    }.padding(.leading, 8).overlay(alignment: .leading) {
                        Capsule().fill(calendarColor(item.color,
                                                     colors[(calendars.firstIndex(of: item.calendar) ?? 0) % colors.count]))
                            .frame(width: 2)
                    }
                }
            }
        }
    }
}

private struct CommandCard: View {
    let input: String
    let output: String
    let ok: Bool
    let palette: AnswerPalette
    @State private var expanded = false
    private static let foldLines = 12

    var body: some View {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let folded = lines.count > Self.foldLines && !expanded
        VStack(alignment: .leading, spacing: 6) {
            if !input.isEmpty {
                Text(verbatim: input).fontWeight(.semibold).lineLimit(6).help(input)
            }
            if !output.isEmpty {
                Text(verbatim: folded ? lines.prefix(Self.foldLines).joined(separator: "\n") : output)
                    .foregroundStyle(ok ? palette.secondary : palette.issue)
            }
            if lines.count > Self.foldLines {
                Button(expanded ? "Show less" : "Show all \(lines.count) lines") { expanded.toggle() }
                    .buttonStyle(.plain).foregroundStyle(palette.accent)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(ok ? palette.surface : palette.issue.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct Equalizer: View {
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var playing = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5) { index in
                Capsule().fill(.pink).frame(width: 3, height: 20)
                    .scaleEffect(y: playing && !still ? [0.67, 1, 0.54, 0.9, 0.4][index] : [0.3, 0.5, 0.9, 0.4, 0.72][index])
                    .animation(still ? nil : .easeInOut(duration: 0.24 + Double(index) * 0.05)
                        .repeatForever(autoreverses: true), value: playing)
            }
        }.accessibilityElement().onAppear { playing = true }
    }
}

/// One run of consecutive tool calls: approval tabs while any call waits for a decision,
/// otherwise a single merged chip that expands to the result cards.
struct ToolCallStack: View {
    let events: [ToolCallEvent]
    var onConfirm: (String, Bool) -> Void = { _, _ in }
    @Environment(\.accessibilityReduceMotion) private var still
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        let failure = events.first { $0.status == .failed }?.error
        VStack(alignment: .leading, spacing: 4) {
            if events.contains(where: { $0.status == .needsConfirmation }) {
                ApprovalCard(events: events, onConfirm: onConfirm)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topLeading)))
            } else {
                Button { expanded.toggle() } label: { ToolChip(events: events, expanded: expanded) }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .transition(.opacity)
                if let failure, !failure.isEmpty, !expanded {
                    Text(verbatim: failure).font(.system(size: 11)).foregroundStyle(palette.secondary)
                        .lineLimit(1).padding(.leading, 2)
                }
                if expanded {
                    ForEach(events) { event in ToolCallView(event: event) }
                }
            }
        }
        .animation(still ? nil : .spring(response: 0.3, dampingFraction: 0.92), value: events.map(\.status))
        .animation(still ? nil : .spring(response: 0.3, dampingFraction: 0.92), value: expanded)
    }
}

/// Approval for side-effecting calls: tabs on top, gray body, Cancel plus a blue primary button.
struct ApprovalCard: View {
    let events: [ToolCallEvent]
    var onConfirm: (String, Bool) -> Void = { _, _ in }
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        let active = events.first { $0.status == .needsConfirmation } ?? events[0]
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                ForEach(events) { event in
                    let current = event.id == active.id
                    HStack(spacing: 5) {
                        ToolIcon(event: event)
                        Text(verbatim: event.chipLabel).font(.system(size: 12, weight: .semibold))
                        if event.finished { StatusMark(events: [event], palette: palette) }
                    }
                    .foregroundStyle(palette.ink.opacity(0.82))
                    .opacity(current ? 1 : 0.5)
                    .padding(.horizontal, 8).frame(height: 25)
                    .background(current ? palette.inset : .clear,
                                in: UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8, style: .continuous))
                    .accessibilityAddTraits(current ? .isSelected : [])
                }
            }
            .padding(.leading, 2)
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let plan = active.plan { PlanApproval(plan: plan, palette: palette) }
                    else if ["calendar_update", "calendar_delete"].contains(active.tool), let card = active.card {
                        CardContents(card: card, palette: palette).font(.system(size: 13)).padding(12)
                    }
                    else if active.tool == "calendar_create_event" { CalendarApproval(event: active, palette: palette) }
                    else { FieldsApproval(event: active, palette: palette) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Rectangle().fill(palette.line.opacity(0.7)).frame(height: 0.5)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button { onConfirm(active.id, false) } label: {
                        Text("Cancel").frame(minWidth: 88).frame(height: 22)
                            .background(palette.raised.opacity(0.8), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .keyboardShortcut(.cancelAction)
                    Button { onConfirm(active.id, true) } label: {
                        Text(verbatim: active.chipLabel).fontWeight(.medium).foregroundStyle(.white)
                            .frame(minWidth: 88).padding(.horizontal, 8).frame(height: 22)
                            .background(palette.action, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .keyboardShortcut(active.plan == nil ? .defaultAction : nil)
                    .disabled(active.plan.map { plan in
                        let selected = plan.items.filter(\.selected)
                        return selected.isEmpty || selected.contains { $0.validationIssue != nil }
                    } ?? false)
                }
                .buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(palette.ink)
                .padding(.horizontal, 8).padding(.vertical, 8)
            }
            .background(palette.inset, in: UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10,
                                                                   topTrailingRadius: 10, style: .continuous))
        }
        .id(active.id)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Approve \(active.chipLabel)")
    }
}

private struct PlanApproval: View {
    @Bindable var plan: PlanReview
    let palette: AnswerPalette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Review the plan").font(.headline)
            Text("Only checked items will be created. Mail opens a draft for you to send.")
                .foregroundStyle(palette.secondary)
            ForEach($plan.items) { $item in
                Divider()
                PlanItemEditor(item: $item, palette: palette)
            }
        }
        .font(.system(size: 12)).foregroundStyle(palette.ink).padding(12)
    }
}

private struct PlanItemEditor: View {
    @Binding var item: PlanReview.Item
    let palette: AnswerPalette

    private var kind: String {
        switch item.tool {
        case "mail_compose_draft": "Reply draft"
        case "calendar_create_event": "Calendar event"
        default: "Reminder"
        }
    }

    private var keys: [String] {
        switch item.tool {
        case "mail_compose_draft": ["to", "subject", "body"]
        case "calendar_create_event": ["title", "start", "end", "location"]
        default: ["title", "due", "list"]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(kind, isOn: $item.selected).toggleStyle(.checkbox).fontWeight(.semibold)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                ForEach(keys, id: \.self) { key in
                    GridRow(alignment: .firstTextBaseline) {
                        Text(verbatim: key.capitalized).foregroundStyle(palette.secondary)
                        field(key)
                    }
                }
            }
            .padding(.leading, 20).disabled(!item.selected).opacity(item.selected ? 1 : 0.55)
            if item.selected, let issue = item.validationIssue {
                Text(verbatim: issue).foregroundStyle(palette.danger).padding(.leading, 20)
            }
        }
    }

    @ViewBuilder private func field(_ key: String) -> some View {
        let value = Binding<String>(get: { item.fields[key] ?? "" }, set: {
            item.fields[key] = $0.isEmpty ? nil : $0
        })
        if ["start", "end", "due"].contains(key) {
            HStack {
                if let initial = parseDate(value.wrappedValue) {
                    DatePicker(key.capitalized, selection: Binding(get: { parseDate(value.wrappedValue) ?? initial },
                        set: { value.wrappedValue = $0.ISO8601Format() }), displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden().datePickerStyle(.field)
                    if key == "due" { Button("Remove") { value.wrappedValue = "" } }
                } else {
                    Button("Add due date") { value.wrappedValue = Date.now.ISO8601Format() }
                }
            }.controlSize(.small)
        } else {
            TextField(key.capitalized, text: value, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...(key == "body" ? 10 : 3))
        }
    }
}

struct ReceiptCard: View {
    let receipt: RunReceipt
    let onUndo: (RunReceipt.Change) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AnswerPalette(scheme: scheme)
        VStack(alignment: .leading, spacing: 8) {
            Label("Changes", systemImage: "checklist").fontWeight(.semibold)
            ForEach(receipt.changes) { change in
                Divider()
                HStack(spacing: 6) {
                    if let image = AppIcon.image(change.bundleID) {
                        Image(nsImage: image).resizable().frame(width: 15, height: 15).accessibilityHidden(true)
                    }
                    Text(verbatim: change.summary).lineLimit(2).help(change.summary)
                    Spacer(minLength: 4)
                    if change.undo?.done == true {
                        Label("Undone", systemImage: "checkmark").foregroundStyle(palette.secondary)
                    } else {
                        Button("Open") { open(change) }
                        if let undo = change.undo {
                            Button(undo.busy ? "Checking…" : "Undo") { onUndo(change) }
                                .disabled(undo.busy)
                        }
                    }
                }
                if let error = change.undo?.error {
                    Text(verbatim: error).foregroundStyle(palette.danger).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
        .font(.system(size: 12)).foregroundStyle(palette.ink)
        .padding(10).background(palette.inset, in: RoundedRectangle(cornerRadius: 10))
    }

    private func open(_ change: RunReceipt.Change) {
        let workspace = NSWorkspace.shared
        if let link = change.link, workspace.open(link) { return }
        if let app = workspace.urlForApplication(withBundleIdentifier: change.bundleID) {
            workspace.openApplication(at: app, configuration: .init(), completionHandler: nil)
        }
    }
}

private func toolArguments(_ event: ToolCallEvent) -> [String: String] {
    (try? JSONSerialization.jsonObject(with: Data(event.arguments.utf8)) as? [String: Any])?
        .compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue } ?? [:]
}

private func parseDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let formatter = ISO8601DateFormatter()
    if value.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
    return formatter.date(from: value)
}

private struct ApprovalValue: View {
    let value: String
    let monospaced: Bool
    @State private var expanded = false

    var body: some View {
        let lines = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let hidden = max(0, lines.count - 12)
        let preview = hidden > 0 && !expanded ? String(value[..<lines[11].endIndex]) : value
        Text(verbatim: preview)
            .font(.system(size: 13, design: monospaced ? .monospaced : .default))
            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        if hidden > 0 {
            Button(expanded ? "Show less" : "Show \(hidden) hidden \(hidden == 1 ? "line" : "lines")") {
                expanded.toggle()
            }
            .buttonStyle(.link)
        }
    }
}

/// Generic approval form. Every submitted line is available before approval.
private struct FieldsApproval: View {
    let event: ToolCallEvent
    let palette: AnswerPalette

    var body: some View {
        let fields = toolArguments(event)
        let priority = ["to", "subject", "title", "name", "start", "end", "due", "location", "command", "path", "goal"]
        let keys = priority.filter { fields[$0] != nil } + fields.keys.filter { !priority.contains($0) }.sorted()
        VStack(alignment: .leading, spacing: 6) {
            if fields.isEmpty, !event.arguments.isEmpty, event.arguments != "{}" {
                Text(verbatim: event.arguments).font(.system(size: 12, design: .monospaced))
            }
            ForEach(keys, id: \.self) { key in
                let long = ["body", "text", "command", "script", "content", "goal", "old", "new"].contains(key)
                if long {
                    if key == "old" || key == "new" { Text(verbatim: key.capitalized).font(.caption.bold()) }
                    ApprovalValue(value: fields[key] ?? "", monospaced: ["command", "script", "content", "old", "new"].contains(key))
                } else {
                    Text("\(Text(verbatim: key.capitalized + ":").foregroundStyle(palette.ink.opacity(0.7))) \(fields[key] ?? "")")
                        .font(.system(size: 13))
                }
            }
        }
        .foregroundStyle(palette.ink).textSelection(.enabled)
        .padding(.horizontal, 12).padding(.vertical, 10)
    }
}

/// Sky-style event form plus a day timeline.
private struct CalendarApproval: View {
    let event: ToolCallEvent
    let palette: AnswerPalette

    var body: some View {
        let fields = toolArguments(event)
        let start = parseDate(fields["start"]), end = parseDate(fields["end"])
        var existing = [ToolCard.Event](), proposed: ToolCard.Event?
        if case .events(let list)? = event.card {
            existing = list.filter { !$0.isProposed }
            proposed = list.first(where: \.isProposed)
        }
        if proposed == nil, let start {
            proposed = .init(title: fields["title"] ?? "", start: start, end: end ?? start + 3600, calendar: "",
                             location: fields["location"], isProposed: true)
        }
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text(verbatim: fields["title"] ?? "").font(.system(size: 16, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let location = fields["location"] { row("Location:", location) }
                row("Starts:", start.map(format) ?? "")
                row("Ends:", end.map(format) ?? "")
                if let proposed, !proposed.calendar.isEmpty {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(calendarColor(proposed.color, palette.action))
                            .frame(width: 9, height: 9)
                        Text(verbatim: proposed.calendar)
                    }
                }
            }
            .font(.system(size: 13)).foregroundStyle(palette.ink)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            DayTimeline(events: existing + (proposed.map { [$0] } ?? []), palette: palette)
                .frame(width: 190)
                .background(palette.ink.opacity(scheme == .dark ? 0.06 : 0.035))
        }
        .textSelection(.enabled)
    }

    private var scheme: ColorScheme { palette.scheme }

    private func format(_ date: Date) -> String {
        date.formatted(date: .numeric, time: .omitted) + "   " + date.formatted(date: .omitted, time: .shortened)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(verbatim: label).foregroundStyle(palette.ink.opacity(0.7))
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private func calendarColor(_ hex: String?, _ fallback: Color) -> Color {
    guard let hex, hex.count == 7, hex.hasPrefix("#"), let rgb = Int(hex.dropFirst(), radix: 16) else { return fallback }
    return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
}

/// Five hours around the proposed event, 33 pt per hour. Proposed events are hatched, saved ones solid.
struct DayTimeline: View {
    let events: [ToolCard.Event]
    let palette: AnswerPalette
    private static let pitch: CGFloat = 33
    private static let top: CGFloat = 12
    private static let gutter: CGFloat = 36

    var body: some View {
        let calendar = Calendar.current
        let anchor = events.first(where: \.isProposed)?.start ?? events.map(\.start).min() ?? Date()
        let firstHour = min(max(calendar.component(.hour, from: anchor) - 1, 0), 19)
        let origin = calendar.date(bySettingHour: firstHour, minute: 0, second: 0, of: anchor) ?? anchor
        let window = origin...origin.addingTimeInterval(4 * 3600)
        ZStack(alignment: .topLeading) {
            ForEach(0..<5, id: \.self) { index in
                let hour = calendar.date(byAdding: .hour, value: index, to: origin) ?? origin
                HStack(spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text(hour, format: .dateTime.hour(.defaultDigits(amPM: .omitted))).font(.system(size: 12))
                        let parts = hour.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated))).split(whereSeparator: \.isWhitespace)
                        if parts.count > 1 { Text(verbatim: String(parts[parts.count - 1])).font(.system(size: 8)) }
                    }
                    .foregroundStyle(palette.secondary).frame(width: Self.gutter - 4, alignment: .trailing)
                    Rectangle().fill(palette.line).frame(height: 0.5)
                }
                .frame(height: 14).offset(y: Self.top + CGFloat(index) * Self.pitch - 7)
            }
            GeometryReader { proxy in
                ForEach(Array(events.enumerated()), id: \.offset) { _, item in
                    if item.end > window.lowerBound, item.start < window.upperBound {
                        let begin = max(item.start, window.lowerBound), finish = min(item.end, window.upperBound)
                        let y = Self.top + CGFloat(begin.timeIntervalSince(origin) / 3600) * Self.pitch
                        let height = max(16, CGFloat(finish.timeIntervalSince(begin) / 3600) * Self.pitch - 1)
                        block(item).frame(width: proxy.size.width - Self.gutter - 2, height: height)
                            .offset(x: Self.gutter, y: y)
                    }
                }
            }
        }
        .frame(height: Self.top * 2 + 4 * Self.pitch, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private func block(_ item: ToolCard.Event) -> some View {
        let tint = calendarColor(item.color, item.isProposed ? palette.action : palette.secondary)
        let span = item.start.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)))
            + "–" + item.end.formatted(.dateTime.hour(.defaultDigits(amPM: .abbreviated)))
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 3) {
                if item.isProposed { Circle().fill(tint).frame(width: 7, height: 7) }
                Text(verbatim: item.title).font(.system(size: 11, weight: item.isProposed ? .medium : .semibold))
                    .foregroundStyle(palette.ink).lineLimit(1)
            }
            if item.end.timeIntervalSince(item.start) >= 2700 {
                if let location = item.location, !item.isProposed {
                    Label(location, systemImage: "mappin.circle").lineLimit(1)
                }
                Label(span, systemImage: "clock")
            }
        }
        .font(.system(size: 10)).labelStyle(TightLabel()).foregroundStyle(item.isProposed ? palette.secondary : tint)
        .padding(.leading, 5).padding(.top, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if item.isProposed {
                Hatch().stroke(tint.opacity(0.28), lineWidth: 1).background(tint.opacity(0.06))
            } else {
                tint.opacity(0.24)
            }
        }
        .overlay(alignment: .leading) { Rectangle().fill(tint).frame(width: 2) }
        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
        .accessibilityLabel(item.isProposed ? "New: \(item.title), \(span)" : "\(item.title), \(span)")
    }
}

private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 2) { configuration.icon.font(.system(size: 8)); configuration.title }
    }
}

/// Diagonal stripes: a tentative, unsaved event.
private struct Hatch: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += 6
        }
        return path
    }
}

/// An ordered answer: text and tool groups in stream order.
struct AnswerTimeline: View {
    let segments: [AnswerSegment]
    let events: [ToolCallEvent]
    var onConfirm: (String, Bool) -> Void = { _, _ in }

    var showReceipt = true
    var onUndo: (RunReceipt.Change) -> Void = { _ in }

    var body: some View {
        let byID = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let receipt = RunReceipt(changes: events.flatMap { $0.receipt.changes })
        let entities = events.filter { $0.status == .succeeded }.flatMap { $0.card?.entityNames ?? [] }
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .text(let text):
                    if !text.isEmpty { MarkdownView(markdown: text, entities: entities) }
                case .tools(let ids):
                    let group = ids.compactMap { byID[$0] }
                    if !group.isEmpty { ToolCallStack(events: group, onConfirm: onConfirm) }
                }
            }
            if showReceipt && !receipt.changes.isEmpty { ReceiptCard(receipt: receipt, onUndo: onUndo) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ToolCard {
    /// Names a result card shows, for underlining in the answer.
    var entityNames: [String] {
        switch self {
        case .events(let items): items.map(\.title)
        case .reminders(let items): items.map(\.title)
        case .notes(let items): items.map(\.title)
        case .files(let items): items.map(\.name)
        case .contacts(let items): items.map(\.name)
        case .mail(let items): items.map(\.subject)
        case .music(let track): [track.title]
        default: []
        }
    }
}
