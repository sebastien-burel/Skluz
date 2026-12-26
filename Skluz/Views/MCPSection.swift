import SwiftUI
import AppKit
import SkluzMCP

/// « Assistants (MCP) » in Preferences (`docs/PLAN_MCP.md`, phases 2 and 4).
struct MCPSection: View {
    let mcp: MCPController
    @State private var isConfirmingRenewal = false

    private static let french = Locale(identifier: "fr_FR")

    var body: some View {
        Section("Assistants (MCP)") {
            Toggle("Laisser un assistant consulter les tunnels",
                   isOn: Binding(get: { mcp.isEnabled }, set: { mcp.setEnabled($0) }))
            if let error = mcp.settingsError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let settings = mcp.settings, settings.isEnabled {
                LabeledContent("Adresse") {
                    Text(mcp.address).font(.caption.monospaced()).textSelection(.enabled)
                    CopyButton(text: mcp.address)
                }
                LabeledContent("Accès") {
                    Picker("Accès", selection: Binding(get: { settings.access }, set: { mcp.setAccess($0) })) {
                        Text("Lecture seule").tag(MCPSettings.Access.read)
                        Text("Lecture et pilotage").tag(MCPSettings.Access.control)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                }
                if settings.access == .control {
                    Text("L'assistant peut démarrer, arrêter et relancer les tunnels existants. Il ne peut ni en créer, ni en "
                         + "modifier.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                token(createdAt: settings.tokenCreatedAt)
                status
            }
            Text("Ce que Skluz répond est lu par le modèle choisi dans l'assistant, y compris un modèle en ligne.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDisappear { mcp.forgetNewToken() }
    }

    @ViewBuilder
    private func token(createdAt date: Date) -> some View {
        LabeledContent("Jeton") {
            Text("Généré le \(date.formatted(.dateTime.day().month(.wide).year().locale(Self.french)))")
            Button("Régénérer…") { isConfirmingRenewal = true }
                .controlSize(.small)
                .confirmationDialog("Régénérer le jeton ?", isPresented: $isConfirmingRenewal) {
                    Button("Régénérer") { mcp.renewToken() }
                } message: {
                    Text("L'ancien est refusé aussitôt : chaque assistant déjà connecté devra recevoir le nouveau.")
                }
        }
        if let token = mcp.newToken {
            VStack(alignment: .leading, spacing: 6) {
                Label("Collez ce jeton dans l'assistant, avec l'adresse. Il ne sera plus affiché.", systemImage: "key")
                    .font(.caption)
                HStack {
                    Text(token).font(.caption.monospaced()).textSelection(.enabled)
                    Spacer(minLength: 8)
                    CopyButton(text: token, isSecret: true)
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch mcp.state {
        case .off:
            LabeledContent("État", value: "Ouverture…")
        case .listening:
            LabeledContent("État", value: "À l'écoute." + lastCall)
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline) {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer(minLength: 8)
                Button("Réessayer") { mcp.retry() }.controlSize(.small)
            }
        }
    }

    /// With its day only when it is not today.
    private var lastCall: String {
        guard let (command, date) = mcp.lastCall else { return "" }
        let time = Date.FormatStyle(locale: Self.french).hour().minute()
        let style = Calendar.current.isDateInToday(date) ? time : time.day().month(.wide)
        return " Dernier appel : \(command), \(date.formatted(style))"
    }
}

private struct CopyButton: View {
    let text: String
    /// Kept on this Mac, and out of the history of clipboard managers.
    var isSecret = false
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copié" : "Copier") {
            let pasteboard = NSPasteboard.general
            if isSecret {
                pasteboard.prepareForNewContents(with: .currentHostOnly)
                pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType"))
            } else {
                pasteboard.clearContents()
            }
            pasteboard.setString(text, forType: .string)
            copied = true
        }
        .controlSize(.small)
        .onChange(of: text) { copied = false }
    }
}
