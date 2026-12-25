import Darwin
import Foundation
import Testing
@testable import SkluzMCP

/// Against real programs on this Mac, each treating its clients in its way.
@Suite(.timeLimit(.minutes(1)))
struct PortProbeTests {

    /// Shorter than in production, where it takes up to 5 s.
    private func probe(_ port: Int, on address: String = "127.0.0.1") async -> PortProbe.Outcome {
        await PortProbe.run(address, port, watching: .milliseconds(400), reacting: .milliseconds(500),
                            waiting: .milliseconds(100))
    }

    @Test func aPortNobodyListensOnIsShut() async throws {
        let port = Int(try #require(Listener.anywhere()).releasedPort)
        #expect(await probe(port) == .shut)
        #expect(await probe(port, on: "::1") == .shut)
        #expect(await probe(port, on: "nom.invalid") == .shut)
    }

    /// A refused forward: ssh takes the connection, then closes it.
    @Test func aConnectionClosedAtOnceIsToldAtOnce() async throws {
        let server = try #require(LocalServer { _ in })
        let start = ContinuousClock.now
        #expect(await PortProbe.run("127.0.0.1", server.port) == .hungUp)
        #expect(ContinuousClock.now - start < .seconds(1))
        // Within the time given to the server.
        let slow = try #require(LocalServer { _ in usleep(200_000) })
        #expect(await probe(slow.port) == .hungUp)
    }

    @Test func aServiceThatSpeaksIsHeard() async throws {
        let first = try #require(LocalServer { LocalServer.say("SSH-2.0-essai\r\n", to: $0) })
        #expect(await probe(first.port) == .spoke)
        let late = try #require(LocalServer { fd in
            LocalServer.readToTheEnd(fd)
            LocalServer.say("au revoir", to: fd)
        })
        #expect(await probe(late.port) == .spoke)
    }

    /// Most services wait for their client to speak: they show that they are
    /// there by closing once it has closed its side.
    @Test func aServiceThatWaitsIsHeardClosing() async throws {
        let server = try #require(LocalServer(LocalServer.readToTheEnd))
        #expect(await probe(server.port) == .hungUpInReturn)
    }

    /// What a server does while it tries to reach a machine that is off, or a
    /// program that no longer serves its clients.
    @Test func aConnectionHeldInSilenceIsNotTakenForAnAnswer() async throws {
        let server = try #require(LocalServer { _ in sleep(3) })
        #expect(await probe(server.port) == .silent)
        let stuck = try #require(Listener.anywhere())
        #expect(await probe(Int(stuck.port)) == .silent)
    }

    /// A server that gives up on a machine that is off, seconds later: with
    /// `LogLevel ERROR`, ssh does not say so.
    @Test func aConnectionClosedTooLateIsNotAnAnswer() async throws {
        let server = try #require(LocalServer { _ in sleep(1) })
        #expect(await PortProbe.run("127.0.0.1", server.port, watching: .milliseconds(200), reacting: .milliseconds(100),
                                    waiting: .seconds(5)) == .silent)
        // But a word, even late, only comes from the service.
        let slow = try #require(LocalServer { fd in
            sleep(1)
            LocalServer.say("bonjour", to: fd)
        })
        #expect(await PortProbe.run("127.0.0.1", slow.port, watching: .milliseconds(200), reacting: .milliseconds(100),
                                    waiting: .seconds(5)) == .spoke)
    }

    /// It only listens to the service: nothing is ever sent to it.
    @Test func nothingIsSent() async throws {
        let (received, continuation) = AsyncStream.makeStream(of: Int.self)
        let server = try #require(LocalServer { fd in
            var byte: UInt8 = 0
            continuation.yield(read(fd, &byte, 1))
        })
        #expect(await probe(server.port) == .hungUpInReturn)
        #expect(await received.first { _ in true } == 0)
    }

    /// Many at once, each on its own thread for a while.
    @Test func probesDoNotWaitForOneAnother() async throws {
        let server = try #require(LocalServer(LocalServer.readToTheEnd))
        let start = ContinuousClock.now
        await withTaskGroup(of: PortProbe.Outcome.self) { group in
            for _ in 0..<8 { group.addTask { await probe(server.port) } }
            for await outcome in group { #expect(outcome == .hungUpInReturn) }
        }
        #expect(ContinuousClock.now - start < .seconds(3))
    }
}
