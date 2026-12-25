import Foundation
import SkluzCore
import Testing
@testable import SkluzMCP

/// Every line of « Réponses du serveur » in `docs/PLAN_MCP.md`.
@Suite(.timeLimit(.minutes(1)))
struct MCPServerTests {

    private let tunnels = FakeTunnels([Fixture.tunnel("VLLM")])
    private let server: MCPServer
    private let token: String
    private static let version = "2026-07-28"

    init() async {
        server = MCPServer(version: "1.2.0", tunnels: tunnels)
        let (settings, token) = MCPSettings.create()
        self.token = token
        await server.apply(settings)
    }

    private static var meta: [String: Any] {
        ["io.modelcontextprotocol/protocolVersion": version, "io.modelcontextprotocol/clientCapabilities": [String: Any]()]
    }

    /// A valid request, as TyKaoz sends it; each test then breaks one thing.
    private func request(_ method: String = "tools/list", params: [String: Any] = [:], id: Any? = 1,
                         meta: [String: Any]? = Self.meta, headers changes: [String: String?] = [:]) -> HTTPRequest {
        var params = params
        params["_meta"] = meta
        var body: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        body["id"] = id
        var headers: [String: String] = [
            "host": "127.0.0.1:8820", "authorization": "Bearer \(token)", "content-type": "application/json",
            "mcp-protocol-version": Self.version, "mcp-method": method
        ]
        headers["mcp-name"] = params["name"] as? String
        for (name, value) in changes { headers[name] = value }
        return HTTPRequest(method: "POST", path: "/mcp", headers: headers,
                           body: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }

    private func answer(_ request: HTTPRequest) async throws -> (status: Int, body: [String: Any]) {
        let response = await server.respond(to: request)
        #expect(response.headers["Content-Type"] == "application/json")
        let body = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        #expect(body["jsonrpc"] as? String == "2.0")
        return (response.status, body)
    }

    private func error(_ request: HTTPRequest) async throws -> (status: Int, code: Int?, error: [String: Any]) {
        let (status, body) = try await answer(request)
        let error = try #require(body["error"] as? [String: Any])
        #expect(body["result"] == nil)
        return (status, error["code"] as? Int, error)
    }

    // MARK: - What it answers

    @Test func discoverTellsTheVersionAndTheApp() async throws {
        let (status, body) = try await answer(request("server/discover", id: "decouverte-1"))
        #expect(status == 200)
        #expect(body["id"] as? String == "decouverte-1")
        let expected = #"""
            {"_meta":{"io.modelcontextprotocol/serverInfo":{"name":"Skluz","version":"1.2.0"}},"cacheScope":"private",\#
            "capabilities":{"tools":{}},"resultType":"complete","supportedVersions":["2026-07-28"],"ttlMs":0}
            """#
        #expect(try Self.text(body["result"]) == expected)
    }

    /// TyKaoz suspends the connector at the slightest change of this text:
    /// change it knowingly.
    @Test func theDefinitionsAreFrozen() async throws {
        let (status, body) = try await answer(request("tools/list"))
        #expect(status == 200)
        #expect(body["id"] as? Int == 1)
        let expected = #"""
            {"cacheScope":"private","resultType":"complete","tools":[{"annotations":{"openWorldHint":false,\#
            "readOnlyHint":true},"description":"Liste les tunnels SSH de ce Mac gérés par Skluz : nom, mode, état, port \#
            local, destination, durée, reconnexions, dernière erreur. À appeler en premier : les autres commandes \#
            attendent un nom de tunnel tel qu'affiché ici.","inputSchema":{"additionalProperties":false,"properties":{},\#
            "type":"object"},"name":"list_tunnels","title":"Lister les tunnels"}],"ttlMs":0}
            """#
        #expect(try Self.text(body["result"]) == expected)
    }

    @Test func aCallAnswersWithText() async throws {
        let (status, body) = try await answer(request("tools/call", params: ["name": "list_tunnels", "arguments": ["a": 1]]))
        #expect(status == 200)
        let result = try #require(body["result"] as? [String: Any])
        #expect(result["resultType"] as? String == "complete")
        #expect(result["isError"] as? Bool == false)
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(content.count == 1 && content[0]["type"] as? String == "text")
        #expect((content[0]["text"] as? String)?.hasPrefix("1 tunnel, 1 actif. Service système 1.2.0 en marche.\n- VLLM") == true)
        #expect(await tunnels.reads == 1)
    }

    @Test func aCallIsReported() async throws {
        _ = await server.respond(to: request("tools/list"))
        _ = await server.respond(to: request("tools/call", params: ["name": "list_tunnels"]))
        var events = server.events.makeAsyncIterator()
        guard case .called(let command, let date)? = await events.next() else { throw CancellationError() }
        #expect(command == "list_tunnels")
        #expect(abs(date.timeIntervalSinceNow) < 5)
    }

    @Test func aNotificationIsAcceptedWithoutABody() async {
        let response = await server.respond(to: request("notifications/cancelled", id: nil))
        #expect(response == HTTPResponse(status: 202))
    }

    // MARK: - What it refuses

    @Test func anotherVersionIsRefusedWithOurs() async throws {
        let other = ["io.modelcontextprotocol/protocolVersion": "2030-01-01",
                     "io.modelcontextprotocol/clientCapabilities": [String: Any]()] as [String: Any]
        let newer = try await error(request(meta: other, headers: ["mcp-protocol-version": "2030-01-01"]))
        #expect(newer.status == 400 && newer.code == -32022)
        #expect(try Self.text(newer.error["data"]) == #"{"requested":"2030-01-01","supported":["2026-07-28"]}"#)

        // Older clients: their handshake, then a version without `_meta`.
        let handshake = try await error(request("initialize", params: ["protocolVersion": "2025-11-25"], meta: nil,
                                                headers: ["mcp-protocol-version": nil, "mcp-method": nil]))
        #expect(handshake.status == 400 && handshake.code == -32022)
        #expect(try Self.text(handshake.error["data"]) == #"{"requested":"2025-11-25","supported":["2026-07-28"]}"#)
        let older = try await error(request(meta: nil, headers: ["mcp-protocol-version": "2025-11-25"]))
        #expect(older.status == 400 && older.code == -32022)
    }

    @Test func headersMustSayWhatTheBodySays() async throws {
        let call = ["name": "list_tunnels"]
        for (request, header) in [
            (request(headers: ["mcp-protocol-version": nil]), "MCP-Protocol-Version"),
            (request(headers: ["mcp-protocol-version": "2025-11-25"]), "MCP-Protocol-Version"),
            (request(headers: ["mcp-method": nil]), "Mcp-Method"),
            (request(headers: ["mcp-method": "tools/call"]), "Mcp-Method"),
            (request("tools/call", params: call, headers: ["mcp-name": nil]), "Mcp-Name"),
            (request("tools/call", params: call, headers: ["mcp-name": "stop_tunnel"]), "Mcp-Name"),
            (request("tools/call", params: call, headers: ["mcp-name": "=?base64?///?="]), "Mcp-Name")
        ] {
            let answer = try await error(request)
            #expect(answer.status == 400 && answer.code == -32020, "\(request.headers)")
            #expect((answer.error["message"] as? String)?.contains(header) == true)
        }
        #expect(await tunnels.reads == 0)
    }

    /// Asked of `tools/call` only, and read back from Base64.
    @Test func theNameMayBeEncoded() async throws {
        let encoded = "=?base64?\(Data("list_tunnels".utf8).base64EncodedString())?="
        #expect(try await answer(request("tools/call", params: ["name": "list_tunnels"],
                                         headers: ["mcp-name": encoded])).status == 200)
        #expect(try await answer(request("tools/list", headers: ["mcp-name": "autre"])).status == 200)
    }

    @Test func whatItDoesNotKnowIsAnError() async throws {
        let method = try await error(request("resources/list"))
        #expect(method.status == 404 && method.code == -32601)
        for name in ["", "create_tunnel", "LIST_TUNNELS"] {
            let command = try await error(request("tools/call", params: ["name": name]))
            #expect(command.status == 400 && command.code == -32602, "\(name)")
        }
        #expect(await tunnels.reads == 0)
    }

    @Test func aRequestWithoutItsMetadataIsRefused() async throws {
        for key in Self.meta.keys {
            let answer = try await error(request(meta: Self.meta.filter { $0.key != key }))
            #expect(answer.status == 400 && answer.code == -32602, "\(key)")
        }
    }

    @Test func aBodyThatIsNotARequestIsRefused() async throws {
        for (body, code) in [("", -32700), ("{", -32700), ("[]", -32600), ("3", -32700), (#"{"id":1,"method":"tools/list"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":1,"result":{}}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":null,"method":"tools/list"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":true,"method":"tools/list"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":1.5,"method":"tools/list"}"#, -32600),
                             (#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":[]}"#, -32600)] {
            var request = request()
            request.body = Data(body.utf8)
            let answer = try await error(request)
            #expect(answer.status == 400 && answer.code == code, "\(body)")
        }
    }

    /// Whatever is asked, without the token: 401 and nothing else.
    @Test func withoutTheTokenEverythingIsRefused() async {
        let refusal = HTTPResponse(status: 401, headers: ["WWW-Authenticate": "Bearer"])
        for field in [nil, "", "Bearer", "Bearer skluz_faux", token, "Basic \(token)", "Bearer \(token), Bearer \(token)"] {
            for method in ["server/discover", "tools/list", "tools/call", "initialize", "inconnue"] {
                #expect(await server.respond(to: request(method, headers: ["authorization": field])) == refusal)
            }
            var other = request(headers: ["authorization": field])
            other.path = "/ailleurs"
            #expect(await server.respond(to: other) == refusal)
            other.path = "/mcp"
            other.method = "GET"
            #expect(await server.respond(to: other) == refusal)
        }
        #expect(await tunnels.reads == 0)
    }

    @Test func aServerWithoutSettingsAcceptsNoToken() async {
        let bare = MCPServer(version: "1.2.0", tunnels: tunnels)
        #expect(await bare.respond(to: request()).status == 401)
    }

    @Test func aRenewedTokenRefusesTheOldOneAtOnce() async {
        var (settings, first) = MCPSettings.create()
        await server.apply(settings)
        #expect(await server.respond(to: request(headers: ["authorization": "Bearer \(first)"])).status == 200)
        let second = settings.renewToken()
        await server.apply(settings)
        #expect(await server.respond(to: request(headers: ["authorization": "Bearer \(first)"])).status == 401)
        #expect(await server.respond(to: request(headers: ["authorization": "Bearer \(second)"])).status == 200)
    }

    /// No browser is a client: a page carries its `Origin`, and one whose name
    /// was made to resolve to 127.0.0.1 carries that name as `Host`.
    @Test func aWebPageIsRefusedEvenWithTheToken() async {
        for origin in ["https://exemple.fr", "http://127.0.0.1:8820", "null", ""] {
            #expect(await server.respond(to: request(headers: ["origin": origin])) == HTTPResponse(status: 403), "\(origin)")
        }
        for host in [nil, "", "exemple.fr", "exemple.fr:8820", "127.0.0.1.exemple.fr", "127.0.0.1:8820.exemple.fr",
                     "127.0.0.2", "0.0.0.0:8820", "192.168.1.20:8820", "[::1", "::1", "localhost:", "127.0.0.1, 127.0.0.1"] {
            #expect(await server.respond(to: request(headers: ["host": host])) == HTTPResponse(status: 403), "\(host ?? "absent")")
        }
    }

    /// Any port: an ssh tunnel from another Mac changes it.
    @Test func anyNameOfTheLoopbackIsAccepted() async {
        for host in ["127.0.0.1", "127.0.0.1:8820", "localhost:18820", "LocalHost:8820", "[::1]:8820", "[::1]"] {
            #expect(await server.respond(to: request(headers: ["host": host])).status == 200, "\(host)")
        }
    }

    @Test func onlyPostsToThePathAreServed() async {
        var other = request()
        other.path = "/"
        #expect(await server.respond(to: other) == HTTPResponse(status: 404))
        for method in ["GET", "DELETE", "OPTIONS", "post"] {
            other = request()
            other.method = method
            #expect(await server.respond(to: other) == HTTPResponse(status: 405, headers: ["Allow": "POST"]), "\(method)")
        }
    }

    private static func text(_ object: Any?) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: #require(object), options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
