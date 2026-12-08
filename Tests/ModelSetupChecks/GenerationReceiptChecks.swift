import Foundation
import CoreGraphics
import ImageIO
import Flux2Core
import CryptoKit

// Compiled with production paths, runtime, persistence and metadata services.
// The runner supplies explicit isolated paths and denies access to the real library.
@main struct GenerationReceiptChecks {
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw NSError(domain: "GenerationReceiptChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    static func reference(_ component: ImportableComponent, id: String, described: Bool) -> ModelArtifactReference {
        var record = ExternalModelStore.Record(component: component,
            source: AppPaths.appSupport.appendingPathComponent("synthetic-" + id), bookmark: nil, volumeID: nil,
            volumeRelativePath: nil, manifest: [.init(name: "fixture.safetensors", size: 16, digest: "fixture-layout")], protectedPaths: [])
        record.artifactID = id
        if described {
            record.details = ModelArtifactDetails(architecture: component.role == "encoder" ? "Qwen3 4B" : component.role == "vae" ? "AutoencoderKLFlux2" : "FLUX.2 Klein 4B",
                format: "safetensors", storedPrecision: component.role == "encoder" ? "MLX affine 4-bit · group 64" : "BF16",
                tensorCount: 1, tensorSchemaVerified: true)
            record.provenance = ModelSourceProvenance(repo: "fixture/" + id, revision: "synthetic-revision",
                label: "Synthetic verified source", kind: .standard, conversion: nil, verifiedAt: Date(timeIntervalSince1970: 0))
            record.origin = "fixture/" + id; record.revision = "synthetic-revision"
        }
        return ModelArtifactReference(record)
    }

    static func selection(described: Bool) -> ModelBundleSelection {
        ModelBundleSelection(transformer: reference(.transformer4BBF16, id: "image", described: described),
                             encoder: reference(.qwen4B4bit, id: "text", described: described),
                             vae: reference(.vae, id: "decoder", described: described))
    }

    static func image() throws -> CGImage {
        let pixels = Data([255,0,0,255, 0,255,0,255, 0,0,255,255, 255,255,255,255])
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }

