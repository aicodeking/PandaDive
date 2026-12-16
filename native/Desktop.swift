import AppKit
import ApplicationServices

enum DesktopApp: String, CaseIterable {
    case calculator = "Calculator", calendar = "Calendar", finder = "Finder", preview = "Preview"

    var url: URL {
        let directory = self == .finder ? "/System/Library/CoreServices/" : "/System/Applications/"
        return URL(fileURLWithPath: directory + rawValue + ".app")
    }

    var names: [String] {
        switch self {
        case .calculator: return (0...9).map(String.init) + ["+", "-", "×", "="]
        case .calendar: return ["Day", "Week", "Month", "Year", "Today"]
        case .finder: return ["Icons", "List", "Columns", "Gallery"]
        case .preview: return ["Next Page", "Previous Page", "Zoom In", "Zoom Out"]
        }
    }
}

struct DesktopControl: Equatable {
    let id: AnyHashable
    let role: String
    let label: String
    let enabled: Bool
    let selected: Bool
}

struct DesktopScene: Equatable {
    let app: DesktopApp
    let process: AnyHashable
    let window: AnyHashable
    let title: String
    let controls: [DesktopControl]
    var display: String? = nil
    var todaySelected: Bool? = nil
    var page: Int? = nil
    var zoom: Int? = nil
    var document: String? = nil

    func find(_ name: String) -> DesktopControl? {
        let matches = controls.filter { $0.label == name }
        guard matches.count == 1, let item = matches.first,
              ["AXButton", "AXRadioButton"].contains(item.role) else { return nil }
        return item
    }

    var view: String? {
        let selected = controls.filter { $0.selected && $0.label != "Today" }
        return selected.count == 1 ? selected[0].label : nil
    }
}

enum DesktopAim: Equatable {
    case accessibility, pointer(CGRect)

    static func checked(_ rect: CGRect, pidMatches: Bool, hitMatches: Bool) -> Self? {
        guard pidMatches, hitMatches, rect.width.isFinite, rect.height.isFinite,
              rect.size.width >= 2, rect.size.height >= 2,
              Float(rect.midX).isFinite, Float(rect.midY).isFinite else { return nil }
        return .pointer(rect)
    }
}

@MainActor protocol DesktopDriver {
    var reviewing: Bool { get }
    func resolve(_ app: DesktopApp, ready: @escaping @MainActor (AnyHashable?) -> Void)
    func activate(_ process: AnyHashable, app: DesktopApp) -> Bool
    func active(_ process: AnyHashable) -> Bool
    func read() -> DesktopScene?
    func aim(_ control: DesktopControl, in scene: DesktopScene) -> DesktopAim?
    func press(_ control: DesktopControl, in scene: DesktopScene, aim: DesktopAim) -> Bool
    func later(_ callback: @escaping @MainActor () -> Void)
    var now: TimeInterval { get }
}

@MainActor final class DesktopRun {
    private let driver: DesktopDriver
    private var generation = UUID()
    private var deadline = 0.0
    private var baseline: DesktopScene?
    private var plan = [String]()
    private var index = 0
    private var approved = false
    private var status: (@MainActor (String) -> Void)?
    private var finish: (@MainActor (Bool, String) -> Void)?

    convenience init() { self.init(driver: DesktopAX()) }
    init(driver: DesktopDriver) { self.driver = driver }

    func startTask(app: String?, labels: [String], status: @escaping @MainActor (String) -> Void,
                   finish: @escaping @MainActor (Bool, String) -> Void) {
        begin(labels, app: app, review: nil, status: status, finish: finish)
    }

    func prepare(_ labels: [String], review: @escaping @MainActor (String) -> Void,
                 status: @escaping @MainActor (String) -> Void,
                 finish: @escaping @MainActor (Bool, String) -> Void) {
        begin(labels, app: nil, review: review, status: status, finish: finish)
    }

