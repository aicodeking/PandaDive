import Foundation

/// Shared by direct calls, scheduled runs and both MCP listeners. Check the
/// kernel's path for each open descriptor, never a normalized input path alone.
struct ToolFilePrivacy: Sendable {
    struct Refusal: LocalizedError {
        var errorDescription: String? { "Denied access to a private or unverifiable file." }
    }

    private let roots: [String]

    init(extra: URL? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths = [home + "/Library/Application Support/PandaDive", home + "/Library/Logs/PandaDive"]
        if let extra { paths.append(extra.path) }
        roots = Array(Set(paths.flatMap { [$0, Self.canonical($0)] }))
    }

    // Foundation strips /private from some paths. Seatbelt needs the actual
    // path, including when the app has not created a directory yet.
    private static func canonical(_ path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != path else { return path }
        return (canonical(parent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
    }

    private func permits(_ path: String) -> Bool {
        let folded = path.lowercased()
        return !path.utf8.contains(0) && !roots.contains { root in
            let base = root.lowercased()
            return folded == base || folded.hasPrefix(base + "/")
        }
    }

    func checkedPath(_ fd: Int32, _ info: stat) throws -> String {
        // A regular inode with multiple names has no unique safe path.
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard info.st_mode & S_IFMT != S_IFREG || info.st_nlink == 1,
              fcntl(fd, F_GETPATH, &bytes) == 0,
              let path = String(validatingCString: bytes), permits(path) else { throw Refusal() }
        return path
    }

    func openFile(_ path: String, flags: Int32 = O_RDONLY) throws -> (FileHandle, stat) {
        guard permits(path) else { throw Refusal() }
        let fd = open(path, flags | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Refusal() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Refusal() }
        _ = try checkedPath(fd, info)
        return (handle, info)
    }

    // Spotlight can return stale paths. Check existing files by descriptor and
    // missing paths against the nearest existing ancestor.
    func visible(_ path: String) -> Bool {
        guard permits(path) else { return false }
        var info = stat()
        if lstat(path, &info) == 0 { return (try? openFile(path, flags: O_EVTONLY)) != nil }
        return errno == ENOENT && permits(Self.canonical(path))
    }

    func text(_ path: String) throws -> String {
        let (handle, info) = try openFile(path)
        defer { try? handle.close() }
        guard info.st_mode & S_IFMT == S_IFREG,
              let text = String(data: try handle.readToEnd() ?? Data(), encoding: .utf8) else { throw Refusal() }
        return text
    }

    /// Pin the destination directory while creating missing parents and while
    /// atomically replacing a leaf. Never truncate a path after checking it.
    func write(_ text: String, to path: String) throws {
        guard permits(path), !path.hasSuffix("/"), !path.isEmpty else { throw Refusal() }
        var parts = path.split(separator: "/").map(String.init)
        guard let leaf = parts.popLast(), leaf != ".", leaf != ".." else { throw Refusal() }
        var fd = open(path.hasPrefix("/") ? "/" : ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Refusal() }
        defer { close(fd) }
        func destination(_ name: String) throws -> String {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Refusal() }
            let parent = try checkedPath(fd, info)
            let target = (parent as NSString).appendingPathComponent(name)
            guard permits(target) else { throw Refusal() }
            return target
        }
        for part in parts {
            _ = try destination(part)
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
            var next = openat(fd, part, flags)
            if next < 0 && errno == ENOENT {
                guard mkdirat(fd, part, 0o755) == 0 else { throw Refusal() }
                next = openat(fd, part, flags | O_NOFOLLOW)
            }
            guard next >= 0 else { throw Refusal() }
            close(fd)
            fd = next
        }
        let target = try destination(leaf)
        guard visible(target) else { throw Refusal() }
        var previous = stat()
        var mode: mode_t = 0o666
        if fstatat(fd, leaf, &previous, AT_SYMLINK_NOFOLLOW) == 0 {
            if previous.st_mode & S_IFMT == S_IFREG {
                guard previous.st_nlink == 1 else { throw Refusal() }
                mode = previous.st_mode & 0o777
            }
        } else if errno != ENOENT { throw Refusal() }
        let tmp = ".pandadive-\(UUID())"
        let out = openat(fd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard out >= 0 else { throw Refusal() }
        defer { unlinkat(fd, tmp, 0) }
        let file = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        try file.write(contentsOf: Data(text.utf8))
        try file.close()
        guard try destination(leaf) == target, renameat(fd, tmp, fd, leaf) == 0 else { throw Refusal() }
    }

    /// Paths go through sandbox parameters, never interpolated profile text.
    /// No unsandboxed fallback if the profile cannot be applied.
    func sandbox(_ command: [String]) -> [String] {
        let filters = roots.indices.map { "(subpath (param \"P\($0)\"))" }.joined(separator: " ")
        let profile = "(version 1)(allow default)(deny file-read* file-write* \(filters))"
        return ["/usr/bin/sandbox-exec", "-p", profile] +
            roots.enumerated().flatMap { ["-D", "P\($0.offset)=\($0.element)"] } + command
    }
}
