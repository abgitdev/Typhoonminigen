import Foundation
import AppKit
import CoreGraphics

extension PrivacyDeletionChecks {
    /// Exercise the real save/delete/remix paths with private decoded reference pixels.
    /// No model is loaded. The full fixture is independently scanned after its last owner is removed.
    @MainActor static func referenceRecipePrivacy(_ action: String, root: URL) async throws {
        AppPaths.bootstrap()
        let store = GenerationStore()
        let cards = CustomRecipeStore()
        let engine = FluxEngine()
        let generate = GenerateViewModel(engine: engine, store: store, loraStore: LoRAStore(), sessionStats: SessionStats())
        let gallery = GalleryViewModel(store: store)
        gallery.onGenerationsDeleted = { generate.forgetGenerations($0, receipt: $1) }
        let originalName = "SyntheticPrivateReferenceOriginal.jpg"
        let originals = root.appendingPathComponent("FixtureOriginals")
        let original = originals.appendingPathComponent(originalName)
        guard let portrait = Bundle.module.url(forResource: "rcp.portrait.rembrandt", withExtension: "jpg",
                                               subdirectory: "ScenePreviews") else { throw CocoaError(.fileNoSuchFile) }
        try write(Data(contentsOf: portrait), to: original)
        guard let reference = ReferenceImageLoader.load(original) else { throw CocoaError(.fileReadCorruptFile) }
        let hash = try FileDigest.pixels(reference)
        var req = request("SyntheticReferenceRecipePrompt", seed: 7_383_491_516_112_791)
        req.width = 512; req.height = 640; req.quality = QualityPreset.better.rawValue
        req.quant = ModelTier.klein4B.quantConfig(for: .better)
        req.referenceImagePaths = [original.path]
        let replay = GenerationReplay(rawPrompt: req.prompt, effectivePrompt: req.prompt, enhanceRequested: false,
            modelSelection: nil, loras: [], referenceCount: 1, referencePixelHashes: [hash])
        if action == "managedReferenceSaveFailure" || action == "managedReferenceCardSaveFailure" {
            let fault = ReferenceSaveFault()
            if action == "managedReferenceSaveFailure" {
                let failing = GenerationStore(checkpoint: { try fault.check($0) })
                var failed = false
                do {
                    _ = try await failing.save(image: image(0.83), request: req, seed: req.seed!, replay: replay,
                                               referenceImages: [reference])
                } catch { failed = true }
                let remaining = await store.all()
                try require(failed && remaining.isEmpty, "Failed Gallery save committed a recipe")
            } else {
                var legacy = Generation(prompt: req.prompt, seed: req.seed!, modelTier: req.tier.rawValue,
                    steps: req.steps, guidance: req.guidance, quality: req.quality, width: req.width, height: req.height,
                    imageFileName: "fixture-legacy-source.png", referenceImagePaths: [original.path])
                legacy.replay = replay
                var card = SceneRecipe(id: "custom.rcp.failed-reference-privacy", studio: "custom.reference-privacy",
                    title: "Failed archive", subjectExample: req.prompt, chipIDs: [], note: "", badge: .green,
                    featured: false, tier: .klein4B, steps: req.steps, quality: .better,
                    aspectW: req.width, aspectH: req.height, seed: req.seed)
                card.archivedGeneration = legacy
                let failing = CustomRecipeStore(checkpoint: { try fault.check($0) })
                try require(!failing.save(card), "Fault-injected card save unexpectedly succeeded")
                try require(CustomRecipeStore().items.isEmpty, "Failed card save committed an archive")
            }
            try require(fault.reached, "Save failed before the intended persistence fault boundary")
            try fm.removeItem(at: original)
            try require(!fm.fileExists(atPath: ManagedReferenceStore.url(for: hash).path),
                        "Failed save retained an unowned managed reference")
            try scan(root, absent: [], extraText: [hash, originalName, req.prompt])
            try requireNoReferenceCopy(root: root, bytes: ImageSaver.pngData(reference))
            print("PASS: \(action) — real pre-index failure leaves no private reference orphan")
            return
        }
        let first = try await store.save(image: image(0.83), request: req, seed: req.seed!, replay: replay,
                                         referenceImages: [reference])
        try require(first.managedReferenceIDs == [hash], "Saved reference is not content addressed by its decoded pixels")
        let owned = try ManagedReferenceStore.url(for: hash)
        let ownedBytes = try Data(contentsOf: owned)
        try require(!ownedBytes.isEmpty && owned.deletingLastPathComponent().lastPathComponent == "References",
                    "Managed reference was not saved in private application storage")
        try require(first.referenceImagePaths == [owned.path], "Saved generation retained original reference path")
        try require(!String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains(originalName),
                    "Saved generation leaked original reference filename")
        // Rename and then remove the original before restoring. Only the managed pixels can succeed.
        let moved = originals.appendingPathComponent("SyntheticMovedReference.png")
        try fm.moveItem(at: original, to: moved)
        try fm.removeItem(at: moved)
        await generate.applyRecipe(first)
        try await wait { generate.pendingReferenceCount == 0 }
        try require(generate.references.count == 1, "Remix did not restore the managed reference after original removal")
        try require(try FileDigest.pixels(generate.references[0].image) == hash, "Remix changed the reference pixels")
        try require(generate.seedText == String(first.seed) && generate.prompt == first.prompt,
                    "Remix did not restore the saved prompt and seed")

        generate.addTaskToQueue()
        try require(generate.queue.count == 1, "Restored Gallery form cannot queue")
        try assertReferenceRequest(generate.queue.removeFirst(), generation: first, hash: hash)

        var victims = [first]
        if action == "managedReferenceGallery" {
            let second = try await store.save(image: image(0.21), request: req, seed: req.seed!, replay: replay,
                                               referenceImages: [reference])
            victims.append(second)
            try require(second.managedReferenceIDs == [hash], "Identical references received different content IDs")
            let files = try fm.contentsOfDirectory(at: owned.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "png" }
            try require(files.count == 1, "Shared reference was copied more than once")
            _ = try await store.deleteManyWithReceipt([first.id])
            let survivor = await store.all()
            try require(survivor.count == 1 && survivor[0].managedReferenceIDs == [hash], "Deleting one owner damaged the surviving recipe")
            try require(try Data(contentsOf: owned) == ownedBytes, "Deleting one owner removed or altered shared reference")
            await generate.applyRecipe(survivor[0])
            try await wait { generate.pendingReferenceCount == 0 }
            try require(generate.references.count == 1, "The surviving shared-reference recipe no longer restores")
            _ = try await store.deleteManyWithReceipt([second.id])
        } else {
            var card = SceneRecipe(id: "custom.rcp.reference-privacy", studio: "custom.reference-privacy",
                title: "Synthetic archive", subjectExample: first.prompt, chipIDs: [], note: "", badge: .green,
                featured: false, tier: .klein4B, steps: first.steps, quality: .better,
                aspectW: first.width, aspectH: first.height, seed: first.seed)
            card.managedReferenceIDs = first.managedReferenceIDs
            card.archivedGeneration = first
            try require(cards.save(card), "Reference archive card save failed")
            let restored = CustomRecipeStore().items.first { $0.id == card.id }
            try require(restored?.managedReferenceIDs == [hash] && restored?.archivedGeneration?.seed == first.seed,
                        "Reference archive card did not persist the complete generation")
            // Corrupt recipe identity must not silently queue different conditioning pixels.
            var changedIdentity = card
            changedIdentity.archivedGeneration?.replay?.referencePixelHashes = [String(repeating: "0", count: 64)]
            try require(generate.enqueueScene(changedIdentity) == 0 && generate.queue.isEmpty && generate.errorMessage != nil,
                        "Archive quick-add accepted reference identity inconsistent with the receipt")
            try require(!cards.save(changedIdentity), "Card save accepted a mismatched reference hash")
            var changedCount = card
            changedCount.archivedGeneration?.replay?.referenceCount = 2
            try require(!cards.save(changedCount), "Card save accepted an incomplete reference receipt")
            try require(CustomRecipeStore().items.first { $0.id == card.id }?.archivedGeneration == card.archivedGeneration,
                        "Rejected card update damaged the previously saved archive")
            // Both calls run synchronously on MainActor before the deferred archive task can execute.
            try require(generate.loadScene(card), "Archive race fixture could not start")
            let ordinary = SceneRecipe(id: "fixture.ordinary", studio: "fixture.ordinary", title: "Ordinary",
                subjectExample: "Synthetic independent ordinary prompt", chipIDs: [], note: "", badge: .green,
                featured: false, tier: .klein4B, steps: 4, quality: .better, aspectW: 512, aspectH: 640, seed: 113)
            try require(generate.loadScene(ordinary), "Ordinary recipe could not supersede archive")
            await Task.yield(); await Task.yield()
            try require(generate.prompt == ordinary.subjectExample && generate.references.isEmpty,
                        "Stale archive load overwrote the newer ordinary recipe")
            var replicaRoots: [URL] = []
            if action == "managedReferenceCardReplicas" {
                let unrelated = SceneRecipe(id: "custom.rcp.unrelated-archive", studio: "custom.reference-privacy",
                    title: "Unrelated archive", subjectExample: "Independent surviving card prompt", chipIDs: [],
                    note: "", badge: .green, featured: false)
                try require(cards.save(unrelated), "Unrelated card fixture save failed")
                replicaRoots = [AppPaths.legacySupport,
                                AppPaths.appSupport.appendingPathExtension("archive-" + UUID().uuidString),
                                AppPaths.appSupport.appendingPathExtension("staging-" + UUID().uuidString)]
                for replica in replicaRoots { try fm.copyItem(at: AppPaths.appSupport, to: replica) }
            }
            if action == "managedReferenceRemoveAllData" {
                let system = SystemViewModel(engine: engine, telemetry: TelemetryService(), store: store)
                var finished = false
                system.onModelStateChange = { finished = true }
                system.onAllDataRemoved = { generate.forgetAllGenerationData(); gallery.forgetAllGenerationData() }
                system.removeAllData()
                try await wait { finished }
                try require(system.lastAction?.isError == false, "Remove all data failed for managed reference recipes")
                try require(!fm.fileExists(atPath: AppPaths.appSupport.path), "Remove all data retained private reference storage")
            } else if action == "managedReferenceCardFirst" {
                let board = GenerationPrivacy.pasteboard
                board.clearContents(); board.setString(owned.path, forType: .string)
                try require(cards.remove(card.id), "Archive card deletion failed")
                try require(board.string(forType: .string) == owned.path,
                            "Deleting card cleared a shared reference still owned by Gallery")
                board.clearContents()
                try require(try Data(contentsOf: owned) == ownedBytes, "Deleting card removed reference still owned by Gallery")
                _ = try await store.deleteManyWithReceipt([first.id])
            } else {
                try require(CustomRecipeStore.shared.items.contains { $0.archivedGeneration?.id == first.id },
                            "Fixture: the shared card store did not load the archive card")
                let receipt = try await store.deleteManyWithReceipt([first.id])
                gallery.forgetGenerations([first], receipt: receipt)
                // The card stays as an independent copy, but nothing in it may
                // still point at the deleted Gallery item, on disk or in memory.
                let identity = [first.id.uuidString, first.id.uuidString.lowercased(), first.imageFileName,
                                String(first.imageFileName.split(separator: "_")[1]),
                                String(first.imageFileName.split(separator: "_")[1]).lowercased()].map { Data($0.utf8) }
                for support in [AppPaths.appSupport] + replicaRoots {
                    let stored = try Data(contentsOf: support.appendingPathComponent("custom-recipes.json"))
                    try require(!identity.contains { stored.range(of: $0) != nil },
                                "A card still holds the deleted Gallery item's id or file name on disk")
                }
                let memory = try JSONEncoder().encode(CustomRecipeStore.shared.items)
                try require(!identity.contains { memory.range(of: $0) != nil },
                            "A card still holds the deleted Gallery item's id or file name in memory")
                let remainingCard = CustomRecipeStore().items.first { $0.id == card.id }
                try require(remainingCard?.managedReferenceIDs == [hash], "Deleting Gallery owner damaged archive card")
                try require(remainingCard?.subjectExample == first.prompt && remainingCard?.archivedGeneration?.seed == first.seed
                            && remainingCard?.archivedGeneration?.prompt == first.prompt,
                            "Deleting Gallery owner removed the card's own prompt or seed")
                try require(cards.save(remainingCard!), "The detached archive card can no longer be edited and saved")
                try require(try Data(contentsOf: owned) == ownedBytes, "Deleting Gallery owner removed card's reference")
                guard let archive = remainingCard?.archivedGeneration else { throw CocoaError(.fileReadCorruptFile) }
                try require(generate.loadScene(remainingCard!), "Archive card could not enter the form")
                try require(!generate.canGenerate, "Archive load admitted generation before restoration completed")
                try await wait { generate.canGenerate }
                try require(generate.references.count == 1 && generate.seedText == String(first.seed),
                            "Archive card cannot restore reference and seed after Gallery deletion")
                try require(try FileDigest.pixels(generate.references[0].image) == hash, "Archive card changed reference pixels")
                try require(archive.managedReferenceIDs == [hash], "Archived generation lost managed input identity")
                generate.addTaskToQueue()
                try require(generate.queue.count == 1, "Loaded archive form cannot queue")
                try assertReferenceRequest(generate.queue.removeFirst(), generation: first, hash: hash)
                try require(generate.enqueueScene(remainingCard!) == 1, "Archive card quick-add did not queue")
                try assertReferenceRequest(generate.queue.removeFirst(), generation: first, hash: hash)
                // Visible slots can be cleared while the archived receipt remains in form state.
                // Last-owner deletion must also forget these hidden managed identities.
                generate.vlmAnswer = "Synthetic private archive description"
                generate.fixtureRecordDescriptionSource(owned)
                generate.clearReferences()
                try require(generate.references.isEmpty && !generate.prompt.isEmpty,
                            "Cleared-slot privacy fixture did not retain a loaded archive prompt")
                let board = GenerationPrivacy.pasteboard, drag = GenerationPrivacy.dragPasteboard
                board.clearContents(); board.setString(owned.path, forType: .string)
                drag.clearContents(); drag.setString(owned.absoluteString, forType: .fileURL)
                defer { board.clearContents(); drag.clearContents() }
                try require(cards.remove(card.id), "Last archive card deletion failed")
                generate.forgetDeletedReferenceAssets()
                try require(generate.prompt.isEmpty && generate.vlmAnswer == nil
                            && generate.draftCardFromCurrentState().archivedGeneration == nil,
                            "Deleted card retained hidden archive prompt/description metadata after references were cleared")
                try require(board.string(forType: .string) == nil && drag.string(forType: .fileURL) == nil,
                            "Last archive deletion retained private reference on copy/drag pasteboards")
                for replica in replicaRoots + (replicaRoots.isEmpty ? [] : [AppPaths.appSupport]) {
                    let remaining = try JSONDecoder().decode([SceneRecipe].self,
                        from: Data(contentsOf: replica.appendingPathComponent("custom-recipes.json")))
                    try require(remaining.map(\.id) == ["custom.rcp.unrelated-archive"],
                                "Replica card cleanup removed an unrelated card or retained the deleted card")
                }
            }
        }
        try require(!fm.fileExists(atPath: owned.path), "Last-owner deletion retained private reference copy")
        try scan(root, absent: victims, extraText: [hash, originalName, owned.lastPathComponent])
        try requireNoReferenceCopy(root: root, bytes: ownedBytes)
        print("PASS: \(action) — exact reference restore, deduplication, ownership and no residual copy/hash/name")
    }

