import AppKit
import Foundation
import Security

/// Strict MAJOR.MINOR.PATCH, with an optional leading "v". Pre-release suffixes are rejected.
struct SemVer: Comparable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        let body = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let fields = body.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3,
              fields.allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
        else { return nil }
        parts = fields.compactMap { Int($0) }
    }

    static func < (a: SemVer, b: SemVer) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
    var description: String { parts.map(String.init).joined(separator: ".") }
}

enum UpdateError: LocalizedError, Equatable {
    case unofficialBuild, badResponse(Int), missingAsset, untrustedURL, tooLarge
    case mountFailed, appMissing, signature, versionMismatch

    var errorDescription: String? {
        switch self {
        case .unofficialBuild: "Updates need the official signed build."
        case .badResponse(let code): "Couldn't check for updates (GitHub returned \(code))."
        case .missingAsset: "The latest release has no PandaDive.dmg yet."
        case .untrustedURL: "The update download address isn't a GitHub HTTPS address."
        case .tooLarge: "The update download is too large."
        case .mountFailed: "Couldn't open the downloaded update."
        case .appMissing: "The downloaded update doesn't contain PandaDive."
        case .signature: "The update isn't signed by the PandaDive developer, so it wasn't installed."
        case .versionMismatch: "The update's version doesn't match its release."
        }
    }
}

struct AvailableUpdate: Equatable {
    let version: SemVer
    let url: URL
    static func == (a: Self, b: Self) -> Bool { a.version == b.version && a.url == b.url }
}

/// Everything with side effects, so tests run without network, disks images or signing.
struct UpdaterEnvironment {
    var currentVersion: String
    var bundleID: String
    var installedApp: URL
    /// The running app's designated requirement. Throws for ad-hoc or team-less builds.
    var requirement: () throws -> SecRequirement
    var fetch: (URL) async throws -> Data
    var download: (URL) async throws -> URL
    /// Mounts the DMG and copies PandaDive.app into the directory; returns the copied app.
    var stage: (_ dmg: URL, _ into: URL) async throws -> URL
    var verify: (_ app: URL, SecRequirement) throws -> Void
    /// Swaps the installed bundle and relaunches. Does not return in the real app.
    var install: @MainActor (_ staged: URL, _ installed: URL) throws -> Void
    var sleep: (Duration) async throws -> Void
    var canWrite: (URL) -> Bool
}

@MainActor
final class Updater: ObservableObject {
    nonisolated static let autoKey = "autoInstallUpdates"
    nonisolated static let assetName = "PandaDive.dmg"
    nonisolated static let maxBytes = 200 * 1024 * 1024
    static let firstCheck = Duration.seconds(60)
    static let interval = Duration.seconds(6 * 3600)
    static let idleRetry = Duration.seconds(60)

    @Published private(set) var status: String
    @Published private(set) var checking = false
    @Published var autoInstall: Bool { didSet { defaults.set(autoInstall, forKey: Self.autoKey) } }
    let enabled: Bool
    /// Install only when this says nothing is in progress. The argument is true when the user asked.
    var isIdle: (_ userAsked: Bool) -> Bool = { _ in true }
    private(set) var pending: (app: URL, version: SemVer)?

    private let env: UpdaterEnvironment
    private let defaults: UserDefaults
    private let api: URL?
    private let requirement: SecRequirement?
    private var userAsked = false
    private var loop: Task<Void, Never>?

    init(repo: String?, defaults: UserDefaults = .standard, environment: UpdaterEnvironment) {
        env = environment
        self.defaults = defaults
        autoInstall = defaults.object(forKey: Self.autoKey) as? Bool ?? true
        api = repo.flatMap(Self.apiURL)
        do {
            requirement = try environment.requirement()
        } catch {
            NSLog("PandaDive updater disabled: %@", "\(error)")
            requirement = nil
        }
        enabled = requirement != nil && api != nil
        status = enabled ? "PandaDive \(environment.currentVersion)" : UpdateError.unofficialBuild.errorDescription!
    }

    nonisolated static func apiURL(_ repo: String) -> URL? {
        let parts = repo.split(separator: "/")
        let safe = parts.count == 2 && parts.allSatisfy {
            $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }
        return safe ? URL(string: "https://api.github.com/repos/\(repo)/releases/latest") : nil
    }

