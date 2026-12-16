import AppKit
import ApplicationServices

@MainActor protocol TypingDriver: AnyObject {
    var now: TimeInterval { get }
    func later(_ action: @escaping @MainActor () -> Void)
    func open(_ ready: @escaping @MainActor (Bool) -> Void)
    // nil means the document isn't frontmost yet. Never rebind after success.
    func bind() -> Bool?
    func move() -> Bool
    func click() -> Bool
    func read() -> String?
    func type(_ chunk: String, after prefix: String) -> Bool
}

@MainActor final class TypingRun {
    private let makeDriver: () -> TypingDriver
    private var current: TypingDriver?
    private var completion: (@MainActor (Bool, String) -> Void)?
    private var generation = UUID()
    private var deadline = 0.0
    private var chunks = [String]()
    private var expected = ""
    private var previous = ""
    private var index = 0
    private var opened = false

    convenience init() { self.init(makeDriver: { TextEditDriver() }) }
    init(makeDriver: @escaping () -> TypingDriver) { self.makeDriver = makeDriver }

    func start(_ text: String, status: @escaping @MainActor (String) -> Void,
               finish: @escaping @MainActor (Bool, String) -> Void) {
        cancel()
        guard completion == nil else { finish(false, "Another typing task started."); return }
        guard !text.isEmpty, text.utf16.count <= 4096,
              text.unicodeScalars.allSatisfy({ $0 == "\n" || ($0.value >= 32 && !(127...159).contains($0.value) && !(0xF700...0xF8FF).contains($0.value)) })
        else { finish(false, "Use 1–4096 units of plain text without control keys."); return }
        chunks = []
        var part = ""
        for character in text {
            let next = String(character)
            guard next.utf16.count <= 16 else { finish(false, "A character is too long to type safely."); return }
            if part.utf16.count + next.utf16.count > 16 { chunks.append(part); part = "" }
            part += next
        }
        if !part.isEmpty { chunks.append(part) }
        let driver = makeDriver()
        let id = UUID()
        generation = id
        completion = finish
        current = driver
        deadline = driver.now + 12
        expected = ""
        previous = ""
        index = 0
        opened = false
        status("Opening a new text file in Downloads/PandaDive…")
        guard generation == id else { return }
        driver.later { [weak self] in
            guard let self, self.generation == id else { return }
            self.watch(id)
        }
        driver.open { [weak self] ok in
            guard let self, self.generation == id, !self.opened else { return }
            self.opened = true
            guard ok else { self.stop(false, "Couldn’t open a new TextEdit file."); return }
            status("Checking the new TextEdit document…")
            self.advance(id, .bind)
        }
    }

    func cancel() { stop(false, "Typing cancelled.") }

    private func stop(_ ok: Bool, _ message: String) {
        guard let done = completion else { return }
        generation = UUID()
        completion = nil
        current = nil
        chunks.removeAll()
        previous = ""
        expected = ""
        done(ok, message + " No save was requested. TextEdit may autosave changes.")
    }

    private func watch(_ id: UUID) {
        guard generation == id, let driver = current else { return }
        guard driver.now < deadline else { stop(false, "TextEdit timed out."); return }
        driver.later { [weak self] in self?.watch(id) }
    }

    private enum Step { case bind, move, click, verify }

    private func advance(_ id: UUID, _ step: Step) {
        guard generation == id, let driver = current else { return }
        guard driver.now < deadline else { stop(false, "TextEdit timed out."); return }
        func schedule(_ next: Step) {
            driver.later { [weak self] in self?.advance(id, next) }
        }
        func failed() { stop(false, "Stopped because the TextEdit target or text couldn’t be verified.") }
        switch step {
        case .bind:
            guard let bound = driver.bind() else { schedule(.bind); return }
            guard bound else { failed(); return }
            deadline = driver.now + 45
            schedule(.move)
        case .move:
            guard driver.move() else { failed(); return }
            schedule(.click)
        case .click:
            guard driver.click() else { failed(); return }
            schedule(.verify)
        case .verify:
            guard let actual = driver.read(), driver.now < deadline else { failed(); return }
            if !actual.utf16.elementsEqual(expected.utf16) {
                // A posted key may still be queued. Never repeat it.
                guard index > 0, actual.utf16.elementsEqual(previous.utf16) else { failed(); return }
                schedule(.verify)
                return
            }
            guard index < chunks.count else {
                stop(true, "Typed and verified the new TextEdit document in Downloads/PandaDive.")
                return
            }
            let chunk = chunks[index]
            guard driver.type(chunk, after: expected) else { failed(); return }
            previous = expected
            expected += chunk
            index += 1
            schedule(.verify)
        }
    }
}

@MainActor private final class TextEditDriver: TypingDriver {
    private let application = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    private var file: URL?
    private var running: NSRunningApplication?
    private var root: AXUIElement?
    private var window: AXUIElement?
    private var editor: AXUIElement?
    private var point: CGPoint?
    private var limit = 0.0
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func later(_ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { action() }
    }

