import SwiftUI
import ServiceManagement
import SkluzCore

struct PreferencesView: View {
    let system: SystemTunnelsModel
    let mcp: MCPController
    var onOpenMigration: () -> Void = {}
    @State private var status: SMAppService.Status = LaunchAtLoginManager.status
    @State private var errorMessage: String?
    @State private var daemonStatus: SMAppService.Status = DaemonManager.status
    @State private var daemonError: String?
    @State private var installationProblem: InstallationCheck.Problem? = DaemonManager.installationProblem
    @State private var cliInstalled = false
    @State private var isConfirmingRemoval = false
    @State private var isConfirmingUninstall = false
    @State private var uninstallError: String?
    @Environment(\.dismiss) private var dismiss

    private var launchAtLogin: Binding<Bool> {
        Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { newValue in
                do {
                    try LaunchAtLoginManager.setEnabled(newValue)
                    errorMessage = nil
                } catch {
                    errorMessage = failure(error)
                }
                status = LaunchAtLoginManager.status
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Startup") {
                    Toggle("Open Skluz at login", isOn: launchAtLogin)

                    if status == .requiresApproval {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(
                                "Approval needed in System Settings → General → Login Items.",
                                systemImage: "exclamationmark.triangle"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                            Button("Open System Settings") {
                                LaunchAtLoginManager.openLoginItemsSettings()
                            }
                            .controlSize(.small)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("System service (no login needed)") {
                    Text("Opens System tunnels as soon as the Mac starts, even when nobody is logged in.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LabeledContent("Status", value: DaemonManager.describe(daemonStatus))
                    if let status = system.status {
                        LabeledContent("Service version") {
                            let daemon = "\(status.version) (\(status.build ?? "?"))"
                            if system.isDaemonUpToDate {
                                Text(daemon)
                            } else {
                                Text("\(daemon) — not the version of the app (\(appVersion))")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    if let message = system.updateMessage {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    }

                    if DaemonManager.isRunningStaleBundle {
                        HStack {
                            Label(DaemonManager.Failure.staleBundle.localizedDescription,
                                  systemImage: "arrow.clockwise.circle")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("Relaunch Skluz") { DaemonManager.relaunch() }
                                .controlSize(.small)
                        }
                    }

                    if !DaemonManager.isInstalledInApplications {
                        Label(DaemonManager.Failure.notInApplications.localizedDescription,
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if DaemonManager.isInstalledInApplications, let problem = installationProblem {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(problem.text.localized, systemImage: "lock.trianglebadge.exclamationmark")
                                .foregroundStyle(.orange)
                            Text("In Terminal:")
                                .foregroundStyle(.secondary)
                            Text(problem.fixCommand)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .font(.caption)
                    }

                    if daemonStatus == .requiresApproval {
                        Label(
                            """
                            Allow “Skluz” in System Settings → General → Login Items & Extensions → Allow in the \
                            Background.
                            """,
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    HStack {
                        switch daemonStatus {
                        case .enabled, .requiresApproval:
                            Button("Turn Off") { runDaemonAction(DaemonManager.unregister) }
                        default:
                            Button("Turn On") { runDaemonAction(DaemonManager.register) }
                                .disabled(installationProblem != nil || DaemonManager.isRunningStaleBundle)
                        }
                        if daemonStatus == .requiresApproval {
                            Button("Open Settings") { DaemonManager.openSettings() }
                        }
                        Spacer()
                        if daemonStatus == .enabled || daemonStatus == .requiresApproval {
                            Button("Delete System Service…", role: .destructive) { isConfirmingRemoval = true }
                        }
                    }
                    .controlSize(.small)
                    .confirmationDialog("Delete the system service?", isPresented: $isConfirmingRemoval) {
                        Button("Delete Service, Keep Configuration") {
                            runDaemonAction(DaemonManager.unregister)
                        }
                        Button("Delete Service and Configuration", role: .destructive) {
                            removeServiceAndConfiguration()
                        }
                        .disabled(!system.canManage)
                    } message: {
                        Text("""
                            System tunnels stop. Deleting the configuration also erases /Library/Application \
                            Support/Skluz (tunnels, dedicated keys, known_hosts) and /usr/local/bin/skluz: the keys \
                            cannot be recovered.
                            """)
                    }
                    // The service is tied to the bundle ID, not the location:
                    // only the installed copy may manage it.
                    .disabled(!DaemonManager.isInstalledInApplications)

                    if let daemonError {
                        Text(daemonError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if daemonStatus == .enabled {
                        LabeledContent("skluz command") {
                            if system.isCommandLineToolInstalled || cliInstalled {
                                Text(verbatim: "/usr/local/bin/skluz").font(.caption.monospaced())
                            } else {
                                Button("Install in /usr/local/bin") { installCommandLineTool() }
                                    .controlSize(.small)
                                    .disabled(!system.canManage)
                            }
                        }
                        Button("Move Tunnels to System Mode…") {
                            dismiss()
                            onOpenMigration()
                        }
                        .controlSize(.small)
                        .disabled(!system.canManage)
                    }
                }

                MCPSection(mcp: mcp)

                Section("Uninstall") {
                    if system.canManage {
                        Button("Uninstall Skluz…", role: .destructive) { isConfirmingUninstall = true }
                            .controlSize(.small)
                            .confirmationDialog("Uninstall Skluz?", isPresented: $isConfirmingUninstall) {
                                Button("Uninstall, Keep Configuration") { uninstallApp(purge: false) }
                                Button("Uninstall and Erase Everything", role: .destructive) { uninstallApp(purge: true) }
                            } message: {
                                Text("""
                                    The system service and its tunnels stop, then the app and the skluz command are \
                                    deleted. If you keep the configuration, reinstalling brings tunnels and keys back; \
                                    erasing everything also deletes the dedicated keys, for good.
                                    """)
                            }
                    } else {
                        Text("""
                            In Terminal: sudo skluz uninstall (--purge to erase the configuration too), or the \
                            “Skluz — Uninstall” package.
                            """)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let uninstallError {
                        Text(uninstallError).font(.caption).foregroundStyle(.red)
                    }
                }

                Section {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("Publisher", value: "Haruni SAS")
                }
            }
            .formStyle(.grouped)

            HStack {
                Text("SSH tunnels, by Haruni")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        // Fixed: a sheet that widens once open may leave the screen.
        .frame(width: 500)
        .frame(minHeight: 440)
        .onAppear { status = LaunchAtLoginManager.status }
        .task {
            // The approval happens in System Settings: keep the status fresh.
            while !Task.isCancelled {
                daemonStatus = DaemonManager.status
                installationProblem = DaemonManager.installationProblem
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Purge first: once unregistered, the daemon is gone and nobody else can
    /// delete its root files.
    private func removeServiceAndConfiguration() {
        Task {
            do {
                try await system.purgeConfiguration()
                runDaemonAction(DaemonManager.unregister)
            } catch {
                daemonError = failure(error)
            }
        }
    }

    /// The daemon runs the uninstall script, which also quits this app.
    private func uninstallApp(purge: Bool) {
        Task {
            do {
                try await system.uninstallApp(purge: purge)
                uninstallError = nil
            } catch {
                uninstallError = failure(error)
            }
        }
    }

    private func installCommandLineTool() {
        Task {
            do {
                try await system.installCommandLineTool()
                cliInstalled = true
                daemonError = nil
            } catch {
                daemonError = failure(error)
            }
        }
    }

    private func failure(_ error: Error) -> String {
        String(localized: "Failed: \(error.localizedDescription)")
    }

    private func runDaemonAction(_ action: () throws -> Void) {
        do {
            try action()
            daemonError = nil
        } catch {
            daemonError = failure(error)
        }
        daemonStatus = DaemonManager.status
    }

    private var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

#Preview {
    let system = SystemTunnelsModel()
    let logStore = LogStore()
    let session = TunnelsViewModel(store: TunnelStore(), runner: TunnelSupervisor(logStore: logStore),
                                   configParser: SSHConfigParser(), logStore: logStore)
    PreferencesView(system: system, mcp: MCPController(session: session, system: system))
}
