import CryptoKit
import Foundation
import Testing
@testable import SkluzMCP

struct MCPSettingsTests {

    private let url = FileManager.default.temporaryDirectory
        .appending(path: "skluz-mcp-\(UUID().uuidString)/Skluz/mcp.json")

    private func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent())
    }

    /// Off and read-only until the user says otherwise.
    @Test func theFirstSettingsAllowNothingYet() {
        let (settings, _) = MCPSettings.create()
        #expect(!settings.isEnabled)
        #expect(settings.access == .read)
        #expect(settings.port == 8820)
    }

    @Test func aTokenIsLongRandomAndKeptAsAFingerprintOnly() throws {
        let (settings, token) = MCPSettings.create()
        #expect(token.wholeMatch(of: /skluz_[A-Za-z0-9_-]{43}/) != nil)
        #expect(settings.tokenHash == SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined())
        #expect(MCPSettings.create().token != token)

        defer { remove() }
        try settings.save(to: url)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains(token.dropFirst(6)))
    }

    @Test func onlyTheTokenIsAccepted() {
        var (settings, token) = MCPSettings.create()
        #expect(settings.accepts(authorization: "Bearer \(token)"))
        #expect(settings.accepts(authorization: "bearer \(token)"))
        for field in [nil, "", token, "Bearer", "Bearer ", "Basic \(token)", "Bearer \(token)x", "Bearer \(token) ",
                      "Bearer \(token.dropLast())", "Bearer \(token), Bearer \(token)", "Bearer \(settings.tokenHash)"] {
            #expect(!settings.accepts(authorization: field), "\(field ?? "absent")")
        }
        let renewed = settings.renewToken()
        #expect(!settings.accepts(authorization: "Bearer \(token)"))
        #expect(settings.accepts(authorization: "Bearer \(renewed)"))
    }

    @Test func settingsAreReadBackAndPrivate() throws {
        defer { remove() }
        #expect(try MCPSettings.load(from: url) == nil)

        var (settings, _) = MCPSettings.create(now: Date(timeIntervalSince1970: 1_798_000_000))
        settings.isEnabled = true
        settings.access = .control
        settings.port = 9000
        try settings.save(to: url)
        #expect(try MCPSettings.load(from: url) == settings)

        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // Written aside, then renamed: nothing is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["mcp.json"])
    }

    @Test func aFileThatCannotBeTrustedIsAnError() throws {
        defer { remove() }
        let hash = String(repeating: "a", count: 64)
        func file(version: String = "1", port: String = "8820", access: String = "read", token: String) -> String {
            #"{"version": \#(version), "enabled": true, "access": "\#(access)", "port": \#(port)\#(token)}"#
        }
        let token = #", "tokenHash": "\#(hash)", "tokenCreatedAt": "2026-12-25T18:00:00Z""#
        try write(file(token: token))
        #expect(try MCPSettings.load(from: url)?.isEnabled == true)

        let cases: [(String, MCPSettingsError)] = [
            ("", .unreadable), ("pas du JSON", .unreadable), ("{}", .unreadable), ("[1]", .unreadable),
            (file(version: "2", token: token), .unknownVersion(2)),
            (file(port: "0", token: token), .unreadable), (file(port: "70000", token: token), .unreadable),
            (file(access: "tout", token: token), .unreadable),
            (file(token: ""), .noToken),
            (file(token: #", "tokenHash": "", "tokenCreatedAt": "2026-12-25T18:00:00Z""#), .noToken),
            (file(token: #", "tokenHash": "\#(hash.dropLast())", "tokenCreatedAt": "2026-12-25T18:00:00Z""#), .noToken)
        ]
        for (text, expected) in cases {
            try write(text)
            #expect(throws: expected, "\(text)") { try MCPSettings.load(from: url) }
        }
    }
}
