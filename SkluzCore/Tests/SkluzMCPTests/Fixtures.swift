import Foundation
import SkluzCore
@testable import SkluzMCP

enum Fixture {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func tunnel(_ name: String, id: UUID = UUID(), mode: TunnelMode = .system, type: TunnelType = .localForward,
                       bind: String? = nil, localPort: Int = 8000, to remote: (String?, Int?) = ("localhost", 8000),
                       enabled: Bool = true, phase: TunnelStatus.Phase = .up, upFor seconds: TimeInterval = 40,
                       error: String? = nil, forwardError: String? = nil, forwardErrors: Int? = nil,
                       listening: Bool? = nil, attempt: Int? = nil, reconnections: Int = 0) -> TunnelSnapshot {
        let config = TunnelConfig(id: id, name: name, mode: mode, type: type, host: "serveur.exemple.fr", user: "utilisateur-secret",
                                  port: 2022, keyRef: .managed("cle-secrete"), localBindAddress: bind, localPort: localPort,
                                  remoteHost: remote.0, remotePort: remote.1, proxyJump: "rebond-secret",
                                  extraArgs: ["-v", "option-secrete"], enabled: enabled)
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

/// Tunnels as they are told to be, counting how often they are read.
actor FakeTunnels: TunnelControlling {
    private let service: TunnelOverview.Service
    /// At the first reading, then at the next ones.
    private let first, next: [TunnelSnapshot]
    private let log: Result<[String], DaemonClientError>
    private(set) var reads = 0

    init(_ tunnels: [TunnelSnapshot] = [], then next: [TunnelSnapshot]? = nil,
         service: TunnelOverview.Service = Fixture.running, log: Result<[String], DaemonClientError> = .success([])) {
        self.service = service
        first = tunnels
        self.next = next ?? tunnels
        self.log = log
    }

    func overview() -> TunnelOverview {
        reads += 1
        return TunnelOverview(service: service, tunnels: reads == 1 ? first : next)
    }

    func log(of tunnel: TunnelSnapshot, last count: Int) throws -> [String] {
        try log.get().suffix(count)
    }
}
