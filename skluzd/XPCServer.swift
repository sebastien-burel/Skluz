import Foundation
import Darwin
import SkluzCore

/// Accepts XPC clients signed by the team (`DaemonAPI.clientRequirement`)
/// and hands each connection its own `DaemonService`.
final class XPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener(machServiceName: DaemonAPI.machServiceName)
    private let daemon: Daemon

    /// A release daemon only talks to Developer ID builds; a debug one, run
    /// during development, also accepts Apple Development builds.
    #if DEBUG
    static let developerIDOnly = false
    #else
    static let developerIDOnly = true
    #endif

    init(daemon: Daemon) {
        self.daemon = daemon
        super.init()
        listener.delegate = self
    }

    func start() {
        listener.resume()
        Log.xpc.info("Listening for XPC on \(DaemonAPI.machServiceName).")
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Checked by the system on every message, against the audit token
        // of the peer: a client that fails it is invalidated.
        connection.setCodeSigningRequirement(DaemonAPI.clientRequirement(developerIDOnly: Self.developerIDOnly))
        let uid = connection.effectiveUserIdentifier
        let pid = connection.processIdentifier
        connection.exportedInterface = DaemonAPI.makeInterface()
        connection.exportedObject = DaemonService(daemon: daemon, uid: uid, pid: pid)
        connection.invalidationHandler = {
            Log.xpc.info("Client pid \(pid) disconnected.")
        }
        connection.resume()
        Log.xpc.info("Client pid \(pid) (uid \(uid)) connected.")
        return true
    }
}

/// One per connection: knows who the caller is, to restrict mutations to
/// admins (`PLAN_SKLUZD.md` security constraint 6).
final class DaemonService: NSObject, SkluzDaemonProtocol, @unchecked Sendable {
    private let daemon: Daemon
    private let uid: uid_t
    private let pid: pid_t

    init(daemon: Daemon, uid: uid_t, pid: pid_t) {
        self.daemon = daemon
        self.uid = uid
        self.pid = pid
    }

    func version(reply: @escaping @Sendable (String) -> Void) {
        reply(daemonVersion)
    }

    func listTunnels(reply: @escaping @Sendable (Data?, String?) -> Void) {
        Task {
            do {
                reply(try DaemonAPI.encoder().encode(await daemon.listTunnels()), nil)
            } catch {
                reply(nil, BilingualText(describing: error).wire)
            }
        }
    }

    func status(reply: @escaping @Sendable (Data?, String?) -> Void) {
        Task {
            do {
                reply(try DaemonAPI.encoder().encode(await daemon.status()), nil)
            } catch {
                reply(nil, BilingualText(describing: error).wire)
            }
        }
    }

    func upsertTunnel(_ tunnel: Data, reply: @escaping @Sendable (String?) -> Void) {
        mutate("upsertTunnel", reply: reply) { daemon in
            let config: TunnelConfig
            do {
                config = try DaemonAPI.decoder().decode(TunnelConfig.self, from: tunnel)
            } catch {
                let reason = BilingualText(describing: error)
                throw DaemonError.invalidRequest(BilingualText(
                    french: "Tunnel illisible : \(reason.french)", english: "Unreadable tunnel: \(reason.english)"))
            }
            try await daemon.upsert(config)
        }
    }

    func deleteTunnel(id: String, reply: @escaping @Sendable (String?) -> Void) {
        mutate("deleteTunnel", reply: reply) { daemon in
            try await daemon.delete(id: try Self.parse(id))
        }
    }

    func setEnabled(id: String, enabled: Bool, reply: @escaping @Sendable (String?) -> Void) {
        mutate("setEnabled", reply: reply) { daemon in
            try await daemon.setEnabled(id: try Self.parse(id), enabled)
        }
    }

    // MARK: - Keys and host keys

    func listKeys(reply: @escaping @Sendable (Data?, String?) -> Void) {
        let paths = daemon.paths
        Task {
            Self.answer(reply) { try ManagedKeys.list(paths) }
        }
    }

    func generateKey(name: String, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let (paths, ownership) = (daemon.paths, daemon.ownership)
        adminOnly("generateKey", reply: { reply(nil, $0) }) {
            Self.answer(reply) {
                let key = try ManagedKeys.generate(name: name, comment: "skluzd@\(Self.shortHostName)",
                                                   paths, ownership: ownership)
                Log.config.info("Key “\(name)” generated (\(key.fingerprint)).")
                return key
            }
        }
    }

