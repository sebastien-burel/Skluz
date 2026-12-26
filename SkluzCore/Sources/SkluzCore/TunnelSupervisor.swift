import Foundation
import Darwin
import Network

/// Runs and watches the ssh processes of tunnels: start/stop, stderr capture,
/// restart per `RestartPolicy`, reaction to network changes (System mode).
public actor TunnelSupervisor {
    /// Side effects the supervisor depends on, injectable for tests.
    public struct Environment: Sendable {
        /// Always `/usr/bin/ssh` in production (`.live`). Overridden only by
        /// tests, which run a fake ssh script.
        public var sshExecutable: URL
        /// Put before the ssh arguments; empty in production. Tests run
        /// `/bin/sh <script>`: launching a freshly written script directly
        /// can leave it suspended in macOS's launch assessment.
        public var leadingArguments: [String]
        public var systemPaths: SystemPaths
        public var now: @Sendable () -> Date
        public var sleep: @Sendable (Duration) async throws -> Void
        /// Uniform value in `0..<1`, used for the System-mode jitter.
        public var random: @Sendable () -> Double

        public init(
            sshExecutable: URL,
            leadingArguments: [String] = [],
            systemPaths: SystemPaths,
            now: @escaping @Sendable () -> Date,
            sleep: @escaping @Sendable (Duration) async throws -> Void,
            random: @escaping @Sendable () -> Double
        ) {
            self.sshExecutable = sshExecutable
            self.leadingArguments = leadingArguments
            self.systemPaths = systemPaths
            self.now = now
            self.sleep = sleep
            self.random = random
        }

        public static let live = Environment(
            sshExecutable: URL(fileURLWithPath: SSHCommandBuilder.sshPath),
            systemPaths: .standard,
            now: { Date() },
            sleep: { try await Task.sleep(for: $0) },
            random: { Double.random(in: 0..<1) }
        )
    }

    public struct StateChange: Sendable {
        public let id: UUID
        public let state: TunnelState
    }

    /// Un tunnel actif : soit un process que nous avons lancé (`process != nil`),
    /// soit un process ssh adopté après un crash de Skluz (`process == nil`,
    /// surveillé par polling via `monitor`).
    private struct RunningEntry {
        let pid: Int32
        let process: Process?
        let stderrPipe: Pipe?
        let stderr: StderrCapture?
        let stdoutPipe: Pipe?
        let startedAt: Date
        var monitor: Task<Void, Never>?

        var isAlive: Bool { process?.isRunning ?? TunnelSupervisor.isAlive(pid) }
    }

    private var running: [UUID: RunningEntry] = [:]
    private var tunnelsById: [UUID: TunnelConfig] = [:]
    private var userStoppedIds: Set<UUID> = []
    /// Tunnels killed on purpose to be respawned at once (network change).
    private var immediateRestartIds: Set<UUID> = []
    /// Tunnels that `restart` is stopping, to start them again.
    private var restartingIds: Set<UUID> = []
    /// Why the last run of each tunnel ended, kept across reconnections.
    private var lastFailures: [UUID: BilingualText] = [:]
    private var reconnectAttempts: [UUID: Int] = [:]
    private var reconnectTasks: [UUID: Task<Void, Never>] = [:]
    private var networkTask: Task<Void, Never>?
    public private(set) var states: [UUID: TunnelState] = [:]

    private let environment: Environment
    private let logStore: LogStore?
    private let pidStore: RuntimePIDStore?

    public nonisolated let stateChanges: AsyncStream<StateChange>
    private nonisolated let continuation: AsyncStream<StateChange>.Continuation

    /// `pidStore` enables orphan adoption; leave it `nil` where ssh children
    /// cannot outlive the process (the daemon) and in tests.
    public init(environment: Environment = .live, logStore: LogStore? = nil, pidStore: RuntimePIDStore? = nil) {
        self.environment = environment
        self.logStore = logStore
        self.pidStore = pidStore
        var c: AsyncStream<StateChange>.Continuation!
        self.stateChanges = AsyncStream { c = $0 }
        self.continuation = c
    }

    deinit {
        continuation.finish()
    }

    // MARK: - Public API

    /// Démarrage manuel : remet à zéro le compteur de reconnexion.
    public func start(_ tunnel: TunnelConfig) {
        cancelReconnect(id: tunnel.id)
        reconnectAttempts[tunnel.id] = 0
        userStoppedIds.remove(tunnel.id)
        spawn(tunnel)
    }

    /// On return ssh has exited and its run is forgotten: a start right after
    /// launches the configuration it is given.
    public func stop(id: UUID) async {
        restartingIds.remove(id)
        await halt(id: id)
    }

    /// Stops a tunnel, if it runs, then starts it with the configuration given.
    /// Stopped by someone else in between, it stays so.
    public func restart(_ tunnel: TunnelConfig) async {
        restartingIds.insert(tunnel.id)
        await halt(id: tunnel.id)
        guard restartingIds.remove(tunnel.id) != nil else { return }
        start(tunnel)
    }

    private func halt(id: UUID) async {
        cancelReconnect(id: id)
        reconnectAttempts[id] = 0
        immediateRestartIds.remove(id)

        guard let entry = running[id] else {
            if case .reconnecting = states[id] {
                userStoppedIds.remove(id)
                emit(.stopped, for: id)
            }
            return
        }

        userStoppedIds.insert(id)
        entry.monitor?.cancel()

        if let process = entry.process {
            if process.isRunning { process.terminate() }
        } else {
            // Process adopté : pas d'objet Process, on signale par PID.
            kill(entry.pid, SIGTERM)
        }
        if await !waitForExit(of: entry, timeout: .seconds(3)) {
            kill(entry.pid, SIGKILL)
            await waitForExit(of: entry, timeout: .seconds(1))
        }

        // Not left to `handleTermination`, which may come 0.5 s later: until
        // then a start would be ignored, and the old configuration relaunched.
        guard retire(id: id, pid: entry.pid) != nil else { return }
        userStoppedIds.remove(id)
        emit(.stopped, for: id)
    }

    /// Whether the ssh of `entry` exited before `timeout`.
    @discardableResult
    private func waitForExit(of entry: RunningEntry, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while entry.isAlive {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    public func stopAll() async {
        for id in reconnectTasks.keys {
            cancelReconnect(id: id)
        }
        immediateRestartIds.removeAll()
        restartingIds.removeAll()

        let snapshot = running
        guard !snapshot.isEmpty else { return }

        for (id, entry) in snapshot {
            userStoppedIds.insert(id)
            entry.monitor?.cancel()
        }
        for entry in snapshot.values {
            if let process = entry.process {
                if process.isRunning { process.terminate() }
            } else {
                kill(entry.pid, SIGTERM)
            }
        }

        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && snapshot.values.contains(where: { Self.isAlive($0.pid) }) {
            try? await Task.sleep(for: .milliseconds(50))
        }

        for entry in snapshot.values where Self.isAlive(entry.pid) {
            kill(entry.pid, SIGKILL)
        }

        for id in snapshot.keys where running[id]?.process == nil {
            running.removeValue(forKey: id)
        }
        writeRegistry()
    }

    /// À appeler au démarrage : réadopte les ssh orphelins survivant à un
    /// crash/SIGKILL de Skluz, en validant le PID contre la liste connue.
    /// Children get their own process group, so neither the app's exit nor
    /// launchd's cleanup of the daemon kills them.
    @discardableResult
    public func adoptOrphans(among tunnels: [TunnelConfig]) -> [UUID] {
        guard let registry = pidStore?.load(), !registry.isEmpty else { return [] }

        var adopted: [UUID] = []
        for (id, pid) in registry {
            guard running[id] == nil,
                  let tunnel = tunnels.first(where: { $0.id == id }),
                  Self.isAlive(pid),
                  // Exactly the binary we launch (/usr/bin/ssh in production),
                  // not any process whose path merely ends in "ssh".
                  Self.executablePath(pid: pid) == Self.canonicalPath(environment.sshExecutable),
                  // A recycled PID may belong to someone else's ssh: never
                  // adopt (and later kill) it, above all as root.
                  Self.ownerUID(pid: pid) == getuid() else {
                continue
            }
            adopted.append(id)
            tunnelsById[id] = tunnel
            let monitor = makeAdoptedMonitor(id: id, pid: pid)
            running[id] = RunningEntry(pid: pid, process: nil, stderrPipe: nil, stderr: nil, stdoutPipe: nil,
                                       startedAt: environment.now(), monitor: monitor)
            emit(.running(pid: pid, since: environment.now()), for: id)
        }
        writeRegistry()
        return adopted
    }

    /// À appeler au démarrage, après `adoptOrphans` : lance les tunnels marqués
    /// « Démarrer au lancement » qui ne tournent pas déjà.
    public func startAutoStartTunnels(among tunnels: [TunnelConfig]) {
        for tunnel in Self.autoStartCandidates(among: tunnels, alreadyRunning: Set(running.keys)) {
            start(tunnel)
        }
    }

    /// Tunnels à démarrer au lancement : `autoStart` et activés, en excluant
    /// ceux déjà actifs (un orphelin réadopté occupe déjà son port local).
    public static func autoStartCandidates(among tunnels: [TunnelConfig], alreadyRunning: Set<UUID>) -> [TunnelConfig] {
        tunnels.filter { $0.autoStart && $0.enabled && !alreadyRunning.contains($0.id) }
    }

    /// Reacts to network changes for System-mode tunnels (the daemon passes
    /// `NetworkMonitor.events()`; the Session app does not watch the network).
    /// Why the last run of `id` ended, if it failed. A System-mode tunnel never
    /// reaches `.failed`: this is where its ssh errors surface.
    public func lastFailure(for id: UUID) -> BilingualText? {
        lastFailures[id]
    }

    /// Latest forwarded connection the server refused during the current run
    /// (`channel N: open failed: …`): ssh keeps running, so the tunnel looks
    /// up while carrying nothing.
    public func forwardFailure(for id: UUID) -> (line: String, at: Date)? {
        running[id]?.stderr?.lastForwardFailure
    }

    /// `tunnel` as its user has to understand it: a refused host key looks like
    /// any reconnection, and ssh runs before it is connected, or while the
    /// server refuses all it carries.
    public func status(of tunnel: TunnelConfig, state: TunnelState?, lastError: BilingualText?,
                       reconnections: Int) async -> TunnelStatus {
        var status = TunnelStatus(tunnel: tunnel, state: state, lastError: lastError, reconnections: reconnections)
        // The user has to trust (or investigate) the server key.
        if status.phase == .reconnecting || status.phase == .failed,
           lastError?.english.contains("Host key verification failed") == true,
           let issue = HostKeys.failure(inLog: await logStore?.lines(for: tunnel.id, last: 30) ?? []) {
            status.phase = issue
        }
        // Past errors of a tunnel that is up again would only mislead;
        // `reconnections` still tells it flapped.
        if status.phase == .up { status.lastError = nil }
        // Refused forwards are what matters then, from the start: ssh may well
        // be connected before it is said to be up.
        if status.phase == .up || status.phase == .starting {
            if let address = tunnel.localAddress, let pid = running[tunnel.id]?.pid {
                status.listening = Self.isListening(pid: pid, address: address, port: tunnel.localPort)
            }
            // A SOCKS proxy has no destination of its own: what one of its
            // clients is refused says nothing of the tunnel.
            if tunnel.type == .localForward {
                // Unknown for an adopted ssh, whose errors nobody reads.
                status.forwardErrors = running[tunnel.id]?.stderr?.forwardFailures
                if let refusal = forwardFailure(for: tunnel.id), Date().timeIntervalSince(refusal.at) < ForwardFailure.window {
                    status.forwardError = ForwardFailure.message(
                        for: refusal.line, remoteHost: tunnel.remoteHost ?? "localhost",
                        remotePort: tunnel.remotePort ?? tunnel.localPort)
                }
            }
        }
        return status
    }

    public func watchNetwork(_ events: AsyncStream<NetworkEvent>) {
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            for await event in events {
                await self?.handleNetwork(event)
            }
        }
    }

    // MARK: - Process lifecycle

    private func spawn(_ tunnel: TunnelConfig) {
        guard running[tunnel.id] == nil else { return }
        tunnelsById[tunnel.id] = tunnel

        let arguments: [String]
        do {
            arguments = try SSHCommandBuilder.arguments(for: tunnel, paths: environment.systemPaths)
        } catch {
            emit(.failed(reason: BilingualText(describing: error), at: environment.now()), for: tunnel.id)
            return
        }
        emit(.starting, for: tunnel.id)

        let process = Process()
        process.executableURL = environment.sshExecutable
        process.arguments = environment.leadingArguments + arguments

        // ssh never needs input (-N, BatchMode); a daemon run from a terminal
        // must not hand it the tty.
        process.standardInput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = stdoutPipe

        let stderr = StderrCapture()
        attachStderrReader(stderrPipe, capture: stderr, tunnelId: tunnel.id)
        attachStdoutDrain(stdoutPipe)

        let tunnelId = tunnel.id
        process.terminationHandler = { [weak self] proc in
            let (pid, code) = (proc.processIdentifier, proc.terminationStatus)
            Task { [weak self] in
                // The exit can be reported before the reader got the last
                // stderr bytes: wait for EOF so the failure reason is complete
                // (bounded, in case another process still holds the pipe).
                await stderr.waitUntilFinished(timeout: .milliseconds(500))
                await self?.handleTermination(id: tunnelId, pid: pid, exitCode: code)
            }
        }

        do {
            try process.run()
            running[tunnel.id] = RunningEntry(
                pid: process.processIdentifier,
                process: process,
                stderrPipe: stderrPipe,
                stderr: stderr,
                stdoutPipe: stdoutPipe,
                startedAt: environment.now(),
                monitor: nil
            )
            writeRegistry()
            let pid = process.processIdentifier
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                await self?.confirmRunning(id: tunnelId, pid: pid)
            }
        } catch {
            emit(.failed(reason: BilingualText(describing: error), at: environment.now()), for: tunnel.id)
        }
    }

    private func confirmRunning(id: UUID, pid: Int32) {
        guard let entry = running[id], entry.pid == pid, entry.isAlive else { return }
        if case .starting = states[id] {
            emit(.running(pid: pid, since: environment.now()), for: id)
        }
    }

    /// Forgets the run of `id` if its ssh is still `pid`: what comes late from
    /// an old ssh must not touch the one launched since.
    private func retire(id: UUID, pid: Int32) -> RunningEntry? {
        guard let entry = running[id], entry.pid == pid else { return nil }
        running.removeValue(forKey: id)
        entry.stderrPipe?.fileHandleForReading.readabilityHandler = nil
        entry.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        writeRegistry()
        return entry
    }

    private func handleTermination(id: UUID, pid: Int32, exitCode: Int32) {
        guard let entry = retire(id: id, pid: pid) else { return }
        let stderrTail = entry.stderr?.lastLine
        finishRun(id: id, startedAt: entry.startedAt, exitCode: exitCode,
                  reason: failureReason(exitCode: exitCode, stderrTail: stderrTail))
    }

    /// Mort détectée par polling pour un process adopté (pas de terminationHandler).
    private func handleAdoptedDeath(id: UUID, pid: Int32) {
        guard let entry = retire(id: id, pid: pid) else { return }
        finishRun(id: id, startedAt: entry.startedAt, exitCode: nil,
                  reason: BilingualText(french: "Connexion perdue (process ssh adopté terminé).",
                                        english: "Connection lost (the adopted ssh process ended)."))
    }

    private func finishRun(id: UUID, startedAt: Date, exitCode: Int32?, reason: BilingualText) {
        if userStoppedIds.remove(id) != nil {
            emit(.stopped, for: id)
            return
        }
        guard let tunnel = tunnelsById[id] else {
            emit(.stopped, for: id)
            return
        }
        if immediateRestartIds.remove(id) != nil {
            reconnectAttempts[id] = 0
            spawn(tunnel)
            return
        }
        // Any exit we did not ask for, even with status 0: ssh exits 0 on
        // SIGTERM, so an external kill would otherwise leave no trace.
        lastFailures[id] = reason
        guard RestartPolicy.shouldRestart(mode: tunnel.mode, autoRestart: tunnel.autoRestart, exitCode: exitCode) else {
            emit(exitCode == 0 ? .stopped : .failed(reason: reason, at: environment.now()), for: id)
            return
        }
        let uptime = environment.now().timeIntervalSince(startedAt)
        let attempt = RestartPolicy.nextAttempt(previous: reconnectAttempts[id] ?? 0, uptime: uptime)
        scheduleReconnect(tunnel: tunnel, attempt: attempt, lastReason: reason)
    }

    private func makeAdoptedMonitor(id: UUID, pid: Int32) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { return }
                if !Self.isAlive(pid) {
                    await self?.handleAdoptedDeath(id: id, pid: pid)
                    return
                }
            }
        }
    }

    // MARK: - Auto-restart

    private func scheduleReconnect(tunnel: TunnelConfig, attempt: Int, lastReason: BilingualText) {
        let id = tunnel.id
        guard let delay = RestartPolicy.delay(forAttempt: attempt, mode: tunnel.mode,
                                              random: environment.random()) else {
            reconnectAttempts[id] = 0
            emit(.failed(
                reason: BilingualText(
                    french: "Reconnexion abandonnée après \(RestartPolicy.sessionSchedule.count) tentatives. "
                        + lastReason.french,
                    english: "Gave up reconnecting after \(RestartPolicy.sessionSchedule.count) attempts. "
                        + lastReason.english),
                at: environment.now()
            ), for: id)
            return
        }

        reconnectAttempts[id] = attempt
        emit(.reconnecting(attempt: attempt), for: id)

        let sleep = environment.sleep
        reconnectTasks[id] = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            if Task.isCancelled { return }
            await self?.performReconnect(id: id)
        }
    }

    private func performReconnect(id: UUID) {
        reconnectTasks[id] = nil
        guard !userStoppedIds.contains(id) else { return }
        guard case .reconnecting = states[id] else { return }
        guard let tunnel = tunnelsById[id] else { return }
        spawn(tunnel)
    }

    private func cancelReconnect(id: UUID) {
        reconnectTasks[id]?.cancel()
        reconnectTasks[id] = nil
    }

    // MARK: - Network (System mode)

    private func handleNetwork(_ event: NetworkEvent) {
        switch event {
        case .available:
            // Back online: retry now instead of waiting out a long backoff.
            for id in Array(reconnectTasks.keys) {
                guard let tunnel = tunnelsById[id], tunnel.mode == .system else { continue }
                cancelReconnect(id: id)
                reconnectAttempts[id] = 0
                spawn(tunnel)
            }
        case .interfacesChanged:
            // The TCP connections are likely dead but ssh would only notice
            // after ServerAlive (45 s): restart the running tunnels now.
            for (id, entry) in running {
                guard tunnelsById[id]?.mode == .system else { continue }
                immediateRestartIds.insert(id)
                if let process = entry.process {
                    if process.isRunning { process.terminate() }
                } else {
                    kill(entry.pid, SIGTERM)
                }
            }
        case .lost:
            break
        }
    }

    // MARK: - Helpers

    private func writeRegistry() {
        guard let pidStore else { return }
        var map: [UUID: Int32] = [:]
        for (id, entry) in running {
            map[id] = entry.pid
        }
        pidStore.save(map)
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// `realpath`, comparable with `proc_pidpath` (Foundation's
    /// `resolvingSymlinksInPath` strips `/private`, `proc_pidpath` keeps it).
    static func canonicalPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func ownerUID(pid: Int32) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(MAXPATHLEN))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Whether `pid` takes connections on a port of this Mac; `nil` if the
    /// system does not tell.
    static func isListening(pid: Int32, address: String, port: Int) -> Bool? {
        guard let wanted = IPv4Address(address)?.rawValue ?? IPv6Address(address)?.rawValue else { return nil }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
        let filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, size)
        guard filled > 0 else { return nil }
        return descriptors.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.stride).contains { descriptor in
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET,
                  proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP else { return false }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN,
                  Int(UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).byteSwapped) == port else { return false }
            let held = Int32(tcp.tcpsi_ini.insi_vflag) & INI_IPV4 != 0
                ? withUnsafeBytes(of: tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4) { Data($0) }
                : withUnsafeBytes(of: tcp.tcpsi_ini.insi_laddr.ina_6) { Data($0) }
            // All zeros: every address of the family.
            return held == wanted || held == Data(count: wanted.count)
        }
    }

    private func failureReason(exitCode: Int32, stderrTail: String?) -> BilingualText {
        if let tail = stderrTail, !tail.isEmpty {
            return BilingualText(tail)
        }
        if exitCode == 255 {
            return BilingualText(
                french: "ssh a échoué (code 255) — port local occupé, hôte inaccessible ou clé refusée.",
                english: "ssh failed (code 255) — local port in use, host unreachable or key refused.")
        }
        if exitCode == 0 {
            return BilingualText(
                french: "ssh s'est arrêté sans erreur (code 0) — processus tué ou connexion fermée par le serveur.",
                english: "ssh stopped without an error (code 0) — process killed or connection closed by the server.")
        }
        return BilingualText(french: "ssh a quitté (code \(exitCode)).", english: "ssh exited (code \(exitCode)).")
    }


    private func emit(_ state: TunnelState, for id: UUID) {
        states[id] = state
        continuation.yield(StateChange(id: id, state: state))
    }

    private func attachStderrReader(_ pipe: Pipe, capture: StderrCapture, tunnelId: UUID) {
        let logStore = self.logStore
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // EOF : sans cette garde, la dispatch source reste « lisible »
            // après fermeture du pipe et le handler boucle à vide (~100 % CPU).
            if data.isEmpty {
                handle.readabilityHandler = nil
                capture.finish()
                return
            }
            // Recorded synchronously, so that the failure reason is complete
            // when the exit is handled; only the log copy is asynchronous.
            let lines = capture.absorb(data)
            if let logStore, !lines.isEmpty {
                Task {
                    for line in lines { await logStore.append(line, for: tunnelId) }
                }
            }
        }
    }

    private func attachStdoutDrain(_ pipe: Pipe) {
        // ssh -N n'écrit pas sur stdout mais on draine pour éviter SIGPIPE.
        // Même garde EOF que pour stderr : un pipe fermé reste signalé lisible
        // indéfiniment, et `availableData` renvoie vide en boucle.
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }
    }
}

