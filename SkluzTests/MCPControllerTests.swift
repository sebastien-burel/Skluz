import Darwin
import Foundation
import SkluzCore
import SkluzMCP
import SwiftUI
import Testing
@testable import Skluz

/// The server as Preferences drive it, on real ports and a temporary file.
@MainActor
struct MCPControllerTests {

    private let folder = FileManager.default.temporaryDirectory.appending(path: "skluz-mcp-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "mcp.json") }

    private func controller(_ tunnels: [TunnelConfig] = [], runner: TunnelSupervisor = TunnelSupervisor(),
                            logStore: LogStore = LogStore()) async throws -> MCPController {
        let store = TunnelStore(storageURL: folder.appending(path: "tunnels.json"))
        for tunnel in tunnels { try await store.upsert(tunnel) }
        let session = TunnelsViewModel(store: store, runner: runner, configParser: SSHConfigParser(), logStore: logStore)
        await session.load()
        return MCPController(session: session, system: SystemTunnelsModel(), url: url)
    }

    /// Settings already there, on a port nobody uses.
    private func writeSettings(enabled: Bool = true, access: MCPSettings.Access = .read) throws -> (port: UInt16, token: String) {
        var (settings, token) = MCPSettings.create()
        settings.isEnabled = enabled
        settings.access = access
        settings.port = try #require(HeldPort.anywhere()).release()
        try settings.save(to: url)
        return (settings.port, token)
    }

    /// `nil` when nothing answers.
    private func ask(_ port: UInt16, _ token: String, _ command: String = "list_tunnels",
                     tunnel: String = "") async -> (status: Int, text: String)? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"""
            {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(command)","arguments":{"tunnel":"\#(tunnel)"},\#
            "_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28",\#
            "io.modelcontextprotocol/clientCapabilities":{}}}}
            """#.utf8)
        for (name, value) in ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/call", "Mcp-Name": command,
                              "Authorization": "Bearer \(token)"] {
            request.setValue(value, forHTTPHeaderField: name)
        }
        guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        return (status, String(decoding: data, as: UTF8.self))
    }

    /// Never turned on: nothing listens and nothing is written.
    @Test func itIsOffByDefault() async throws {
        let mcp = try await controller()
        await mcp.start()
        #expect(!mcp.isEnabled && mcp.state == .off && mcp.settingsError == nil && mcp.newToken == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(mcp.address == "http://127.0.0.1:8820/mcp")
    }

    @Test func itComesBackByItselfWhenItWasLeftOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        #expect(mcp.state == .listening(port: port) && mcp.newToken == nil)
        #expect(mcp.address == "http://127.0.0.1:\(port)/mcp")
        #expect(await ask(port, token)?.status == 200)
        await mcp.stop()
        #expect(await ask(port, token) == nil)
    }

    /// macOS keeps the sheet on the screen when it opens, not when it widens.
    @Test func settingsKeepTheirWidth() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try writeSettings()
        let mcp = try await controller()
        let view = NSHostingView(rootView: PreferencesView(system: SystemTunnelsModel(), mcp: mcp))
        var widths: [CGFloat] = []
        func measure() async throws {
            try await Task.sleep(for: .milliseconds(100))
            view.layoutSubtreeIfNeeded()
            widths.append(view.fittingSize.width)
        }
        try await measure()
        await mcp.start()
        mcp.setAccess(.control)
        await mcp.change?.value
        try await measure()
        mcp.renewToken()
        await mcp.change?.value
        try await measure()
        await mcp.stop()
        #expect(widths == [500, 500, 500])
    }

    /// Turned off, nothing listens; turned on again, the token is the same.
    @Test func itIsTurnedOffAndOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        mcp.setEnabled(false)
        await mcp.change?.value
        #expect(mcp.state == .off)
        #expect(await ask(port, token) == nil)
        #expect(try MCPSettings.load(from: url)?.isEnabled == false)

        mcp.setEnabled(true)
        await mcp.change?.value
        #expect(mcp.state == .listening(port: port) && mcp.newToken == nil)
        #expect(await ask(port, token)?.status == 200)

        // Clicks faster than the port: the last one wins.
        for clicks in [[false, true], [false, true, false]] {
            for enabled in clicks {
                mcp.setEnabled(enabled)
                await Task.yield()
            }
            await mcp.change?.value
            #expect(mcp.state == (mcp.isEnabled ? .listening(port: port) : .off))
            #expect(await ask(port, token)?.status == (mcp.isEnabled ? 200 : nil))
        }
    }

    /// From the next request on, the port staying open and the token the same.
    @Test func theAccessIsFollowedAtOnce() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        for access in [MCPSettings.Access.control, .read] {
            mcp.setAccess(access)
            await mcp.change?.value
            #expect(mcp.settings?.access == access && mcp.newToken == nil && mcp.state == .listening(port: port))
            #expect(try MCPSettings.load(from: url)?.access == access)
            let answer = try #require(await ask(port, token, "restart_tunnel", tunnel: "Base")).text
            #expect(answer.contains(access == .control ? "No tunnel is named “Base”." : "restart_tunnel is not allowed"))
        }
        await mcp.stop()
    }

    @Test func aNewTokenIsShownOnceAndRefusesTheOldOne() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, old) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        mcp.renewToken()
        let new = try #require(mcp.newToken)
        await mcp.change?.value
        #expect(await ask(port, new)?.status == 200)
        #expect(await ask(port, old)?.status == 401)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains(new))
        mcp.forgetNewToken()
        #expect(mcp.newToken == nil)
        await mcp.stop()
    }

    /// A file that cannot be used keeps the server off and says so; turning it
    /// on starts afresh.
    @Test func unusableSettingsKeepItOff() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in ["", "{", #"{"version": 2, "enabled": true}"#, #"{"version": 1, "enabled": true, "access": "read", "port": 8820}"#] {
            try Data(text.utf8).write(to: url)
            let mcp = try await controller()
            await mcp.start()
            #expect(!mcp.isEnabled && mcp.state == .off, "\(text)")
            #expect(mcp.settingsError?.contains("mcp.json") == true, "\(text)")
            #expect(try String(contentsOf: url, encoding: .utf8) == text)

            mcp.setEnabled(true)
            #expect(mcp.isEnabled && mcp.newToken != nil && mcp.settingsError == nil, "\(text)")
            #expect(try MCPSettings.load(from: url)?.tokenHash == mcp.settings?.tokenHash, "\(text)")
            await mcp.stop()
        }
    }

    @Test func theFirstTimeCreatesAToken() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let mcp = try await controller()
        await mcp.start()
        // Its default port may be in use on this Mac: only the file is checked.
        mcp.setEnabled(true)
        let token = try #require(mcp.newToken)
        #expect(token.hasPrefix("skluz_"))
        #expect(mcp.isEnabled && mcp.settings?.access == .read)
        #expect(try MCPSettings.load(from: url)?.tokenHash == mcp.settings?.tokenHash)
        mcp.setEnabled(false)
        #expect(mcp.newToken == nil)
        await mcp.stop()
    }

    /// Without a file, the server would come back with a token nobody knows.
    @Test func settingsThatCannotBeWrittenOpenNothing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, old) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        mcp.renewToken()
        await mcp.change?.value
        #expect(mcp.settingsError?.hasPrefix(String(localized: "Could not save: \("")")) == true)
        #expect(mcp.newToken == nil)
        #expect(await ask(port, old)?.status == 200)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        await mcp.stop()
    }

    @Test func aPortTakenIsReportedAndRetried() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = try #require(HeldPort.anywhere())
        var (settings, token) = MCPSettings.create()
        settings.isEnabled = true
        settings.port = other.port
        try settings.save(to: url)
        let mcp = try await controller()
        await mcp.start()
        #expect(mcp.state == .failed(MCPServerError.portInUse(other.port).text.localized))
        #expect(mcp.failure == MCPServerError.portInUse(other.port).text.localized)
        mcp.retry()
        await mcp.change?.value
        guard case .failed = mcp.state else { Issue.record("\(mcp.state)"); return }
        #expect(mcp.isEnabled)

        let port = other.release()
        mcp.retry()
        await mcp.change?.value
        #expect(mcp.state == .listening(port: port) && mcp.failure == nil)
        #expect(await ask(port, token)?.status == 200)
        await mcp.stop()
    }

    /// What the message advises: a new token, which also opens the port.
    @Test func aNewTokenOpensThePortAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = try #require(HeldPort.anywhere())
        var (settings, token) = MCPSettings.create()
        settings.isEnabled = true
        settings.port = other.port
        try settings.save(to: url)
        let mcp = try await controller()
        await mcp.start()
        let port = other.release()
        mcp.renewToken()
        await mcp.change?.value
        #expect(mcp.state == .listening(port: port))
        #expect(await ask(port, token)?.status == 401)
        #expect(await ask(port, try #require(mcp.newToken))?.status == 200)
        await mcp.stop()
    }

    /// The port is changed in the file, by hand: the next change follows it.
    @Test func aPortChangedByHandIsFollowed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (first, token) = try writeSettings()
        let mcp = try await controller()
        await mcp.start()
        var settings = try #require(try MCPSettings.load(from: url))
        settings.port = try #require(HeldPort.anywhere()).release()
        try settings.save(to: url)
        mcp.setEnabled(true)
        await mcp.change?.value
        #expect(mcp.state == .listening(port: settings.port))
        #expect(await ask(settings.port, token)?.status == 200)
        #expect(await ask(first, token) == nil)
        await mcp.stop()
    }

    /// The same tunnels as the menu, and nothing private.
    @Test func theSessionTunnelsAreListed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let mcp = try await controller([
            TunnelConfig(name: "Base", type: .localForward, host: "db.exemple.fr", user: "secret", localPort: 5433,
                         remoteHost: "db.interne", remotePort: 5432, proxyJump: "secret", extraArgs: ["secret"]),
            TunnelConfig(name: "Coupé", type: .dynamic, host: "relais.exemple.fr", localPort: 1080, enabled: false)
        ])
        await mcp.start()
        let text = try #require(await ask(port, token)).text
        #expect(text.contains(#"\n- Base (Session): stopped. 127.0.0.1:5433 to db.interne:5432, through db.exemple.fr."#))
        #expect(text.contains(#"\n- Coupé (Session): disabled. SOCKS proxy on 127.0.0.1:1080, through relais.exemple.fr."#))
        #expect(!text.contains("secret"))
        #expect(mcp.lastCall?.command == "list_tunnels")
        await mcp.stop()
    }

    /// Up, reconnecting and failed, as the menu shows them, with a script in
    /// the place of ssh.
    @Test func theStateOfSessionTunnelsIsTold() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let script = #"case "$*" in *ouvert*) exec sleep 30;; esac; echo "Connection refused" >&2; exit 255"#
        let runner = TunnelSupervisor(environment: .init(
            sshExecutable: URL(filePath: "/bin/sh"), leadingArguments: ["-c", script], systemPaths: .standard,
            now: { Date() }, sleep: { _ in try await Task.sleep(for: .seconds(60)) }, random: { 0 }))
        let mcp = try await controller([("ouvert", true), ("relance", true), ("perdu", false)].map { name, autoRestart in
            TunnelConfig(name: name, type: .localForward, host: name, localPort: 5433, remoteHost: "localhost",
                         remotePort: 5432, autoStart: true, autoRestart: autoRestart)
        }, runner: runner)
        await mcp.start()
        // Half a second goes by before ssh is considered up.
        var text = ""
        for _ in 0..<50 where !text.contains(": up for ") {
            try await Task.sleep(for: .milliseconds(100))
            text = try #require(await ask(port, token)).text
        }
        await runner.stopAll()
        await mcp.stop()
        let route = "127.0.0.1:5433 to localhost:5432, through"
        #expect(text.contains("3 tunnels, 1 up."))
        #expect(text.contains(#/- ouvert \(Session\): up for \d+ s\. /#), "\(text)")
        #expect(text.contains(#"- relance (Session): reconnecting. \#(route) relance. 1 reconnection. Last error:\n  > Connection refused"#), "\(text)")
        #expect(text.contains(#"- perdu (Session): failed. \#(route) perdu. Last error:\n  > Connection refused"#), "\(text)")
    }

    /// It may not know the calls, and would hang up on them.
    @Test func aServiceOfUnknownVersionIsNotAskedWhatIsNew() async {
        await #expect(throws: DaemonClientError.outdated) { try await SystemTunnelsModel().logLines(for: UUID(), last: 5) }
        await #expect(throws: DaemonClientError.outdated) { try await SystemTunnelsModel().restart(id: UUID()) }
    }

    /// Started, restarted and stopped as from the menu, a script in the place of
    /// ssh; what the assistant is told is what the port really does.
    @Test func aSessionTunnelIsControlled() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings(access: .control)
        let local = Int(try #require(HeldPort.anywhere()).release())
        let script = """
            case "$*" in
            *refus*) echo 'Permission denied (publickey).' >&2; exit 255;;
            *) exec /usr/bin/nc -lkd 127.0.0.1 \(local);;
            esac
            """
        let runner = TunnelSupervisor(environment: .init(
            sshExecutable: URL(filePath: "/bin/sh"), leadingArguments: ["-c", script], systemPaths: .standard,
            now: { Date() }, sleep: { _ in try await Task.sleep(for: .seconds(60)) }, random: { 0 }))
        let tunnels = [("Base", "ouvert", true), ("Refus", "refus", true), ("Coupé", "ouvert", false)].map { name, host, enabled in
            TunnelConfig(name: name, type: .localForward, host: host, localPort: local, remoteHost: "localhost", remotePort: 5432,
                         enabled: enabled)
        }
        let mcp = try await controller(tunnels, runner: runner)
        await mcp.start()
        func pid() async -> Int32? {
            if case .running(let pid, _) = await runner.states[tunnels[0].id] { pid } else { nil }
        }
        func answer(_ command: String, _ tunnel: String) async throws -> String {
            try #require(await ask(port, token, command, tunnel: tunnel)).text
        }

        #expect(try await answer("start_tunnel", "base").contains(#/Base started in \d\.\d s\. A connection to port /#))
        let first = await pid()
        #expect(try await answer("start_tunnel", "Base").contains("Base was already started. A connection to port"))
        #expect(await pid() == first && first != nil)
        #expect(try await answer("restart_tunnel", "Base").contains(#/Base restarted in \d\.\d s\. A connection to port /#))
        #expect(await pid() != first)
        #expect(try await answer("start_tunnel", "Refus").contains("already taken by another tunnel, “Base”."))
        #expect(try await answer("stop_tunnel", "Base").contains("Base stopped. Lasting stop: Skluz will not start "
            + "it by itself."))
        #expect(try await answer("restart_tunnel", "Base").contains("Base was not restarted. It is stopped."))
        #expect(await runner.states[tunnels[0].id] == .stopped)
        #expect(try await answer("start_tunnel", "Refus").contains(#"no longer tries to start it. Last error:\n> Permission denied (publickey).\n"#))
        #expect(try await answer("start_tunnel", "coupe").contains("Coupé was not started. It is disabled in Skluz."))
        #expect(await runner.states[tunnels[2].id] == nil)
        #expect(mcp.lastCall?.command == "start_tunnel")
        await runner.stopAll()
        await mcp.stop()
    }

    /// A script in the place of ssh: `nc` holds the port of the one that is
    /// connected.
    @Test func aSessionTunnelIsCheckedAndItsLogRead() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (port, token) = try writeSettings()
        let local = try #require(HeldPort.anywhere()).release(), taken = try #require(HeldPort.anywhere())
        let script = """
            case "$*" in
            *ouvert*) printf 'Bienvenue\\033[2J\\r\\n' >&2; exec /usr/bin/nc -lkd 127.0.0.1 \(local);;
            *change*) echo 'REMOTE HOST IDENTIFICATION HAS CHANGED!' >&2; echo 'Host key verification failed.' >&2; exit 255;;
            *) exec sleep 30;;
            esac
            """
        let logStore = LogStore()
        let runner = TunnelSupervisor(environment: .init(
            sshExecutable: URL(filePath: "/bin/sh"), leadingArguments: ["-c", script], systemPaths: .standard,
            now: { Date() }, sleep: { _ in try await Task.sleep(for: .seconds(60)) }, random: { 0 }), logStore: logStore)
        let mcp = try await controller([("ouvert", local), ("muet", local &+ 1), ("occupé", taken.port), ("change", local)].map {
            TunnelConfig(name: $0, type: .localForward, host: "h-" + $0.folding(options: .diacriticInsensitive, locale: nil),
                         localPort: Int($1), remoteHost: "localhost", remotePort: 5432, autoStart: true)
        }, runner: runner, logStore: logStore)
        await mcp.start()
        func answer(_ command: String, _ tunnel: String, until expected: String) async throws -> String {
            var text = ""
            for _ in 0..<50 where !text.contains(expected) {
                text = try #require(await ask(port, token, command, tunnel: tunnel)).text
                try await Task.sleep(for: .milliseconds(100))
            }
            return text
        }
        let log = try await answer("tunnel_logs", "ouvert", until: "Bienvenue")
        #expect(log.contains(#"Latest line from ssh, undated:\n> Bienvenue [2J"#), "\(log)")
        #expect(try await answer("check_tunnel", "ouvert", until: "works").contains("ouvert: works."))
        #expect(try await answer("check_tunnel", "muet", until: "established").contains("muet: not established yet."))
        #expect(try await answer("check_tunnel", "OCCUPE", until: "broken").contains("another program answers on port \(taken.port)"))
        let changed = try await answer("check_tunnel", "change", until: "blocked")
        #expect(changed.contains("change: blocked.") && changed.contains("approve nothing"), "\(changed)")
        #expect(mcp.lastCall?.command == "check_tunnel")
        await runner.stopAll()
        await mcp.stop()
    }
}

/// A port held by another program, then given back.
private final class HeldPort {
    private var fd = socket(AF_INET, SOCK_STREAM, 0)
    let port: UInt16

    /// Below the ports macOS gives to outgoing connections: a number used by
    /// one of them, on any address, is refused to the server.
    static func anywhere() -> HeldPort? {
        for _ in 0..<20 {
            if let held = HeldPort(.random(in: 20_000..<49_000)) { return held }
        }
        return nil
    }

    private init?(_ port: UInt16) {
        self.port = port
        let fd = fd
        guard Self.reach(port, { bind(fd, $0, $1) }), listen(fd, 1) == 0 else { return nil }
    }

    private static func reach(_ port: UInt16, _ call: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Bool {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call($0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    deinit { if fd >= 0 { close(fd) } }

    /// Returns once the port is free: a program that another test launches holds
    /// a copy of our socket for an instant.
    @discardableResult
    func release() -> UInt16 {
        close(fd)
        fd = -1
        for _ in 0..<200 {
            let client = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(client) }
            guard Self.reach(port, { connect(client, $0, $1) }) else { break }
            usleep(1000)
        }
        return port
    }
}