    private static func createFile() throws -> URL {
        let downloads = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false)
        let flags = O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC
        let base = Darwin.open(downloads.path, flags)
        guard base >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(base) }
        guard mkdirat(base, "PandaDive", 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        let parent = openat(base, "PandaDive", flags)
        guard parent >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw CocoaError(.fileWriteNoPermission) }
        let id = UUID().uuidString
        guard mkdirat(parent, id, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let directory = openat(parent, id, flags)
        guard directory >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(directory) }
        let name = "Draft-" + id + ".txt"
        let fd = openat(directory, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        close(fd)
        return downloads.appendingPathComponent("PandaDive").appendingPathComponent(id).appendingPathComponent(name)
    }

    func open(_ ready: @escaping @MainActor (Bool) -> Void) {
        guard AXIsProcessTrusted(), let url = try? Self.createFile() else { ready(false); return }
        file = url
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: config) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self, let app, error == nil, self.valid(app) else { ready(false); return }
                let ax = AXUIElementCreateApplication(app.processIdentifier)
                guard AXUIElementSetMessagingTimeout(ax, 0.12) == .success else { ready(false); return }
                self.running = app
                self.root = ax
                ready(true)
            }
        }
    }

    private func valid(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.processIdentifier > 0 && app.bundleIdentifier == "com.apple.TextEdit"
            && app.bundleURL?.path == application.path
    }

    private func front() -> Bool {
        guard AXIsProcessTrusted(), let running, valid(running), running.isActive,
              NSWorkspace.shared.frontmostApplication == running else { return false }
        return true
    }

    private func attr(_ node: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }

    private func element(_ node: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attr(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func extract<T>(_ node: AXUIElement, _ key: String, _ kind: AXValueType, _ result: inout T) -> Bool {
        guard let value = attr(node, key), CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        return withUnsafeMutablePointer(to: &result) { AXValueGetValue(value as! AXValue, kind, $0) }
    }

    private func matches(_ win: AXUIElement) -> Bool {
        guard let file, let document = attr(win, "AXDocument") as? String,
              document == file.path || URL(string: document)?.standardizedFileURL == file.standardizedFileURL,
              let title = attr(win, "AXTitle") as? String else { return false }
        return [file.lastPathComponent, file.deletingPathExtension().lastPathComponent].contains {
            title == $0 || title.hasPrefix($0 + " — ")
        }
    }

    func bind() -> Bool? {
        guard let root, front(), let win = element(root, "AXFocusedWindow"), matches(win) else { return nil }
        window = win
        editor = element(root, "AXFocusedUIElement")
        limit = now + 45
        return read() == ""
    }

    func read() -> String? {
        var writable = DarwinBoolean(false)
        var range = CFRange()
        var pid: pid_t = 0
        guard front(), let root, let window, let editor, now < limit,
              element(root, "AXFocusedWindow") == window, matches(window),
              attr(window, "AXSubrole") as? String == "AXStandardWindow",
              attr(window, "AXModal") as? Bool == false,
              let children = attr(window, "AXChildren") as? [AXUIElement],
              children.allSatisfy({ child in
                  guard let role = attr(child, "AXRole") as? String else { return false }
                  return role != "AXSheet" && role != "AXDialog"
              }),
              element(root, "AXFocusedUIElement") == editor,
              AXUIElementGetPid(editor, &pid) == .success, pid == running?.processIdentifier,
              element(editor, "AXWindow") == window,
              attr(editor, "AXRole") as? String == "AXTextArea",
              (attr(editor, "AXSubrole") as? String ?? "") != "AXSecureTextField",
              attr(editor, "AXEnabled") as? Bool == true,
              attr(editor, "AXFocused") as? Bool == true,
              AXUIElementIsAttributeSettable(editor, kAXValueAttribute as CFString, &writable) == .success,
              writable.boolValue, let content = attr(editor, "AXValue") as? String,
              extract(editor, "AXSelectedTextRange", .cfRange, &range),
              range.length == 0, range.location == content.utf16.count,
              element(root, "AXFocusedWindow") == window, element(root, "AXFocusedUIElement") == editor,
              front(), now < limit else { return nil }
        return content
    }

    private func frame(_ node: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, size = CGSize.zero
        guard extract(node, "AXPosition", .cgPoint, &origin), extract(node, "AXSize", .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func target() -> CGPoint? {
        guard let window, let editor, let outer = frame(window), let inner = frame(editor) else { return nil }
        let visible = outer.intersection(inner)
        guard visible.width >= 24, visible.height >= 20 else { return nil }
        let p = CGPoint(x: visible.midX.rounded(), y: visible.midY.rounded())
        var hit: AXUIElement?
        guard p.x.isFinite, p.y.isFinite,
              AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              hit == editor else { return nil }
        return p
    }

    private func post(_ events: [CGEvent], expected: String, at p: CGPoint? = nil) -> Bool {
        guard let running, let actual = read(), actual.utf16.elementsEqual(expected.utf16) else { return false }
        if let p {
            guard target() == p, CGEvent(source: nil)?.location == p else { return false }
        }
        guard NSEvent.pressedMouseButtons == 0,
              NSEvent.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty,
              front(), now < limit else { return false }
        for event in events {
            event.flags = []
            event.postToPid(running.processIdentifier)
        }
        return true
    }

    func move() -> Bool {
        guard read() == "", let p = target(),
              let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left),
              NSEvent.pressedMouseButtons == 0, front(), now < limit,
              CGWarpMouseCursorPosition(p) == .success, post([move], expected: "", at: p) else { return false }
        point = p
        return true
    }

    func click() -> Bool {
        guard let point,
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        else { return false }
        for event in [down, up] { event.setIntegerValueField(.mouseEventClickState, value: 1) }
        return post([down, up], expected: "", at: point)
    }

    func type(_ chunk: String, after prefix: String) -> Bool {
        guard let events = TypingEvents.keys(chunk) else { return false }
        return post(events, expected: prefix)
    }
}

enum TypingEvents {
    static func keys(_ chunk: String) -> [CGEvent]? {
        let units = Array(chunk.utf16)
        guard (1...16).contains(units.count),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return nil }
        for event in [down, up] {
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        return [down, up]
    }
}
