import AppKit

@MainActor
private final class FakeKeys: DictationHotKeys {
    var pair: [LaunchShortcut] = []
    var receive: (@MainActor (DictationAction, Bool) -> Void)?
    var escape: DictationCancel?
    var fail = false

    func bind(_ dictate: LaunchShortcut, _ rewrite: LaunchShortcut,
              handle: @escaping @MainActor (DictationAction, Bool) -> Void) throws {
        if fail { throw HotKeyRegistrar.RegistrationFailed(shortcut: dictate) }
        pair = [dictate, rewrite]
        receive = handle
    }

    func watchEscape(_ cancel: DictationCancel?) { escape = cancel }
    func unbind() { pair = []; receive = nil; escape = nil }
    func press(_ action: DictationAction = .dictate) { receive?(action, true) }
    func release(_ action: DictationAction = .dictate) { receive?(action, false) }
}

@MainActor
private final class ManualClock: DictationClock {
    var now: TimeInterval = 0
    private var timers: [UUID: (TimeInterval, DictationCancel)] = [:]
    func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> DictationCancel {
        let id = UUID()
        timers[id] = (now + seconds, action)
        return { [weak self] in self?.timers[id] = nil }
    }
    func advance(_ seconds: TimeInterval) {
        now += seconds
        for (id, timer) in timers where timer.0 <= now {
            timers.removeValue(forKey: id)?.1()
        }
    }
}

@MainActor
private final class FakeRecorder: DictationRecorder {
    var events: [String] = []
    var text: (@MainActor (String) -> Void)?
    var end: (@MainActor (String?) -> Void)?
    var status: (@MainActor (String) -> Void)?
    var synchronous = false

    func start(onText: @escaping @MainActor (String) -> Void,
               onEnd: @escaping @MainActor (String?) -> Void,
               onStatus: @escaping @MainActor (String) -> Void) {
        events.append("start")
        text = onText
        end = onEnd
        status = onStatus
    }
    func stop() { events.append("stop"); if synchronous { end?(nil) } }
    func cancel() { events.append("cancel") }
    func finish(_ value: String) { text?(value); end?(nil) }
}

@MainActor
private final class FakeRewriter: DictationRewriter {
    var available = true
    var calls: [[String]] = []
    var result = "Revised"
    var fail = false

    func rewrite(_ selection: String, instruction: String) async throws -> String {
        calls.append([selection, instruction])
        if fail { throw TranscriberError("failure") }
        return result
    }
}

@MainActor
private final class FakeFocus: DictationFocus {
    var pid: pid_t = 10
    var field = "first"
    var secure = false
    var selection: String? = ""
    var range = NSRange(location: 0, length: 0)
    var unavailable = false
    var writable = true
    var timedOut = false
    var pasted = true
    var reads = 0
    var writes: [String] = []
    var pasteCount = 0
    var onRead: (() -> Void)?
    var onWrite: (() -> Void)?

    func current() throws -> DictationTarget {
        reads += 1
        onRead?()
        if unavailable { throw TranscriberError("Focus unavailable") }
        return DictationTarget(pid: pid, element: field as NSString, secure: secure, selection: selection, range: range)
    }
    func replace(_ text: String, in target: DictationTarget) throws -> Bool {
        writes.append(text)
        if timedOut { throw TranscriberError("Timed out") }
        onWrite?()
        return writable
    }
    func paste(in target: DictationTarget) -> Bool {
        pasteCount += 1
        return pasted
    }
}

@MainActor
private final class FakeBoard: DictationBoard {
    var contents: [NSPasteboardItem]? = []
    var onCount: (() -> Void)?
    private var count = 0
    var changeCount: Int {
        get { onCount?(); return count }
        set { count = newValue }
    }
    var writes = 0
    var failNextWrite = false
    var onRead: (() -> Void)?
    var onWrite: (() -> Void)?
    var items: [NSPasteboardItem]? {
        let result = contents
        onRead?()
        return result
    }
    var string: String? { contents?.first?.string(forType: .string) }
    func prepareLocal() -> Int { contents = []; changeCount += 1; return changeCount }
    func write(_ items: [NSPasteboardItem]) -> Bool {
        writes += 1
        if failNextWrite { failNextWrite = false; return false }
        contents = items
        changeCount += 1
        onWrite?()
        return true
    }
    func external(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        contents = [item]
        changeCount += 1
    }
}

