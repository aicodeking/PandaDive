import AppKit
import CoreGraphics

struct ScreenPrivacy: Codable, Equatable, Sendable {
    static let key = "screenPrivacy.v1"
    static let defaults = [
        "com.apple.MobileSMS": "Messages", "com.apple.iChat": "Messages (legacy)",
        "com.apple.Passwords": "Passwords", "com.apple.keychainaccess": "Keychain Access",
        "com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7",
        "com.agilebits.onepassword-osx": "1Password (legacy)", "com.bitwarden.desktop": "Bitwarden",
        "com.dashlane.Dashlane": "Dashlane", "com.lastpass.LastPass": "LastPass",
        "org.keepassxc.keepassxc": "KeePassXC", "com.apple.keychainaccess.ui": "Keychain Access UI",
        "com.callpod.keepermac": "Keeper", "com.sinew.Enpass-Desktop": "Enpass",
        "me.proton.pass": "Proton Pass", "com.nordpass.macos": "NordPass",
        "com.markmcguill.strongbox.mac": "Strongbox"
    ]
    var blocked = Set(defaults.keys)
    var onlySelected = false
    var allowed = Set<String>()
    var titleWords = ["bank", "credit union"]
    var exemptLocal = false

    static func load(from store: UserDefaults = .standard) -> Self {
        guard store.object(forKey: key) != nil else { return Self() }
        guard let data = store.data(forKey: key), let policy = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self(onlySelected: true) } // unreadable settings must not undo custom blocks
        return policy
    }

    func save(to store: UserDefaults = .standard) {
        store.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    func effective(local: Bool) -> Self {
        local && exemptLocal ? Self(blocked: [], titleWords: []) : self
    }

    func blocks(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return onlySelected || !blocked.isEmpty || !titleWords.isEmpty }
        return onlySelected ? !allowed.contains(bundleID) : blocked.contains(bundleID)
    }

    func blocks(_ window: ScreenWindow) -> Bool {
        if blocks(window.bundleID) { return true }
        guard !titleWords.isEmpty, let id = window.bundleID, Self.browsers.contains(id) else { return false }
        // Quartz can omit a name. Don't assume an unnamed browser document is safe.
        guard let title = window.title, !title.isEmpty else { return window.layer == 0 }
        return titleWords.contains { !$0.isEmpty && title.localizedCaseInsensitiveContains($0) }
    }

    // A title is a hint, never a reliable way to identify a site or a bank.
    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome",
        "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "company.thebrowser.Browser", "company.thebrowser.dia",
        "com.microsoft.edgemac", "com.brave.Browser", "org.mozilla.firefox", "org.mozilla.nightly",
        "org.mozilla.firefoxdeveloperedition", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "com.duckduckgo.macos.browser", "app.zen-browser.zen", "com.kagi.kagimacOS"
    ]
}

struct ScreenWindow: Sendable {
    let pid: pid_t
    let bundleID: String?
    let bounds: CGRect
    var title: String?
    var layer = 0
}

struct ScreenFrontApp: Sendable {
    let pid: pid_t
    let bundleID: String?
    let name: String
}

/// One front-to-back Quartz snapshot in global display points. Never use a partial list.
struct ScreenWindows: Sendable {
    let policy: ScreenPrivacy
    let windows: [ScreenWindow]

    func metadata(_ app: ScreenFrontApp?, on display: CGRect) -> (app: String, title: String) {
        guard let app, !policy.blocks(app.bundleID),
              let front = windows.first(where: { $0.pid == app.pid && $0.layer == 0 }),
              !policy.blocks(front), front.bounds.intersects(display) else { return ("", "") }
        return (app.name, front.title ?? "")
    }

    func requirePublic(at point: CGPoint) throws {
        // Skip our own click-through overlays. A private window below the first hit isn't the target.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let hit = windows.first(where: { $0.pid != ownPID && $0.bounds.contains(point) }) {
            if policy.blocks(hit) { throw Self.refusal }
        } else if policy.onlySelected {
            throw Self.refusal
        }
    }

    func requirePublic(focus app: ScreenFrontApp?) throws {
        guard let app, !policy.blocks(app.bundleID),
              let front = windows.first(where: { $0.pid == app.pid && $0.layer == 0 }),
              !policy.blocks(front) else { throw Self.refusal }
    }

    static let refusal = VisionFailure.message("That window is private. Ask the user to do this step.")
    static let unavailable = VisionFailure.message("Couldn’t verify window privacy. Ask the user to do this step.")
}

