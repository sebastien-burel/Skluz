import Foundation
import Network
import os

/// Why the server does not listen.
public enum MCPServerError: Error, Equatable, LocalizedError {
    case portInUse(UInt16)
    case cannotListen(UInt16, String)

    init(_ error: Error, port: UInt16) {
        if case .posix(.EADDRINUSE)? = error as? NWError {
            self = .portInUse(port)
        } else {
            self = .cannotListen(port, error.localizedDescription)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .portInUse(let port):
            // Whoever holds it may have been sent the token.
            "Le port \(port) est déjà pris par un autre programme, qui a pu recevoir le jeton. Libérez-le, puis "
                + "régénérez le jeton."
        case .cannotListen(let port, let reason):
            "Écoute impossible sur le port \(port) : \(reason)"
        }
    }
}

/// The MCP server of the app, revision 2026-07-28, stateless, plain JSON
/// answers (`docs/PLAN_MCP.md`). It can do less than the app: whoever holds
/// the token gets the commands of `MCPCommand` and nothing else.
public actor MCPServer {
    public enum Event: Sendable {
        case called(command: String, at: Date)
        /// The port closed on its own.
        case failed(MCPServerError)
    }

    public static let path = "/mcp"
    static let protocolVersion = "2026-07-28"

    public nonisolated let events: AsyncStream<Event>
    private nonisolated let continuation: AsyncStream<Event>.Continuation
    private let version: String
    private let tunnels: any TunnelControlling
    private let limits: LoopbackServer.Limits
    private let logger = Logger(subsystem: "net.haruni.skluz", category: "mcp")
    private var settings: MCPSettings?
    private var http: LoopbackServer?

    /// `version` is the app's, told to the client.
    public init(version: String, tunnels: any TunnelControlling) {
        self.init(version: version, tunnels: tunnels, limits: LoopbackServer.Limits())
    }

    init(version: String, tunnels: any TunnelControlling, limits: LoopbackServer.Limits) {
        self.version = version
        self.tunnels = tunnels
        self.limits = limits
        (events, continuation) = AsyncStream.makeStream(of: Event.self)
    }

    deinit {
        continuation.finish()
    }

    // MARK: - Lifecycle

    public func start(_ settings: MCPSettings) async throws {
        await stop()
        let port = settings.port
        let http = LoopbackServer(limits: limits) { [weak self] error in
            Task { await self?.portClosed(MCPServerError(error, port: port)) }
        } handler: { [weak self] request in
            await self?.respond(to: request) ?? HTTPResponse(status: 503)
        }
        // Before the port opens: no request is answered without a token.
        self.settings = settings
        self.http = http
        do {
            try await http.start(port: port)
            logger.notice("À l'écoute sur 127.0.0.1:\(port).")
        } catch {
            self.http = nil
            let failure = MCPServerError(error, port: port)
            logger.error("\(failure.localizedDescription, privacy: .public)")
            throw failure
        }
    }

    /// A new token or another access: applied to the next request, the port
    /// staying open.
    public func apply(_ settings: MCPSettings) {
        self.settings = settings
    }

    /// Returns once nothing listens any more.
    public func stop() async {
        guard let http else { return }
        self.http = nil
        await http.stop()
        logger.notice("Arrêté.")
    }

    private func portClosed(_ error: MCPServerError) {
        http = nil
        logger.error("\(error.localizedDescription, privacy: .public)")
        continuation.yield(.failed(error))
    }

    // MARK: - Requests

    /// In this order: who may speak to us, who holds the token, then what is
    /// asked. The size was checked before (`HTTPRequestReader`).
    func respond(to request: HTTPRequest) async -> HTTPResponse {
        guard Self.isAddressedToThisMac(request), request.headers["origin"] == nil else {
            return refused(403)
        }
        guard settings?.accepts(authorization: request.headers["authorization"]) == true else {
            return refused(401, headers: ["WWW-Authenticate": "Bearer"])
        }
        guard request.path == Self.path else { return refused(404) }
        guard request.method == "POST" else { return refused(405, headers: ["Allow": "POST"]) }

        var id: Any?
        do {
            guard let call = try RPCRequest(request.body) else { return HTTPResponse(status: 202) }
            id = call.id
            try call.check(against: request.headers, supported: Self.protocolVersion)
            return json(200, ["jsonrpc": "2.0", "id": call.id, "result": try await result(of: call)])
        } catch let error as RPCError {
            logger.error("Requête refusée : \(error.message, privacy: .public)")
            var body: [String: Any] = ["jsonrpc": "2.0", "error": error.body]
            body["id"] = id
            return json(error.status, body)
        } catch {
            return refused(500)
        }
    }

    private func refused(_ status: Int, headers: [String: String] = [:]) -> HTTPResponse {
        logger.error("Requête refusée : \(status).")
        return HTTPResponse(status: status, headers: headers)
    }

    private func json(_ status: Int, _ body: [String: Any]) -> HTTPResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return refused(500) }
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: data)
    }

    /// `Host` names the loopback, on any port: an ssh tunnel from another Mac
    /// changes it. A web page made to resolve to 127.0.0.1 keeps its own name.
    private static func isAddressedToThisMac(_ request: HTTPRequest) -> Bool {
        guard let host = request.headers["host"]?.lowercased() else { return false }
        return host.wholeMatch(of: /(127\.0\.0\.1|localhost|\[::1\])(:[0-9]{1,5})?/) != nil
    }

    // MARK: - Methods

    private func result(of call: RPCRequest) async throws -> [String: Any] {
        switch call.method {
        case "server/discover":
            return [
                "resultType": "complete",
                "supportedVersions": [Self.protocolVersion],
                "capabilities": ["tools": [String: Any]()],
                "ttlMs": 0,
                "cacheScope": "private",
                "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "Skluz", "version": version]]
            ]
        case "tools/list":
            return ["resultType": "complete", "tools": MCPCommand.allCases.map(\.definition), "ttlMs": 0,
                    "cacheScope": "private"]
        case "tools/call":
            guard let command = call.toolName.flatMap(MCPCommand.init) else {
                throw RPCError.invalidParams("commande inconnue « \(call.toolName ?? "") »")
            }
            return await run(command, MCPArguments(call.params["arguments"]))
        default:
            throw RPCError.methodNotFound(call.method)
        }
    }

    /// A failure is an answer too: the assistant reads why.
    private func run(_ command: MCPCommand, _ arguments: MCPArguments) async -> [String: Any] {
        defer { continuation.yield(.called(command: command.rawValue, at: Date())) }
        let text: String, isError: Bool
        do {
            text = try await answer(command, arguments)
            isError = false
        } catch {
            logger.error("\(command.rawValue, privacy: .public) : échec.")
            text = TunnelReport.bounded([error.localizedDescription])
            isError = true
        }
        return ["resultType": "complete", "content": [["type": "text", "text": text]], "isError": isError]
    }

    private func answer(_ command: MCPCommand, _ arguments: MCPArguments) async throws -> String {
        switch command {
        case .listTunnels:
            let overview = await tunnels.overview()
            logger.notice("\(command.rawValue, privacy: .public) : \(overview.tunnels.count) tunnel(s).")
            return TunnelReport.list(overview)
        case .checkTunnel:
            let tunnel = try await find(arguments)
            let diagnosis = await diagnose(tunnel)
            log(command, tunnel, diagnosis.verdict.rawValue)
            return TunnelReport.check(tunnel, diagnosis)
        case .tunnelLogs:
            let count = try arguments.lines
            let tunnel = try await find(arguments)
            let lines = try await tunnels.log(of: tunnel, last: count)
            log(command, tunnel, "\(lines.count) ligne(s)")
            return TunnelReport.log(lines, of: tunnel)
        }
    }

    /// Never what is answered.
    private func log(_ command: MCPCommand, _ tunnel: TunnelSnapshot, _ result: String) {
        logger.notice("\(command.rawValue, privacy: .public) « \(tunnel.status.name, privacy: .public) » : \(result, privacy: .public).")
    }

    private func find(_ arguments: MCPArguments) async throws -> TunnelSnapshot {
        let designation = try arguments.tunnel
        return try TunnelLookup.find(designation, in: await tunnels.overview())
    }

    /// The probe decides; the state, read again after it, explains.
    private func diagnose(_ tunnel: TunnelSnapshot) async -> TunnelDiagnosis {
        guard let address = tunnel.localAddress, tunnel.status.phase == .up || tunnel.status.phase == .starting else {
            return TunnelDiagnosis(of: tunnel)
        }
        let seen = await PortProbe.run(address, tunnel.status.localPort)
        // ssh has hung up: its supervisor reads why, or learns that it ended,
        // a moment later.
        try? await Task.sleep(for: .milliseconds(200))
        let after = await tunnels.overview().tunnels.first { $0.status.id == tunnel.status.id } ?? tunnel
        let refused = after.status.forwardErrors.map { $0 > tunnel.status.forwardErrors ?? 0 }
        return TunnelDiagnosis(of: after, seen: seen, refused: refused)
    }
}
