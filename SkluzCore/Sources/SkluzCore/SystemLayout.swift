import Foundation
import Darwin

/// Owner expected on the daemon files: root in production, the current user
/// only for the development mode and tests.
public struct FileOwnership: Hashable, Sendable {
    public var uid: uid_t
    public var gid: gid_t

    public init(uid: uid_t, gid: gid_t) {
        self.uid = uid
        self.gid = gid
    }

    public static let root = FileOwnership(uid: 0, gid: 0)
    public static var current: FileOwnership { FileOwnership(uid: getuid(), gid: getgid()) }
}

/// A daemon file that cannot be trusted. The daemon then starts no tunnel and
/// reports the problem; it never repairs permissions itself (they may reveal
/// tampering or a leaked key).
public struct SystemLayoutProblem: Error, Equatable, Sendable, BilingualError {
    public enum Issue: Equatable, Sendable {
        case symbolicLink
        case wrongType(expectedDirectory: Bool)
        case wrongOwner(uid: uid_t)
        case tooPermissive(mode: mode_t, expected: mode_t)
        case ioError(BilingualText)
    }

    public let path: String
    public let issue: Issue

    public var text: BilingualText {
        switch issue {
        case .symbolicLink:
            BilingualText(french: "« \(path) » est un lien symbolique, refusé — corriger avec : sudo rm \"\(path)\"",
                          english: "“\(path)” is a symbolic link, refused — fix with: sudo rm \"\(path)\"")
        case .wrongType(let expectedDirectory):
            BilingualText(french: "« \(path) » devrait être un \(expectedDirectory ? "dossier" : "fichier").",
                          english: "“\(path)” should be a \(expectedDirectory ? "folder" : "file").")
        case .wrongOwner(let uid):
            BilingualText(french: "« \(path) » appartient à l'UID \(uid) au lieu de root — corriger avec : sudo chown root:wheel \"\(path)\"",
                          english: "“\(path)” belongs to UID \(uid) instead of root — fix with: sudo chown root:wheel \"\(path)\"")
        case .tooPermissive(let mode, let expected):
            BilingualText(
                french: "« \(path) » est en \(Self.octal(mode)) (attendu \(Self.octal(expected))) — corriger avec : "
                    + "sudo chmod \(Self.octal(expected)) \"\(path)\"",
                english: "“\(path)” has mode \(Self.octal(mode)) (expected \(Self.octal(expected))) — fix with: "
                    + "sudo chmod \(Self.octal(expected)) \"\(path)\"")
        case .ioError(let detail):
            BilingualText(french: "« \(path) » est inaccessible : \(detail.french)",
                          english: "“\(path)” cannot be accessed: \(detail.english)")
        }
    }

    private static func octal(_ mode: mode_t) -> String {
        String(mode & 0o777, radix: 8)
    }
}

/// Creates the missing daemon files and checks the existing ones
/// (`PLAN_SKLUZD.md` phase 2, security constraint 7).
public enum SystemLayout {
    private struct Element {
        let url: URL
        let isDirectory: Bool
        /// Mode used on creation, and suggested in fix commands.
        let mode: mode_t
        /// Permission bits that must never be set.
        let forbidden: mode_t
        let initialContents: Data
    }

    static let emptyTunnelsFile = Data("{\n  \"tunnels\" : [\n\n  ],\n  \"version\" : \(TunnelStore.currentVersion)\n}\n".utf8)

    private static func elements(_ paths: SystemPaths) -> [Element] {
        [
            Element(url: paths.baseDirectory, isDirectory: true, mode: 0o755, forbidden: 0o022, initialContents: Data()),
            Element(url: paths.keysDirectory, isDirectory: true, mode: 0o700, forbidden: 0o077, initialContents: Data()),
            Element(url: paths.tunnelsFile, isDirectory: false, mode: 0o600, forbidden: 0o077, initialContents: emptyTunnelsFile),
            Element(url: paths.knownHostsFile, isDirectory: false, mode: 0o644, forbidden: 0o022, initialContents: Data())
        ]
    }

