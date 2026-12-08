import Foundation
import Observation

/// One user-created Library section. Built-in studios live in code; these persist to custom-studios.json.
struct CustomStudio: Codable, Identifiable, Sendable {
    let id: String        // "custom.studio.<uuid>"
    var title: String
    var icon: String      // SF Symbol name
}

/// Owns the user's own Library sections — create / delete / persist. A section is a
/// first-class thing (it persists even when empty, until explicitly deleted); its cards live in
/// `CustomRecipeStore` keyed by this section's id.
@MainActor
@Observable
final class CustomStudioStore {
    static let shared = CustomStudioStore()

    private(set) var items: [CustomStudio] = []
    private var rawLastError: String?
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? {
        get { lastErrorMessage.map(L10n.tr) ?? rawLastError }
        set { rawLastError = newValue; lastErrorMessage = nil }
    }
    private func setLastError(_ message: L10n.Message) { rawLastError = nil; lastErrorMessage = message }
    private let fileURL: URL
    private let checkpoint: (String) throws -> Void
    init(fileURL: URL = AppPaths.customStudiosIndex, checkpoint: @escaping (String) throws -> Void = { _ in }) {
        self.fileURL = fileURL; self.checkpoint = checkpoint
        do { items = try StoredJSON.read([CustomStudio].self, at: fileURL, fallback: []).filter { Self.isCustom($0.id) } }
        catch { setLastError(L10n.errorMessage(error)) }
    }
    static func isCustom(_ id: String) -> Bool { id.hasPrefix("custom.studio.") && StoredPath.isComponent(id) }
    private func mutate(_ edit: (inout [CustomStudio]) throws -> Void) -> Bool {
        do {
            items = try StoredJSON.mutate(at: fileURL, fallback: [CustomStudio](), checkpoint: checkpoint) { records in
                guard records.allSatisfy({ Self.isCustom($0.id) }) else { throw StoredJSON.Failure.invalidRecord }
                try edit(&records); return []
            }
            lastError = nil; return true
        } catch { setLastError(L10n.errorMessage(error)); return false }
    }
    @discardableResult func add(title: String, icon: String = "folder") -> String? {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "custom.studio.\(UUID().uuidString)"
        guard mutate({ $0.append(CustomStudio(id: id, title: text.isEmpty ? L10n.tr("My section") : text, icon: icon)) }) else { return nil }
        return id
    }
    @discardableResult func remove(_ id: String) -> Bool { mutate { $0.removeAll { $0.id == id } } }

    /// The sections as `LibraryStudio`s for the Library selector (green, medium priority).
    var asStudios: [LibraryStudio] {
        items.map { LibraryStudio(id: $0.id, title: $0.title, badge: .green, icon: $0.icon, priority: .med) }
    }

}
