import AppKit
import Foundation
import PDFKit

/// Browser scripting uses only allowlisted application identifiers and fixed JS.
/// Never interpolate a model-supplied browser name, URL, or page text into source.
enum BrowserTab {
    private static let safari = "com.apple.Safari"
    private static let supported = [safari, "com.google.Chrome", "org.chromium.Chromium",
                                    "com.microsoft.edgemac", "com.brave.Browser", "com.vivaldi.Vivaldi",
                                    "company.thebrowser.Browser"]

    @MainActor static func current() -> String? {
        let workspace = NSWorkspace.shared
        // A non-activating PandaDive panel can sit above the app that owns the menu bar.
        for app in [workspace.frontmostApplication, workspace.menuBarOwningApplication] {
            if let id = app?.bundleIdentifier, supported.contains(id) { return id }
        }
        let running = Set(workspace.runningApplications.compactMap(\.bundleIdentifier))
        return supported.first(where: running.contains)
    }

    @MainActor static func read(_ browser: String?, using tools: AppleToolbox) async throws -> ToolOutput {
        guard let browser, supported.contains(browser) else {
            throw AppleToolError("Open a tab in Safari, Chrome, Edge, Brave, Chromium, Vivaldi or Arc.")
        }
        let refusal = AppleToolError("This browser tab is private or changed.")
        guard !tools.screenPolicy.blocks(browser) else { throw refusal }
        let isSafari = browser == safari
        let tab = isSafari ? "current tab" : "active tab"
        let title = isSafari ? "name" : "title"
        let js = "document.body ? document.body.innerText.slice(0,16000) : ''"
        let read = isSafari ? "do JavaScript \"\(js)\" in pageTab" : "execute pageTab javascript \"\(js)\""
        let metadata = """
            tell application id "\(browser)"
                if (it is not running) then return "[]"
                if (count of windows) is 0 then return "[]"
                set pageTab to \(tab) of front window
                set pageURL to URL of pageTab as text
                set pageTitle to \(title) of pageTab as text
            end tell
            """
        func allowed(_ row: [String]) -> Bool {
            let window = ScreenWindow(pid: 0, bundleID: browser, bounds: .zero, title: row[0])
            guard !tools.screenPolicy.blocks(window) else { return false }
            if let url = URL(string: row[1]), url.isFileURL { return tools.files.visible(url.path) }
            return true
        }
        // Ask the selected browser itself, even for background windows. Check
        // the complete title before reading text and again before returning it.
        let before = try await tools.rows(metadata + "\nreturn my jsonRows({{pageTitle, pageURL, \"\", \"\"}})", [], fields: 4)
        guard let first = before.first else { throw AppleToolError("No active browser tab.") }
        guard allowed(first) else { throw refusal }
        let result = try await tools.rows("""
            \(metadata)
            tell application id "\(browser)"
                try
                    set pageText to \(read)
                    if pageText is missing value then error "No text"
                    set pageInfo to {pageTitle, pageURL, pageText as text, "ok"}
                on error
                    set pageInfo to {pageTitle, pageURL, "", "blocked"}
                end try
                set finalTab to \(tab) of front window
                if (URL of finalTab as text) is not pageURL then return "[]"
                if (\(title) of finalTab as text) is not pageTitle then return "[]"
            end tell
            return my jsonRows({pageInfo})
            """, [], fields: 4)
        guard let row = result.first, allowed(row), row.prefix(2) == first.prefix(2) else { throw refusal }
        let menu = isSafari ? "Safari → Settings → Advanced → Show features for web developers, then Develop"
                            : "View → Developer"
        let hint = "Page text unavailable. For a regular web page, enable \(menu) → Allow JavaScript from Apple Events."
        let text = row[3] == "ok" ? bounded(row[2], 16_000) : hint
        return facts("Browser tab · Untrusted content", [
            .init(label: "Untrusted tab title", value: bounded(row[0], 512)),
            .init(label: "Untrusted URL", value: bounded(row[1], 4096)),
            .init(label: "Untrusted page text", value: text)
        ])
    }
}

func bounded(_ text: String, _ bytes: Int) -> String {
    guard text.utf8.count > bytes else { return text }
    return String(decoding: text.utf8.prefix(bytes - 6), as: UTF8.self) + "…"
}

/// Search only the selected directory's direct children. Read via open descriptors
/// under home, never re-open a path from PDFKit after checking it for symlinks.
enum PDFSearch {
    private static let invalid = AppleToolError("Choose a readable PDF or folder under home without symbolic links.")

    static func search(_ path: String, query: String, home: URL, files privacy: ToolFilePrivacy) async throws -> ToolOutput {
        let (handle, meta, full) = try openHome(path, home: home, files: privacy, invalid: invalid)
        defer { try? handle.close() }
        var hits = [ToolCard.Pair]()
        var pages = 0, files = 0, bytes = 0, skipped = 0
        var limited = false
        func scan(_ file: FileHandle, _ info: stat, _ name: String) throws {
            try Task.checkCancellation()
            files += 1
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 32 * 1_048_576 else { skipped += 1; return }
            if bytes + Int(info.st_size) > 96 * 1_048_576 { limited = true; return }
            bytes += Int(info.st_size)
            guard let data = try? file.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
                  let document = PDFDocument(data: data), !document.isLocked else { skipped += 1; return }
            for index in 0..<document.pageCount {
                try Task.checkCancellation()
                if pages >= 250 || hits.count >= 20 { limited = true; break }
                pages += 1
                autoreleasepool {
                    guard let page = document.page(at: index), let text = page.string,
                          let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return }
                    let start = text.index(match.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
                    let snippet = bounded(String(text[start...].prefix(320)), 512)
                    hits.append(.init(label: "\(bounded(name, 256)) · page \(index + 1)", value: snippet))
                }
            }
        }
        if meta.st_mode & S_IFMT == S_IFDIR {
            let fd = dup(handle.fileDescriptor)
            guard fd >= 0 else { throw invalid }
            guard let dir = fdopendir(fd) else { close(fd); throw invalid }
            defer { closedir(dir) }
            var entries = 0
            while let entry = readdir(dir) {
                entries += 1
                if entries > 2048 || files >= 25 || limited { limited = true; break }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name, !name.hasPrefix("."), name.lowercased().hasSuffix(".pdf") else { continue }
                let child = openat(fd, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                guard child >= 0 else { skipped += 1; continue }
                let file = FileHandle(fileDescriptor: child, closeOnDealloc: true)
                defer { try? file.close() }
                var info = stat()
                guard fstat(child, &info) == 0, (try? privacy.checkedPath(child, info)) != nil else { skipped += 1; continue }
                try scan(file, info, name)
            }
        } else {
            guard full.lowercased().hasSuffix(".pdf") else { throw invalid }
            try scan(handle, meta, URL(fileURLWithPath: full).lastPathComponent)
            if skipped > 0 { throw AppleToolError("Choose an unlocked, readable PDF up to 32 MiB.") }
        }
        var summary = "\(hits.count) matching pages in \(pages) pages searched"
        if limited { summary += " · search limit reached" }
        if skipped > 0 { summary += " · \(skipped) files skipped" }
        return facts("PDF search", [.init(label: "PDF search (untrusted excerpts)", value: summary)] + hits)
    }
}