    /// Creates what is missing, then verifies everything, keys included.
    public static func prepare(_ paths: SystemPaths, ownership: FileOwnership) throws {
        for element in elements(paths) {
            try createIfMissing(element, ownership: ownership)
            try verify(path: element.url.path(percentEncoded: false), isDirectory: element.isDirectory,
                       mode: element.mode, forbidden: element.forbidden, ownership: ownership)
        }
        let keysPath = paths.keysDirectory.path(percentEncoded: false)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: keysPath).sorted()
        } catch {
            throw SystemLayoutProblem(path: keysPath, issue: .ioError(BilingualText(describing: error)))
        }
        for name in names {
            // Public halves may be world-readable; private keys never.
            let isPublic = name.hasSuffix(".pub")
            try verify(path: paths.keyFile(named: name).path(percentEncoded: false), isDirectory: false,
                       mode: isPublic ? 0o644 : 0o600, forbidden: isPublic ? 0o022 : 0o077,
                       ownership: ownership)
        }
    }

    /// Prepares the layout and reads the tunnels file. Synchronous, so that a
    /// read-modify-write by the daemon actor cannot interleave with another.
    public static func loadTunnels(_ paths: SystemPaths, ownership: FileOwnership) throws -> [TunnelConfig] {
        try prepare(paths, ownership: ownership)
        let path = paths.tunnelsFile.path(percentEncoded: false)
        do {
            return try TunnelStore.decodeCurrent(Data(contentsOf: paths.tunnelsFile))
        } catch let problem as SystemLayoutProblem {
            throw problem
        } catch {
            throw SystemLayoutProblem(path: path, issue: .ioError(BilingualText(describing: error)))
        }
    }

    /// Atomically replaces the tunnels file, kept 600.
    public static func saveTunnels(_ tunnels: [TunnelConfig], _ paths: SystemPaths,
                                   ownership: FileOwnership) throws {
        try writeFile(TunnelStore.encode(tunnels), to: paths.tunnelsFile, mode: 0o600, ownership: ownership)
    }

    /// Atomically replaces `url`. `Data.write(.atomic)` would create the new
    /// file with the umask (644): the temporary file is created with `mode`
    /// and owned like the daemon files before the rename, which also replaces
    /// a symlink instead of writing through it.
    public static func writeFile(_ data: Data, to url: URL, mode: mode_t, ownership: FileOwnership) throws {
        let path = url.path(percentEncoded: false)
        let temporary = path + ".tmp-\(UUID().uuidString)"
        let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw problem(temporary) }
        var renamed = false
        defer {
            if !renamed { unlink(temporary) }
        }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = written == data.count && fsync(fd) == 0
        close(fd)
        guard synced, chmod(temporary, mode) == 0,
              lchown(temporary, ownership.uid, ownership.gid) == 0 else {
            throw problem(temporary)
        }
        guard rename(temporary, path) == 0 else { throw problem(path) }
        renamed = true
    }

    private static func createIfMissing(_ element: Element, ownership: FileOwnership) throws {
        let path = element.url.path(percentEncoded: false)
        var info = stat()
        if lstat(path, &info) == 0 { return }
        guard errno == ENOENT else { throw problem(path) }

        if element.isDirectory {
            guard mkdir(path, element.mode) == 0 else { throw problem(path) }
        } else {
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, element.mode)
            guard fd >= 0 else { throw problem(path) }
            defer { close(fd) }
            let written = element.initialContents.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard written == element.initialContents.count else { throw problem(path) }
        }
        // mkdir/open honor the umask, and new entries inherit the parent's
        // group (admin under /Library): set both explicitly.
        guard chmod(path, element.mode) == 0, lchown(path, ownership.uid, ownership.gid) == 0 else {
            throw problem(path)
        }
    }

    private static func verify(path: String, isDirectory: Bool, mode: mode_t, forbidden: mode_t,
                               ownership: FileOwnership) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw problem(path) }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            throw SystemLayoutProblem(path: path, issue: .symbolicLink)
        }
        guard type == (isDirectory ? S_IFDIR : S_IFREG) else {
            throw SystemLayoutProblem(path: path, issue: .wrongType(expectedDirectory: isDirectory))
        }
        guard info.st_uid == ownership.uid else {
            throw SystemLayoutProblem(path: path, issue: .wrongOwner(uid: info.st_uid))
        }
        guard info.st_mode & forbidden == 0 else {
            throw SystemLayoutProblem(path: path, issue: .tooPermissive(mode: info.st_mode & 0o777, expected: mode))
        }
    }

    /// Wraps the current `errno`; call right after the failing syscall.
    private static func problem(_ path: String) -> SystemLayoutProblem {
        let code = errno
        return SystemLayoutProblem(path: path, issue: .ioError(BilingualText(String(cString: strerror(code)))))
    }
}
