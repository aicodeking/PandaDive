import AppKit
import ApplicationServices
import Carbon.HIToolbox

enum AXGuard {
  static func address(_ value: Any?) -> String? {
    if let url = value as? URL { return url.absoluteString }
    guard let text = value as? String, !text.isEmpty else { return nil }
    return text
  }

  static func children<Node>(_ visible: [Node]?, fallback: @autoclosure () throws -> [Node]?)
    rethrows -> [Node]
  {
    if let visible, !visible.isEmpty { return visible }
    return try fallback() ?? []
  }

  static func site(_ string: String) -> URL? {
    guard string.utf8.count <= 4096, !string.contains("\\"),
      let url = URL(string: string, encodingInvalidCharacters: false),
      url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
      let host = url.host?.lowercased(), host.count <= 253,
      (1...65535).contains(url.port ?? 443),
      string.dropFirst(8).prefix(while: { !"/?#".contains($0) }).lowercased()
        == host + (url.port.map { ":\($0)" } ?? "")
    else { return nil }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count >= 2, let suffix = parts.last, suffix.count >= 2,
      suffix.allSatisfy({ $0.isLetter }),
      !["localhost", "local", "internal", "home", "lan", "invalid", "test", "example", "onion",
        "private", "arpa", "localdomain"]
        .contains(String(suffix)),
      parts.allSatisfy({ part in
        (1...63).contains(part.count) && part.first != "-" && part.last != "-"
          && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
      })
    else { return nil }
    return url
  }

  // Common delegated suffixes, including shared hosting. This is a launch
  // heuristic, not a public suffix list or a same-origin check.
  static func registrableSite(_ host: String) -> String? {
    let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
    guard labels.count >= 2, !labels.contains("") else { return nil }
    let suffix = labels.suffix(2).joined(separator: ".")
    let delegated = labels.last?.count == 2 && [
      "ac", "co", "com", "edu", "go", "gov", "gouv", "ne", "net", "or", "org", "sch",
      "govt", "asn", "id", "ltd", "me", "plc", "gen", "mil", "res",
    ].contains(labels[labels.count - 2])
    let shared = ["github.io", "gitlab.io", "pages.dev", "appspot.com", "blogspot.com",
      "vercel.app", "netlify.app", "wordpress.com", "cloudfront.net", "herokuapp.com"]
    let count = delegated || shared.contains(suffix) ? 3 : 2
    guard labels.count >= count else { return nil }
    return labels.suffix(count).joined(separator: ".")
  }

  static func matches(_ expected: URL, _ actual: String) -> Bool {
    guard let requested = site(expected.absoluteString), let current = site(actual),
      let from = requested.host, let to = current.host,
      (requested.port ?? 443) == (current.port ?? 443)
    else { return false }
    if from.lowercased() == to.lowercased() { return true }
    guard let domain = registrableSite(from) else { return false }
    return domain == registrableSite(to)
  }

  static func addressBar(_ value: String) -> String? {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return site(text.contains("://") ? text : "https://" + text)?.absoluteString
  }

  // An action still belongs to the same document when only its query changed.
  static func sameDocument(_ before: String, _ after: String) -> Bool {
    if before == after { return true }
    guard var a = URLComponents(string: before), var b = URLComponents(string: after),
      a.host != nil, b.host != nil
    else { return false }
    a.query = nil
    b.query = nil
    return a == b
  }

