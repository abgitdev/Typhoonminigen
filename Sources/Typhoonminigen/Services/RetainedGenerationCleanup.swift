import Foundation

/// Migration/rollback copies are app-owned replicas. An explicit gallery deletion must
/// propagate to every replica before its outer gallery journal can be discarded.
enum RetainedGenerationCleanup {
    struct CleanupFailure: LocalizedError {
        var errorDescription: String? { L10n.tr("Retained generation cleanup incomplete: 1 operation failed. Try again.") }
    }
    private struct Move: Decodable { let source: String; let destination: String }
    private struct GalleryJournal: Decodable {
        let before: Data?; let after: Data; let moves: [Move]
        let postDeletionIndexes: [Data]?
        let deletion: DeletionKeys?
    }
    private struct DeletionKeys: Decodable {
        let retainedIDs: [UUID]?; let retainedNames: [String]?; let retainedTokens: [String]?
        let retainedPrompts: [String]?
    }
    private struct StorageJournal: Decodable {
        struct Record: Decodable { let path: String; let before: Data?; let after: Data }
        let records: [Record]; let committed: Bool
    }

    static func remove(victims: [Generation], ids: Set<UUID>, names: Set<String>, tokens: [String], prompts: Set<String>, all: Bool, currentSupport: URL,
                       legacySupport: URL, cacheRoots: [URL], checkpoint: (String) throws -> Void = { _ in },
                       lifecycleLocked: Bool = false,
                       retain: ([String], Set<String>, Set<UUID>, Set<String>) throws -> Void) throws {
        let lifecycle = lifecycleLocked ? nil : try DataMigration.lifecycleLease(for: currentSupport)
        defer { lifecycle?.unlock() }
        do {
            let roots = [legacySupport] + (try DataMigration.retainedLibraryRoots(for: currentSupport))
            var allNames = names.union(victims.map(\.imageFileName))
            var allIDs = ids, allTokens = tokens
            var allPrompts = prompts
            for root in roots {
                let discovered = try remove(in: root, victims: victims, ids: allIDs, names: allNames,
                    tokens: allTokens, prompts: allPrompts, all: all, checkpoint: checkpoint) { addedTokens, addedNames, addedIDs, addedPrompts in
                    allIDs.formUnion(addedIDs); allTokens = Array(Set(allTokens + addedTokens))
                    allPrompts.formUnion(addedPrompts)
                    try retain(allTokens, allNames.union(addedNames), allIDs, allPrompts)
                }
                allNames.formUnion(discovered)
            }
            for root in cacheRoots {
                let fm = FileManager.default
                guard fm.fileExists(atPath: root.path) else { continue }
                guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
                    throw CleanupFailure()
                }
                let thumbnails = root.appendingPathComponent("thumbnails")
                try removeCachedFiles(in: thumbnails, names: allNames, all: all)
                try clearParentReferences(in: thumbnails, ids: allIDs, checkpoint: checkpoint)
            }
        } catch { throw CleanupFailure() }
    }

    private static func remove(in root: URL, victims: [Generation], ids: Set<UUID>, names knownNames: Set<String>,
                               tokens knownTokens: [String], prompts knownPrompts: Set<String>, all: Bool, checkpoint: (String) throws -> Void,
                               retain: ([String], Set<String>, Set<UUID>, Set<String>) throws -> Void) throws -> Set<String> {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw CleanupFailure()
        }
        let filesLease = try StorageFileLock.acquire(at: root.appendingPathComponent(".gallery-files.lock"), wait: false)
        defer { filesLease.unlock() }
        let indexLease = try StorageFileLock.acquire(at: root.appendingPathComponent(".gallery-index.lock"), wait: false)
        defer { indexLease.unlock() }
        var names = knownNames.union(victims.map(\.imageFileName)), victimIDs = ids
        var tokens = knownTokens + GenerationPrivacy.tokens(for: victims)
        var prompts = knownPrompts.union(GenerationPrivacy.prompts(for: victims))
        func preserveRecoveredRows(_ rows: [[String: Any]]) throws {
            for row in rows {
                if let name = row["imageFileName"] as? String, StoredPath.isComponent(name) { names.insert(name) }
                if let text = row["id"] as? String, let id = UUID(uuidString: text) { victimIDs.insert(id) }
                tokens += rowTokens(row)
                prompts.formUnion(GenerationPrivacy.prompts(in: row))
            }
            try retain(tokens, names, victimIDs, prompts)
        }
        let transaction = try StoredPath.child(".storage-transaction.json", in: root)
        if fm.fileExists(atPath: transaction.path) {
            let saved = try JSONDecoder().decode(StorageJournal.self, from: Data(contentsOf: transaction))
            if saved.committed {
                for record in saved.records where record.path == "generations.json" || record.path.hasPrefix("generations.rejected.") {
                    if let before = record.before {
                        try preserveRecoveredRows(deletedRows(before: before, after: record.after) {
                            matches($0, ids: victimIDs, names: names, all: all)
                        })
                    }
                }
            }
        }
        try StorageTransaction.recover(in: root)
        try recoverGalleryTransactions(in: root, matching: {
            matches($0, ids: victimIDs, names: names, all: all)
        }, retain: preserveRecoveredRows)
        let index = root.appendingPathComponent("generations.json")
        let images = root.appendingPathComponent("Images")
        let indexes = [index] + (try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter {
            $0.lastPathComponent.hasPrefix("generations.rejected.") && $0.pathExtension == "json"
        })
        var rowsByFile: [(URL, [Any])] = []
        // Matching either identity handles replicas repaired by an older build (new row id,
        // same image name) and records renamed by a user (same id, different image name).
        for file in indexes where fm.fileExists(atPath: file.path) {
            _ = try StoredPath.child(file.lastPathComponent, in: root)
            guard let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any] else {
                if all, file != index { rowsByFile.append((file, [])); continue }
                throw CleanupFailure()
            }
            for case let row as [String: Any] in rows where matches(row, ids: victimIDs, names: names, all: all) {
                if let name = row["imageFileName"] as? String, StoredPath.isComponent(name) { names.insert(name) }
                if let text = row["id"] as? String, let id = UUID(uuidString: text) { victimIDs.insert(id) }
                tokens += rowTokens(row)
                prompts.formUnion(GenerationPrivacy.prompts(in: row))
            }
            rowsByFile.append((file, rows))
        }
        var deleting: [URL] = [], updates: [StorageTransaction.Update] = []
        var survivingNames = Set<String>()
        for (file, rows) in rowsByFile {
            if all, file != index { deleting.append(file); continue }
            let next = rows.compactMap { value -> Any? in
                guard var row = value as? [String: Any] else { return all ? nil : value }
                if matches(row, ids: victimIDs, names: names, all: all) { return nil }
                if file == index, let name = row["imageFileName"] as? String { survivingNames.insert(name) }
                clearReferences(in: &row, names: names, ids: victimIDs)
                return row
            }
            updates.append(.init(url: file, data: try JSONSerialization.data(withJSONObject: next, options: .sortedKeys)))
        }
        if fm.fileExists(atPath: images.path) {
            guard try fm.attributesOfItem(atPath: images.path)[.type] as? FileAttributeType == .typeDirectory else { throw CleanupFailure() }
            for file in try fm.contentsOfDirectory(at: images, includingPropertiesForKeys: nil) {
                let name = file.lastPathComponent
                if name == ".gallery-transactions" { continue }
                if name == ".DS_Store" || (all && name == "Quarantine") || (!survivingNames.contains(name) && matchesFile(name, names: names))
                    || (all && name.lowercased().hasSuffix(".png")) {
                    _ = try StoredPath.child(name, in: images); deleting.append(file)
                } else if name == "Quarantine" {
                    _ = try StoredPath.child(name, in: images)
                    deleting += try fm.contentsOfDirectory(at: file, includingPropertiesForKeys: nil).filter {
                        matchesFile($0.lastPathComponent, names: names)
                    }
                }
            }
        }
        try retain(tokens, names, victimIDs, prompts)
        try StorageTransaction.delete(deleting, updates: updates, in: root) { try checkpoint("retained-" + $0) }
        // retain() persisted every matching ID in the outer deletion journal
        // before the replica transaction. A failure here therefore retries safely.
        try clearParentReferences(in: images, ids: victimIDs, checkpoint: checkpoint)
        try GenerationMigrationPrivacy.removeGenerations(in: root, tokens: tokens, all: all)
        try removeCachedFiles(in: root.appendingPathComponent("thumbnails"), names: names, all: all)
        try removeCachedFiles(in: root.appendingPathComponent("Caches/thumbnails"), names: names, all: all)
        try clearParentReferences(in: root.appendingPathComponent("thumbnails"), ids: victimIDs, checkpoint: checkpoint)
        try clearParentReferences(in: root.appendingPathComponent("Caches/thumbnails"), ids: victimIDs, checkpoint: checkpoint)
        try CustomRecipePreviewCleanup.removeOrphans(index: root.appendingPathComponent("custom-recipes.json"),
                                                     previews: root.appendingPathComponent("CustomRecipePreviews"))
        try CustomRecipePreviewCleanup.forgetGenerations(ids: victimIDs, names: names, index: root.appendingPathComponent("custom-recipes.json"),
                                                         previews: root.appendingPathComponent("CustomRecipePreviews"))
        try ManagedReferenceStore.collectUnused(support: root)
        try AppLog.shared.removeLines(containing: tokens, additionalLogFiles: [AppPaths.legacyLogFile])
        try checkpoint("retained-cleaned")
        return names
    }

    private static func matches(_ row: [String: Any], ids: Set<UUID>, names: Set<String>, all: Bool) -> Bool {
        if all { return true }
        if let text = row["id"] as? String, let id = UUID(uuidString: text), ids.contains(id) { return true }
        return (row["imageFileName"] as? String).map { names.contains($0) } ?? false
    }
    private static func rowTokens(_ row: [String: Any]) -> [String] {
        var result = ["id", "prompt", "enhancedPrompt", "imageFileName", "characterSheetSubject"].compactMap { row[$0] as? String }
        if let replay = row["replay"] as? [String: Any] {
            result += ["rawPrompt", "effectivePrompt"].compactMap { replay[$0] as? String }
            result += RegionComposition.promptComponents(in: replay["regionComposition"])
        }
        if let seed = row["seed"] as? NSNumber { result.append(seed.stringValue) }
        result += row["retainedPrivacyTokens"] as? [String] ?? []
        if let bytes = try? JSONSerialization.data(withJSONObject: row),
           let record = try? JSONDecoder().decode(Generation.self, from: bytes) { result += GenerationPrivacy.tokens(for: [record]) }
        return result
    }
    private static func deletedRows(before: Data, after: Data, matching requested: ([String: Any]) -> Bool) throws -> [[String: Any]] {
        guard let rows = try JSONSerialization.jsonObject(with: before) as? [Any],
              let after = try JSONSerialization.jsonObject(with: after) as? [Any] else { throw CleanupFailure() }
        let remaining = Set(after.compactMap { ($0 as? [String: Any])?["id"] as? String })
        return rows.compactMap { $0 as? [String: Any] }.filter {
            requested($0) || (($0["id"] as? String).map { !remaining.contains($0) } ?? false)
        }
    }
    static func matchesFile(_ file: String, names: Set<String>) -> Bool {
        names.contains { name in
            if file == name { return true }
            let stem = (name as NSString).deletingPathExtension
            if file == stem + "_x2.png" || file == stem + "_x4.png" { return true }
            if (file.hasPrefix(stem + "_x2_tmp") || file.hasPrefix(stem + "_x4_tmp")), file.hasSuffix(".png") { return true }
            // Repair's quarantine name is a UUID prefix followed by the original name.
            if file.count > 37, UUID(uuidString: String(file.prefix(36))) != nil,
               file.dropFirst(36).first == "-" { return matchesFile(String(file.dropFirst(37)), names: [name]) }
            return false
        }
    }
    static func clearReferences(in row: inout [String: Any], names: Set<String>, ids: Set<UUID>) {
        if let replay = row["replay"] as? [String: Any],
           let cleaned = GenerationReplay.removingParentGenerations(ids, from: replay) { row["replay"] = cleaned }
        if let path = row["referenceImagePath"] as? String, matchesFile((path as NSString).lastPathComponent, names: names) {
            row.removeValue(forKey: "referenceImagePath")
        }
        if let paths = row["referenceImagePaths"] as? [String] {
            let keptIndices = paths.indices.filter { !matchesFile((paths[$0] as NSString).lastPathComponent, names: names) }
            let kept = keptIndices.map { paths[$0] }
            let replay = row["replay"] as? [String: Any]
            if replay?["localEdit"] == nil, replay?["regionComposition"] == nil,
               let hashes = (row["referenceImagePixelHashes"] as? [String]) ?? (replay?["referencePixelHashes"] as? [String]),
               hashes.count == paths.count {
                let liveHashes = keptIndices.map { hashes[$0] }
                if liveHashes.isEmpty { row.removeValue(forKey: "referenceImagePixelHashes") }
                else { row["referenceImagePixelHashes"] = liveHashes }
            }
            if kept.isEmpty { row.removeValue(forKey: "referenceImagePaths") }
            else { row["referenceImagePaths"] = kept }
        }
    }
    /// Only app-owned PNG locations are scanned; independent exports, cards and
    /// datasets are outside this operation. Mapping skips IDAT payload pages unless
    /// a recipe actually changes. One rewritten image is held at a time.
    static func clearParentReferences(in directory: URL, ids: Set<UUID>, checkpoint: (String) throws -> Void = { _ in }) throws {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        guard try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else { throw CleanupFailure() }
        for candidate in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = candidate.lastPathComponent
            if name == "Quarantine" {
                try clearParentReferences(in: try StoredPath.child(name, in: directory), ids: ids, checkpoint: checkpoint)
            } else if candidate.pathExtension.lowercased() == "png" {
                let file = try StoredPath.child(name, in: directory)
                guard try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeRegular else { throw CleanupFailure() }
                let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
                if let cleaned = try PNGMetadata.rewritingParameters(in: bytes, transform: {
                    try GenerationReplay.removingParentGenerations(ids, fromParameters: $0)
                }) {
                    try checkpoint("before-parent-recipe-write")
                    try cleaned.write(to: file, options: .atomic)
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.synchronize()
                    try checkpoint("after-parent-recipe-write")
                }
            }
        }
    }
    private static func removeCachedFiles(in root: URL, names: Set<String>, all: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else { throw CleanupFailure() }
        for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where all || file.lastPathComponent == ".DS_Store" || matchesFile(file.lastPathComponent, names: names) {
            try fm.removeItem(at: file)
        }
    }

    /// Settle the existing gallery journal format before applying the new deletion; do not
    /// merely erase its backup PNGs, which could belong to surviving records after rollback.
    private static func recoverGalleryTransactions(in root: URL, matching requested: ([String: Any]) -> Bool,
                                                   retain: ([[String: Any]]) throws -> Void) throws {
        let fm = FileManager.default, images = root.appendingPathComponent("Images")
        let transactions = images.appendingPathComponent(".gallery-transactions")
        guard fm.fileExists(atPath: transactions.path) else { return }
        _ = try StoredPath.child(".gallery-transactions", in: images)
        for folder in try fm.contentsOfDirectory(at: transactions, includingPropertiesForKeys: nil) {
            guard UUID(uuidString: folder.lastPathComponent) != nil else { throw CleanupFailure() }
            _ = try StoredPath.child(folder.lastPathComponent, in: transactions)
            let journalURL = try StoredPath.child("journal.json", in: folder)
            if !fm.fileExists(atPath: journalURL.path), try fm.contentsOfDirectory(atPath: folder.path).isEmpty {
                try fm.removeItem(at: folder); continue
            }
            let journal = try JSONDecoder().decode(GalleryJournal.self, from: Data(contentsOf: journalURL))
            let index = root.appendingPathComponent("generations.json")
            let current = fm.fileExists(atPath: index.path) ? try Data(contentsOf: index) : nil
            let committed = current == journal.after || current.map({ journal.postDeletionIndexes?.contains($0) == true }) == true
            guard current == journal.before || committed else { throw CleanupFailure() }
            if committed {
                var recovered = try journal.before.map { try deletedRows(before: $0, after: journal.after, matching: requested) } ?? []
                recovered += (journal.deletion?.retainedIDs ?? []).map { ["id": $0.uuidString] }
                recovered += (journal.deletion?.retainedNames ?? []).map { ["imageFileName": $0] }
                // Older journals contain untyped log keys; do not reinterpret a seed or
                // filename as a draft prompt. Current journals retain prompt types separately.
                recovered.append(["retainedPrivacyTokens": journal.deletion?.retainedTokens ?? []])
                recovered += (journal.deletion?.retainedPrompts ?? []).map { ["prompt": $0] }
                try retain(recovered)
            }
            if !committed {
                for move in journal.moves.reversed() {
                    guard StoredPath.isComponent(move.source),
                          move.destination.hasPrefix(".gallery-transactions/\(folder.lastPathComponent)/") || move.destination.hasPrefix("Quarantine/") else { throw CleanupFailure() }
                    let source = try StoredPath.relative(move.source, in: images)
                    let destination = try StoredPath.relative(move.destination, in: images)
                    if fm.fileExists(atPath: destination.path) {
                        guard !fm.fileExists(atPath: source.path) else { throw CleanupFailure() }
                        try fm.moveItem(at: destination, to: source)
                    }
                }
            }
            try fm.removeItem(at: folder)
        }
    }
}
