import Foundation
import Observation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@MainActor
@Observable
final class CustomRecipeStore {
    static let shared = CustomRecipeStore()
    private(set) var items: [SceneRecipe] = []
    private(set) var previewStamp = 0
    private var pendingPreviewSaves = 0
    var hasPendingSave: Bool { pendingPreviewSaves > 0 }
    private var rawLastError: String?
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? {
        get { lastErrorMessage.map(L10n.tr) ?? rawLastError }
        set { rawLastError = newValue; lastErrorMessage = nil }
    }
    private func setLastError(_ message: L10n.Message) { rawLastError = nil; lastErrorMessage = message }
    private let fileURL: URL
    private let previews: URL
    private let checkpoint: (String) throws -> Void

    init(fileURL: URL = AppPaths.customRecipesIndex, previews: URL = AppPaths.customRecipePreviews,
         checkpoint: @escaping (String) throws -> Void = { _ in }) {
        self.fileURL = fileURL; self.previews = previews; self.checkpoint = checkpoint
        reload()
    }
    static func isCustom(_ id: String) -> Bool { id.hasPrefix("custom.") && StoredPath.isComponent(id) }
    static func newID() -> String { "custom.rcp.\(UUID().uuidString)" }
    private func reload() {
        do {
            let loaded = try StoredJSON.read([SceneRecipe].self, at: fileURL, fallback: [], allowedSidecarRoots: [previews])
            items = loaded.filter { Self.isCustom($0.id) && StoredPath.isComponent($0.studio) }
            if items.count != loaded.count { setLastError(L10n.message("Invalid card identifiers were ignored. The original index is preserved.")) }
            try CustomRecipePreviewCleanup.removeOrphans(index: fileURL, previews: previews)
            try ManagedReferenceStore.collectUnused(support: fileURL.deletingLastPathComponent())
        } catch { setLastError(L10n.errorMessage(error)) }
    }
    func recipes(in studioID: String) -> [SceneRecipe] { items.filter { $0.studio == studioID } }

    @discardableResult
    func save(_ recipe: SceneRecipe, removePreview: Bool = false) -> Bool {
        persist(recipe, previewData: nil, updatePreview: removePreview)
    }

    /// Admission is synchronous so quit/close sees the save before its task starts.
    /// Cancelling the returned task prevents the preview transaction from committing.
    func save(_ recipe: SceneRecipe, previewFrom: URL?, removePreview: Bool = false) -> Task<Bool, Never> {
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { setLastError(L10n.errorMessage(error)); return Task { false } }
        pendingPreviewSaves += 1
        return Task { @MainActor in
            defer { pendingPreviewSaves -= 1; operation.finish() }
            do {
                let data: Data?
                if let previewFrom { data = try await Self.previewData(from: previewFrom) }
                else { data = nil }
                try Task.checkCancellation()
                return persist(recipe, previewData: data, updatePreview: previewFrom != nil || removePreview)
            } catch { setLastError(L10n.errorMessage(error)); return false }
        }
    }

