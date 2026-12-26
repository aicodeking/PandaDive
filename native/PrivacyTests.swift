import AppKit

@main @MainActor
struct PrivacyTests {
    static var passed = 0, failed = 0
    static func check(_ value: Bool, _ label: String) {
        if value { passed += 1 } else { failed += 1; print("FAIL \(label)") }
    }

    static func main() async throws {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        // Run only with the disposable home passed by test-native.sh.
        precondition(home.path == URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().path && home.lastPathComponent == "privacy-home")
        let support = home.appendingPathComponent("Library/Application Support/PandaDive")
        let logs = home.appendingPathComponent("Library/Logs/PandaDive")
        for dir in [support, logs] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let chat = ConversationStore(directory: support)
        try chat.append(mode: "local", user: "personal-canary", assistant: "local", status: .ok)
        let history = support.appendingPathComponent("conversation.jsonl")
        let hard = home.appendingPathComponent("hard")
        try fm.linkItem(at: history, to: hard)
        let link = home.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: logs)
        for file in [support.appendingPathComponent("secrets.json"), support.appendingPathComponent("routines.json"),
                     logs.appendingPathComponent("steps.jsonl"), logs.appendingPathComponent("steps.1.jsonl")] {
            try Data("personal-canary".utf8).write(to: file)
        }
        let publicFile = home.appendingPathComponent("public.txt")
        try Data("public-canary".utf8).write(to: publicFile)
        let tools = SystemTools()
        let restricted = home.appendingPathComponent("restricted.txt")
        try Data("test".utf8).write(to: restricted)
        precondition(chmod(restricted.path, 0o600) == 0)
        let edit = await tools.run(.init(kind: "edit_file", path: restricted.path, old: "test", new: "new"))
        let permissions = try fm.attributesOfItem(atPath: restricted.path)[.posixPermissions] as? Int
        check(edit.ok && permissions == 0o600, "Editing a user file must not widen permissions")
        let scheduled = SystemTools(conversation: chat, scope: .init(mode: "harness"), policy: RoutinePolicy())
        let archive = support.appendingPathComponent("conversation-archive.jsonl")
        try Data("personal-canary".utf8).write(to: archive)
        for path in [archive.path, history.path, hard.path, link.path + "/steps.jsonl", support.path + "/../PandaDive/routines.json",
                     logs.path + "//steps.1.jsonl", support.path.lowercased() + "/secrets.json", "~/Library/Logs/PandaDive/steps.jsonl"] {
            let result = await scheduled.run(.init(kind: "read_file", path: path))
            check(!result.ok && !result.output.contains("personal-canary"), "scheduled read \(path)")
        }
        for kind in ["list_dir", "glob", "grep"] {
            let pattern = kind == "list_dir" ? nil : (kind == "grep" ? "canary" : "*")
            let direct = await tools.run(.init(kind: kind, path: logs.path, pattern: pattern))
            check(!direct.ok, "private \(kind)")
            let root = kind == "list_dir" ? logs.deletingLastPathComponent() : home
            let search = await scheduled.run(.init(kind: kind, path: root.path, pattern: pattern))
            check(search.ok && !search.output.contains("PandaDive") && !search.output.contains("personal-canary") &&
                  !search.output.contains("/hard") && (kind == "list_dir" || search.output.contains("public.txt")), "parent \(kind)")
        }
        let (_, fallback) = try await tools.grep(.init(kind: "grep", path: home.path, pattern: "canary"), using: nil)
        check(fallback.contains("public-canary") && !fallback.contains("personal-canary") &&
              !fallback.contains("PandaDive"), "system grep fallback")
        let apple = AppleToolbox(policy: RoutinePolicy(), command: { _, _, _ in
            [history.path, hard.path, logs.path + "/steps.jsonl", publicFile.path].joined(separator: "\0")
        }, home: home)
        for path in [history.path, hard.path, logs.path + "/steps.jsonl"] {
            let output = await apple.call("file_read_text", ["path": path])
            check(output.isError && !output.text.contains("personal-canary"), "Apple read \(path)")
        }
        let found = await apple.call("files_search", ["query": "a"])
        check(found.text.contains("public.txt") && !found.text.contains("PandaDive") && !found.text.contains("/hard"), "Spotlight")
        let pdf = logs.appendingPathComponent("private.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let context = CGContext(pdf as CFURL, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "personal-canary")), context)
        context.endPDFPage()
        context.closePDF()
        try fm.linkItem(at: pdf, to: home.appendingPathComponent("copy.pdf"))
        for path in [pdf.path, logs.path, home.path + "/copy.pdf"] {
            let output = await apple.call("pdf_search", ["path": path, "query": "canary"])
            check(output.isError, "PDF \(path)")
        }
        let pdfFolder = await apple.call("pdf_search", ["path": home.path + "/.", "query": "canary"])
        check(!pdfFolder.isError && !pdfFolder.text.contains("personal-canary"), "PDF child")
        for path in [support.path + "/secrets.json", logs.path + "/steps.jsonl"] {
            for call in [SystemToolCall(kind: "shell", command: "cat '\(path)'"),
                         .init(kind: "applescript", script: "read POSIX file \"\(path)\"")] {
                let result = await tools.run(call)
                check(!result.ok && !result.output.contains("personal-canary"), "\(call.kind) private read")
            }
        }
        let blockedWrite = await tools.run(.init(kind: "shell", command: "echo bad > '\(link.path)/bad'"))
        check(!blockedWrite.ok && !fm.fileExists(atPath: logs.path + "/bad"), "sandbox symlink write")
        for command in ["git --version", "python3 -c 'print(42)'", "/opt/homebrew/bin/rg --version"]
            where !command.hasPrefix("/") || fm.isExecutableFile(atPath: "/opt/homebrew/bin/rg") {
            check(await tools.run(.init(kind: "shell", command: command)).ok, "ordinary command \(command)")
        }
        let version = await tools.run(.init(kind: "applescript", script: "tell application id \"com.apple.finder\" to return version"))
        check(version.ok, "read Finder version")
        for path in [link.path + "/sub/file", support.path + "/new", hard.path, logs.path + "/steps.jsonl"] {
            check(!(await tools.run(.init(kind: "write_file", path: path, content: "bad"))).ok, "private write \(path)")
        }
        check(!(await tools.run(.init(kind: "edit_file", path: support.path + "/routines.json",
                                      old: "personal", new: "changed"))).ok, "private edit")
        try await browserPrivacy()
        try await unofferedTools()
        print("PrivacyTests \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }

    static func browserPrivacy() async throws {
        let safari = "com.apple.Safari"
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: ScreenPrivacy.key) }
        var title = "Public", changed = false, calls = 0
        let source = ScreenPrivacySource(windows: { [] }, frontmost: {
            ScreenFrontApp(pid: 1, bundleID: safari, name: "HiddenApp")
        })
        let apple = AppleToolbox(privacy: source, native: { _, _ in
            facts("Mac", [.init(label: "Frontmost app", value: "HiddenApp")])
        }, command: { _, _, source in
            guard source?.contains("pageTab") == true else { return "1" }
            calls += 1
            if changed && source!.contains("innerText") { title = "Bank" }
            let row = [title, "https://hidden.test", "secret-text", "ok"]
            return String(decoding: try JSONEncoder().encode([row]), as: UTF8.self)
        }, browser: { safari })
        func refused(_ label: String) async {
            let output = await apple.call("browser_tab", [:])
            check(output.isError && !["hidden.test", "secret-text", "Bank"].contains(where: output.text.contains), label)
        }
        ScreenPrivacy(onlySelected: true, exemptLocal: true).save(to: defaults)
        await refused("blocked background browser")
        check(calls == 0, "blocked app not scripted")
        let info = await apple.call("system_info", [:])
        check(!info.isError && !info.text.contains("HiddenApp"), "hidden frontmost app")
        let local = AppleToolbox(privacy: source, local: true, command: { _, _, _ in
            #"[["Bank","https://hidden.test","local-only","ok"]]"#
        }, browser: { safari })
        check((await local.call("browser_tab", [:])).text.contains("local-only"), "Local exemption")
        ScreenPrivacy().save(to: defaults)
        title = String(repeating: "a", count: 520) + " Bank"
        await refused("blocked long title")
        title = "Public"
        changed = true
        await refused("title changed during read")
    }

    static func unofferedTools() async throws {
        let fetch = #"{"kind":"web_fetch","url":"https://example.test"}"#
        let wait = #"{"kind":"wait","seconds":1}"#
        let obs = VisionObservation(imageJPEG: Data(), thumbnailJPEG: Data(), screenWidth: 1, screenHeight: 1,
                                    displayOriginX: 0, displayOriginY: 0, activeApp: "", windowTitle: "")
        for payload in [fetch, wait + ",\"actions\":[\(wait),\(fetch)]"] {
            let client = HTTPVisionClient(settings: .init(mode: .local), secrets: MemorySecretStore()) { request in
                let body = #"{"model":"fixture","thought":"","action":\#(payload)}"#
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            do {
                _ = try await client.step(goal: "test", latest: obs, priorJPEG: nil, history: [], stepNumber: 1)
                check(false, "Local unoffered action \(payload)")
            } catch VisionFailure.message { check(true, "Local tool refused") }
        }
    }
}