  static func keyEvent(_ raw: String) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
    guard let key = AgentKey.normalize(raw) else { return nil }
    let code: Int
    switch key {
    case "return": code = kVK_Return
    case "escape": code = kVK_Escape
    case "tab", "shift+tab": code = kVK_Tab
    case "space": code = kVK_Space
    case "backspace": code = kVK_Delete
    case "up": code = kVK_UpArrow
    case "down": code = kVK_DownArrow
    case "left": code = kVK_LeftArrow
    case "right": code = kVK_RightArrow
    case "home": code = kVK_Home
    case "end": code = kVK_End
    case "pageup": code = kVK_PageUp
    case "pagedown": code = kVK_PageDown
    case "cmd+l": code = kVK_ANSI_L
    case "cmd+a": code = kVK_ANSI_A
    case "cmd+c": code = kVK_ANSI_C
    case "cmd+v": code = kVK_ANSI_V
    case "cmd+f": code = kVK_ANSI_F
    case "cmd+r": code = kVK_ANSI_R
    case "cmd+t": code = kVK_ANSI_T
    case "cmd+w": code = kVK_ANSI_W
    case "cmd+[": code = kVK_ANSI_LeftBracket
    case "cmd+]": code = kVK_ANSI_RightBracket
    default: return nil
    }
    let flags: CGEventFlags = key.hasPrefix("cmd+") ? .maskCommand : key == "shift+tab" ? .maskShift : []
    return (CGKeyCode(code), flags)
  }

  static func role(
    _ role: String, _ subrole: String, protected: Bool, hasPressAction: Bool = false
  ) -> AgentItem.Role? {
    guard !protected, role != "AXSecureTextField", subrole != "AXSecureTextField" else {
      return nil
    }
    switch role {
    case "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox": return .field
    case "AXLink": return .link
    case "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
      "AXDisclosureTriangle", "AXSwitch", "AXMenuItem", "AXTab":
      return .button
    case "AXStaticText", "AXHeading": return .text
    case "AXGroup", "AXCell", "AXRow", "AXImage", "AXOutlineRow", "AXGenericElement", "AXList":
      return hasPressAction ? .button : nil
    default: return nil
    }
  }

  static func chunks(_ input: String) throws -> [[UniChar]] {
    guard !input.isEmpty, input.utf16.count <= 2048,
      !input.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) && $0.value != 0x200D
      })
    else { throw AgentFailure.message("Use a single line of text.") }
    var result = [[UniChar]]()
    for character in input {
      let units = String(character).utf16
      guard units.count <= 20 else { throw AgentFailure.message("Unsupported character length.") }
      if result.isEmpty || result.last!.count + units.count > 20 { result.append([]) }
      result[result.count - 1].append(contentsOf: units)
    }
    return result
  }

  static func ids<Key: Hashable>(_ nodes: [Key], previous: [Key: Int], next: inout Int) -> [Int] {
    nodes.map { node in
      if let existing = previous[node] { return existing }
      defer { next += 1 }
      return next
    }
  }

  static func scopedEntries<Entry, Node: Equatable>(
    _ entries: [(Entry, Node?, Bool)], page: Node?, pageOnly: Bool
  ) throws -> [(Entry, Node?, Bool)] {
    guard let page else {
      if pageOnly { throw AgentFailure.stale }
      return entries
    }
    let content = entries.filter { $0.1 == page }
    return pageOnly ? content : content + entries.filter { $0.1 == nil }
  }

  static func validate<Element: Equatable>(
    _ expected: Element, current: Element,
    frame: AgentFrame, supplied: AgentFrame?
  ) throws {
    guard expected == current, supplied == frame else { throw AgentFailure.stale }
  }
}

enum AXLaunchStatus: Error, Equatable {
  case pending, failed, wrongApp, background, unstable, missingPage, unreadable, mismatch, ready

  static func verify(sameProcess: Bool, site: URL?, hasPage: Bool, address: String) -> Self {
    guard sameProcess else { return .background }
    guard let site else { return .ready }
    if !address.isEmpty && !AXGuard.matches(site, address) { return .mismatch }
    guard hasPage else { return .missingPage }
    return address.isEmpty ? .unreadable : .ready
  }

  static func acceptsFallback(
    _ status: Self, elapsed: TimeInterval, frontmost: Bool, hasItems: Bool
  ) -> Bool {
    frontmost && hasItems && elapsed >= 4 && (status == .unreadable || status == .missingPage)
  }

  func shouldRetry(expired: Bool, cancelled: Bool) throws -> Bool {
    if cancelled { throw CancellationError() }
    if self == .ready && !expired { return false }
    if !expired && self != .failed && self != .wrongApp && self != .mismatch { return true }
    let message = switch self {
    case .pending: "Launch timed out. Open the app and try again."
    case .failed: "macOS could not open the destination. Check the app and try again."
    case .wrongApp: "A different app handled the request. Check the selected app and try again."
    case .background: "The requested app did not stay in front. Bring it forward and retry."
    case .unstable, .ready: "The window did not stabilize in time. Wait for it to load and retry."
    case .missingPage: "No visible web page was accessible. Show the page or try another default browser."
    case .unreadable: "The browser did not expose the page address. Try another default browser."
    case .mismatch: "The visible page address differed from the request. Check the tab and any redirects."
    }
    throw AgentFailure.message(message)
  }
}

private typealias Element = AXUIElement