    private func persist(_ recipe: SceneRecipe, previewData: Data?, updatePreview: Bool) -> Bool {
        do {
            let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
            let support = fileURL.deletingLastPathComponent()
            let referenceLock = try ManagedReferenceStore.lease(support: support)
            defer { referenceLock.unlock() }
            var committed = false
            defer { if !committed { try? ManagedReferenceStore.collectUnused(support: support, locked: true) } }
            let recipe = try prepareReferences(recipe, support: support)
            guard Self.isCustom(recipe.id), StoredPath.isComponent(recipe.studio) else { throw StoredJSON.Failure.invalidRecord }
            try recipe.validateRegion()
            items = try StoredJSON.mutate(at: fileURL, fallback: [SceneRecipe](), allowedSidecarRoots: [previews], checkpoint: checkpoint) { records in
                guard records.allSatisfy({ Self.isCustom($0.id) && StoredPath.isComponent($0.studio) }) else {
                    throw StoredJSON.Failure.invalidRecord
                }
                if let index = records.firstIndex(where: { $0.id == recipe.id }) { records[index] = recipe }
                else { records.append(recipe) }
                if updatePreview {
                    return [.init(url: try previewURL(recipe.id), data: previewData)]
                }
                return []
            }
            committed = true
            try ManagedReferenceStore.collectUnused(support: support, locked: true)
            if updatePreview { previewStamp += 1 }
            lastError = nil; return true
        } catch { reload(); setLastError(L10n.errorMessage(error)); return false }
    }
    /// Mirror a Gallery deletion's card cleanup in memory, also while its disk cleanup is pending.
    func forgetGenerations(ids: Set<UUID>, names: Set<String>) {
        let detached = items.map { try? CustomRecipePreviewCleanup.detaching($0, ids: ids, names: names) }
        if detached.contains(where: { $0 != nil }) { items = zip(items, detached).map { $1 ?? $0 } }
    }
    @discardableResult func remove(_ id: String) -> Bool { removeMany([id]) }
    @discardableResult func removeMany(_ ids: [String]) -> Bool {
        var removedReferences = Set<String>()
        // A drag can retain a private file URL even when Generate has never loaded this card.
        // Clear only the deleted card and assets with no remaining owner, including after
        // the catch path recovers an already-committed sidecar transaction.
        defer {
            var tokens = ids.filter(Self.isCustom)
            for id in removedReferences {
                if let file = try? ManagedReferenceStore.url(for: id, support: fileURL.deletingLastPathComponent()),
                   !FileManager.default.fileExists(atPath: file.path) { tokens += [id, file.lastPathComponent, file.path] }
            }
            GenerationPrivacy.clearPasteboards(containing: tokens)
        }
        do {
            let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
            guard ids.allSatisfy(Self.isCustom) else { throw StoredJSON.Failure.invalidRecord }
            let support = fileURL.deletingLastPathComponent()
            // Migration replicas are application data too. Settle an interrupted copy
            // before changing its inventory, exactly as Gallery deletion does.
            let application = fileURL.standardizedFileURL == AppPaths.customRecipesIndex.standardizedFileURL
            if application {
                try DataMigration.recoverBeforeGenerationDeletion(source: AppPaths.legacySupport, destination: support) { stage in
                    try MigrationValidation.prepare(stage, source: AppPaths.legacySupport, destination: support)
                }
            }
            let lifecycle = application ? try DataMigration.lifecycleLease(for: support) : nil
            defer { lifecycle?.unlock() }
            if application { try removeRetainedCards(Set(ids), support: support) }
            let referenceLock = try ManagedReferenceStore.lease(support: support)
            defer { referenceLock.unlock() }
            try AppLog.shared.removeLines(containing: ids, additionalLogFiles: [AppPaths.legacyLogFile], exactIdentities: true)
            let deleting = Set(ids)
            items = try StoredJSON.mutate(at: fileURL, fallback: [SceneRecipe](), allowedSidecarRoots: [previews], checkpoint: checkpoint) { records in
                let victims = records.filter { deleting.contains($0.id) }
                for victim in victims {
                    removedReferences.formUnion(victim.managedReferenceIDs ?? [])
                    removedReferences.formUnion(victim.archivedGeneration?.managedReferenceIDs ?? [])
                }
                records.removeAll { deleting.contains($0.id) }
                return try victims.map { .init(url: try previewURL($0.id), data: nil) }
            }
            try ManagedReferenceStore.collectUnused(support: support, locked: true)
            previewStamp += 1; lastError = nil; return true
        } catch { reload(); setLastError(L10n.errorMessage(error)); return false }
    }