    nonisolated static func allowed(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host()?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }

    /// The newer release in a GitHub "latest release" payload, or nil when there's nothing newer.
    nonisolated static func parse(_ data: Data, current: String) throws -> AvailableUpdate? {
        struct Asset: Decodable { let name: String; let browser_download_url: String; let size: Int? }
        struct Release: Decodable {
            let tag_name: String; let draft: Bool?; let prerelease: Bool?; let assets: [Asset]
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard release.draft != true, release.prerelease != true,
              let version = SemVer(release.tag_name), release.tag_name.hasPrefix("v"),
              let installed = SemVer(current), version > installed else { return nil }
        guard let asset = release.assets.first(where: { $0.name == assetName }) else { throw UpdateError.missingAsset }
        guard (asset.size ?? 0) <= maxBytes else { throw UpdateError.tooLarge }
        let url = URL(string: asset.browser_download_url)
        guard let url, allowed(url) else { throw UpdateError.untrustedURL }
        return AvailableUpdate(version: version, url: url)
    }

    func start() {
        guard enabled, loop == nil else { return }
        loop = Task { [weak self] in await self?.runSchedule() }
    }

    /// First check after a minute, then every 6 h. A deferred install retries every minute.
    func runSchedule() async {
        var wait = Self.firstCheck
        while !Task.isCancelled {
            do { try await env.sleep(wait) } catch { return }
            if pending != nil {
                installIfIdle()
                wait = Self.idleRetry
                continue
            }
            if autoInstall {
                userAsked = false
                await check()
            }
            wait = pending == nil ? Self.interval : Self.idleRetry
        }
    }

    func checkNow() {
        userAsked = true
        Task { await check() }
    }

    func check() async {
        guard enabled, let api, let requirement, !checking else { return }
        if pending != nil { installIfIdle(); return }
        checking = true
        defer { checking = false }
        var staging: URL?
        do {
            guard let update = try Self.parse(try await env.fetch(api), current: env.currentVersion) else {
                status = "Up to date · \(env.currentVersion)"
                return
            }
            let folder = env.installedApp.deletingLastPathComponent()
            guard env.canWrite(folder) else {
                status = "PandaDive \(update.version) is available. Move PandaDive to Applications to update."
                return
            }
            status = "Downloading \(update.version)…"
            let dmg = try await env.download(update.url)
            defer { try? FileManager.default.removeItem(at: dmg.deletingLastPathComponent()) }
            let dir = folder.appendingPathComponent(".PandaDive-update-\(UUID().uuidString)")
            staging = dir
            let app = try await env.stage(dmg, dir)
            try env.verify(app, requirement)
            try Self.checkBundle(app, version: update.version, bundleID: env.bundleID)
            pending = (app, update.version)
            staging = nil
            installIfIdle()
        } catch {
            NSLog("PandaDive update failed: %@", "\(error)")
            status = (error as? UpdateError)?.errorDescription
                ?? (error is DecodingError ? "Couldn't read the release information." : "Couldn't check for updates. \(error.localizedDescription)")
            if let staging { try? FileManager.default.removeItem(at: staging) }
        }
    }

    nonisolated static func checkBundle(_ app: URL, version: SemVer, bundleID: String) throws {
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let short = info?["CFBundleShortVersionString"] as? String, SemVer(short) == version,
              info?["CFBundleIdentifier"] as? String == bundleID else { throw UpdateError.versionMismatch }
    }

    /// Call when activity changes; installs a verified update once nothing is in progress.
    func installIfIdle() {
        guard let pending else { return }
        guard isIdle(userAsked) else {
            status = "PandaDive \(pending.version) will install when PandaDive is idle."
            return
        }
        status = "Installing \(pending.version)…"
        do {
            try env.install(pending.app, env.installedApp)
        } catch {
            NSLog("PandaDive update install failed: %@", "\(error)")
            status = "Couldn't install the update. \(error.localizedDescription)"
            try? FileManager.default.removeItem(at: pending.app.deletingLastPathComponent())
            self.pending = nil
        }
    }
}

// MARK: - Real environment

enum CodeSigning {
    static func staticCode(_ url: URL) throws -> SecStaticCode {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError.signature
        }
        return code
    }

