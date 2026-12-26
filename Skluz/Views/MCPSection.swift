import SwiftUI
import AppKit
import SkluzMCP

/// “Assistants (MCP)” in Preferences (`docs/PLAN_MCP.md`, phases 2 and 4).
struct MCPSection: View {
    let mcp: MCPController
    @State private var isConfirmingRenewal = false

    var body: some View {
        Section("Assistants (MCP)") {
            Toggle("Let an assistant see the tunnels",
                   isOn: Binding(get: { mcp.isEnabled }, set: { mcp.setEnabled($0) }))
            if let error = mcp.settingsError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            if let settings = mcp.settings, settings.isEnabled {
                LabeledContent("Address") {
                    Text(mcp.address).font(.caption.monospaced()).textSelection(.enabled)
                    CopyButton(text: mcp.address)
                }
                LabeledContent("Access") {
                    Picker("Access", selection: Binding(get: { settings.access }, set: { mcp.setAccess($0) })) {
                        Text("Read only").tag(MCPSettings.Access.read)
                        Text("Read and control").tag(MCPSettings.Access.control)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                }
                if settings.access == .control {
                    Text("The assistant can start, stop and restart existing tunnels. It cannot create or change any.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                token(createdAt: settings.tokenCreatedAt)
                status
            }
            Text("What Skluz answers is read by the model chosen in the assistant, including an online one.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDisappear { mcp.forgetNewToken() }
    }

    @ViewBuilder
    private func token(createdAt date: Date) -> some View {
        LabeledContent("Token") {
            Text("Created \(date.formatted(.dateTime.day().month(.wide).year()))")
            Button("Regenerate…") { isConfirmingRenewal = true }
                .controlSize(.small)
                .confirmationDialog("Regenerate the token?", isPresented: $isConfirmingRenewal) {
                    Button("Regenerate") { mcp.renewToken() }
                } message: {
                    Text("The old one is refused at once: every assistant already connected will need the new one.")
                }
        }
        if let token = mcp.newToken {
            VStack(alignment: .leading, spacing: 6) {
                Label("Paste this token into the assistant, with the address. It will not be shown again.", systemImage: "key")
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
            LabeledContent("Status", value: String(localized: "Opening…"))
        case .listening:
            LabeledContent("Status", value: listening)
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline) {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Spacer(minLength: 8)
                Button("Try Again") { mcp.retry() }.controlSize(.small)
            }
        }
    }

    /// With its day only when it is not today.
    private var listening: String {
        guard let (command, date) = mcp.lastCall else { return String(localized: "Listening.") }
        let time = Date.FormatStyle().hour().minute()
        let style = Calendar.current.isDateInToday(date) ? time : time.day().month(.wide)
        return String(localized: "Listening. Last call: \(command), \(date.formatted(style))")
    }
}

private struct CopyButton: View {
    let text: String
    /// Kept on this Mac, and out of the history of clipboard managers.
    var isSecret = false
    @State private var copied = false

    var body: some View {
        Button(copied ? "Copied" : "Copy") {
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
