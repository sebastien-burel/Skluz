import Foundation
import SkluzCore

/// The only door between the MCP server and the tunnels: it sees neither the
/// daemon nor the configuration files (`docs/PLAN_MCP.md`).
public protocol TunnelControlling: Sendable {
    /// The tunnels of both modes, their state read again.
    func overview() async -> TunnelOverview
    /// The latest lines ssh wrote for a tunnel, the most recent last.
    func log(of tunnel: TunnelSnapshot, last count: Int) async throws -> [String]
}

public struct TunnelOverview: Equatable, Sendable {
    /// The system service, which runs the System tunnels.
    public enum Service: Equatable, Sendable {
        case disabled
        /// Its tunnels are unknown.
        case unreachable(String?)
        /// `configProblem`: it refused its configuration and runs no tunnel.
        case running(version: String, configProblem: String?)
    }

    public var service: Service
    /// In the order of the menu.
    public var tunnels: [TunnelSnapshot]

    public init(service: Service, tunnels: [TunnelSnapshot]) {
        self.service = service
        self.tunnels = tunnels
    }
}

/// What an assistant may know of a tunnel. Not its user, its key nor its ssh
/// options, which have no place here; only the errors ssh writes, told as they
/// are, may name them (D5).
public struct TunnelSnapshot: Equatable, Sendable {
    public let mode: TunnelMode
    public let type: TunnelType
    /// The ssh server.
    public let server: String
    /// Where the tunnel listens: on this Mac, or on the server for a remote
    /// forward.
    public let listenAddress: String
    /// Where this Mac reaches it, `nil` for a remote forward.
    public let localAddress: String?
    public let destinationHost: String
    public let destinationPort: Int
    public let status: TunnelStatus

    public init(tunnel: TunnelConfig, status: TunnelStatus) {
        mode = tunnel.mode
        type = tunnel.type
        server = tunnel.host
        listenAddress = tunnel.localBindAddress ?? SSHCommandBuilder.systemDefaultBindAddress
        localAddress = tunnel.localAddress
        destinationHost = tunnel.remoteHost ?? "localhost"
        destinationPort = tunnel.remotePort ?? tunnel.localPort
        self.status = status
    }
}
