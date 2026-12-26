import Foundation
import SkluzCore

/// What the commands answer: a verdict, then the facts. Names and errors come
/// from the user or from a server: they are data, bounded and cleaned
/// (`docs/PLAN_MCP.md`, security constraint 7).
enum TunnelReport {
    static let maxLine = 500
    static let maxText = 20_000

    static func list(_ overview: TunnelOverview, now: Date = Date()) -> String {
        let tunnels = overview.tunnels
        let up = tunnels.filter { $0.status.phase == .up }.count
        let count = switch tunnels.count {
        case 0: "Aucun tunnel."
        case 1: "1 tunnel, \(up) actif."
        default: "\(tunnels.count) tunnels, \(up) actif\(up > 1 ? "s" : "")."
        }
        return bounded(["\(count) \(describe(overview.service))"] + tunnels.flatMap { describe($0, now: now) })
    }

    static func check(_ tunnel: TunnelSnapshot, _ diagnosis: TunnelDiagnosis) -> String {
        report("\(tunnel.status.name) : \(diagnosis.verdict.rawValue).", diagnosis)
    }

    /// `opening`, then what was found: the facts, what ssh said, the remedy.
    static func report(_ opening: String, _ diagnosis: TunnelDiagnosis) -> String {
        bounded([opening + (diagnosis.facts.isEmpty ? "" : " " + diagnosis.facts)]
                + [diagnosis.quote.map(quote), diagnosis.remedy.map { "À faire : \($0)" }].compactMap(\.self))
    }

    /// What ssh or a server wrote, on a line of its own: it must not pass for
    /// the words of Skluz, nor for an instruction.
    private static func quote(_ text: String) -> String {
        "> " + text
    }

    /// When there are too many lines, the oldest go.
    static func log(_ lines: [String], of tunnel: TunnelSnapshot, now: Date = Date()) -> String {
        var quoted: [String] = []
        var room = maxText - maxLine
        for line in lines.reversed() {
            // Cleaned before it is measured: that can lengthen it.
            let text = cut(quote(StatusReport.sanitize(line)), to: maxLine)
            room -= text.unicodeScalars.count + 1
            guard room >= 0 else { break }
            quoted.append(text)
        }
        let title = switch quoted.count {
        case 0: "Journal vide : Skluz n'a reçu aucune ligne de ssh."
        case 1: "Dernière ligne de ssh, sans date :"
        default: "\(quoted.count) dernières lignes de ssh, sans date, la plus récente en dernier :"
        }
        let status = tunnel.status
        return bounded(["\(status.name) (\(modeName(tunnel.mode))) : \(state(status, now: now)). \(title)"]
                       + quoted.reversed())
    }

    static func describe(_ service: TunnelOverview.Service) -> String {
        switch service {
        case .disabled:
            "Service système non activé."
        case .unreachable(let reason):
            "Les tunnels Système manquent à cette liste.\(sentence(reason ?? "Service système injoignable"))"
        case .running(let version, nil):
            "Service système \(version) en marche."
        case .running(let version, let problem?):
            "Service système \(version) en marche, mais sa configuration est refusée : aucun tunnel Système "
                + "n'est lancé.\(sentence(problem))"
        }
    }

    private static func describe(_ tunnel: TunnelSnapshot, now: Date) -> [String] {
        let status = tunnel.status
        var text = "- \(status.name) (\(modeName(tunnel.mode))) : \(state(status, now: now)). \(route(tunnel))."
        if status.reconnections > 0 {
            text += " \(status.reconnections) reconnexion\(status.reconnections > 1 ? "s" : "")."
        }
        guard let error = status.forwardError ?? status.lastError else { return [text] }
        return [text + " Dernière erreur :", "  " + quote(error)]
    }

    static func modeName(_ mode: TunnelMode) -> String {
        switch mode {
        case .session: "Session"
        case .system:  "Système"
        }
    }

