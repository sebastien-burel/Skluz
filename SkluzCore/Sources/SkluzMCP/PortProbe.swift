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
        // Blocking calls, kept off Swift's own threads.
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: observe(address, port, watching, reacting, waiting))
            }
        }
    }

    private static func observe(_ address: String, _ port: Int, _ watching: Duration, _ reacting: Duration,
                                _ waiting: Duration) -> Outcome {
        guard let fd = open(address, port, within: watching) else { return .shut }
        defer { close(fd) }
        if isReady(fd, POLLIN, within: watching) { return hasData(fd) ? .spoke : .hungUp }
        shutdown(fd, SHUT_WR)
        if isReady(fd, POLLIN, within: reacting) { return hasData(fd) ? .spoke : .hungUpInReturn }
        return isReady(fd, POLLIN, within: waiting) && hasData(fd) ? .spoke : .silent
    }

    /// A connected socket. Plain sockets know nothing of proxies, which must
    /// not see this connection.
    private static func open(_ address: String, _ port: Int, within limit: Duration) -> Int32? {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, String(port), &hints, &list) == 0, let target = list?.pointee else { return nil }
        defer { freeaddrinfo(list) }
        let fd = socket(target.ai_family, target.ai_socktype, 0)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        if connect(fd, target.ai_addr, target.ai_addrlen) == 0 || errno == EINPROGRESS,
           isReady(fd, POLLOUT, within: limit) {
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 { return fd }
        }
        close(fd)
        return nil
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
