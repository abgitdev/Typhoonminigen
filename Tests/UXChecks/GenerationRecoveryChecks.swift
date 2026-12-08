import Foundation
import CoreGraphics

@MainActor enum UXExportDestination { static var url: URL? }

final class FirstSaveRefusal: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    func checkpoint(_ phase: String) throws {
        guard phase == "before-index-write" else { return }
        lock.lock(); defer { lock.unlock() }
        if !refused { refused = true; throw CocoaError(.fileWriteNoPermission) }
    }
}

extension UXChecks {
    @MainActor static func checkGenerationRecovery(engine: FluxEngine, loras: LoRAStore, root: URL) async throws {
        func reference(_ component: ImportableComponent) -> ModelArtifactReference {
            ModelArtifactReference(ExternalModelStore.Record(component: component,
                source: root.appendingPathComponent("synthetic-model"), bookmark: nil,
                volumeID: nil, volumeRelativePath: nil, manifest: [], protectedPaths: []))
        }
        let selection = ModelBundleSelection(transformer: reference(.transformer4BBF16),
            encoder: reference(.qwen4B4bit), vae: reference(.vae))
        var first = GenerationRequest(prompt: "Synthetic first image", tier: .klein4B,
            quant: ModelTier.klein4B.quantConfig(for: .better), width: 512, height: 512,
            steps: 4, guidance: 1, seed: 1, modelSelection: selection)
        first.quality = QualityPreset.better.rawValue
        var second = first; second.prompt = "Synthetic second image"
        let directory = root.appendingPathComponent("generation-recovery")
        let fault = FirstSaveRefusal()
        let store = GenerationStore(locations: .init(index: directory.appendingPathComponent("index.json"),
            images: directory.appendingPathComponent("images"), thumbnails: directory.appendingPathComponent("thumbs")),
            checkpoint: fault.checkpoint)
        let vm = GenerateViewModel(engine: engine, store: store, loraStore: loras, sessionStats: SessionStats())
        try await checkLiveUI(vm: vm, engine: engine)
        vm.fixtureStartQueue([first, second])
        for _ in 0..<1000 where vm.queueRunning { try await Task.sleep(for: .milliseconds(10)) }
        let failedRecords = await store.all()
        try check(!vm.queueRunning && vm.queue.count == 2 && vm.resultImage != nil && failedRecords.isEmpty,
            "gallery refusal pauses queue and preserves completed unsaved frame and pending work")
        try check(vm.errorMessage != nil && vm.statusMessage == "Image created — not saved" && vm.lastSavedURL == nil,
            "paused queue retains honest unsaved status and no stale saved-file action")
        let export = root.appendingPathComponent("synthetic-rescued-frame.png")
        UXExportDestination.url = export
        defer { UXExportDestination.url = nil }
        vm.saveResultAs()
        let exported = ReferenceImageLoader.load(export)
        try check(exported != nil && vm.resultImage != nil &&
            (try FileDigest.pixels(exported!)) == (try FileDigest.pixels(vm.resultImage!)),
            "Save exports the retained unsaved frame through the production pixel fallback")
        vm.fixtureStartQueue([first, second])
        for _ in 0..<1000 where vm.queueRunning { try await Task.sleep(for: .milliseconds(10)) }
        let savedRecords = await store.all()
        try check(!vm.queueRunning && vm.queue.isEmpty && savedRecords.count == 2,
            "explicit retry resumes after storage becomes writable")

        // Region must retain the same completed frame and queue identities on save refusal.
        var region = first
        region.regionComposition = RegionComposition(canvasWidth: 512, canvasHeight: 512,
            regions: [RegionDescriptor(prompt: "Synthetic red cube", box: [0.1, 0.1, 0.8, 0.8])])
        try region.regionComposition!.validate()
        let regionDirectory = root.appendingPathComponent("region-recovery")
        let regionFault = FirstSaveRefusal()
        let regionStore = GenerationStore(locations: .init(index: regionDirectory.appendingPathComponent("index.json"),
            images: regionDirectory.appendingPathComponent("images"), thumbnails: regionDirectory.appendingPathComponent("thumbs")),
            checkpoint: regionFault.checkpoint)
        let regionVM = GenerateViewModel(engine: engine, store: regionStore, loraStore: loras, sessionStats: SessionStats())
        regionVM.fixtureStartQueue([region, second])
        let queuedIDs = regionVM.queue.map(\.id)
        for _ in 0..<1000 where regionVM.queueRunning { try await Task.sleep(for: .milliseconds(10)) }
        let regionFailedRecords = await regionStore.all()
        try check(!regionVM.queueRunning && regionVM.queue.map(\.id) == queuedIDs &&
            regionVM.resultImage?.width == 512 && regionVM.resultImage?.height == 512 && regionFailedRecords.isEmpty,
            "Region gallery refusal preserves completed 512-square frame, queue identities and pending work")
        try check(regionVM.errorMessage != nil && regionVM.statusMessage == "Image created — not saved" &&
            regionVM.lastSavedURL == nil && regionVM.lastSavedGenID == nil,
            "Region save refusal retains honest unsaved state")
        let regionExport = root.appendingPathComponent("synthetic-region-rescued.png")
        UXExportDestination.url = regionExport
        regionVM.saveResultAs()
        let regionExported = ReferenceImageLoader.load(regionExport)
        try check(regionExported != nil &&
            (try FileDigest.pixels(regionExported!)) == (try FileDigest.pixels(regionVM.resultImage!)),
            "Region Save exports exact retained pixels")
        regionVM.fixtureResumeQueue()
        for _ in 0..<1000 where regionVM.queueRunning { try await Task.sleep(for: .milliseconds(10)) }
        let regionSavedRecords = await regionStore.all()
        try check(!regionVM.queueRunning && regionVM.queue.isEmpty && regionSavedRecords.count == 2 &&
            regionSavedRecords.contains { $0.replay?.regionComposition == region.regionComposition },
            "Region Retry resumes retained queue and saves Region replay provenance")

        // A saved Region pins artifacts independently of the preferred-artifact selection.
        let pinnedSelection = try ModelsLibrary.selection(tier: .klein4B, quality: .better)
        let pinnedEncoder = try ModelsLibrary.resolveReference(pinnedSelection.encoder)
        let alternative = root.appendingPathComponent("synthetic-alternative-encoder")
        try ModelTensorFixtures.write(at: alternative, component: .qwen4B4bit)
        let alternativeRecord = try ExternalModelStore.shared.registerArtifact(.qwen4B4bit, source: alternative)
        try ExternalModelStore.shared.selectArtifact(alternativeRecord.id)
        let offlineAlternative = alternative.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: alternative, to: offlineAlternative)
        var savedRegion = regionSavedRecords.first { $0.regionComposition != nil }!
        savedRegion.modelSelection = pinnedSelection
        savedRegion.replay?.modelSelection = pinnedSelection
        let replayVM = GenerateViewModel(engine: engine, store: regionStore, loraStore: loras, sessionStats: SessionStats())
        await replayVM.applyRecipe(savedRegion)
        await replayVM.regionAvailability.task?.value
        try check(replayVM.regionScopeIssue == nil && replayVM.canGenerate,
            "Region replay admission uses available pinned artifacts despite offline preferred alternative")
        try FileManager.default.moveItem(at: offlineAlternative, to: alternative)
        let offlinePinned = pinnedEncoder.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: pinnedEncoder, to: offlinePinned)
        replayVM.refreshRegionAvailability()
        await replayVM.regionAvailability.task?.value
        try check(replayVM.regionScopeIssue != nil && !replayVM.canGenerate,
            "Region replay blocks unavailable pinned artifact despite ready preferred alternative")
        try FileManager.default.moveItem(at: offlinePinned, to: pinnedEncoder)
        try ExternalModelStore.shared.selectArtifact(pinnedSelection.encoder.id)

        let output = try await UXGenerationEngine.generate(first, onDownload: { _, _ in },
            onStep: { _, _ in }, onCheckpoint: { _, _ in })
        var editRequest = first
        editRequest.prompt = "Synthetic internal instruction: keep the unselected subjects unchanged."
        var editReplay = GenerationReplay(rawPrompt: "a white puppy", effectivePrompt: editRequest.prompt,
            enhanceRequested: false, modelSelection: selection, loras: [], referenceCount: 1,
            referencePixelHashes: [String(repeating: "a", count: 64)])
        editReplay.localEdit = LocalImageEditReceipt(method: "instruction-generation-alpha-v5",
            sourcePixelSHA256: String(repeating: "a", count: 64), maskSHA256: String(repeating: "b", count: 64),
            parentGenerationID: nil, pointX: nil, pointY: nil, colorRGB: nil, editMode: "replace")
        let editSaved = try await store.saveWithReceipt(image: output.image, request: editRequest, seed: 1,
            replay: editReplay).generation
        try check(editSaved.prompt == editReplay.rawPrompt && editSaved.enhancedPrompt == nil &&
            editSaved.replay?.effectivePrompt == editRequest.prompt,
            "Gallery edit stores user text while retaining full engine instruction in replay")

        var legacyEdit = Generation(prompt: editRequest.prompt, enhancedPrompt: editRequest.prompt,
            seed: 1, modelTier: first.tier.rawValue, steps: 4, guidance: 1,
            width: 512, height: 512, imageFileName: "synthetic-legacy-edit.png")
        legacyEdit.replay = editReplay
        try check(legacyEdit.displayPrompt == "a white puppy" && legacyEdit.displayEnhancedPrompt == nil &&
            legacyEdit.replay?.effectivePrompt == editRequest.prompt,
            "legacy Gallery edits display and copy user text without changing replay")
        let adoptedEdit = try await store.fixtureAdoptPNG(directory.appendingPathComponent("images")
            .appendingPathComponent(editSaved.imageFileName))
        try check(adoptedEdit.prompt == "a white puppy" && adoptedEdit.enhancedPrompt == nil &&
            adoptedEdit.replay == editReplay,
            "Gallery repair preserves edit instruction only in recipe provenance")

        let liveURL = try ImageSaver.savePNG(output.image, into: root, name: "synthetic-surviving-reference.png")
        let liveHash = try FileDigest.pixels(ReferenceImageLoader.load(liveURL)!)
        let absentURL = root.appendingPathComponent("synthetic-removed-reference.png")
        var record = Generation(prompt: "Synthetic reference check", seed: 3, modelTier: ModelTier.klein4B.rawValue,
            steps: 4, guidance: 1, quality: QualityPreset.better.rawValue, width: 512, height: 512,
            imageFileName: "synthetic-output.png", referenceImagePaths: [absentURL.path, liveURL.path])
        record.replay = GenerationReplay(rawPrompt: record.prompt, effectivePrompt: record.prompt,
            enhanceRequested: false, modelSelection: nil, loras: [], referenceCount: 2,
            referencePixelHashes: [String(repeating: "a", count: 64), liveHash])
        let cleaned = await store.fixtureClearedReferences(record, names: [absentURL.lastPathComponent])
        try check(cleaned.referenceImagePixelHashes == [liveHash] && cleaned.replay == record.replay,
            "reference cleanup aligns surviving hashes and preserves historical replay")
        let roundTrip = try JSONDecoder().decode(Generation.self, from: JSONEncoder().encode(cleaned))
        await vm.applyRecipe(roundTrip)
        for _ in 0..<500 where vm.pendingReferenceCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        try check(vm.references.count == 1 && vm.errorMessage == nil,
            "Remix restores an unchanged surviving reference after earlier reference deletion and reload")
        try check(vm.statusMessage.contains("reference no longer on disk"),
            "Remix still reports the missing historical reference")
        let raw = try await store.fixtureClearedRawReferences(record, names: [absentURL.lastPathComponent])
        try check(raw.referenceImagePixelHashes == cleaned.referenceImagePixelHashes && raw.replay == record.replay,
            "retained raw record cleanup has the same reference alignment")
        let retainedRoot = root.appendingPathComponent("synthetic-retained-library")
        let currentRoot = root.appendingPathComponent("synthetic-current-library")
        try FileManager.default.createDirectory(at: retainedRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: currentRoot, withIntermediateDirectories: true)
        var replica = record
        replica.referenceImagePaths = [root.appendingPathComponent("synthetic-removed-reference_x2.png").path, liveURL.path]
        let retainedIndex = retainedRoot.appendingPathComponent("generations.json")
        try JSONEncoder().encode([replica]).write(to: retainedIndex)
        try RetainedGenerationCleanup.remove(victims: [], ids: [], names: [absentURL.lastPathComponent],
            tokens: [], prompts: [], all: false, currentSupport: currentRoot, legacySupport: retainedRoot,
            cacheRoots: [], retain: { _, _, _, _ in })
        let restored = try JSONDecoder().decode([Generation].self, from: Data(contentsOf: retainedIndex))[0]
        try check(restored.referenceImagePaths == [liveURL.path] && restored.referenceImagePixelHashes == [liveHash] &&
            restored.replay == replica.replay, "retained replica cleanup aligns hashes for derived filenames")
        await vm.applyRecipe(restored)
        for _ in 0..<500 where vm.pendingReferenceCount > 0 { try await Task.sleep(for: .milliseconds(10)) }
        try check(vm.references.count == 1 && vm.errorMessage == nil,
            "restored retained replica remixes the surviving reference")
        let cleared = await store.fixtureClearedReferences(cleaned, names: [liveURL.lastPathComponent])
        try check(cleared.referenceImagePaths == nil && cleared.referenceImagePixelHashes == nil && cleared.replay == record.replay,
            "repeated deletion clears live reference mapping without rewriting replay provenance")

        try check(try FluxEngine.fixtureFusionContentChanges(first, at: root.appendingPathComponent("synthetic-adapter")),
            "same-size adapter replacement with preserved timestamp changes the production fusion identity")
    }
}
