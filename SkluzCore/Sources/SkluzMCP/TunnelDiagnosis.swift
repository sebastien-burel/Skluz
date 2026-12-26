import Foundation
import SkluzCore

/// What `check_tunnel` concludes: a verdict, the facts, then the remedy if
/// there is one (`docs/PLAN_MCP.md`, phase 3).
struct TunnelDiagnosis: Equatable {
    enum Verdict: String {
        case works = "works"
        case broken = "broken"
        case connecting = "not established yet"
        case unsure = "uncertain"
        case unverifiable = "cannot be checked from here"
        case blocked = "blocked"
        case stopped = "stopped"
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
            self.init(verdict: .stopped, remedy: canControl ? "start it with start_tunnel." : "start it in Skluz.")
        case .stopped:
            self.init(disabled: tunnel.mode, canControl: canControl)
        case .hostKeyUnknown:
            self.init(verdict: .blocked,
                      facts: "The host key of \(tunnel.server) is not approved yet: ssh does not connect to it.",
                      remedy: "the user must approve it themselves in Skluz, by editing the tunnel, after comparing "
                          + "it with the one on the server.")
        case .hostKeyChanged:
            self.init(verdict: .blocked,
                      facts: "The host key of \(tunnel.server) has changed: the server was reinstalled, or someone "
                          + "is impersonating it.",
                      remedy: "approve nothing and erase no known key before the user knows why it has changed.")
        case .reconnecting:
            self.init(verdict: .broken,
                      facts: "ssh stopped and Skluz is restarting it" + (status.attempt.map { ": attempt \($0)." } ?? ".")
                          + (status.lastError == nil ? "" : " Last error:"),
                      quote: status.lastError?.english,
                      remedy: "fix the cause of this error. Skluz keeps trying by itself; tunnel_logs gives the "
                          + "earlier lines.",
                      isPending: true)
        case .failed:
            self.init(verdict: .broken,
                      facts: "ssh is not running and Skluz no longer tries to start it."
                          + (status.lastError == nil ? "" : " Last error:"),
                      quote: status.lastError?.english,
                      remedy: "fix the cause of this error, then \(Self.relaunching(canControl)). tunnel_logs gives "
                          + "the earlier lines.")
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
        case (.system, true):   "enable it with start_tunnel."
        case (.system, false):  "enable it in Skluz."
        case (.session, true):  "the user must enable it in Skluz; start_tunnel can then start it."
        case (.session, false): "enable it in Skluz, then start it."
        }
        self.init(verdict: .stopped, facts: "It is disabled in Skluz.", remedy: remedy)
    }

    private static func relaunching(_ canControl: Bool) -> String {
        canControl ? "restart the tunnel with restart_tunnel" : "restart the tunnel in Skluz"
    }

    static func freeing(_ port: Int) -> String {
        "stop that program (“lsof -nP -iTCP:\(port) -sTCP:LISTEN” names it) or change the local port of the tunnel in Skluz"
    }

    // MARK: - While ssh runs

    private init(running tunnel: TunnelSnapshot, seen: PortProbe.Outcome?, refused: Bool?, canControl: Bool, now: Date) {
        let status = tunnel.status, server = tunnel.server, port = status.localPort
        let running = status.since.map { "ssh has been running for \(StatusReport.uptime(from: $0, to: now, in: .english))" }
            ?? "ssh is running"

        switch seen {
        case nil:
            self.init(verdict: .unverifiable,
                      facts: "\(running), but this remote tunnel listens on \(server): it has no port on this Mac.",
                      remedy: "try port \(port) from \(server).",
                      isPending: true)
        case .shut:
            self.init(verdict: .connecting,
                      facts: "\(running) and still trying, but has not opened port \(port) of this Mac: the SSH "
                          + "connection is not established, \(server) is slow or unreachable.",
                      remedy: "check that \(server) is on and reachable from this Mac, then check the tunnel again.",
                      isPending: true)
        case _ where status.listening == false:
            self.init(verdict: .broken,
                      facts: "\(running), but another program answers on port \(port) of this Mac: what connects "
                          + "there does not reach this tunnel.",
                      remedy: "\(Self.freeing(port)), puis \(Self.relaunching(canControl)).")
        case _ where tunnel.type == .dynamic:
            self.init(verdict: .works,
                      facts: "The SOCKS proxy answers on port \(port) of this Mac. What can be reached through it "
                          + "depends on \(server) and is not checked.")
        case .spoke:
            self.init(reaching: tunnel)
        case .hungUpInReturn where refused != true:
            self.init(reaching: tunnel)
        case .silent where refused != true:
            self.init(silent: tunnel, canControl: canControl, now: now)
        default:
            let reason = refused == false ? nil : status.forwardError?.english
            self.init(verdict: .broken,
                      facts: "The tunnel is established, but leads nowhere. " + (reason == nil
                          ? "The connection is closed at once and ssh does not say why: nothing listens on "
                              + "\(tunnel.destination), the key is not allowed to go there (permitopen), or the "
                              + "service itself hangs up."
                          : "According to the reply of the server:"),
                      quote: reason,
                      remedy: "act on the server side, on \(server). Restarting the tunnel will not help.")
        }
    }

    /// Relaunching cures a cut that ssh has not noticed, and nothing else: it is
    /// not advised again right after it was done.
    private init(silent tunnel: TunnelSnapshot, canControl: Bool, now: Date) {
        let server = tunnel.server, destination = tunnel.destination
        let isRecent = tunnel.status.since.map { now.timeIntervalSince($0) <= Self.recently } ?? false
        let checking = "check from \(server) that \(destination) answers"
        let causes = if isRecent {
            ". ssh has only just connected: the service \(destination) is probably stuck, or \(server) cannot reach it."
        } else {
            ": either the service \(destination) is stuck, or \(server) cannot reach it, or the connection to "
                + "\(server) was cut and ssh has not noticed yet."
        }
        let remedy = if isRecent {
            "\(checking), before restarting again."
        } else if canControl {
            "restart the tunnel with restart_tunnel, which cures a cut connection. If nothing reacts afterwards, "
                + "\(checking)."
        } else {
            "check the tunnel again in two minutes, giving ssh time to notice a cut. If the answer is the same, "
                + "\(checking): restarting the tunnel will not help."
        }
        self.init(verdict: .unsure, facts: "The tunnel is established, but nothing reacts at the other end" + causes,
                  remedy: remedy)
    }

    private init(reaching tunnel: TunnelSnapshot) {
        self.init(verdict: .works,
                  facts: "A connection to port \(tunnel.status.localPort) of this Mac reaches \(tunnel.destination) "
                      + "on the server side, and the service reacts. If an application still fails, the cause is in "
                      + "that service or in the application, not in the tunnel.")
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