    static func runningCode() throws -> SecStaticCode {
        var running: SecCode?
        var code: SecStaticCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code else { throw UpdateError.unofficialBuild }
        return code
    }

    /// The designated requirement, only for code signed with a real team identity.
    static func officialRequirement(_ code: SecStaticCode) throws -> SecRequirement {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { throw UpdateError.unofficialBuild }
        let flags = (dict[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let team = dict[kSecCodeInfoTeamIdentifier as String] as? String
        guard flags & SecCodeSignatureFlags.adhoc.rawValue == 0, team?.isEmpty == false else { throw UpdateError.unofficialBuild }
        return try requirement(code)
    }

    static func requirement(_ code: SecStaticCode) throws -> SecRequirement {
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else {
            throw UpdateError.unofficialBuild
        }
        return requirement
    }

    static func verify(_ app: URL, against requirement: SecRequirement) throws {
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(try staticCode(app), flags, requirement) == errSecSuccess else {
            throw UpdateError.signature
        }
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Updater.allowed(request.url) ? request : nil
    }
}

extension UpdaterEnvironment {
    static func live(bundle: Bundle = .main) -> UpdaterEnvironment {
        UpdaterEnvironment(
            currentVersion: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0",
            bundleID: bundle.bundleIdentifier ?? "",
            installedApp: bundle.bundleURL,
            requirement: { try CodeSigning.officialRequirement(try CodeSigning.runningCode()) },
            fetch: fetchRelease, download: download, stage: stageFromDMG,
            verify: { try CodeSigning.verify($0, against: $1) },
            install: replaceAndRelaunch,
            sleep: { try await Task.sleep(for: $0) },
            canWrite: { FileManager.default.isWritableFile(atPath: $0.path) })
    }

    private static func request(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("PandaDive-Updater", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func fetchRelease(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(url, accept: "application/vnd.github+json"),
                                                                delegate: RedirectGuard())
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw UpdateError.badResponse(code) }
        return data
    }

    static func download(_ url: URL) async throws -> URL {
        guard Updater.allowed(url) else { throw UpdateError.untrustedURL }
        let (temp, response) = try await URLSession.shared.download(for: request(url, accept: "application/octet-stream"),
                                                                    delegate: RedirectGuard())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent(Updater.assetName)
        try FileManager.default.moveItem(at: temp, to: file)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? .max
        guard code == 200, size <= Updater.maxBytes else {
            try? FileManager.default.removeItem(at: dir)
            throw code == 200 ? UpdateError.tooLarge : UpdateError.badResponse(code)
        }
        return file
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func stageFromDMG(_ dmg: URL, into dir: URL) async throws -> URL {
        try await Task.detached {
            let mount = FileManager.default.temporaryDirectory.appendingPathComponent("pandadive-mount-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: mount) }
            guard try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen",
                                                "-mountpoint", mount.path, dmg.path]) == 0 else { throw UpdateError.mountFailed }
            defer {
                var detached = false
                for _ in 0..<3 where !detached {
                    detached = (try? run("/usr/bin/hdiutil", ["detach", mount.path])) == 0
                    if !detached { usleep(1_000_000) }
                }
                if !detached { _ = try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
            }
            let source = mount.appendingPathComponent("PandaDive.app")
            guard FileManager.default.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path) else {
                throw UpdateError.appMissing
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let app = dir.appendingPathComponent("PandaDive.app")
            guard try run("/usr/bin/ditto", [source.path, app.path]) == 0 else { throw UpdateError.appMissing }
            return app
        }.value
    }

    @MainActor
    static func replaceAndRelaunch(staged: URL, installed: URL) throws {
        _ = try FileManager.default.replaceItemAt(installed, withItemAt: staged)
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        // Wait for this process to exit so the new copy can register the shortcut, then open it.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -n \"$2\"",
                              "sh", String(ProcessInfo.processInfo.processIdentifier), installed.path]
        try relaunch.run()
        NSApp.terminate(nil)
    }
}
