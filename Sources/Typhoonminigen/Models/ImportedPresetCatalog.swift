import Foundation

/// Curated Library cards use neutral IDs and the same generation path as other recipes.
enum ImportedPresetCatalog {
    struct Card: Codable, Hashable, Sendable, Identifiable {
        let id: String
        let studio: String
        let title: String
        let summary: String
        let prompt: String
        let aspectW: Int
        let aspectH: Int
        let seed: String?
        let characterSheet: CharacterSheetLayout?
        let preview: String?

        var recipe: SceneRecipe {
            SceneRecipe(id: id, studio: studio, title: title, subjectExample: prompt,
                        chipIDs: [], note: summary, badge: .yellow, featured: false,
                        steps: 4, aspectW: aspectW, aspectH: aspectH,
                        seed: seed.flatMap(UInt64.init),
                        characterSheet: characterSheet.map { CharacterSheetSettings(layout: $0) })
        }
    }

    struct Section: Codable, Hashable, Sendable {
        let id: String
        let title: String
        let icon: String
        var studio: LibraryStudio {
            .init(id: id, title: title, badge: .yellow, icon: icon, priority: .med)
        }
    }

    struct Document: Codable, Sendable {
        let version: Int
        let sections: [Section]
        let cards: [Card]
    }

    /// Exposed as a value for isolated catalog tests; no stores, model weights,
    /// preferences, or network access participate in decoding the catalog.
    static func decode(_ data: Data) throws -> Document {
        let document = try JSONDecoder().decode(Document.self, from: data)
        let ids = Set(document.cards.map(\.id))
        let sectionIDs = Set(document.sections.map(\.id))
        let nativeSectionIDs = Set(PromptPresetLibrary.nativeStudios.map(\.id))
        let validSections = sectionIDs.union(nativeSectionIDs)
        guard document.version == 3, ids.count == document.cards.count,
              sectionIDs.count == document.sections.count,
              sectionIDs.isDisjoint(with: nativeSectionIDs),
              ids.isDisjoint(with: Set(PromptPresetLibrary.nativeRecipes.map(\.id))),
              document.sections.allSatisfy({ safeFilename($0.id) && !$0.title.isEmpty && !$0.icon.isEmpty }),
              document.cards.allSatisfy({ card in
                  safeFilename(card.id) && card.id.hasPrefix("library.")
                  && !card.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  && !card.title.isEmpty && validSections.contains(card.studio)
                  && card.aspectW > 0 && card.aspectH > 0 && card.aspectW <= 1536 && card.aspectH <= 1536
                  && (card.seed == nil || UInt64(card.seed!) != nil)
                  && (card.preview == nil || (safeFilename(card.preview!) && card.preview == card.id + ".jpg"))
              })
        else { throw CatalogError.invalidDocument }
        return document
    }

    private enum CatalogError: Error { case invalidDocument }
    private static func safeFilename(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-").contains($0) }
    }

    private static let loaded: Result<Document, Error> = Result {
        guard let url = Bundle.module.resourceURL?.appendingPathComponent("ImportedPresets/catalog.json") else {
            throw CatalogError.invalidDocument
        }
        return try decode(Data(contentsOf: url))
    }
    static var isAvailable: Bool { if case .success = loaded { true } else { false } }
    static let cards: [Card] = (try? loaded.get().cards) ?? []
    static let studios: [LibraryStudio] = ((try? loaded.get().sections) ?? []).map(\.studio)
    static let recipes: [SceneRecipe] = cards.map(\.recipe)
    private static let byID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })

    /// Historical gallery references remain intact and safely resolve as unknown recipes.
    static func canonicalID(_ id: String) -> String { id }
    static func card(id: String) -> Card? { byID[id] }
    static func previewURL(id: String) -> URL? {
        guard let name = card(id: id)?.preview else { return nil }
        return Bundle.module.resourceURL?.appendingPathComponent("ImportedPresets/Previews/\(name)")
    }
}