    private func begin(_ labels: [String], app: String?, review: (@MainActor (String) -> Void)?,
                       status: @escaping @MainActor (String) -> Void,
                       finish: @escaping @MainActor (Bool, String) -> Void) {
        guard let (target, names) = Self.validated(app: app, labels: labels) else {
            finish(false, "Unsupported app or controls."); return
        }
        cancel()
        guard self.finish == nil else { finish(false, "Another task started."); return }
        self.finish = finish
        self.status = status
        approved = review == nil
        index = 0
        let token = generation
        deadline = driver.now + 2
        guard let app else {
            bind(token, names, expected: target, review: review)
            return
        }
        deadline = driver.now + 8
        status("Waiting for \(app)…")
        guard token == generation else { return }
        driver.later { [weak self] in self?.watchLaunch(token) }
        driver.resolve(target) { [weak self] process in
            guard let self, token == generation, baseline == nil else { return }
            guard driver.now < deadline, let process, driver.activate(process, app: target) else {
                end(false, target == .preview ? "Open a document in Preview first." : "Could not activate \(app).")
                return
            }
            bind(token, names, expected: target, process: process, review: nil)
        }
    }

    private func watchLaunch(_ token: UUID) {
        guard generation == token, baseline == nil else { return }
        guard driver.now < deadline else { end(false, "Timed out waiting for the app."); return }
        driver.later { [weak self] in self?.watchLaunch(token) }
    }

    static func accepts(app: String?, labels: [String]) -> Bool {
        validated(app: app, labels: labels) != nil
    }

    private static func validated(app: String?, labels: [String]) -> (DesktopApp, [String])? {
        guard (1...8).contains(labels.count), (app?.utf8.count ?? 0) <= 240 else { return nil }
        var remaining = 240
        for label in labels {
            guard !label.isEmpty, label.utf8.count <= remaining else { return nil }
            remaining -= label.utf8.count
        }
        let parts = labels.map { $0.lowercased() }
        // A current-window request must match a single app, without launching it.
        for candidate in DesktopApp.allCases where app == nil || app == candidate.rawValue {
            let allowed = candidate.names
            let names = parts.compactMap { part in allowed.first { $0.lowercased() == part } }
            if names.count == parts.count && validSequence(names, for: candidate) {
                return (candidate, names)
            }
        }
        return nil
    }

    private static func validSequence(_ names: [String], for app: DesktopApp) -> Bool {
        switch app {
        case .calculator:
            guard let first = Int(names[0]), first > 0,
                  names.count == 1 || (names.count == 4 && ["+", "-", "×"].contains(names[1])
                    && Int(names[2]) != nil && names[3] == "=") else { return false }
        case .calendar, .finder:
            guard !zip(names, names.dropFirst()).contains(where: ==) else { return false }
        case .preview: break
        }
        return true
    }

    private func bind(_ token: UUID, _ names: [String], expected: DesktopApp,
                      process: AnyHashable? = nil, review: (@MainActor (String) -> Void)?) {
        guard token == generation else { return }
        guard driver.now < deadline else { end(false, "Timed out waiting for focus."); return }
        let waiting = process.map { !driver.active($0) } ?? (review == nil && driver.reviewing)
        let scene = waiting ? nil : driver.read()
        if waiting || (process != nil && scene == nil) {
            driver.later { [weak self] in
                self?.bind(token, names, expected: expected, process: process, review: review)
            }
            return
        }
        guard let scene, driver.now < deadline, scene.app == expected,
              process == nil || scene.process == process,
              review != nil || scene.app != .preview || scene.document?.isEmpty == false,
              Set(names).allSatisfy({ scene.find($0) != nil }),
              Set(names.compactMap { scene.find($0)?.id }).count == Set(names).count,
              valid(scene) else {
            end(false, "Check the supported window, controls and initial state."); return
        }
        baseline = scene
        plan = names
        if let review {
            guard canStart(names[0], scene) else { end(false, "Unavailable or unchanged control."); return }
            deadline = driver.now + 60
            review("\(scene.app.rawValue) — \(scene.title)\n" + names.map { "Click " + $0 }.joined(separator: " → "))
        } else {
            deadline = driver.now + 2
            start(token)
        }
    }

