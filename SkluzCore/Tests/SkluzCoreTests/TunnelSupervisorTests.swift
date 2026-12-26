import Foundation
import Testing
@testable import SkluzCore

/// Runs the real supervisor against a fake ssh (a shell script that ignores
/// its arguments). Backoff sleeps are recorded and shortened, so the
/// schedule is checked without waiting for it.
struct TunnelSupervisorTests {

    // MARK: - Harness

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _delays: [Double] = []
        private var _changes: [TunnelSupervisor.StateChange] = []

        func record(delay: Duration) { lock.withLock { _delays.append(delay.timeInterval) } }
        func record(change: TunnelSupervisor.StateChange) { lock.withLock { _changes.append(change) } }
        var delays: [Double] { lock.withLock { _delays } }
        var states: [TunnelState] { lock.withLock { _changes.map(\.state) } }
    }

    private enum SleepBehavior {
        /// Backoff delays elapse almost at once.
        case fast
        /// Backoff delays never elapse unless the task is cancelled.
        case hang
    }

    private struct Harness {
        let supervisor: TunnelSupervisor
        let recorder: Recorder
        let observer: Task<Void, Never>
    }

    /// Fake ssh scripts, run as `/bin/sh <script>` rather than launched
    /// directly: macOS assesses a freshly written executable at launch and
    /// can leave it suspended at `_dyld_start` under parallel load.
    private func makeFakeSSH(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SkluzFakeSSH-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("ssh.sh")
        try Data("\(body)\n".utf8).write(to: url)
        return url
    }

    /// `timeScale` speeds up the supervisor's clock, so that a fake ssh living
    /// 0.5 s real counts as 50 s of uptime.
    private func makeHarness(script: String, sleep: SleepBehavior, timeScale: Double = 1,
                             logStore: LogStore? = nil) throws -> Harness {
        let recorder = Recorder()
        let start = Date()
        let environment = TunnelSupervisor.Environment(
            sshExecutable: URL(fileURLWithPath: "/bin/sh"),
            leadingArguments: [try makeFakeSSH(script).path(percentEncoded: false)],
            systemPaths: .standard,
            now: { start.addingTimeInterval(Date().timeIntervalSince(start) * timeScale) },
            sleep: { delay in
                recorder.record(delay: delay)
                switch sleep {
                case .fast: try await Task.sleep(for: .milliseconds(5))
                case .hang: try await Task.sleep(for: .seconds(3600))
                }
            },
            random: { 0.5 }
        )
        let supervisor = TunnelSupervisor(environment: environment, logStore: logStore)
        let observer = Task {
            for await change in supervisor.stateChanges {
                recorder.record(change: change)
            }
        }
        return Harness(supervisor: supervisor, recorder: recorder, observer: observer)
    }

    private func waitUntil(_ recorder: Recorder, timeout: Duration = .seconds(10),
                           _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition; states: \(recorder.states), delays: \(recorder.delays)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func systemTunnel() -> TunnelConfig {
        TunnelConfig(name: "sys", mode: .system, type: .localForward, host: "h", user: "u",
                     keyRef: .managed("k"), localPort: 18000, remoteHost: "localhost", remotePort: 80)
    }

    private func sessionTunnel(autoRestart: Bool) -> TunnelConfig {
        TunnelConfig(name: "ses", type: .localForward, host: "h", localPort: 18001,
                     remoteHost: "localhost", remotePort: 80, autoRestart: autoRestart)
    }

    // MARK: - Backoff schedules

    @Test func systemBackoffIsExponentialAndNeverGivesUp() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .fast)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)

        try await waitUntil(h.recorder) { h.recorder.delays.count >= 9 }
        await h.supervisor.stop(id: tunnel.id)

        #expect(Array(h.recorder.delays.prefix(9)) == [1, 2, 4, 8, 16, 32, 60, 60, 60])
        #expect(!h.recorder.states.contains { if case .failed = $0 { true } else { false } })
        h.observer.cancel()
    }

    @Test func sessionBackoffGivesUpAfterFiveAttempts() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .fast)
        await h.supervisor.start(sessionTunnel(autoRestart: true))

        try await waitUntil(h.recorder) {
            h.recorder.states.contains { if case .failed = $0 { true } else { false } }
        }

        #expect(h.recorder.delays == [2, 5, 15, 30, 60])
        guard case .failed(let reason, _) = h.recorder.states.last else {
            Issue.record("Expected a final .failed state")
            return
        }
        #expect(reason.french.hasPrefix("Reconnexion abandonnée après 5 tentatives."))
        h.observer.cancel()
    }

    @Test func sessionWithoutAutoRestartFailsAtOnce() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .fast)
        await h.supervisor.start(sessionTunnel(autoRestart: false))

        try await waitUntil(h.recorder) {
            h.recorder.states.contains { if case .failed = $0 { true } else { false } }
        }
        #expect(h.recorder.delays.isEmpty)
        h.observer.cancel()
    }

    @Test func sessionCleanExitStopsButSystemRestarts() async throws {
        let session = try makeHarness(script: "exit 0", sleep: .fast)
        await session.supervisor.start(sessionTunnel(autoRestart: true))
        try await waitUntil(session.recorder) { session.recorder.states.last == .stopped }
        #expect(session.recorder.delays.isEmpty)
        session.observer.cancel()

        let system = try makeHarness(script: "exit 0", sleep: .hang)
        let tunnel = systemTunnel()
        await system.supervisor.start(tunnel)
        try await waitUntil(system.recorder) { system.recorder.delays.count == 1 }
        await system.supervisor.stop(id: tunnel.id)
        system.observer.cancel()
    }

    // MARK: - Counter reset after a stable run

    @Test func quickFailuresKeepGrowingTheDelay() async throws {
        let h = try makeHarness(script: "exit 1", sleep: .fast, timeScale: 100)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count >= 3 }
        await h.supervisor.stop(id: tunnel.id)

        #expect(Array(h.recorder.delays.prefix(3)) == [1, 2, 4])
        h.observer.cancel()
    }

    @Test func stableRunsResetTheCounter() async throws {
        // 0.5 s real × 100 = 50 s of uptime, beyond the 30 s threshold.
        let h = try makeHarness(script: "sleep 0.5; exit 1", sleep: .fast, timeScale: 100)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count >= 3 }
        await h.supervisor.stop(id: tunnel.id)

        #expect(Array(h.recorder.delays.prefix(3)) == [1, 1, 1])
        h.observer.cancel()
    }

    // MARK: - Network events (System mode)

    @Test func networkBackRetriesImmediatelyWithFreshCounter() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .hang)
        let (events, network) = AsyncStream.makeStream(of: NetworkEvent.self)
        await h.supervisor.watchNetwork(events)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 1 }

        network.yield(.available)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 2 }
        await h.supervisor.stop(id: tunnel.id)

        // Without the reset the second delay would be 2 s.
        #expect(h.recorder.delays == [1, 1])
        h.observer.cancel()
    }

    @Test func interfaceChangeRestartsRunningSystemTunnels() async throws {
        let h = try makeHarness(script: "exec sleep 60", sleep: .fast)
        let (events, network) = AsyncStream.makeStream(of: NetworkEvent.self)
        await h.supervisor.watchNetwork(events)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)

        func runningPIDs() -> [Int32] {
            h.recorder.states.compactMap { if case .running(let pid, _) = $0 { pid } else { nil } }
        }
        try await waitUntil(h.recorder) { runningPIDs().count == 1 }
        let firstPID = runningPIDs()[0]

        network.yield(.interfacesChanged)
        try await waitUntil(h.recorder) { runningPIDs().count == 2 }
        let secondPID = runningPIDs()[1]

        #expect(secondPID != firstPID)
        #expect(!TunnelSupervisor.isAlive(firstPID))
        #expect(h.recorder.delays.isEmpty)
        #expect(!h.recorder.states.contains { if case .reconnecting = $0 { true } else { false } })

        await h.supervisor.stopAll()
        try await waitUntil(h.recorder) { !TunnelSupervisor.isAlive(secondPID) }
        h.observer.cancel()
    }

    @Test func sessionTunnelsIgnoreNetworkEvents() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .hang)
        let (events, network) = AsyncStream.makeStream(of: NetworkEvent.self)
        await h.supervisor.watchNetwork(events)
        let tunnel = sessionTunnel(autoRestart: true)
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 1 }

        network.yield(.available)
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.recorder.delays == [2])

        await h.supervisor.stop(id: tunnel.id)
        h.observer.cancel()
    }

    @Test func lastFailureKeepsTheSSHErrorAcrossReconnections() async throws {
        let h = try makeHarness(script: "echo 'ssh: connect to host h port 22: Connection refused' >&2; exit 255",
                                sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 1 }

        #expect(await h.supervisor.lastFailure(for: tunnel.id)
                == "ssh: connect to host h port 22: Connection refused")
        await h.supervisor.stop(id: tunnel.id)
        h.observer.cancel()
    }

    /// ssh ends its error lines with CRLF, a single Character in Swift.
    @Test func crlfStderrKeepsOnlyTheLastLine() async throws {
        let h = try makeHarness(
            script: "printf 'bind [127.0.0.1]:18000: Address already in use\\r\\nCould not request local forwarding.\\r\\n' >&2; exit 255",
            sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 1 }

        #expect(await h.supervisor.lastFailure(for: tunnel.id) == "Could not request local forwarding.")
        await h.supervisor.stop(id: tunnel.id)
        h.observer.cancel()
    }

    /// ssh exits 0 when killed with SIGTERM: the reason must still be kept.
    @Test func cleanExitStillRecordsAReason() async throws {
        let h = try makeHarness(script: "exit 0", sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { h.recorder.delays.count == 1 }

        let reason = await h.supervisor.lastFailure(for: tunnel.id)
        #expect(reason?.english.contains("code 0") == true)
        await h.supervisor.stop(id: tunnel.id)
        h.observer.cancel()
    }

    /// ssh keeps running when the server refuses a forwarded connection:
    /// the refusal must be visible while the tunnel is up.
    @Test func refusedForwardIsReportedWhileRunning() async throws {
        let h = try makeHarness(
            script: "printf 'channel 2: open failed: administratively prohibited: open failed\\r\\n' >&2; exec sleep 60",
            sleep: .fast)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) {
            h.recorder.states.contains { if case .running = $0 { true } else { false } }
        }

        let refusal = await h.supervisor.forwardFailure(for: tunnel.id)
        #expect(refusal?.line == "channel 2: open failed: administratively prohibited: open failed")
        await h.supervisor.stopAll()
        h.observer.cancel()
    }

    // MARK: - What the user is told

    private func status(_ h: Harness, _ tunnel: TunnelConfig) async -> TunnelStatus {
        await h.supervisor.status(of: tunnel, state: h.supervisor.states[tunnel.id],
                                  lastError: h.supervisor.lastFailure(for: tunnel.id), reconnections: 0)
    }

    @Test func refusedForwardsAreExplainedAndCounted() async throws {
        let h = try makeHarness(script: """
            echo 'channel 2: open failed: connect failed: No route to host' >&2; echo 'Bienvenue' >&2; sleep 0.2
            echo 'channel 2: open failed: connect failed: Connection refused' >&2; exec sleep 60
            """, sleep: .fast)
        for tunnel in [systemTunnel(), sessionTunnel(autoRestart: false)] {
            let deadline = ContinuousClock.now + .seconds(10)
            await h.supervisor.start(tunnel)
            var told = await status(h, tunnel)
            while told.phase != .up || told.forwardErrors != 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                told = await status(h, tunnel)
            }
            #expect(told.forwardErrors == 2)
            #expect(told.forwardError?.french
                    == "Aucun service n'écoute sur localhost:80 côté serveur : les connexions au tunnel échouent.")
            // Said to start for half a second, connected or not.
            let starting = await h.supervisor.status(of: tunnel, state: .starting, lastError: "Broken pipe", reconnections: 1)
            #expect(starting.forwardErrors == 2 && starting.forwardError == told.forwardError)
            #expect(starting.lastError == "Broken pipe")
        }
        // Through a SOCKS proxy, it is one site among others that is refused.
        var proxy = sessionTunnel(autoRestart: false)
        proxy.type = .dynamic
        await h.supervisor.start(proxy)
        while await status(h, proxy).phase != .up { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await h.supervisor.forwardFailure(for: proxy.id) != nil)
        #expect(await status(h, proxy).forwardError == nil)
        #expect(await status(h, proxy).forwardErrors == nil)
        await h.supervisor.stopAll()
        h.observer.cancel()
    }

    /// In Session mode too: a changed key looks like any failure, and the user
    /// must know why before anything is approved.
    @Test func aChangedHostKeyIsRecognised() async throws {
        let store = LogStore()
        let h = try makeHarness(script: """
            echo '@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @' >&2
            echo 'Host key verification failed.' >&2; exit 255
            """, sleep: .hang, logStore: store)
        for tunnel in [systemTunnel(), sessionTunnel(autoRestart: false)] {
            await h.supervisor.start(tunnel)
            let deadline = ContinuousClock.now + .seconds(10)
            while await status(h, tunnel).phase != .hostKeyChanged, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await status(h, tunnel).phase == .hostKeyChanged)
            await h.supervisor.stop(id: tunnel.id)
        }
        h.observer.cancel()
    }

    @Test func theAwaitedAttemptIsTold() {
        #expect(TunnelStatus(tunnel: systemTunnel(), state: .reconnecting(attempt: 3), lastError: nil, reconnections: 9).attempt == 3)
        #expect(TunnelStatus(tunnel: systemTunnel(), state: .starting, lastError: nil, reconnections: 9).attempt == nil)
    }

    /// `nc` in the place of an ssh that is connected: it holds the port. On the
    /// other loopback address, or not yet connected, it does not.
    @Test func onlyThePortHeldBySSHCounts() async throws {
        var tunnel = sessionTunnel(autoRestart: false)
        tunnel.localPort = .random(in: 20_000..<49_000)
        for (script, address, expected) in [
            ("exec /usr/bin/nc -l 127.0.0.1 \(tunnel.localPort)", nil, true),
            ("exec /usr/bin/nc -l 0.0.0.0 \(tunnel.localPort)", nil, true),
            ("exec /usr/bin/nc -l ::1 \(tunnel.localPort)", "::1", true),
            ("exec /usr/bin/nc -l ::1 \(tunnel.localPort)", nil, false),
            ("exec /usr/bin/nc -l 127.0.0.1 \(tunnel.localPort - 1)", nil, false),
            ("exec sleep 60", nil, false)
        ] as [(String, String?, Bool)] {
            tunnel.localBindAddress = address
            let h = try makeHarness(script: script, sleep: .hang)
            await h.supervisor.start(tunnel)
            try await waitUntil(h.recorder) { if case .running? = h.recorder.states.last { true } else { false } }
            #expect(await status(h, tunnel).listening == expected, "\(script)")
            await h.supervisor.stop(id: tunnel.id)
            #expect(await status(h, tunnel).listening == nil)
            h.observer.cancel()
        }
    }

    /// The processes of root say nothing to a user: unknown is not « no ».
    @Test func whatCannotBeReadIsUnknown() {
        #expect(TunnelSupervisor.isListening(pid: 1, address: "127.0.0.1", port: 80) == nil)
        #expect(TunnelSupervisor.isListening(pid: getpid(), address: "mac.local", port: 80) == nil)
        #expect(TunnelSupervisor.isListening(pid: getpid(), address: "127.0.0.1", port: 1) == false)
    }

    @Test func aTunnelIsReachedOnThisMac() {
        for (bind, address) in [(nil, "127.0.0.1"), ("localhost", "127.0.0.1"), ("*", "127.0.0.1"), ("0.0.0.0", "127.0.0.1"),
                                ("::", "::1"), ("::1", "::1"), ("192.168.1.20", "192.168.1.20")] as [(String?, String)] {
            #expect(systemTunnel().with { $0.localBindAddress = bind }.localAddress == address)
        }
        #expect(sessionTunnel(autoRestart: false).with { $0.type = .dynamic }.localAddress == "127.0.0.1")
        #expect(sessionTunnel(autoRestart: false).with { $0.type = .remoteForward }.localAddress == nil)
    }

    // MARK: - Stop, then start at once

    /// The launches of a fake ssh: its PID and the forward it was given.
    private struct LaunchLog {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SkluzLaunches-\(UUID().uuidString)")

        private var lines: [[Substring]] {
            ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: " ") }
        }
        /// Local ports, in launch order.
        var ports: [Int] { lines.compactMap { $0.last?.split(separator: ":").dropFirst().first.flatMap { Int($0) } } }
        var lastPID: Int32? { lines.last?.first.flatMap { Int32($0) } }

        /// Runs `onOldPort` for port 18000, then waits to be stopped. A child
        /// ignores SIGTERM and keeps stderr open, as a ProxyJump's ssh may:
        /// the exit is then handled 0.5 s late. It logs the launch (`$$` is
        /// still the parent), so both are ready once the line is there.
        func script(onOldPort: String, onSIGTERM: String = "exit 0") -> String {
            """
            while [ "$1" != -L ]; do shift; done
            trap '\(onSIGTERM)' TERM
            (trap '' TERM; echo "$$ $2" >> '\(url.path(percentEncoded: false))'; exec sleep 10) &
            case $2 in *:18000:*) \(onOldPort);; esac
            wait
            """
        }
    }

    /// Stops a tunnel once `isReady`, starts it at once on another port, and
    /// checks that this new ssh is the only one launched, and still followed.
    private func checkRestart(onOldPort: String, stopWhen isReady: (LaunchLog) -> Bool) async throws {
        let log = LaunchLog()
        let h = try makeHarness(script: log.script(onOldPort: onOldPort), sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { isReady(log) }

        await h.supervisor.stop(id: tunnel.id)
        #expect(await h.supervisor.states[tunnel.id] == .stopped)
        await h.supervisor.start(tunnel.with { $0.localPort = 18002 })

        // Long enough for the late end of the old ssh to be handled.
        try await waitUntil(h.recorder, timeout: .seconds(3)) {
            guard log.ports.last == 18002, case .running(let pid, _) = h.recorder.states.last else { return false }
            return pid == log.lastPID
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.ports == [18000, 18002])
        guard case .running(let pid, _) = await h.supervisor.states[tunnel.id] else {
            Issue.record("The new ssh is no longer followed; states: \(h.recorder.states)")
            await h.supervisor.stopAll()
            return
        }
        #expect(pid == log.lastPID)
        await h.supervisor.stop(id: tunnel.id)
        #expect(!TunnelSupervisor.isAlive(pid))
        h.observer.cancel()
    }

    @Test func startRightAfterStopRunsTheNewConfiguration() async throws {
        try await checkRestart(onOldPort: ":") { $0.ports == [18000] }
    }

    /// ssh had exited by itself, just before the stop.
    @Test func lateEndOfTheOldRunLeavesTheNewOneAlone() async throws {
        try await checkRestart(onOldPort: "exit 1") { $0.lastPID.map { !TunnelSupervisor.isAlive($0) } ?? false }
    }

    /// Killed after 3 s, and really gone when `stop` returns: its local port
    /// is free.
    @Test func stopKillsAnSSHThatIgnoresSIGTERM() async throws {
        let h = try makeHarness(script: "trap '' TERM; exec sleep 10", sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        var pid: Int32?
        try await waitUntil(h.recorder) {
            if case .running(let running, _) = h.recorder.states.last { pid = running }
            return pid != nil
        }

        await h.supervisor.stop(id: tunnel.id)
        #expect(!TunnelSupervisor.isAlive(try #require(pid)))
        #expect(await h.supervisor.states[tunnel.id] == .stopped)
        h.observer.cancel()
    }

    // MARK: - Restart

    private func runningPID(_ h: Harness, _ tunnel: TunnelConfig) async -> Int32? {
        if case .running(let pid, _) = await h.supervisor.states[tunnel.id] { pid } else { nil }
    }

    /// One new ssh, with the configuration given, and no trace of a failure.
    @Test func aRestartReplacesTheSSH() async throws {
        let log = LaunchLog()
        // The fake ssh finds its port after an address.
        let session = systemTunnel().with { $0.mode = .session; $0.keyRef = nil; $0.localBindAddress = "127.0.0.1" }
        for tunnel in [systemTunnel(), session] {
            try? FileManager.default.removeItem(at: log.url)
            let h = try makeHarness(script: log.script(onOldPort: ":"), sleep: .hang)
            await h.supervisor.start(tunnel)
            try await waitUntil(h.recorder) { log.ports == [18000] }
            let old = try #require(log.lastPID)

            await h.supervisor.restart(tunnel.with { $0.localPort = 18002 })
            #expect(!TunnelSupervisor.isAlive(old))
            #expect(await h.supervisor.states[tunnel.id] == .starting)
            // Long enough for the late end of the old ssh to be handled.
            try await Task.sleep(for: .milliseconds(800))
            #expect(log.ports == [18000, 18002])
            #expect(await runningPID(h, tunnel) == log.lastPID)
            #expect(await h.supervisor.lastFailure(for: tunnel.id) == nil)
            #expect(h.recorder.delays.isEmpty)
            await h.supervisor.stopAll()
            h.observer.cancel()
        }
    }

    /// It was awaiting its next attempt, or had given up: now, and as if it had
    /// never failed.
    @Test func aRestartDoesNotWaitForTheNextAttempt() async throws {
        let h = try makeHarness(script: "exit 255", sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        for count in 1...3 {
            try await waitUntil(h.recorder) { h.recorder.delays.count == count }
            await h.supervisor.restart(tunnel)
        }
        try await waitUntil(h.recorder) { h.recorder.delays.count == 4 }
        #expect(h.recorder.delays == [1, 1, 1, 1])
        await h.supervisor.stop(id: tunnel.id)

        let failed = try makeHarness(script: "exit 255", sleep: .hang)
        let session = sessionTunnel(autoRestart: false)
        for count in 1...2 {
            await failed.supervisor.restart(session)
            try await waitUntil(failed.recorder) {
                failed.recorder.states.filter { if case .failed = $0 { true } else { false } }.count == count
            }
        }
        h.observer.cancel()
        failed.observer.cancel()
    }

    /// The user stops the tunnel, or quits, while its ssh takes its time to end:
    /// it must not come back.
    @Test func aStopDuringARestartWins() async throws {
        for stops in [{ await $0.stop(id: $1) }, { supervisor, _ in await supervisor.stopAll() }]
            as [@Sendable (TunnelSupervisor, UUID) async -> Void] {
            let log = LaunchLog()
            let h = try makeHarness(script: log.script(onOldPort: ":", onSIGTERM: "sleep 0.4; exit 0"), sleep: .hang)
            let tunnel = systemTunnel()
            await h.supervisor.start(tunnel)
            try await waitUntil(h.recorder) { log.ports == [18000] }
            async let restart: Void = h.supervisor.restart(tunnel)
            try await Task.sleep(for: .milliseconds(150))
            await stops(h.supervisor, tunnel.id)
            await restart
            try await Task.sleep(for: .milliseconds(700))
            #expect(log.ports == [18000])
            #expect(await h.supervisor.states[tunnel.id] == .stopped)
            h.observer.cancel()
        }
    }

    /// Whoever asks last, or both at once: the tunnel ends up running, once.
    @Test func restartsAtTheSameTimeLeaveASingleSSH() async throws {
        let log = LaunchLog()
        let h = try makeHarness(script: log.script(onOldPort: ":", onSIGTERM: "sleep 0.4; exit 0"), sleep: .hang)
        let tunnel = systemTunnel()
        await h.supervisor.start(tunnel)
        try await waitUntil(h.recorder) { log.ports == [18000] }
        async let stop: Void = h.supervisor.stop(id: tunnel.id)
        try await Task.sleep(for: .milliseconds(100))
        async let first: Void = h.supervisor.restart(tunnel)
        async let second: Void = h.supervisor.restart(tunnel)
        _ = await (stop, first, second)
        try await Task.sleep(for: .milliseconds(800))
        #expect(log.ports == [18000, 18000])
        #expect(await runningPID(h, tunnel) == log.lastPID)
        await h.supervisor.stopAll()
        h.observer.cancel()
    }

    // MARK: - Validation and auto-start

    @Test func invalidTunnelFailsWithoutSpawning() async throws {
        let h = try makeHarness(script: "touch \"$0.spawned\"", sleep: .fast)
        var tunnel = systemTunnel()
        tunnel.host = "-oProxyCommand=touch /tmp/pwn"
        await h.supervisor.start(tunnel)

        try await waitUntil(h.recorder) {
            h.recorder.states.contains { if case .failed = $0 { true } else { false } }
        }
        #expect(!h.recorder.states.contains(.starting))
        h.observer.cancel()
    }

    @Test func autoStartSelectsEnabledTunnelsNotAlreadyRunning() {
        let auto = sessionTunnel(autoRestart: false).with { $0.autoStart = true }
        let manual = sessionTunnel(autoRestart: false)
        let disabled = sessionTunnel(autoRestart: false).with { $0.autoStart = true; $0.enabled = false }
        let adopted = sessionTunnel(autoRestart: false).with { $0.autoStart = true }

        let picked = TunnelSupervisor.autoStartCandidates(among: [auto, manual, disabled, adopted],
                                                          alreadyRunning: [adopted.id])
        #expect(picked.map(\.id) == [auto.id])
    }
}

private extension TunnelConfig {
    func with(_ change: (inout TunnelConfig) -> Void) -> TunnelConfig {
        var copy = self
        change(&copy)
        return copy
    }
}

struct StderrCaptureTests {

    /// Whatever a server writes, what is kept of each line is bounded.
    @Test(arguments: ["x", "\u{0301}"]) func aLongLineIsCut(_ filling: String) {
        let capture = StderrCapture()
        let lines = capture.absorb(Data(("a" + String(repeating: filling, count: 50_000) + "\nfin\n").utf8))
        #expect(lines.count == 2 && lines.last == "fin" && capture.lastLine == "fin")
        #expect(lines[0].unicodeScalars.count == StderrCapture.maxLine)
        #expect(lines[0].unicodeScalars.last == "…")
    }

    @Test func aLineThatFitsIsKeptWhole() {
        let line = String(repeating: "é", count: StderrCapture.maxLine)
        #expect(StderrCapture().absorb(Data("\n\(line)\r\n\n".utf8)) == [line])
    }
}
