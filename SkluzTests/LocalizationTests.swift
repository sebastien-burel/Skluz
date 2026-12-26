import Foundation
import Testing
@testable import Skluz

/// English is the source language, French its translation.
struct LocalizationTests {
    private struct Catalog: Decodable {
        struct Entry: Decodable {
            var extractionState: String?
            var localizations: [String: Localization]?
        }
        struct Localization: Decodable {
            struct Unit: Decodable { var state: String; var value: String }
            struct Variant: Decodable { var stringUnit: Unit }
            var stringUnit: Unit?
            var variations: [String: [String: Variant]]?

            var units: [Unit] {
                (stringUnit.map { [$0] } ?? []) + (variations?.values.flatMap(\.values).map(\.stringUnit) ?? [])
            }
        }
        var strings: [String: Entry]
    }

    /// `%@`, `%2$@`, `%lld`: what is inserted, whatever its order.
    private func placeholders(_ text: String) -> [String] {
        text.matches(of: /%(?:\d+\$)?(@|lld|d)/).map { String($0.1) }.sorted()
    }

    /// Xcode adds the new texts to the catalog on its own, without translation.
    @Test func everyTextIsTranslated() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Skluz/Localizable.xcstrings")
        let strings = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url)).strings
        #expect(strings.count > 100)
        for (key, entry) in strings {
            #expect(entry.extractionState != "stale", "\(key)")
            let units = entry.localizations?["fr"]?.units ?? []
            #expect(!units.isEmpty, "\(key)")
            for unit in units {
                #expect(unit.state == "translated" && !unit.value.isEmpty, "\(key)")
                #expect(placeholders(unit.value) == placeholders(key), "\(key)")
            }
        }
    }

    @Test func theAppSpeaksBothLanguages() throws {
        #expect(Set(Bundle.main.localizations).isSuperset(of: ["en", "fr"]))
        #expect(Bundle.main.developmentLocalization == "en")
        let french = try #require(Bundle.main.path(forResource: "fr", ofType: "lproj").flatMap(Bundle.init(path:)))
        #expect(french.localizedString(forKey: "New Tunnel", value: nil, table: nil) == "Nouveau tunnel")
    }
}
