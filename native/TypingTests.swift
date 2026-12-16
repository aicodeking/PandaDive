import AppKit

@MainActor private final class Fixture: TypingDriver {
    var queue = [@MainActor () -> Void]()
    var now = 0.0
    var log = [String]()
    var document = ""
    var failure = ""
    var hold = false
    var unfocused = false
    var pending = ""
    var results = [Bool]()
    lazy var run = TypingRun(makeDriver: { [unowned self] in self })

    func start(_ text: String = "Hello") {
        run.start(text, status: { _ in }, finish: { [unowned self] success, _ in results.append(success) })
    }
    func later(_ action: @escaping @MainActor () -> Void) { queue.append(action) }
    func tick() {
        precondition(!queue.isEmpty)
        now += 0.03
        queue.removeFirst()()
    }
    func drain() {
        while !queue.isEmpty {
            precondition(now < 200)
            tick()
        }
    }
    func attempt(_ action: String) -> Bool {
        log.append(action)
        return failure != action && !unfocused
    }
    func open(_ ready: @escaping @MainActor (Bool) -> Void) {
        let ok = attempt("open")
        if failure != "hang" { later { ready(ok) } }
    }
    func bind() -> Bool? {
        if failure == "waiting" { return nil }
        return attempt("bind") && document.isEmpty
    }
    func move() -> Bool { attempt("move") }
    func click() -> Bool {
        guard attempt("down") else { return false }
        return attempt("up")
    }
    func read() -> String? { attempt("read") ? document : nil }
    func type(_ chunk: String, after prefix: String) -> Bool {
        precondition(prefix.utf16.elementsEqual(document.utf16))
        precondition(chunk.utf16.count <= 16)
        guard attempt("keyDown") else { return false }
        pending = chunk
        if !hold { document += chunk }
        return attempt("keyUp")
    }
}

@main @MainActor private enum TypingTests {
    static func main() {
        var count = 0
        func check(_ name: String, _ body: (Fixture) -> Void) {
            let f = Fixture()
            body(f)
            count += 1
            print("PASS", name)
        }
        check("mouse then Unicode keys then readback") { f in
            let value = "123456789012345👩🏽‍💻e\u{301}京都\n"
            f.start(value)
            f.drain()
            precondition(f.results == [true] && f.document.utf16.elementsEqual(value.utf16))
            precondition(f.log == ["open","bind","move","down","up","read","keyDown","keyUp","read","keyDown","keyUp","read"])
        }
        for action in ["open","bind","move","down","up","read","keyDown","keyUp"] {
            check("failure at " + action) { f in
                f.failure = action
                f.start()
                f.drain()
                precondition(f.results == [false] && f.log.last == action)
            }
        }
        for failure in ["hang","waiting"] {
            check("timeout " + failure) { f in
                f.failure = failure
                f.start()
                f.drain()
                precondition(f.results == [false] && f.log == ["open"])
            }
        }
        check("refuse existing content") { f in
            f.document = "existing"
            f.start()
            f.drain()
            precondition(f.results == [false] && f.log == ["open","bind"])
        }
        check("cancel with delayed open and restart") { f in
            f.start("old")
            f.start("new")
            f.drain()
            precondition(f.results == [false,true] && f.document == "new")
        }
        for step in ["move","up","keyUp"] {
            check("cancel after " + step) { f in
                f.start(String(repeating: "x", count: 40))
                while f.log.last != step { f.tick() }
                let sent = f.log
                f.run.cancel()
                f.run.cancel()
                f.drain()
                precondition(f.results == [false] && sent == f.log)
            }
        }
        check("focus lost after mouse") { f in
            f.start()
            while f.log.last != "up" { f.tick() }
            f.unfocused = true
            f.drain()
            precondition(f.results == [false] && f.document.isEmpty)
        }
        check("changed content aborts next chunk") { f in
            f.start(String(repeating: "z", count: 32))
            while f.log.last != "keyUp" { f.tick() }
            f.document += "!"
            f.drain()
            precondition(f.results == [false] && f.document.count == 17)
        }
        check("verify exact UTF16") { f in
            f.start("e\u{301}")
            while f.log.last != "keyUp" { f.tick() }
            f.document = "é"
            f.drain()
            precondition(f.results == [false])
        }
        check("delayed readback without repeat") { f in
            f.hold = true
            f.start()
            while f.log.last != "keyUp" { f.tick() }
            for _ in 0..<8 { f.tick() }
            precondition(f.results.isEmpty)
            f.document = f.pending
            f.drain()
            precondition(f.results == [true] && f.log.filter { $0 == "keyDown" }.count == 1)
        }
        check("dropped key times out") { f in
            f.hold = true
            f.start()
            f.drain()
            precondition(f.results == [false] && f.log.filter { $0 == "keyDown" }.count == 1)
        }
        check("reject invalid input before opening") { f in
            for text in ["", "\u{1B}", "abc\u{7F}", String(repeating: "a", count: 4097)] { f.start(text) }
            precondition(f.results == Array(repeating: false, count: 4) && f.log.isEmpty)
        }
        check("unposted Unicode CGEvent pair") { _ in
            let chunk = "👩🏽‍💻e\u{301}京都\n"
            let events = TypingEvents.keys(chunk)!
            precondition(events.map(\.type) == [.keyDown, .keyUp])
            for event in events {
                var units = [UniChar](repeating: 0, count: 16)
                var length = 0
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                precondition(event.flags.isEmpty && units.prefix(length).elementsEqual(chunk.utf16))
            }
        }
        check("local key in unordered NSTextView") { _ in
            _ = NSApplication.shared
            let frame = NSRect(x: 0, y: 0, width: 300, height: 100)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            let view = NSTextView(frame: frame)
            window.contentView = view
            precondition(!window.isVisible && window.makeFirstResponder(view))
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                         characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
            view.keyDown(with: event)
            precondition(!window.isVisible && view.string == "a")
        }
        print("\(count) tests ran, \(count) passed, 0 failed, 0 skipped, 0 filtered")
    }
}
