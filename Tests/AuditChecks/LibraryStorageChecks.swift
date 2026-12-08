import Foundation
import AppKit

extension PrivacyDeletionChecks {
    /// Repair, residue, quit and clipboard regressions for the Gallery storage.
    /// Production stores and view models only; every payload is synthetic and no model runs.
    @MainActor static func libraryStorage(_ action: String, root: URL) async throws {
        AppPaths.bootstrap()
        switch action {
        case "libraryRepairQuarantine": try await repairQuarantine(root: root)
        case "libraryReferenceStrays": try await referenceStrays(root: root)
        case "libraryDeleteDuringQuit": try await deleteDuringQuit(root: root)
        case "libraryLargeClipboard": try await largeClipboard()
        case "libraryClearCacheFailure": try await clearCacheFailure()
        case "libraryCardCatalogUntouched": try await cardCatalogUntouched()
        case "libraryGalleryDeleteAtQuit": try await deleteAdmittedBeforeQuit(root: root, canvas: false)
        case "libraryCanvasDeleteAtQuit": try await deleteAdmittedBeforeQuit(root: root, canvas: true)
        default: fatalError("Unknown library storage case")
        }
        print("PASS: \(action) — production storage paths, isolated filesystem and memory assertions")
    }

    /// One Repair run that both prunes a dead record and quarantines a PNG without a recipe.
    /// The quarantined file, its sibling and a retained-library copy are the user's files.
    @MainActor private static func repairQuarantine(root: URL) async throws {
        let store = GenerationStore()
        let pruned = try await store.save(image: image(0.9), request: request("SyntheticPrunedRecordPrompt", seed: 5_120_448_391_726_014),
                                          seed: 5_120_448_391_726_014)
        let survivor = try await store.save(image: image(0.3), request: request("SyntheticRepairSurvivorPrompt", seed: 6_381_220_917_445_302),
                                            seed: 6_381_220_917_445_302)
        // The pruned record's own PNG went away in Finder; an older quarantine copy of it remains.
        let prunedBytes = try Data(contentsOf: pruned.imageURL)
        try fm.removeItem(at: pruned.imageURL)
        let staleQuarantine = AppPaths.images.appendingPathComponent("Quarantine/\(UUID().uuidString)-" + pruned.imageFileName)
        try write(prunedBytes, to: staleQuarantine)
        let strayBytes = try ImageSaver.pngData(image(0.55))
        let sibling = AppPaths.images.appendingPathComponent("SyntheticHolidayPhoto_x2.png")
        let siblingBytes = try ImageSaver.pngData(image(0.45))
        let legacyCopy = AppPaths.legacySupport.appendingPathComponent("Images/SyntheticHolidayPhoto.png")
        try write(strayBytes, to: AppPaths.images.appendingPathComponent("SyntheticHolidayPhoto.png"))
        try write(siblingBytes, to: sibling)
        try write(strayBytes, to: legacyCopy)

        let result = try await store.repairLibraryWithReceipt()
        try require(result.pruned == 1 && result.quarantined == 1 && result.adopted == 0,
                    "Repair fixture did not prune one record and quarantine one stray in the same run")
        let quarantine = try fm.contentsOfDirectory(at: AppPaths.images.appendingPathComponent("Quarantine"), includingPropertiesForKeys: nil)
        let moved = quarantine.filter { $0.lastPathComponent.hasSuffix("-SyntheticHolidayPhoto.png") }
        try require(moved.count == 1, "Repair deleted the file it reported as moved to Quarantine")
        try require(try Data(contentsOf: moved[0]) == strayBytes, "Repair changed the quarantined file")
        try require(fm.fileExists(atPath: sibling.path) && (try Data(contentsOf: sibling)) == siblingBytes,
                    "Repair deleted a sibling of the quarantined file")
        try require(fm.fileExists(atPath: legacyCopy.path) && (try Data(contentsOf: legacyCopy)) == strayBytes,
                    "Repair deleted a retained-library copy of the quarantined file")
        // Privacy still applies to the record that was really removed.
        try require(!fm.fileExists(atPath: staleQuarantine.path), "The pruned record's quarantined copy survived")
        let live = await store.all()
        try require(live.map(\.id) == [survivor.id], "Repair changed the surviving record")
        try scan(root, absent: [pruned])
    }