    private func valid(_ scene: DesktopScene) -> Bool {
        switch scene.app {
        case .calculator:
            return scene.display == "0" && !scene.controls.contains(where: { $0.selected })
        case .calendar, .finder: return scene.view != nil
        case .preview: return true
        }
    }

    private func canStart(_ name: String, _ scene: DesktopScene) -> Bool {
        guard scene.find(name)?.enabled == true else { return false }
        switch scene.app {
        case .calculator: return scene.display != nil
        case .calendar, .finder:
            if name == "Today" { return scene.todaySelected == false && scene.view != nil }
            return scene.view != nil && scene.view != name
        case .preview: return name.hasSuffix("Page") ? scene.page != nil : scene.zoom != nil
        }
    }

    func approve() {
        guard finish != nil, !approved else { return }
        guard driver.now < deadline else { end(false, "Review expired."); return }
        approved = true
        deadline = driver.now + 2
        start(generation)
    }

    func cancel() { if finish != nil { end(false, "Stopped.") } }

    private func end(_ success: Bool, _ message: String) {
        let done = finish
        generation = UUID()
        finish = nil
        status = nil
        baseline = nil
        plan.removeAll()
        done?(success, message)
    }

    private func start(_ token: UUID) {
        guard token == generation, let before = baseline else { return }
        guard driver.now < deadline else { end(false, "Timed out waiting for focus."); return }
        if index == 0 && driver.reviewing {
            driver.later { [weak self] in self?.start(token) }
            return
        }
        let name = plan[index]
        guard driver.read() == before, let item = before.find(name), driver.now < deadline else {
            end(false, "Window or control changed."); return
        }
        if (before.app == .calendar || before.app == .finder) &&
            (name == "Today" ? before.todaySelected == true : before.view == name) {
            index += 1
            if index == plan.count {
                end(true, index == 1 ? "\(name) already selected." : "Verified all \(index) steps.")
            } else { start(token) }
            return
        }
        guard canStart(name, before), let aim = driver.aim(item, in: before) else {
            end(false, "Control unavailable or obscured."); return
        }
        if case .pointer = aim {
            driver.later { [weak self] in self?.commit(token, item, before, aim) }
        } else { commit(token, item, before, aim) }
    }

    private func commit(_ token: UUID, _ item: DesktopControl, _ before: DesktopScene, _ aim: DesktopAim) {
        guard generation == token else { return }
        guard driver.now < deadline, driver.read() == before, driver.now < deadline,
              driver.press(item, in: before, aim: aim) else {
            end(false, "Window or control changed, or press failed."); return
        }
        deadline = driver.now + 2
        status?("Checking \(plan[index]) (\(index + 1)/\(plan.count))")
        wait(token)
    }

    private func wait(_ token: UUID) {
        let step = index
        driver.later { [weak self] in
            guard let self, token == generation, step == index, let before = baseline else { return }
            guard driver.now < deadline, let after = driver.read(), driver.now < deadline,
                  before.app == after.app, before.process == after.process,
                  before.document == after.document, before.window == after.window, before.title == after.title,
                  before.controls.count == after.controls.count,
                  zip(before.controls, after.controls).allSatisfy({ a, b in
                      a.id == b.id && a.role == b.role && a.label == b.label
                  }) else { end(false, "Window changed or result timed out."); return }
            if before == after { wait(token); return }
            guard verified(before, after) else { end(false, "Unexpected result. Stopped."); return }
            index += 1
            if index == plan.count { end(true, "Verified all \(index) steps."); return }
            baseline = after
            deadline = driver.now + 2
            start(token)
        }
    }

