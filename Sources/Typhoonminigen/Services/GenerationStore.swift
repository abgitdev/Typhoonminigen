import Foundation
import CoreGraphics
import ImageIO

/// A disk transaction reloads under a process-shared index lock, so separate windows and
/// processes cannot replace a newer gallery with their own stale snapshot.
actor GenerationStore {
    struct Locations: Sendable {
        var index: URL
        var images: URL
        var thumbnails: URL
        var includesRetainedLibraries = false
        static var application: Self { Self(index: AppPaths.generationsIndex, images: AppPaths.images,
                                            thumbnails: AppPaths.thumbnails, includesRetainedLibraries: true) }
        var indexLock: URL { index.deletingLastPathComponent().appendingPathComponent(".gallery-index.lock") }
        var filesLock: URL { index.deletingLastPathComponent().appendingPathComponent(".gallery-files.lock") }
    }
    enum StorageFailure: LocalizedError {
        case unreadableIndex, recoveryRequired, pendingCleanup
        var errorDescription: String? {
            switch self {
            case .unreadableIndex: return L10n.tr("The gallery index could not be read. No changes were made.")
            case .recoveryRequired: return L10n.tr("A gallery transaction needs recovery. The original files have been preserved.")
            case .pendingCleanup: return L10n.tr("The gallery index was saved, but some generation data could not be cleaned. Retry to finish cleanup.")
            }
        }
    }
    struct DeletionReceipt: Sendable {
        var count = 0
        var bytes: Int64 = 0
        var ids: Set<UUID> = []
        var imageFileNames: Set<String> = []
        var tokens: [String] = []
        var prompts: Set<String> = []
        var isEmpty: Bool { ids.isEmpty && imageFileNames.isEmpty && tokens.isEmpty && prompts.isEmpty }

        func merging(_ other: Self) -> Self {
            Self(count: count + other.count, bytes: bytes + other.bytes, ids: ids.union(other.ids),
                 imageFileNames: imageFileNames.union(other.imageFileNames), tokens: Array(Set(tokens + other.tokens)),
                 prompts: prompts.union(other.prompts))
        }
    }
    struct DeletionFailure: LocalizedError {
        let receipt: DeletionReceipt
        var errorDescription: String? { StorageFailure.pendingCleanup.errorDescription }
    }
    private let locations: Locations
    /// Optional fault hook allows isolated tests to stop at actual persistence boundaries.
    private let checkpoint: @Sendable (String) throws -> Void
    private(set) var generations: [Generation] = []
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? { lastErrorMessage.map(L10n.tr) }

    init(locations: Locations = .application,
         checkpoint: @escaping @Sendable (String) throws -> Void = { _ in }) {
        self.locations = locations
        self.checkpoint = checkpoint
        // Loading happens through all()/mutations under the same lock as every other owner.
    }

    private struct FailableGeneration: Decodable {
        let value: Generation?
        init(from decoder: Decoder) throws {
            let decoded = try? Generation(from: decoder)
            value = decoded.flatMap { (try? RegionPersistencePolicy.validateGeneration($0)) != nil ? $0 : nil }
        }
    }
    private func readDisk(preserveRejected: Bool = false) throws -> [Generation] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: locations.index.path) else { return [] }
        _ = try StoredPath.child(locations.index.lastPathComponent, in: locations.index.deletingLastPathComponent())
        let data = try Data(contentsOf: locations.index)
        guard let decoded = try? JSONDecoder().decode([FailableGeneration].self, from: data) else {
            throw StorageFailure.unreadableIndex
        }
        var ids = Set<UUID>(), names = Set<String>()
        let valid = decoded.compactMap(\.value).filter {
            (try? StoredPath.child($0.imageFileName, in: locations.images)) != nil
                && ids.insert($0.id).inserted && names.insert($0.imageFileName).inserted
        }.sorted { $0.createdAt > $1.createdAt }
        if valid.count != decoded.count {
            lastErrorMessage = L10n.message("Some invalid gallery records were skipped; the original index is preserved.")
            if preserveRejected {
                let backup = locations.index.deletingLastPathComponent()
                    .appendingPathComponent("generations.rejected.\(UUID().uuidString).json")
                try data.write(to: backup, options: .atomic)
            }
        }
        return valid
    }
    private func encoded(_ records: [Generation]) throws -> Data {
        guard let before = try currentIndexData() else { return try JSONEncoder().encode(records) }
        // readDisk preserves rejected records in a separate original index before mutation.
        // Merge valid rows independently so repair can still remove malformed rows while
        // retaining extension fields on every accepted generation.
        let raw = try JSONSerialization.jsonObject(with: before) as? [[String: Any]] ?? []
        var originals: [UUID: Data] = [:]
        for row in raw {
            let data = try JSONSerialization.data(withJSONObject: row)
            if let record = try? JSONDecoder().decode(Generation.self, from: data), originals[record.id] == nil {
                originals[record.id] = data
            }
        }
        let rows = try records.map { record in
            try JSONSerialization.jsonObject(with: PreservedJSON.encode(record, preserving: originals[record.id]))
        }
        return try JSONSerialization.data(withJSONObject: rows, options: .sortedKeys)
    }
    private func persist(_ records: [Generation]) throws {
        try checkpoint("before-index-write")
        try encoded(records).write(to: locations.index, options: .atomic)
    }
    private func indexLease() throws -> StorageFileLock {
        try StorageFileLock.acquire(at: locations.indexLock)
    }
    private func filesLease() throws -> StorageFileLock {
        try StorageFileLock.acquire(at: locations.filesLock, wait: false)
    }
    func all() -> [Generation] { allWithReceipt().generations }

    func allWithReceipt() -> (generations: [Generation], receipt: DeletionReceipt) {
        var receipt = DeletionReceipt()
        do {
            try admitted {
                let lock = try indexLease(); defer { lock.unlock() }
                receipt = try recoverTransactions()
                lastErrorMessage = nil
                generations = try readDisk()
                try GenerationThumbnailCache.removeOrphans(keeping: Set(generations.map(\.imageFileName)), in: locations.thumbnails)
                try cleanOrphanCardPreviews()
            }
        } catch {
            if let failure = error as? DeletionFailure { receipt = receipt.merging(failure.receipt) }
            // Foundation errors may include an image name (and therefore its seed).
            lastErrorMessage = L10n.message("The gallery could not finish reading or cleaning its stored data. Retry to finish cleanup.")
        }
        return (generations, receipt)
    }

    /// Nested storage helpers continue this admitted operation (`AppOperationGate.current`),
    /// so a deletion or recovery that started before Quit finishes its cleanup instead of
    /// leaving the deleted image and index in its journal until the next launch.
    private func admitted<T>(_ body: () throws -> T) throws -> T {
        let lease = try AppOperationGate.shared.beginOperation(); defer { lease.finish() }
        return try AppOperationGate.current.withValue(lease, operation: body)
    }

    // A durable journal records every rename BEFORE files move. Until the new index is
    // atomically committed, recovery restores originals; after commit it finishes cleanup.
    private struct Move: Codable { let source: String; let destination: String }
    private struct Deletion: Codable {
        let ids: [UUID]
        let all: Bool
        var retainedIDs: [UUID]? = nil
        var retainedNames: [String]? = nil
        var retainedTokens: [String]? = nil
        var retainedPrompts: [String]? = nil
    }
    private struct Journal: Codable {
        let before: Data?
        let after: Data
        let moves: [Move]
        // Optional for journals from earlier builds. Retained until every privacy cleanup
        // succeeds so an interrupted/failed deletion is completed on the next read or retry.
        var deletion: Deletion?
        var postDeletionIndexes: [Data]? = nil
    }
    private var transactions: URL { locations.images.appendingPathComponent(".gallery-transactions", isDirectory: true) }
    @discardableResult
    private func recoverTransactions(filesLocked: Bool = false, migrationLocked: Bool = false) throws -> DeletionReceipt {
        let fm = FileManager.default
        var receipt = DeletionReceipt()
        guard fm.fileExists(atPath: transactions.path) else { return receipt }
        _ = try StoredPath.child(".gallery-transactions", in: locations.images)
        let folders = try fm.contentsOfDirectory(at: transactions, includingPropertiesForKeys: nil)
        guard !folders.isEmpty else { return receipt }
        let lease = filesLocked ? nil : try filesLease()
        defer { lease?.unlock() }
        do {
        for folder in folders {
            _ = try StoredPath.child(folder.lastPathComponent, in: transactions)
            let journalURL = try StoredPath.child("journal.json", in: folder)
            guard fm.fileExists(atPath: journalURL.path) else {
                if try fm.contentsOfDirectory(atPath: folder.path).isEmpty { try fm.removeItem(at: folder); continue }
                throw StorageFailure.recoveryRequired
            }
            let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  journal.moves.allSatisfy({ move in
                      StoredPath.isComponent(move.source) &&
                        (move.destination.hasPrefix(".gallery-transactions/\(folder.lastPathComponent)/") || move.destination.hasPrefix("Quarantine/"))
                  }) else { throw StorageFailure.recoveryRequired }
            let current = try currentIndexData()
            if current == journal.after || current.map({ journal.postDeletionIndexes?.contains($0) == true }) == true {
                generations = try JSONDecoder().decode([Generation].self, from: current ?? journal.after)
                do {
                    try checkpoint("before-cleanup")
                    receipt = receipt.merging(try finishDeletion(journal, folder: folder, migrationLocked: migrationLocked))
                    try fm.removeItem(at: folder)
                } catch {
                    throw DeletionFailure(receipt: receipt.merging(failureReceipt(journal, folder: folder)))
                }
            } else if current == journal.before {
                try rollback(journal, folder: folder)
            } else { throw StorageFailure.recoveryRequired }
        }
        } catch let failure as DeletionFailure {
            throw DeletionFailure(receipt: receipt.merging(failure.receipt))
        } catch {
            if !receipt.isEmpty {
                throw DeletionFailure(receipt: receipt)
            }
            throw error
        }
        return receipt
    }
    private func currentIndexData() throws -> Data? {
        guard FileManager.default.fileExists(atPath: locations.index.path) else { return nil }
        _ = try StoredPath.child(locations.index.lastPathComponent, in: locations.index.deletingLastPathComponent())
        return try Data(contentsOf: locations.index)
    }
    private func rollback(_ journal: Journal, folder: URL) throws {
        let fm = FileManager.default
        for move in journal.moves.reversed() {
            let source = try StoredPath.relative(move.source, in: locations.images)
            let destination = try StoredPath.relative(move.destination, in: locations.images)
            if fm.fileExists(atPath: destination.path) {
                guard !fm.fileExists(atPath: source.path) else { throw StorageFailure.recoveryRequired }
                try fm.moveItem(at: destination, to: source)
            }
        }
        try fm.removeItem(at: folder)
    }
    @discardableResult
    private func transact(_ next: [Generation], deleting names: [String] = [],
                          relocating: [(String, String)] = [], deletion: Deletion? = nil, migrationLocked: Bool = false) throws -> DeletionReceipt {
        let fm = FileManager.default
        let transactionID = UUID().uuidString
        let folder = try StoredPath.relative(".gallery-transactions/\(transactionID)", in: locations.images)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var moves = names.enumerated().map { Move(source: $0.element,
            destination: ".gallery-transactions/\(transactionID)/\($0.offset).png") }
        moves += relocating.map { Move(source: $0.0, destination: $0.1) }
        let journal = Journal(before: try currentIndexData(), after: try encoded(next), moves: moves, deletion: deletion)
        try JSONEncoder().encode(journal).write(to: folder.appendingPathComponent("journal.json"), options: .atomic)
        do {
            try checkpoint("after-journal")
            for move in moves {
                let source = try StoredPath.relative(move.source, in: locations.images)
                let destination = try StoredPath.relative(move.destination, in: locations.images)
                guard fm.fileExists(atPath: source.path) else { continue }
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try checkpoint("before-file-move")
                try fm.moveItem(at: source, to: destination)
            }
            try checkpoint("after-file-moves")
            try checkpoint("before-index-write")
            try journal.after.write(to: locations.index, options: .atomic)
            generations = next
        } catch {
            do { try rollback(journal, folder: folder) }
            catch { throw StorageFailure.recoveryRequired }
            throw error
        }
        do {
            try checkpoint("after-index-write")
            try checkpoint("before-cleanup")
            let receipt = try finishDeletion(journal, folder: folder, migrationLocked: migrationLocked)
            try fm.removeItem(at: folder)
            return receipt
        } catch { throw DeletionFailure(receipt: failureReceipt(journal, folder: folder)) }
    }

    private func failureReceipt(_ original: Journal, folder: URL) -> DeletionReceipt {
        let journal = (try? Data(contentsOf: folder.appendingPathComponent("journal.json")))
            .flatMap { try? JSONDecoder().decode(Journal.self, from: $0) } ?? original
        let before = journal.before.flatMap { try? JSONDecoder().decode([FailableGeneration].self, from: $0) }?.compactMap(\.value) ?? []
        let live = Set(((try? JSONDecoder().decode([Generation].self, from: journal.after)) ?? []).map(\.id))
        let victims = before.filter { !live.contains($0.id) }
        return DeletionReceipt(ids: Set(victims.map(\.id)).union(journal.deletion?.ids ?? []).union(journal.deletion?.retainedIDs ?? []),
            imageFileNames: GenerationPrivacy.referenceNames(for: victims).union(journal.deletion?.retainedNames ?? []),
            tokens: Array(Set(GenerationPrivacy.tokens(for: victims) + (journal.deletion?.retainedTokens ?? []))),
            prompts: GenerationPrivacy.prompts(for: victims).union(journal.deletion?.retainedPrompts ?? []))
    }

    /// All remaining identities needed by the cleanup live in the existing durable journal,
    /// never in an extra tombstone that would itself retain a deleted prompt or seed.
    private func finishDeletion(_ savedJournal: Journal, folder: URL, migrationLocked: Bool = false) throws -> DeletionReceipt {
        let lifecycle = locations.includesRetainedLibraries && !migrationLocked
            ? try DataMigration.lifecycleLease(for: locations.index.deletingLastPathComponent()) : nil
        defer { lifecycle?.unlock() }
        var journal = savedJournal
        let before = try journal.before.map { try JSONDecoder().decode([FailableGeneration].self, from: $0).compactMap(\.value) } ?? []
        var after = try JSONDecoder().decode([Generation].self, from: journal.postDeletionIndexes?.last ?? journal.after)
        let surviving = Set(after.map(\.id))
        var ids = Set(journal.deletion?.ids ?? before.filter { !surviving.contains($0.id) }.map(\.id))
        ids.formUnion(journal.deletion?.retainedIDs ?? [])
        let all = journal.deletion?.all == true
        let victims = before.filter { ids.contains($0.id) }
        // Only moves into the transaction folder delete a file. Repair's relocations into
        // Quarantine keep the user's file, so their sources are never deleted names.
        var deletedNames = Set(journal.moves.filter { $0.destination.hasPrefix(".gallery-transactions/") }.map(\.source))
            .union(GenerationPrivacy.referenceNames(for: victims))
        deletedNames.formUnion(journal.deletion?.retainedNames ?? [])
        var tokens = GenerationPrivacy.tokens(for: victims) + (journal.deletion?.retainedTokens ?? [])
        var prompts = GenerationPrivacy.prompts(for: victims).union(journal.deletion?.retainedPrompts ?? [])
        func retain(_ additionalTokens: [String], _ names: Set<String>, _ retainedIDs: Set<UUID>, _ additionalPrompts: Set<String>) throws {
            ids.formUnion(retainedIDs); deletedNames.formUnion(names)
            tokens = Array(Set(tokens + additionalTokens))
            prompts.formUnion(additionalPrompts)
            if journal.deletion == nil { journal.deletion = Deletion(ids: Array(ids), all: all) }
            journal.deletion?.retainedIDs = Array(ids)
            journal.deletion?.retainedNames = Array(deletedNames)
            journal.deletion?.retainedTokens = tokens
            journal.deletion?.retainedPrompts = Array(prompts)
            try JSONEncoder().encode(journal).write(to: folder.appendingPathComponent("journal.json"), options: .atomic)
        }
        if all || !ids.isEmpty {
            var knownKeyCount: Int
            repeat {
                knownKeyCount = ids.count + deletedNames.count + Set(tokens).count + prompts.count
                try cleanRejectedCopies(removing: ids, names: deletedNames, all: all, retain: retain)
                if locations.includesRetainedLibraries {
                    try RetainedGenerationCleanup.remove(victims: victims, ids: ids, names: deletedNames, tokens: tokens, prompts: prompts,
                        all: all, currentSupport: locations.index.deletingLastPathComponent(), legacySupport: AppPaths.legacySupport,
                        cacheRoots: AppPaths.maintenanceCacheRoots, checkpoint: checkpoint,
                        lifecycleLocked: migrationLocked || lifecycle != nil, retain: retain)
                }
                // A later replica can bridge a repaired id to a former filename in an
                // earlier replica/rejected copy. Revisit until the identity closure settles.
            } while knownKeyCount != ids.count + deletedNames.count + Set(tokens).count + prompts.count
            try cleanQuarantine(names: deletedNames, all: all)
            try cleanAdditionalImages(names: deletedNames, keeping: Set(after.map(\.imageFileName)))
            // The outer journal already retains the complete identity closure.
            // Atomic PNG rewrites are idempotent and retried after any interruption;
            // never put whole image payloads into the index recovery journal.
            try RetainedGenerationCleanup.clearParentReferences(in: locations.images, ids: ids, checkpoint: checkpoint)
            try RetainedGenerationCleanup.clearParentReferences(in: locations.thumbnails, ids: ids, checkpoint: checkpoint)
            try CustomRecipePreviewCleanup.forgetGenerations(ids: ids, names: deletedNames,
                index: locations.index.deletingLastPathComponent().appendingPathComponent("custom-recipes.json"),
                previews: locations.index.deletingLastPathComponent().appendingPathComponent("CustomRecipePreviews"))
            let redacted = clearingReferences(after, to: deletedNames, ids: ids)
            let currentIndex = try currentIndexData()
            if redacted != after || (journal.postDeletionIndexes?.last != nil && journal.postDeletionIndexes?.last != currentIndex) {
                let data = try encoded(redacted)
                if journal.postDeletionIndexes == nil { journal.postDeletionIndexes = [] }
                if journal.postDeletionIndexes?.last != data { journal.postDeletionIndexes?.append(data) }
                try JSONEncoder().encode(journal).write(to: folder.appendingPathComponent("journal.json"), options: .atomic)
                try data.write(to: locations.index, options: .atomic)
                generations = redacted; after = redacted
            }
            try GenerationMigrationPrivacy.removeGenerations(in: locations.index.deletingLastPathComponent(),
                                                             tokens: tokens, all: all)
            let oldLogs = locations.includesRetainedLibraries ? [AppPaths.legacyLogFile] : []
            if all { try AppLog.shared.removeAllLines(additionalLogFiles: oldLogs) }
            else { try AppLog.shared.removeLines(containing: tokens, additionalLogFiles: oldLogs) }
        }
        try GenerationThumbnailCache.removeOrphans(keeping: Set(after.map(\.imageFileName)), in: locations.thumbnails)
        try cleanOrphanCardPreviews()
        return DeletionReceipt(ids: ids, imageFileNames: deletedNames, tokens: Array(Set(tokens)), prompts: prompts)
    }

    private func cleanOrphanCardPreviews() throws {
        let support = locations.index.deletingLastPathComponent()
        try CustomRecipePreviewCleanup.removeOrphans(index: support.appendingPathComponent("custom-recipes.json"),
                                                     previews: support.appendingPathComponent("CustomRecipePreviews"))
        try ManagedReferenceStore.collectUnused(support: support)
    }

    private func cleanQuarantine(names: Set<String>, all: Bool) throws {
        let fm = FileManager.default, images = locations.images
        let root = try StoredPath.child("Quarantine", in: images)
        guard fm.fileExists(atPath: root.path) else { return }
        guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else { throw StorageFailure.pendingCleanup }
        for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where all || RetainedGenerationCleanup.matchesFile(file.lastPathComponent, names: names) {
            _ = try StoredPath.child(file.lastPathComponent, in: root)
            try fm.removeItem(at: file)
        }
    }

    private func cleanAdditionalImages(names: Set<String>, keeping: Set<String>) throws {
        let fm = FileManager.default
        for file in try fm.contentsOfDirectory(at: locations.images, includingPropertiesForKeys: nil)
            where !keeping.contains(file.lastPathComponent)
                && RetainedGenerationCleanup.matchesFile(file.lastPathComponent, names: names) {
            _ = try StoredPath.child(file.lastPathComponent, in: locations.images)
            try fm.removeItem(at: file)
        }
    }

    private func cleanRejectedCopies(removing ids: Set<UUID>, names: Set<String>, all: Bool,
                                    retain: ([String], Set<String>, Set<UUID>, Set<String>) throws -> Void) throws {
        let fm = FileManager.default
        let root = locations.index.deletingLastPathComponent()
        for candidate in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where candidate.lastPathComponent.hasPrefix("generations.rejected.") && candidate.pathExtension == "json" {
            let file = try StoredPath.child(candidate.lastPathComponent, in: root)
            if all {
                if let data = try? Data(contentsOf: file),
                   let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                    for case let row as [String: Any] in rows {
                        let id = (row["id"] as? String).flatMap(UUID.init(uuidString:))
                        let name = row["imageFileName"] as? String
                        var tokens = ["id", "prompt", "enhancedPrompt", "imageFileName", "characterSheetSubject"]
                            .compactMap { row[$0] as? String }
                        if let replay = row["replay"] as? [String: Any] {
                            tokens += ["rawPrompt", "effectivePrompt"].compactMap { replay[$0] as? String }
                            tokens += RegionComposition.promptComponents(in: replay["regionComposition"])
                        }
                        if let seed = row["seed"] as? NSNumber { tokens.append(seed.stringValue) }
                        if let bytes = try? JSONSerialization.data(withJSONObject: row),
                           let record = try? JSONDecoder().decode(Generation.self, from: bytes) {
                            tokens += GenerationPrivacy.tokens(for: [record])
                        }
                        try retain(tokens, Set(name.map { [$0] } ?? []), Set(id.map { [$0] } ?? []), GenerationPrivacy.prompts(in: row))
                    }
                }
                try fm.removeItem(at: file); continue
            }
            // The preserved input can contain malformed records: inspect raw IDs instead of
            // decoding only valid Generation values and accidentally retaining rejected ones.
            guard let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any] else {
                throw StorageFailure.pendingCleanup
            }
            let retained = try rows.compactMap { value -> Any? in
                guard var row = value as? [String: Any] else { return value }
                let id = (row["id"] as? String).flatMap(UUID.init(uuidString:))
                let imageName = row["imageFileName"] as? String
                if id.map({ ids.contains($0) }) == true || imageName.map({ names.contains($0) }) == true {
                    // An older rejected copy may contain a different draft prompt. Scrub its
                    // identifiers before replacing the only remaining copy of those keys.
                    var tokens = ["id", "prompt", "enhancedPrompt", "imageFileName", "characterSheetSubject"]
                        .compactMap { row[$0] as? String }
                    if let replay = row["replay"] as? [String: Any] {
                        tokens += ["rawPrompt", "effectivePrompt"].compactMap { replay[$0] as? String }
                            tokens += RegionComposition.promptComponents(in: replay["regionComposition"])
                    }
                    if let seed = row["seed"] as? NSNumber { tokens.append(seed.stringValue) }
                    if let data = try? JSONSerialization.data(withJSONObject: row),
                       let record = try? JSONDecoder().decode(Generation.self, from: data) {
                        tokens += GenerationPrivacy.tokens(for: [record])
                    }
                    try retain(tokens, Set(imageName.map { [$0] } ?? []), Set(id.map { [$0] } ?? []), GenerationPrivacy.prompts(in: row))
                    try AppLog.shared.removeLines(containing: tokens,
                        additionalLogFiles: locations.includesRetainedLibraries ? [AppPaths.legacyLogFile] : [])
                    try GenerationMigrationPrivacy.removeGenerations(in: root, tokens: tokens, all: false)
                    return nil
                }
                clearReferences(in: &row, to: names, ids: ids)
                return row
            }
            if retained.isEmpty { try fm.removeItem(at: file) }
            else { try JSONSerialization.data(withJSONObject: retained, options: .sortedKeys).write(to: file, options: .atomic) }
        }
    }

    private func clearReferences(in row: inout [String: Any], to names: Set<String>, ids: Set<UUID>) {
        if let replay = row["replay"] as? [String: Any],
           let cleaned = GenerationReplay.removingParentGenerations(ids, from: replay) { row["replay"] = cleaned }
        if let path = row["referenceImagePath"] as? String, names.contains((path as NSString).lastPathComponent) {
            row.removeValue(forKey: "referenceImagePath")
        }
        if let paths = row["referenceImagePaths"] as? [String] {
            let remaining = paths.filter { !names.contains(($0 as NSString).lastPathComponent) }
            let replay = row["replay"] as? [String: Any]
            if replay?["localEdit"] == nil, replay?["regionComposition"] == nil,
               let hashes = (row["referenceImagePixelHashes"] as? [String]) ?? (replay?["referencePixelHashes"] as? [String]),
               hashes.count == paths.count {
                let liveHashes = paths.indices.filter { !names.contains((paths[$0] as NSString).lastPathComponent) }.map { hashes[$0] }
                if liveHashes.isEmpty { row.removeValue(forKey: "referenceImagePixelHashes") }
                else { row["referenceImagePixelHashes"] = liveHashes }
            }
            if remaining.isEmpty { row.removeValue(forKey: "referenceImagePaths") }
            else { row["referenceImagePaths"] = remaining }
        }
    }

    private func clearingReferences(_ records: [Generation], to names: Set<String>, ids: Set<UUID>) -> [Generation] {
        records.map { record in
            var retained = record
            retained.replay?.forgetParentGenerations(ids)
            if let path = retained.referenceImagePath, names.contains((path as NSString).lastPathComponent) {
                retained.referenceImagePath = nil
            }
            if let paths = retained.referenceImagePaths {
                let live = paths.filter { !names.contains(($0 as NSString).lastPathComponent) }
                if record.replay?.localEdit == nil, record.regionComposition == nil,
                   let hashes = record.referenceImagePixelHashes ?? record.replay?.referencePixelHashes,
                   hashes.count == paths.count {
                    let liveHashes = paths.indices.filter { !names.contains((paths[$0] as NSString).lastPathComponent) }.map { hashes[$0] }
                    retained.referenceImagePixelHashes = liveHashes.isEmpty ? nil : liveHashes
                }
                retained.referenceImagePaths = live.isEmpty ? nil : live
            }
            return retained
        }
    }

    @discardableResult
    func save(image: CGImage, request: GenerationRequest, seed: UInt64, duration: Double? = nil, enhancedPrompt: String? = nil,
              secondsPerStep: Double? = nil, peakRAMGB: Double? = nil, modelRuntime: ModelRuntimeSnapshot? = nil, replay: GenerationReplay? = nil,
              referenceImages: [CGImage] = []) throws -> Generation {
        try saveWithReceipt(image: image, request: request, seed: seed, duration: duration, enhancedPrompt: enhancedPrompt,
            secondsPerStep: secondsPerStep, peakRAMGB: peakRAMGB, modelRuntime: modelRuntime, replay: replay,
            referenceImages: referenceImages).generation
    }

    @discardableResult
    func saveWithReceipt(image: CGImage, request: GenerationRequest, seed: UInt64, duration: Double? = nil, enhancedPrompt: String? = nil,
                         secondsPerStep: Double? = nil, peakRAMGB: Double? = nil, modelRuntime: ModelRuntimeSnapshot? = nil,
                         replay: GenerationReplay? = nil, referenceImages: [CGImage] = []) throws -> (generation: Generation, receipt: DeletionReceipt) {
        let operation = try AppOperationGate.shared.beginOperation()
        defer { operation.finish() }
        let recipeJSON = try RegionPersistencePolicy.recipeJSON(request: request, replay: replay,
            imageWidth: image.width, imageHeight: image.height, enhancedPrompt: enhancedPrompt)
        if !referenceImages.isEmpty, let replay,
           replay.referenceCount != referenceImages.count { throw StoredJSON.Failure.invalidRecord }
        if request.regionComposition != nil, request.seed != seed { throw RegionValidationError.invalidRecipe }
        let lock = try indexLease()
        defer { lock.unlock() }
        let recovered = try recoverTransactions()
        return try withRecoveredFailure(recovered) {
        generations = try readDisk(preserveRejected: true)
        let support = locations.index.deletingLastPathComponent()
        let referenceLock = try ManagedReferenceStore.lease(support: support)
        defer { referenceLock.unlock() }
        let referenceIDs = try ManagedReferenceStore.store(images: referenceImages,
            expectedHashes: referenceImages.isEmpty ? [] : (replay?.referencePixelHashes ?? []), support: support, locked: true)
        // A failed output/index save must not leave an unowned private input behind.
        var committed = false
        defer { if !committed { try? ManagedReferenceStore.collectUnused(support: support, locked: true) } }
        let fileName = "flux_\(UUID().uuidString)_\(seed).png"  // The UUID prevents same-second collisions
        // The full recipe rides inside the PNG itself (A1111 "parameters" tEXt chunk) —
        // a shared/re-downloaded file can be dropped back on the canvas to restore it.
        let parameters = PNGMetadata.parameters(
            prompt: request.prompt,
            steps: request.steps,
            guidance: request.guidance,
            seed: seed,
            width: request.width,
            height: request.height,
            model: "FLUX.2 \(request.tier.shortName)",
            quality: request.quality,
            loras: request.loras.map { ($0.name, $0.scale) },
            appVersion: AppVersion.current,
            characterSheetLayout: request.characterSheet?.layout.rawValue,
            characterSheetSubject: request.characterSheetSubject,
            replayJSON: recipeJSON
        )
        let fileURL = try ImageSaver.savePNG(image, into: locations.images, name: fileName,
                                             parameters: parameters)

        var gen = Generation(
            prompt: replay?.localEdit != nil ? replay!.rawPrompt : request.prompt,
            enhancedPrompt: replay?.localEdit != nil ? nil : enhancedPrompt,
            seed: seed,
            modelTier: request.tier.rawValue,
            steps: request.steps,
            guidance: request.guidance,
            quality: request.quality,
            width: request.width,
            height: request.height,
            loraName: request.loras.first?.name,
            loraScale: request.loras.first?.scale,
            loras: request.loras.isEmpty ? nil : request.loras,
            imageFileName: fileName,
            referenceImagePaths: referenceIDs.isEmpty ? request.referenceImagePaths
                : try referenceIDs.map { try ManagedReferenceStore.url(for: $0, support: support).path },
            durationSeconds: duration,
            secondsPerStep: secondsPerStep,
            peakRAMGB: peakRAMGB
        )
        gen.replay = replay
        gen.managedReferenceIDs = referenceIDs.isEmpty ? nil : referenceIDs
        gen.referenceImagePixelHashes = referenceIDs.isEmpty ? nil : referenceIDs
        gen.modelSelection = modelRuntime?.selection ?? request.modelSelection
        gen.modelRuntime = modelRuntime
        gen.characterSheet = request.characterSheet
        gen.characterSheetSubject = request.characterSheetSubject
        generations.insert(gen, at: 0)
        do {
            try persist(generations)
        } catch {
            generations.removeFirst()
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        committed = true
        return (gen, recovered)
        }
    }

    func delete(_ id: UUID) throws { _ = try deleteMany([id]) }

    private func settleMigration() throws {
        guard locations.includesRetainedLibraries else { return }
        let destination = locations.index.deletingLastPathComponent()
        try DataMigration.recoverBeforeGenerationDeletion(source: AppPaths.legacySupport, destination: destination) { stage in
            try MigrationValidation.prepare(stage, source: AppPaths.legacySupport, destination: destination)
        }
    }

    @discardableResult
    func deleteMany(_ ids: [UUID]) throws -> Int {
        do { return try deleteManyWithReceipt(ids).count }
        catch is DeletionFailure { throw StorageFailure.pendingCleanup }
    }

    @discardableResult
    func deleteManyWithReceipt(_ ids: [UUID]) throws -> DeletionReceipt {
        try admitted {
        try settleMigration()
        let lifecycle = locations.includesRetainedLibraries ? try DataMigration.lifecycleLease(for: locations.index.deletingLastPathComponent()) : nil
        defer { lifecycle?.unlock() }
        let files = try filesLease(); defer { files.unlock() }
        let lock = try indexLease(); defer { lock.unlock() }
        let recovered = try recoverTransactions(filesLocked: true, migrationLocked: lifecycle != nil)
        return try includingRecoveredReceipt(recovered) {
        generations = try readDisk(preserveRejected: true)
        let idSet = Set(ids)
        let victims = generations.filter { idSet.contains($0.id) }
        let next = generations.filter { !idSet.contains($0.id) }
        var names = try deletionNames(victims: victims, remaining: next)
        if FileManager.default.fileExists(atPath: locations.images.appendingPathComponent(".DS_Store").path) {
            names.append(".DS_Store")
        }
        let retained = clearingReferences(next, to: Set(names).union(GenerationPrivacy.referenceNames(for: victims)), ids: idSet)
        var receipt = try transact(retained, deleting: names, deletion: Deletion(ids: ids, all: false), migrationLocked: lifecycle != nil)
        receipt.count = victims.count
        return receipt
        }
        }
    }

    private func includingRecoveredReceipt(_ recovered: DeletionReceipt, _ body: () throws -> DeletionReceipt) throws -> DeletionReceipt {
        try withRecoveredFailure(recovered) { recovered.merging(try body()) }
    }

    private func withRecoveredFailure<T>(_ recovered: DeletionReceipt, _ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let failure as DeletionFailure { throw DeletionFailure(receipt: recovered.merging(failure.receipt)) }
        catch {
            guard recovered.ids.isEmpty && recovered.imageFileNames.isEmpty && recovered.tokens.isEmpty else {
                throw DeletionFailure(receipt: recovered)
            }
            throw error
        }
    }

    /// Exact ×2/×4 outputs only. Independently indexed siblings remain independent records.
    private func deletionNames(victims: [Generation], remaining: [Generation]) throws -> [String] {
        let fm = FileManager.default
        let retained = Set(remaining.map(\.imageFileName))
        let bases = Set(victims.map(\.imageFileName))
        let stems = Set(bases.map { ($0 as NSString).deletingPathExtension })
        var names = bases
        guard fm.fileExists(atPath: locations.images.path) else { return Array(names).sorted() }
        for url in try fm.contentsOfDirectory(at: locations.images, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard !retained.contains(name),
                  let range = name.range(of: "_x[24](_tmp[^.]*)?\\.png$", options: .regularExpression),
                  stems.contains(String(name[..<range.lowerBound])) else { continue }
            _ = try StoredPath.child(name, in: locations.images)
            names.insert(name)
        }
        return names.sorted()
    }

    @discardableResult
    func deleteAll() throws -> (count: Int, bytes: Int64) {
        do {
            let receipt = try deleteAllWithReceipt()
            return (receipt.count, receipt.bytes)
        } catch is DeletionFailure { throw StorageFailure.pendingCleanup }
    }

    @discardableResult
    func deleteAllWithReceipt() throws -> DeletionReceipt {
        try admitted {
        try settleMigration()
        let lifecycle = locations.includesRetainedLibraries ? try DataMigration.lifecycleLease(for: locations.index.deletingLastPathComponent()) : nil
        defer { lifecycle?.unlock() }
        let files = try filesLease(); defer { files.unlock() }
        let lock = try indexLease(); defer { lock.unlock() }
        let recovered = try recoverTransactions(filesLocked: true, migrationLocked: lifecycle != nil)
        return try includingRecoveredReceipt(recovered) {
        generations = try readDisk(preserveRejected: true)
        let deletedIDs = generations.map(\.id)
        var names = Set(try deletionNames(victims: generations, remaining: []))
        let fm = FileManager.default
        // Only our UUID-based generated names are eligible orphan outputs.
        if fm.fileExists(atPath: locations.images.path) {
            for file in try fm.contentsOfDirectory(at: locations.images, includingPropertiesForKeys: nil) {
                let name = file.lastPathComponent
                if name.range(of: "^flux_[0-9A-Fa-f-]{36}_[0-9]+(_x[24](_tmp[^.]*)?)?\\.png$", options: .regularExpression) != nil,
                   (try? StoredPath.child(name, in: locations.images)) != nil { names.insert(name) }
            }
        }
        var bytes: Int64 = 0, count = 0
        for name in names {
            let file = try StoredPath.child(name, in: locations.images)
            if fm.fileExists(atPath: file.path) {
                bytes += ((try fm.attributesOfItem(atPath: file.path))[.size] as? NSNumber)?.int64Value ?? 0
                count += 1
            }
        }
        // Finder metadata records generated filenames, and quarantine contains complete
        // rejected images. Both are application-owned and part of an explicit Delete All.
        for name in ["Quarantine", ".DS_Store"]
            where fm.fileExists(atPath: locations.images.appendingPathComponent(name).path) {
            _ = try StoredPath.child(name, in: locations.images)
            names.insert(name)
        }
        var receipt = try transact([], deleting: names.sorted(), deletion: Deletion(ids: deletedIDs, all: true), migrationLocked: lifecycle != nil)
        receipt.count = count; receipt.bytes = bytes
        return receipt
        }
        }
    }

    func repairLibrary() throws -> (adopted: Int, quarantined: Int, pruned: Int) {
        let result = try repairLibraryWithReceipt()
        return (result.adopted, result.quarantined, result.pruned)
    }

    func repairLibraryWithReceipt() throws -> (adopted: Int, quarantined: Int, pruned: Int, receipt: DeletionReceipt) {
        try admitted {
        let filesLock = try filesLease(); defer { filesLock.unlock() }
        let lock = try indexLease(); defer { lock.unlock() }
        let recovered = try recoverTransactions(filesLocked: true)
        return try withRecoveredFailure(recovered) {
        generations = try readDisk(preserveRejected: true)
        let fm = FileManager.default
        var next: [Generation] = []
        for record in generations {
            let file = try StoredPath.child(record.imageFileName, in: locations.images)
            if fm.fileExists(atPath: file.path) { next.append(record) }
        }
        let pruned = generations.count - next.count
        let indexed = Set(next.map(\.imageFileName))
        var adopted = 0
        var relocations: [(String, String)] = []
        try fm.createDirectory(at: locations.images, withIntermediateDirectories: true)
        for candidate in try fm.contentsOfDirectory(at: locations.images, includingPropertiesForKeys: [.creationDateKey])
            where candidate.pathExtension.lowercased() == "png" {
            let name = candidate.lastPathComponent
            guard !indexed.contains(name) else { continue }
            // Reject symlink escapes before reading metadata or relocating an orphan.
            guard let file = try? StoredPath.child(name, in: locations.images) else { continue }
            if name.range(of: "_x[24](_tmp[^.]*)?\\.png$", options: .regularExpression) != nil { continue }
            if let parameters = PNGMetadata.parameters(fromPNGAt: file) {
                let recipe = PNGMetadata.recipe(from: parameters)
                if !recipe.prompt.isEmpty || recipe.seed != nil {
                    if let record = try? adoptedGeneration(from: recipe, file: file) {
                        next.append(record); adopted += 1; continue
                    }
                }
            }
            let destination = "Quarantine/\(UUID().uuidString)-\(name)"
            _ = try StoredPath.relative(destination, in: locations.images)
            relocations.append((name, destination))
        }
        next.sort { $0.createdAt > $1.createdAt }
        let receipt = try transact(next, relocating: relocations)
        return (adopted, relocations.count, pruned, recovered.merging(receipt))
        }
        }
    }

    private func adoptedGeneration(from r: PNGMetadata.Recipe, file: URL) throws -> Generation {
        var width = r.width ?? 0, height = r.height ?? 0
        if width == 0 || height == 0,
           let src = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            width = (props[kCGImagePropertyPixelWidth] as? Int) ?? 1024
            height = (props[kCGImagePropertyPixelHeight] as? Int) ?? 1024
        }
        // Foreign files name arbitrary models — map by the tier token, defaulting to 4B.
        let tier: ModelTier = (r.modelName?.contains("9B") == true) ? .klein9B : .klein4B
        let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
        let replay = try GenerationReplay.decodeRecipe(r.replayJSON, recipePresent: r.replayWasPresent)
        try RegionPersistencePolicy.validatePNGEnvelope(r, replay: replay)
        try RegionPersistencePolicy.validatePNGHeader(file, replay: replay)
        let uses = replay?.loras ?? r.loras.map { LoRAUse(path: "", name: $0.name, scale: $0.scale) }
        var generation = Generation(
            prompt: replay?.rawPrompt ?? r.prompt,
            enhancedPrompt: replay.flatMap { $0.localEdit != nil || $0.regionComposition != nil || $0.effectivePrompt == $0.rawPrompt ? nil : $0.effectivePrompt },
            seed: r.seed ?? 0,
            modelTier: tier.rawValue,
            steps: r.steps ?? 4,
            guidance: r.guidance ?? 1.0,
            quality: r.quality,   // parsed from the PNG tail; without it Remix would restore the tier default
            width: width,
            height: height,
            loraName: uses.first?.name,
            loraScale: uses.first?.scale,
            loras: uses.isEmpty ? nil : uses,
            createdAt: created,
            imageFileName: file.lastPathComponent)
        generation.replay = replay
        generation.modelSelection = replay?.modelSelection
        generation.characterSheet = r.characterSheetSubject == nil ? nil : r.characterSheetLayout
            .flatMap(CharacterSheetLayout.init(rawValue:)).map { CharacterSheetSettings(layout: $0) }
        generation.characterSheetSubject = generation.characterSheet == nil ? nil : r.characterSheetSubject
        return generation
    }

    /// Exclusive Remove all data has already removed the files. Do not recreate an index
    /// or acquire an ordinary-operation lease while that maintenance lease is active.
    func forgetInMemory() {
        generations.removeAll()
        lastErrorMessage = nil
    }
}
