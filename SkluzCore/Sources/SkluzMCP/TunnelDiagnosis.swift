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
    var remedy: String?

    /// `seen` is what the probe saw, `nil` if there was nothing to probe, and
    /// `refused` whether the server refused a connection meanwhile, `nil` if
    /// it cannot be told: the state keeps a refusal for ten minutes, and alone
    /// would condemn a tunnel already repaired.
    init(of tunnel: TunnelSnapshot, seen: PortProbe.Outcome? = nil, refused: Bool? = nil, now: Date = Date()) {
        let status = tunnel.status
        switch status.phase {
        case .stopped where status.enabled:
            self.init(verdict: .stopped, facts: "", remedy: "le démarrer dans Skluz.")
        case .stopped:
            self.init(verdict: .stopped, facts: "Il est désactivé dans Skluz.",
                      remedy: tunnel.mode == .system ? "l'activer dans Skluz." : "l'activer dans Skluz, puis le démarrer.")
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
                      facts: "ssh s'est arrêté et Skluz le relance"
                          + (status.attempt.map { " : tentative \($0)." } ?? ".") + Self.lastError(status),
                      remedy: "corriger la cause de cette erreur. Skluz réessaie de lui-même ; tunnel_logs donne les "
                          + "lignes précédentes.")
        case .failed:
            self.init(verdict: .broken,
                      facts: "ssh ne tourne pas et Skluz n'essaie plus de le lancer." + Self.lastError(status),
                      remedy: "corriger la cause de cette erreur, puis relancer le tunnel dans Skluz. tunnel_logs donne "
                          + "les lignes précédentes.")
        case .up, .starting:
            self.init(running: tunnel, seen: seen, refused: refused, now: now)
        }
    }

    private init(verdict: Verdict, facts: String, remedy: String? = nil) {
        self.verdict = verdict
        self.facts = facts
        self.remedy = remedy
    }

    private static func lastError(_ status: TunnelStatus) -> String {
        status.lastError.map { " Dernière erreur :" + TunnelReport.sentence($0) } ?? ""
    }

    // MARK: - While ssh runs

    private init(running tunnel: TunnelSnapshot, seen: PortProbe.Outcome?, refused: Bool?, now: Date) {
        let status = tunnel.status, server = tunnel.server, port = status.localPort
        let running = "ssh tourne" + (status.since.map { " depuis \(StatusReport.uptime(from: $0, to: now))" } ?? "")

        switch seen {
        case nil:
            self.init(verdict: .unverifiable,
                      facts: "\(running), mais ce tunnel inverse écoute sur \(server) : il n'a pas de port sur ce Mac.",
                      remedy: "essayer le port \(port) depuis \(server).")
        case .shut:
            self.init(verdict: .connecting,
                      facts: "\(running), mais n'a pas encore ouvert le port \(port) de ce Mac : la connexion SSH n'est pas "
                          + "établie, \(server) est lent ou injoignable.",
                      remedy: "vérifier que \(server) est allumé et joignable depuis ce Mac, puis vérifier de nouveau le "
                          + "tunnel.")
        case _ where status.listening == false:
            self.init(verdict: .broken,
                      facts: "\(running), mais c'est un autre programme qui répond sur le port \(port) de ce Mac : ce qui "
                          + "s'y connecte n'atteint pas ce tunnel.",
                      remedy: "arrêter ce programme (« lsof -nP -iTCP:\(port) -sTCP:LISTEN » le nomme) ou changer le port "
                          + "local du tunnel dans Skluz, puis relancer le tunnel.")
        case _ where tunnel.type == .dynamic:
            self.init(verdict: .works,
                      facts: "Le proxy SOCKS répond sur le port \(port) de ce Mac. Ce qu'il permet de joindre dépend de "
                          + "\(server) et n'est pas vérifié.")
        case .spoke:
            self.init(reaching: tunnel)
        case .hungUpInReturn where refused != true:
            self.init(reaching: tunnel)
        case .silent where refused != true:
            self.init(verdict: .unsure,
                      facts: "Le tunnel est établi, mais rien ne réagit au bout : soit le service \(tunnel.destination) "
                          + "est bloqué, soit \(server) n'arrive pas à le joindre, soit la connexion à \(server) s'est "
                          + "coupée et ssh ne l'a pas encore remarqué.",
                      remedy: "vérifier de nouveau le tunnel dans deux minutes, le temps que ssh remarque une coupure. Si "
                          + "la réponse est la même, vérifier depuis \(server) que \(tunnel.destination) répond : relancer "
                          + "le tunnel n'y changera rien.")
        default:
            let reason = refused == false ? nil : status.forwardError
            self.init(verdict: .broken,
                      facts: "Le tunnel est établi, mais ne mène à rien."
                          + TunnelReport.sentence(reason ?? "La connexion est fermée aussitôt, sans que ssh dise pourquoi : "
                              + "aucun service n'écoute sur \(tunnel.destination), la clé n'a pas le droit d'y aller "
                              + "(permitopen), ou le service raccroche de lui-même"),
                      remedy: "agir côté serveur, sur \(server). Relancer le tunnel n'y changera rien.")
        }
    }

    private init(reaching tunnel: TunnelSnapshot) {
        self.init(verdict: .works,
                  facts: "Une connexion au port \(tunnel.status.localPort) de ce Mac atteint \(tunnel.destination) côté "
                      + "serveur, et le service y réagit. Si une application échoue encore, la cause est dans ce service "
                      + "ou dans l'application, pas dans le tunnel.")
    }
}
