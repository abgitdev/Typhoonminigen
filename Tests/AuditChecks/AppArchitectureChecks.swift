import Foundation
import AppKit
import Flux2Core
import FluxTextEncoders
import MLX

actor DiscoveryBarrier {
    var requests: [CheckedContinuation<[LoRAItem], Never>] = []
    func discover() async -> [LoRAItem] { await withCheckedContinuation { requests.append($0) } }
    var count: Int { requests.count }
    func release(_ index: Int, _ values: [LoRAItem]) { requests[index].resume(returning: values) }
}

@main struct AppArchitectureChecks {
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw NSError(domain: message, code: 1) } }
    static func wait(_ gate: DiscoveryBarrier, for count: Int) async throws {
        for _ in 0..<200 {
            if await gate.count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "Discovery barrier timeout", code: 1)
    }
    static func generation(_ text: String, lora: String? = nil) -> Generation {
        Generation(prompt: text, seed: 1, modelTier: "klein4B", steps: 4, guidance: 1,
                   width: 32, height: 32, loraName: lora, imageFileName: "legacy.png")
    }
    @MainActor static func main() async throws {
        guard AppRuntime.isIsolated else { fatalError("This check requires explicit isolated roots") }
        _ = NSApplication.shared
        try AppRuntime.prepare()
        let fm = FileManager.default
        let old = AppPaths.legacySupport
        try fm.createDirectory(at: old.appendingPathComponent("Images"), withIntermediateDirectories: true)
        let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let originalPNG = try ImageSaver.savePNG(image, into: old.appendingPathComponent("Images"), name: "legacy.png")
        let record = Generation(prompt: "legacy prompt", seed: 7, modelTier: "klein4B", steps: 4, guidance: 1,
            width: 32, height: 32, imageFileName: "legacy.png", referenceImagePath: originalPNG.path)
        try JSONEncoder().encode([record]).write(to: old.appendingPathComponent("generations.json"))
        try fm.createDirectory(at: old.appendingPathComponent("Training"), withIntermediateDirectories: true)
        let imageRef = TrainingImageRef(fileName: "training.png", caption: "synthetic caption é 中文", captionSource: .manual)
        let workshop = Workshop(name: "Synthetic legacy workshop", triggerWord: "fixture", images: [imageRef])
        let workshopDirectory = old.appendingPathComponent("Training/Workshops/" + workshop.id.uuidString + "/images")
        try fm.createDirectory(at: workshopDirectory, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: workshopDirectory.appendingPathComponent(imageRef.fileName), withDestinationURL: originalPNG)
        let params = TrainingParams.defaults(tier: "klein4B", conceptType: .object)
        let run = TrainingRun(workshopId: workshop.id, name: "Synthetic legacy run", triggerWord: "fixture", conceptType: .object, imageCount: 0, params: params)
        try fm.createDirectory(at: old.appendingPathComponent("Training/Runs/" + run.id.uuidString), withIntermediateDirectories: true)
        let legacyDataset = old.appendingPathComponent("Training/Runs/" + run.id.uuidString + "/dataset")
        try fm.createDirectory(at: legacyDataset, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: legacyDataset.appendingPathComponent("legacy.png"), withDestinationURL: originalPNG)
        try fm.createSymbolicLink(at: legacyDataset.appendingPathComponent("broken.txt"), withDestinationURL: AppRuntime.context.root!.appendingPathComponent("missing-caption"))
        try Data("legacy frozen caption".utf8).write(to: legacyDataset.appendingPathComponent("legacy.txt"))
        try JSONEncoder().encode([workshop]).write(to: old.appendingPathComponent("Training/workshops.json"))
        try JSONEncoder().encode([run]).write(to: old.appendingPathComponent("Training/runs.json"))
        let recipe = SceneRecipe(id: "custom.fixture", studio: "custom.studio.fixture", title: "Synthetic card", subjectExample: "leave this prompt " + old.path, chipIDs: [], note: "", badge: .green, featured: false, tier: .klein4B, seed: 123)
        try JSONEncoder().encode([recipe]).write(to: old.appendingPathComponent("custom-recipes.json"))
        try JSONEncoder().encode([CustomStudio(id: recipe.studio, title: "Renamed section", icon: "folder")]).write(to: old.appendingPathComponent("custom-studios.json"))
        try JSONEncoder().encode([CustomPreset(id: "custom.chip", phrase: "Synthetic text", category: "style")]).write(to: old.appendingPathComponent("custom-presets.json"))
        let preserved: [String: Data] = ["LoRAs/unknown.safetensors": Data("unrecognized weights remain intact".utf8),
            "LoRAs/.triggers.json": Data(#"{"unknown.safetensors":""}"#.utf8),
            "LoRAs/.default-scales.json": Data(#"{"unknown.safetensors":0.7}"#.utf8),
            "custom-preset-visibility.json": Data(#"["custom.chip"]"#.utf8),
            "Models/unfinished.part": Data([1,2,3]), "Models/unfinished.part.chunks": Data("old sidecar".utf8),
            "CustomRecipePreviews/custom.fixture.jpg": Data("missing preview repair fixture".utf8),
            "Images/legacy_x4.png": try Data(contentsOf: originalPNG)]
        for (path, bytes) in preserved {
            let target = old.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: target)
        }
        let managedRecord = ExternalModelStore.Record(component: .transformer4B, source: old.appendingPathComponent("Models/managed"), bookmark: Data([1,2,3]), manifest: [], protectedPaths: [old.appendingPathComponent("Models/managed")], artifactID: "managed-fixture", owned: true)
        let externalRecord = ExternalModelStore.Record(component: .qwen4B4bit, source: AppRuntime.context.root!.appendingPathComponent("absent-external-model"), manifest: [], protectedPaths: [], artifactID: "external-fixture", owned: false)
        let modelRows = try JSONSerialization.jsonObject(with: JSONEncoder().encode([managedRecord, externalRecord]))
        try JSONSerialization.data(withJSONObject: ["version":2, "records":modelRows, "future":["keep":true]]).write(to: old.appendingPathComponent("external-models.json"))
        try JSONEncoder().encode(ModelSetupStateStore.State()).write(to: old.appendingPathComponent("model-setup.json"))
        let before = try DataMigration.inventory(old)
        try DataMigration.prepare(source: old, destination: AppPaths.appSupport) {
            try MigrationValidation.prepare($0, source: old, destination: AppPaths.appSupport)
        }
        AppPaths.bootstrap()
        ModelRegistry.customModelsDirectory = AppPaths.models
        TextEncoderModelDownloader.customModelsDirectory = AppPaths.models
        TextEncoderModelDownloader.allowLegacyCacheLookup = false
        TextEncoderModelDownloader.reconfigureHubApi()
        ExternalModels.configure()
        try require(try DataMigration.inventory(old) == before, "full migration preserves all originals")
        for (path, bytes) in preserved { try require(try Data(contentsOf: AppPaths.appSupport.appendingPathComponent(path)) == bytes, "preserved migration artifact: " + path) }
        let copiedRecipes = try JSONDecoder().decode([SceneRecipe].self, from: Data(contentsOf: AppPaths.customRecipesIndex))
        try require(copiedRecipes == [recipe], "custom recipe IDs, prompts and settings preserved")
        let modelCatalog = try JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.appSupport.appendingPathComponent("external-models.json"))) as! [String: Any]
        let migratedModels = try JSONDecoder().decode([ExternalModelStore.Record].self, from: JSONSerialization.data(withJSONObject: modelCatalog["records"]!))
        try require(migratedModels[0].source.path == AppPaths.models.appendingPathComponent("managed").path && migratedModels[0].bookmark == nil && migratedModels[0].id == managedRecord.id, "internal source rebind preserves artifact identity")
        try require(migratedModels[1].source == externalRecord.source && migratedModels[1].id == externalRecord.id, "unavailable external source retained without relocation")
        try require(try fm.attributesOfItem(atPath: run.datasetDir.appendingPathComponent("legacy.png").path)[.type] as? FileAttributeType == .typeRegular, "legacy linked dataset becomes independent bytes")
        let migrationManifest = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(AppPaths.appSupport)))
        try require(migrationManifest.warnings.contains { $0.contains("broken.txt") }, "missing linked input is an explicit migration exception")
        try fm.removeItem(at: run.datasetDir.appendingPathComponent("broken.txt"))
        let gallery = GenerationStore()
        let restored = await gallery.all()
        try require(restored.count == 1 && restored[0].id == record.id && restored[0].prompt == record.prompt, "legacy gallery identity")
        try require(restored[0].referenceImagePath == AppPaths.images.appendingPathComponent("legacy.png").path, "internal reference rebased")
        try require(try Data(contentsOf: restored[0].imageURL) == Data(contentsOf: originalPNG), "PNG bytes unchanged")
        var galleryRow = try JSONSerialization.jsonObject(with: JSONEncoder().encode(restored[0])) as! [String: Any]
        galleryRow["future-field"] = ["retained": true]
        try JSONSerialization.data(withJSONObject: [galleryRow, ["invalid": true]]).write(to: AppPaths.generationsIndex)
        _ = try await gallery.repairLibrary()
        let repaired = try JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.generationsIndex)) as! [[String: Any]]
        try require((repaired.first?["future-field"] as? [String: Bool])?["retained"] == true, "repair preserves valid extension fields")
        try require(try fm.contentsOfDirectory(atPath: AppPaths.appSupport.path).contains { $0.hasPrefix("generations.rejected.") }, "repair retains rejected original index")
        let training = TrainingStore()
        let migratedRuns = await training.allRuns()
        let migratedWorkshops = await training.allWorkshops()
        try require(migratedRuns.count == 1 && migratedWorkshops.count == 1, "legacy training indexes")
        try require(migratedWorkshops[0].images == [imageRef], "caption identity and Unicode survive migration")
        var first = run
        first.runtime.sessionID = UUID(); first.runtime.eventRevision = 1
        _ = try await training.beginRuntimeSession(first)
        var second = first
        second.runtime.sessionID = UUID(); second.runtime.eventRevision = 1
        _ = try await training.beginRuntimeSession(second)
        first.runtime.currentStep = 99; first.runtime.eventRevision = 99
        _ = try await training.updateRuntime(first)
        try require(await training.run(run.id)?.runtime.currentStep == 0, "old session cannot write same run")
        second.runtime.currentStep = 2; second.runtime.eventRevision = 2
        _ = try await training.updateRuntime(second)
        var reordered = second; reordered.runtime.currentStep = 1; reordered.runtime.eventRevision = 1
        _ = try await training.updateRuntime(reordered)
        try require(await training.run(run.id)?.runtime.currentStep == 2, "out-of-order persistence refused")
        var stale = workshop; stale.name = "must not win"
        _ = try await training.mutateWorkshop(workshop.id) { $0.name = "latest" }
        do { _ = try await training.upsert(stale); throw NSError(domain: "stale upsert accepted", code: 1) }
        catch DataMigration.Failure.conflict {}
        let engine = FluxEngine()
        let tiny = MLXArray.ones([16], stream: .cpu)
        eval(tiny)
        let owner = await engine.beginExternalOperation()!
        await engine.endExternalOperation(UUID())
        try require(await engine.beginExternalOperation() == nil, "foreign release cannot unlock engine")
        await engine.endExternalOperation(owner)
        try require(MLX.sum(tiny, stream: .cpu).item(Float.self) == 16, "cache cleanup preserves live tiny arrays")
        let nextOwner = await engine.beginExternalOperation()!
        await engine.endExternalOperation(owner)
        try require(await engine.beginVisionOperation() == nil, "stale release cannot unlock new owner")
        await engine.endExternalOperation(nextOwner)
        let loras = LoRAStore()
        let trainingVM = TrainingViewModel(store: training, engine: engine, loraStore: loras)
        let epoch = UUID()
        trainingVM.fixtureArm(run, session: epoch)
        trainingVM.fixtureDeliver(.step(88, 100, 0.2), runID: run.id, session: UUID())
        try require(trainingVM.fixtureStep == 0, "late same-run callback ignored")
        trainingVM.fixtureDeliver(.step(88, 100, 0.2), runID: UUID(), session: epoch)
        try require(trainingVM.fixtureStep == 0, "late different-run callback ignored")
        trainingVM.fixtureDeliver(.step(3, 100, 0.2), runID: run.id, session: epoch)
        try require(trainingVM.fixtureStep == 3, "current callback accepted")
        let gate = DiscoveryBarrier()
        let generate = GenerateViewModel(engine: engine, store: gallery, loraStore: loras, sessionStats: SessionStats(), recipeLoRADiscovery: { await gate.discover() })
        generate.tier = .klein4B
        await generate.syncModelState()
        try await Task.sleep(for: .milliseconds(100))
        let a = LoRAItem(id: "a", fileName: "a.safetensors", url: AppPaths.loras.appendingPathComponent("a.safetensors"), tier: .klein4B, note: "fixture", trigger: "")
        let b = LoRAItem(id: "b", fileName: "b.safetensors", url: AppPaths.loras.appendingPathComponent("b.safetensors"), tier: .klein4B, note: "fixture", trigger: "")
        let restoreA = Task { await generate.applyRecipe(generation("recipe A", lora: a.fileName)) }
        try await wait(gate, for: 1)
        let restoreB = Task { await generate.applyRecipe(generation("recipe B", lora: b.fileName)) }
        try await wait(gate, for: 2)
        await gate.release(1, [a, b]); await restoreB.value
        await gate.release(0, [a, b]); await restoreA.value
        try require(generate.prompt == "recipe B" && generate.activeLoRASlots.map { $0.item!.id } == [b.id], "overlapping Remix commits only latest recipe")
        let restoreOld = Task { await generate.applyRecipe(generation("old recipe", lora: a.fileName)) }
        try await wait(gate, for: 3)
        generate.prompt = "manual edit"
        generate.addLoRA(b)
        generate.loraSlots[0].scale = 0.7
        await gate.release(2, [a, b]); await restoreOld.value
        try require(generate.prompt == "manual edit" && generate.activeLoRASlots.map { $0.item!.id } == [b.id] && generate.loraSlots[0].scale == 0.7, "manual draft survives late restore")
        try require(HFToken.save("synthetic-test-credential"), "fake credential save")
        try require(HFToken.current(for: .klein9B) == "synthetic-test-credential", "fake credential lookup ignores environment")
        try require(HFToken.delete() && HFToken.current(for: .klein9B) == nil, "fake credential deletion")
        do { try AppRuntime.requireExternalExecution(); throw NSError(domain: "external execution permitted", code: 1) }
        catch AppRuntime.Failure.isolatedCapability {}
        try fm.createDirectory(at: run.datasetDir, withIntermediateDirectories: true)
        try fm.copyItem(at: originalPNG, to: run.datasetDir.appendingPathComponent("frozen.png"))
        try Data("frozen caption".utf8).write(to: run.datasetDir.appendingPathComponent("frozen.txt"))
        let provenance = try TrainingProvenance.capture(dataset: run.datasetDir, origin: "forge")
        let publishRun = try await training.mutateRun(run.id) { $0.provenance = provenance; $0.status = .completed }!
        let vae = ModelArtifactReference(ExternalModelStore.Record(component: .vae, source: AppPaths.models, manifest: [], protectedPaths: []))
        let selection = ModelBundleSelection(transformer: ModelArtifactReference(managedRecord), encoder: ModelArtifactReference(externalRecord), vae: vae)
        let input = TrainingExecutionReceipt(sessionID: UUID(), runID: run.id, dataset: provenance, params: params, trigger: "fixture", models: selection, validationModels: nil, appVersion: "synthetic", appRevision: "synthetic-app", engineRevision: "synthetic-engine", capturedAt: Date())
        try input.save(in: run.outputDir)
        let sourceAdapter = run.outputDir.appendingPathComponent("lora_final.safetensors")
        try save(arrays: ["x_embedder.lora_A.weight": MLXArray.ones([1,128], stream: .cpu), "x_embedder.lora_B.weight": MLXArray.ones([3072,1], stream: .cpu)], url: sourceAdapter, stream: .cpu)
        let sourceHash = try FileDigest.sha256(sourceAdapter)
        let publisher = TrainingViewModel(store: training, engine: engine, loraStore: loras)
        publisher.publish(run: publishRun, checkpointStep: nil)
        for _ in 0..<300 where publisher.lastAction == nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(publisher.lastAction?.isError == false, "actual publication succeeds")
        let published = await loras.discover().first { $0.fileName != "unknown.safetensors" }!
        let card = ModelCardStore.load(forLibraryFile: published.fileName)!
        try require(card.provenance?.digest == provenance.digest && card.inputReceipts?.first?.sessionID == input.sessionID, "published card preserves dataset and session identities")
        try require(card.adapterSHA256 == FileDigest.sha256(published.url) && card.sourceAdapterSHA256 == sourceHash, "source and published bytes identified separately")
        try await training.deleteWorkshop(workshop.id)
        try require(await TrainingStore().allWorkshops().isEmpty, "delete persists across owner restart")
        try require(ModelCardStore.load(forLibraryFile: published.fileName)?.inputReceipts?.first?.dataset.digest == provenance.digest, "provenance survives run removal")
        try require(try DataMigration.inventory(old) == before, "all app checks preserve legacy source")
        for (name, file, data) in [("corrupt", "generations.json", Data("not JSON".utf8)), ("future", "external-models.json", Data(#"{"version":999,"records":[]}"#.utf8))] {
            let from = AppRuntime.context.root!.appendingPathComponent(name + "-old"), to = AppRuntime.context.root!.appendingPathComponent(name + "-new")
            try fm.createDirectory(at: from, withIntermediateDirectories: true)
            try data.write(to: from.appendingPathComponent(file))
            var refused = false
            do { try DataMigration.prepare(source: from, destination: to) { try MigrationValidation.prepare($0, source: from, destination: to) } }
            catch { refused = true }
            try require(refused && !fm.fileExists(atPath: to.path), "unreadable/future index cannot commit a migration")
            try require(try Data(contentsOf: from.appendingPathComponent(file)) == data, "rejected migration preserves original bytes")
        }
        print("PASS: actual app types, migration artifact matrix, session ordering, stale writes, overlapping Remix/manual edits, fake credentials, isolated capability refusal, MLX owner tokens/live tiny array, publish provenance after run removal")
    }
}
