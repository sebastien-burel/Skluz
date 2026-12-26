import Foundation
import SkluzCore
import Testing
import os
@testable import SkluzMCP

/// What the three commands do, and what they tell of it: never a success when
/// the tunnel carries nothing (`docs/PLAN_MCP.md`, phase 4).
@Suite(.timeLimit(.minutes(1)))
struct TunnelPilotTests {

    private let id = UUID()
    /// Free when each test begins, held to the end by the server it opens.
    private let port: Int

    init() throws {
        port = Int(try #require(Listener.anywhere()).releasedPort)
    }

    private func tunnel(_ phase: TunnelStatus.Phase, mode: TunnelMode = .system, type: TunnelType = .localForward,
                        enabled: Bool = true, error: BilingualText? = nil, listening: Bool? = nil, upFor: TimeInterval = 1,
                        autoStart: Bool = false) -> TunnelSnapshot {
        Fixture.tunnel("VLLM", id: id, mode: mode, type: type, localPort: port, enabled: enabled, phase: phase,
                       upFor: Fixture.now.timeIntervalSinceNow + upFor, error: error, listening: listening,
                       attempt: phase == .reconnecting ? 2 : nil, autoStart: autoStart)
    }

    private func pilot(_ tunnels: FakeTunnels, patience: Duration = .seconds(10)) -> TunnelPilot {
        TunnelPilot(tunnels: tunnels, patience: .init(start: patience, restart: patience, unseen: patience))
    }

    /// The tunnel opens during the action, on a server that `treat`s it.
    private func tunnels(_ before: TunnelSnapshot, _ after: TunnelSnapshot...,
                         treat: @escaping @Sendable (Int32) -> Void = { LocalServer.say("SSH-2.0\r\n", to: $0) }) -> FakeTunnels {
        let port = port
        return FakeTunnels([before], afterwards: .success(after.map { [$0] })) { _ = LocalServer(port: port, treat) }
    }

    private let works = "of this Mac reaches localhost:8000 on the server side, and the service reacts."

    // MARK: - Start

    @Test(arguments: [(TunnelStatus.Phase.stopped, TunnelMode.system, false), (.reconnecting, .system, true),
                      (.stopped, .session, true)])
    func aTunnelIsStarted(from phase: TunnelStatus.Phase, _ mode: TunnelMode, enabled: Bool) async throws {
        let before = tunnel(phase, mode: mode, enabled: enabled)
        let tunnels = tunnels(before, tunnel(.up, mode: mode))
        let answer = try await pilot(tunnels).start(before)
        #expect(answer.text.contains(#/^VLLM started in 0\.\d s\. A connection to port \d+ /#) && answer.text.contains(works), "\(answer)")
        #expect(!answer.isError && answer.result == "works")
        #expect(await tunnels.actions == ["start VLLM"])
    }

    /// Nothing to do, but the answer is still what the tunnel carries.
    @Test func aTunnelThatRunsIsNotStartedAgain() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        for phase in [TunnelStatus.Phase.up, .starting] {
            let tunnels = FakeTunnels([tunnel(phase)])
            let answer = try await pilot(tunnels).start(tunnel(phase))
            #expect(answer.text.hasPrefix("VLLM was already started. A connection to port ") && !answer.isError)
            #expect(await tunnels.actions.isEmpty)
        }
        let unconnected = FakeTunnels([tunnel(.up, listening: false)])
        let answer = try await pilot(unconnected, patience: .milliseconds(300)).start(tunnel(.up, listening: false))
        #expect(answer.text.hasPrefix("VLLM was already started. Result: broken. ssh has been running for "
            + "") && answer.isError)
        #expect(answer.text.contains(", but another program answers on port \(port) of this Mac"))
        #expect(await unconnected.actions.isEmpty)
    }

    /// Enabling it would change its configuration.
    @Test func onlyTheUserEnablesASessionTunnel() async throws {
        let disabled = tunnel(.stopped, mode: .session, enabled: false)
        let tunnels = FakeTunnels([disabled])
        for (answer, done) in [(try await pilot(tunnels).start(disabled), "started"),
                               (try await pilot(tunnels).restart(disabled), "restarted")] {
            #expect(answer.text == "VLLM was not \(done). It is disabled in Skluz.\nTo do: the user must enable it "
                + "in Skluz; start_tunnel can then start it.")
            #expect(answer.isError)
        }
        #expect(await tunnels.actions.isEmpty)
    }

    // MARK: - The port is not free

    /// The probe would succeed against that program.
    @Test func aPortTakenByAnotherProgramStopsEverything() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        let text = "Port \(port) of this Mac is already taken by another program.\nTo do: stop that program (“lsof "
            + "-nP -iTCP:\(port) -sTCP:LISTEN” names it) or change the local port of the tunnel in Skluz, then try again."
        for before in [tunnel(.stopped, enabled: false), tunnel(.reconnecting), tunnel(.failed, mode: .session)] {
            let tunnels = FakeTunnels([before])
            let answer = try await pilot(tunnels).start(before)
            #expect(answer == CommandAnswer(text: "VLLM was not started. \(text)", isError: true, result: "not "
                + "started, blocked"))
            #expect(await tunnels.actions.isEmpty)
        }
        // Its ssh runs, but only on the other loopback address: it is left alone.
        for before in [tunnel(.up, mode: .session, listening: false), tunnel(.reconnecting)] {
            let tunnels = FakeTunnels([before])
            let answer = try await pilot(tunnels).restart(before)
            #expect(answer.text == "VLLM was not restarted. \(text)" && answer.isError)
            #expect(await tunnels.actions.isEmpty)
        }
    }

    /// `lsof` would only name an ssh, that Skluz launches again if it is killed.
    @Test func aPortTakenByAnotherTunnelNamesIt() async throws {
        _ = LocalServer(port: port) { _ in }
        let other = Fixture.tunnel("VLLM secours", localPort: port, listening: true)
        let tunnels = FakeTunnels([tunnel(.stopped, enabled: false), other])
        let answer = try await pilot(tunnels).start(tunnel(.stopped, enabled: false))
        #expect(answer.text == "VLLM was not started. Port \(port) of this Mac is already taken by another tunnel, "
            + "“VLLM secours”.\nTo do: stop that other tunnel with stop_tunnel or change the local port of one of "
            + "the two in Skluz, then try again.")
        #expect(answer.isError)
        #expect(await tunnels.actions.isEmpty)
    }

    /// Skluz launched its ssh between two looks: that port is its own.
    @Test func itsOwnSSHIsNotAnotherProgram() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        for listening in [true, nil] {
            let tunnels = FakeTunnels([tunnel(.up, listening: listening)])
            #expect(try await !pilot(tunnels).start(tunnel(.reconnecting)).isError)
            #expect(await tunnels.actions == ["start VLLM"])
        }
        // It holds the port, or it cannot be told: no reason to give up.
        for listening in [true, nil] {
            let tunnels = FakeTunnels([tunnel(.up, listening: listening)])
            #expect(try await !pilot(tunnels).restart(tunnel(.up, listening: listening)).isError)
            #expect(await tunnels.actions == ["restart VLLM"])
        }
    }

    // MARK: - Restart

    @Test func aTunnelIsRestarted() async throws {
        let before = tunnel(.up, listening: true)
        let tunnels = tunnels(before, tunnel(.starting), tunnel(.starting), tunnel(.up, listening: true))
        let answer = try await pilot(tunnels).restart(before)
        #expect(answer.text.contains(#/^VLLM restarted in \d\.\d s\. A connection to port \d+ /#) && answer.text.contains(works), "\(answer)")
        #expect(!answer.isError)
        #expect(await tunnels.actions == ["restart VLLM"])
    }

    /// The configuration is not touched: enabling it is for `start_tunnel`.
    @Test func aDisabledSystemTunnelIsNotRestarted() async throws {
        let disabled = tunnel(.stopped, enabled: false)
        let tunnels = FakeTunnels([disabled])
        let answer = try await pilot(tunnels).restart(disabled)
        #expect(answer.text == "VLLM was not restarted. It is disabled in Skluz.\nTo do: enable it with start_tunnel.")
        #expect(answer.isError)
        #expect(await tunnels.actions.isEmpty)
    }

    /// In both modes: whoever turns `start_tunnel` off wants nothing started.
    @Test func aStoppedTunnelIsNotRestarted() async throws {
        for stopped in [tunnel(.stopped, mode: .session), tunnel(.stopped, mode: .session, autoStart: true), tunnel(.stopped)] {
            let tunnels = FakeTunnels([stopped])
            #expect(try await pilot(tunnels).restart(stopped)
                    == CommandAnswer(text: "VLLM was not restarted. It is stopped.\nTo do: start it with start_tunnel.",
                                     isError: true, result: "not restarted, stopped"))
            #expect(await tunnels.actions.isEmpty)
        }
    }

    /// Given up, or between two attempts, is not stopped: that is what it repairs.
    @Test(arguments: [(TunnelStatus.Phase.failed, TunnelMode.session), (.reconnecting, .session), (.reconnecting, .system)])
    func aBrokenTunnelIsRestarted(from phase: TunnelStatus.Phase, _ mode: TunnelMode) async throws {
        let before = tunnel(phase, mode: mode)
        let tunnels = tunnels(before, tunnel(.up, mode: mode))
        #expect(try await !pilot(tunnels).restart(before).isError)
        #expect(await tunnels.actions == ["restart VLLM"])
    }

    // MARK: - What came of it

    /// It is looked at until it opens: ssh fails once, then connects.
    @Test func theTunnelIsGivenTime() async throws {
        let port = port
        let states = [tunnel(.starting), tunnel(.reconnecting, error: "Connection refused"), tunnel(.starting), tunnel(.up)]
        let tunnels = FakeTunnels([tunnel(.stopped)], afterwards: .success(states.map { [$0] })) {
            Task {
                try? await Task.sleep(for: .milliseconds(1200))
                _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
            }
        }
        let answer = try await pilot(tunnels).start(tunnel(.stopped))
        #expect(answer.text.contains(#/^VLLM started in 1\.[2-9] s\. /#) && !answer.isError, "\(answer)")
    }

    /// A program that listens on every address leaves this one to ssh, and
    /// answers in its place until then.
    @Test func whoeverAnswersBeforeSSHIsNotTheTunnel() async throws {
        let visits = OSAllocatedUnfairLock(initialState: 0), port = port
        let opening = Array(repeating: [tunnel(.up, listening: false)], count: 4)
        let tunnels = FakeTunnels([tunnel(.stopped)], afterwards: .success(opening + [[tunnel(.up, listening: true)]])) {
            _ = LocalServer(port: port) {
                visits.withLock { $0 += 1 }
                LocalServer.say("SSH-2.0\r\n", to: $0)
            }
        }
        #expect(try await !pilot(tunnels).start(tunnel(.stopped)).isError)
        #expect(visits.withLock { $0 } == 1)
    }

    /// Only for so long, and it then says that ssh goes on.
    @Test func aServerThatNeverAnswersIsAFailure() async throws {
        let pilot = TunnelPilot(tunnels: FakeTunnels([tunnel(.up)]),
                                patience: .init(start: .milliseconds(100), restart: .seconds(1)))
        let began = ContinuousClock.now
        let answer = try await pilot.restart(tunnel(.up))
        #expect(answer.text.contains(#/^VLLM restarted\. Result after 1 s: not established yet\. ssh has been running for \d+ s and still trying, /#), "\(answer)")
        #expect(answer.isError && answer.result == "not established yet")
        #expect(ContinuousClock.now - began < .seconds(4))
        #expect(try await pilot.start(tunnel(.up)).text.hasPrefix("VLLM was already started. Result after 0 s: not "
            + "established yet. "))
    }

    @Test func theLastErrorComesWithTheFailure() async throws {
        let refused = tunnel(.reconnecting, error: "ssh: connect to host h port 22: Connection refused")
        let waiting = try await pilot(FakeTunnels([refused]), patience: .seconds(1)).start(refused)
        #expect(waiting.text == "VLLM launched. Result after 1 s: broken. ssh stopped and Skluz is restarting it: "
            + "attempt 2. Last error:\n> ssh: connect to host h port 22: Connection refused\nTo do: fix the cause of "
            + "this error. Skluz keeps trying by itself; tunnel_logs gives the earlier lines.")
        #expect(waiting.isError)

        // Skluz has given up: no need to wait.
        let failed = tunnel(.failed, mode: .session, error: "Permission denied (publickey).")
        let began = ContinuousClock.now
        let over = try await pilot(FakeTunnels([failed])).start(failed)
        #expect(over.text == "VLLM launched. Result: broken. ssh is not running and Skluz no longer tries to start "
            + "it. Last error:\n> Permission denied (publickey).\nTo do: fix the cause of this error, then restart "
            + "the tunnel with restart_tunnel. tunnel_logs gives the earlier lines.")
        #expect(over.isError)
        #expect(ContinuousClock.now - began < .seconds(2))
    }

    /// Answered at once, and never with a word that leads to approving a key.
    @Test func aHostKeyIsLeftToTheUser() async throws {
        for (phase, advice) in [(TunnelStatus.Phase.hostKeyUnknown, "the user must approve it themselves"),
                                (.hostKeyChanged, "approve nothing")] {
            let began = ContinuousClock.now
            let answer = try await pilot(FakeTunnels([tunnel(phase)])).restart(tunnel(phase))
            #expect(answer.text.hasPrefix("VLLM restarted. Result: blocked. The host key of serveur.exemple.fr "))
            #expect(answer.text.contains("To do: \(advice)") && answer.isError)
            #expect(ContinuousClock.now - began < .seconds(2))
        }
    }

    /// Connected, but leading nowhere: this is no success either.
    @Test func aTunnelThatCarriesNothingIsAFailure() async throws {
        let before = tunnel(.stopped, enabled: false)
        let refusing = tunnels(before, tunnel(.up)) { _ in }
        let refused = try await pilot(refusing).start(before)
        #expect(refused.text.hasPrefix("VLLM launched. Result: broken. The tunnel is established, but leads nowhere. "))
        #expect(refused.isError)
    }

    /// Relaunching has just been done: it is not advised again.
    @Test func aServiceThatDoesNotReactIsAFailure() async throws {
        let before = tunnel(.stopped, enabled: false)
        let holding = tunnels(before, tunnel(.up)) { _ in Thread.sleep(forTimeInterval: 10) }
        let silent = try await pilot(holding).start(before)
        #expect(silent.text == "VLLM launched. Result: uncertain. The tunnel is established, but nothing reacts at "
            + "the other end. ssh has only just connected: the service localhost:8000 is probably stuck, or "
            + "serveur.exemple.fr cannot reach it.\nTo do: check from serveur.exemple.fr that localhost:8000 "
            + "answers, before restarting again.")
        #expect(silent.isError)
    }

    /// By the user, from the menu, or by itself: ssh ended without an error.
    @Test func aTunnelStoppedMeanwhileIsAFailure() async throws {
        for after in [tunnel(.stopped), tunnel(.stopped, enabled: false)] {
            let tunnels = FakeTunnels([tunnel(.stopped)], afterwards: .success([[after]]))
            let answer = try await pilot(tunnels).start(tunnel(.stopped))
            #expect(answer.text == "VLLM launched. Result: stopped. ssh ended by itself, or someone stopped the "
                + "tunnel in the meantime.\nTo do: read tunnel_logs before trying again.")
            #expect(answer.isError)
        }
    }

    /// Nothing listens on this Mac: ssh is only given time to fail.
    @Test func aRemoteForwardIsNotSaidToWork() async throws {
        let before = tunnel(.stopped, mode: .session, type: .remoteForward)
        func pilot(_ after: TunnelSnapshot) -> TunnelPilot {
            TunnelPilot(tunnels: FakeTunnels([before], afterwards: .success([[after]])), patience: .init(unseen: .seconds(1)))
        }
        let up = try await pilot(tunnel(.up, mode: .session, type: .remoteForward)).start(before)
        #expect(up.text.hasPrefix("VLLM launched. Result after 1 s: cannot be checked from here. ssh has been "
            + "running for ") && !up.isError)
        let failed = try await pilot(tunnel(.failed, mode: .session, type: .remoteForward, error: "remote port forwarding failed"))
            .start(before)
        #expect(failed.text.contains("\n> remote port forwarding failed\n") && failed.isError)
    }

    @Test func aProxyWorksOnceItsPortIsOpen() async throws {
        let before = tunnel(.stopped, mode: .session, type: .dynamic)
        let tunnels = tunnels(before, tunnel(.up, mode: .session, type: .dynamic, listening: true), treat: LocalServer.readToTheEnd)
        let answer = try await pilot(tunnels).start(before)
        #expect(answer.text.contains(#/^VLLM started in 0\.\d s\. The SOCKS proxy answers on port /#) && !answer.isError, "\(answer)")
    }

    /// The service was out of reach for a moment, or for good.
    @Test func aTunnelOutOfSightIsWaitedFor() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        let back = FakeTunnels([], afterwards: .success([[], [], [tunnel(.up)]]))
        #expect(try await !pilot(back).restart(tunnel(.up)).isError)
        let gone = FakeTunnels([], service: .unreachable(nil))
        await #expect { try await pilot(gone, patience: .milliseconds(300)).restart(tunnel(.up)) } throws: {
            $0.localizedDescription == "No tunnel is named “VLLM”. Skluz has none. System tunnels are missing from "
                + "this list. System service unreachable."
        }
    }

    /// What the daemon refuses is told as it says it.
    @Test func aRefusedActionIsNotFollowed() async throws {
        let refusal = DaemonClientError.refused("Only the administrators of this Mac can make changes.")
        let tunnels = FakeTunnels([tunnel(.up)], afterwards: .failure(refusal))
        await #expect(throws: refusal) { try await pilot(tunnels).restart(tunnel(.up)) }
        await #expect(throws: refusal) { try await pilot(tunnels).stop(tunnel(.up)) }
        await #expect(throws: refusal) { try await pilot(tunnels).start(tunnel(.reconnecting)) }
        #expect(await tunnels.reads == 0)
    }

    // MARK: - Stop

    /// The model must not promise what will not last.
    @Test func aStopSaysWhetherItLasts() async throws {
        let system = "Lasting stop: it is disabled and will stay so after the Mac restarts."
        let session = "Lasting stop: Skluz will not start it by itself."
        let brief = "Temporary stop: Skluz will start it by itself the next time it opens."
        for (before, after, text) in [
            (tunnel(.up), tunnel(.stopped, enabled: false), system),
            (tunnel(.reconnecting), tunnel(.stopped, enabled: false), system),
            (tunnel(.hostKeyChanged), tunnel(.stopped, enabled: false), system),
            (tunnel(.stopped), tunnel(.stopped, enabled: false), system),
            (tunnel(.up, mode: .session), tunnel(.stopped, mode: .session), session),
            // It had failed: its state stays, and nothing runs.
            (tunnel(.failed, mode: .session), tunnel(.failed, mode: .session), session),
            (tunnel(.up, mode: .session, autoStart: true), tunnel(.stopped, mode: .session, autoStart: true), brief),
            (tunnel(.up, mode: .session, enabled: false, autoStart: true), tunnel(.stopped, mode: .session, enabled: false), session)
        ] {
            let tunnels = FakeTunnels([before], afterwards: .success([[after]]))
            #expect(try await pilot(tunnels).stop(before) == CommandAnswer(text: "VLLM stopped. "
                + "\(text)", result: "stopped"))
            #expect(await tunnels.actions == ["stop VLLM"])
        }
        #expect(!tunnel(.up, autoStart: true).startsWithApp)
        for (stopped, text) in [(tunnel(.stopped, enabled: false), system), (tunnel(.stopped, mode: .session), session),
                                (tunnel(.stopped, mode: .session, autoStart: true), brief)] {
            let tunnels = FakeTunnels([stopped])
            #expect(try await pilot(tunnels).stop(stopped) == CommandAnswer(text: "VLLM was already stopped. "
                + "\(text)", result: "already stopped"))
            #expect(await tunnels.actions.isEmpty)
        }
    }

    @Test func aTunnelStartedAgainIsNotStopped() async throws {
        for after in [tunnel(.starting), tunnel(.up), tunnel(.reconnecting)] {
            let answer = try await pilot(FakeTunnels([tunnel(.up)], afterwards: .success([[after]]))).stop(tunnel(.up))
            #expect(answer.text == "VLLM is not stopped: someone started it again in the meantime." && answer.isError)
        }
        let gone = FakeTunnels([tunnel(.up)], afterwards: .success([[]]))
        await #expect(throws: TunnelLookup.Failure.self) { try await pilot(gone).stop(tunnel(.up)) }
    }
}