    /// Finder metadata or an interrupted atomic write in the private References folder.
    @MainActor private static func referenceStrays(root: URL) async throws {
        let store = GenerationStore()
        let gallery = GalleryViewModel(store: store)
        let first = try await store.save(image: image(0.9), request: request("SyntheticReferenceStrayPrompt", seed: 3_918_220_416_337_705),
                                         seed: 3_918_220_416_337_705)
        _ = try await store.save(image: image(0.3), request: request("SyntheticReferenceStraySurvivor", seed: 2_604_118_975_310_442),
                                 seed: 2_604_118_975_310_442)
        let finder = AppPaths.managedReferences.appendingPathComponent(".DS_Store")
        let interrupted = AppPaths.managedReferences.appendingPathComponent(".dat.nosync51c2.Qx81Za")
        try write(Data(first.imageFileName.utf8), to: finder)
        try write(Data(first.prompt.utf8), to: interrupted)
        gallery.reload(); await gallery.fixtureWaitForReload()
        try require(gallery.errorMessage == nil, "A stray file in References broke reading the gallery")
        gallery.delete(first); await gallery.fixtureWaitForReload()
        try require(gallery.errorMessage == nil, "A stray file in References broke Gallery deletion")
        try require(!fm.fileExists(atPath: finder.path) && !fm.fileExists(atPath: interrupted.path), "References residue survived cleanup")
        let transactions = AppPaths.images.appendingPathComponent(".gallery-transactions")
        try require(!fm.fileExists(atPath: transactions.path) || (try fm.contentsOfDirectory(atPath: transactions.path)).isEmpty,
                    "A deletion journal was left behind")
        _ = try await store.save(image: image(0.6), request: request("SyntheticReferenceStrayLater", seed: 1_734_660_258_911_403),
                                 seed: 1_734_660_258_911_403)
        try require(await store.all().count == 2, "A later render could not be saved")
        try scan(root, absent: [first])
    }

    /// Quit closes admission while an admitted deletion is between its index commit and cleanup.
    @MainActor private static func deleteDuringQuit(root: URL) async throws {
        let store = GenerationStore(checkpoint: { point in
            if point == "before-cleanup" { AppOperationGate.shared.beginShutdown() }
        })
        let gallery = GalleryViewModel(store: store)
        let first = try await store.save(image: image(0.9), request: request("SyntheticQuitDeletionPrompt", seed: 6_640_918_273_354_101),
                                         seed: 6_640_918_273_354_101)
        let second = try await store.save(image: image(0.3), request: request("SyntheticQuitDeletionSurvivor", seed: 5_517_203_884_629_014),
                                          seed: 5_517_203_884_629_014)
        AppLog.fixtureLegacyInfo("old prompt " + first.prompt)
        gallery.reload(); await gallery.fixtureWaitForReload()
        gallery.delete(first); await gallery.fixtureWaitForReload()
        try require(gallery.errorMessage == nil, "Quit stopped an admitted deletion before its privacy cleanup")
        if let unrelated = try? AppOperationGate.shared.beginOperation() {
            unrelated.finish()
            try require(false, "Shutdown admitted new work")
        }
        try require(AppOperationGate.shared.isDrained, "The deletion did not drain for quit")
        let transactions = AppPaths.images.appendingPathComponent(".gallery-transactions")
        try require(!fm.fileExists(atPath: transactions.path) || (try fm.contentsOfDirectory(atPath: transactions.path)).isEmpty,
                    "Quit left the deleted image and index in a journal until the next launch")
        try require(fm.fileExists(atPath: second.imageURL.path), "Survivor image removed")
        try scan(root, absent: [first])
    }

