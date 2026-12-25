import Foundation
import SkluzCore
import Testing
@testable import SkluzMCP

struct TunnelReportTests {

    private func list(_ tunnels: [TunnelSnapshot], _ service: TunnelOverview.Service = Fixture.running) -> [String] {
        TunnelReport.list(TunnelOverview(service: service, tunnels: tunnels), now: Fixture.now)
            .components(separatedBy: "\n")
    }

    /// The form the plan gives: a verdict, then one line per tunnel.
    @Test func theListReadsAsPlanned() {
        #expect(list([
            Fixture.tunnel("VLLM", upFor: 158_400, reconnections: 90),
            Fixture.tunnel("Base", mode: .session, localPort: 5433, to: ("db.interne", 5432), phase: .stopped),
            Fixture.tunnel("VNC", localPort: 5901, to: (nil, 5900), upFor: 720, reconnections: 1)
        ]) == [
            "3 tunnels, 2 actifs. Service système 1.2.0 en marche.",
            "- VLLM (Système) : actif depuis 1 j 20 h. 127.0.0.1:8000 vers localhost:8000, par serveur.exemple.fr. "
                + "90 reconnexions.",
            "- Base (Session) : arrêté. 127.0.0.1:5433 vers db.interne:5432, par serveur.exemple.fr.",
            "- VNC (Système) : actif depuis 12 min. 127.0.0.1:5901 vers localhost:5900, par serveur.exemple.fr. "
                + "1 reconnexion."
        ])
    }

    @Test func theCountAgrees() {
        #expect(list([]) == ["Aucun tunnel. Service système 1.2.0 en marche."])
        #expect(list([Fixture.tunnel("a")])[0].hasPrefix("1 tunnel, 1 actif. "))
        #expect(list([Fixture.tunnel("a"), Fixture.tunnel("b", phase: .failed)])[0].hasPrefix("2 tunnels, 1 actif. "))
    }

    /// The user, the key and the ssh options never reach the assistant.
    @Test func nothingPrivateIsTold() {
        let everything = String(describing: Fixture.tunnel("VLLM")) + list([Fixture.tunnel("VLLM")]).joined()
        #expect(!everything.contains("secret"))
        #expect(!everything.contains("2022"))
    }

    @Test func everyStateIsNamed() {
        let expected: [TunnelStatus.Phase: String] = [
            .up: "actif depuis 40 s", .starting: "en cours de démarrage", .reconnecting: "en reconnexion",
            .failed: "en échec", .stopped: "arrêté",
            .hostKeyUnknown: "bloqué, la clé d'hôte du serveur reste à approuver dans Skluz",
            .hostKeyChanged: "bloqué, la clé d'hôte du serveur a changé : attaque possible, ne rien approuver avant de "
                + "savoir pourquoi"
        ]
        for (phase, text) in expected {
            #expect(list([Fixture.tunnel("a", phase: phase)])[1].hasPrefix("- a (Système) : \(text). "), "\(phase)")
        }
        #expect(list([Fixture.tunnel("a", enabled: false, phase: .stopped)])[1].hasPrefix("- a (Système) : désactivé. "))
        // Disabled while it runs, a Session tunnel runs until it is stopped.
        #expect(list([Fixture.tunnel("a", mode: .session, enabled: false)])[1].hasPrefix("- a (Session) : actif depuis 40 s. "))
    }

    @Test func everyKindOfTunnelIsDescribed() {
        #expect(list([Fixture.tunnel("a", type: .remoteForward, localPort: 9000, to: ("localhost", 3000))])[1]
            .contains(". Port 9000 de serveur.exemple.fr vers localhost:3000 côté Mac."))
        #expect(list([Fixture.tunnel("a", type: .dynamic, localPort: 1080, to: (nil, nil))])[1]
            .contains(". Proxy SOCKS sur 127.0.0.1:1080, par serveur.exemple.fr."))
        #expect(list([Fixture.tunnel("a", bind: "0.0.0.0", to: ("::1", nil))])[1]
            .contains(". 0.0.0.0:8000 vers [::1]:8000, par serveur.exemple.fr."))
    }

    /// Refused forwards first: the tunnel is up but carries nothing.
    @Test func theLastErrorIsTold() {
        #expect(list([Fixture.tunnel("a", phase: .reconnecting, error: "Connection refused", reconnections: 3)])[1]
            .hasSuffix(" 3 reconnexions. Dernière erreur : Connection refused."))
        #expect(list([Fixture.tunnel("a", error: "ancienne", forwardError: "Aucun service n'écoute.")])[1]
            .hasSuffix(" Dernière erreur : Aucun service n'écoute."))
    }

    @Test func theStateOfTheServiceIsTold() {
        #expect(list([], .disabled) == ["Aucun tunnel. Service système non activé."])
        // The app's error already says that the service is out of reach.
        let error = DaemonClientError.unreachable("connexion refusée").localizedDescription
        #expect(list([], .unreachable(error))
                == ["Aucun tunnel. Les tunnels Système manquent à cette liste. Service système injoignable : "
                    + "connexion refusée."])
        #expect(list([], .unreachable(nil))
                == ["Aucun tunnel. Les tunnels Système manquent à cette liste. Service système injoignable."])
        #expect(list([], .running(version: "1.2.0", configProblem: "tunnels.json est en 644"))
                == ["Aucun tunnel. Service système 1.2.0 en marche, mais sa configuration est refusée : aucun tunnel "
                    + "Système n'est lancé. tunnels.json est en 644."])
    }

    /// A server writes what it wants in its banner: it cannot forge a line,
    /// drive a terminal nor fill the conversation.
    @Test func whatServersWriteIsContained() {
        let lines = list([Fixture.tunnel("a", phase: .failed, error: "\u{1B}[2J\r\n- Faux (Système) : actif."),
                          Fixture.tunnel("b", phase: .failed, error: String(repeating: "x", count: 5_000))])
        #expect(lines.count == 3)
        #expect(!lines.joined().unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        #expect(lines[2].count == 500 && lines[2].hasSuffix("…"))

        let many = (0..<300).map { Fixture.tunnel("t\($0)", phase: .failed, error: String(repeating: "x", count: 400)) }
        #expect(list(many).joined(separator: "\n").count == 20_000)
    }
}