@MainActor
private final class FakePill: DictationPill {
    var display: DictationDisplay?
    var choose: (@MainActor (DictationChoice) -> Void)?
    var error: String? { if case .error(let message) = display { return message }; return nil }
    func show(_ display: DictationDisplay, choose: @escaping @MainActor (DictationChoice) -> Void) {
        self.display = display
        self.choose = choose
    }
    func hide() { display = nil; choose = nil }
}

@MainActor
private final class Fixture {
    let keys = FakeKeys()
    let clock = ManualClock()
    let recorder = FakeRecorder()
    let focus = FakeFocus()
    let rewriter = FakeRewriter()
    let board = FakeBoard()
    let pill = FakePill()
    let suite = "DictateAnywhereTests-\(UUID())"
    let defaults: UserDefaults
    let controller: DictateAnywhere

    init(enabled: Bool = true) {
        defaults = UserDefaults(suiteName: suite)!
        controller = DictateAnywhere(defaults: defaults, keys: keys, recorder: recorder, rewriter: rewriter,
                                     focus: focus, clock: clock, board: board, pill: pill)
        controller.start(launchShortcut: { .default })
        if enabled { controller.setEnabled(true) }
    }

    isolated deinit { defaults.removePersistentDomain(forName: suite) }

    func release(_ action: DictationAction = .dictate) {
        clock.advance(1)
        keys.release(action)
    }

    func dictate() {
        keys.press()
        release()
        recorder.finish("Hello")
    }

    func rewrite() async {
        focus.selection = "Original"
        keys.press(.rewrite)
        release(.rewrite)
        recorder.finish("Shorten it")
        await controller.rewriteTask?.value
    }
}

@main
@MainActor
struct DictateAnywhereTests {
    private static var checks = 0
    private static func check(_ ok: Bool, _ message: String, line: Int = #line) {
        checks += 1
        if !ok { print("FAIL line \(line): \(message)"); exit(1) }
    }

    static func main() async {
        settings()
        ordering()
        cancellation()
        focusSafety()
        clipboard()
        activity()
        delayedPasteAndRestore()
        await rewriting()
        print("PASS DictateAnywhereTests (\(checks) checks)")
    }

    private static func settings() {
        let f = Fixture(enabled: false)
        let c = f.controller
        check(!c.enabled && f.keys.pair.isEmpty, "off by default")
        f.keys.press()
        check(f.recorder.events.isEmpty, "no hotkeys")
        check(c.dictateShortcut == .dictate && c.rewriteShortcut == .rewrite, "defaults")
        check(c.change(.dictate, to: .default) != nil, "reject launch")
        check(c.change(.rewrite, to: .dictate) != nil, "reject duplicate")
        check(c.change(.dictate, to: .init(keyCode: 0, carbonModifiers: 0)) != nil, "reject bare letter")
        f.keys.fail = true
        c.setEnabled(true)
        check(!c.enabled && c.shortcutError != nil, "registration failure")
        f.keys.fail = false
        c.setEnabled(true)
        check(c.enabled && f.keys.pair == [.dictate, .rewrite] && c.shortcutError == nil, "register")
        check(c.launchConflict(.rewrite) != nil && c.launchConflict(.default) == nil, "reverse conflict")
        f.keys.fail = true
        check(c.change(.rewrite, to: .fallback) != nil && c.rewriteShortcut == .rewrite, "failed rebind")
        f.keys.fail = false
        check(c.change(.rewrite, to: .fallback) == nil && f.keys.pair == [.dictate, .fallback], "rebind")
        check(c.change(.dictate, to: .rewrite) == nil && LaunchShortcut.load(f.defaults) == .default, "independent keys")
        f.keys.press()
        c.shutdown()
        check(f.keys.pair.isEmpty && f.recorder.events == ["start", "cancel"], "shutdown")
        let next = DictateAnywhere(defaults: f.defaults, keys: f.keys, recorder: f.recorder, rewriter: f.rewriter,
                                   focus: f.focus, clock: f.clock, board: f.board, pill: f.pill)
        next.start(launchShortcut: { .fallback })
        check(!next.enabled && next.shortcutError != nil && f.keys.pair.isEmpty, "runtime launch fallback conflict")
        next.start(launchShortcut: { .default })
        check(next.enabled && f.keys.pair == [.rewrite, .fallback], "restored enabled pair")
        next.setEnabled(false)
        check(next.launchConflict(.rewrite) == nil && f.keys.pair.isEmpty, "disable releases keys")
    }

