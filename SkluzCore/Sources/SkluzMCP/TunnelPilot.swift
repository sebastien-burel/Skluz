import Foundation
import SkluzCore

/// What `start_tunnel`, `stop_tunnel` and `restart_tunnel` do: act, then tell
/// what really came of it (`docs/PLAN_MCP.md`, phase 4).
struct TunnelPilot {
    /// How long the outcome is awaited, from the call on.
    struct Patience {
        var start: Duration = .seconds(15)
        var restart: Duration = .seconds(20)
        /// For a tunnel with no port on this Mac: ssh fails sooner, if it does.
        var unseen: Duration = .seconds(5)
    }

    private static let oneDecimal = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        .locale(Locale(identifier: "en_US"))

    private enum Action {
        case start, restart
        /// It was running already.
        case none
    }

    let tunnels: any TunnelControlling
    var patience = Patience()

    func start(_ tunnel: TunnelSnapshot) async throws -> CommandAnswer {
        let begun = ContinuousClock.now
        guard !tunnel.isRunning else {
            return try await outcome(of: .none, on: tunnel, since: begun, within: patience.start)
        }
        // Enabling a System tunnel is what starts it.
        if !tunnel.status.enabled, tunnel.mode == .session {
            return refusal("started", tunnel, TunnelDiagnosis(disabled: tunnel.mode, canControl: true))
        }
        if let holder = await holderOfItsPort(tunnel) { return refusal("started", tunnel, holder) }
        try await tunnels.start(tunnel)
        return try await outcome(of: .start, on: tunnel, since: begun, within: patience.start)
    }

    func restart(_ tunnel: TunnelSnapshot) async throws -> CommandAnswer {
        let begun = ContinuousClock.now
        guard tunnel.status.enabled else {
            return refusal("restarted", tunnel, TunnelDiagnosis(disabled: tunnel.mode, canControl: true))
        }
        // Left to `start_tunnel`: whoever turns it off wants nothing started.
        guard tunnel.status.phase != .stopped else {
            return refusal("restarted", tunnel, TunnelDiagnosis(verdict: .stopped, facts: "It is stopped.",
                                                              remedy: "start it with start_tunnel."))
        }
        if let holder = await holderOfItsPort(tunnel) { return refusal("restarted", tunnel, holder) }
        try await tunnels.restart(tunnel)
        return try await outcome(of: .restart, on: tunnel, since: begun, within: patience.restart)
    }

    /// Says whether it will last: a model that reads “stopped” may promise it.
    func stop(_ tunnel: TunnelSnapshot) async throws -> CommandAnswer {
        let name = tunnel.status.name
        let wasStopped = tunnel.status.phase == .stopped && (tunnel.mode == .session || !tunnel.status.enabled)
        if !wasStopped {
            try await tunnels.stop(tunnel)
            let overview = await tunnels.overview()
            guard let after = overview.tunnels.first(where: { $0.status.id == tunnel.status.id }) else {
                throw TunnelLookup.absence(of: name, from: overview)
            }
            guard !after.isRunning, after.status.phase != .reconnecting else {
                return CommandAnswer(text: TunnelReport.bounded(["\(name) is not stopped: someone started it "
                                                                 + "again in the meantime."]),
                                     isError: true, result: "started again meanwhile")
            }
        }
        let duration = if tunnel.mode == .system {
            "Lasting stop: it is disabled and will stay so after the Mac restarts."
        } else if tunnel.startsWithApp {
            "Temporary stop: Skluz will start it by itself the next time it opens."
        } else {
            "Lasting stop: Skluz will not start it by itself."
        }
        let done = wasStopped ? "was already stopped" : "stopped"
        return CommandAnswer(text: TunnelReport.bounded(["\(name) \(done). \(duration)"]),
                             result: wasStopped ? "already stopped" : "stopped")
    }

    // MARK: - Before

    private func refusal(_ action: String, _ tunnel: TunnelSnapshot, _ reason: TunnelDiagnosis) -> CommandAnswer {
        CommandAnswer(text: TunnelReport.report("\(tunnel.status.name) was not \(action).", reason),
                      isError: true, result: "not \(action), \(reason.verdict.rawValue)")
    }

    /// Another program on its local port: ssh could not take it, and the probe
    /// would then succeed against that program.
    private func holderOfItsPort(_ tunnel: TunnelSnapshot) async -> TunnelDiagnosis? {
        let port = tunnel.status.localPort
        guard tunnel.holdsItsPort == false, let address = tunnel.localAddress,
              await PortProbe.isTaken(address, port) else { return nil }
        // Or its own ssh, launched since then by Skluz.
        let all = await tunnels.overview().tunnels
        if let now = all.first(where: { $0.status.id == tunnel.status.id }), now.holdsItsPort != false { return nil }
        let other = all.first { $0.status.localPort == port && $0.localAddress == address && $0.holdsItsPort == true }
        guard let other else {
            return TunnelDiagnosis(verdict: .blocked,
                                   facts: "Port \(port) of this Mac is already taken by another program.",
                                   remedy: "\(TunnelDiagnosis.freeing(port)), then try again.")
        }
        return TunnelDiagnosis(verdict: .blocked,
                               facts: "Port \(port) of this Mac is already taken by another tunnel, "
                                   + "“\(other.status.name)”.",
                               remedy: "stop that other tunnel with stop_tunnel or change the local port of one of "
                                   + "the two in Skluz, then try again.")
    }

    // MARK: - After

    /// Looks at the tunnel until it is settled, for better or worse.
    private func outcome(of action: Action, on tunnel: TunnelSnapshot, since begun: ContinuousClock.Instant,
                         within patience: Duration) async throws -> CommandAnswer {
        let patience = tunnel.localAddress == nil ? min(patience, self.patience.unseen) : patience
        while true {
            let elapsed = ContinuousClock.now - begun
            let overview = await tunnels.overview()
            if let now = overview.tunnels.first(where: { $0.status.id == tunnel.status.id }) {
                // Until ssh takes its port, whoever answers there is another program.
                let isOpening = now.isRunning && now.holdsItsPort == false
                if !isOpening || elapsed >= patience {
                    let diagnosis = await tunnels.diagnose(now, canControl: true)
                    if !diagnosis.isPending || elapsed >= patience {
                        return answer(action, tunnel.status.name, diagnosis, after: elapsed)
                    }
                }
            } else if elapsed >= patience {
                throw TunnelLookup.absence(of: tunnel.status.name, from: overview)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func answer(_ action: Action, _ name: String, _ diagnosis: TunnelDiagnosis, after elapsed: Duration) -> CommandAnswer {
        var diagnosis = diagnosis
        let verdict = diagnosis.verdict, works = verdict == .works
        if verdict == .stopped {
            diagnosis.facts = "ssh ended by itself, or someone stopped the tunnel in the meantime."
            diagnosis.remedy = "read tunnel_logs before trying again."
        }
        let seconds = max(elapsed / .seconds(1), 0.1).formatted(Self.oneDecimal)
        let action = switch action {
        case .start:   works ? "started in \(seconds) s" : "launched"
        case .restart: works ? "restarted in \(seconds) s" : "restarted"
        case .none:    "was already started"
        }
        let wait = diagnosis.isPending ? " after \(elapsed.components.seconds) s" : ""
        let result = "Result\(wait): \(verdict.rawValue)."
        // Nothing more can be told of a remote forward from this Mac.
        return CommandAnswer(text: TunnelReport.report("\(name) \(action).\(works ? "" : " " + result)", diagnosis),
                             isError: !works && verdict != .unverifiable, result: verdict.rawValue)
    }
}
