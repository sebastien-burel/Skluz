import Foundation
import Observation
import SkluzCore

@Observable
final class TunnelsViewModel {
    private(set) var tunnels: [TunnelConfig] = []
    private(set) var states: [UUID: TunnelState] = [:]
    private(set) var configHosts: [SSHConfigHost] = []
    private(set) var lastError: String?

    /// Notifie le menubar de l'état agrégé (badge couleur).
    var onStatusChange: ((MenuBarIconStatus) -> Void)?

    private let store: TunnelStore
    private let runner: TunnelSupervisor
    private let configParser: SSHConfigParser
    private let logStore: LogStore
    private let tester = TunnelTester()
    nonisolated(unsafe) private var observationTask: Task<Void, Never>?

    init(
        store: TunnelStore,
        runner: TunnelSupervisor,
        configParser: SSHConfigParser,
        logStore: LogStore
    ) {
        self.store = store
        self.runner = runner
        self.configParser = configParser
        self.logStore = logStore
        startObserving()
    }

    deinit {
        observationTask?.cancel()
    }

    private func startObserving() {
        let stream = runner.stateChanges
        observationTask = Task { [weak self] in
            for await change in stream {
                guard let self else { return }
                self.states[change.id] = change.state
                self.onStatusChange?(self.aggregateStatus)
            }
        }
    }

    var aggregateStatus: MenuBarIconStatus {
        var hasRunning = false
        var hasReconnecting = false
        for state in states.values {
            switch state {
            case .failed:              return .failed
            case .reconnecting:        hasReconnecting = true
            case .running, .starting:  hasRunning = true
            case .stopped:             break
            }
        }
        if hasReconnecting { return .reconnecting }
        if hasRunning { return .running }
        return .neutral
    }

    func load() async {
        do {
            try await store.load()
            tunnels = await store.tunnels
            lastError = nil
        } catch {
            lastError = String(localized: "Could not load the tunnels: \(error.localizedDescription)")
        }
        await runner.adoptOrphans(among: tunnels)
        await runner.startAutoStartTunnels(among: tunnels)
        configHosts = await configParser.loadHosts()
    }

    func upsert(_ tunnel: TunnelConfig) async {
        do {
            try await store.upsert(tunnel)
            tunnels = await store.tunnels
            lastError = nil
        } catch {
            lastError = String(localized: "Could not save the tunnel: \(error.localizedDescription)")
        }
    }

    func remove(id: UUID) async {
        await runner.stop(id: id)
        do {
            try await store.remove(id: id)
            tunnels = await store.tunnels
            states.removeValue(forKey: id)
            lastError = nil
        } catch {
            lastError = String(localized: "Could not delete the tunnel: \(error.localizedDescription)")
        }
    }

    func test(_ tunnel: TunnelConfig) async -> TunnelTester.Result {
        await tester.test(tunnel)
    }

    func logLines(for id: UUID) async -> [String] {
        await logStore.lines(for: id)
    }

    func clearLogs(for id: UUID) async {
        await logStore.clear(id)
    }

    /// In the daemon's terms: like it, only a tunnel that is not up has a last
    /// error.
    func status(of tunnel: TunnelConfig) async -> TunnelStatus {
        // Asked of the supervisor: `states` follows it a moment later.
        let state = await runner.states[tunnel.id]
        var lastError: BilingualText?
        var reconnections = 0
        switch state {
        case .failed(let reason, _):
            lastError = reason
        case .reconnecting(let attempt):
            lastError = await runner.lastFailure(for: tunnel.id)
            reconnections = attempt
        case .stopped, .starting, .running, nil:
            break
        }
        return await runner.status(of: tunnel, state: state, lastError: lastError, reconnections: reconnections)
    }

    func startTunnel(id: UUID) async {
        guard let tunnel = tunnels.first(where: { $0.id == id }) else { return }
        await runner.start(tunnel)
    }

    func stopTunnel(id: UUID) async {
        await runner.stop(id: id)
    }

    func restartTunnel(id: UUID) async {
        guard let tunnel = tunnels.first(where: { $0.id == id }) else { return }
        await runner.restart(tunnel)
    }

    /// Moves a Session tunnel to the daemon: stopped first so its local port
    /// is free, then removed from the user file once the daemon accepted it.
    func handOverToSystem(_ tunnel: TunnelConfig, upsert: () async throws -> Void) async throws {
        await runner.stop(id: tunnel.id)
        try await upsert()
        await remove(id: tunnel.id)
    }
}