    /// Clipboard scrubbing requests only representations that can hold the app's own copies.
    /// Another app's rich and pixel representations are provided lazily here; none may be read.
    @MainActor private static func largeClipboard() async throws {
        let store = GenerationStore()
        let first = try await store.save(image: image(0.9), request: request("SyntheticLargeClipboardPrompt", seed: 4_402_913_557_018_266),
                                         seed: 4_402_913_557_018_266)
        let tokens = GenerationPrivacy.tokens(for: [first])
        let board = GenerationPrivacy.pasteboard, drag = GenerationPrivacy.dragPasteboard
        defer { board.clearContents(); drag.clearContents() }
        let large = Data(repeating: 0x41, count: 16 << 20)
        let document = NSPasteboard.PasteboardType("com.example.synthetic-document")
        let foreign = LazyRepresentations([.tiff: large, .pdf: large, .html: large, .rtf: large, document: large,
                                           .string: Data("Unrelated note".utf8)])
        board.clearContents(); board.writeObjects([foreign.item()])
        // The app's own drag of the deleted result: its file URL and its PNG.
        let dragged = LazyRepresentations([.fileURL: Data(first.imageURL.absoluteString.utf8),
                                           .png: try Data(contentsOf: first.imageURL), .tiff: large])
        drag.clearContents(); drag.writeObjects([dragged.item()])
        // One deletion scrubs twice (Gallery, then Generate).
        GenerationPrivacy.clearPasteboards(containing: tokens)
        GenerationPrivacy.clearPasteboards(containing: tokens)
        try require(Set(foreign.requests).isSubset(of: ["public.utf8-plain-text"]),
                    "Clipboard scrubbing read another app's representations: \(foreign.requests)")
        try require(Set(dragged.requests).isSubset(of: ["public.file-url", "public.png"]),
                    "Clipboard scrubbing read a representation the app never writes: \(dragged.requests)")
        try require(board.string(forType: .string) == "Unrelated note", "An unrelated clipboard was cleared")
        try require(drag.pasteboardItems?.isEmpty != false, "The app's drag of the deleted image stayed on the drag pasteboard")
        // A dragged image without a file URL still carries the recipe in its PNG text chunk.
        let image = LazyRepresentations([.png: try Data(contentsOf: first.imageURL), .tiff: large])
        drag.clearContents(); drag.writeObjects([image.item()])
        GenerationPrivacy.clearPasteboards(containing: tokens)
        try require(drag.pasteboardItems?.isEmpty != false && image.requests == ["public.png"],
                    "A PNG carrying the deleted recipe stayed on the drag pasteboard or its pixels were read twice")
        board.clearContents()
        board.setString(String(repeating: "x", count: 300_000) + " " + first.prompt, forType: .string)
        GenerationPrivacy.clearPasteboards(containing: tokens)
        try require(board.string(forType: .string) == nil, "Copied text containing the deleted prompt stayed on the clipboard")
    }

    /// Every Gallery reload checks for orphan card previews; with none it must not rewrite the
    /// card catalog under its lock (a concurrent card save would then fail as busy).
    @MainActor private static func cardCatalogUntouched() async throws {
        let cards = CustomRecipeStore()
        let card = SceneRecipe(id: CustomRecipeStore.newID(), studio: "custom.storage-review", title: "Synthetic card",
            subjectExample: "Synthetic catalog card", chipIDs: [], note: "", badge: .green, featured: false)
        try require(cards.save(card), "Fixture card save failed")
        let index = AppPaths.customRecipesIndex
        func fileNumber() throws -> Int { (try fm.attributesOfItem(atPath: index.path)[.systemFileNumber] as? NSNumber)?.intValue ?? -1 }
        let before = try fileNumber()
        let store = GenerationStore()
        _ = await store.all()
        try require(await store.lastError == nil, "Gallery reload reported a cleanup error")
        try require(try fileNumber() == before, "A Gallery reload rewrote the card catalog although nothing changed")
        let orphan = AppPaths.customRecipePreviews.appendingPathComponent("custom.rcp.abandoned-draft.jpg")
        try write(Data("SyntheticAbandonedPreview".utf8), to: orphan)
        _ = await store.all()
        try require(!fm.fileExists(atPath: orphan.path), "An orphan card preview survived the Gallery reload")
        try require(CustomRecipeStore().items.map(\.id) == [card.id], "Orphan cleanup changed the card catalog")
    }