    private static func ordering() {
        let f = Fixture()
        f.keys.release()
        f.keys.press()
        f.keys.press()
        f.keys.press(.rewrite)
        f.keys.release(.rewrite)
        check(f.recorder.events == ["start"] && f.pill.display == .status("Listening…"), "only first press starts")
        f.recorder.status?("Downloading…")
        check(f.pill.display == .status("Downloading…"), "progress")
        f.recorder.text?("partial")
        check(f.focus.writes.isEmpty, "never insert partial")
        f.release()
        f.keys.release()
        check(f.recorder.events == ["start", "stop"] && f.pill.display == .status("Transcribing…"), "release once")
        f.recorder.finish("  Final text\n")
        f.recorder.finish("stale")
        check(f.focus.writes == ["Final text"] && f.board.writes == 0, "AX first, final only")
        check(f.pill.display == nil && f.keys.escape == nil, "hide on completion")
        f.keys.press()
        f.recorder.finish("Early")
        check(f.focus.writes.count == 1, "early final waits")
        f.release()
        check(f.focus.writes.last == "Early" && f.recorder.events.last == "start", "consume early final exactly once")
        f.recorder.synchronous = true
        f.keys.press()
        f.recorder.text?("Apple")
        f.release()
        check(f.focus.writes.last == "Apple", "synchronous stop commits latest partial")
        f.keys.press()
        f.clock.advance(59.9)
        check(f.recorder.events.last == "start", "limit not early")
        f.recorder.text?("Limit")
        f.clock.advance(0.1)
        f.keys.release()
        check(f.focus.writes == ["Final text", "Early", "Apple", "Limit"], "60 second cap")
        f.keys.press()
        f.release()
        check(f.pill.error == "No speech detected.", "empty speech")
        f.clock.advance(6)
        check(f.pill.display == nil, "error expires")
        f.keys.press()
        f.recorder.end?("Microphone unavailable")
        check(f.pill.error == "Microphone unavailable", "recorder error")
    }

    private static func cancellation() {
        let f = Fixture()
        f.keys.press()
        f.clock.advance(0.05)
        f.keys.release()
        check(f.recorder.events == ["start", "cancel"] && f.pill.display == nil, "tap is discarded")
        f.keys.press()
        f.keys.escape?()
        f.release()
        check(f.recorder.events.last == "cancel" && f.focus.writes.isEmpty, "escape while held")
        f.keys.press()
        f.release()
        let lateText = f.recorder.text, lateEnd = f.recorder.end
        f.keys.escape?()
        check(f.pill.display == nil && f.recorder.events.last == "cancel", "escape during transcription")
        f.keys.press()
        lateText?("late")
        lateEnd?(nil)
        check(f.pill.display == .status("Listening…") && f.focus.writes.isEmpty, "late callbacks ignored")
        f.controller.setEnabled(false)
        f.clock.advance(61)
        f.recorder.finish("late")
        check(f.focus.writes.isEmpty && f.keys.escape == nil && f.pill.display == nil, "disable cancels")
    }

    private static func focusSafety() {
        let f = Fixture()
        f.focus.secure = true
        f.keys.press()
        check(f.pill.error?.contains("secure") == true && f.recorder.events.isEmpty, "secure at press")
        f.focus.secure = false
        f.focus.unavailable = true
        f.keys.press()
        check(f.pill.error != nil && f.recorder.events.isEmpty, "unreadable focus")
        f.focus.unavailable = false
        for change in 0...5 {
            f.keys.press()
            f.release()
            switch change {
            case 0: f.focus.pid += 1
            case 1: f.focus.field = "second"
            case 2: f.focus.selection = "new"
            case 3: f.focus.range.location += 1
            case 4: f.focus.unavailable = true
            default: f.focus.secure = true
            }
            f.recorder.finish("Private")
            check(f.focus.writes.isEmpty && f.focus.pasteCount == 0, "no insert after change \(change)")
            check(f.pill.display == .result("Private", canReplace: false), "copy offered \(change)")
            f.pill.choose?(.replace)
            check(f.focus.writes.isEmpty && f.board.string == nil, "no implicit copy or retry \(change)")
            if change == 5 { f.pill.choose?(.copy) } else { f.pill.choose?(.cancel) }
            f.focus.unavailable = false
        }
        check(f.board.string == "Private" && f.pill.display == nil, "explicit copy")
    }

