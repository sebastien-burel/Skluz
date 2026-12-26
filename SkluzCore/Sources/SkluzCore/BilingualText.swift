import Foundation

public enum InterfaceLanguage: String, Sendable {
    case english = "en"
    case french = "fr"

    /// The language of this process's user, English when it is neither: the
    /// same choice as macOS makes among the localizations of the app.
    public static let current: InterfaceLanguage = choice(for: Locale.preferredLanguages)

    static func choice(for preferred: [String]) -> InterfaceLanguage {
        Bundle.preferredLocalizations(from: [english.rawValue, french.rawValue], forPreferences: preferred)
            .first.flatMap(InterfaceLanguage.init) ?? .english
    }
}

/// A message in both languages of the interface. The root daemon does not know
/// who will read what it says: it sends both, and the reader picks. Kept in
/// code rather than in resources, which skluzd and the CLI have none of.
public struct BilingualText: Codable, Equatable, Sendable, ExpressibleByStringLiteral {
    public let french: String
    public let english: String

    public init(french: String, english: String) {
        self.french = french
        self.english = english
    }

    /// The same in both languages: what ssh or macOS says.
    public init(_ text: String) {
        self.init(french: text, english: text)
    }

    public init(stringLiteral text: String) {
        self.init(text)
    }

    public init(describing error: Error) {
        if let error = error as? any BilingualError {
            self = error.text
        } else if let message = (error as? any LocalizedError)?.errorDescription {
            // Ours, in one language on purpose: what the assistant is told.
            self.init(message)
        } else {
            self.init(system: error, language: .current)
        }
    }

    /// macOS describes its errors in the language of the process only: in any
    /// other, the logs and the assistant get English from the code.
    init(system error: Error, language: InterfaceLanguage) {
        let description = error.localizedDescription
        self.init(french: description, english: language == .english ? description : Self.english(error as NSError))
    }

    private static func english(_ error: NSError) -> String {
        if error.domain == NSPOSIXErrorDomain { return String(cString: strerror(Int32(error.code))) }
        if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError { return english(cause) }
        if error.domain == NSCocoaErrorDomain {
            switch error.code {
            case NSXPCConnectionInterrupted:  return "the connection was interrupted"
            case NSXPCConnectionInvalid:      return "the connection could not be made"
            case NSXPCConnectionReplyInvalid: return "the reply could not be read"
            case NSXPCConnectionCodeSigningRequirementFailure: return "the code signature was refused"
            default: break
            }
        }
        return "\(error.domain) error \(error.code)"
    }

    public func callAsFunction(_ language: InterfaceLanguage) -> String {
        switch language {
        case .french:  french
        case .english: english
        }
    }

    /// For the user of this process.
    public var localized: String { self(.current) }

    // MARK: - XPC

    /// The single string an XPC reply has room for: JSON, or the text itself
    /// when it is the same in both languages.
    public var wire: String {
        guard french != english, let data = try? DaemonAPI.encoder().encode(self) else { return french }
        return String(decoding: data, as: UTF8.self)
    }

    /// Any other string, as a daemon before 1.3 sends, is taken as it is.
    public init(wire: String) {
        self = (try? DaemonAPI.decoder().decode(BilingualText.self, from: Data(wire.utf8))) ?? BilingualText(wire)
    }
}

/// An error with a message for the user, in the language of whoever reads it.
public protocol BilingualError: LocalizedError {
    var text: BilingualText { get }
}

extension BilingualError {
    public var errorDescription: String? { text.localized }
}

// MARK: - JSON

extension KeyedEncodingContainer {
    /// English under the plain key; French beside it when it differs.
    mutating func encode(_ text: BilingualText?, forKey key: Key, french: Key) throws {
        try encodeIfPresent(text?.english, forKey: key)
        if let text, text.french != text.english { try encode(text.french, forKey: french) }
    }
}

extension KeyedDecodingContainer {
    func decodeText(forKey key: Key, french: Key) throws -> BilingualText? {
        guard let english = try decodeIfPresent(String.self, forKey: key) else { return nil }
        return BilingualText(french: try decodeIfPresent(String.self, forKey: french) ?? english, english: english)
    }
}