    func importKey(name: String, privateKey: Data, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let (paths, ownership) = (daemon.paths, daemon.ownership)
        adminOnly("importKey", reply: { reply(nil, $0) }) {
            Self.answer(reply) {
                let key = try ManagedKeys.importKey(name: name, privateKey: privateKey, paths, ownership: ownership)
                Log.config.info("Key “\(name)” imported (\(key.fingerprint)).")
                return key
            }
        }
    }

    /// Admins only, one scan at a time: otherwise any local account could
    /// make root run unbounded ssh-keyscan against hosts of its choice.
    func fetchHostKey(host: String, port: Int, reply: @escaping @Sendable (Data?, String?) -> Void) {
        adminOnly("fetchHostKey", reply: { reply(nil, $0) }) {
            guard Self.scanGate.enter() else {
                reply(nil, BilingualText(
                    french: "Une récupération de clé d'hôte est déjà en cours, réessayez dans quelques secondes.",
                    english: "A host key is already being fetched, try again in a few seconds.").wire)
                return
            }
            defer { Self.scanGate.leave() }
            Self.answer(reply) { try HostKeys.scan(host: host, port: port) }
        }
    }

    func trustHostKey(host: String, port: Int, type: String, key: String,
                      reply: @escaping @Sendable (String?) -> Void) {
        let daemon = self.daemon
        adminOnly("trustHostKey", reply: reply) {
            do {
                try HostKeys.trust(type: type, key: key, host: host, port: port, daemon.paths,
                                   ownership: daemon.ownership)
                let fingerprint = ManagedKeys.fingerprint(ofBlob: key) ?? "?"
                Log.config.info("Host key approved for \(HostKeys.pattern(host: host, port: port)): \(type) \(fingerprint).")
                reply(nil)
                await daemon.retryTunnels(host: host, port: port)
            } catch {
                reply(BilingualText(describing: error).wire)
            }
        }
    }

    // MARK: - Assistants

    func tunnelLogs(id: String, lines: Int, reply: @escaping @Sendable (Data?, String?) -> Void) {
        let daemon = self.daemon
        adminOnly("tunnelLogs", refusal: Self.logRefusal, reply: { reply(nil, $0) }) {
            do {
                let lines = try await daemon.logLines(for: try Self.parse(id), last: lines)
                reply(try DaemonAPI.encoder().encode(lines), nil)
            } catch {
                reply(nil, BilingualText(describing: error).wire)
            }
        }
    }

    func restartTunnel(id: String, reply: @escaping @Sendable (String?) -> Void) {
        mutate("restartTunnel", reply: reply) { daemon in
            try await daemon.restart(id: try Self.parse(id))
        }
    }

    // MARK: - Update and removal

    func restart(reply: @escaping @Sendable (String?) -> Void) {
        adminOnly("restart", reply: reply) {
            Log.supervisor.info("Restart requested (update): the tunnels stay open and will be adopted again.")
            reply(nil)
            // Let the reply leave before exiting; launchd (KeepAlive) then
            // starts the binary now in the app bundle.
            try? await Task.sleep(for: .milliseconds(300))
            exit(0)
        }
    }

    func purgeConfiguration(reply: @escaping @Sendable (String?) -> Void) {
        let daemon = self.daemon
        adminOnly("purgeConfiguration", reply: reply) {
            do {
                try await daemon.purge()
                if let target = try? Self.bundledCommandLineTool(),
                   CommandLineLink.isInstalled(target: target) {
                    try? FileManager.default.removeItem(at: CommandLineLink.standardLink)
                }
                reply(nil)
            } catch {
                reply(BilingualText(describing: error).wire)
            }
        }
    }