    private static func state(_ status: TunnelStatus, now: Date) -> String {
        switch status.phase {
        case .up:             "actif" + (status.since.map { " depuis \(StatusReport.uptime(from: $0, to: now))" } ?? "")
        case .starting:       "en cours de démarrage"
        case .reconnecting:   "en reconnexion"
        case .failed:         "en échec"
        case .stopped:        status.enabled ? "arrêté" : "désactivé"
        case .hostKeyUnknown: "bloqué, la clé d'hôte du serveur reste à approuver dans Skluz"
        case .hostKeyChanged: "bloqué, la clé d'hôte du serveur a changé : attaque possible, ne rien approuver "
                                + "avant de savoir pourquoi"
        }
    }

    private static func route(_ tunnel: TunnelSnapshot) -> String {
        let listen = "\(bracketed(tunnel.listenAddress)):\(tunnel.status.localPort)"
        return switch tunnel.type {
        case .localForward:  "\(listen) vers \(tunnel.destination), par \(tunnel.server)"
        case .remoteForward: "Port \(tunnel.status.localPort) de \(tunnel.server) vers \(tunnel.destination) côté Mac"
        case .dynamic:       "Proxy SOCKS sur \(listen), par \(tunnel.server)"
        }
    }

    static func bracketed(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }

    /// `text` as a sentence of its own, a space before it.
    static func sentence(_ text: String?) -> String {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "" }
        return " " + text + (text.hasSuffix(".") ? "" : ".")
    }

    /// One line per item, whatever they contain.
    static func bounded(_ lines: [String]) -> String {
        let text = lines.map { cut(StatusReport.sanitize($0), to: maxLine) }.joined(separator: "\n")
        return cut(text, to: maxText)
    }

    /// Counted in Unicode scalars: a single `Character` holds as many accents
    /// as a server cares to pile up.
    private static func cut(_ text: String, to length: Int) -> String {
        let scalars = text.unicodeScalars
        return scalars.count <= length ? text : String(scalars.prefix(length - 1)) + "…"
    }
}

extension TunnelSnapshot {
    var destination: String { "\(TunnelReport.bracketed(destinationHost)):\(destinationPort)" }
}

/// Finds the tunnel an assistant names (`docs/PLAN_MCP.md`, « Désigner un
/// tunnel »): by its name, since the approval card shows the arguments as they
/// are, or by its identifier when a name is shared.
enum TunnelLookup {
    enum Failure: Error, Equatable, LocalizedError {
        /// `missing`: why System tunnels may be absent from `names`.
        case unknown(String, names: [String], missing: String?)
        case ambiguous(String, choices: [String])

        var errorDescription: String? {
            switch self {
            case .unknown(let name, let names, let missing):
                "Aucun tunnel ne s'appelle « \(name.prefix(100)) ». "
                    + (names.isEmpty ? "Skluz n'en a aucun." : "Tunnels existants : \(names.joined(separator: ", ")).")
                    + TunnelReport.sentence(missing)
            case .ambiguous(let name, let choices):
                "Plusieurs tunnels s'appellent « \(name) ». Donner l'identifiant à la place du nom : "
                    + "\(choices.joined(separator: " ; "))."
            }
        }
    }

    static func find(_ designation: String, in overview: TunnelOverview) throws -> TunnelSnapshot {
        let tunnels = overview.tunnels
        if let id = UUID(uuidString: designation), let tunnel = tunnels.first(where: { $0.status.id == id }) {
            return tunnel
        }
        let matches = tunnels.filter { key($0.status.name) == key(designation) }
        guard let first = matches.first else {
            throw absence(of: designation, from: overview)
        }
        guard matches.count == 1 else {
            throw Failure.ambiguous(designation, choices: matches.map {
                "\(TunnelReport.modeName($0.mode)) = \($0.status.id.uuidString)"
            })
        }
        return first
    }

    static func absence(of designation: String, from overview: TunnelOverview) -> Failure {
        var missing: String?
        if case .running(_, nil) = overview.service {} else { missing = TunnelReport.describe(overview.service) }
        return .unknown(designation, names: overview.tunnels.map(\.status.name), missing: missing)
    }

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
    }
}
