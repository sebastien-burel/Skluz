import Darwin
import Foundation
import Network
import SkluzCore
import Testing
@testable import SkluzMCP

/// The real port, spoken to over plain sockets.
@Suite(.timeLimit(.minutes(1)))
struct LoopbackServerTests {

    private static let hello = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"

    private func server(_ limits: LoopbackServer.Limits = .init()) -> LoopbackServer {
        LoopbackServer(limits: limits) { HTTPResponse(status: 200, body: Data("\($0.method) \($0.body.count)".utf8)) }
    }

    @Test func aRequestIsAnswered() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        let answer = await Client(port)?.ask(Self.hello)
        #expect(answer?.hasPrefix("HTTP/1.1 200 OK\r\n") == true && answer?.hasSuffix("\r\n\r\nGET 0") == true)
        await server.stop()
    }

    /// Reachable from this Mac only: its network address answers nothing.
    @Test(.enabled(if: Client.networkAddress != nil)) func theNetworkCannotReachIt() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        #expect(await Client(port) != nil)
        #expect(await Client(port, address: Client.networkAddress!) == nil)
        await server.stop()
    }

    @Test func aRequestCutShortIsRefused() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        for text in ["", "GET /", "GET / HTTP/1.1\r\nContent-Length: 5\r\n\r\nabc"] {
            let client = try #require(await Client(port))
            await client.send(text)
            client.finishSending()
            #expect(await client.readAll()?.hasPrefix("HTTP/1.1 400 ") == true, "\(text)")
        }
        await server.stop()
    }

    /// The client is still sending when it is refused: it must read why.
    @Test func aRequestTooLargeIsRefused() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        let body = String(repeating: "a", count: 1_000_000)
        #expect(await Client(port)?.ask("POST / HTTP/1.1\r\nContent-Length: 1000000\r\n\r\n" + body).hasPrefix("HTTP/1.1 413 ") == true)
        #expect(await Client(port)?.ask("GET / HTTP/1.1\r\nX: " + body).hasPrefix("HTTP/1.1 413 ") == true)
        await server.stop()
    }

    /// Hung up on at once, an HTTP client still sending would sometimes report
    /// a lost connection instead of the refusal.
    @Test func anHTTPClientReadsWhyItIsRefused() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.httpMethod = "POST"
        request.httpBody = Data(count: 3_000_000)
        for _ in 0..<100 {
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 413)
        }
        await server.stop()
    }

    @Test func aSlowRequestIsHungUpOn() async throws {
        let server = server(.init(maxConnections: 1, request: .milliseconds(300)))
        let port = try await server.start(port: 0)
        let slow = try #require(await Client(port))
        let start = ContinuousClock.now
        await slow.send("GET / HTTP/1.1\r\nHost: ")
        #expect(await slow.readAll() == "")
        #expect(ContinuousClock.now - start < .seconds(3))
        // Its place, the only one, is free again.
        #expect(await askUntilServed(port).hasPrefix("HTTP/1.1 200 "))
        await server.stop()
    }

    @Test func onlySoManyConnectionsAreOpen() async throws {
        let server = server(.init(maxConnections: 8))
        let port = try await server.start(port: 0)
        var idle: [Client] = []
        for _ in 0..<8 { idle.append(try #require(await Client(port))) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await Client(port)?.ask(Self.hello) == "")
        idle.removeLast()
        #expect(await askUntilServed(port).hasPrefix("HTTP/1.1 200 "))
        #expect(idle.count == 7)
        await server.stop()
    }

    /// An answer that never comes must not hold a place for ever.
    @Test func anAnswerThatNeverComesFreesItsPlace() async throws {
        let server = LoopbackServer(limits: .init(maxConnections: 1, reply: .milliseconds(300))) { request in
            if request.method == "WAIT" { try? await Task.sleep(for: .seconds(60)) }
            return HTTPResponse(status: 200)
        }
        let port = try await server.start(port: 0)
        #expect(await Client(port)?.ask("WAIT / HTTP/1.1\r\n\r\n") == "")
        #expect(await askUntilServed(port).hasPrefix("HTTP/1.1 200 "))
        await server.stop()
    }

    /// Turned off, nothing listens and nobody stays connected; turned on
    /// again at once, it answers on the same port.
    @Test func itStopsAndStartsAgainOnTheSamePort() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        for _ in 0..<20 {
            #expect(await Client(port)?.ask(Self.hello).hasPrefix("HTTP/1.1 200 ") == true)
            let idle = try #require(await Client(port))
            try await Task.sleep(for: .milliseconds(20))
            await server.stop()
            #expect(await Client(port) == nil)
            #expect(await idle.readAll() == "")
            #expect(try await server.start(port: port) == port)
        }
        await server.stop()
    }

    @Test func aPortTakenByAnotherProgramIsReported() async throws {
        let other = try #require(Listener.anywhere())
        let server = MCPServer(version: "1", tunnels: FakeTunnels())
        var (settings, _) = MCPSettings.create()
        settings.port = other.port
        await #expect(throws: MCPServerError.portInUse(other.port)) { try await server.start(settings) }
        // Nothing half-open: once the port is free, it starts.
        other.close()
        try await server.start(settings)
        #expect(await Client(other.port) != nil)
        await server.stop()
    }

    /// While Skluz listens, no other program can share its port.
    @Test func thePortIsNotShared() async throws {
        let server = server()
        let port = try await server.start(port: 0)
        #expect(Listener(port: port, shared: true) == nil)
        await server.stop()
    }

    // MARK: - The MCP server on its port

    @Test func theServerAnswersOnItsPort() async throws {
        let server = MCPServer(version: "1.2.0", tunnels: FakeTunnels([Fixture.tunnel("VLLM")]))
        var (settings, token) = MCPSettings.create()
        settings.port = try #require(Listener.anywhere()).releasedPort
        try await server.start(settings)

        func ask(_ token: String?) async throws -> (status: Int?, text: String) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(settings.port)/mcp")!)
            request.httpMethod = "POST"
            request.httpBody = Data(#"""
                {"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"list_tunnels","arguments":{},"_meta":{\#
                "io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
                """#.utf8)
            for (name, value) in ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": "list_tunnels"] {
                request.setValue(value, forHTTPHeaderField: name)
            }
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode, String(decoding: data, as: UTF8.self))
        }
        let refused = try await ask(nil)
        #expect(refused.status == 401 && refused.text.isEmpty)
        let list = try await ask(token)
        #expect(list.status == 200 && list.text.contains("1 tunnel, 1 actif.") && list.text.contains(#""id":7"#))

        await server.stop()
        await #expect(throws: URLError.self) { try await ask(token) }
    }

    /// A place freed by a client is seen a moment later by the server.
    private func askUntilServed(_ port: UInt16) async -> String {
        for _ in 0..<50 {
            if let answer = await Client(port)?.ask(Self.hello), !answer.isEmpty { return answer }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ""
    }
}

/// A plain TCP client, which sends exactly what it is told.
private final class Client: @unchecked Sendable {
    private let fd: Int32

    init?(_ port: UInt16, address: String = "127.0.0.1") async {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var target = sockaddr_in.make(address, port)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard sockaddr_in.with(&target, { connect(fd, $0, $1) }) == 0 else {
            close(fd)
            return nil
        }
        self.fd = fd
    }

    deinit { close(fd) }

    func send(_ text: String) async {
        await onAThread { [fd] in
            let bytes = Array(text.utf8)
            var sent = 0
            while sent < bytes.count {
                let count = bytes[sent...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                guard count > 0 else { return }
                sent += count
            }
        }
    }

    func finishSending() { shutdown(fd, SHUT_WR) }

    /// Until the server hangs up, `nil` if it has not after 5 s.
    func readAll() async -> String? {
        await onAThread { [fd] in
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count < 0, errno == EAGAIN { return nil }
                guard count > 0 else { return String(decoding: data, as: UTF8.self) }
                data.append(contentsOf: buffer[..<count])
            }
        }
    }

    /// Sends and reads at once, as an HTTP client does: up to the announced
    /// length, or until the server hangs up.
    func ask(_ text: String) async -> String {
        async let sending: Void = send(text)
        let answer = await onAThread { [fd] in
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer[..<count])
                let text = String(decoding: data, as: UTF8.self)
                if let length = text.firstMatch(of: /Content-Length: ([0-9]+)/).flatMap({ Int($0.1) }),
                   let end = data.firstRange(of: Data("\r\n\r\n".utf8)), data.count >= end.upperBound + length { break }
            }
            shutdown(fd, SHUT_RDWR)
            return String(decoding: data, as: UTF8.self)
        }
        await sending
        return answer
    }

    /// This Mac's address on its network, if it has one.
    static let networkAddress: String? = {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for interface in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let interface = interface?.pointee, let address = interface.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET), interface.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }()
}

/// Another program holding a port.
private final class Listener {
    private var fd: Int32
    let port: UInt16

    /// Below the ports macOS gives to outgoing connections: a number used by
    /// one of them, on any address, is refused to the server.
    static func anywhere() -> Listener? {
        (0..<20).lazy.compactMap { _ in Listener(port: .random(in: 20_000..<49_000)) }.first
    }

    /// `shared`: with every option that asks for a port already taken.
    init?(port: UInt16, shared: Bool = false) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in.make("127.0.0.1", port)
        if shared {
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))
        }
        self.port = port
        let fd = fd
        guard sockaddr_in.with(&address, { bind(fd, $0, $1) }) == 0, listen(fd, 5) == 0 else {
            close()
            return nil
        }
    }

    deinit { close() }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
    }

    /// A port nobody uses any more.
    var releasedPort: UInt16 {
        close()
        return port
    }
}

private extension sockaddr_in {
    static func make(_ address: String, _ port: UInt16) -> sockaddr_in {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &target.sin_addr)
        return target
    }

    static func with(_ address: inout sockaddr_in, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}

/// Blocking socket calls, kept off Swift's own threads.
private func onAThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: work()) }
    }
}