// Unsupported attributes are normal. Never treat an IPC failure as evidence that
// a field is unprotected or a window still has its old focus.
private func read(_ node: Element, _ key: String) throws -> CFTypeRef? {
  var value: CFTypeRef?
  switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
  case .success: return value
  case .noValue, .attributeUnsupported: return nil
  case .apiDisabled: throw AgentFailure.accessibility
  default: throw AgentFailure.stale
  }
}

private func element(_ node: Element, _ key: String) throws -> Element? {
  guard let value = try read(node, key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
    return nil
  }
  return (value as! Element)
}

private func childElements(_ node: Element, _ key: String) throws -> [Element]? {
  guard let values = try read(node, key) as? [AnyObject],
    values.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() })
  else { return nil }
  return values as? [Element]
}

private func bounds(_ node: Element) throws -> CGRect? {
  var p = CGPoint.zero
  var s = CGSize.zero
  guard let a = try read(node, "AXPosition"), let b = try read(node, "AXSize"),
    CFGetTypeID(a) == AXValueGetTypeID(), CFGetTypeID(b) == AXValueGetTypeID(),
    AXValueGetValue(a as! AXValue, .cgPoint, &p), AXValueGetValue(b as! AXValue, .cgSize, &s),
    p.x.isFinite, p.y.isFinite, s.width.isFinite, s.height.isFinite,
    s.width > 0, s.height > 0
  else { return nil }
  return CGRect(origin: p, size: s)
}

struct AXTarget<Node: Equatable>: Equatable {
  let node: Node
  let boundsRect: CGRect
  let rect: CGRect
  let rawRole: String
  let subrole: String
  let role: AgentItem.Role
  let label: String
  let value: String
  let enabled: Bool
}

// Keep the original frame binding exact. Only unrelated items may drift between
// that observation and the preflight scan. Compare unabridged AX state as well.
struct AXSnapshot<Node: Equatable> {
  let window: Node
  let page: Node?
  let focus: Node?
  let frame: AgentFrame
  let targets: [AXTarget<Node>]

  private func index(_ id: Int) throws -> Int {
    guard targets.count == frame.items.count,
      let i = frame.items.firstIndex(where: { $0.id == id }),
      targets[i].enabled
    else { throw AgentFailure.stale }
    let item = frame.items[i]
    for j in targets.indices where j != i {
      let other = frame.items[j]
      guard other.id != id, targets[j].node != targets[i].node,
        other.role != item.role || other.label != item.label
          || other.context != item.context || other.value != item.value
      else { throw AgentFailure.stale }
    }
    return i
  }

  func target(_ id: Int, supplied: AgentFrame?, current: Self) throws -> AXTarget<Node> {
    guard supplied == frame, window == current.window, page == current.page,
      focus == current.focus, frame.window == current.frame.window,
      frame.app == current.frame.app, frame.title == current.frame.title,
      frame.url == current.frame.url
    else { throw AgentFailure.stale }
    let before = try index(id)
    let after = try current.index(id)
    guard frame.items[before] == current.frame.items[after],
      targets[before] == current.targets[after]
    else { throw AgentFailure.stale }
    return current.targets[after]
  }
}

private typealias Target = AXTarget<Element>

private extension AXTarget where Node == Element {
  static func inspect(_ node: Element, clip: CGRect) throws -> Target? {
    guard let raw = try read(node, "AXRole") as? String else { return nil }
    let subrole = try read(node, "AXSubrole") as? String ?? ""
    guard
      let role = AXGuard.role(
        raw, subrole, protected: try read(node, "AXProtectedContent") as? Bool == true),
      try read(node, "AXHidden") as? Bool != true,
      let full = try bounds(node), !full.intersection(clip).isEmpty
    else { return nil }
    let v = try read(node, "AXValue")
    var value = (v as? String) ?? (v as? NSNumber)?.stringValue ?? ""
    var label = ""
    for key in ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp"] {
      if let s = try read(node, key) as? String, !s.isEmpty {
        label = s
        break
      }
    }
    if role == .text && label.isEmpty {
      label = value
      value = ""
    }
    if label.isEmpty && role == .field { label = subrole.isEmpty ? raw : subrole }
    if label.isEmpty && role == .link {
      label = (try read(node, "AXURL") as? URL)?.absoluteString ?? ""
    }
    guard !label.isEmpty else { return nil }
    if role != .field {
      for key in ["AXSelected", "AXExpanded"] {
        if let state = try read(node, key) as? Bool { value += " \(key.dropFirst(2))=\(state)" }
      }
    }
    return Target(
      node: node, boundsRect: full, rect: full.intersection(clip), rawRole: raw, subrole: subrole, role: role,
      label: label, value: value, enabled: try read(node, "AXEnabled") as? Bool != false)
  }
}

