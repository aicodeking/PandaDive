import SwiftUI

private extension Binding where Value == Routine {
    func input(_ key: String) -> Binding<String> {
        Binding<String>(get: { wrappedValue.inputs[key] ?? "" }, set: { wrappedValue.inputs[key] = $0 })
    }
}

private extension RoutineSchedule {
    var label: String {
        switch frequency {
        case .manual: return "Manual"
        case .meeting: return "\(minutesBefore) min before meetings"
        default:
            let day = frequency == .weekly ? Calendar(identifier: .gregorian).weekdaySymbols[weekday - 1]
                : frequency.rawValue
            return "\(day) · \(time.formatted(date: .omitted, time: .shortened))"
        }
    }

    // Use a stable reference day for DatePicker so a DST gap today can't change a saved time.
    var time: Date {
        get {
            let base = Date(timeIntervalSinceReferenceDate: 0)
            return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: base) ?? base
        }
        set {
            hour = Calendar.current.component(.hour, from: newValue)
            minute = Calendar.current.component(.minute, from: newValue)
        }
    }
}

struct RoutinesView: View {
    @ObservedObject var scheduler: RoutineScheduler
    @State private var editing: Routine?
    @State private var filling: Routine?
    @State private var deleting: Routine?

    init(scheduler: RoutineScheduler, draft: Routine? = nil) {
        self.scheduler = scheduler
        _editing = State(initialValue: draft)
    }

