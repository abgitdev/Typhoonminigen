import Foundation

// Translate only the display projection of bundled content. Stored catalogues,
// exported recipes, user-created names, prompt phrases and IDs remain unchanged.
extension PromptPreset {
    var displayLabel: String { id.hasPrefix("custom.") ? label : L10n.catalogText(label) }
}

extension PresetBundle {
    var displayLabel: String { L10n.catalogText(label) }
}

extension LibraryStudio {
    var displayTitle: String { id.hasPrefix("custom.") ? title : L10n.catalogText(title) }
}

extension SceneRecipe {
    var displayTitle: String { id.hasPrefix("custom.") ? title : L10n.catalogText(title) }
    var displayNote: String { id.hasPrefix("custom.") ? note : L10n.catalogText(note) }
}