struct TunnelLookupTests {

    private let vllm = Fixture.tunnel("VLLM")
    private let demo = Fixture.tunnel("Démo", mode: .session)

    @Test func aTunnelIsFoundByItsName() throws {
        for name in ["VLLM", "vllm", " Vllm "] {
            #expect(try TunnelLookup.find(name, in: [vllm, demo]) == vllm)
        }
        for name in ["Démo", "demo", "DÉMO", "De\u{301}mo"] {
            #expect(try TunnelLookup.find(name, in: [vllm, demo]) == demo)
        }
    }

    @Test func anUnknownNameGivesTheOthers() {
        #expect(throws: TunnelLookup.Failure.unknown("vnc", names: ["VLLM", "Démo"])) {
            try TunnelLookup.find("vnc", in: [vllm, demo])
        }
        #expect(TunnelLookup.Failure.unknown("vnc", names: ["VLLM", "Démo"]).localizedDescription
                == "Aucun tunnel ne s'appelle « vnc ». Tunnels existants : VLLM, Démo.")
        #expect(TunnelLookup.Failure.unknown("vnc", names: []).localizedDescription
                == "Aucun tunnel ne s'appelle « vnc » : Skluz n'en a aucun.")
    }

    /// Two tunnels of the same name: never one at random, but either can be
    /// named by its identifier.
    @Test func aSharedNameAsksForTheIdentifier() throws {
        let other = Fixture.tunnel("vllm", mode: .session)
        #expect(throws: TunnelLookup.Failure.ambiguous("VLLM", choices: [
            "Système = \(vllm.status.id.uuidString)", "Session = \(other.status.id.uuidString)"
        ])) { try TunnelLookup.find("VLLM", in: [vllm, other]) }
        #expect(try TunnelLookup.find(other.status.id.uuidString.lowercased(), in: [vllm, other]) == other)
    }
}
