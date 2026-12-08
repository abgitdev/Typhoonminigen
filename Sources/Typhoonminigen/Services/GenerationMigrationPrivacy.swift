import Foundation

/// Completed migration inventories are historical metadata, not another copy of the
/// gallery. Keep their schema/identity needed for startup and rollback, but erase deleted
/// generation names from the current library's manifest and committed migration receipt.
enum GenerationMigrationPrivacy {
    struct CleanupFailure: LocalizedError {
        var errorDescription: String? { L10n.tr("Migration metadata cleanup incomplete: 1 operation failed. Try again.") }
    }

    static func removeGenerations(in support: URL, tokens: [String], all: Bool) throws {
        let files = [support.appendingPathComponent("storage-format.json"), support.appendingPathExtension("migration.json")]
        let fm = FileManager.default
        do {
            for candidate in files where fm.fileExists(atPath: candidate.path) {
                let file = try StoredPath.child(candidate.lastPathComponent, in: candidate.deletingLastPathComponent())
                guard var object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
                    throw CleanupFailure()
                }
                if file.lastPathComponent == "storage-format.json" {
                    guard let schema = object["schema"] as? Int, [2, 3].contains(schema) else { throw CleanupFailure() }
                } else {
                    // An active migration must finish/recover before any gallery mutation.
                    guard object["phase"] as? String == "committed" else { throw CleanupFailure() }
                }
                for key in ["entries", "preparedEntries", "completed", "warnings"] {
                    if let values = object[key] as? [Any] {
                        object[key] = values.filter { !matches($0, tokens: tokens, all: all) }
                    }
                }
                try JSONSerialization.data(withJSONObject: object, options: .sortedKeys).write(to: file, options: .atomic)
            }
        } catch { throw CleanupFailure() }
    }

    private static func matches(_ value: Any, tokens: [String], all: Bool) -> Bool {
        if let text = value as? String {
            if GenerationPrivacy.contains(text, tokens: tokens) { return true }
            guard all else { return false }
            return text == "Images" || text.contains("Images/")
                || text == "generations.json" || text.hasPrefix("generations.rejected.")
                || text.contains(".gallery-transactions/") || text.hasPrefix("thumbnails/")
        }
        if let object = value as? [String: Any] { return object.values.contains { matches($0, tokens: tokens, all: all) } }
        if let values = value as? [Any] { return values.contains { matches($0, tokens: tokens, all: all) } }
        return false
    }
}