    private func verified(_ before: DesktopScene, _ after: DesktopScene) -> Bool {
        let name = plan[index]
        switch before.app {
        case .calculator:
            guard let value = after.display else { return false }
            switch index {
            case 0: return value == name
            case 1: return value == plan[0] + name ||
                (value == plan[0] && before.find(name)?.selected == false && after.find(name)?.selected == true)
            case 2: return value != before.display && (value == name || value == plan.prefix(3).joined())
            default:
                guard let a = Int(plan[0]), let b = Int(plan[2]) else { return false }
                let result = plan[1] == "+" ? a+b : plan[1] == "-" ? a-b : a*b
                return value != before.display && value == String(result)
            }
        case .calendar, .finder:
            return name == "Today" ? after.todaySelected == true && after.view == before.view : after.view == name
        case .preview:
            if name.hasSuffix("Page"), let page = before.page {
                return before.zoom == after.zoom && after.page == page + (name == "Next Page" ? 1 : -1)
            }
            guard before.page == after.page, let old = before.zoom, let new = after.zoom else { return false }
            return name == "Zoom In" ? new > old : new < old
        }
    }
}

@MainActor private final class DesktopAX: DesktopDriver {
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var reviewing: Bool { NSWorkspace.shared.frontmostApplication == NSRunningApplication.current }

    func later(_ callback: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { callback() }
    }

