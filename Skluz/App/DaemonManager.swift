import AppKit
import Foundation
import ServiceManagement
import SkluzCore

/// Thin wrapper around `SMAppService.daemon` for skluzd (`PLAN_SKLUZD.md`
/// phase 3).
enum DaemonManager {
    static let plistName = "net.haruni.skluzd.plist"
    static let requiredBundlePath = "/Applications/Skluz.app"

    enum Failure: LocalizedError {
        case notInApplications
        case staleBundle

        var errorDescription: String? {
            switch self {
            case .notInApplications: String(localized: "Move Skluz to the Applications folder, then open it again.")
            case .staleBundle:       String(localized: "Skluz was updated while it was running: relaunch it.")
            }
        }
    }

    private static var service: SMAppService {
        .daemon(plistName: plistName)
    }

    static var status: SMAppService.Status {
        service.status
    }

    /// launchd records the app location at registration: from a mounted DMG,
    /// Downloads (App Translocation) or a user-writable folder, the root
    /// daemon would break or be replaceable by any process of the user.
    static var isInstalledInApplications: Bool {
        Bundle.main.bundleURL.resolvingSymlinksInPath().path == requiredBundlePath
    }

    /// Why the installed bundle cannot host the root daemon: a bundle the
    /// user can write lets their processes swap in another team-signed
    /// `skluzd` that launchd would run as root.
    static var installationProblem: InstallationCheck.Problem? {
        InstallationCheck.firstProblem(bundle: Bundle.main.bundleURL)
    }

    /// The bundle on disk is not the one this process was launched from (an
    /// update replaced or removed it). macOS then cannot tie the running app
    /// to its bundle and refuses to register the service ("Operation not
    /// permitted"): the app must be relaunched.
    static var isRunningStaleBundle: Bool {
        let infoPlist = Bundle.main.bundleURL.appending(path: "Contents/Info.plist")
        guard let onDisk = NSDictionary(contentsOf: infoPlist) else { return true }
        return onDisk["CFBundleVersion"] as? String != Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    /// Opens a new instance from the bundle on disk, then quits this one.
    static func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundleURL.path(percentEncoded: false)]
        try? process.run()
        // Terminate from the run loop, never from a main-queue block: quitting
        // waits for a main-actor task (stopping the Session tunnels) that a
        // busy main queue would never run, deadlocking the old instance.
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    /// Relaunches from the new bundle once an update replaced this binary:
    /// the old process would be refused by the daemon (its signature can no
    /// longer be checked) and macOS no longer ties it to its bundle.
    static func relaunchWhenReplaced() -> DispatchSourceFileSystemObject? {
        guard let executable = Bundle.main.executableURL?.path(percentEncoded: false) else { return nil }
        let fd = open(executable, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.delete, .rename, .revoke],
                                                               queue: .main)
        source.setEventHandler {
            source.cancel()
            // Let the copy of the new bundle finish before opening it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                if FileManager.default.fileExists(atPath: executable) { relaunch() }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    /// App version, as compared with the daemon's.
    static var appVersion: (short: String, build: String) {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
         Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?")
    }

    /// Registers the daemon. The first time, macOS waits for the user's
    /// approval: the Login Items settings are then opened.
    static func register() throws {
        guard isInstalledInApplications else { throw Failure.notInApplications }
        guard !isRunningStaleBundle else { throw Failure.staleBundle }
        if let problem = installationProblem { throw problem }
        defer {
            if status == .requiresApproval { openSettings() }
        }
        try service.register()
    }

    static func unregister() throws {
        guard isInstalledInApplications else { throw Failure.notInApplications }
        try service.unregister()
    }

    static func openSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered:    String(localized: "Disabled")
        case .enabled:          String(localized: "Active")
        case .requiresApproval: String(localized: "Waiting for approval")
        case .notFound:         String(localized: "Missing from the app")
        @unknown default:       String(localized: "Unknown")
        }
    }
}
