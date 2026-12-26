import Foundation
import Observation
import SkluzCore
import SkluzMCP

/// The MCP server as Preferences see it (`docs/PLAN_MCP.md`): its settings,
/// whether it listens, and a new token for the time it is shown.
@Observable
final class MCPController {
    enum State: Equatable {
        case off
        case listening(port: UInt16)
        case failed(String)
    }

    /// `nil` until the server is turned on once, or if its file is unusable.
    private(set) var settings: MCPSettings?
    private(set) var state = State.off
    /// Why the settings could not be read or written.
    private(set) var settingsError: String?
    private(set) var lastCall: (command: String, at: Date)?
    /// The token just created, kept nowhere else: gone once Preferences close.
    private(set) var newToken: String?

    private let url: URL
    private let server: MCPServer
    /// The last change asked for, until the server has followed it.
    private(set) var change: Task<Void, Never>?

    /// Reads nothing and opens nothing before `start()`.
    init(session: TunnelsViewModel, system: SystemTunnelsModel, url: URL = MCPSettings.defaultURL()) {
        self.url = url
        server = MCPServer(version: DaemonManager.appVersion.short, tunnels: AppTunnels(session: session, system: system))
        let events = server.events
        Task { [weak self] in
            for await event in events { self?.hear(event) }
        }
    }

    var isEnabled: Bool { settings?.isEnabled ?? false }

    /// Why it does not listen though it is on. Also shown in the menu: another
    /// program on its port may have been sent the token.
    var failure: String? {
        if case .failed(let reason) = state { reason } else { nil }
    }

    /// Never `localhost`: it is tried on ::1 first, where another program may
    /// listen and be sent the token.
    var address: String {
        "http://127.0.0.1:\(settings?.port ?? MCPSettings.defaultPort)\(MCPServer.path)"
    }

    // MARK: - Lifecycle

    /// Opens the port if the user left the server on.
    func start() async {
        do {
            settings = try MCPSettings.load(from: url)
        } catch {
            settingsError = error.localizedDescription
        }
        await follow().value
    }

    func stop() async {
        await change?.value
        await server.stop()
        state = .off
    }

    // MARK: - Preferences

    func setEnabled(_ enabled: Bool) {
        if var settings = current() {
            settings.isEnabled = enabled
            save(settings)
        } else {
            var (settings, token) = MCPSettings.create()
            settings.isEnabled = enabled
            save(settings, newToken: token)
        }
    }

    /// Followed from the next request on.
    func setAccess(_ access: MCPSettings.Access) {
        guard var settings = current() else { return }
        settings.access = access
        save(settings)
    }

    /// The previous token is refused from the next request on. Also opens the
    /// port again if another program held it.
    func renewToken() {
        guard var settings = current() else { return }
        let token = settings.renewToken()
        save(settings, newToken: token)
    }

    func retry() {
        follow()
    }

    func forgetNewToken() {
        newToken = nil
    }

    /// Read from the file again: the port is changed there, by hand.
    private func current() -> MCPSettings? {
        (try? MCPSettings.load(from: url)) ?? settings
    }

    private func save(_ edited: MCPSettings, newToken token: String? = nil) {
        do {
            try edited.save(to: url)
        } catch {
            settingsError = String(localized: "Could not save: \(error.localizedDescription)")
            return
        }
        settings = edited
        newToken = token
        settingsError = nil
        follow()
    }

    /// Brings the server in line with the settings, one change after another.
    @discardableResult
    private func follow() -> Task<Void, Never> {
        let previous = change
        let next = Task {
            await previous?.value
            await align()
        }
        change = next
        return next
    }

    private func align() async {
        guard let settings, settings.isEnabled else {
            await server.stop()
            state = .off
            return
        }
        guard state != .listening(port: settings.port) else {
            await server.apply(settings)
            return
        }
        do {
            try await server.start(settings)
            state = .listening(port: settings.port)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func hear(_ event: MCPServer.Event) {
        switch event {
        case .called(let command, let date): lastCall = (command, date)
        case .failed(let error):             state = .failed(error.localizedDescription)
        }
    }
}

/// The tunnels as the menu shows them, for the MCP server, whose answers are in
/// English like the definitions of its commands.
private struct AppTunnels: TunnelControlling {
    let session: TunnelsViewModel
    let system: SystemTunnelsModel

    @MainActor func overview() async -> TunnelOverview {
        await system.refresh()
        let service: TunnelOverview.Service = if !system.isServiceEnabled {
            .disabled
        } else if let status = system.status {
            .running(version: status.version, configProblem: status.configProblem?.english)
        } else {
            .unreachable(system.lastError?.english)
        }
        var tunnels = system.tunnels.compactMap { tunnel in
            system.status(for: tunnel.id).map { TunnelSnapshot(tunnel: tunnel, status: $0) }
        }
        for tunnel in session.tunnels {
            tunnels.append(TunnelSnapshot(tunnel: tunnel, status: await session.status(of: tunnel)))
        }
        return TunnelOverview(service: service, tunnels: tunnels)
    }

    @MainActor func log(of tunnel: TunnelSnapshot, last count: Int) async throws -> [String] {
        switch tunnel.mode {
        case .session: Array(await session.logLines(for: tunnel.status.id).suffix(count))
        case .system:  try await system.logLines(for: tunnel.status.id, last: count)
        }
    }

    @MainActor func start(_ tunnel: TunnelSnapshot) async throws {
        let id = tunnel.status.id
        switch tunnel.mode {
        case .session: await session.startTunnel(id: id)
        // Enabled already, it only awaits its next attempt.
        case .system:  try await tunnel.status.enabled ? system.restart(id: id) : system.setEnabled(id: id, true)
        }
    }

    @MainActor func stop(_ tunnel: TunnelSnapshot) async throws {
        switch tunnel.mode {
        case .session: await session.stopTunnel(id: tunnel.status.id)
        case .system:  try await system.setEnabled(id: tunnel.status.id, false)
        }
    }

    @MainActor func restart(_ tunnel: TunnelSnapshot) async throws {
        switch tunnel.mode {
        case .session: await session.restartTunnel(id: tunnel.status.id)
        case .system:  try await system.restart(id: tunnel.status.id)
        }
    }
}
