import SwiftUI
import SkluzCore

/// Lists the Session tunnels and offers to move to System mode those that
/// must survive a reboot without any session (`PLAN_SKLUZD.md` phase 6).
struct MigrationView: View {
    let sessionTunnels: [TunnelConfig]
    let system: SystemTunnelsModel
    let onConvert: (TunnelConfig) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Move Tunnels to System Mode").font(.headline)
                Text("""
                    A System tunnel is opened by the service as soon as the Mac starts, before anyone logs in. It needs a \
                    dedicated key and an approved host key: the editor guides you.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let reason = system.unavailableReason {
                    Label(reason, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(16)

            Divider()
            if eligible.isEmpty {
                Text("No Session tunnel can move to System mode: only local tunnels (-L) are supported.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(16)
            } else {
                List(eligible) { tunnel in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tunnel.name)
                            Text(verbatim: "-L \(tunnel.localPort):\(tunnel.remoteHost ?? "?"):\(tunnel.remotePort ?? 0)  •  \(tunnel.host)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Move to System…") { onConvert(tunnel) }
                            .controlSize(.small)
                            .disabled(!system.canManage)
                    }
                }
            }

            Divider()
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 460, height: 400)
    }

    /// System mode only runs local forwards.
    private var eligible: [TunnelConfig] {
        sessionTunnels.filter { $0.type == .localForward }
    }
}
