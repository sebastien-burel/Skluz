import Foundation

/// XPC contract between skluzd and its clients (`PLAN_SKLUZD.md` phase 4).
/// Payloads travel as JSON `Data` to keep the interface simple; mutations
/// reply with an error message (`BilingualText.wire`), `nil` on success.
@objc public protocol SkluzDaemonProtocol {
    func version(reply: @escaping @Sendable (String) -> Void)
    /// JSON `[TunnelConfig]`: the System tunnels of the daemon config.
    func listTunnels(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// JSON `DaemonStatus`.
    func status(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// JSON `TunnelConfig`, validated before being persisted. Admins only.
    func upsertTunnel(_ tunnel: Data, reply: @escaping @Sendable (String?) -> Void)
    /// Admins only.
    func deleteTunnel(id: String, reply: @escaping @Sendable (String?) -> Void)
    /// Admins only.
    func setEnabled(id: String, enabled: Bool, reply: @escaping @Sendable (String?) -> Void)

    // MARK: Keys and host keys (phase 5)

    /// JSON `[ManagedKey]`.
    func listKeys(reply: @escaping @Sendable (Data?, String?) -> Void)
    /// New ed25519 key without passphrase; replies its JSON `ManagedKey`. Admins only.
    func generateKey(name: String, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Existing private key, refused if it has a passphrase; replies its JSON
    /// `ManagedKey`. Admins only.
    func importKey(name: String, privateKey: Data, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// `ssh-keyscan` of the server; replies JSON `[HostKey]` to show the user.
    /// Admins only, one at a time.
    func fetchHostKey(host: String, port: Int, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Adds a key the user confirmed to the daemon's known_hosts. Admins only.
    func trustHostKey(host: String, port: Int, type: String, key: String,
                      reply: @escaping @Sendable (String?) -> Void)

    // MARK: CLI (phase 7)

    /// Points /usr/local/bin/skluz at the CLI inside the installed app. The
    /// daemon derives the target from its own location. Admins only.
    func installCommandLineTool(reply: @escaping @Sendable (String?) -> Void)

    // MARK: Update and removal (phase 8)

    /// Exits so that launchd relaunches the binary of the installed app,
    /// leaving the ssh children running for the next run to adopt. Admins only.
    func restart(reply: @escaping @Sendable (String?) -> Void)
    /// Stops every tunnel, deletes /Library/Application Support/Skluz and the
    /// /usr/local/bin/skluz link to this app. Admins only; the app then
    /// unregisters the service.
    func purgeConfiguration(reply: @escaping @Sendable (String?) -> Void)
    /// Removes Skluz entirely (service, app, skluz link; the system
    /// configuration too if `purge`) with the script shipped in the app,
    /// detached so that it outlives the daemon it stops. Admins only.
    func uninstallApp(purge: Bool, reply: @escaping @Sendable (String?) -> Void)

    // MARK: Assistants (`PLAN_MCP.md` phases 3 and 4)

    /// JSON `[String]`: the latest lines ssh wrote for a tunnel, at most
    /// `DaemonAPI.maxLogLines`. Admins only: they name users and hosts.
    func tunnelLogs(id: String, lines: Int, reply: @escaping @Sendable (Data?, String?) -> Void)
    /// Stops the ssh of an enabled tunnel and launches it again, or launches it
    /// now if it was awaiting its next attempt. The configuration stays as it
    /// is. Admins only.
    func restartTunnel(id: String, reply: @escaping @Sendable (String?) -> Void)
}

public enum DaemonAPI {
    public static let machServiceName = "net.haruni.skluzd.xpc"
    public static let maxLogLines = 200

    /// What the daemon demands from its clients. The parentheses matter:
    /// `and` binds tighter than `or`, and without them any binary, even
    /// ad hoc signed, declaring the CLI identifier would be accepted.
    ///
    /// `developerIDOnly` (release daemons) also requires a Developer ID
    /// certificate: Apple Development builds carry `get-task-allow`, so any
    /// process of the user could attach to one and drive the daemon through
    /// it (security review, finding 2).
    public static func clientRequirement(developerIDOnly: Bool) -> String {
        let certificate = developerIDOnly
            ? " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
                + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            : ""
        return "anchor apple generic" + certificate
            + " and certificate leaf[subject.OU] = \"82FW35VV68\""
            + " and (identifier \"net.haruni.skluz\" or identifier \"net.haruni.skluz.cli\")"
    }

    /// What clients demand from the daemon.
    public static let daemonRequirement =
        "anchor apple generic and certificate leaf[subject.OU] = \"82FW35VV68\""
        + " and identifier \"net.haruni.skluzd\""

    public static func makeInterface() -> NSXPCInterface {
        NSXPCInterface(with: SkluzDaemonProtocol.self)
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension DaemonStatus {
    /// Without the French texts, for `skluz status --json`.
    public var inEnglish: DaemonStatus {
        func english(_ text: BilingualText?) -> BilingualText? { text.map { BilingualText($0.english) } }
        var status = self
        status.configProblem = english(configProblem)
        for index in tunnels.indices {
            status.tunnels[index].lastError = english(tunnels[index].lastError)
            status.tunnels[index].forwardError = english(tunnels[index].forwardError)
        }
        return status
    }
}

/// Snapshot returned by `status()`.
public struct DaemonStatus: Codable, Equatable, Sendable {
    public var version: String
    /// `CFBundleVersion`; absent from daemons before phase 8.
    public var build: String?
    /// Why no tunnel runs, when the daemon refused its config.
    public var configProblem: BilingualText?
    public var tunnels: [TunnelStatus]

    public init(version: String, build: String? = nil, configProblem: BilingualText?, tunnels: [TunnelStatus]) {
        self.version = version
        self.build = build
        self.configProblem = configProblem
        self.tunnels = tunnels
    }

    private enum CodingKeys: String, CodingKey {
        case version, build, configProblem, configProblemFrench, tunnels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(String.self, forKey: .version)
        build = try c.decodeIfPresent(String.self, forKey: .build)
        configProblem = try c.decodeText(forKey: .configProblem, french: .configProblemFrench)
        tunnels = try c.decode([TunnelStatus].self, forKey: .tunnels)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encodeIfPresent(build, forKey: .build)
        try c.encode(configProblem, forKey: .configProblem, french: .configProblemFrench)
        try c.encode(tunnels, forKey: .tunnels)
    }
}

public struct TunnelStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case up, starting, reconnecting, failed, stopped
        /// The server is not in the daemon's known_hosts yet: trust it first.
        case hostKeyUnknown
        /// The server key differs from the trusted one: possible attack.
        case hostKeyChanged
    }

    public var id: UUID
    public var name: String
    public var localPort: Int
    /// Disabled tunnels are listed but not expected to run.
    public var enabled: Bool
    public var phase: Phase
    public var pid: Int32?
    /// Start of the current run, when `up`.
    public var since: Date?
    public var lastError: BilingualText?
    /// Set while ssh runs if the server recently refused forwarded connections.
    public var forwardError: BilingualText?
    /// How many it refused since ssh runs; `nil` when they are not counted.
    public var forwardErrors: Int?
    /// Whether ssh holds its local port, while it runs: it only opens it once
    /// connected to the server. `nil` when it cannot be told.
    public var listening: Bool?
    /// Which attempt is awaited, when `reconnecting`.
    public var attempt: Int?
    /// Reconnections since the daemon started.
    public var reconnections: Int

    public init(id: UUID, name: String, localPort: Int, enabled: Bool = true, phase: Phase, pid: Int32?,
                since: Date?, lastError: BilingualText?, reconnections: Int) {
        self.id = id
        self.name = name
        self.localPort = localPort
        self.enabled = enabled
        self.phase = phase
        self.pid = pid
        self.since = since
        self.lastError = lastError
        self.reconnections = reconnections
    }

    public init(tunnel: TunnelConfig, state: TunnelState?, lastError: BilingualText?, reconnections: Int) {
        let phase: Phase
        var attempt: Int?
        var pid: Int32?
        var since: Date?
        switch state {
        case .running(let runningPID, let start):
            phase = .up
            pid = runningPID
            since = start
        case .starting:      phase = .starting
        case .reconnecting(let number):
            phase = .reconnecting
            attempt = number
        case .failed:        phase = .failed
        case .stopped, nil:  phase = .stopped
        }
        self.init(id: tunnel.id, name: tunnel.name, localPort: tunnel.localPort, enabled: tunnel.enabled,
                  phase: phase, pid: pid, since: since, lastError: lastError, reconnections: reconnections)
        self.attempt = attempt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, localPort, enabled, phase, pid, since, lastError, forwardError, reconnections
        case forwardErrors, listening, attempt, lastErrorFrench, forwardErrorFrench
    }

    /// `enabled` came after phase 4: a daemon that does not send it only
    /// lists enabled tunnels as running. The last three came with the MCP
    /// server.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        localPort = try c.decode(Int.self, forKey: .localPort)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        phase = try c.decode(Phase.self, forKey: .phase)
        pid = try c.decodeIfPresent(Int32.self, forKey: .pid)
        since = try c.decodeIfPresent(Date.self, forKey: .since)
        lastError = try c.decodeText(forKey: .lastError, french: .lastErrorFrench)
        forwardError = try c.decodeText(forKey: .forwardError, french: .forwardErrorFrench)
        reconnections = try c.decode(Int.self, forKey: .reconnections)
        forwardErrors = try c.decodeIfPresent(Int.self, forKey: .forwardErrors)
        listening = try c.decodeIfPresent(Bool.self, forKey: .listening)
        attempt = try c.decodeIfPresent(Int.self, forKey: .attempt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(localPort, forKey: .localPort)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(phase, forKey: .phase)
        try c.encodeIfPresent(pid, forKey: .pid)
        try c.encodeIfPresent(since, forKey: .since)
        try c.encode(lastError, forKey: .lastError, french: .lastErrorFrench)
        try c.encode(forwardError, forKey: .forwardError, french: .forwardErrorFrench)
        try c.encodeIfPresent(forwardErrors, forKey: .forwardErrors)
        try c.encodeIfPresent(listening, forKey: .listening)
        try c.encodeIfPresent(attempt, forKey: .attempt)
        try c.encode(reconnections, forKey: .reconnections)
    }
}
