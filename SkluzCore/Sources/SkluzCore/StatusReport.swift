import Foundation

/// Text rendering of `DaemonStatus` for `skluz status` and the rule of
/// `skluz check` (`PLAN_SKLUZD.md` phase 7).
public enum StatusReport {
    static let errorWidth = 60

    /// `skluz check`: the config is trusted and every enabled tunnel is up.
    public static func isHealthy(_ status: DaemonStatus) -> Bool {
        status.configProblem == nil && status.tunnels.allSatisfy { !$0.enabled || $0.phase == .up }
    }

    /// One line for `skluz check`.
    public static func summary(_ status: DaemonStatus, in language: InterfaceLanguage = .current) -> String {
        if let problem = status.configProblem {
            return BilingualText(french: "KO : configuration refusée — \(sanitize(problem.french))",
                                 english: "KO: configuration refused — \(sanitize(problem.english))")(language)
        }
        let enabled = status.tunnels.filter(\.enabled)
        let down = enabled.filter { $0.phase != .up }
        guard !down.isEmpty else {
            let refused = enabled.filter { $0.forwardError != nil }.map { sanitize($0.name) }.joined(separator: ", ")
            let text = BilingualText(french: "OK : \(enabled.count) tunnel(s) système actif(s)",
                                     english: "OK: \(enabled.count) System tunnel(s) up")
            let warning = BilingualText(french: " — attention, redirection refusée par le serveur : \(refused)",
                                        english: " — warning, forwarding refused by the server: \(refused)")
            return text(language) + (refused.isEmpty ? "" : warning(language))
        }
        let names = down.map { "\(sanitize($0.name)) (\($0.phase.rawValue))" }.joined(separator: ", ")
        return BilingualText(french: "KO : \(down.count)/\(enabled.count) tunnel(s) système en panne — \(names)",
                             english: "KO: \(down.count)/\(enabled.count) System tunnel(s) down — \(names)")(language)
    }

    /// `nom | mode | état | port local | uptime | reconnexions | dernière erreur`
    public static func table(_ status: DaemonStatus, now: Date = Date(),
                             in language: InterfaceLanguage = .current) -> String {
        var rows = switch language {
        case .french:  [["NOM", "MODE", "ÉTAT", "PORT", "UPTIME", "RECONNEXIONS", "DERNIÈRE ERREUR"]]
        case .english: [["NAME", "MODE", "STATE", "PORT", "UPTIME", "RECONNECTIONS", "LAST ERROR"]]
        }
        for tunnel in status.tunnels {
            rows.append([
                sanitize(tunnel.name),
                BilingualText(french: "système", english: "system")(language),
                tunnel.enabled ? tunnel.phase.rawValue : "disabled",
                String(tunnel.localPort),
                tunnel.phase == .up ? tunnel.since.map { uptime(from: $0, to: now, in: language) } ?? "—" : "—",
                String(tunnel.reconnections),
                truncate(sanitize((tunnel.forwardError ?? tunnel.lastError)?(language) ?? ""), to: errorWidth)
            ])
        }
        let widths = (0..<rows[0].count).map { column in rows.map { $0[column].count }.max() ?? 0 }
        var lines = rows.map { row in
            zip(row, widths).enumerated().map { index, cell in
                index == row.count - 1 ? cell.0 : cell.0.padding(toLength: cell.1, withPad: " ", startingAt: 0)
            }
            .joined(separator: "  ")
            .trimmingCharacters(in: .whitespaces)
        }
        if status.tunnels.isEmpty {
            lines.append(BilingualText(french: "(aucun tunnel système)", english: "(no System tunnel)")(language))
        }
        var header = "skluzd \(sanitize(status.version))" + (status.build.map { " (\(sanitize($0)))" } ?? "")
        if let problem = status.configProblem {
            header += BilingualText(french: " — CONFIGURATION REFUSÉE : \(sanitize(problem.french))",
                                    english: " — CONFIGURATION REFUSED: \(sanitize(problem.english))")(language)
        }
        return ([header, ""] + lines).joined(separator: "\n")
    }

    /// `3 j 4 h` (`3 d 4 h` in English), `2 h 05 min`, `12 min`, `40 s`.
    public static func uptime(from start: Date, to now: Date, in language: InterfaceLanguage) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let days = seconds / 86_400, hours = seconds % 86_400 / 3_600, minutes = seconds % 3_600 / 60
        if days > 0 { return "\(days) \(language == .french ? "j" : "d") \(hours) h" }
        if hours > 0 { return "\(hours) h \(String(format: "%02d", minutes)) min" }
        if minutes > 0 { return "\(minutes) min" }
        return "\(seconds) s"
    }

    /// Errors partly come from the remote server (ssh stderr): never let them
    /// drive the terminal with escape or control characters.
    public static func sanitize(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
    }

    static func truncate(_ text: String, to width: Int) -> String {
        text.count <= width ? text : String(text.prefix(width - 1)) + "…"
    }
}