    private static func clipboard() {
        let f = Fixture()
        f.focus.writable = false
        let item = NSPasteboardItem(), second = NSPasteboardItem()
        let custom = NSPasteboard.PasteboardType("test.custom")
        let bytes = Data([0, 255, 8, 3])
        item.setData(bytes, forType: custom)
        item.setString("old", forType: .string)
        second.setData(Data([12]), forType: .rtf)
        f.board.contents = [item, second]
        f.dictate()
        check(f.focus.writes == ["Hello"] && f.focus.pasteCount == 1, "AX failure falls back to paste")
        check(f.board.string == "Hello", "pasteboard held until paste")
        f.clock.advance(0.4)
        check(f.board.contents?.count == 2 && f.board.string == "old", "all items restored")
        check(f.board.contents?.first !== item && f.board.contents?.first?.data(forType: custom) == bytes, "independent custom type copy")
        check(f.board.contents?.last?.data(forType: .rtf) == Data([12]), "second item restored")
        f.dictate()
        f.board.external("someone else")
        f.clock.advance(1)
        check(f.board.string == "someone else", "later owner wins")
        f.board.contents = []
        f.dictate()
        f.clock.advance(1)
        check(f.board.contents?.isEmpty == true, "empty restored")
        f.board.contents = nil
        let count = f.board.changeCount
        f.dictate()
        check(f.board.changeCount == count && f.pill.display == .result("Hello", canReplace: false), "unreadable clipboard left alone")
        f.pill.choose?(.cancel)
        f.board.external("prior")
        f.board.failNextWrite = true
        f.dictate()
        check(f.board.string == "prior" && f.focus.pasteCount == 3, "failed write rolls back")
        f.pill.choose?(.cancel)
        f.board.onRead = { [board = f.board] in board.external("during read"); board.onRead = nil }
        f.dictate()
        check(f.board.string == "during read" && f.focus.pasteCount == 3, "race while saving")
        f.pill.choose?(.cancel)
        f.board.onWrite = { [board = f.board] in board.external("during write"); board.onWrite = nil }
        f.dictate()
        f.clock.advance(1)
        check(f.board.string == "during write" && f.focus.pasteCount == 3, "race while writing")
        f.pill.choose?(.cancel)
        f.board.onWrite = { [focus = f.focus] in focus.secure = true }
        f.dictate()
        check(f.focus.pasteCount == 3 && f.board.string == "during write", "recheck secure immediately before paste")
        f.pill.choose?(.cancel)
        f.focus.secure = false
        f.board.onWrite = nil
        f.focus.onWrite = { [focus = f.focus] in focus.pid += 1; focus.onWrite = nil }
        f.dictate()
        check(f.focus.pasteCount == 3 && f.board.string == "during write", "focus changed during AX failure")
        f.pill.choose?(.cancel)
        f.focus.pasted = false
        f.dictate()
        check(f.board.string == "during write" && f.pill.display == .result("Hello", canReplace: false), "failed paste restores immediately")
        f.pill.choose?(.cancel)
        f.focus.pasted = true
        f.focus.timedOut = true
        f.dictate()
        check(f.focus.pasteCount == 4 && f.board.string == "during write", "do not retry an ambiguous AX write")
        f.pill.choose?(.cancel)
        f.focus.timedOut = false
        f.focus.onRead = { [board = f.board] in
            if board.string == "Hello" { board.external("last moment") }
        }
        f.dictate()
        check(f.focus.pasteCount == 4 && f.board.string == "last moment", "race during final focus check")
        f.pill.choose?(.cancel)
        f.focus.onRead = nil
        f.dictate()
        f.controller.shutdown()
        check(f.board.string == "last moment", "shutdown restores pending paste")
    }

    private static func activity() {
        let f = Fixture()
        var changes = [Bool]()
        f.controller.activityChanged = { changes.append($0) }
        f.keys.press()
        f.release()
        check(changes == [true], "busy through hold and transcription")
        f.recorder.finish("Hello")
        check(changes == [true, false], "idle after insertion")
        f.focus.writable = false
        f.dictate()
        check(changes == [true, false, true], "pending paste holds off install")
        f.clock.advance(1)
        check(changes == [true, false, true, false], "idle after restore")
        f.keys.press()
        f.keys.escape?()
        check(changes.suffix(2) == [true, false], "Escape releases busy state")
    }

