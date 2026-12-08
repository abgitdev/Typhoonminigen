import Foundation
import Observation

/// Hidden-library state uses a transactional JSON index. Legacy defaults are read once as
/// the initial value; subsequent writers merge changes into the latest committed snapshot.
@MainActor
@Observable
final class LibraryVisibilityStore {
    static let shared = LibraryVisibilityStore()
    struct State: Codable {
        var recipes: Set<String> = []
        var studios: Set<String> = []
    }
    private(set) var hiddenRecipeIDs: Set<String> = []
    private(set) var hiddenStudioIDs: Set<String> = []
    private var rawLastError: String?
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? {
        get { lastErrorMessage.map(L10n.tr) ?? rawLastError }
        set { rawLastError = newValue; lastErrorMessage = nil }
    }
    private func setLastError(_ message: L10n.Message) { rawLastError = nil; lastErrorMessage = message }
    private let fileURL: URL
    private let legacy: State
    private let checkpoint: (String) throws -> Void
    init(defaults: UserDefaults = AppRuntime.defaults,
         fileURL: URL = AppPaths.appSupport.appendingPathComponent("library-visibility.json"),
         checkpoint: @escaping (String) throws -> Void = { _ in }) {
        self.fileURL = fileURL; self.checkpoint = checkpoint
        legacy = State(recipes: Set(defaults.array(forKey: "hiddenLibraryRecipeIDs") as? [String] ?? []),
                       studios: Set(defaults.array(forKey: "hiddenLibraryStudioIDs") as? [String] ?? []))
        do { apply(try StoredJSON.read(State.self, at: fileURL, fallback: legacy)) }
        catch { apply(legacy); setLastError(L10n.errorMessage(error)) }
    }
    private func apply(_ state: State) {
        hiddenRecipeIDs = Set(state.recipes.map(ImportedPresetCatalog.canonicalID))
        hiddenStudioIDs = state.studios
    }
    @discardableResult private func mutate(_ edit: (inout State) -> Void) -> Bool {
        do {
            apply(try StoredJSON.mutate(at: fileURL, fallback: legacy, checkpoint: checkpoint) { state in
                state.recipes = Set(state.recipes.map(ImportedPresetCatalog.canonicalID))
                edit(&state)
                state.recipes = Set(state.recipes.map(ImportedPresetCatalog.canonicalID))
                return []
            })
            lastError = nil; return true
        } catch { setLastError(L10n.errorMessage(error)); return false }
    }
    var totalHiddenCount: Int { hiddenRecipeIDs.count + hiddenStudioIDs.count }
    @discardableResult func hideRecipe(_ id: String) -> Bool { mutate { $0.recipes.insert(id) } }
    @discardableResult func hideStudio(_ id: String) -> Bool { mutate { $0.studios.insert(id) } }
    @discardableResult func hideEverything() -> Bool {
        mutate { $0.recipes = Set(PromptPresetLibrary.recipes.map(\.id)); $0.studios = Set(PromptPresetLibrary.studios.map(\.id)) }
    }
    @discardableResult func restoreAll() -> Bool { mutate { $0 = State() } }
}

/// Single lookup surface the Library reads through — built-in cards/studios minus the user's hidden
/// set, plus the user's own custom cards. Mirrors `PresetCatalog` for chips so both features ride
/// one accessor.
@MainActor
enum LibraryCatalog {
    /// Studios shown in the selector: built-ins the user hasn't deleted, PLUS any studio that holds
    /// at least one of the user's own cards (so a custom card is never stranded in a hidden section),
    /// PLUS the user's own sections.
    static func studios() -> [LibraryStudio] {
        let hidden = LibraryVisibilityStore.shared.hiddenStudioIDs
        let studiosWithCustom = Set(CustomRecipeStore.shared.items.map(\.studio))
        let builtins = PromptPresetLibrary.studios.filter { !hidden.contains($0.id) || studiosWithCustom.contains($0.id) }
        return builtins + CustomStudioStore.shared.asStudios
    }

    /// Cards in a studio: visible built-ins + the user's own cards filed under it. A hidden studio
    /// (deleted as a whole, but kept on screen because it still holds custom cards) shows ONLY those
    /// custom cards — its built-ins stay deleted.
    static func recipes(in studioID: String) -> [SceneRecipe] {
        let vis = LibraryVisibilityStore.shared
        let builtin = vis.hiddenStudioIDs.contains(studioID)
            ? []
            : PromptPresetLibrary.recipes.filter { $0.studio == studioID && !vis.hiddenRecipeIDs.contains($0.id) }
        return builtin + CustomRecipeStore.shared.recipes(in: studioID)
    }
}
