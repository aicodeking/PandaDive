import Foundation

@MainActor private final class Script: DesktopDriver {
    var reviewing = false
    var now = 0.0
    var scene: DesktopScene?
    var queue = [@MainActor () -> Void]()
    var presses = [String]()
    var results = [Bool]()
    var reviews = [String]()
    var allowed = true
    lazy var run = DesktopRun(driver: self)

    init(_ app: DesktopApp = .calendar) { show(app) }

    func show(_ app: DesktopApp = .calendar, view: String = "Week", display: String = "0",
              today: Bool = false, window: Int = 1, process: Int = 2, duplicate: Bool = false,
              disabled: Bool = false, changed: Bool = false, role: String = "AXButton") {
        let names = app.names + (duplicate ? ["Today"] : [])
        let controls = names.enumerated().map { i, name in
            DesktopControl(id: i + (changed && name == "Today" ? 50 : 0), role: role, label: name,
                           enabled: !disabled, selected: name == view)
        }
        scene = DesktopScene(app: app, process: process, window: window, title: "Fixture", controls: controls,
                             display: display, todaySelected: today)
    }
    var launches = [DesktopApp]()
    var activations = [DesktopApp]()
    var pending: (@MainActor (AnyHashable?) -> Void)?
    var focused = true
    var destination: DesktopAim? = .accessibility
    var aims = [String]()
    var messages = [String]()
    func resolve(_ app: DesktopApp, ready: @escaping @MainActor (AnyHashable?) -> Void) {
        launches.append(app)
        pending = ready
    }
    func activate(_ process: AnyHashable, app: DesktopApp) -> Bool {
        activations.append(app)
        return allowed
    }
    func active(_ process: AnyHashable) -> Bool { focused }
    func auto(_ app: String? = "Calendar", _ labels: [String] = ["Month"]) {
        run.startTask(app: app, labels: labels, status: { _ in }, finish: { ok, message in
            self.results.append(ok)
            self.messages.append(message)
        })
    }
    func aim(_ control: DesktopControl, in scene: DesktopScene) -> DesktopAim? {
        aims.append(control.label)
        return destination
    }
    var reads = 0
    func read() -> DesktopScene? { reads += 1; return scene }
    func press(_ control: DesktopControl, in scene: DesktopScene, aim: DesktopAim) -> Bool {
        guard destination == aim else { return false }
        presses.append(control.label)
        return allowed
    }
    func later(_ callback: @escaping @MainActor () -> Void) { queue.append(callback) }
    func tick() { queue.removeFirst()() }
    func prepare(_ labels: [String] = ["Month", "Today"]) {
        run.prepare(labels, review: { self.reviews.append($0) }, status: { _ in },
                    finish: { ok, _ in self.results.append(ok) })
    }
}

