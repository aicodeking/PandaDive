import AppKit
import Security

@main
struct UpdaterTests {
    static func check(_ ok: Bool, _ msg: String, line: Int = #line) {
        if !ok { print("FAIL line \(line): \(msg)"); exit(1) }
    }

    final class Log {
        var fetches = 0, downloads = 0, stages = 0, installs = 0
        var sleeps: [Duration] = []
        var verifyOK = true, idle = true, writable = true, adhoc = false
        var stagedVersion = "0.13.1"
        var payload = release("v0.13.1")
        var maxSleeps = 0
    }

    static func release(_ tag: String, asset: String = "PandaDive.dmg", url: String = "https://github.com/aicodeking/PandaDive/releases/download/v0.13.1/PandaDive.dmg",
                        draft: Bool = false, prerelease: Bool = false, size: Int = 9_000_000) -> Data {
        let json: [String: Any] = ["tag_name": tag, "draft": draft, "prerelease": prerelease,
                                   "assets": [["name": asset, "browser_download_url": url, "size": size]]]
        return try! JSONSerialization.data(withJSONObject: json)
    }

    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("UpdaterTests-\(UUID().uuidString)")

    static func anyRequirement() -> SecRequirement {
        var r: SecRequirement?
        _ = SecRequirementCreateWithString("anchor apple" as CFString, [], &r)
        return r!
    }

