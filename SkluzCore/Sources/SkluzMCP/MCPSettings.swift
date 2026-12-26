import CryptoKit
import Foundation
import SkluzCore

/// Why `mcp.json` cannot be used. The server then stays off; turning it on
/// again writes new settings, with a new token.
public enum MCPSettingsError: Error, Equatable, BilingualError {
    case unreadable
    case unknownVersion(Int)
    case noToken

    public var text: BilingualText {
        let problem = switch self {
        case .unreadable:
            BilingualText(french: "mcp.json est illisible", english: "mcp.json is unreadable")
        case .unknownVersion(let version):
            BilingualText(french: "mcp.json vient d'une autre version de Skluz (format \(version))",
                          english: "mcp.json comes from another version of Skluz (format \(version))")
        case .noToken:
            BilingualText(french: "mcp.json n'a pas de jeton valable", english: "mcp.json has no valid token")
        }
        return BilingualText(
            french: "\(problem.french) : l'accès reste fermé. L'ouvrir de nouveau crée un nouveau jeton.",
            english: "\(problem.english): access stays closed. Opening it again creates a new token.")
    }
}

/// `mcp.json`: whether the server runs, what it allows, and the fingerprint of
/// its token — never the token itself (`docs/PLAN_MCP.md`, D3).
public struct MCPSettings: Equatable, Sendable {
    public enum Access: String, Codable, Sendable {
        case read
        case control
    }

    public static let currentVersion = 1
    public static let defaultPort: UInt16 = 8820

    public var isEnabled: Bool
    public var access: Access
    /// Changed in the file only.
    public var port: UInt16
    /// SHA-256 of the token, in hexadecimal.
    public private(set) var tokenHash: String
    public private(set) var tokenCreatedAt: Date

    /// First settings, server off and read-only, with their token: the only
    /// time it is seen.
    public static func create(now: Date = Date()) -> (settings: MCPSettings, token: String) {
        var settings = MCPSettings(isEnabled: false, access: .read, port: defaultPort, tokenHash: "", tokenCreatedAt: now)
        let token = settings.renewToken(now: now)
        return (settings, token)
    }

    /// Replaces the token: the previous one opens nothing any more.
    public mutating func renewToken(now: Date = Date()) -> String {
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "skluz_" + secret
        tokenHash = Self.fingerprint(token)
        tokenCreatedAt = now
        return token
    }

    /// Whether an `Authorization` field carries the token.
    func accepts(authorization: String?) -> Bool {
        guard let parts = authorization?.split(separator: " ", maxSplits: 1), parts.count == 2,
              parts[0].lowercased() == "bearer" else { return false }
        return Self.fingerprint(String(parts[1])) == tokenHash
    }

    private static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - File

    private struct Version: Decodable {
        var version: Int
    }

    private struct File: Codable {
        var version = MCPSettings.currentVersion
        var enabled: Bool
        var access: Access
        var port: UInt16
        var tokenHash: String?
        var tokenCreatedAt: Date?
    }

    public static func defaultURL() -> URL {
        TunnelStore.defaultStorageURL().deletingLastPathComponent().appending(path: "mcp.json")
    }

    /// `nil` when there is no file: the server was never turned on.
    public static func load(from url: URL) throws -> MCPSettings? {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        let decoder = DaemonAPI.decoder()
        guard let data = try? Data(contentsOf: url),
              let version = try? decoder.decode(Version.self, from: data).version else {
            throw MCPSettingsError.unreadable
        }
        guard version == currentVersion else { throw MCPSettingsError.unknownVersion(version) }
        guard let file = try? decoder.decode(File.self, from: data), file.port > 0 else {
            throw MCPSettingsError.unreadable
        }
        guard let hash = file.tokenHash, hash.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let createdAt = file.tokenCreatedAt else {
            throw MCPSettingsError.noToken
        }
        return MCPSettings(isEnabled: file.enabled, access: file.access, port: file.port,
                           tokenHash: hash, tokenCreatedAt: createdAt)
    }

    /// Atomically, readable by the user alone.
    public func save(to url: URL) throws {
        let encoder = DaemonAPI.encoder()
        encoder.outputFormatting.insert(.prettyPrinted)
        let data = try encoder.encode(File(enabled: isEnabled, access: access, port: port,
                                           tokenHash: tokenHash, tokenCreatedAt: tokenCreatedAt))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SystemLayout.writeFile(data, to: url, mode: 0o600, ownership: .current)
    }
}