@main private struct DesktopTests {
    @MainActor static func main() {
        var count = 0
        func check(_ ok: Bool, line: Int = #line) {
            precondition(ok, "Failure at line \(line)")
            count += 1
        }
        for app in DesktopApp.allCases {
            let labels = app == .calculator ? ["7", "×", "0", "="] : app.names
            check(DesktopRun.accepts(app: app.rawValue, labels: labels))
            check(DesktopRun.accepts(app: nil, labels: labels))
        }
        let invalid: [(String?, [String])] = [
            (nil, []), ("", ["Month"]), ("Finder", [""]), (nil, [" "]),
            (nil, ["Month", "List"]), ("Calendar", ["Today", "Next Page"]),
            (nil, ["Click Month"]), ("Calendar", ["Month then click Today"]),
            (nil, ["Month\nToday"]), ("Calendar", ["Month", "Today; send"]),
            (nil, ["Today\0"]), ("Preview", Array(repeating: "Zoom In", count: 9)),
            ("Calculator", ["0"]), (nil, ["3", "/", "2", "="]), (nil, ["List", "list"])
        ]
        for (app, labels) in invalid {
            check(!DesktopRun.accepts(app: app, labels: labels))
            let s = Script()
            s.auto(app, labels)
            check(s.results == [false] && s.launches.isEmpty && s.activations.isEmpty &&
                  s.reads == 0 && s.queue.isEmpty && s.aims.isEmpty && s.presses.isEmpty)
        }
        let calendar = Script()
        calendar.prepare()
        check(calendar.reviews == ["Calendar — Fixture\nClick Month → Click Today"] && calendar.presses.isEmpty)
        calendar.run.approve()
        calendar.run.approve()
        calendar.tick()
        check(calendar.presses == ["Month"] && calendar.results.isEmpty)
        calendar.show(view: "Month")
        calendar.tick()
        check(calendar.presses == ["Month","Today"] && calendar.results.isEmpty)
        calendar.show(view: "Month", today: true)
        calendar.tick()
        check(calendar.results == [true])

        let math = ["7", "+", "5", "="]
        for result in ["12", "11"] {
            let s = Script(.calculator)
            s.prepare(math)
            s.run.approve()
            for value in ["7","7+","7+5",result] {
                check(s.results.isEmpty)
                s.show(.calculator, display: value)
                s.tick()
            }
            check(s.results == [result == "12"] && s.presses == ["7","+","5","="])
        }
        let finder = Script(.finder)
        finder.show(.finder, view: "Icons")
        finder.prepare(["List", "Columns"])
        finder.run.approve()
        for view in ["List","Columns"] { finder.show(.finder, view: view); finder.tick() }
        check(finder.results == [true] && finder.presses == ["List","Columns"])
        let pdf = Script(.preview)
        pdf.scene?.page = 4
        pdf.scene?.zoom = 100
        pdf.prepare(["Next Page", "Zoom In"])
        pdf.run.approve()
        pdf.scene?.page = 5
        pdf.tick()
        pdf.scene?.zoom = 125
        pdf.tick()
        check(pdf.results == [true] && pdf.presses == ["Next Page","Zoom In"])

        for labels in [[""], ["Click"], ["Month and send"], ["Month", "Delete"], ["Pay"],
                       ["Today."], ["Submit"], ["Password"], ["Week"], ["Month", "Month"],
                       ["7"], Array(repeating: "Month", count: 9)] {
            let s = Script()
            s.prepare(labels)
            s.run.approve()
            check(s.reviews.isEmpty && s.presses.isEmpty && s.results == [false])
        }
        for mutation in 0...7 {
            let s = Script()
            s.prepare()
            switch mutation {
            case 0: s.scene = nil
            case 1: s.show(process: 3)
            case 2: s.show(window: 4)
            case 3: s.show(changed: true)
            case 4: s.show(duplicate: true)
            case 5: s.show(disabled: true)
            case 6: s.now = 61
            default: s.run.cancel()
            }
            s.run.approve()
            check(s.results == [false] && s.presses.isEmpty)
        }
        for mutation in 0...4 {
            let s = Script()
            switch mutation {
            case 0: s.scene = nil
            case 1: s.show(duplicate: true)
            case 2: s.show(disabled: true)
            case 3: s.show(role:"AXLink")
            default: s.show(.calculator, display:"5")
            }
            s.prepare(mutation == 4 ? math : ["Month", "Today"])
            check(s.results == [false] && s.reviews.isEmpty)
        }
        for mutation in 0...6 {
            let s = Script()
            s.prepare()
            s.allowed = mutation != 0
            s.run.approve()
            switch mutation {
            case 0: break
            case 1: s.now = 3
            case 2: s.show(view:"Year")
            case 3: s.show(view:"Month", changed:true)
            case 4: s.show(view:"Month", duplicate:true)
            case 5: s.show(view:"Month", window:4)
            default: s.scene = nil
            }
            if mutation != 0 { s.tick() }
            check(s.results == [false] && s.presses == ["Month"])
        }
        let unrelated = Script(.preview)
        unrelated.scene?.page = 2
        unrelated.scene?.zoom = 100
        unrelated.prepare(["Zoom Out"])
        unrelated.run.approve()
        unrelated.scene?.page = 3
        unrelated.scene?.zoom = 80
        unrelated.tick()
        check(unrelated.results == [false])
        let pending = Script(.calculator)
        pending.show(.calculator, view: "+")
        pending.prepare(math)
        check(pending.results == [false] && pending.reviews.isEmpty)
        let expired = Script()
        expired.prepare()
        expired.reviewing = true
        expired.run.approve()
        expired.now = 3
        expired.tick()
        check(expired.presses.isEmpty && expired.results == [false])
        let stale = Script()
        stale.prepare()
        stale.run.approve()
        stale.run.cancel()
        stale.prepare(["Day"])
        stale.reviewing = true
        stale.run.approve()
        stale.tick()
        check(stale.results == [false] && stale.presses == ["Month"])
        stale.reviewing = false
        stale.tick()
        stale.show(view:"Day")
        stale.tick()
        check(stale.results == [false,true] && stale.presses == ["Month","Day"])
        let launch = Script(.finder)
        launch.focused = false
        launch.auto()
        check(launch.launches == [.calendar] && launch.aims.isEmpty)
        launch.pending?(2)
        launch.tick() // Launch watchdog
        check(launch.activations == [.calendar] && launch.presses.isEmpty)
        launch.show()
        launch.focused = true
        launch.tick()
        check(launch.presses == ["Month"] && launch.reviews.isEmpty)
        launch.show(view: "Month")
        while !launch.queue.isEmpty { launch.tick() }
        check(launch.results == [true])

        for (app, request) in [("Mail",["Month"]), ("Calendar",["7"]),
                               ("Calculator",["7", "+"]), ("Finder",["Delete"])] {
            let s = Script()
            s.auto(app, request)
            check(s.results == [false] && s.launches.isEmpty)
        }
        for mutation in 0...6 {
            let s = Script()
            s.auto()
            switch mutation {
            case 0: s.show(.finder, view: "Icons")
            case 1: s.show(process: 3)
            case 2: s.allowed = false
            case 3: s.run.cancel()
            case 4: s.now = 9
            case 5: s.now = 9; s.tick()
            default: s.focused = false
            }
            s.pending?(2)
            if mutation == 6 { s.run.cancel() }
            while !s.queue.isEmpty { s.tick() }
            check(s.results == [false] && s.aims.isEmpty && s.presses.isEmpty)
            if (3...5).contains(mutation) { check(s.activations.isEmpty) }
        }
        let replaced = Script()
        replaced.auto()
        replaced.auto(nil, ["Week"])
        replaced.pending?(2)
        replaced.tick()
        check(replaced.activations.isEmpty && replaced.results == [false,true] &&
              replaced.messages.last == "Week already selected." && replaced.aims.isEmpty)
        let current = Script()
        current.reviewing = true
        current.auto(nil, ["week", "MONTH"])
        check(current.launches.isEmpty && current.aims.isEmpty)
        current.reviewing = false
        current.tick()
        check(current.presses == ["Month"])
        current.show(view: "Month")
        current.tick()
        check(current.results == [true])

        let rect = CGRect(x: -400, y: 25, width: 80, height: 20)
        check(DesktopAim.checked(rect, pidMatches: true, hitMatches: true) == .pointer(rect))
        check(DesktopAim.checked(rect, pidMatches: false, hitMatches: true) == nil)
        check(DesktopAim.checked(rect, pidMatches: true, hitMatches: false) == nil)
        check(DesktopAim.checked(.zero, pidMatches: true, hitMatches: true) == nil)
        for mutation in 0...9 {
            let s = Script()
            s.destination = mutation == 9 ? nil : .pointer(rect)
            s.auto(nil)
            check(s.aims == ["Month"] && s.presses.isEmpty)
            switch mutation {
            case 0: s.show(.finder, view: "Icons")
            case 1: s.show(changed: true)
            case 2: s.show(disabled: true)
            case 3: s.destination = .pointer(rect.offsetBy(dx: 2, dy: 0))
            case 4: s.destination = .accessibility
            case 5: s.destination = nil
            case 6: s.run.cancel()
            case 7: s.now = 3
            case 8:
                s.tick()
                check(s.presses == ["Month"] && s.results.isEmpty)
                s.show(view: "Month")
            default: break
            }
            while !s.queue.isEmpty { s.tick() }
            check(s.results == [mutation == 8] && s.presses.count == (mutation == 8 ? 1 : 0))
        }
        let occupied = Script()
        occupied.show(.calculator, display: "42")
        occupied.auto("Calculator", math)
        occupied.pending?(2)
        check(occupied.results == [false] && occupied.aims.isEmpty)
        let missing = Script(.preview)
        missing.scene?.page = 1
        missing.auto("Preview", ["Next Page"])
        missing.pending?(2)
        check(missing.results == [false] && missing.aims.isEmpty)
        let switched = Script(.preview)
        switched.scene?.page = 1
        switched.scene?.document = "A"
        switched.auto(nil, ["Next Page"])
        switched.scene?.document = "B"
        switched.scene?.page = 2
        switched.tick()
        check(switched.results == [false] && switched.presses == ["Next Page"])
        print("Desktop fake driver: \(count) checks passed, 0 skipped, 0 filtered")
    }
}