    private static func delayedPasteAndRestore() {
        let f = Fixture()
        f.focus.writable = false
        f.board.external("prior")
        // Switch fields on the ownership check after the last AX read.
        f.focus.onRead = { [board = f.board, focus = f.focus] in
            guard board.string == "Hello" else { return }
            board.onCount = { [weak board] in
                board?.onCount = nil
                focus.field = "another field"
            }
            focus.onRead = nil
        }
        f.dictate()
        check(f.focus.pasteCount == 0 && f.pill.display == .result("Hello", canReplace: false)
              && f.board.string == "prior", "same-process field change at delivery offers Copy")
        f.pill.choose?(.cancel)
        f.dictate()
        f.board.failNextWrite = true
        f.clock.advance(1)
        f.clock.advance(1)
        check(f.board.string == "prior", "failed restore retains all items and retries")
        f.dictate()
        f.board.failNextWrite = true
        f.clock.advance(1)
        f.board.external("newer")
        f.clock.advance(1)
        check(f.board.string == "newer", "retry leaves newer clipboard owner alone")

        var reads = 0
        f.focus.onRead = { [board = f.board] in
            if board.string == "Hello" {
                reads += 1
                if reads == 2 { board.external("during delivery") }
            }
        }
        let pastes = f.focus.pasteCount
        f.dictate()
        check(f.focus.pasteCount == pastes && f.board.string == "during delivery",
              "new owner during final field check prevents paste")
        f.board.failNextWrite = true
        f.pill.choose?(.copy)
        check(f.board.string == "during delivery" && f.pill.display == .result("Hello", canReplace: false),
              "failed explicit copy keeps both the clipboard and result")
        f.pill.choose?(.copy)
        check(f.board.string == "Hello" && f.pill.display == nil, "explicit copy retry succeeds")
    }

    private static func rewriting() async {
        let f = Fixture()
        f.rewriter.available = false
        f.keys.press(.rewrite)
        check(f.pill.error?.contains("unavailable") == true && f.focus.reads == 0, "missing model reported before accessing selection")
        check(f.recorder.events.isEmpty && f.board.writes == 0 && f.rewriter.calls.isEmpty, "no work when unavailable")
        f.rewriter.available = true
        f.keys.press(.rewrite)
        check(f.pill.error?.contains("Select text") == true && f.recorder.events.isEmpty, "no selection")
        await f.rewrite()
        check(f.rewriter.calls == [["Original", "Shorten it"]], "speech is instruction")
        check(f.focus.writes.isEmpty && f.pill.display == .result("Revised", canReplace: true), "explicit approval")
        let stale = f.pill.choose
        f.pill.choose?(.cancel)
        stale?(.replace)
        check(f.pill.display == nil && f.focus.writes.isEmpty && f.board.string == nil, "cancel preview")
        await f.rewrite()
        f.pill.choose?(.replace)
        check(f.focus.writes == ["Revised"] && f.pill.display == nil, "replace")
        await f.rewrite()
        f.pill.choose?(.copy)
        check(f.board.string == "Revised" && f.focus.writes.count == 1, "copy without replacement")
        await f.rewrite()
        f.focus.selection = "Other"
        f.pill.choose?(.replace)
        check(f.pill.display == .result("Revised", canReplace: false) && f.focus.writes.count == 1, "selection changed during review")
        f.keys.escape?()
        f.focus.selection = "At press"
        f.keys.press(.rewrite)
        f.focus.field = "other"
        f.focus.selection = "Changed"
        f.release(.rewrite)
        f.recorder.finish("Translate")
        await f.controller.rewriteTask?.value
        check(f.rewriter.calls.last == ["At press", "Translate"] && f.pill.display == .result("Revised", canReplace: false), "original selection only")
        f.pill.choose?(.cancel)
        f.keys.press(.rewrite)
        f.release(.rewrite)
        f.recorder.finish("Shorter")
        let work = f.controller.rewriteTask
        let calls = f.rewriter.calls.count
        f.keys.escape?()
        await work?.value
        check(f.rewriter.calls.count == calls, "cancelled request never starts generation")
        check(f.pill.display == nil && f.focus.writes.count == 1, "escape during rewrite")
        f.keys.press(.rewrite)
        f.release(.rewrite)
        f.rewriter.available = false
        f.recorder.finish("Shorter")
        check(f.pill.error?.contains("unavailable") == true && f.focus.writes.count == 1, "model lost")
        f.rewriter.available = true
        f.rewriter.result = "  "
        await f.rewrite()
        check(f.pill.error != nil && f.focus.writes.count == 1, "empty rewrite never erases selection")
        f.rewriter.fail = true
        await f.rewrite()
        check(f.pill.error != nil && f.focus.writes.count == 1, "failed rewrite")
    }
}
