import Foundation
import Network

/// HTTP/1.1 on 127.0.0.1, one request per connection. No parameter allows
/// another address (`docs/PLAN_MCP.md`, security constraint 1).
actor LoopbackServer {
    /// What a client may cost before its token is checked (constraint 8).
    struct Limits: Sendable {
        var maxConnections = 8
        /// For the whole request to arrive.
        var request: Duration = .seconds(10)
        /// For the answer to be prepared: TyKaoz gives up at 60 s.
        var reply: Duration = .seconds(60)
        /// For the client to read it and hang up.
        var closing: Duration = .seconds(2)
    }

    private let limits: Limits
    private let handler: @Sendable (HTTPRequest) async -> HTTPResponse
    /// The port closed on its own, after it had opened.
    private let onFailure: @Sendable (NWError) -> Void
    private let queue = DispatchQueue(label: "net.haruni.skluz.mcp")
    private var listener: NWListener?
    private var opening: CheckedContinuation<UInt16, Error>?
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    init(limits: Limits = Limits(), onFailure: @escaping @Sendable (NWError) -> Void = { _ in },
         handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
        self.limits = limits
        self.onFailure = onFailure
        self.handler = handler
    }

    /// Returns once the port is open, with its number (0 asks for a free one).
    @discardableResult
    func start(port: UInt16) async throws -> UInt16 {
        await stop()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .init(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener

        let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        Task { [weak self] in
            for await state in states { await self?.changed(to: state, listener) }
        }
        return try await withCheckedThrowingContinuation {
            opening = $0
            listener.start(queue: queue)
        }
    }

    /// Returns once the port is closed: opening it again sooner would fail.
    func stop() async {
        guard let listener else { return }
        self.listener = nil
        opening?.resume(throwing: CancellationError())
        opening = nil
        for connection in connections.values { connection.cancel() }
        await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { state in
                if case .cancelled = state { continuation.resume() }
            }
            listener.cancel()
        }
    }

    private func changed(to state: NWListener.State, _ listener: NWListener) {
        guard listener === self.listener else { return }
        switch state {
        case .ready:
            opening?.resume(returning: listener.port?.rawValue ?? 0)
            opening = nil
        case .waiting(let error), .failed(let error):
            self.listener = nil
            listener.cancel()
            if let opening {
                self.opening = nil
                opening.resume(throwing: error)
            } else {
                onFailure(error)
            }
        default:
            break
        }
    }

    // MARK: - One connection

    private func accept(_ connection: NWConnection) {
        guard listener != nil, connections.count < limits.maxConnections else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        // Its place is free once it is closed, even if the answer never comes.
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { await self?.forget(id) }
            default: break
            }
        }
        connection.start(queue: queue)
        Task {
            await serve(connection)
            connection.cancel()
        }
    }

    private func forget(_ id: ObjectIdentifier) {
        connections[id] = nil
    }

    private func serve(_ connection: NWConnection) async {
        let response: HTTPResponse
        do {
            let request = try await within(limits.request, on: connection) { try await read(from: connection) }
            response = await within(limits.reply, on: connection) { await handler(request) }
        } catch let failure as HTTPFailure {
            response = HTTPResponse(status: failure == .tooLarge ? 413 : 400)
        } catch {
            return // Gone, or too slow.
        }
        try? await within(limits.closing, on: connection) {
            try await send(response.encoded, on: connection)
            // Hanging up first, with bytes left unread, would make the client
            // lose the answer.
            while try await receive(from: connection) != nil {}
        }
    }

    private func read(from connection: NWConnection) async throws -> HTTPRequest {
        var reader = HTTPRequestReader()
        while let data = try await receive(from: connection) {
            if let request = try reader.append(data) { return request }
        }
        throw HTTPFailure.malformed // The client stopped halfway.
    }

    /// Runs `work`, but hangs up on the client after `limit`: whatever was
    /// waiting for it then fails.
    private func within<T>(_ limit: Duration, on connection: NWConnection,
                           _ work: () async throws -> T) async rethrows -> T {
        let timeout = Task {
            try await Task.sleep(for: limit)
            connection.cancel()
        }
        defer { timeout.cancel() }
        return try await work()
    }

    /// The next bytes, `nil` once the client has closed its side.
    private func receive(from connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
