import Foundation
import Testing
@testable import SkluzCore

struct BilingualTextTests {
    private let text = BilingualText(french: "refusé", english: "refused")

    @Test func theLanguageIsTheFirstOneWeSpeak() {
        #expect(InterfaceLanguage.choice(for: ["fr-FR", "en-US"]) == .french)
        #expect(InterfaceLanguage.choice(for: ["en-GB", "fr-FR"]) == .english)
        #expect(InterfaceLanguage.choice(for: ["br-FR", "fr-CA"]) == .french)
        #expect(InterfaceLanguage.choice(for: ["de-DE"]) == .english)
        #expect(InterfaceLanguage.choice(for: []) == .english)
    }

    @Test func bothLanguagesCrossXPC() {
        #expect(BilingualText(wire: text.wire) == text)
        #expect(BilingualText("Broken pipe").wire == "Broken pipe")
        // From an older daemon, or ssh itself.
        for plain in ["Le port est pris.", "", "{", #"{"french":"a"}"#] {
            #expect(BilingualText(wire: plain) == BilingualText(plain))
        }
    }

    /// macOS speaks the language of the Mac; what we keep in English does not.
    @Test func systemErrorsAreToldInEnglish() {
        func english(_ domain: String, _ code: Int, _ info: [String: Any] = [:]) -> String {
            let error = NSError(domain: domain, code: code, userInfo: info)
            #expect(BilingualText(system: error, language: .french).french == error.localizedDescription)
            #expect(BilingualText(system: error, language: .english).english == error.localizedDescription)
            return BilingualText(system: error, language: .french).english
        }
        #expect(english(NSPOSIXErrorDomain, Int(EACCES)) == "Permission denied")
        let cause = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        #expect(english(NSCocoaErrorDomain, 512, [NSUnderlyingErrorKey: cause]) == "No space left on device")
        #expect(english(NSCocoaErrorDomain, NSXPCConnectionInvalid) == "the connection could not be made")
        #expect(english(NSCocoaErrorDomain, 4864) == "NSCocoaErrorDomain error 4864")

        struct Ours: LocalizedError { let errorDescription: String? = "No such tunnel." }
        #expect(BilingualText(describing: Ours()) == "No such tunnel.")
    }

    /// The plain fields are in English; the app also gets the French ones.
    @Test func theJSONIsInEnglish() throws {
        var tunnel = TunnelStatus(id: UUID(), name: "a", localPort: 1, phase: .failed, pid: nil, since: nil,
                                  lastError: text, reconnections: 0)
        tunnel.forwardError = "Broken pipe"
        let status = DaemonStatus(version: "1.3.0", configProblem: text, tunnels: [tunnel])
        let data = try DaemonAPI.encoder().encode(status)
        #expect(try DaemonAPI.decoder().decode(DaemonStatus.self, from: data) == status)

        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["configProblem"] as? String == "refused" && object["configProblemFrench"] as? String == "refusé")
        let first = try #require((object["tunnels"] as? [[String: Any]])?.first)
        #expect(first["lastError"] as? String == "refused" && first["lastErrorFrench"] as? String == "refusé")
        #expect(first["forwardError"] as? String == "Broken pipe" && first["forwardErrorFrench"] == nil)

        let told = String(decoding: try DaemonAPI.encoder().encode(status.inEnglish), as: UTF8.self)
        #expect(!told.contains("French") && !told.contains("refusé") && told.contains("refused"))
    }

    @Test func everyFieldAndErrorHasItsTranslation() {
        let errors: [any BilingualError] = [
            TunnelValidationError.invalidPort(field: .localPort, value: 0), TunnelValidationError.systemRequiresUser,
            ManagedKeyError.passphraseProtected, HostKeyError.invalidKey, DaemonClientError.outdated,
            CommandLineLinkError.failed(text), InstallationCheck.Problem(path: "/a", issue: .missing, bundlePath: "/a"),
            SystemLayoutProblem(path: "/a", issue: .tooPermissive(mode: 0o644, expected: 0o600))
        ]
        for error in errors { #expect(error.text.french != error.text.english) }
        #expect(TunnelValidationError.invalidPort(field: .localPort, value: 0).text.english
                == "Invalid local port: 0 (1 to 65535).")
        #expect(BilingualText(describing: DaemonClientError.refused(text)) == text)
    }
}
