import Foundation

@main struct AgentAXTests {
  @MainActor static func main() async throws {
    var passed = 0
    func check(_ condition: Bool) {
      precondition(condition)
      passed += 1
    }
    for bad in [
      "http://domain.org", "https://user@domain.org", "https://localhost/",
      "https://domain.local", "https://127.1", "https://[::1]", "https://0x7f000001",
      "file:///private", "https://a..org", "https://domain.org\\@other.org",
    ] {
      check(AXGuard.site(bad) == nil)
    }
    let site = AXGuard.site("https://domain.org")!
    check(AXGuard.children([], fallback: [3]) == [3])
    check(AXGuard.children(nil, fallback: [4]) == [4])
    check(AXGuard.children([5], fallback: [6]) == [5])
    check(AXGuard.address(site) == site.absoluteString)
    check(AXGuard.address(site as NSURL) == site.absoluteString)
    check(AXGuard.address(site.absoluteString as NSString) == site.absoluteString)
    check(AXGuard.address("") == nil)
    check(AXGuard.address(17) == nil)
    func observe(_ address: String, page: Bool = true, same: Bool = true) -> AXLaunchStatus {
      AXLaunchStatus.verify(sameProcess: same, site: site, hasPage: page, address: address)
    }
    let sequence: [AXLaunchStatus] = [
      .pending, observe(site.absoluteString, same: false), .unstable,
      observe(site.absoluteString, page: false), observe(""),
      observe("https://other.org/private"), observe("https://DOMAIN.org/"),
    ]
    check(sequence == [.pending, .background, .unstable, .missingPage, .unreadable, .mismatch, .ready])
    var diagnostics = Set<String>()
    for status in sequence + [.failed, .wrongApp] {
      do {
        let retry = try status.shouldRetry(expired: false, cancelled: false)
        check(status != .failed && status != .wrongApp && retry == (status != .ready))
      } catch AgentFailure.message {
        check(status == .failed || status == .wrongApp)
      }
      do {
        _ = try status.shouldRetry(expired: true, cancelled: false)
        fatalError("Accepted a late observation")
      } catch AgentFailure.message(let message) {
        check(!message.isEmpty && !message.contains("private") && !message.contains(".org"))
        if status != .ready { check(diagnostics.insert(message).inserted) }
      }
      do {
        _ = try status.shouldRetry(expired: false, cancelled: true)
        fatalError("Ignored launch cancellation")
      } catch is CancellationError { passed += 1 }
    }
    check(AXLaunchStatus.verify(sameProcess: true, site: nil, hasPage: false, address: "") == .ready)
    check(AXLaunchStatus.verify(sameProcess: false, site: nil, hasPage: false, address: "") == .background)
    check(AXGuard.matches(site, "https://DOMAIN.org/"))
    for wrong in [
      "https://other.domain.org", "https://domain.org:81", "https://domain.org/other",
      "https://domain.org/?q=1", "https://domain.org/#other",
    ] {
      check(!AXGuard.matches(site, wrong))
    }
    check(AXGuard.role("AXTextField", "AXSecureTextField", protected: false) == nil)
    check(AXGuard.role("AXTextArea", "", protected: true) == nil)
    check(AXGuard.role("AXSecureTextField", "", protected: false) == nil)
    check(AXGuard.role("AXTextField", "AXSearchField", protected: false) == .field)
    check(AXGuard.role("AXLink", "", protected: false) == .link)
    let sample = String(repeating: "abc👩‍💻あé", count: 12)
    let units = try AXGuard.chunks(sample)
    check(units.allSatisfy { $0.count <= 20 })
    check(units.map { String(decoding: $0, as: UTF16.self) }.joined() == sample)
    for bad in ["", "a\rb", "tab\t", String(repeating: "a", count: 2049)] {
      check((try? AXGuard.chunks(bad)) == nil)
    }
    var nextID = 3
    let prior = ["north": 1, "south": 2]
    check(AXGuard.ids(["north", "south"], previous: prior, next: &nextID) == [1, 2])
    check(AXGuard.ids(["south", "west", "north"], previous: prior, next: &nextID) == [2, 3, 1])
    check(nextID == 4)
    let item = AgentItem(1, .button, "View", context: "Page | North")
    let frame = AgentFrame(window: "A", app: "Atlas", items: [item])
    try AXGuard.validate(101, current: 101, frame: frame, supplied: frame)
    passed += 1
    for (node, other) in [
      (102, frame),
      (101, AgentFrame(window: "B", app: "Atlas", items: [item])),
      (
        101,
        AgentFrame(
          window: "A", app: "Atlas", items: [AgentItem(1, .button, "View", context: "Page | South")]
        )
      ),
    ] {
      do {
        try AXGuard.validate(101, current: node, frame: frame, supplied: other)
        fatalError("Accepted a stale target")
      } catch AgentFailure.stale { passed += 1 }
    }
    let entries: [(String, Int?, Bool)] = [
      ("Address", nil, true), ("Other page", 8, false), ("Content", 9, false),
      ("Window", nil, false),
    ]
    let scoped = try AXGuard.scopedEntries(entries, page: 9, pageOnly: true)
    check(scoped.map(\.0) == ["Content"])
    let unrestricted = try AXGuard.scopedEntries(entries, page: 9, pageOnly: false)
    check(unrestricted.map(\.0) == ["Content", "Address", "Window"])
    check((try? AXGuard.scopedEntries(entries, page: nil, pageOnly: true)) == nil)

    let rect = CGRect(x: 10, y: 10, width: 60, height: 20)
    let label = String(repeating: "a", count: 200)
    let value = String(repeating: "b", count: 256)
    func control(
      _ node: Int = 10, role: AgentItem.Role = .button, raw: String = "AXButton",
      enabled: Bool = true, suffix: String = "", extra: String = "", width: CGFloat = 60
    ) -> AXTarget<Int> {
      AXTarget(
        node: node, boundsRect: CGRect(x: 10, y: 10, width: width, height: 20),
        rect: rect, rawRole: raw, subrole: "", role: role, label: label + suffix,
        value: value + extra, enabled: enabled)
    }
    func snapshot(
      _ target: AXTarget<Int>, tick: String = "0", first: Bool = true,
      window: Int = 2, page: Int? = 9, focus: Int? = 10, app: String = "Atlas",
      name: String = "A", title: String = "North", url: String = "https://domain.org",
      context: String = "Page", id: Int = 2, sibling: Int = 20, duplicate: Bool = false
    ) -> AXSnapshot<Int> {
      let selected = AgentItem(1, target.role, label, context: context, value: value)
      let other = duplicate
        ? AgentItem(2, target.role, label, context: context, value: value)
        : AgentItem(id, .text, tick)
      let neighbor = duplicate ? control(sibling) : control(sibling, role: .text, raw: "AXStaticText", suffix: tick)
      return AXSnapshot(
        window: window, page: page, focus: focus,
        frame: AgentFrame(
          window: name, app: app, title: title, url: url,
          items: first ? [selected, other] : [other, selected]),
        targets: first ? [target, neighbor] : [neighbor, target])
    }
    let button = control()
    let field = control(role: .field, raw: "AXTextField")
    for target in [button, field] {
      let old = snapshot(target)
      let refreshed = snapshot(target, tick: "1", first: false)
      let verified = try old.target(1, supplied: old.frame, current: refreshed)
      check(verified == target)
      check((try? old.target(1, supplied: refreshed.frame, current: refreshed)) == nil)
      check((try? AXGuard.validate(old.targets, current: refreshed.targets,
        frame: refreshed.frame, supplied: old.frame)) == nil)
    }
    let old = snapshot(button)
    for stale in [
      snapshot(control(11)), snapshot(control(raw: "AXSwitch")), snapshot(field),
      snapshot(control(enabled: false)), snapshot(control(width: 61)),
      snapshot(control(suffix: "x")), snapshot(control(extra: "x")),
      snapshot(button, window: 3), snapshot(button, page: 8), snapshot(button, page: nil),
      snapshot(button, focus: nil), snapshot(button, app: "Other"), snapshot(button, name: "B"),
      snapshot(button, title: "South"), snapshot(button, url: "https://domain.org/other"),
      snapshot(button, context: "Page | South"), snapshot(button, id: 1),
      snapshot(button, sibling: 10), snapshot(button, duplicate: true),
    ] {
      check((try? old.target(1, supplied: old.frame, current: stale)) == nil)
    }
    // Both paths exit before the permission check or any other OS operation.
    let driver = AgentAX()
    driver.cancel()
    do {
      _ = try await driver.perform(.press(1), on: frame)
      fatalError("Accepted an unbound frame")
    } catch AgentFailure.stale { passed += 1 }
    let stopped = Task { @MainActor in
      withUnsafeCurrentTask { $0?.cancel() }
      return try await driver.perform(.observe, on: nil)
    }
    do {
      _ = try await stopped.value
      fatalError("Ignored cancellation")
    } catch is CancellationError { passed += 1 }
    print(
      "AgentAX offline checks: \(passed) run, \(passed) passed, 0 failed, 0 skipped, 0 filtered")
  }
}
