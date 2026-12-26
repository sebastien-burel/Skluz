import Foundation
import SkluzCore

let daemonVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
let daemonBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String

enum DaemonError: BilingualError {
    case invalidRequest(BilingualText)
    case notFound(UUID)

    var text: BilingualText {
        switch self {
        case .invalidRequest(let message): message
        case .notFound(let id):
            BilingualText(french: "Aucun tunnel système avec l'identifiant \(id.uuidString).",
                          english: "No System tunnel with the identifier \(id.uuidString).")
        }
    }
}

/// Supervises the enabled System-mode tunnels of the root config.
actor Daemon {
    nonisolated let paths: SystemPaths
    nonisolated let ownership: FileOwnership
    private let supervisor: TunnelSupervisor
    private let logStore = LogStore()
    private var active: [UUID: TunnelConfig] = [:]
    private var configured: [TunnelConfig] = []
    private var reconnections: [UUID: Int] = [:]
    private var hasAdoptedOrphans = false
    /// Why no tunnel runs, when the config was refused.
    private var configProblem: BilingualText?
    private var isChanging = false
    private var turns: [CheckedContinuation<Void, Never>] = []

    init(paths: SystemPaths, ownership: FileOwnership) {
        self.paths = paths
        self.ownership = ownership
        var environment = TunnelSupervisor.Environment.live
        environment.systemPaths = paths
        // ssh children run in their own process group: launchd does not kill
        // them with a crashed daemon. The registry lets the next run adopt
        // them instead of failing on their still-bound ports.
        let pidStore = RuntimePIDStore(url: paths.baseDirectory.appending(path: "runtime.json"))
        self.supervisor = TunnelSupervisor(environment: environment, logStore: logStore, pidStore: pidStore)
    }

    func start() async {
        let changes = supervisor.stateChanges
        Task { [weak self] in
            for await change in changes {
                await self?.log(change)
            }
        }
        await supervisor.watchNetwork(NetworkMonitor.events())
        await reload(reason: "startup")
    }

    /// Initial load, `SIGHUP` and every XPC mutation: applies the config, or
    /// stops everything if it can no longer be trusted.
    func reload(reason: String) async {
        await takeTurn()
        defer { endTurn() }
        let loaded: [TunnelConfig]
        do {
            loaded = try SystemLayout.loadTunnels(paths, ownership: ownership)
        } catch {
            let problem = BilingualText(describing: error)
            configProblem = problem
            configured = []
            Log.config.error("Configuration refused (\(reason)), no tunnel started: \(problem.english)")
            await stopAll()
            return
        }
        configProblem = nil
        configured = loaded

        for tunnel in loaded where tunnel.mode == .session {
            Log.config.error("“\(tunnel.name)” is in Session mode in the system config: ignored.")
        }

        if !hasAdoptedOrphans {
            hasAdoptedOrphans = true
            let candidates = loaded.filter { $0.mode == .system && $0.enabled }
            for id in await supervisor.adoptOrphans(among: candidates) {
                active[id] = candidates.first { $0.id == id }
                Log.supervisor.info("“\(active[id]?.name ?? id.uuidString)”: orphan ssh adopted again.")
            }
        }

        let plan = TunnelReconciler.plan(active: active, configured: loaded)
        for id in plan.toStop {
            await supervisor.stop(id: id)
            active.removeValue(forKey: id)
        }
        for tunnel in plan.toStart {
            active[tunnel.id] = tunnel
            await supervisor.start(tunnel)
        }
        Log.config.info("Configuration loaded (\(reason)): \(active.count) System tunnel(s), "
                        + "\(plan.toStart.count) started, \(plan.toStop.count) stopped.")
    }

    /// `SIGTERM`: stops every ssh child before exiting. The last turn, never
    /// given back: a change that waited would launch ssh again.
    func shutdown() async {
        await takeTurn()
        Log.supervisor.info("Stop requested: closing \(active.count) tunnel(s).")
        await stopAll()
    }

    // MARK: - XPC

    func listTunnels() -> [TunnelConfig] {
        configured.filter { $0.mode == .system }
    }

    func status() async -> DaemonStatus {
        let states = await supervisor.states
        var tunnels: [TunnelStatus] = []
        for tunnel in listTunnels() {
            tunnels.append(await supervisor.status(
                of: tunnel,
                state: active[tunnel.id] == nil ? nil : states[tunnel.id],
                lastError: await supervisor.lastFailure(for: tunnel.id),
                reconnections: reconnections[tunnel.id] ?? 0
            ))
        }
        return DaemonStatus(version: daemonVersion, build: daemonBuild, configProblem: configProblem, tunnels: tunnels)
    }

    /// The latest lines ssh wrote for a tunnel, never more than
    /// `DaemonAPI.maxLogLines`.
    func logLines(for id: UUID, last count: Int) async throws -> [String] {
        guard listTunnels().contains(where: { $0.id == id }) else { throw DaemonError.notFound(id) }
        return await logStore.lines(for: id, last: min(count, DaemonAPI.maxLogLines))
    }

    func upsert(_ tunnel: TunnelConfig) async throws {
        guard tunnel.mode == .system else {
            throw DaemonError.invalidRequest(BilingualText(
                french: "Le service système n'accepte que des tunnels en mode Système.",
                english: "The system service only accepts tunnels in System mode."))
        }
        // Same validation as at launch, before anything is written.
        _ = try SSHCommandBuilder.arguments(for: tunnel, paths: paths)
        try await mutate("“\(tunnel.name)” added or changed") { tunnels in
            if let index = tunnels.firstIndex(where: { $0.id == tunnel.id }) {
                tunnels[index] = tunnel
            } else {
                tunnels.append(tunnel)
            }
        }
    }

    func delete(id: UUID) async throws {
        try await mutate("\(id.uuidString) deleted") { tunnels in
            guard tunnels.contains(where: { $0.id == id }) else { throw DaemonError.notFound(id) }
            tunnels.removeAll { $0.id == id }
        }
    }

    func setEnabled(id: UUID, _ enabled: Bool) async throws {
        try await mutate("\(id.uuidString) \(enabled ? "enabled" : "disabled")") { tunnels in
            guard let index = tunnels.firstIndex(where: { $0.id == id }) else { throw DaemonError.notFound(id) }
            tunnels[index].enabled = enabled
        }
    }

    /// Relaunches a tunnel without touching the config.
    func restart(id: UUID) async throws {
        await takeTurn()
        defer { endTurn() }
        guard let tunnel = active[id] else {
            guard let tunnel = listTunnels().first(where: { $0.id == id }) else { throw DaemonError.notFound(id) }
            throw DaemonError.invalidRequest(BilingualText(
                french: "« \(tunnel.name) » est désactivé : il ne peut pas être relancé.",
                english: "“\(tunnel.name)” is disabled: it cannot be restarted."))
        }
        Log.supervisor.info("“\(tunnel.name)”: restart requested over XPC.")
        await supervisor.restart(tunnel)
    }

    /// Uninstall: no tunnel may outlive the service, then the root files go.
    func purge() async throws {
        await takeTurn()
        defer { endTurn() }
        Log.config.info("Uninstall requested: stopping the tunnels and deleting the configuration.")
        await stopAll()
        configured = []
        hasAdoptedOrphans = true
        do {
            try FileManager.default.removeItem(at: paths.baseDirectory)
        } catch CocoaError.fileNoSuchFile {
            // Already gone.
        }
    }

    /// After a host key was trusted: retry its tunnels now rather than after
    /// their backoff.
    func retryTunnels(host: String, port: Int) async {
        await takeTurn()
        defer { endTurn() }
        let states = await supervisor.states
        for tunnel in active.values where tunnel.host == host && (tunnel.port ?? 22) == port {
            if case .running = states[tunnel.id] { continue }
            Log.supervisor.info("“\(tunnel.name)”: host key approved, trying again.")
            await supervisor.start(tunnel)
        }
    }

    /// Read, change and atomically write the config, without suspension
    /// between the read and the write, then apply it.
    private func mutate(_ what: String, _ change: (inout [TunnelConfig]) throws -> Void) async throws {
        var tunnels = try SystemLayout.loadTunnels(paths, ownership: ownership)
        try change(&tunnels)
        try SystemLayout.saveTunnels(tunnels, paths, ownership: ownership)
        Log.config.info("Configuration changed over XPC: \(what).")
        await reload(reason: "XPC")
    }

    // MARK: - Helpers

    /// What changes the tunnels is applied one at a time, in the order it was
    /// asked: stopping one takes a while, and whoever wanted it back meanwhile
    /// would find it still there, and leave it stopped.
    private func takeTurn() async {
        guard isChanging else {
            isChanging = true
            return
        }
        await withCheckedContinuation { turns.append($0) }
    }

    /// Hands over to the next one, if any.
    private func endTurn() {
        if turns.isEmpty { isChanging = false } else { turns.removeFirst().resume() }
    }

    private func stopAll() async {
        await supervisor.stopAll()
        active.removeAll()
    }

    private func log(_ change: TunnelSupervisor.StateChange) async {
        let name = active[change.id]?.name ?? change.id.uuidString
        switch change.state {
        case .stopped:
            Log.supervisor.info("“\(name)” stopped.")
        case .starting:
            Log.supervisor.info("“\(name)” starting.")
        case .running(let pid, _):
            Log.supervisor.info("“\(name)” up (pid \(pid)).")
        case .reconnecting(let attempt):
            reconnections[change.id, default: 0] += 1
            let reason = await supervisor.lastFailure(for: change.id)?.english ?? "unknown reason"
            Log.supervisor.error("“\(name)”: reconnecting, attempt \(attempt) — \(reason)")
        case .failed(let reason, _):
            Log.supervisor.error("“\(name)” failed: \(reason.english)")
        }
    }
}
