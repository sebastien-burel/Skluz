import Foundation

/// A JSON-RPC error, with the HTTP status the specification gives it.
enum RPCError: Error, Equatable {
    case parseError
    case invalidRequest
    /// A header is missing or says something else than the body.
    case headerMismatch(String)
    case unsupportedVersion(requested: String, supported: String)
    case methodNotFound(String)
    case invalidParams(String)

    var status: Int {
        if case .methodNotFound = self { 404 } else { 400 }
    }

    var message: String {
        switch self {
        case .parseError:                  "Corps illisible : du JSON était attendu."
        case .invalidRequest:              "Requête JSON-RPC invalide."
        case .headerMismatch(let header):  "En-tête \(header) absent ou différent du corps de la requête."
        case .unsupportedVersion:          "Version du protocole non prise en charge."
        case .methodNotFound(let method):  "Méthode inconnue : \(Self.excerpt(method))."
        case .invalidParams(let detail):   "Paramètres invalides : \(Self.excerpt(detail))."
        }
    }

    var body: [String: Any] {
        switch self {
        case .parseError:       ["code": -32700, "message": message]
        case .invalidRequest:   ["code": -32600, "message": message]
        case .methodNotFound:   ["code": -32601, "message": message]
        case .invalidParams:    ["code": -32602, "message": message]
        case .headerMismatch:   ["code": -32020, "message": message]
        case .unsupportedVersion(let requested, let supported):
            ["code": -32022, "message": message, "data": ["supported": [supported], "requested": requested]]
        }
    }

    /// What the client sent, cut: these messages are logged and sent back.
    private static func excerpt(_ text: String) -> String {
        text.count <= 100 ? text : text.prefix(100) + "…"
    }
}

/// One JSON-RPC request of the 2026-07-28 revision.
struct RPCRequest {
    /// A string or an integer, sent back as it came.
    let id: Any
    let method: String
    let params: [String: Any]

    var toolName: String? { params["name"] as? String }

    /// `nil` for a notification, which expects no answer.
    init?(_ data: Data) throws {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw RPCError.parseError }
        guard let message = json as? [String: Any], message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String else { throw RPCError.invalidRequest }
        guard let id = message["id"] else { return nil }
        guard id is String || Self.isInteger(id),
              let params = (message["params"] ?? [String: Any]()) as? [String: Any] else { throw RPCError.invalidRequest }
        self.id = id
        self.method = method
        self.params = params
    }

    /// `JSONSerialization` also bridges `true` and `1.5` to a number.
    private static func isInteger(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return !CFNumberIsFloatType(number)
    }

    /// The headers repeat the version, the method and the command for those
    /// who route without reading the body: they must say the same.
    func check(against headers: [String: String], supported: String) throws {
        let meta = params["_meta"] as? [String: Any]
        let version = meta?["io.modelcontextprotocol/protocolVersion"] as? String
        // The handshake of an older client: tell it what we speak.
        if method == "initialize" {
            throw RPCError.unsupportedVersion(requested: params["protocolVersion"] as? String ?? "", supported: supported)
        }
        guard let header = headers["mcp-protocol-version"], version == nil || version == header else {
            throw RPCError.headerMismatch("MCP-Protocol-Version")
        }
        guard header == supported else {
            throw RPCError.unsupportedVersion(requested: header, supported: supported)
        }
        guard version != nil, meta?["io.modelcontextprotocol/clientCapabilities"] is [String: Any] else {
            throw RPCError.invalidParams("version ou capacités du client absentes de _meta")
        }
        guard headers["mcp-method"] == method else { throw RPCError.headerMismatch("Mcp-Method") }
        if method == "tools/call" {
            guard let name = headers["mcp-name"], Self.decoded(name) == toolName else {
                throw RPCError.headerMismatch("Mcp-Name")
            }
        }
    }

    /// `=?base64?…?=`, how a client writes a value a header cannot hold.
    private static func decoded(_ value: String) -> String? {
        guard value.hasPrefix("=?base64?"), value.hasSuffix("?="), value.count >= 11 else { return value }
        return Data(base64Encoded: String(value.dropFirst(9).dropLast(2))).flatMap { String(data: $0, encoding: .utf8) }
    }
}