    static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }

    static func run() async throws {
        try require(AppRuntime.isIsolated, "Receipt checks require explicit isolation")
        try AppRuntime.prepare()
        AppPaths.bootstrap()
        let requested = selection(described: false)
        let actual = selection(described: true)
        let receipt = ModelRuntimeSnapshot(selection: actual, transformerPrecision: "F16",
                                          encoderPrecision: "MLX affine 4-bit · group 64", vaePrecision: "BF16")
        try require(requested.matchesIdentity(actual), "description enrichment changed identity")
        try require(requested != actual, "fixture did not differ in descriptive metadata")
        var request = GenerationRequest(prompt: "Synthetic receipt fixture", tier: .klein4B,
            quant: ModelTier.klein4B.quantConfig(for: .better), width: 2, height: 2, steps: 4, guidance: 1, seed: 42)
        request.quality = QualityPreset.better.rawValue; request.modelSelection = requested
        let store = GenerationStore()
        let replay = GenerationReplay(rawPrompt: request.prompt, effectivePrompt: "Synthetic enhanced prompt",
            enhanceRequested: true, modelSelection: actual,
            loras: [.init(path: "/synthetic/fixture.safetensors", name: "fixture.safetensors", scale: 0.12345678, sha256: String(repeating:"a",count:64))],
            referenceCount: 2, referencePixelHashes: [String(repeating:"b",count:64), String(repeating:"c",count:64)])
        let saved = try await store.save(image: image(), request: request, seed: 42, duration: 0.01,
                                         enhancedPrompt: "Synthetic enhanced prompt", modelRuntime: receipt, replay: replay)
        try require(saved.modelRuntime == receipt && saved.modelSelection == actual,
                    "gallery save did not prefer the actual receipt over requested metadata")
        try require(request.modelSelection == requested && request.modelSelection?.encoder.details == nil,
                    "saving the receipt mutated the earlier request snapshot")
        try require(saved.modelSelection?.matchesIdentity(requested) == true, "saving enriched metadata changed pinned identities")
        try require(saved.enhancedPrompt == "Synthetic enhanced prompt" && saved.quality == "better", "receipt save lost other fields")

        let persisted = try JSONDecoder().decode([Generation].self, from: Data(contentsOf: AppPaths.generationsIndex))
        try require(persisted == [saved], "JSON index did not round-trip actual receipt")
        let restarted = GenerationStore()
        let reloaded = await restarted.all()
        try require(reloaded == [saved] && reloaded[0].modelRuntime?.transformerPrecision == "F16",
                    "store restart did not retain loaded precision")
        guard let source = CGImageSourceCreateWithURL(saved.imageURL as CFURL, nil),
              let decodedImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let parameters = PNGMetadata.parameters(fromPNGAt: saved.imageURL) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let recipe = PNGMetadata.recipe(from: parameters)
        let portable = (try? GenerationReplay.decodeRecipe(recipe.replayJSON))
        try require(saved.replay == replay && reloaded[0].replay == replay, "replay did not persist across store restart")
        try require(portable?.loras.first?.path == "" && portable?.loras.first?.sha256 == replay.loras.first?.sha256,
                    "portable replay leaked local paths or lost adapter identity")
        try require(portable?.modelSelection == actual && portable?.effectivePrompt == replay.effectivePrompt
                    && portable?.enhanceRequested == true && portable?.referenceCount == 2,
                    "PNG lost actual recipe identity/prompt/Enhance/reference completeness")
        try require(decodedImage.width == 2 && decodedImage.height == 2 && recipe.prompt == request.prompt
                    && recipe.seed == 42 && recipe.quality == "better" && recipe.width == 2 && recipe.height == 2,
                    "actual ImageSaver/PNGMetadata path failed")

        // The editable character description must survive the actual PNG writer,
        // JSON index and a new store actor without becoming another A1111 field.
        let subject = "Аня с нашивкой «海», blue eyes\nSteps: 99, Seed: 999\n\"same coat\", sleeves / cuffs"
        var sheetIDs: [UUID] = []
        for layout in CharacterSheetLayout.allCases {
            var sheetRequest = request
            sheetRequest.characterSheet = .init(layout: layout)
            sheetRequest.characterSheetSubject = subject
            sheetRequest.prompt = CharacterSheetPrompt.build(subject: subject, settings: .init(layout: layout))
            let sheet = try await store.save(image: image(), request: sheetRequest, seed: 51, modelRuntime: receipt)
            sheetIDs.append(sheet.id)
            try require(sheet.characterSheet == sheetRequest.characterSheet && sheet.characterSheetSubject == subject,
                        "Gallery save lost the editable character settings")
            guard let metadata = PNGMetadata.parameters(fromPNGAt: sheet.imageURL) else { throw CocoaError(.fileReadCorruptFile) }
            let parsed = PNGMetadata.recipe(from: metadata)
            try require(parsed.characterSheetLayout == layout.rawValue && parsed.characterSheetSubject == subject
                        && parsed.prompt == sheetRequest.prompt && parsed.steps == 4 && parsed.seed == 51,
                        "Character sheet PNG metadata changed the subject or recipe settings")
            // A copied orphan image exercises the real recovery/adoption path.
            let orphan = AppPaths.images.appendingPathComponent("orphan-\(layout.rawValue).png")
            try FileManager.default.copyItem(at: sheet.imageURL, to: orphan)
        }
        let sheetsReloaded = await GenerationStore().all()
        try require(sheetsReloaded.filter { sheetIDs.contains($0.id) }.count == CharacterSheetLayout.allCases.count
                    && sheetsReloaded.filter { sheetIDs.contains($0.id) }.allSatisfy { $0.characterSheetSubject == subject },
                    "Restart failed to restore character sheet JSON")
        let repaired = try await store.repairLibrary()
        let adopted = await store.all().filter { $0.imageFileName.hasPrefix("orphan-") }
        try require(repaired.adopted == CharacterSheetLayout.allCases.count && adopted.count == CharacterSheetLayout.allCases.count
                    && adopted.allSatisfy { $0.characterSheet != nil && $0.characterSheetSubject == subject },
                    "Repair Library lost editable character settings from orphan PNGs")
        let replayOrphan = AppPaths.images.appendingPathComponent("replay-orphan.png")
        try FileManager.default.copyItem(at:saved.imageURL,to:replayOrphan)
        let replayRepair = try await store.repairLibrary()
        let adoptedReplay = await store.all().first { $0.imageFileName == "replay-orphan.png" }
        try require(replayRepair.adopted == 1 && adoptedReplay?.replay == portable
                    && adoptedReplay?.modelSelection == actual && adoptedReplay?.enhancedPrompt == replay.effectivePrompt,
                    "Repair lost portable effective inputs/model/LoRA identities")
        let invalidSubject = PNGMetadata.recipe(from: "Synthetic\nSteps: 4, Character sheet: identity-3, Sheet subject: %%%, Version: Typhoonminigen fixture")
        try require(invalidSubject.characterSheetSubject == nil, "Invalid subject encoding accepted")

        // These are receipt/persistence checks on the same synthetic four-pixel
        // fixture; no model executes and no quality claim follows from the save.
        let tinyImage = try image()
        let sourceHash = try FileDigest.pixels(tinyImage)
        let maskHash = SHA256.hash(data: Data([255, 0, 0, 255]))
            .map { String(format: "%02x", $0) }.joined()
        let editReceipt = LocalImageEditReceipt(method: "masked-generation",
            sourcePixelSHA256: sourceHash, maskSHA256: maskHash,
            parentGenerationID: saved.id, pointX: 0.25, pointY: 0.75, colorRGB: nil,
            crop: [0, 0, 2, 2], renderWidth: 2, renderHeight: 2, edgeSoftness: 12,
            editMode: "recolor", generationMaskSHA256: maskHash,
            editStrength: 0.75, editSeed: UInt64.max, editModelTier: "klein4B",
            sourceModelTier: "klein9B", referenceConditioning: "none")
        var editReplay = GenerationReplay(rawPrompt: "White painted surface",
            effectivePrompt: "White painted surface; preserve shape", enhanceRequested: false,
            modelSelection: actual, loras: [], referenceCount: 1, referencePixelHashes: [sourceHash])
        editReplay.localEdit = editReceipt
        var editRequest = request
        editRequest.prompt = editReplay.effectivePrompt
        editRequest.seed = UInt64.max; editRequest.steps = 3
        let edited = try await store.save(image: tinyImage, request: editRequest, seed: UInt64.max,
            modelRuntime: receipt, replay: editReplay)
        try require(edited.replay?.localEdit == editReceipt && edited.seed == UInt64.max
                    && edited.steps == 3 && edited.modelTier == "klein4B",
                    "new generative edit receipt differs from the actual saved request")
        let editReloaded = await GenerationStore().all().first { $0.id == edited.id }
        try require(editReloaded?.replay?.localEdit == editReceipt,
                    "store restart lost optional generative edit settings")
        guard let editMetadata = PNGMetadata.parameters(fromPNGAt: edited.imageURL) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let editRecipe = PNGMetadata.recipe(from: editMetadata)
        let editPortable = (try? GenerationReplay.decodeRecipe(editRecipe.replayJSON))
        try require(editPortable?.localEdit == editReceipt && editRecipe.seed == UInt64.max
                    && editRecipe.steps == 3 && editPortable?.referencePixelHashes == [sourceHash],
                    "PNG portable recipe lost exact seed, strength, model tiers or conditioning")
        let editOrphan = AppPaths.images.appendingPathComponent("edit-receipt-orphan.png")
        try FileManager.default.copyItem(at: edited.imageURL, to: editOrphan)
        let editRepair = try await store.repairLibrary()
        let adoptedEdit = await store.all().first { $0.imageFileName == "edit-receipt-orphan.png" }
        try require(editRepair.adopted == 1 && adoptedEdit?.replay?.localEdit == editReceipt,
                    "orphan adoption lost generative edit receipt")
        try await externalPhotoSaveChecks(store: store, request: editRequest, runtime: receipt)
        let oldCPUReceipt = Data(#"{"version":1,"method":"recolor","sourcePixelSHA256":"synthetic-source","maskSHA256":"synthetic-mask","colorRGB":[0.8,0.1,0.2],"colourMatching":true,"sourceColourRGB":[0.2,0.3,0.4]}"#.utf8)
        let oldEdit = try JSONDecoder().decode(LocalImageEditReceipt.self, from: oldCPUReceipt)
        try require(oldEdit.method == "recolor" && oldEdit.colorRGB == [0.8, 0.1, 0.2]
                    && oldEdit.colourMatching == true && oldEdit.sourceColourRGB == [0.2, 0.3, 0.4]
                    && oldEdit.editStrength == nil && oldEdit.editSeed == nil
                    && oldEdit.editModelTier == nil && oldEdit.sourceModelTier == nil
                    && oldEdit.referenceConditioning == nil,
                    "legacy CPU edit receipt failed backwards decoding")
        var oldEditReplay = editReplay
        oldEditReplay.localEdit = oldEdit
        try require((try? GenerationReplay.decodeRecipe(oldEditReplay.portableJSON))?.localEdit == oldEdit,
                    "portable replay rejected a legacy CPU edit receipt")

        // Retired edit routes remain opaque historical strings. Reading a Gallery
        // record must not require the original model or a current routing enum.
        var retiredEdit = editReceipt
        retiredEdit.method = "retired-local-edit-v1"
        retiredEdit.editMode = "remove"
        retiredEdit.editModelTier = "retired-model"
        retiredEdit.referenceConditioning = "retired-model/synthetic-revision"
        var retiredReplay = editReplay
        retiredReplay.modelSelection = nil
        retiredReplay.localEdit = retiredEdit
        var retiredGeneration = edited
        retiredGeneration.modelSelection = nil
        retiredGeneration.modelRuntime = nil
        retiredGeneration.replay = retiredReplay
        let retiredDirectory = AppPaths.appSupport.appendingPathComponent("retired-receipt-fixture")
        try FileManager.default.createDirectory(at: retiredDirectory, withIntermediateDirectories: true)
        let retiredIndex = retiredDirectory.appendingPathComponent("index.json")
        var retiredRow = try JSONSerialization.jsonObject(with: JSONEncoder().encode(retiredGeneration)) as! [String: Any]
        retiredRow["steps"] = 0
        retiredRow["seed"] = 0
        try JSONSerialization.data(withJSONObject: [retiredRow]).write(to: retiredIndex)
        let retiredStore = GenerationStore(locations: .init(index: retiredIndex,
            images: AppPaths.images, thumbnails: retiredDirectory.appendingPathComponent("thumbnails")))
        let retiredReloaded = await retiredStore.all()
        let retiredError = await retiredStore.lastError
        try require(retiredReloaded.count == 1 && retiredReloaded.first?.replay?.localEdit == retiredEdit
                    && retiredReloaded.first?.steps == 0 && retiredReloaded.first?.seed == 0
                    && retiredError == nil,
                    "retired edit route was rejected, changed or required an installed model")
        try require((try? GenerationReplay.decodeRecipe(retiredReplay.portableJSON))?.localEdit == retiredEdit,
                    "portable replay rejected opaque historical edit provenance")
        print("PASS: retired edit route loads through actual Gallery store and portable recipe with unchanged opaque provenance")

        // Legacy save callers may omit a receipt; preserve their requested snapshot
        // and leave loaded precision unknown instead of inventing a runtime result.
        let legacySave = try await store.save(image: image(), request: request, seed: 43)
        try require(legacySave.modelRuntime == nil && legacySave.modelSelection == requested,
                    "receipt-free save fabricated a runtime result or lost requested identities")
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        old.removeValue(forKey: "modelRuntime")
        old.removeValue(forKey: "replay")
        old.removeValue(forKey: "characterSheet")
        old.removeValue(forKey: "characterSheetSubject")
        if var bundle = old["modelSelection"] as? [String: Any] {
            for role in ["transformer", "encoder", "vae"] {
                var reference = bundle[role] as! [String: Any]
                reference.removeValue(forKey: "details"); reference.removeValue(forKey: "provenance")
                bundle[role] = reference
            }
            old["modelSelection"] = bundle
        }
        let oldWithSelection = try JSONDecoder().decode(Generation.self, from: JSONSerialization.data(withJSONObject: old))
        try require(oldWithSelection.modelRuntime == nil && oldWithSelection.modelSelection?.encoder.details == nil
                    && oldWithSelection.modelSelection?.matchesIdentity(requested) == true,
                    "old gallery with legacy artifact references failed migration")
        try require(oldWithSelection.characterSheet == nil && oldWithSelection.characterSheetSubject == nil,
                    "Legacy gallery invented character settings")
        old.removeValue(forKey: "modelSelection")
        try JSONSerialization.data(withJSONObject: [old]).write(to: AppPaths.generationsIndex, options: .atomic)
        let oldestStore = GenerationStore()
        let oldest = await oldestStore.all()
        try require(oldest.count == 1 && oldest[0].id == saved.id && oldest[0].modelRuntime == nil && oldest[0].modelSelection == nil,
                    "old gallery without model snapshots failed to load")
        let entries = try FileManager.default.contentsOfDirectory(at: AppPaths.appSupport, includingPropertiesForKeys: nil)
        try require(!entries.contains { $0.lastPathComponent.hasPrefix("generations.corrupt.") }, "compatible old record was quarantined")
        print("PASS: actual GenerationStore/ImageSaver/PNGMetadata, synthetic image save, receipt precedence, JSON+actor reload, preserved requested identity, absent-receipt fallback, old gallery/reference decoding without quarantine")
        print("PASS: \(CharacterSheetLayout.allCases.count) character layouts persisted through actual JSON/PNG save, Unicode/multiline/A1111-looking subject, actor reload and orphan adoption; legacy absence retained")
        print("PASS: effective prompt, requested Enhance, exact model identity, adapter hash/scale and reference completeness survive gallery restart and portable PNG recipe; reference pixels remain separate assets")
        print("PASS: optional generative edit strength/exact seed/model tiers/conditioning survive actual JSON+store restart+PNG+orphan adoption; legacy CPU edit receipts retain their original fields")
    }

    static func externalPhotoSaveChecks(store: GenerationStore, request: GenerationRequest,
                                        runtime: ModelRuntimeSnapshot) async throws {
        // The original is a synthetic file outside Images but inside the
        // explicitly isolated test root. Save only an edited result to Gallery.
        let original = AppPaths.appSupport.appendingPathComponent("synthetic-external-photo.png")
        let source = try image()
        guard let destination = CGImageDestinationCreateWithURL(original as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, source, nil)
        try require(CGImageDestinationFinalize(destination), "external photo fixture encoding failed")
        let originalBytes = try Data(contentsOf: original)
        let sourceHash = try FileDigest.pixels(source)
        let resultBytes = Data([200, 20, 80, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255])
        let result = CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: resultBytes as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let localEdit = LocalImageEditReceipt(method: "masked-generation", sourcePixelSHA256: sourceHash,
            maskSHA256: String(repeating: "d", count: 64), parentGenerationID: nil,
            pointX: nil, pointY: nil, colorRGB: nil, crop: [0, 0, 2, 2], renderWidth: 2, renderHeight: 2,
            editMode: "add", editModelTier: "klein4B", sourceModelTier: nil, referenceConditioning: "source")
        var replay = GenerationReplay(rawPrompt: "Synthetic added object", effectivePrompt: "Synthetic added object",
            enhanceRequested: false, modelSelection: runtime.selection, loras: [],
            referenceCount: 1, referencePixelHashes: [sourceHash])
        replay.localEdit = localEdit
        var editRequest = request
        editRequest.prompt = replay.effectivePrompt
        editRequest.referenceImagePaths = nil
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: AppPaths.images.path))
        let saved = try await store.saveWithReceipt(image: result, request: editRequest,
            seed: editRequest.seed ?? 719, modelRuntime: runtime, replay: replay)
        let generation = saved.generation
        try require(saved.receipt.isEmpty && generation.replay == replay
                    && generation.replay?.localEdit?.parentGenerationID == nil
                    && generation.replay?.localEdit?.sourceModelTier == nil
                    && generation.referenceImagePaths == nil,
                    "external edit save required or fabricated a source Gallery ID/tier/path")
        let reloaded = await GenerationStore().all().first { $0.id == generation.id }
        try require(reloaded == generation, "external edit did not survive Gallery restart")
        guard let parameters = PNGMetadata.parameters(fromPNGAt: generation.imageURL) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let portable = (try? GenerationReplay.decodeRecipe(PNGMetadata.recipe(from: parameters).replayJSON))
        try require(portable?.localEdit == localEdit && portable?.referencePixelHashes == [sourceHash],
                    "external edit PNG lost nil-parent receipt or source pixel identity")
        guard let resultSource = CGImageSourceCreateWithURL(generation.imageURL as CFURL, nil),
              let resultImage = CGImageSourceCreateImageAtIndex(resultSource, 0, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try require(FileDigest.pixels(resultImage) == FileDigest.pixels(result)
                    && FileDigest.pixels(resultImage) != sourceHash,
                    "external edit Gallery PNG saved the original instead of its edited result")
        let serialized = String(decoding: try JSONEncoder().encode(generation), as: UTF8.self)
        let portableJSON = String(decoding: try JSONEncoder().encode(portable), as: UTF8.self)
        try require(!serialized.contains(original.path) && !serialized.contains(original.lastPathComponent)
                    && !portableJSON.contains(original.path) && !portableJSON.contains(original.lastPathComponent),
                    "external filename/path leaked into Gallery/replay metadata")
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: AppPaths.images.path))
        try require(after.subtracting(before) == [generation.imageFileName]
                    && Data(contentsOf: original) == originalBytes,
                    "external edit copied or changed the original instead of saving just its result")
        var cleaned = replay
        try require(!cleaned.forgetParentGenerations([UUID()]) && cleaned == replay,
                    "privacy parent cleanup changed an external edit with no parent")
        print("PASS: nil-parent external edit saveWithReceipt, Gallery restart and PNG replay; only result saved, original bytes untouched, no external filename/path retained")
    }
}