    /// Quit begins after the UI admitted a deletion but before its task reaches the store.
    @MainActor private static func deleteAdmittedBeforeQuit(root: URL, canvas: Bool) async throws {
        let store = GenerationStore()
        let gallery = GalleryViewModel(store: store)
        let generate = GenerateViewModel(engine: FluxEngine(), store: store, loraStore: LoRAStore(), sessionStats: SessionStats())
        gallery.onGenerationsDeleted = { generate.forgetGenerations($0, receipt: $1) }
        generate.onGenerationsDeleted = { gallery.forgetGenerations($0, receipt: $1) }
        let first = try await store.save(image: image(0.9), request: request("SyntheticAdmittedQuitPrompt", seed: 7_702_318_445_190_663),
                                         seed: 7_702_318_445_190_663)
        let second = try await store.save(image: image(0.3), request: request("SyntheticAdmittedQuitSurvivor", seed: 6_118_032_574_429_805),
                                          seed: 6_118_032_574_429_805)
        gallery.reload(); await gallery.fixtureWaitForReload()
        if canvas {
            generate.lastSavedGenID = first.id; generate.lastSavedURL = first.imageURL; generate.lastSeed = first.seed
            generate.deleteLastResult()
        } else {
            gallery.delete(first)
        }
        try require(GenerationPrivacy.isDeleting, "Fixture: the deletion was not admitted")
        // Same main-actor turn: the deletion task has not reached the store yet.
        AppOperationGate.shared.beginShutdown()
        if canvas { try await wait { !GenerationPrivacy.isDeleting } } else { await gallery.fixtureWaitForReload() }
        try require(gallery.errorMessage == nil && generate.errorMessage == nil, "Quit refused a deletion the user had confirmed")
        let index = try Data(contentsOf: AppPaths.generationsIndex)
        try require(index.range(of: Data(first.id.uuidString.utf8)) == nil && !fm.fileExists(atPath: first.imageURL.path),
                    "The deleted image stayed in the Gallery after Quit")
        try require(fm.fileExists(atPath: second.imageURL.path), "Survivor image removed")
        try require(AppOperationGate.shared.isDrained, "The deletion did not drain for quit")
        try scan(root, absent: [first])
    }

    /// A failed Clear cache must not be logged as a cleared cache.
    @MainActor private static func clearCacheFailure() async throws {
        let system = SystemViewModel(engine: FluxEngine(), telemetry: TelemetryService(), store: GenerationStore())
        let locked = AppPaths.caches.appendingPathComponent("derived/locked", isDirectory: true)
        try write(Data("SyntheticCacheEntry".utf8), to: locked.appendingPathComponent("entry.bin"))
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        system.clearCaches()
        try await wait { system.lastAction?.text != "Clearing cache…" }
        try require(system.lastAction?.isError == true, "Fixture: the injected cache failure was not reported")
        try require(!AppLog.shared.recent().contains { $0.contains("Cache cleared") },
                    "The log says the cache was cleared after a failed clear")
    }
}

/// Lazily provided pasteboard representations that record which types were requested.
final class LazyRepresentations: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let values: [NSPasteboard.PasteboardType: Data]
    private var requested: [String] = []
    init(_ values: [NSPasteboard.PasteboardType: Data]) { self.values = values }
    var requests: [String] { lock.lock(); defer { lock.unlock() }; return requested }
    func item() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: Array(values.keys))
        return item
    }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.lock(); requested.append(type.rawValue); lock.unlock()
        item.setData(values[type] ?? Data(), forType: type)
    }
}