private struct Scene {
  let app: NSRunningApplication
  let root: Element
  let window: Element
  let focus: Element?
  let frame: AgentFrame
  let targets: [Target]
  let page: Element?
  let viewport: CGRect
  let pageOnly: Bool

  var snapshot: AXSnapshot<Element> {
    AXSnapshot(window: window, page: page, focus: focus, frame: frame, targets: targets)
  }

  static func address(_ window: Element, page: Element?) throws -> String {
    if let page {
      if let url = AXGuard.address(try read(page, "AXURL")) { return url }
      if let document = AXGuard.address(try read(page, "AXDocument")) { return document }
    }
    return try AXGuard.address(read(window, "AXDocument")) ?? ""
  }

  func check(focus expected: Element?) throws {
    guard AXIsProcessTrusted() else { throw AgentFailure.accessibility }
    guard (try read(window, "AXTitle") as? String ?? "") == frame.title,
      try Self.address(window, page: page) == frame.url,
      try element(root, "AXFocusedWindow") == window,
      try element(root, "AXFocusedUIElement") == expected,
      app.isActive, NSWorkspace.shared.frontmostApplication == app
    else { throw AgentFailure.stale }
  }
}

@MainActor final class AgentAX: AgentDriver {
  private var last: Scene?
  private var generation = UUID()
  private var nextID = 1
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

  func cancel() {
    generation = UUID()
    last = nil
  }

  private func check(_ token: UUID) throws {
    try Task.checkCancellation()
    guard generation == token else { throw CancellationError() }
  }