    /// Remove replicas first. If any replica fails, the current card remains visible so
    /// Retry still has its identity; no separate privacy-sensitive deletion ledger is needed.
    private func removeRetainedCards(_ ids: Set<String>, support: URL) throws {
        let fm = FileManager.default
        let roots = [AppPaths.legacySupport] + (try DataMigration.retainedLibraryRoots(for: support))
        for root in roots where fm.fileExists(atPath: root.path) {
            guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw StoredJSON.Failure.invalidRecord
            }
            let index = try StoredPath.child("custom-recipes.json", in: root)
            let previews = try StoredPath.child("CustomRecipePreviews", in: root)
            let lock = try ManagedReferenceStore.lease(support: root); defer { lock.unlock() }
            if fm.fileExists(atPath: index.path) {
                _ = try StoredJSON.mutate(at: index, fallback: [SceneRecipe](), allowedSidecarRoots: [previews]) { records in
                    let victims = records.filter { ids.contains($0.id) }
                    records.removeAll { ids.contains($0.id) }
                    return try victims.map { .init(url: try StoredPath.child($0.id + ".jpg", in: previews), data: nil) }
                }
            }
            try GenerationMigrationPrivacy.removeGenerations(in: root, tokens: Array(ids), all: false)
            try ManagedReferenceStore.collectUnused(support: root, locked: true)
        }
    }

    /// Archive older Gallery receipts while their external files still exist. Decode with
    /// the original import pipeline and require their recorded hashes before retaining them.
    private func prepareReferences(_ recipe: SceneRecipe, support: URL) throws -> SceneRecipe {
        var result = recipe
        var ids = recipe.managedReferenceIDs ?? recipe.archivedGeneration?.managedReferenceIDs ?? []
        if let explicit = recipe.managedReferenceIDs, let archived = recipe.archivedGeneration?.managedReferenceIDs,
           explicit != archived { throw StoredJSON.Failure.invalidRecord }
        if ids.isEmpty, let archived = recipe.archivedGeneration, archived.replay?.localEdit == nil {
            let paths = archived.referenceImagePaths ?? archived.referenceImagePath.map { [$0] } ?? []
            let expected = archived.referenceImagePixelHashes ?? archived.replay?.referencePixelHashes ?? []
            if !paths.isEmpty {
                let images = try paths.map { path in
                    let url = URL(fileURLWithPath: path)
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard let image = ReferenceImageLoader.load(url) else { throw CocoaError(.fileReadCorruptFile) }
                    return image
                }
                ids = try ManagedReferenceStore.store(images: images, expectedHashes: expected, support: support, locked: true)
            } else if (archived.replay?.referenceCount ?? 0) > 0 {
                throw CocoaError(.fileReadNoSuchFile)
            }
        }
        guard ids.count <= 4 else { throw StoredJSON.Failure.invalidRecord }
        if let replay = recipe.archivedGeneration?.replay, replay.localEdit == nil {
            guard replay.referenceCount == ids.count, replay.referencePixelHashes == ids else {
                throw StoredJSON.Failure.invalidRecord
            }
        }
        for id in ids { _ = try ManagedReferenceStore.load(id, support: support) }
        if !ids.isEmpty {
            result.managedReferenceIDs = ids
            result.archivedGeneration?.managedReferenceIDs = ids
            result.archivedGeneration?.referenceImagePath = nil
            result.archivedGeneration?.referenceImagePaths = try ids.map { try ManagedReferenceStore.url(for: $0, support: support).path }
            result.archivedGeneration?.referenceImagePixelHashes = ids
        }
        return result
    }

    private func previewURL(_ id: String) throws -> URL {
        guard Self.isCustom(id) else { throw StoredPath.Failure.invalidName }
        return try StoredPath.child("\(id).jpg", in: previews)
    }
    nonisolated private static func previewData(_ image: CGImage) throws -> Data {
        let scale = min(1.0, 320.0 / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let scaled = context.makeImage(), let output = CGImageDestinationCreateWithData(data,
            UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(output, scaled, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        return data as Data
    }
    /// Decode only a bounded, orientation-correct thumbnail away from the main actor.
    nonisolated static func previewData(from url: URL) async throws -> Data {
        let decode = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            return try autoreleasepool {
                guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
                      let source = CGImageSourceCreateWithURL(url as CFURL,
                        [kCGImageSourceShouldCache: false] as CFDictionary),
                      CGImageSourceGetStatus(source) == .statusComplete,
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 320,
                        kCGImageSourceShouldCacheImmediately: true
                      ] as CFDictionary),
                      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try Task.checkCancellation()
                return try previewData(image)
            }
        }
        return try await withTaskCancellationHandler {
            let data = try await decode.value
            try Task.checkCancellation()
            return data
        } onCancel: { decode.cancel() }
    }
    private func setPreview(_ data: Data?, for id: String) throws {
        let destination = try previewURL(id)
        items = try StoredJSON.mutate(at: fileURL, fallback: [SceneRecipe](), allowedSidecarRoots: [previews], checkpoint: checkpoint) { _ in
            [.init(url: destination, data: data)]
        }
        previewStamp += 1
    }
    static func removePreview(for id: String) throws { try shared.setPreview(nil, for: id) }

    static func latestGalleryImageURL() -> URL? {
        guard let data = try? Data(contentsOf: AppPaths.generationsIndex),
              let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let newest = records.max { (($0["createdAt"] as? Double) ?? 0) < (($1["createdAt"] as? Double) ?? 0) }
        guard let name = newest?["imageFileName"] as? String,
              let url = try? StoredPath.child(name, in: AppPaths.images),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }
}
