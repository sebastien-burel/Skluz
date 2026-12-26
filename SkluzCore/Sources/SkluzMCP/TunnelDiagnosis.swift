import Foundation
import SkluzCore

/// What `check_tunnel` concludes: a verdict, the facts, then the remedy if
/// there is one (`docs/PLAN_MCP.md`, phase 3).
struct TunnelDiagnosis: Equatable {
    enum Verdict: String {
        case works = "fonctionne"
        case broken = "en panne"
        case connecting = "pas encore établi"
        case unsure = "incertain"
        case unverifiable = "non vérifiable d'ici"
        case blocked = "bloqué"
        case stopped = "arrêté"
    }

    let verdict: Verdict
    var facts = ""
    /// What ssh or the server said, which the facts then introduce.
    var quote: String?
    var remedy: String?
    /// Still being tried: the verdict may change by itself.
    var isPending = false

    /// An ssh launched since then has hardly had the time to lose its server.
    private static let recently: TimeInterval = 30

    /// `seen` is what the probe saw, `nil` if there was nothing to probe, and
    /// `refused` whether the server refused a connection meanwhile, `nil` if
    /// it cannot be told: the state keeps a refusal for ten minutes, and alone
    /// would condemn a tunnel already repaired. The remedies name the commands
    /// that the assistant `canControl`, or else the app.
    init(of tunnel: TunnelSnapshot, seen: PortProbe.Outcome? = nil, refused: Bool? = nil, canControl: Bool = false,
         now: Date = Date()) {
        let status = tunnel.status
        switch status.phase {
        case .stopped where status.enabled:
            self.init(verdict: .stopped, remedy: canControl ? "le démarrer avec start_tunnel." : "le démarrer dans Skluz.")
        case .stopped:
            self.init(disabled: tunnel.mode, canControl: canControl)
        case .hostKeyUnknown:
            self.init(verdict: .blocked,
                      facts: "La clé d'hôte de \(tunnel.server) n'est pas encore approuvée : ssh ne s'y connecte pas.",
                      remedy: "l'utilisateur doit l'approuver lui-même dans Skluz, en éditant le tunnel, après l'avoir "
                          + "comparée à celle du serveur.")
        case .hostKeyChanged:
            self.init(verdict: .blocked,
                      facts: "La clé d'hôte de \(tunnel.server) a changé : le serveur a été réinstallé, ou quelqu'un se "
                          + "fait passer pour lui.",
                      remedy: "ne rien approuver et n'effacer aucune clé connue avant que l'utilisateur sache pourquoi "
                          + "elle a changé.")
        case .reconnecting:
            self.init(verdict: .broken,
                      facts: "ssh s'est arrêté et Skluz le relance" + (status.attempt.map { " : tentative \($0)." } ?? ".")
                          + (status.lastError == nil ? "" : " Dernière erreur :"),
                      quote: status.lastError,
                      remedy: "corriger la cause de cette erreur. Skluz réessaie de lui-même ; tunnel_logs donne les "
                          + "lignes précédentes.",
                      isPending: true)
        case .failed:
            self.init(verdict: .broken,
                      facts: "ssh ne tourne pas et Skluz n'essaie plus de le lancer."
                          + (status.lastError == nil ? "" : " Dernière erreur :"),
                      quote: status.lastError,
                      remedy: "corriger la cause de cette erreur, puis \(Self.relaunching(canControl)). tunnel_logs donne "
                          + "les lignes précédentes.")
        case .up, .starting:
            self.init(running: tunnel, seen: seen, refused: refused, canControl: canControl, now: now)
        }
    }

    init(verdict: Verdict, facts: String = "", quote: String? = nil, remedy: String? = nil, isPending: Bool = false) {
        self.verdict = verdict
        self.facts = facts
        self.quote = quote
        self.remedy = remedy
        self.isPending = isPending
    }

    /// Only the user enables a Session tunnel: that changes its configuration.
    init(disabled mode: TunnelMode, canControl: Bool) {
        let remedy = switch (mode, canControl) {
        case (.system, true):   "l'activer avec start_tunnel."
        case (.system, false):  "l'activer dans Skluz."
        case (.session, true):  "l'utilisateur doit l'activer dans Skluz ; start_tunnel peut ensuite le démarrer."
        case (.session, false): "l'activer dans Skluz, puis le démarrer."
        }
        self.init(verdict: .stopped, facts: "Il est désactivé dans Skluz.", remedy: remedy)
    }

    private static func relaunching(_ canControl: Bool) -> String {
        canControl ? "relancer le tunnel avec restart_tunnel" : "relancer le tunnel dans Skluz"
    }

    static func freeing(_ port: Int) -> String {
        "arrêter ce programme (« lsof -nP -iTCP:\(port) -sTCP:LISTEN » le nomme) ou changer le port local du tunnel dans "
            + "Skluz"
    }

    // MARK: - While ssh runs