    private final class ReferenceSaveFault: @unchecked Sendable {
        private let lock = NSLock()
        private var didReach = false
        var reached: Bool { lock.lock(); defer { lock.unlock() }; return didReach }
        func check(_ point: String) throws {
            guard point == "before-index-write" else { return }
            lock.lock(); didReach = true; lock.unlock()
            throw FixtureStop.interrupted
        }
    }

    /// Identity scans alone cannot detect an unnamed image copy.
    private static func requireNoReferenceCopy(root: URL, bytes: Data) throws {
        var failed = false
        guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, _ in failed = true; return false }) else { throw CocoaError(.fileReadUnknown) }
        for case let file as URL in entries where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            try require(try Data(contentsOf: file) != bytes, "Deleted reference pixels remain in an unnamed private copy")
        }
        try require(!failed, "Private reference copy hunt could not read the entire fixture")
    }
    @MainActor private static func assertReferenceRequest(_ item: GenerateViewModel.QueueItem,
                                                          generation: Generation, hash: String) throws {
        let req = item.request
        try require(req.prompt == generation.prompt && req.seed == generation.seed && req.tier == .klein4B,
                    "Archive queue changed prompt, seed or model")
        try require(req.width == generation.width && req.height == generation.height && req.steps == generation.steps,
                    "Archive queue changed exact saved dimensions or steps")
        try require(req.quality == generation.quality && !req.upsamplePrompt,
                    "Archive queue changed quality or enabled prompt enhancement")
        try require(item.referenceImages.count == 1 && req.referenceImagePaths?.count == 1,
                    "Archive queue discarded managed reference pixels or path")
        try require(try FileDigest.pixels(item.referenceImages[0]) == hash,
                    "Archive queue changed reference pixels")
    }
}
