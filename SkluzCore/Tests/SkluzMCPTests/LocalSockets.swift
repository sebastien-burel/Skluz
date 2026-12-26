import Darwin
import Foundation
@testable import SkluzMCP

/// Another program holding a port.
final class Listener {
    private var fd: Int32
    let port: UInt16

    /// Below the ports macOS gives to outgoing connections: a number used by
    /// one of them, on any address, is refused to the server.
    static func anywhere() -> Listener? {
        for _ in 0..<20 {
            if let listener = Listener(port: .random(in: 20_000..<49_000)) { return listener }
        }
        return nil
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

    /// Its descriptor, left open from now on.
    func keep() -> Int32 {
        defer { fd = -1 }
        return fd
    }

    /// A port nobody uses any more.
    var releasedPort: UInt16 {
        close()
        return port
    }
}

extension sockaddr_in {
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
func onAThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: work()) }
    }
}

/// Another program with its clients: `treat` gets each connection, closed when
/// it returns. It listens until the tests end: closed under the thread that
/// accepts, its descriptor could become the one of another test.
final class LocalServer: Sendable {
    let port: Int

    init?(port: Int? = nil, _ treat: @escaping @Sendable (Int32) -> Void) {
        guard let listener = port.map({ Listener(port: UInt16($0), shared: true) }) ?? Listener.anywhere() else { return nil }
        self.port = Int(listener.port)
        let fd = listener.keep()
        Thread.detachNewThread {
            while case let client = accept(fd, nil, nil), client >= 0 {
                Thread.detachNewThread {
                    treat(client)
                    Darwin.close(client)
                }
            }
        }
    }

    /// Reads until its client closes its side, as nearly every service does.
    static func readToTheEnd(_ fd: Int32) {
        var byte: UInt8 = 0
        while read(fd, &byte, 1) > 0 {}
    }

    static func say(_ text: String, to fd: Int32) {
        _ = write(fd, text, text.utf8.count)
    }
}