    private init(running tunnel: TunnelSnapshot, seen: PortProbe.Outcome?, refused: Bool?, canControl: Bool, now: Date) {
        let status = tunnel.status, server = tunnel.server, port = status.localPort
        let running = "ssh tourne" + (status.since.map { " depuis \(StatusReport.uptime(from: $0, to: now))" } ?? "")

        switch seen {
        case nil:
            self.init(verdict: .unverifiable,
                      facts: "\(running), mais ce tunnel inverse écoute sur \(server) : il n'a pas de port sur ce Mac.",
                      remedy: "essayer le port \(port) depuis \(server).",
                      isPending: true)
        case .shut:
            self.init(verdict: .connecting,
                      facts: "\(running) et essaie encore, mais n'a pas ouvert le port \(port) de ce Mac : la connexion SSH "
                          + "n'est pas établie, \(server) est lent ou injoignable.",
                      remedy: "vérifier que \(server) est allumé et joignable depuis ce Mac, puis vérifier de nouveau le "
                          + "tunnel.",
                      isPending: true)
        case _ where status.listening == false:
            self.init(verdict: .broken,
                      facts: "\(running), mais c'est un autre programme qui répond sur le port \(port) de ce Mac : ce qui "
                          + "s'y connecte n'atteint pas ce tunnel.",
                      remedy: "\(Self.freeing(port)), puis \(Self.relaunching(canControl)).")
        case _ where tunnel.type == .dynamic:
            self.init(verdict: .works,
                      facts: "Le proxy SOCKS répond sur le port \(port) de ce Mac. Ce qu'il permet de joindre dépend de "
                          + "\(server) et n'est pas vérifié.")
        case .spoke:
            self.init(reaching: tunnel)
        case .hungUpInReturn where refused != true:
            self.init(reaching: tunnel)
        case .silent where refused != true:
            self.init(silent: tunnel, canControl: canControl, now: now)
        default:
            let reason = refused == false ? nil : status.forwardError
            self.init(verdict: .broken,
                      facts: "Le tunnel est établi, mais ne mène à rien. " + (reason == nil
                          ? "La connexion est fermée aussitôt, sans que ssh dise pourquoi : aucun service n'écoute sur "
                              + "\(tunnel.destination), la clé n'a pas le droit d'y aller (permitopen), ou le service "
                              + "raccroche de lui-même."
                          : "D'après la réponse du serveur :"),
                      quote: reason,
                      remedy: "agir côté serveur, sur \(server). Relancer le tunnel n'y changera rien.")
        }
    }

    /// Relaunching cures a cut that ssh has not noticed, and nothing else: it is
    /// not advised again right after it was done.
    private init(silent tunnel: TunnelSnapshot, canControl: Bool, now: Date) {
        let server = tunnel.server, destination = tunnel.destination
        let isRecent = tunnel.status.since.map { now.timeIntervalSince($0) <= Self.recently } ?? false
        let checking = "vérifier depuis \(server) que \(destination) répond"
        let causes = if isRecent {
            ". ssh vient de se connecter : le service \(destination) est sans doute bloqué, ou \(server) n'arrive pas à le "
                + "joindre."
        } else {
            " : soit le service \(destination) est bloqué, soit \(server) n'arrive pas à le joindre, soit la connexion à "
                + "\(server) s'est coupée et ssh ne l'a pas encore remarqué."
        }
        let remedy = if isRecent {
            "\(checking), avant toute nouvelle relance."
        } else if canControl {
            "relancer le tunnel avec restart_tunnel, ce qui règle une coupure. Si rien ne réagit ensuite, \(checking)."
        } else {
            "vérifier de nouveau le tunnel dans deux minutes, le temps que ssh remarque une coupure. Si la réponse est la "
                + "même, \(checking) : relancer le tunnel n'y changera rien."
        }
        self.init(verdict: .unsure, facts: "Le tunnel est établi, mais rien ne réagit au bout" + causes, remedy: remedy)
    }

    private init(reaching tunnel: TunnelSnapshot) {
        self.init(verdict: .works,
                  facts: "Une connexion au port \(tunnel.status.localPort) de ce Mac atteint \(tunnel.destination) côté "
                      + "serveur, et le service y réagit. Si une application échoue encore, la cause est dans ce service "
                      + "ou dans l'application, pas dans le tunnel.")
    }
}

extension TunnelControlling {
    /// The probe decides; the state, read again after it, explains.
    func diagnose(_ tunnel: TunnelSnapshot, canControl: Bool) async -> TunnelDiagnosis {
        guard let address = tunnel.localAddress, tunnel.isRunning else {
            return TunnelDiagnosis(of: tunnel, canControl: canControl)
        }
        let seen = await PortProbe.run(address, tunnel.status.localPort)
        // ssh has hung up: its supervisor reads why, or learns that it ended,
        // a moment later.
        try? await Task.sleep(for: .milliseconds(200))
        let after = await overview().tunnels.first { $0.status.id == tunnel.status.id } ?? tunnel
        // It has only just taken its port: whoever was seen there was not ssh.
        if tunnel.status.listening == false, after.status.listening == true {
            return await diagnose(after, canControl: canControl)
        }
        let refused = after.status.forwardErrors.map { $0 > tunnel.status.forwardErrors ?? 0 }
        return TunnelDiagnosis(of: after, seen: seen, refused: refused, canControl: canControl)
    }
}
