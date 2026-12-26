import Foundation

/// Refusals of forwarded connections while ssh itself keeps running
/// (`PLAN_SKLUZD.md` phase 8): the tunnel is up but carries nothing.
public enum ForwardFailure {
    /// How long a refusal keeps being reported after the last one.
    public static let window: TimeInterval = 10 * 60

    /// `channel 3: open failed: administratively prohibited: open failed`
    /// `channel 3: open failed: connect failed: Connection refused`
    public static func isForwardFailure(_ line: String) -> Bool {
        line.contains("open failed:")
    }

    /// An actionable message for the user.
    public static func message(for line: String, remoteHost: String, remotePort: Int) -> BilingualText {
        let target = "\(remoteHost):\(remotePort)"
        if line.contains("administratively prohibited") {
            return BilingualText(
                french: "Le serveur refuse la redirection vers \(target) : la ligne authorized_keys de la clé "
                    + "(permitopen) n'autorise pas cette destination.",
                english: "The server refuses to forward to \(target): the authorized_keys line of the key "
                    + "(permitopen) does not allow this destination.")
        }
        if line.contains("Connection refused") {
            return BilingualText(
                french: "Aucun service n'écoute sur \(target) côté serveur : les connexions au tunnel échouent.",
                english: "Nothing listens on \(target) on the server side: connections to the tunnel fail.")
        }
        // The machine behind the server is off, or its name is unknown there.
        if let failure = line.range(of: "connect failed: ") {
            let reason = line[failure.upperBound...]
            return BilingualText(french: "Le serveur n'arrive pas à joindre \(target) : \(reason).",
                                 english: "The server cannot reach \(target): \(reason).")
        }
        return BilingualText(french: "Le serveur refuse les connexions du tunnel : \(line)",
                             english: "The server refuses the connections of the tunnel: \(line)")
    }
}