    private var needsAccess: Bool {
        editing?.schedule.frequency == .meeting ||
            scheduler.routines.contains { $0.enabled && $0.schedule.frequency == .meeting }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let message = scheduler.errorMessage {
                    HStack(alignment: .top) {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if scheduler.needsReload {
                            Button("Reload") { scheduler.reload() }
                        } else {
                            Button("Dismiss") { scheduler.clearError() }
                        }
                    }
                }
                if !scheduler.needsReload {
                    if needsAccess { permissions }
                    if let draft = editing {
                        RoutineEditor(item: draft, cancel: { editing = nil }) { item in
                            if scheduler.save(item) { editing = nil }
                        }
                    } else if let item = filling {
                        RoutineInputs(item: item, cancel: { filling = nil }) { values in
                            scheduler.run(item.id, inputs: values)
                            filling = nil
                        }
                    } else {
                        list
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .font(.system(size: 13))
        .alert("Delete \(deleting?.name ?? "routine")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { item in
            Button("Delete", role: .destructive) { scheduler.delete(item.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This also deletes saved results for this routine.") }
    }

    @ViewBuilder private var permissions: some View {
        if !scheduler.calendarAllowed || !scheduler.notificationsAllowed {
            VStack(alignment: .leading, spacing: 8) {
                Label("Meeting access", systemImage: "calendar.badge.clock").fontWeight(.semibold)
                Text("Calendar finds meetings with other attendees. Notifications open the saved result.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if !scheduler.calendarAllowed {
                        Button("Allow Calendar") { Task { await scheduler.requestAccess(calendar: true) } }
                    }
                    if !scheduler.notificationsAllowed {
                        Button("Allow notifications") { Task { await scheduler.requestAccess(calendar: false) } }
                    }
                }.buttonStyle(.glass)
            }
        }
        if let message = scheduler.calendarError {
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var list: some View {
        HStack {
            Text("Routines").font(.title3.bold())
            Spacer()
            Button { editing = Routine(name: "", prompt: "", mode: .bambooed) } label: {
                Label("New routine", systemImage: "plus")
            }.buttonStyle(.glass)
        }
        if scheduler.routines.isEmpty {
            ContentUnavailableView("No routines", systemImage: "clock.arrow.circlepath",
                                   description: Text("Save a request to run it again or set a schedule."))
        }
        ForEach(scheduler.routines) { item in
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.name).font(.headline).lineLimit(2)
                        Text("\(item.schedule.label) · \(item.mode.title)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if item.schedule.frequency != .manual {
                        Toggle("Enabled", isOn: Binding(get: { item.enabled }, set: { value in
                            var copy = item
                            copy.enabled = value
                            scheduler.save(copy)
                        })).labelsHidden().toggleStyle(.switch)
                            .accessibilityLabel("Enable schedule for \(item.name)")
                    }
                }
                Text(verbatim: item.prompt).foregroundStyle(.secondary).lineLimit(2)
                if let result = item.lastResult {
                    DisclosureGroup {
                        Text(verbatim: result.text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                    } label: {
                        Label(result.failed ? "Last run failed" : "Last result",
                              systemImage: result.failed ? "exclamationmark.circle" : "checkmark.circle")
                        if let date = item.lastRun { Text(date, format: .dateTime.month().day().hour().minute()) }
                    }.font(.caption)
                }
                HStack {
                    let running = scheduler.running == item.id
                    let queued = scheduler.queued(item.id)
                    let title = running ? "Running" : (queued ? "Queued" : "Run")
                    Button {
                        if item.fields.isEmpty { scheduler.run(item.id) } else { filling = item }
                    } label: {
                        Label(title, systemImage: running || queued ? "clock" : "play.fill")
                    }.disabled(running || queued).accessibilityLabel("\(title) \(item.name)")
                    Button("Edit") { editing = item }.accessibilityLabel("Edit \(item.name)")
                    Spacer()
                    Button(role: .destructive) { deleting = item } label: {
                        Image(systemName: "trash")
                    }.accessibilityLabel("Delete \(item.name)").disabled(running)
                }.buttonStyle(.glass)
            }
            .padding(14).glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
        if !scheduler.routines.contains(where: { $0.id == Routine.meetingPrep.id }) {
            Button("Add meeting prep") { editing = scheduler.meetingPrep }.buttonStyle(.glass)
        }
    }
}

private struct RoutineInputs: View {
    @State var item: Routine
    let cancel: () -> Void
    let run: ([String: String]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run \(item.name)").font(.title3.bold())
            Text(verbatim: item.prompt).foregroundStyle(.secondary)
            ForEach(item.fields, id: \.self) { key in
                LabeledContent(key) {
                    TextField("Value", text: $item.input(key)).accessibilityLabel("Value for \(key)")
                }
            }
            HStack {
                Button("Cancel", action: cancel).buttonStyle(.glass)
                Spacer()
                Button("Run once") { run(item.inputs) }.buttonStyle(.glassProminent)
                    .disabled((try? item.render()) == nil)
            }
        }
    }
}

private struct RoutineEditor: View {
    @State var item: Routine
    let cancel: () -> Void
    let save: (Routine) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save routine").font(.title3.bold())
            TextField("Routine name", text: $item.name)
            Text("Request").fontWeight(.semibold)
            TextEditor(text: $item.prompt).scrollContentBackground(.hidden)
                .frame(minHeight: 90).padding(6)
                .background(.quaternary, in: .rect(cornerRadius: 10))
                .accessibilityLabel("Routine request")
            Text("Use {{input}} for editable values. PandaDive plans each run from your request.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(item.fields, id: \.self) { key in
                if key != "meeting" || item.schedule.frequency != .meeting {
                    LabeledContent(key) {
                        TextField("Default value", text: $item.input(key))
                            .accessibilityLabel("Default for \(key)")
                    }
                }
            }
            Picker("Provider", selection: $item.mode) {
                ForEach(VisionProviderMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Divider()
            schedule
            if item.schedule.frequency != .manual { approvals }
            if let reason = item.validationError {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel", action: cancel).buttonStyle(.glass)
                Spacer()
                Button("Save") { save(item) }.buttonStyle(.glassProminent)
                    .disabled(item.validationError != nil)
            }
        }.textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private var schedule: some View {
        Picker("Schedule", selection: $item.schedule.frequency) {
            ForEach(RoutineSchedule.Frequency.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if item.schedule.frequency == .meeting {
            Stepper("\(item.schedule.minutesBefore) minutes before", value: $item.schedule.minutesBefore, in: 1...1440)
            Text("Use {{meeting}} for the title, start time and attendees. All-day events and solo events are skipped. Choose Bambooed or CLI harness for Mail and Notes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if item.schedule.frequency != .manual {
            if item.schedule.frequency == .weekly {
                Picker("Day", selection: $item.schedule.weekday) {
                    ForEach(1...7, id: \.self) { Text(Calendar(identifier: .gregorian).weekdaySymbols[$0 - 1]).tag($0) }
                }
            }
            DatePicker("Local time", selection: $item.schedule.time, displayedComponents: .hourAndMinute)
        }
        if item.schedule.frequency != .manual {
            Toggle("Enable schedule", isOn: $item.enabled).toggleStyle(.switch)
        }
    }

    @ViewBuilder private var approvals: some View {
        Text("Scheduled runs cannot see or control your screen.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if item.mode == .local {
            Text("Run Local routines manually or choose another provider for scheduling.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else if item.mode == .bambooed {
            Text("Scheduled Bambooed runs have read-only access to tools like Mail and Notes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else { grants }
    }

    private var grants: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scheduled runs require Claude Code or Codex. Other harnesses can run manually.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Scheduled runs can read data. Grant only the tools you need. Normal approvals still apply. Shell and AppleScript are always blocked.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("Pre-approved tools (\(item.allowedTools.count))") {
                ForEach(RoutinePolicy.approvable.sorted(), id: \.self) { tool in
                    Toggle(isOn: Binding(get: { item.allowedTools.contains(tool) }, set: { on in
                        if on { item.allowedTools.insert(tool) } else { item.allowedTools.remove(tool) }
                    })) {
                        Text(verbatim: tool.replacingOccurrences(of: "_", with: " ").capitalized)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("Pre-approve \(tool) for this routine")
                }
            }
        }
    }
}