    func uninstallApp(purge: Bool, reply: @escaping @Sendable (String?) -> Void) {
        adminOnly("uninstallApp", reply: reply) {
            do {
                let bundle = try Self.bundledCommandLineTool()
                    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                // The script runs as root: only from a bundle nobody else can write.
                if let problem = InstallationCheck.firstProblem(bundle: bundle) { throw problem }
                let script = bundle.appending(path: "Contents/Resources/skluz-uninstall.sh")
                let log = URL(fileURLWithPath: "/Library/Logs/Skluz-uninstall.log")
                if !FileManager.default.fileExists(atPath: log.path) {
                    FileManager.default.createFile(atPath: log.path, contents: nil)
                }
                let output = try FileHandle(forWritingTo: log)
                output.seekToEndOfFile()
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = [script.path(percentEncoded: false)] + (purge ? ["--purge"] : [])
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = output
                // Its own process group: it survives the daemon it stops.
                try process.run()
                Log.config.info("Uninstall started\(purge ? ", configuration included" : "") (pid \(process.processIdentifier)).")
                reply(nil)
            } catch {
                reply(BilingualText(describing: error).wire)
            }
        }
    }

    // MARK: - CLI

    func installCommandLineTool(reply: @escaping @Sendable (String?) -> Void) {
        adminOnly("installCommandLineTool", reply: reply) {
            do {
                let target = try Self.bundledCommandLineTool()
                try CommandLineLink.install(target: target)
                Log.config.info("Command installed: \(CommandLineLink.standardLink.path) → \(target.path)")
                reply(nil)
            } catch {
                reply(BilingualText(describing: error).wire)
            }
        }
    }

    /// Contents/Helpers/skluz of the bundle this daemon runs from.
    private static func bundledCommandLineTool() throws -> URL {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(getpid(), &buffer, UInt32(MAXPATHLEN))
        guard length > 0 else { throw CommandLineLinkError.failed(BilingualText(french: "emplacement du service inconnu",
                                                            english: "unknown location of the service")) }
        let executable = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) },
                                                     as: UTF8.self))
        // …/Skluz.app/Contents/MacOS/skluzd → …/Skluz.app/Contents/Helpers/skluz
        return executable.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Helpers/skluz")
    }

    // MARK: - Helpers

    private static let mutationRefusal = BilingualText(
        french: "Modification réservée aux administrateurs de ce Mac.",
        english: "Only the administrators of this Mac can make changes.")
    private static let logRefusal = BilingualText(
        french: "Journal réservé aux administrateurs de ce Mac.",
        english: "Only the administrators of this Mac can read the log.")

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var busy = false

        func enter() -> Bool {
            lock.withLock {
                guard !busy else { return false }
                busy = true
                return true
            }
        }

        func leave() {
            lock.withLock { busy = false }
        }
    }

    private static let scanGate = Gate()

    private static var shortHostName: String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "mac" }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.split(separator: ".").first.map(String.init) ?? "mac"
    }

    private static func answer(_ reply: @Sendable (Data?, String?) -> Void,
                               _ body: () throws -> some Encodable) {
        do {
            reply(try DaemonAPI.encoder().encode(try body()), nil)
        } catch {
            reply(nil, BilingualText(describing: error).wire)
        }
    }

    /// Runs `body` off the XPC queue if the caller is an admin, otherwise
    /// replies with the refusal.
    private func adminOnly(_ call: String, refusal: BilingualText = mutationRefusal,
                           reply: @escaping @Sendable (String) -> Void, _ body: @escaping @Sendable () async -> Void) {
        guard Self.isAdmin(uid: uid) else {
            Log.xpc.error("\(call) refused: pid \(pid), uid \(uid) is not an administrator.")
            reply(refusal.wire)
            return
        }
        Task { await body() }
    }

    private func mutate(_ call: String, reply: @escaping @Sendable (String?) -> Void,
                        _ body: @escaping @Sendable (Daemon) async throws -> Void) {
        guard Self.isAdmin(uid: uid) else {
            Log.xpc.error("\(call) refused: pid \(pid), uid \(uid) is not an administrator.")
            reply(Self.mutationRefusal.wire)
            return
        }
        let daemon = self.daemon
        let pid = self.pid
        Task {
            do {
                try await body(daemon)
                reply(nil)
            } catch {
                Log.xpc.error("\(call) refused (pid \(pid)): \(BilingualText(describing: error).english)")
                reply(BilingualText(describing: error).wire)
            }
        }
    }

    private static func parse(_ id: String) throws -> UUID {
        guard let uuid = UUID(uuidString: id) else {
            throw DaemonError.invalidRequest(BilingualText(french: "Identifiant invalide : \(id)", english: "Invalid identifier: \(id)"))
        }
        return uuid
    }

    static func isAdmin(uid: uid_t) -> Bool {
        AdminCheck.isAdmin(uid: uid)
    }
}