    // Unsupported optional attributes are common. A messaging error, however,
    // could hide a duplicate control or a sheet and invalidates the whole scan.
    private var incomplete = false
    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
        case .success: return value
        case .attributeUnsupported, .noValue: return nil
        default: incomplete = true; return nil
        }
    }

    private func focused(_ app: AXUIElement) -> AXUIElement? {
        guard let window = attribute(app, "AXFocusedWindow"),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    private func identity(_ running: NSRunningApplication) -> DesktopApp? {
        let app: DesktopApp
        switch running.bundleIdentifier {
        case "com.apple.calculator": app = .calculator
        case "com.apple.iCal": app = .calendar
        case "com.apple.finder": app = .finder
        case "com.apple.Preview": app = .preview
        default: return nil
        }
        return running.bundleURL?.path == app.url.path ? app : nil
    }

    func resolve(_ app: DesktopApp, ready: @escaping @MainActor (AnyHashable?) -> Void) {
        guard AXIsProcessTrusted() else { ready(nil); return }
        if let running = NSWorkspace.shared.runningApplications.first(where: { identity($0) == app }) {
            ready(running)
            return
        }
        guard app != .preview else { ready(nil); return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: app.url, configuration: config) { running, _ in
            DispatchQueue.main.async { ready(running) }
        }
    }

    func active(_ process: AnyHashable) -> Bool {
        guard let running = process.base as? NSRunningApplication else { return false }
        return running.isActive && NSWorkspace.shared.frontmostApplication == running
    }

    func activate(_ process: AnyHashable, app: DesktopApp) -> Bool {
        guard let running = process.base as? NSRunningApplication, !running.isTerminated,
              identity(running) == app else { return false }
        if app == .preview {
            incomplete = false
            let root = AXUIElementCreateApplication(running.processIdentifier)
            guard AXUIElementSetMessagingTimeout(root, 0.12) == .success,
                  let windows = attribute(root, "AXWindows") as? [AXUIElement],
                  windows.contains(where: { (attribute($0, "AXDocument") as? String)?.isEmpty == false }),
                  !incomplete else { return false }
        }
        return active(process) || running.activate(options: [])
    }

    private func label(_ text: String, app: DesktopApp) -> String? {
        if app.names.contains(text) { return text }
        switch app {
        case .calculator:
            return ["Add":"+","Plus":"+","Subtract":"-","Minus":"-","−":"-",
                    "Multiply":"×","Equals":"=","Equal":"="][text]
        case .finder:
            return ["Icon View":"Icons","List View":"List","Column View":"Columns",
                    "Gallery View":"Gallery","as Icons":"Icons","as List":"List",
                    "as Columns":"Columns","as Gallery":"Gallery"][text]
        default: return nil
        }
    }

    func read() -> DesktopScene? {
        incomplete = false
        guard AXIsProcessTrusted(), let running = NSWorkspace.shared.frontmostApplication,
              let app = identity(running), running.isActive else { return nil }
        let root = AXUIElementCreateApplication(running.processIdentifier)
        guard AXUIElementSetMessagingTimeout(root, 0.12) == .success else { return nil }
        guard let window = focused(root),
              attribute(window, "AXSubrole") as? String == "AXStandardWindow",
              attribute(window, "AXModal") as? Bool == false,
              let title = attribute(window, "AXTitle") as? String, !title.isEmpty,
              let children = attribute(window, "AXChildren") as? [AXUIElement] else { return nil }
        var stack = children.map { ($0, false) }
        var controls = [DesktopControl]()
        var displays = [String](), dates = [Bool](), pages = [Int](), zooms = [Int]()
        let date = Date.now.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        let limit = now + 1
        var count = 0
        while let (node, parentToolbar) = stack.popLast() {
            count += 1
            guard !incomplete, count <= 600, now < limit, let role = attribute(node, "AXRole") as? String,
                  !["AXSheet","AXDialog","AXPopover","AXMenu","AXTextArea"].contains(role),
                  attribute(node, "AXSubrole") as? String != "AXSecureTextField" else { return nil }
            let toolbar = parentToolbar || role == "AXToolbar"
            if role == "AXTextField" && attribute(node, "AXFocused") as? Bool == true && app != .calculator {
                return nil
            }
            if role == "AXButton" || role == "AXRadioButton" || role == "AXCell" {
                let title = attribute(node, "AXTitle") as? String ?? ""
                let description = attribute(node, "AXDescription") as? String ?? ""
                let text = title.isEmpty ? description : title
                let selection = (attribute(node, "AXSelected") as? Bool) ?? (attribute(node, "AXValue") as? Bool)
                if app == .calendar && !toolbar && text == date, let selection { dates.append(selection) }
                if (toolbar || app == .calculator), let name = label(text, app: app) {
                    guard description.isEmpty || label(description, app: app) == name,
                          let enabled = attribute(node, "AXEnabled") as? Bool else { return nil }
                    controls.append(DesktopControl(id: node, role: role, label: name,
                                                   enabled: enabled, selected: selection == true))
                }
            }
            if ["AXStaticText","AXTextField"].contains(role), app == .calculator || (toolbar && app == .preview),
               let value = attribute(node, "AXValue") as? String {
                let description = attribute(node, "AXDescription") as? String ?? ""
                if app == .calculator && ["Display","Calculator Display","Result"].contains(description) {
                    displays.append(value.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "−", with: "-"))
                }
                if app == .preview {
                    if ["Page","Page Number"].contains(description), let page = Int(value), (1...1000000).contains(page) {
                        pages.append(page)
                    }
                    if ["Zoom","Scale"].contains(description), value.hasSuffix("%"),
                       let zoom = Int(value.dropLast()), (1...10000).contains(zoom) { zooms.append(zoom) }
                }
            }
            // Finder and Preview actions are restricted to the native window toolbar.
            if (app == .finder || app == .preview) && !toolbar { continue }
            if let nested = attribute(node, "AXChildren") as? [AXUIElement] {
                stack.append(contentsOf: nested.map { ($0, toolbar) })
            }
        }
        let document = app == .preview ? attribute(window, "AXDocument") as? String : nil
        guard running.isActive, NSWorkspace.shared.frontmostApplication == running,
              focused(root) == window, !incomplete, now < limit else { return nil }
        return DesktopScene(app: app, process: running, window: window, title: title, controls: controls,
                            display: displays.count == 1 ? displays.first : nil,
                            todaySelected: dates.count == 1 ? dates.first : nil,
                            page: pages.count == 1 ? pages.first : nil, zoom: zooms.count == 1 ? zooms.first : nil,
                            document: document)
    }

    private func target(_ control: DesktopControl, _ scene: DesktopScene) -> AXUIElement? {
        guard let running = scene.process.base as? NSRunningApplication, identity(running) == scene.app, running.isActive,
              NSWorkspace.shared.frontmostApplication == running,
              let window = focused(AXUIElementCreateApplication(running.processIdentifier)),
              AnyHashable(window) == scene.window,
              CFGetTypeID(control.id.base as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        let node = control.id.base as! AXUIElement
        let title = attribute(node, "AXTitle") as? String ?? ""
        let description = attribute(node, "AXDescription") as? String ?? ""
        guard label(title.isEmpty ? description : title, app: scene.app) == control.label,
              description.isEmpty || label(description, app: scene.app) == control.label,
              attribute(node, "AXEnabled") as? Bool == true,
              attribute(node, "AXRole") as? String == control.role,
              let owner = attribute(node, "AXWindow"), CFEqual(owner, window),
              attribute(window, "AXTitle") as? String == scene.title,
              focused(AXUIElementCreateApplication(running.processIdentifier)) == window,
              !incomplete, running.isActive, NSWorkspace.shared.frontmostApplication == running else { return nil }
        return node
    }

    private func geometry(_ node: AXUIElement, _ scene: DesktopScene) -> DesktopAim? {
        guard let running = scene.process.base as? NSRunningApplication else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(node, &pid) == .success, pid == running.processIdentifier else { return nil }
        let position = attribute(node, "AXPosition")
        let size = attribute(node, "AXSize")
        guard !incomplete else { return nil }
        guard let position, let size else { return .accessibility }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        let rect = CGRect(origin: origin, size: extent)
        guard Float(rect.midX).isFinite, Float(rect.midY).isFinite else { return nil }
        var hit: AXUIElement?
        let system = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(system, 0.12) == .success,
              AXUIElementCopyElementAtPosition(system, Float(rect.midX), Float(rect.midY), &hit) == .success,
              let hit, AXUIElementGetPid(hit, &pid) == .success else { return nil }
        return DesktopAim.checked(rect, pidMatches: pid == running.processIdentifier, hitMatches: hit == node)
    }

    private func idle() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        return flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty &&
            ![CGMouseButton.left, .right, .center].contains {
                CGEventSource.buttonState(.combinedSessionState, button: $0)
            }
    }

    func aim(_ control: DesktopControl, in scene: DesktopScene) -> DesktopAim? {
        guard let node = target(control, scene), let aim = geometry(node, scene) else { return nil }
        if case let .pointer(rect) = aim {
            let point = CGPoint(x: rect.midX, y: rect.midY)
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                     mouseCursorPosition: point, mouseButton: .left),
                  idle(), active(scene.process) else { return nil }
            move.flags = []
            move.post(tap: .cghidEventTap)
        }
        return aim
    }

    func press(_ control: DesktopControl, in scene: DesktopScene, aim: DesktopAim) -> Bool {
        guard let node = target(control, scene), geometry(node, scene) == aim,
              active(scene.process) else { return false }
        switch aim {
        case .accessibility:
            return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
        case .pointer(let rect):
            let point = CGPoint(x: rect.midX, y: rect.midY)
            guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                     mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                   mouseCursorPosition: point, mouseButton: .left),
                  let cursor = CGEvent(source: nil)?.location,
                  abs(cursor.x - point.x) < 1, abs(cursor.y - point.y) < 1,
                  idle(), active(scene.process) else { return false }
            for event in [down, up] {
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                event.post(tap: .cghidEventTap)
            }
            return true
        }
    }
}
