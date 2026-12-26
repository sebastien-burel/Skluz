import Darwin
import Foundation

/// Connects to the local port of a tunnel and watches what becomes of the
/// connection, without sending a byte: that ssh runs does not tell whether the
/// tunnel carries anything (`docs/PLAN_MCP.md`, phase 3).
enum PortProbe {
    enum Outcome: Equatable {
        /// Nobody takes connections on this port.
        case shut
        /// Taken, then closed at once.
        case hungUp
        /// The other end sent something.
        case spoke
        /// Held until we closed our side, then closed in return: someone is
        /// there, for only the service knows that we did.
        case hungUpInReturn
        /// Held whatever we do, or closed too late to be an answer. A server
        /// that tries to reach a machine that is off does the same.
        case silent
    }

    /// `watching`: for the server to refuse, which takes one round trip.
    /// `reacting`: for the service to close once we closed our side, another.
    /// `waiting`: for a slower refusal, which ssh may then explain.
    static func run(_ address: String, _ port: Int, watching: Duration = .milliseconds(1500),
                    reacting: Duration = .seconds(1), waiting: Duration = .milliseconds(2500)) async -> Outcome {
        await onAThread { observe(address, port, watching, reacting, waiting) }
    }

    /// Whether another program holds this port, as ssh would find out.
    static func isTaken(_ address: String, _ port: Int) async -> Bool {
        await onAThread {
            withSocket(address, port) { fd, target in
                // As ssh does: the connections of its last run do not count.
                var one: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
                return bind(fd, target.ai_addr, target.ai_addrlen) != 0 && errno == EADDRINUSE
            } ?? false
        }
    }

    /// Blocking calls, kept off Swift's own threads.
    private static func onAThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: work()) }
        }
    }

    private static func observe(_ address: String, _ port: Int, _ watching: Duration, _ reacting: Duration,
                                _ waiting: Duration) -> Outcome {
        withSocket(address, port) { fd, target in
            guard connects(fd, target, within: watching) else { return .shut }
            if isReady(fd, POLLIN, within: watching) { return hasData(fd) ? .spoke : .hungUp }
            shutdown(fd, SHUT_WR)
            if isReady(fd, POLLIN, within: reacting) { return hasData(fd) ? .spoke : .hungUpInReturn }
            return isReady(fd, POLLIN, within: waiting) && hasData(fd) ? .spoke : .silent
        } ?? .shut
    }

    /// Plain sockets know nothing of proxies, which must not see what goes
    /// through a tunnel.
    private static func withSocket<T>(_ address: String, _ port: Int, _ use: (Int32, addrinfo) -> T) -> T? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &list) == 0, let target = list?.pointee else { return nil }
        defer { freeaddrinfo(list) }
        let fd = socket(target.ai_family, target.ai_socktype, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return use(fd, target)
    }

    private static func connects(_ fd: Int32, _ target: addrinfo, within limit: Duration) -> Bool {
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        guard connect(fd, target.ai_addr, target.ai_addrlen) == 0 || errno == EINPROGRESS,
              isReady(fd, POLLOUT, within: limit) else { return false }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }

    private static func isReady(_ fd: Int32, _ events: Int32, within limit: Duration) -> Bool {
        let deadline = ContinuousClock.now + limit
        while case let left = deadline - .now, left > .zero {
            var request = pollfd(fd: fd, events: Int16(events), revents: 0)
            if poll(&request, 1, Int32((left / .milliseconds(1)).rounded(.up))) > 0 { return true }
        }
        return false
    }

    /// Otherwise the connection is over.
    private static func hasData(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, 0) > 0
    }
}
