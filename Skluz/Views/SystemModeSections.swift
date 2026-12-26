import SwiftUI
import AppKit
import SkluzCore

/// Step 1 of a System tunnel: a dedicated key of the daemon, and the
/// restricted `authorized_keys` line to install on the server.
struct SystemKeySection: View {
    @Binding var draft: TunnelDraft
    let system: SystemTunnelsModel
    @State private var newKeyName = ""
    @State private var isGenerating = false
    @State private var error: String?
    @State private var copied = false

    private var selectedKey: ManagedKey? {
        system.keys.first { $0.name == draft.managedKey }
    }

    var body: some View {
        Section {
            Picker("Key", selection: $draft.managedKey) {
                Text("None").tag(String?.none)
                ForEach(system.keys, id: \.name) { key in
                    Text(key.name).tag(Optional(key.name))
                }
            }
            HStack {
                TextField("New key", text: $newKeyName, prompt: Text(suggestedName))
                Button("Generate") { generate() }
                    .controlSize(.small)
                    .disabled(isGenerating || !system.canManage)
            }
            if let key = selectedKey {
                LabeledContent("Fingerprint", value: key.fingerprint)
                    .font(.caption.monospaced())
                VStack(alignment: .leading, spacing: 6) {
                    Text("Add this line to ~/.ssh/authorized_keys of “\(userLabel)” on \(hostLabel):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !sharingTunnels(of: key).isEmpty {
                        Label("""
                            This key is also used by \(sharingTunnels(of: key).map(\.name).joined(separator: ", ")): \
                            this single line opens all their ports and must REPLACE the existing line of the key \
                            (sshd only applies the first line of a given key).
                            """,
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Text(authorizedKeysLine(for: key))
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(4)
                    Button(copied ? "Copied" : "Copy Line") { copy(authorizedKeysLine(for: key)) }
                        .controlSize(.small)
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("1. Dedicated key")
        } footer: {
            Text("""
                No passphrase, since it is used before anyone logs in: the line above restricts it to this tunnel \
                alone, with no shell and no command.
                """)
        }
        .task { await system.refreshKeys() }
    }

    private var suggestedName: String {
        // Key names allow only ASCII letters, digits, _ and -.
        let base = draft.name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return base.isEmpty ? "dgx" : String(base)
    }

    private var userLabel: String { draft.sshUser.isEmpty ? String(localized: "user") : draft.sshUser }
    private var hostLabel: String { draft.sshHost.isEmpty ? String(localized: "the server") : draft.sshHost }

    /// Other System tunnels using this key to log into the same account of
    /// the same server: they share its authorized_keys line.
    private func sharingTunnels(of key: ManagedKey) -> [TunnelConfig] {
        system.tunnels.filter {
            $0.id != draft.id && $0.keyRef == .managed(key.name)
                && $0.host == draft.sshHost && ($0.user ?? "") == draft.sshUser
        }
    }

    private func authorizedKeysLine(for key: ManagedKey) -> String {
        let current = (host: draft.remoteHost.isEmpty ? "localhost" : draft.remoteHost,
                       port: Int(draft.remotePortText) ?? 0)
        let others = sharingTunnels(of: key).map {
            (host: $0.remoteHost ?? "localhost", port: $0.remotePort ?? $0.localPort)
        }
        return ManagedKeys.restrictedAuthorizedKeysLine(publicKey: key.publicKey, destinations: others + [current])
    }

    private func generate() {
        let name = newKeyName.isEmpty ? suggestedName : newKeyName
        isGenerating = true
        error = nil
        Task {
            do {
                let key = try await system.generateKey(name: name)
                draft.managedKey = key.name
                newKeyName = ""
            } catch {
                self.error = error.localizedDescription
            }
            isGenerating = false
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
    }
}

/// Step 2 of a System tunnel: the server key is shown with its fingerprint
/// and only trusted once the user confirms it (never `accept-new`).
struct HostKeySection: View {
    let host: String
    let port: Int
    let system: SystemTunnelsModel
    @State private var keys: [HostKey] = []
    @State private var trusted: Set<String> = []
    @State private var isFetching = false
    @State private var error: String?

    var body: some View {
        Section {
            Button(fetchLabel) {
                fetch()
            }
            .disabled(host.isEmpty || isFetching || !system.canManage)
            ForEach(keys, id: \.key) { key in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(key.type).font(.caption)
                        Text(key.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    Spacer()
                    if trusted.contains(key.key) {
                        Label("Approved", systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        Button("Approve") { trust(key) }
                            .controlSize(.small)
                    }
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("2. Host key")
        } footer: {
            Text("""
                Compare the fingerprint with the one on the server (ssh-keygen -lf \
                /etc/ssh/ssh_host_ed25519_key.pub) or in your ~/.ssh/known_hosts. Not needed if the host is already \
                approved.
                """)
        }
        .onChange(of: host) { _, _ in reset() }
        .onChange(of: port) { _, _ in reset() }
    }

    private var fetchLabel: String {
        if isFetching { return String(localized: "Fetching…") }
        if host.isEmpty { return String(localized: "Fetch the Fingerprints of the Host") }
        return String(localized: "Fetch the Fingerprints of \(host)")
    }

    private func reset() {
        keys = []
        trusted = []
        error = nil
    }

    private func fetch() {
        isFetching = true
        error = nil
        Task {
            do {
                keys = try await system.fetchHostKeys(host: host, port: port)
            } catch {
                self.error = error.localizedDescription
            }
            isFetching = false
        }
    }

    private func trust(_ key: HostKey) {
        Task {
            do {
                try await system.trust(key, host: host, port: port)
                trusted.insert(key.key)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