struct ScreenPrivacySource: Sendable {
    var policy: @Sendable () -> ScreenPrivacy = { ScreenPrivacy.load() }
    var windows: @Sendable () -> [ScreenWindow]? = { readWindows() }
    var frontmost: @MainActor @Sendable () -> ScreenFrontApp? = {
        NSWorkspace.shared.frontmostApplication.map {
            ScreenFrontApp(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? "")
        }
    }

    func snapshot(local: Bool) throws -> ScreenWindows {
        guard let list = windows(), !list.isEmpty else { throw ScreenWindows.unavailable }
        return ScreenWindows(policy: policy().effective(local: local), windows: list)
    }

    private static func readWindows() -> [ScreenWindow]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        var owners: [pid_t: String] = [:]
        var windows: [ScreenWindow] = []
        for row in rows {
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = row[kCGWindowLayer as String] as? Int,
                  let rect = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: rect),
                  bounds.minX.isFinite, bounds.minY.isFinite, bounds.maxX.isFinite, bounds.maxY.isFinite
            else { return nil }
            if bounds.isEmpty || (row[kCGWindowAlpha as String] as? Double) == 0 { continue }
            if owners[pid] == nil {
                owners[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            }
            windows.append(ScreenWindow(pid: pid, bundleID: owners[pid], bounds: bounds,
                                        title: row[kCGWindowName as String] as? String, layer: layer))
        }
        return windows
    }
}

/// ScreenCaptureKit excludes whole apps. Recheck at frame time for late launches, moving
/// windows and browser title changes. Mask before any resampling, including settle signatures.
struct ScreenFramePrivacy: Sendable {
    let source: ScreenPrivacySource
    let local: Bool
    let bounds: CGRect
    let policy: ScreenPrivacy
    let excluded: Set<pid_t>

    func snapshot() throws -> ScreenWindows {
        let list = try source.snapshot(local: local)
        // Never reuse a cached image under a different policy.
        guard list.policy == policy else { throw ScreenWindows.unavailable }
        return list
    }

    func masks(_ list: ScreenWindows) -> [CGRect] {
        list.windows.compactMap {
            guard !excluded.contains($0.pid), $0.bounds.intersects(bounds), policy.blocks($0) else { return nil }
            return $0.bounds.intersection(bounds)
        }
    }

    // Bridge the gap while a private window moves. If the list changes size, its
    // old and new positions can no longer be paired reliably, so cover the span.
    static func transition(from old: [CGRect], to new: [CGRect]) -> [CGRect] {
        if old.isEmpty || old == new { return new }
        if new.isEmpty { return old }
        if old.count == new.count { return zip(old, new).map { $0.union($1) } }
        return [(old + new).reduce(CGRect.null) { $0.union($1) }]
    }

    func masked(_ image: CGImage, regions: [CGRect]) throws -> CGImage {
        guard !regions.isEmpty else { return image }
        let w = image.width, h = image.height
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format)
        else { throw ScreenWindows.unavailable }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(gray: 0, alpha: 1)
        context.setShouldAntialias(false)
        let sx = CGFloat(w) / bounds.width, sy = CGFloat(h) / bounds.height
        for rect in regions {
            // Quartz window origin is top-left. Bitmap drawing starts at bottom-left.
            // Round outwards and cover a resampling fringe, even on fractional scales.
            let pixels = CGRect(x: (rect.minX - bounds.minX) * sx, y: (bounds.maxY - rect.maxY) * sy,
                                width: rect.width * sx, height: rect.height * sy)
            context.fill(pixels.integral.insetBy(dx: -2, dy: -2))
        }
        guard let result = context.makeImage() else { throw ScreenWindows.unavailable }
        return result
    }
}