  private func scan(
    _ token: UUID, previous: Scene?, openingSite: Bool = false, expectedApp: NSRunningApplication? = nil
  ) async throws -> Scene {
    let pageOnly = openingSite || previous?.pageOnly == true
    try check(token)
    guard AXIsProcessTrusted() else { throw AgentFailure.accessibility }
    guard let app = NSWorkspace.shared.frontmostApplication, app.isActive,
      app != NSRunningApplication.current, expectedApp == nil || expectedApp == app
    else {
      if expectedApp != nil { throw AXLaunchStatus.background }
      throw AgentFailure.message("Focus another app first.")
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    guard AXUIElementSetMessagingTimeout(root, 0.1) == .success,
      let window = try element(root, "AXFocusedWindow"),
      AXUIElementSetMessagingTimeout(window, 0.1) == .success, let area = try bounds(window),
      previous.map({ $0.app == app && $0.window == window }) ?? true
    else { throw AgentFailure.stale }
    let focus = try element(root, "AXFocusedUIElement")
    let title = try read(window, "AXTitle") as? String ?? ""
    var stack: [(Element, CGRect, Element?, Bool)] = [(window, area, nil, false)]
    var seen = Set<Element>()
    var entries: [(Target, Element?, Bool)] = []
    var page: Element?
    var viewport = area
    let deadline = now + 2
    var nextYield = now + 0.025
    while let (node, clip, parentPage, toolbar) = stack.popLast() {
      if seen.count >= 1000 || entries.count >= 180 || now >= deadline { break }
      if now >= nextYield {
        await Task.yield()
        try check(token)
        nextYield = now + 0.025
      }
      guard seen.insert(node).inserted, AXUIElementSetMessagingTimeout(node, 0.08) == .success,
        let raw = try read(node, "AXRole") as? String,
        raw != "AXSecureTextField", try read(node, "AXSubrole") as? String != "AXSecureTextField",
        try read(node, "AXProtectedContent") as? Bool != true,
        try read(node, "AXHidden") as? Bool != true
      else { continue }
      var visible = clip
      var web = parentPage
      if raw == "AXWebArea" || raw == "AXScrollArea" {
        if let rect = try bounds(node) {
          visible = clip.intersection(rect)
        } else if pageOnly && raw == "AXWebArea" {
          continue
        }
        if visible.isEmpty { continue }
        if raw == "AXWebArea" && web == nil {
          web = node
          if page == nil || visible.width * visible.height > viewport.width * viewport.height {
            page = node
            viewport = visible
          }
        }
      }
      if (!pageOnly || web != nil), AXGuard.role(raw, "", protected: false) != nil,
        let t = try Target.inspect(node, clip: visible)
      {
        entries.append((t, web, toolbar))
      }
      if raw == "AXStaticText" || raw == "AXTextField" || raw == "AXTextArea" { continue }
      let children = try AXGuard.children(
        childElements(node, "AXVisibleChildren"), fallback: childElements(node, "AXChildren"))
      for child in children.prefix(max(0, 1000 - seen.count - stack.count)).reversed() {
        stack.append((child, visible, web, toolbar || raw == "AXToolbar"))
      }
    }
    try check(token)
    if openingSite && page == nil { throw AXLaunchStatus.missingPage }
    let url = try Scene.address(window, page: page)
    entries = try AXGuard.scopedEntries(entries, page: page, pageOnly: pageOnly)
    var items = [AgentItem]()
    var priorIDs = [Element: Int]()
    if let previous {
      for (target, item) in zip(previous.targets, previous.frame.items) {
        priorIDs[target.node] = item.id
      }
    }
    let ids = AXGuard.ids(entries.map { $0.0.node }, previous: priorIDs, next: &nextID)
    for (i, entry) in entries.enumerated() {
      let (t, web, toolbar) = entry
      var context =
        web != nil ? "Page" : page != nil ? "Browser chrome" : toolbar ? "Toolbar" : "Window"
      if !t.enabled { context += " (disabled)" }
      if t.node == focus { context += " (focused)" }
      for j in [i - 2, i - 1, i + 1]
      where entries.indices.contains(j) && entries[j].1 == web && entries[j].2 == toolbar {
        context += " | " + entries[j].0.label.prefix(72)
      }
      items.append(
        AgentItem(
          ids[i], t.enabled ? t.role : .text, String(t.label.prefix(200)),
          context: context, value: String(t.value.prefix(256))))
    }
    let frame = AgentFrame(
      window: previous?.frame.window ?? UUID().uuidString,
      app: app.localizedName ?? "Application", title: title, url: url, items: items)
    let scene = Scene(
      app: app, root: root, window: window, focus: focus, frame: frame,
      targets: entries.map(\.0), page: page, viewport: viewport, pageOnly: pageOnly)
    try scene.check(focus: focus)
    return scene
  }

  private func idle(_ scene: Scene, focus: Element?, token: UUID) throws {
    try check(token)
    guard
      CGEventSource.flagsState(.combinedSessionState)
        .intersection([.maskCommand, .maskControl, .maskShift, .maskAlternate]).isEmpty,
      ![CGMouseButton.left, .right, .center].contains(where: {
        CGEventSource.buttonState(.combinedSessionState, button: $0)
      })
    else { throw AgentFailure.stale }
    try scene.check(focus: focus)
    try check(token)
  }

  private func hit(_ point: CGPoint, inside node: Element, page: Element? = nil) throws {
    let system = AXUIElementCreateSystemWide()
    var hit: Element?
    guard AXUIElementSetMessagingTimeout(system, 0.1) == .success,
      AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success
    else { throw AgentFailure.stale }
    var found = false
    for _ in 0..<32 {
      guard let child = hit else { break }
      if child == node { found = true }
      if found && (page == nil || child == page) { return }
      guard AXUIElementSetMessagingTimeout(child, 0.08) == .success else {
        throw AgentFailure.stale
      }
      hit = try element(child, "AXParent")
    }
    throw AgentFailure.stale
  }

  private func verify(_ target: Target, _ scene: Scene, focus: Element?, token: UUID) throws
    -> CGPoint
  {
    let point = CGPoint(x: target.rect.midX, y: target.rect.midY)
    try hit(point, inside: target.node, page: scene.pageOnly ? scene.page : nil)
    guard target.enabled, try Target.inspect(target.node, clip: target.rect) == target else {
      throw AgentFailure.stale
    }
    try idle(scene, focus: focus, token: token)
    return point
  }

  private func press(_ target: Target, _ scene: Scene, token: UUID) throws {
    var names: CFArray?
    guard AXUIElementCopyActionNames(target.node, &names) == .success else {
      throw AgentFailure.stale
    }
    if (names as? [String])?.contains("AXPress") == true {
      _ = try verify(target, scene, focus: scene.focus, token: token)
      guard AXUIElementPerformAction(target.node, "AXPress" as CFString) == .success else {
        throw AgentFailure.message("The app did not confirm the press.")
      }
    } else {
      let point = try verify(target, scene, focus: scene.focus, token: token)
      guard
        let down = CGEvent(
          mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point,
          mouseButton: .left),
        let up = CGEvent(
          mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point,
          mouseButton: .left)
      else { throw AgentFailure.stale }
      down.flags = []
      up.flags = []
      down.post(tap: .cghidEventTap)
      up.post(tap: .cghidEventTap)
    }
  }

  private func enter(_ text: String, submit: Bool, target: Target, scene: Scene, token: UUID)
    async throws
  {
    let chunks = try AXGuard.chunks(text)
    let field = target.node
    _ = try verify(target, scene, focus: scene.focus, token: token)
    if scene.focus != field {
      guard AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue) == .success
      else { throw AgentFailure.stale }
      try await Task.sleep(for: .milliseconds(70))
    }
    _ = try verify(target, scene, focus: field, token: token)
    if !target.value.isEmpty {
      var selection = CFRange(location: 0, length: target.value.utf16.count)
      guard let range = AXValueCreate(.cfRange, &selection),
        AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, range) == .success,
        try read(field, "AXSelectedText") as? String == target.value
      else { throw AgentFailure.stale }
    }
    var expected = target.value
    for (index, units) in (chunks + (submit ? [[]] : [])).enumerated() {
      let key: CGKeyCode = units.isEmpty ? 36 : 0
      guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
        let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)
      else { throw AgentFailure.stale }
      down.flags = []
      up.flags = []
      if !units.isEmpty {
        down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
      }
      try check(token)
      if scene.pageOnly {
        try hit(CGPoint(x: target.rect.midX, y: target.rect.midY), inside: field, page: scene.page)
      }
      guard let current = try Target.inspect(field, clip: target.rect),
        current.rawRole == target.rawRole, current.subrole == target.subrole,
        current.label == target.label, current.value == expected,
        current.enabled, current.rect == target.rect, current.boundsRect == target.boundsRect
      else { throw AgentFailure.stale }
      try idle(scene, focus: field, token: token)
      down.postToPid(scene.app.processIdentifier)
      up.postToPid(scene.app.processIdentifier)
      if units.isEmpty { return }
      if index == 0 {
        expected = ""
      }
      expected += String(decoding: units, as: UTF16.self)
      try await Task.sleep(for: .milliseconds(65))
    }
  }

  private func application(_ name: String) throws -> URL {
    guard !name.isEmpty, name.count <= 150, !name.contains("/") else { throw AgentFailure.stale }
    let fm = FileManager.default
    var dirs = fm.urls(
      for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
    dirs += dirs.map { $0.appendingPathComponent("Utilities") }
    dirs.append(URL(fileURLWithPath: "/System/Library/CoreServices"))
    var urls = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
    for dir in dirs {
      urls +=
        (try? fm.contentsOfDirectory(
          at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
    }
    let matches = Set(
      urls.filter {
        $0.pathExtension == "app"
          && [fm.displayName(atPath: $0.path), $0.deletingPathExtension().lastPathComponent]
            .contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
      }.map { $0.resolvingSymlinksInPath() })
    guard matches.count == 1, let url = matches.first else {
      throw AgentFailure.message("Could not identify one installed app with that name.")
    }
    return url
  }

  @MainActor private final class Launch {
    var app: NSRunningApplication?
    var failed = false
    private var contentAttempts = 0

    func requestContent(_ app: NSRunningApplication) {
      guard contentAttempts < 3 else { return }
      contentAttempts += 1
      let root = AXUIElementCreateApplication(app.processIdentifier)
      guard AXUIElementSetMessagingTimeout(root, 0.1) == .success else { return }
      for key in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
        var writable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(root, key as CFString, &writable) == .success,
          writable.boolValue,
          AXUIElementSetAttributeValue(root, key as CFString, kCFBooleanTrue) == .success
        {
          contentAttempts = 3
          return
        }
      }
    }
  }

  private func open(_ appURL: URL, site: URL?, token: UUID, previous: Scene?) async throws -> Scene
  {
    let launch = Launch()
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let completion: @Sendable (NSRunningApplication?, Error?) -> Void = { app, error in
      Task { @MainActor in
        launch.app = app
        launch.failed = error != nil || app == nil
      }
    }
    try previous?.check(focus: previous?.focus)
    try check(token)
    if let site {
      NSWorkspace.shared.open(
        [site], withApplicationAt: appURL, configuration: config, completionHandler: completion)
    } else {
      NSWorkspace.shared.openApplication(
        at: appURL, configuration: config, completionHandler: completion)
    }
    func probe() async throws -> (AXLaunchStatus, Scene?) {
      if launch.failed { return (.failed, nil) }
      guard let app = launch.app else { return (.pending, nil) }
      guard let bundle = app.bundleURL else { return (.unstable, nil) }
      guard bundle.resolvingSymlinksInPath() == appURL.resolvingSymlinksInPath()
      else { return (.wrongApp, nil) }
      guard app.isActive, NSWorkspace.shared.frontmostApplication == app
      else { return (.background, nil) }
      if site != nil { launch.requestContent(app) }
      do {
        let scene = try await scan(token, previous: nil, openingSite: site != nil, expectedApp: app)
        let status = AXLaunchStatus.verify(
          sameProcess: scene.app == app, site: site, hasPage: scene.page != nil,
          address: scene.frame.url)
        return (status, scene)
      } catch AgentFailure.stale {
        return (.unstable, nil)
      } catch let reason as AXLaunchStatus {
        return (reason, nil)
      }
    }

    let deadline = now + 12
    var lastStatus = AXLaunchStatus.pending
    while true {
      try await Task.sleep(for: .milliseconds(150))
      try check(token)
      let (status, scene) = now < deadline ? try await probe() : (lastStatus, nil)
      lastStatus = status
      if try status.shouldRetry(
        expired: now >= deadline, cancelled: Task.isCancelled || generation != token
      ) { continue }
      guard let scene else { throw AgentFailure.stale }
      return scene
    }
  }

  func perform(_ action: AgentAction, on frame: AgentFrame?) async throws -> AgentFrame {
    try Task.checkCancellation()
    let old = frame == nil ? nil : last
    guard old?.frame == frame else { throw AgentFailure.stale }
    cancel()
    let token = generation
    guard AXIsProcessTrusted() else { throw AgentFailure.accessibility }
    let result: Scene
    switch action {
    case .openApp(let name):
      result = try await open(application(name), site: nil, token: token, previous: old)
    case .openSite(let raw):
      guard let site = AXGuard.site(raw),
        let browser = NSWorkspace.shared.urlForApplication(
          toOpen: URL(string: "https://example.com")!)
      else {
        throw AgentFailure.message("A public HTTPS destination and default browser are required.")
      }
      result = try await open(browser, site: site, token: token, previous: old)
    case .observe:
      result = try await scan(token, previous: old)
    case .wait:
      guard let old else { throw AgentFailure.stale }
      try await Task.sleep(for: .milliseconds(450))
      result = try await scan(token, previous: old)
    case .press, .enter, .scroll:
      guard let old else { throw AgentFailure.stale }
      let current = try await scan(token, previous: old)
      switch action {
      case .scroll(let direction):
        try AXGuard.validate(
          old.targets, current: current.targets, frame: current.frame, supplied: frame)
        guard current.focus == old.focus, current.page == old.page,
          current.viewport == old.viewport
        else { throw AgentFailure.stale }
        let point = CGPoint(x: current.viewport.midX, y: current.viewport.midY)
        guard [-1, 1].contains(direction),
          let wheel = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
            wheel1: Int32(-direction * 8), wheel2: 0, wheel3: 0)
        else { throw AgentFailure.stale }
        wheel.location = point
        try hit(point, inside: current.page ?? current.window)
        try idle(current, focus: current.focus, token: token)
        wheel.post(tap: .cghidEventTap)
      case .press(let id), .enter(let id, _, _):
        let target = try old.snapshot.target(id, supplied: frame, current: current.snapshot)
        if case .enter(_, let text, let submit) = action, target.role == .field {
          try await enter(text, submit: submit, target: target, scene: current, token: token)
        } else if case .press = action, target.role == .link || target.role == .button {
          try press(target, current, token: token)
        } else {
          throw AgentFailure.stale
        }
      default: throw AgentFailure.stale
      }
      try await Task.sleep(for: .milliseconds(350))
      result = try await scan(token, previous: old)
    default: throw AgentFailure.stale
    }
    try check(token)
    last = result
    return result.frame
  }
}
