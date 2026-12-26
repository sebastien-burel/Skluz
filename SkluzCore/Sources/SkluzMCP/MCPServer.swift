import Foundation
import Network
import os
import SkluzCore

/// Why the server does not listen.
public enum MCPServerError: Error, Equatable, BilingualError {
    case portInUse(UInt16)
    case cannotListen(UInt16, BilingualText)

    init(_ error: Error, port: UInt16) {
        if case .posix(.EADDRINUSE)? = error as? NWError {
            self = .portInUse(port)
        } else {
            self = .cannotListen(port, BilingualText(describing: error))
        }
    }

    public var text: BilingualText {
        switch self {
        case .portInUse(let port):
            // Whoever holds it may have been sent the token.
            BilingualText(
                french: "Le port \(port) est déjà pris par un autre programme, qui a pu recevoir le jeton. Libérez-le, puis "
                    + "régénérez le jeton.",
                english: "Port \(port) is already taken by another program, which may have received the token. Free it, then "
                    + "regenerate the token.")
        case .cannotListen(let port, let reason):
            BilingualText(french: "Écoute impossible sur le port \(port) : \(reason.french)",
                          english: "Cannot listen on port \(port): \(reason.english)")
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
    private let patience: TunnelPilot.Patience
    private let logger = Logger(subsystem: "net.haruni.skluz", category: "mcp")
    private var settings: MCPSettings?
    private var http: LoopbackServer?
    /// The command that acts on a tunnel at this moment, and on which one: a
    /// single one at a time (constraint 9).
    private var underway: (command: MCPCommand, tunnel: String)?

    /// `version` is the app's, told to the client.
    public init(version: String, tunnels: any TunnelControlling) {
        self.init(version: version, tunnels: tunnels, limits: LoopbackServer.Limits())
    }

    init(version: String, tunnels: any TunnelControlling, limits: LoopbackServer.Limits = .init(),
         patience: TunnelPilot.Patience = .init()) {
        self.version = version
        self.tunnels = tunnels
        self.limits = limits
        self.patience = patience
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
            logger.notice("Listening on 127.0.0.1:\(port).")
        } catch {
            self.http = nil
            let failure = MCPServerError(error, port: port)
            logger.error("\(failure.text.english, privacy: .public)")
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
        logger.notice("Stopped.")
    }

    private func portClosed(_ error: MCPServerError) {
        http = nil
        logger.error("\(error.text.english, privacy: .public)")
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
            logger.error("Request refused: \(error.message, privacy: .public)")
            var body: [String: Any] = ["jsonrpc": "2.0", "error": error.body]
            body["id"] = id
            return json(error.status, body)
        } catch {
            return refused(500)
        }
    }

    private func refused(_ status: Int, headers: [String: String] = [:]) -> HTTPResponse {
        logger.error("Request refused: \(status).")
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
            let commands = MCPCommand.allCases.filter { canControl || !$0.isControl }
            return ["resultType": "complete", "tools": commands.map(\.definition), "ttlMs": 0, "cacheScope": "private"]
        case "tools/call":
            guard let command = call.toolName.flatMap(MCPCommand.init) else {
                throw RPCError.invalidParams("unknown command “\(call.toolName ?? "")”")
            }
            return await run(command, MCPArguments(call.params["arguments"]))
        default:
            throw RPCError.methodNotFound(call.method)
        }
    }

    /// A failure is an answer too: the assistant reads why.
    private func run(_ command: MCPCommand, _ arguments: MCPArguments) async -> [String: Any] {
        defer { continuation.yield(.called(command: command.rawValue, at: Date())) }
        let answer: CommandAnswer
        do {
            answer = try await self.answer(command, arguments)
        } catch {
            answer = Self.failure(error)
            logger.error("\(command.rawValue, privacy: .public): \(answer.result, privacy: .public).")
        }
        return ["resultType": "complete", "content": [["type": "text", "text": answer.text]], "isError": answer.isError]
    }

    private static func failure(_ error: Error) -> CommandAnswer {
        CommandAnswer(text: TunnelReport.bounded([BilingualText(describing: error).english]), isError: true, result: "failure")
    }

    private func answer(_ command: MCPCommand, _ arguments: MCPArguments) async throws -> CommandAnswer {
        switch command {
        case .listTunnels:
            let overview = await tunnels.overview()
            let answer = CommandAnswer(text: TunnelReport.list(overview), result: "\(overview.tunnels.count) tunnel(s)")
            logger.notice("\(command.rawValue, privacy: .public): \(answer.result, privacy: .public).")
            return answer
        case .checkTunnel:
            let tunnel = try await find(arguments.tunnel)
            let diagnosis = await tunnels.diagnose(tunnel, canControl: canControl)
            return log(command, tunnel, CommandAnswer(text: TunnelReport.check(tunnel, diagnosis),
                                                      result: diagnosis.verdict.rawValue))
        case .tunnelLogs:
            let count = try arguments.lines
            let tunnel = try await find(arguments.tunnel)
            let lines = try await tunnels.log(of: tunnel, last: count)
            return log(command, tunnel, CommandAnswer(text: TunnelReport.log(lines, of: tunnel),
                                                      result: "\(lines.count) line(s)"))
        case .startTunnel:   return try await control(command, arguments) { try await $0.start($1) }
        case .stopTunnel:    return try await control(command, arguments) { try await $0.stop($1) }
        case .restartTunnel: return try await control(command, arguments) { try await $0.restart($1) }
        }
    }

    private var canControl: Bool { settings?.access == .control }

    private func control(_ command: MCPCommand, _ arguments: MCPArguments,
                         _ act: (TunnelPilot, TunnelSnapshot) async throws -> CommandAnswer) async throws -> CommandAnswer {
        guard canControl else { throw ControlRefusal.notAllowed(command) }
        let designation = try arguments.onlyTunnel
        if let underway { throw ControlRefusal.busy(underway.command, tunnel: underway.tunnel) }
        underway = (command, designation)
        defer { underway = nil }
        let tunnel = try await find(designation)
        do {
            return log(command, tunnel, try await act(TunnelPilot(tunnels: tunnels, patience: patience), tunnel))
        } catch {
            return log(command, tunnel, Self.failure(error))
        }
    }

    /// Never what is answered.
    private func log(_ command: MCPCommand, _ tunnel: TunnelSnapshot, _ answer: CommandAnswer) -> CommandAnswer {
        logger.notice("\(command.rawValue, privacy: .public) “\(tunnel.status.name, privacy: .public)”: \(answer.result, privacy: .public).")
        return answer
    }

    private func find(_ designation: String) async throws -> TunnelSnapshot {
        try TunnelLookup.find(designation, in: await tunnels.overview())
    }
}