/// stderr of one ssh run, written by the pipe reader and read at exit.
final class StderrCapture: @unchecked Sendable {
    /// In Unicode scalars, for each line kept. A server fills its banner as it
    /// likes, and a thousand lines are kept per tunnel.
    static let maxLine = 1000

    private let lock = NSLock()
    private var _lastLine: String?
    private var _lastForwardFailure: (line: String, at: Date)?
    private var _forwardFailures = 0
    private var _isFinished = false

    var lastLine: String? { lock.withLock { _lastLine } }
    var lastForwardFailure: (line: String, at: Date)? { lock.withLock { _lastForwardFailure } }
    var forwardFailures: Int { lock.withLock { _forwardFailures } }

    /// EOF reached: every line ssh wrote has been recorded.
    func finish() {
        lock.withLock { _isFinished = true }
    }

    func waitUntilFinished(timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        while !lock.withLock({ _isFinished }) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Records a chunk and returns its non-empty lines, cut to `maxLine`.
    func absorb(_ data: Data) -> [String] {
        guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return [] }
        let lines = text.split(whereSeparator: \.isNewline).filter { !$0.isEmpty }.map(Self.cut)
        let forwardFailures = lines.filter(ForwardFailure.isForwardFailure)
        lock.withLock {
            if let last = lines.last { _lastLine = last }
            if let last = forwardFailures.last { _lastForwardFailure = (last, Date()) }
            _forwardFailures += forwardFailures.count
        }
        return lines
    }

    private static func cut(_ line: Substring) -> String {
        let scalars = line.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: maxLine, limitedBy: scalars.endIndex),
              end < scalars.endIndex else { return String(line) }
        return String(scalars[..<scalars.index(before: end)]) + "…"
    }
}
