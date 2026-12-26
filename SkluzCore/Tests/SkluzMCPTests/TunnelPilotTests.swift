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
                        enabled: Bool = true, error: String? = nil, listening: Bool? = nil, upFor: TimeInterval = 1,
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

    private let works = "de ce Mac atteint localhost:8000 côté serveur, et le service y réagit."

    // MARK: - Start

    @Test(arguments: [(TunnelStatus.Phase.stopped, TunnelMode.system, false), (.reconnecting, .system, true),
                      (.stopped, .session, true)])
    func aTunnelIsStarted(from phase: TunnelStatus.Phase, _ mode: TunnelMode, enabled: Bool) async throws {
        let before = tunnel(phase, mode: mode, enabled: enabled)
        let tunnels = tunnels(before, tunnel(.up, mode: mode))
        let answer = try await pilot(tunnels).start(before)
        #expect(answer.text.contains(#/^VLLM démarré en 0,\d s\. Une connexion au port \d+ /#) && answer.text.contains(works), "\(answer)")
        #expect(!answer.isError && answer.result == "fonctionne")
        #expect(await tunnels.actions == ["start VLLM"])
    }

    /// Nothing to do, but the answer is still what the tunnel carries.
    @Test func aTunnelThatRunsIsNotStartedAgain() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        for phase in [TunnelStatus.Phase.up, .starting] {
            let tunnels = FakeTunnels([tunnel(phase)])
            let answer = try await pilot(tunnels).start(tunnel(phase))
            #expect(answer.text.hasPrefix("VLLM était déjà démarré. Une connexion au port ") && !answer.isError)
            #expect(await tunnels.actions.isEmpty)
        }
        let unconnected = FakeTunnels([tunnel(.up, listening: false)])
        let answer = try await pilot(unconnected, patience: .milliseconds(300)).start(tunnel(.up, listening: false))
        #expect(answer.text.hasPrefix("VLLM était déjà démarré. Résultat : en panne. ssh tourne depuis ") && answer.isError)
        #expect(answer.text.contains(", mais c'est un autre programme qui répond sur le port \(port) de ce Mac"))
        #expect(await unconnected.actions.isEmpty)
    }

    /// Enabling it would change its configuration.
    @Test func onlyTheUserEnablesASessionTunnel() async throws {
        let disabled = tunnel(.stopped, mode: .session, enabled: false)
        let tunnels = FakeTunnels([disabled])
        for (answer, done) in [(try await pilot(tunnels).start(disabled), "démarré"),
                               (try await pilot(tunnels).restart(disabled), "relancé")] {
            #expect(answer.text == "VLLM n'a pas été \(done). Il est désactivé dans Skluz.\nÀ faire : l'utilisateur doit "
                    + "l'activer dans Skluz ; start_tunnel peut ensuite le démarrer.")
            #expect(answer.isError)
        }
        #expect(await tunnels.actions.isEmpty)
    }

    // MARK: - The port is not free

    /// The probe would succeed against that program.
    @Test func aPortTakenByAnotherProgramStopsEverything() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        let text = "Le port \(port) de ce Mac est déjà pris par un autre programme.\nÀ faire : arrêter ce programme (« lsof "
            + "-nP -iTCP:\(port) -sTCP:LISTEN » le nomme) ou changer le port local du tunnel dans Skluz, puis recommencer."
        for before in [tunnel(.stopped, enabled: false), tunnel(.reconnecting), tunnel(.failed, mode: .session)] {
            let tunnels = FakeTunnels([before])
            let answer = try await pilot(tunnels).start(before)
            #expect(answer == CommandAnswer(text: "VLLM n'a pas été démarré. \(text)", isError: true, result: "pas démarré, bloqué"))
            #expect(await tunnels.actions.isEmpty)
        }
        // Its ssh runs, but only on the other loopback address: it is left alone.
        for before in [tunnel(.up, mode: .session, listening: false), tunnel(.reconnecting)] {
            let tunnels = FakeTunnels([before])
            let answer = try await pilot(tunnels).restart(before)
            #expect(answer.text == "VLLM n'a pas été relancé. \(text)" && answer.isError)
            #expect(await tunnels.actions.isEmpty)
        }
    }

    /// `lsof` would only name an ssh, that Skluz launches again if it is killed.
    @Test func aPortTakenByAnotherTunnelNamesIt() async throws {
        _ = LocalServer(port: port) { _ in }
        let other = Fixture.tunnel("VLLM secours", localPort: port, listening: true)
        let tunnels = FakeTunnels([tunnel(.stopped, enabled: false), other])
        let answer = try await pilot(tunnels).start(tunnel(.stopped, enabled: false))
        #expect(answer.text == "VLLM n'a pas été démarré. Le port \(port) de ce Mac est déjà pris par un autre tunnel, « VLLM "
                + "secours ».\nÀ faire : arrêter cet autre tunnel avec stop_tunnel ou changer le port local de l'un des deux "
                + "dans Skluz, puis recommencer.")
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
        #expect(answer.text.contains(#/^VLLM relancé en \d,\d s\. Une connexion au port \d+ /#) && answer.text.contains(works), "\(answer)")
        #expect(!answer.isError)
        #expect(await tunnels.actions == ["restart VLLM"])
    }

    /// The configuration is not touched: enabling it is for `start_tunnel`.
    @Test func aDisabledSystemTunnelIsNotRestarted() async throws {
        let disabled = tunnel(.stopped, enabled: false)
        let tunnels = FakeTunnels([disabled])
        let answer = try await pilot(tunnels).restart(disabled)
        #expect(answer.text == "VLLM n'a pas été relancé. Il est désactivé dans Skluz.\nÀ faire : l'activer avec start_tunnel.")
        #expect(answer.isError)
        #expect(await tunnels.actions.isEmpty)
    }

    /// In both modes: whoever turns `start_tunnel` off wants nothing started.
    @Test func aStoppedTunnelIsNotRestarted() async throws {
        for stopped in [tunnel(.stopped, mode: .session), tunnel(.stopped, mode: .session, autoStart: true), tunnel(.stopped)] {
            let tunnels = FakeTunnels([stopped])
            #expect(try await pilot(tunnels).restart(stopped)
                    == CommandAnswer(text: "VLLM n'a pas été relancé. Il est arrêté.\nÀ faire : le démarrer avec start_tunnel.",
                                     isError: true, result: "pas relancé, arrêté"))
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
        #expect(answer.text.contains(#/^VLLM démarré en 1,[2-9] s\. /#) && !answer.isError, "\(answer)")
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
        #expect(answer.text.contains(#/^VLLM relancé\. Résultat après 1 s : pas encore établi\. ssh tourne depuis \d+ s et essaie encore, /#), "\(answer)")
        #expect(answer.isError && answer.result == "pas encore établi")
        #expect(ContinuousClock.now - began < .seconds(4))
        #expect(try await pilot.start(tunnel(.up)).text.hasPrefix("VLLM était déjà démarré. Résultat après 0 s : pas encore établi. "))
    }

    @Test func theLastErrorComesWithTheFailure() async throws {
        let refused = tunnel(.reconnecting, error: "ssh: connect to host h port 22: Connection refused")
        let waiting = try await pilot(FakeTunnels([refused]), patience: .seconds(1)).start(refused)
        #expect(waiting.text == "VLLM lancé. Résultat après 1 s : en panne. ssh s'est arrêté et Skluz le relance : tentative 2. "
                + "Dernière erreur :\n> ssh: connect to host h port 22: Connection refused\nÀ faire : corriger la cause de cette "
                + "erreur. Skluz réessaie de lui-même ; tunnel_logs donne les lignes précédentes.")
        #expect(waiting.isError)

        // Skluz has given up: no need to wait.
        let failed = tunnel(.failed, mode: .session, error: "Permission denied (publickey).")
        let began = ContinuousClock.now
        let over = try await pilot(FakeTunnels([failed])).start(failed)
        #expect(over.text == "VLLM lancé. Résultat : en panne. ssh ne tourne pas et Skluz n'essaie plus de le lancer. Dernière "
                + "erreur :\n> Permission denied (publickey).\nÀ faire : corriger la cause de cette erreur, puis relancer le "
                + "tunnel avec restart_tunnel. tunnel_logs donne les lignes précédentes.")
        #expect(over.isError)
        #expect(ContinuousClock.now - began < .seconds(2))
    }

    /// Answered at once, and never with a word that leads to approving a key.
    @Test func aHostKeyIsLeftToTheUser() async throws {
        for (phase, advice) in [(TunnelStatus.Phase.hostKeyUnknown, "l'utilisateur doit l'approuver lui-même"),
                                (.hostKeyChanged, "ne rien approuver")] {
            let began = ContinuousClock.now
            let answer = try await pilot(FakeTunnels([tunnel(phase)])).restart(tunnel(phase))
            #expect(answer.text.hasPrefix("VLLM relancé. Résultat : bloqué. La clé d'hôte de serveur.exemple.fr "))
            #expect(answer.text.contains("À faire : \(advice)") && answer.isError)
            #expect(ContinuousClock.now - began < .seconds(2))
        }
    }

    /// Connected, but leading nowhere: this is no success either.
    @Test func aTunnelThatCarriesNothingIsAFailure() async throws {
        let before = tunnel(.stopped, enabled: false)
        let refusing = tunnels(before, tunnel(.up)) { _ in }
        let refused = try await pilot(refusing).start(before)
        #expect(refused.text.hasPrefix("VLLM lancé. Résultat : en panne. Le tunnel est établi, mais ne mène à rien. "))
        #expect(refused.isError)
    }

    /// Relaunching has just been done: it is not advised again.
    @Test func aServiceThatDoesNotReactIsAFailure() async throws {
        let before = tunnel(.stopped, enabled: false)
        let holding = tunnels(before, tunnel(.up)) { _ in Thread.sleep(forTimeInterval: 10) }
        let silent = try await pilot(holding).start(before)
        #expect(silent.text == "VLLM lancé. Résultat : incertain. Le tunnel est établi, mais rien ne réagit au bout. ssh vient "
                + "de se connecter : le service localhost:8000 est sans doute bloqué, ou serveur.exemple.fr n'arrive pas à le "
                + "joindre.\nÀ faire : vérifier depuis serveur.exemple.fr que localhost:8000 répond, avant toute nouvelle relance.")
        #expect(silent.isError)
    }

    /// By the user, from the menu, or by itself: ssh ended without an error.
    @Test func aTunnelStoppedMeanwhileIsAFailure() async throws {
        for after in [tunnel(.stopped), tunnel(.stopped, enabled: false)] {
            let tunnels = FakeTunnels([tunnel(.stopped)], afterwards: .success([[after]]))
            let answer = try await pilot(tunnels).start(tunnel(.stopped))
            #expect(answer.text == "VLLM lancé. Résultat : arrêté. ssh s'est terminé de lui-même, ou quelqu'un a arrêté le tunnel "
                    + "entre-temps.\nÀ faire : lire tunnel_logs avant de recommencer.")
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
        #expect(up.text.hasPrefix("VLLM lancé. Résultat après 1 s : non vérifiable d'ici. ssh tourne depuis ") && !up.isError)
        let failed = try await pilot(tunnel(.failed, mode: .session, type: .remoteForward, error: "remote port forwarding failed"))
            .start(before)
        #expect(failed.text.contains("\n> remote port forwarding failed\n") && failed.isError)
    }

    @Test func aProxyWorksOnceItsPortIsOpen() async throws {
        let before = tunnel(.stopped, mode: .session, type: .dynamic)
        let tunnels = tunnels(before, tunnel(.up, mode: .session, type: .dynamic, listening: true), treat: LocalServer.readToTheEnd)
        let answer = try await pilot(tunnels).start(before)
        #expect(answer.text.contains(#/^VLLM démarré en 0,\d s\. Le proxy SOCKS répond sur le port /#) && !answer.isError, "\(answer)")
    }

    /// The service was out of reach for a moment, or for good.
    @Test func aTunnelOutOfSightIsWaitedFor() async throws {
        _ = LocalServer(port: port) { LocalServer.say("SSH-2.0\r\n", to: $0) }
        let back = FakeTunnels([], afterwards: .success([[], [], [tunnel(.up)]]))
        #expect(try await !pilot(back).restart(tunnel(.up)).isError)
        let gone = FakeTunnels([], service: .unreachable(nil))
        await #expect { try await pilot(gone, patience: .milliseconds(300)).restart(tunnel(.up)) } throws: {
            $0.localizedDescription == "Aucun tunnel ne s'appelle « VLLM ». Skluz n'en a aucun. Les tunnels Système manquent à "
                + "cette liste. Service système injoignable."
        }
    }

    /// What the daemon refuses is told as it says it.
    @Test func aRefusedActionIsNotFollowed() async throws {
        let refusal = DaemonClientError.refused("Modification réservée aux administrateurs de ce Mac.")
        let tunnels = FakeTunnels([tunnel(.up)], afterwards: .failure(refusal))
        await #expect(throws: refusal) { try await pilot(tunnels).restart(tunnel(.up)) }
        await #expect(throws: refusal) { try await pilot(tunnels).stop(tunnel(.up)) }
        await #expect(throws: refusal) { try await pilot(tunnels).start(tunnel(.reconnecting)) }
        #expect(await tunnels.reads == 0)
    }

    // MARK: - Stop

    /// The model must not promise what will not last.
    @Test func aStopSaysWhetherItLasts() async throws {
        let system = "Arrêt durable : il est désactivé et le restera après un redémarrage du Mac."
        let session = "Arrêt durable : Skluz ne le démarrera pas de lui-même."
        let brief = "Arrêt provisoire : Skluz le démarrera de lui-même à son prochain lancement."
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
            #expect(try await pilot(tunnels).stop(before) == CommandAnswer(text: "VLLM arrêté. \(text)", result: "arrêté"))
            #expect(await tunnels.actions == ["stop VLLM"])
        }
        #expect(!tunnel(.up, autoStart: true).startsWithApp)
        for (stopped, text) in [(tunnel(.stopped, enabled: false), system), (tunnel(.stopped, mode: .session), session),
                                (tunnel(.stopped, mode: .session, autoStart: true), brief)] {
            let tunnels = FakeTunnels([stopped])
            #expect(try await pilot(tunnels).stop(stopped) == CommandAnswer(text: "VLLM était déjà arrêté. \(text)", result: "déjà arrêté"))
            #expect(await tunnels.actions.isEmpty)
        }
    }

    @Test func aTunnelStartedAgainIsNotStopped() async throws {
        for after in [tunnel(.starting), tunnel(.up), tunnel(.reconnecting)] {
            let answer = try await pilot(FakeTunnels([tunnel(.up)], afterwards: .success([[after]]))).stop(tunnel(.up))
            #expect(answer.text == "VLLM n'est pas arrêté : quelqu'un l'a démarré de nouveau entre-temps." && answer.isError)
        }
        let gone = FakeTunnels([tunnel(.up)], afterwards: .success([[]]))
        await #expect(throws: TunnelLookup.Failure.self) { try await pilot(gone).stop(tunnel(.up)) }
    }
}
