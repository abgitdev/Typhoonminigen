import Foundation

/// Abandoned card drafts from older builds wrote previews before a card existed. Keep
/// explicitly saved card previews; remove only files absent from the current card index.
enum CustomRecipePreviewCleanup {
    private struct CardIdentity: Codable { let id: String }
    struct CleanupFailure: LocalizedError {
        var errorDescription: String? { L10n.tr("Card preview cleanup incomplete: 1 operation failed. Try again.") }
    }

    @discardableResult
    static func removeOrphans(index: URL = AppPaths.customRecipesIndex,
                              previews: URL = AppPaths.customRecipePreviews) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: previews.path) else { return 0 }
        do {
            guard (try fm.attributesOfItem(atPath: previews.path))[.type] as? FileAttributeType == .typeDirectory else {
                throw StoredPath.Failure.outsideRoot
            }
            // Almost every call (each Gallery reload) finds nothing to remove: then do not rewrite
            // the card catalog under its lock, unless a card transaction still awaits recovery.
            if !fm.fileExists(atPath: index.appendingPathExtension("transaction").path),
               let data = try? Data(contentsOf: index),
               let cards = try? JSONDecoder().decode([CardIdentity].self, from: data),
               cards.allSatisfy({ $0.id.hasPrefix("custom.") && StoredPath.isComponent($0.id) }),
               try Set(fm.contentsOfDirectory(atPath: previews.path)).isSubset(of: Set(cards.map { $0.id + ".jpg" })) {
                return 0
            }
            var removed = 0
            // The same index lock and sidecar journal used by saving cards prevents a
            // concurrent save from publishing a preview between this snapshot and deletion.
            // PreservedJSON keeps every card field that this identity-only view does not read.
            _ = try StoredJSON.mutate(at: index, fallback: [CardIdentity](), allowedSidecarRoots: [previews]) { records in
                guard records.allSatisfy({ $0.id.hasPrefix("custom.") && StoredPath.isComponent($0.id) }) else {
                    throw StoredJSON.Failure.invalidRecord
                }
                let names = Set(records.map { $0.id + ".jpg" })
                let files = try fm.contentsOfDirectory(at: previews, includingPropertiesForKeys: nil)
                let orphans = try files.filter { !names.contains($0.lastPathComponent) }.map {
                    try StoredPath.child($0.lastPathComponent, in: previews)
                }
                removed = orphans.count
                return orphans.map { .init(url: $0, data: nil) }
            }
            return removed
        } catch { throw CleanupFailure() }
    }

    /// A card made from a Gallery item is an independent copy. When
    /// that item is deleted the card keeps its prompt, seed, settings, references and cover; only
    /// what still points at the deleted item goes: its record id, image file name, parent link
    /// and image paths. The catalog is rewritten only when a card still holds such a pointer.
    static func forgetGenerations(ids: Set<UUID>, names: Set<String>, index: URL, previews: URL) throws {
        guard FileManager.default.fileExists(atPath: index.path) else { return }
        do {
            _ = try StoredPath.child(index.lastPathComponent, in: index.deletingLastPathComponent())
            let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [Any] ?? []
            guard rows.contains(where: { row in
                guard var archived = (row as? [String: Any])?["archivedGeneration"] as? [String: Any] else { return false }
                return detach(&archived, ids: ids, names: names)
            }) else { return }
            _ = try StoredJSON.mutate(at: index, fallback: [SceneRecipe](), allowedSidecarRoots: [previews]) { cards in
                cards = try cards.map { try detaching($0, ids: ids, names: names) ?? $0 }
                return []
            }
        } catch { throw CleanupFailure() }
    }

    /// nil when the card's archive does not point at a deleted Gallery item.
    static func detaching(_ recipe: SceneRecipe, ids: Set<UUID>, names: Set<String>) throws -> SceneRecipe? {
        guard let archived = recipe.archivedGeneration,
              let detached = try detaching(archived, ids: ids, names: names) else { return nil }
        var result = recipe
        result.archivedGeneration = detached
        return result
    }

    static func detaching(_ generation: Generation, ids: Set<UUID>, names: Set<String>) throws -> Generation? {
        guard var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(generation)) as? [String: Any],
              detach(&row, ids: ids, names: names) else { return nil }
        return try JSONDecoder().decode(Generation.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private static func detach(_ archived: inout [String: Any], ids: Set<UUID>, names: Set<String>) -> Bool {
        let original = archived as NSDictionary
        if (archived["id"] as? String).flatMap(UUID.init(uuidString:)).map(ids.contains) == true
            || (archived["imageFileName"] as? String).map(names.contains) == true {
            // Both fields are required: a fresh id and an empty file name point at nothing.
            archived["id"] = UUID().uuidString
            archived["imageFileName"] = ""
        }
        RetainedGenerationCleanup.clearReferences(in: &archived, names: names, ids: ids)
        return !original.isEqual(to: archived)
    }
}