    @MainActor
    static func make(_ log: Log, current: String = "0.13.0") -> Updater {
        let env = UpdaterEnvironment(
            currentVersion: current, bundleID: "app.pandadive.assistant",
            installedApp: root.appendingPathComponent("Applications/PandaDive.app"),
            requirement: { if log.adhoc { throw UpdateError.unofficialBuild }; return anyRequirement() },
            fetch: { _ in log.fetches += 1; return log.payload },
            download: { _ in
                log.downloads += 1
                let dir = root.appendingPathComponent("dl-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent("PandaDive.dmg")
                try Data("dmg".utf8).write(to: file)
                return file
            },
            stage: { _, dir in
                log.stages += 1
                let contents = dir.appendingPathComponent("PandaDive.app/Contents")
                try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
                let info: NSDictionary = ["CFBundleShortVersionString": log.stagedVersion,
                                          "CFBundleIdentifier": "app.pandadive.assistant"]
                info.write(to: contents.appendingPathComponent("Info.plist"), atomically: true)
                return dir.appendingPathComponent("PandaDive.app")
            },
            verify: { _, _ in if !log.verifyOK { throw UpdateError.signature } },
            install: { _, _ in log.installs += 1 },
            sleep: { d in
                log.sleeps.append(d)
                if log.sleeps.count > log.maxSleeps { throw CancellationError() }
            },
            canWrite: { _ in log.writable })
        let updater = Updater(repo: "aicodeking/PandaDive",
                              defaults: UserDefaults(suiteName: "UpdaterTests-\(UUID())")!, environment: env)
        updater.isIdle = { _ in log.idle }
        return updater
    }

    @MainActor
    static func run() async {
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("Applications"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Versions
        let v = { SemVer($0)! }
        check(v("v0.12.14") < v("v0.13.0") && v("v0.13.0") < v("v0.13.10") && v("0.13.10") == v("v0.13.10"), "semver order")
        check(v("v1.0.0") > v("v0.99.99"), "major wins")
        for bad in ["v1.2", "v1.2.3-beta", "1.2.3.4", "v1..3", "vx.1.2", "", "v１.2.3"] { check(SemVer(bad) == nil, "reject \(bad)") }

        // Parsing
        let newer = try? Updater.parse(release("v0.13.1"), current: "0.13.0")
        check(newer?.version == v("0.13.1"), "newer found")
        check((try? Updater.parse(release("v0.13.0"), current: "0.13.0")) == .some(nil), "equal is no update")
        check((try? Updater.parse(release("v0.12.14"), current: "0.13.0")) == .some(nil), "older is no update")
        check((try? Updater.parse(release("v0.13.1", draft: true), current: "0.13.0")) == .some(nil), "draft skipped")
        check((try? Updater.parse(release("v0.13.1", prerelease: true), current: "0.13.0")) == .some(nil), "prerelease skipped")
        check((try? Updater.parse(release("0.13.1"), current: "0.13.0")) == .some(nil), "tag without v ignored")
        do { _ = try Updater.parse(release("v0.13.1", asset: "PandaDive.zip"), current: "0.13.0"); check(false, "missing asset") }
        catch { check(error as? UpdateError == .missingAsset, "missing asset error") }
        for url in ["http://github.com/a/b/PandaDive.dmg", "https://evil.com/PandaDive.dmg",
                    "https://github.com.evil.com/x.dmg", "https://githubusercontent.com.evil.io/x", "file:///tmp/PandaDive.dmg"] {
            do { _ = try Updater.parse(release("v0.13.1", url: url), current: "0.13.0"); check(false, url) }
            catch { check(error as? UpdateError == .untrustedURL, "untrusted \(url)") }
        }
        check(Updater.allowed(URL(string: "https://objects.githubusercontent.com/x")), "cdn host ok")
        check(Updater.allowed(URL(string: "https://release-assets.githubusercontent.com/x")), "assets host ok")
        do { _ = try Updater.parse(release("v0.13.1", size: 500_000_000), current: "0.13.0"); check(false, "size") }
        catch { check(error as? UpdateError == .tooLarge, "too large") }
        check(Updater.apiURL("aicodeking/PandaDive")?.absoluteString == "https://api.github.com/repos/aicodeking/PandaDive/releases/latest", "api url")
        check(Updater.apiURL("a/b/c") == nil && Updater.apiURL("a/b?x") == nil, "bad repo")

        // Happy path installs once
        var log = Log()
        var u = make(log)
        await u.check()
        check(log.fetches == 1 && log.downloads == 1 && log.stages == 1 && log.installs == 1, "install \(u.status)")

        // Equal version: no download
        log = Log(); log.payload = release("v0.13.0"); u = make(log)
        await u.check()
        check(log.fetches == 1 && log.downloads == 0 && u.status == "Up to date · 0.13.0", u.status)

        // Verifier failure: no install, staging removed (the fake install above leaves its staging behind)
        let apps = root.appendingPathComponent("Applications")
        try? FileManager.default.removeItem(at: apps)
        try? FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        log = Log(); log.verifyOK = false; u = make(log)
        await u.check()
        check(log.installs == 0 && u.pending == nil && u.status.contains("isn't signed"), u.status)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Applications").path)) ?? []
        check(left.isEmpty, "staging cleaned \(left)")

        // Staged version must match the tag
        log = Log(); log.stagedVersion = "0.13.0"; u = make(log)
        await u.check()
        check(log.installs == 0 && u.status.contains("version"), u.status)

        // Ad-hoc running app: updater disabled, never fetches
        log = Log(); log.adhoc = true; u = make(log)
        check(!u.enabled && u.status == "Updates need the official signed build.", u.status)
        await u.check()
        u.start()
        check(log.fetches == 0, "adhoc no fetch")

        // Busy: install waits until idle
        log = Log(); log.idle = false; u = make(log)
        await u.check()
        check(log.installs == 0 && u.pending != nil && u.status.contains("when PandaDive is idle"), u.status)
        await u.check()
        check(log.fetches == 1 && log.downloads == 1, "pending not re-downloaded")
        log.idle = true
        u.installIfIdle()
        check(log.installs == 1, "installed when idle")

        // Not writable: report and skip download
        log = Log(); log.writable = false; u = make(log)
        await u.check()
        check(log.downloads == 0 && u.status.contains("Move PandaDive to Applications"), u.status)

        // Setting off: schedule never fetches
        log = Log(); log.maxSleeps = 3; u = make(log)
        u.autoInstall = false
        await u.runSchedule()
        check(log.fetches == 0 && log.sleeps.count == 4, "off no fetch \(log.fetches)")

        // Schedule with a fake clock: 60 s, then every 6 h
        log = Log(); log.payload = release("v0.13.0"); log.maxSleeps = 3; u = make(log)
        await u.runSchedule()
        check(log.sleeps == [.seconds(60), .seconds(21600), .seconds(21600), .seconds(21600)], "\(log.sleeps)")
        check(log.fetches == 3, "three checks \(log.fetches)")

        // Schedule with a busy app retries the install every minute
        log = Log(); log.idle = false; log.maxSleeps = 3; u = make(log)
        await u.runSchedule()
        check(log.sleeps == [.seconds(60), .seconds(60), .seconds(60), .seconds(60)] && log.downloads == 1 && log.installs == 0, "\(log.sleeps)")

        realSigning()
        print("PASS UpdaterTests")
    }

    /// The real SecStaticCode path: an ad-hoc bundle matches its own requirement, a re-signed copy doesn't,
    /// and ad-hoc code is never accepted as an official build.
    static func realSigning() {
        func bundle(_ name: String, version: String) -> URL {
            let app = root.appendingPathComponent("\(name)/PandaDive.app")
            let macos = app.appendingPathComponent("Contents/MacOS")
            try! FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            try! FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: macos.appendingPathComponent("PandaDive").path)
            let info: NSDictionary = ["CFBundleExecutable": "PandaDive", "CFBundleIdentifier": "app.pandadive.assistant",
                                      "CFBundleShortVersionString": version, "CFBundlePackageType": "APPL"]
            info.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
            let status = try! UpdaterEnvironment.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            check(status == 0, "codesign \(name)")
            return app
        }
        let a = bundle("a", version: "0.13.0"), b = bundle("b", version: "0.13.1")
        let ownRequirement = try! CodeSigning.requirement(try! CodeSigning.staticCode(a))
        check((try? CodeSigning.verify(a, against: ownRequirement)) != nil, "self accepted")
        do { try CodeSigning.verify(b, against: ownRequirement); check(false, "other ad-hoc accepted") }
        catch { check(error as? UpdateError == .signature, "other rejected") }
        do { _ = try CodeSigning.officialRequirement(try CodeSigning.staticCode(a)); check(false, "adhoc official") }
        catch { check(error as? UpdateError == .unofficialBuild, "adhoc not official") }
        // Tampering after signing breaks the seal.
        try! Data("x".utf8).write(to: a.appendingPathComponent("Contents/Resources-extra"))
        try! "changed".write(to: a.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        check((try? CodeSigning.verify(a, against: ownRequirement)) == nil, "tampered rejected")
        // An optional real signed app (e.g. a release build) passes its own official requirement.
        if let path = ProcessInfo.processInfo.environment["PANDADIVE_SIGNED_APP"] {
            let app = URL(fileURLWithPath: path)
            let official = try? CodeSigning.officialRequirement(try CodeSigning.staticCode(app))
            check(official != nil, "signed app official")
            check((try? CodeSigning.verify(app, against: official!)) != nil, "signed app self-verifies")
            check((try? CodeSigning.verify(b, against: official!)) == nil, "ad-hoc rejected by official requirement")
            print("PASS real signed app \(path)")
        }
    }

    static func main() async { await run() }
}
