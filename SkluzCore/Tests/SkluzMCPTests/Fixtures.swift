import Foundation
import SkluzCore
@testable import SkluzMCP

enum Fixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func tunnel(_ name: String, id: UUID = UUID(), mode: TunnelMode = .system, type: TunnelType = .localForward,
                       bind: String? = nil, localPort: Int = 8000, to remote: (String?, Int?) = ("localhost", 8000),
                       enabled: Bool = true, phase: TunnelStatus.Phase = .up, upFor seconds: TimeInterval = 40,
                       error: BilingualText? = nil, forwardError: BilingualText? = nil, forwardErrors: Int? = nil,
                       listening: Bool? = nil, attempt: Int? = nil, reconnections: Int = 0,
                       autoStart: Bool = false) -> TunnelSnapshot {
        let config = TunnelConfig(id: id, name: name, mode: mode, type: type, host: "serveur.exemple.fr", user: "utilisateur-secret",
                                  port: 2022, keyRef: .managed("cle-secrete"), localBindAddress: bind, localPort: localPort,
                                  remoteHost: remote.0, remotePort: remote.1, proxyJump: "rebond-secret",
                                  extraArgs: ["-v", "option-secrete"], autoStart: autoStart, enabled: enabled)
        var status = TunnelStatus(id: config.id, name: name, localPort: localPort, enabled: enabled, phase: phase, pid: 4242,
                                  since: phase == .up ? now.addingTimeInterval(-seconds) : nil, lastError: error,
                                  reconnections: reconnections)
        status.forwardError = forwardError
        status.forwardErrors = forwardErrors
        status.listening = listening
        status.attempt = attempt
        return TunnelSnapshot(tunnel: config, status: status)
    }

    static let running = TunnelOverview.Service.running(version: "1.2.0", configProblem: nil)
}

/// Tunnels as they are told to be, counting how often they are read and noting
/// what is done to them.
actor FakeTunnels: TunnelControlling {
    private let service: TunnelOverview.Service
    /// One for each reading, the last one from then on.
    private var states: [[TunnelSnapshot]]
    private let log: Result<[String], DaemonClientError>
    /// The states that follow an action, if it is not refused.
    private let afterwards: Result<[[TunnelSnapshot]], DaemonClientError>
    /// Happens during an action.
    private let meanwhile: @Sendable () async -> Void
    private(set) var reads = 0
    private(set) var actions: [String] = []

    init(_ tunnels: [TunnelSnapshot] = [], then next: [TunnelSnapshot]? = nil,
         service: TunnelOverview.Service = Fixture.running, log: Result<[String], DaemonClientError> = .success([]),
         afterwards: Result<[[TunnelSnapshot]], DaemonClientError> = .success([]),
         meanwhile: @escaping @Sendable () async -> Void = {}) {
        self.service = service
        states = [tunnels] + (next.map { [$0] } ?? [])
        self.log = log
        self.afterwards = afterwards
        self.meanwhile = meanwhile
    }

    func overview() -> TunnelOverview {
        reads += 1
        return TunnelOverview(service: service, tunnels: states.count > 1 ? states.removeFirst() : states[0])
    }

    func log(of tunnel: TunnelSnapshot, last count: Int) throws -> [String] {
        try log.get().suffix(count)
    }

    func start(_ tunnel: TunnelSnapshot) async throws { try await act("start", tunnel) }
    func stop(_ tunnel: TunnelSnapshot) async throws { try await act("stop", tunnel) }
    func restart(_ tunnel: TunnelSnapshot) async throws { try await act("restart", tunnel) }

    private func act(_ action: String, _ tunnel: TunnelSnapshot) async throws {
        actions.append("\(action) \(tunnel.status.name)")
        await meanwhile()
        let states = try afterwards.get()
        if !states.isEmpty { self.states = states }
    }
}
