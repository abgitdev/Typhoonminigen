import Foundation
import Observation

/// One user-defined prompt chip (persisted; built-ins live in `PromptPresets`).
struct CustomPreset: Codable, Identifiable, Sendable {
    let id: String          // "custom.<uuid>" — the prefix marks deletable chips in the UI
    let phrase: String
    let category: String    // PromptPresetCategory.rawValue
}

/// Owns the user's own preset chips: add / remove / persist to custom-presets.json.
@MainActor
@Observable
final class CustomPresetStore {
    static let shared = CustomPresetStore()

    private(set) var items: [CustomPreset] = []
    private(set) var hiddenIDs: Set<String> = []
    private var rawLastError: String?
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? {
        get { lastErrorMessage.map(L10n.tr) ?? rawLastError }
        set { rawLastError = newValue; lastErrorMessage = nil }
    }
    private func setLastError(_ message: L10n.Message) { rawLastError = nil; lastErrorMessage = message }
    private let fileURL: URL
    private let hiddenURL: URL
    private let legacyHidden: Set<String>
    private let checkpoint: (String) throws -> Void
    init(fileURL: URL = AppPaths.appSupport.appendingPathComponent("custom-presets.json"),
         defaults: UserDefaults = AppRuntime.defaults, checkpoint: @escaping (String) throws -> Void = { _ in }) {
        self.fileURL = fileURL; self.hiddenURL = fileURL.deletingLastPathComponent().appendingPathComponent("custom-preset-visibility.json")
        self.checkpoint = checkpoint
        legacyHidden = Set(defaults.array(forKey: "hiddenPresetIDs") as? [String] ?? [])
        do {
            items = try StoredJSON.read([CustomPreset].self, at: fileURL, fallback: [])
                .filter { $0.id.hasPrefix("custom.") && StoredPath.isComponent($0.id) }
            hiddenIDs = try StoredJSON.read(Set<String>.self, at: hiddenURL, fallback: legacyHidden)
        } catch { setLastError(L10n.errorMessage(error)) }
    }
    @discardableResult private func editHidden(_ edit: (inout Set<String>) -> Void) -> Bool {
        do {
            hiddenIDs = try StoredJSON.mutate(at: hiddenURL, fallback: legacyHidden, checkpoint: checkpoint) { ids in edit(&ids); return [] }
            lastError = nil; return true
        } catch { setLastError(L10n.errorMessage(error)); return false }
    }
    @discardableResult func hide(_ id: String) -> Bool { editHidden { $0.insert(id) } }
    @discardableResult func unhideAll(in category: PromptPresetCategory) -> Bool {
        editHidden { $0.subtract(PromptPresets.presets(for: category).map(\.id)) }
    }
    @discardableResult func unhide(_ ids: some Sequence<String>) -> Bool { editHidden { $0.subtract(ids) } }
    func hiddenCount(in category: PromptPresetCategory) -> Int {
        PromptPresets.presets(for: category).filter { hiddenIDs.contains($0.id) }.count
    }
    private func mutate(_ edit: (inout [CustomPreset]) -> Void) -> Bool {
        do {
            items = try StoredJSON.mutate(at: fileURL, fallback: [CustomPreset](), checkpoint: checkpoint) { records in
                guard records.allSatisfy({ $0.id.hasPrefix("custom.") && StoredPath.isComponent($0.id) }) else { throw StoredJSON.Failure.invalidRecord }
                edit(&records); return []
            }
            lastError = nil; return true
        } catch { setLastError(L10n.errorMessage(error)); return false }
    }

    /// User chips of one category, as regular chips (label = trimmed phrase excerpt).
    func chips(for category: PromptPresetCategory) -> [PromptPreset] {
        items.filter { $0.category == category.rawValue }.map {
            let label = $0.phrase.count > 24 ? String($0.phrase.prefix(22)) + "…" : $0.phrase
            return PromptPreset(id: $0.id, label: label, phrase: $0.phrase)
        }
    }

    func category(for id: String) -> PromptPresetCategory? {
        items.first { $0.id == id }.flatMap { PromptPresetCategory(rawValue: $0.category) }
    }

    @discardableResult func add(phrase: String, to category: PromptPresetCategory) -> Bool {
        let text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return mutate { $0.append(CustomPreset(id: "custom.\(UUID().uuidString)", phrase: text, category: category.rawValue)) }
    }
    @discardableResult func remove(_ id: String) -> Bool { mutate { $0.removeAll { $0.id == id } } }
}

/// Single lookup surface over BUILT-IN + CUSTOM chips — the UI and the prompt assembly go
/// through this so user chips behave exactly like built-ins (selection, single/multi rules,
/// BFL append order).
@MainActor
enum PresetCatalog {
    static func presets(for category: PromptPresetCategory) -> [PromptPreset] {
        PromptPresets.presets(for: category)
            .filter { !CustomPresetStore.shared.hiddenIDs.contains($0.id) }
            + CustomPresetStore.shared.chips(for: category)
    }

    static func category(for id: String) -> PromptPresetCategory? {
        PromptPresets.category(for: id) ?? CustomPresetStore.shared.category(for: id)
    }

    /// `ignoringHidden`: include chips the user hid in the Generate card too. Used by the Library
    /// queue path so a scene's chips apply even if hidden, WITHOUT permanently un-hiding them
    /// (a queue-add must not mutate global UI state). The live-form path keeps hidden filtered.
    static func suffix(for selected: Set<String>, ignoringHidden: Bool = false) -> String {
        guard !selected.isEmpty else { return "" }
        var phrases: [String] = []
        for category in PromptPresetCategory.appendOrder {
            let pool = ignoringHidden
                ? PromptPresets.presets(for: category) + CustomPresetStore.shared.chips(for: category)
                : presets(for: category)
            for preset in pool where selected.contains(preset.id) {
                phrases.append(preset.phrase)
            }
        }
        return phrases.joined(separator: ", ")
    }
}
