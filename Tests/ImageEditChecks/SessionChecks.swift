#if IMAGE_EDIT_SESSION_CHECKS
import Foundation
import CoreGraphics

// This standalone CPU harness supplies carriers for unrelated app data. Quality
// decisions use actual app/engine configuration sources. It never loads the model
// runtime, preferences, the user library or personal source images.
enum L10n { typealias Message = String; static func tr(_ value: String) -> String { value }; static func errorMessage(_ error: any Error) -> String { error.localizedDescription } }
enum ModelTier: String {
    case klein4B, klein9B
    var flux2Model: Flux2Model { self == .klein4B ? .klein4B : .klein9B }
    var defaultSteps: Int { flux2Model.defaultSteps }
}
// Download collaborators are unreachable in these mapping-only CPU checks.
// Quantization and artifact decisions come from the actual app and engine sources.
enum Flux2ModelDownloader {
    static func isDownloaded(_ component: ModelRegistry.ModelComponent) -> Bool {
        fatalError("CPU quality checks must never inspect model storage or download")
    }
}
struct GenerationRequest { var tier: ModelTier }
struct ModelRuntimeSnapshot {}
struct Generation { let id: UUID; let imageFileName: String }
struct ModelBundleSelection: Codable, Hashable, Sendable {}
struct LoRAUse: Codable, Hashable, Sendable {
    let path: String, name: String
    let scale: Float
    let sha256: String?
}

@main struct SessionChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }

    @MainActor static func main() async {
        do {
            try await run()
            print("PASS: actual quality/artifact mapping, explicit model choice, iterative source provenance, repeatable seed, generative mask/protection/undo, legacy and new edit receipts")
        } catch {
            print("FAIL: \(error)")
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        try await hairSelectionScopeChecks()
        let pink = ImageEditSession.colorChangeTarget(in: "change color for the pink dress")
        try check(pink == ImageEditRecolorTarget(red: 1, green: 0.55, blue: 0.72), "a Material request to change the dress color did not offer pink Recolor")
        try check(ImageEditSession.colorChangeTarget(in: "change colour from white to pink; keep the blue pants") == pink,
                  "preserved neighbouring color replaced the requested target")
        for request in ["make a pink silk dress", "do not change color of the pink dress", "change color to an unknown shade",
                        "change color from white to turquoise", "recolor the pink dress to teal"] {
            try check(ImageEditSession.colorChangeTarget(in: request) == nil, "material, negated or unknown request inferred a recolor target")
        }
        try check(ImageEditSession.Mode.recolor.rawValue == "recolor",
                  "recolor must be its own routed editor operation")
        let compact = ModelTier.klein9B.qualitySpec(for: .compact)
        try check(compact.transformer == .qint8 && compact.encoder == .mlx4bit,
                  "actual 9B Compact mapping is not qint8 with a 4-bit encoder")
        let compactConfig = ModelTier.klein9B.quantConfig(for: .compact)
        try check(compactConfig.transformer == .qint8 && compactConfig.textEncoder == .mlx4bit,
                  "actual quant config lost the editor Compact precision")
        try check(ModelTier.klein9B.transformerVariant(for: .compact) == .klein9B_bf16
                  && ModelTier.klein9B.transformerVariant(for: .compact)
                     == ModelTier.klein9B.transformerVariant(for: .standard),
                  "9B Compact requires a different downloadable image-model artifact")
        try check(ModelTier.klein9B.encoderVariant(for: .compact) == .qwen3_8B_4bit,
                  "9B Compact chose the 4B encoder or incorrect precision")
        try check(ModelTier.klein9B.qualityPresets == [.standard, .best]
                  && ModelTier.klein9B.defaultQuality == .standard,
                  "editor Compact changed the general 9B Generate quality ladder")
        for quality in [QualityPreset.standard, .best] {
            try check(ModelTier.klein9B.qualitySpec(for: quality).transformer == .bf16,
                      "editor Compact changed a general 9B image-model precision")
        }
        try check(ModelTier.klein4B.qualityPresets == [.low, .medium, .better, .best]
                  && ModelTier.klein4B.qualitySpec(for: .better).transformer == .bf16
                  && ModelTier.klein4B.qualitySpec(for: .better).encoder == .mlx4bit,
                  "editor Compact changed 4B quality mappings")
        try check(QualityPreset.compact.label == "Compact"
                  && (try JSONDecoder().decode(QualityPreset.self,
                      from: JSONEncoder().encode(QualityPreset.compact))) == .compact,
                  "editor Compact is not labelled or persisted accurately")
        for memory in [22, 31] {
            try check(!ImageEditModelPolicy.canEditNineB(installedGB: memory),
                      "9B edit admitted below the minimum installed memory")
        }
        for memory in [32, 64] {
            try check(ImageEditModelPolicy.canEditNineB(installedGB: memory),
                      "9B edit blocked on an admitted memory tier")
        }
        let expectedNineBArea = 1_032_192
        try check(ImageEditModelPolicy.maximumArea(for: .klein9B, installedLimit: 1024 * 1024, installedGB: 32) == expectedNineBArea,
                  "9B edit exceeded its explicit image area")
        try check(ImageEditModelPolicy.maximumArea(for: .klein9B, installedLimit: 256 * 512, installedGB: 32) == 256 * 512,
                  "9B edit expanded beyond a tighter existing area limit")
        try check(ImageEditModelPolicy.maximumArea(for: .klein4B, installedLimit: 1024 * 1024, installedGB: 32) == 1024 * 1024,
                  "4B inherited an unrelated 9B area cap")
        let measuredCaps = [16: 0, 24: 589824, 32: 1048576, 64: 1228800]
        try check(ImageEditModelPolicy.measuredArea(in: measuredCaps, installedGB: 12) == 0
                  && ImageEditModelPolicy.measuredArea(in: measuredCaps, installedGB: 31) == 589824
                  && ImageEditModelPolicy.measuredArea(in: measuredCaps, installedGB: 48) == 1048576
                  && ImageEditModelPolicy.measuredArea(in: measuredCaps, installedGB: 128) == 1228800,
                  "RAM policy authorized an untested canvas or rounded RAM upward")
        try check(ImageEditModelPolicy.maximumArea(for: .klein4B, installedLimit: 1536 * 1536,
                    installedGB: 32, maskedGeneration: true) == ReferenceSize.targetArea,
                  "instruction-only memory measurement raised masked latent budget")
        // The direct engine bridge must reapply the area cap after its minimum
        // side normalization, or wide/tall requests exceed the admitted cap.
        for side in [1024, 1536] {
            let wide = ImageEditModelPolicy.cappedCanvas(width: side, height: 512,
                maximumArea: expectedNineBArea)
            let tall = ImageEditModelPolicy.cappedCanvas(width: 512, height: side,
                maximumArea: expectedNineBArea)
            let expectedLong = min(side, (expectedNineBArea / 512) / 32 * 32)
            try check(wide?.width == expectedLong && wide?.height == 512
                      && tall?.width == 512 && tall?.height == expectedLong,
                      "direct wide/tall masked canvas exceeded the admitted 9B area")
        }
        let normal = ImageEditModelPolicy.cappedCanvas(width: 704, height: 544,
            maximumArea: expectedNineBArea)
        try check(normal?.width == 704 && normal?.height == 544,
                  "valid UI-sized canvas was resized unnecessarily by engine admission")
        guard let square = ImageEditModelPolicy.cappedCanvas(width: 1536, height: 1536,
            maximumArea: expectedNineBArea) else {
            throw NSError(domain: "valid square edit canvas rejected", code: 1)
        }
        try check(square.width * square.height <= expectedNineBArea
                  && (512...1536).contains(square.width) && (512...1536).contains(square.height)
                  && square.width.isMultiple(of: 32) && square.height.isMultiple(of: 32),
                  "large square canvas violated area/grid/minimum-side admission")
        let floor = ImageEditModelPolicy.cappedCanvas(width: 1536, height: 1536,
            maximumArea: 512 * 512)
        try check(floor?.width == 512 && floor?.height == 512,
                  "exact minimum viable canvas area was rejected or exceeded")
        for (w, h, area) in [(512, 512, 512 * 512 - 1), (512, 512, -1),
                              (513, 512, 768 * 512), (512, 513, 768 * 512),
                              (480, 512, 768 * 512), (512, 480, 768 * 512),
                              (1568, 512, 768 * 512), (512, 1568, 768 * 512),
                              (0, 512, 768 * 512), (512, -32, 768 * 512)] {
            try check(ImageEditModelPolicy.cappedCanvas(width: w, height: h, maximumArea: area) == nil,
                      "invalid direct canvas area/grid/bounds was admitted")
        }
        for (w, h) in [(96, 72), (1024, 768), (1312, 736), (512, 1024), (1600, 400)] {
            var fullSelection = ImageEditMask(width: w, height: h)
            fullSelection.values = [UInt8](repeating: 255, count: w * h)
            let crop = try ImageEditCrop(mask: fullSelection)
            let size = crop.renderSize(maxArea: ImageEditModelPolicy.maximumArea(
                for: .klein9B, installedLimit: 1536 * 1536, installedGB: 32))
            try check(size.width * size.height <= expectedNineBArea
                      && size.width % 32 == 0 && size.height % 32 == 0,
                      "actual portrait/landscape/panoramic edit crop exceeded the 9B area cap or row alignment")
        }
        let width = 96, height = 72
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            bytes[i * 4] = UInt8(i % 256)
            bytes[i * 4 + 1] = UInt8((i / width) * 3)
            bytes[i * 4 + 2] = 65
        }
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
                            shouldInterpolate: false, intent: .defaultIntent)!
        try await selectionProvenanceChecks(image: image)
        try await objectClickCycleChecks(image: image)
        try await externalPhotoSessionChecks(image: image)
        try await generativeRecolorContourChecks()
        try await generativeRecolorRoutingChecks()
        try await renderDiagnosticsChecks(image: image)
        try await asynchronousMaskChecks(image: image)
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil,
                                           sourceTier: .klein9B, editSeed: 417)
        try check(session.replacementTier == .klein9B && session.editModelBlocked,
                  "9B source was silently changed to an admitted 4B edit")
        try check(session.replacementQuality == .compact, "9B uses an unsupported 4B quality")
        session.mode = .recolor
        await session.waitForMaskRefresh()
        try check(session.editModelBlocked && !session.mode.requiresPrompt,
                  "recolor bypassed model admission or began requiring a prompt")
        session.mode = .modify
        await session.waitForMaskRefresh()
        try check(session.editModelBlocked, "material mode bypassed the 9B admission guard")
        session.replacementTier = .klein4B
        try check(!session.editModelBlocked && session.replacementQuality == .better,
                  "explicit 4B choice is not usable")
        try check(session.sourceTier == .klein9B && session.current.raster.pixels == bytes,
                  "edit model choice changed the source provenance or pixels")
        let admitted = try ImageEditSession(image: image, generationID: nil, sourceName: nil,
                                            sourceTier: .klein9B, canUse9BEdits: true, editSeed: 417)
        try check(!admitted.editModelBlocked && admitted.replacementTier == .klein9B,
                  "admitted 9B was blocked or substituted")
        admitted.prompt = "change color for the pink dress"
        let originalSelection = admitted.mask
        admitted.busy = true
        admitted.useSuggestedRecolor()
        try check(admitted.mode == .modify, "Recolor offer changed a busy session")
        admitted.busy = false
        admitted.useSuggestedRecolor()
        await admitted.waitForMaskRefresh()
        try check(admitted.mode == .recolor && admitted.recolorTarget == pink
                  && admitted.prompt.isEmpty && admitted.mask.values == originalSelection.values
                  && admitted.current.raster.pixels == bytes,
                  "Recolor offer failed to preserve selection/source or set target color")

        var mask = ImageEditMask(width: width, height: height)
        for y in 20..<54 { for x in 28..<67 { mask.values[y * width + x] = 255 } }
        session.changeSelection(mask, point: CGPoint(x: 0.5, y: 0.5))
        await session.waitForMaskRefresh()
        session.recolorTarget = ImageEditRecolorTarget(red: 0.55, green: 0.55, blue: 0.55)
        await session.waitForMaskRefresh()
        session.mode = .recolor
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values == mask.values,
                  "generative recolor changed the accepted selection footprint or alpha")
        for p in mask.values.indices where mask.values[p] > 0 {
            try check(session.effectiveMask.values[p] >= mask.values[p]
                      && session.generationMask.values[p] == 255,
                      "generative recolor reduced existing selection coverage")
        }
        var protected = ImageEditMask(width: width, height: height)
        protected.values[36 * width + 47] = 255
        session.protectSelection(protected, at: CGPoint(x: 0.5, y: 0.5))
        await session.waitForMaskRefresh()
        for mode in ImageEditSession.Mode.allCases {
            session.mode = mode
            await session.waitForMaskRefresh()
            try check(session.mask.values[36 * width + 47] == 0
                      && session.generationMask.values[36 * width + 47] == 0
                      && session.effectiveMask.values[36 * width + 47] == 0,
                      "mode switch allowed editing a protected pixel")
        }
        session.mode = .remove
        await session.waitForMaskRefresh()
        session.tool = .erase
        session.radius = 0.045
        session.stroke([CGPoint(x: 0.73, y: 0.5)])
        await session.waitForMaskRefresh()
        let excluded = session.manualExclusion.values
        try check(excluded.contains(255), "subtract did not record an exclusion")
        session.edgeSoftness = 24
        await session.waitForMaskRefresh()
        session.expandSelection()
        for i in excluded.indices where excluded[i] > 0 {
            try check(session.generationMask.values[i] == 0 && session.effectiveMask.values[i] == 0,
                      "expansion or removal margin refilled a manual exclusion")
        }
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.manualExclusion.values == excluded, "selection undo lost manual exclusions")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.manualExclusion.isEmpty && session.protection.values[36 * width + 47] > 0,
                  "subtract undo lost protection or failed to restore previous exclusions")
        try check(session.editSeed == 417, "selection, mode or undo changed retry seed")
        session.reject()
        await session.waitForMaskRefresh()
        try check(session.editSeed == 417, "discard changed retry seed")
        session.newVariant()
        let nextSeed = session.editSeed
        try check(nextSeed != 417, "explicit new variant retained its seed")
        session.busy = true
        session.newVariant()
        try check(session.editSeed == nextSeed, "new variant changed an in-flight seed")
        session.busy = false

        // Accepted versions carry the producing tier. Undo restores source
        // provenance without silently choosing another edit model or seed.
        let replay = GenerationReplay(rawPrompt: "test", effectivePrompt: "test", enhanceRequested: false,
                                      modelSelection: nil, loras: [], referenceCount: 0, referencePixelHashes: [])
        session.candidate = ImageEditSession.Candidate(raster: session.current.raster, image: image,
            request: GenerationRequest(tier: .klein4B), seed: nextSeed, runtime: nil,
            replay: replay, duration: 0)
        session.recordRenderDiagnostics(width: 1008, height: 1024, route: .instruction,
            attempt: 2, measuredMaximumArea: 1_032_192)
        session.accept(Generation(id: UUID(), imageFileName: "synthetic.png"))
        try check(session.sourceTier == .klein4B && session.editSeed == nextSeed && session.renderDiagnostics == nil,
                  "accepted source tier or stable seed was lost")
        session.moveVersion(-1)
        await session.waitForMaskRefresh()
        try check(session.sourceTier == .klein9B && session.replacementTier == .klein4B,
                  "history did not restore source provenance or silently changed edit model")
        session.moveVersion(1)
        await session.waitForMaskRefresh()
        try check(session.sourceTier == .klein4B, "redo lost accepted source provenance")

        let legacy = Data(#"{"version":1,"method":"recolor","sourcePixelSHA256":"source","maskSHA256":"mask","colorRGB":[0.8,0.1,0.2],"colourMatching":true,"sourceColourRGB":[0.2,0.3,0.4]}"#.utf8)
        let receipt = try JSONDecoder().decode(LocalImageEditReceipt.self, from: legacy)
        try check(receipt.method == "recolor" && receipt.isDeterministicRecolor && receipt.colorRGB == [0.8, 0.1, 0.2]
                  && receipt.colourMatching == true && receipt.sourceColourRGB == [0.2, 0.3, 0.4]
                  && receipt.editStrength == nil && receipt.editSeed == nil
                  && receipt.editModelTier == nil && receipt.sourceModelTier == nil,
                  "legacy CPU receipt failed backwards decoding")
        var newReceipt = receipt
        newReceipt.method = "masked-generation"
        newReceipt.editStrength = 0.75
        newReceipt.editSeed = UInt64.max
        newReceipt.editModelTier = "klein4B"
        newReceipt.sourceModelTier = "klein9B"
        newReceipt.referenceConditioning = "source"
        newReceipt.selectionBounds = [10, 20, 30, 40]
        newReceipt.generationMaskSHA256 = "working"
        let recovered = try JSONDecoder().decode(LocalImageEditReceipt.self,
                                                  from: JSONEncoder().encode(newReceipt))
        try check(recovered == newReceipt, "new receipt lost exact seed or model provenance")
    }

    @MainActor static func asynchronousMaskChecks(image: CGImage) async throws {
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil)
        session.mode = .remove
        var first = session.mask, latest = session.mask
        for y in 6..<min(15, first.height) { for x in 6..<min(15, first.width) {
            first.values[y * first.width + x] = 255
        } }
        for y in 18..<min(30, latest.height) { for x in 22..<min(35, latest.width) {
            latest.values[y * latest.width + x] = 255
        } }
        for _ in 0..<12 { session.changeSelection(first) }
        session.changeSelection(latest)
        try check(session.masksPending && session.effectiveMask.isEmpty,
            "selection synchronously derived full-image support on the main actor")
        await session.waitForMaskRefresh()
        let expected = latest.instructionBlend(protection: session.selectionProtection,
            operation: .remove, softness: 12)
        try check(!session.masksPending && session.effectiveMask.values == expected.values,
            "coalesced mask work published an obsolete selection")
        // Reset can retire an in-flight worker while new work begins. Its old
        // defer must not clear the replacement worker's pending flag or result.
        session.changeSelection(first)
        await Task.yield()
        session.cancelMaskRefresh()
        session.changeSelection(latest)
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values == expected.values && !session.masksPending,
            "cancelled mask worker overwrote a replacement revision")
        session.mode = .recolor; session.recolorTarget = ImageEditRecolorTarget(red: 0, green: 0, blue: 0)
        await session.waitForMaskRefresh()
        let support = session.maskImage
        session.prompt = "selected surface"
        await session.waitForMaskRefresh()
        try check(session.maskImage === support,
            "ordinary recolor text rebuilt target-independent support")
        print("PASS: asynchronous coalesced mask revision ordering, reset cancellation and support cache")
    }

    @MainActor static func renderDiagnosticsChecks(image: CGImage) async throws {
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil)
        try check(session.renderDiagnostics == nil, "new editor has stale execution diagnostics")
        session.beginRenderAttempt(route: .instruction, attempt: 1, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics?.width == nil && session.renderDiagnostics?.height == nil
                  && session.renderDiagnostics?.attempt == 1
                  && session.renderDiagnostics?.isBelowMeasuredCap == false,
                  "requested canvas was presented as an actual rendered result")
        session.recordRenderDiagnostics(width: 997, height: 1001, route: .instruction,
            attempt: 1, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics?.width == 997 && session.renderDiagnostics?.height == 1001
                  && session.renderDiagnostics?.renderedArea == 997_997
                  && session.renderDiagnostics?.isBelowMeasuredCap == true,
                  "decoded render size was replaced by normalized request/final dimensions")
        session.beginRenderAttempt(route: .maskedFallback, attempt: 3, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics?.route == .maskedFallback
                  && session.renderDiagnostics?.attempt == 3
                  && session.renderDiagnostics?.renderedArea == nil,
                  "retry reused a previous canvas or initial instruction route")
        session.recordRenderDiagnostics(width: 1008, height: 1024, route: .maskedFallback,
            attempt: 3, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics?.isBelowMeasuredCap == false,
                  "measured-cap canvas incorrectly warns about reduced resolution")
        session.reject()
        await session.waitForMaskRefresh()
        try check(session.renderDiagnostics == nil, "discard kept the preceding render diagnostics")
        session.recordRenderDiagnostics(width: 512, height: 512, route: .instruction,
            attempt: 2, measuredMaximumArea: 1_032_192)
        session.prompt = "synthetic description"
        await session.waitForMaskRefresh()
        try check(session.renderDiagnostics == nil, "new description kept a preceding attempt")
        session.recordRenderDiagnostics(width: 512, height: 512, route: .instruction,
            attempt: 2, measuredMaximumArea: 1_032_192)
        session.newVariant()
        try check(session.renderDiagnostics == nil, "new variant kept a preceding attempt")
        session.recordRenderDiagnostics(width: 512, height: 512, route: .instruction,
            attempt: 0, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics == nil, "invalid retry ordinal entered visible diagnostics")
        session.recordRenderDiagnostics(width: Int.max, height: 2, route: .instruction,
            attempt: 1, measuredMaximumArea: 1_032_192)
        try check(session.renderDiagnostics == nil, "invalid decoded area entered visible diagnostics")
    }

    @MainActor static func hairSelectionScopeChecks() async throws {
        // The selected hair and adjacent coat/background deliberately share
        // colour. A person matte must not turn that similarity into permission.
        let width = 96, height = 72
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var selected = ImageEditMask(width: width, height: height)
        var person = selected, protected = selected
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            for c in 0..<3 { bytes[p * 4 + c] = UInt8(80 + (x + y) % 17) }
            if x >= 24 && x < 74 && y >= 8 && y < 68 { person.values[p] = 255 }
            if x >= 28 && x < 65 && y >= 12 && y < 42 {
                selected.values[p] = x == 28 || y == 41 ? 72 : 255
            }
        } }
        let protectedPixel = 26 * width + 45, transparentPixel = 28 * width + 49
        protected.values[protectedPixel] = 255
        bytes[transparentPixel * 4 + 3] = 0
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let raster = try ImageEditRaster(image)
        let refined = try selected.personRefinedSupport(source: raster, protection: protected,
            support: selected, person: person, hair: true)
        for p in selected.values.indices {
            try check(refined.values[p] == (p == protectedPixel || p == transparentPixel ? 0 : selected.values[p]),
                      "person silhouette expanded hair or raised fractional strand coverage")
        }
        let session = try ImageEditSession(image: raster.image(), generationID: nil, sourceName: nil, editSeed: 81)
        session.mode = .recolor; session.recolorSubject = .hair
        session.recolorTarget = ImageEditRecolorTarget(red: 0.22, green: 0.11, blue: 0.055)
        session.applyObjectProposal(mask: selected, automaticProtection: protected,
            point: CGPoint(x: 0.45, y: 0.3))
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values.indices.allSatisfy {
            session.effectiveMask.values[$0] == ($0 == transparentPixel ? 0 : session.mask.values[$0])
        }, "session expanded/refined an already visible hair proposal a second time")
        let before = session.effectiveMask.values
        let generated = try generatedRecolorFixture(raster)
        let composite = try raster.instructionComposite(generated, selection: session.mask,
            protection: session.selectionProtection, operation: .modify, softness: 0,
            recolorMatte: session.effectiveMask)
        let result = composite.raster
        try check(composite.mask.values == session.effectiveMask.values,
                  "hair instruction composite changed the displayed strand coverage")
        for p in selected.values.indices {
            try check(result.pixels[p * 4 + 3] == raster.pixels[p * 4 + 3],
                      "hair instruction composite changed source transparency")
        }
        for p in selected.values.indices where session.effectiveMask.values[p] == 0 {
            try check((0..<4).allSatisfy { result.pixels[p * 4 + $0] == raster.pixels[p * 4 + $0] },
                      "hair recolor changed an unselected face, garment or background pixel")
        }
        session.recolorTarget = ImageEditRecolorTarget(red: 0.9, green: 0.89, blue: 0.85)
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values == before, "hair picker change accumulated mask growth")
        session.tool = .erase
        session.stroke([CGPoint(x: 0.45, y: 0.3)])
        await session.waitForMaskRefresh()
        for p in session.manualExclusion.values.indices where session.manualExclusion.values[p] > 0 {
            try check(session.effectiveMask.values[p] == 0, "hair refresh repainted explicitly subtracted pixels")
        }
        var invisible = ImageEditMask(width: width, height: height)
        invisible.values[transparentPixel] = 255
        session.changeSelection(invisible)
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.isEmpty && session.generationMask.isEmpty,
                  "small-image transparent selection acquired render permission without a person matte")
    }

    static func generatedRecolorFixture(_ source: ImageEditRaster) throws -> CGImage {
        var generated = source
        for p in 0..<(source.width * source.height) {
            generated.pixels[p * 4] = 210
            generated.pixels[p * 4 + 1] = 45
            generated.pixels[p * 4 + 2] = 105
            generated.pixels[p * 4 + 3] = 255
        }
        return try generated.image()
    }

    @MainActor static func generativeRecolorContourChecks() async throws {
        // A complete visible selection contains an independently known opaque
        // object and its mixed contour, followed by an unselected neighbour.
        // Recolor must keep that fractional contour without inventing permission.
        let width = 96, height = 64
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var selection = ImageEditMask(width: width, height: height), protection = selection
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            let shade: UInt8 = x >= 24 && x <= 70 ? UInt8(72 + y % 9)
                : x == 71 ? 112 : x == 72 ? 152 : 190
            for c in 0..<3 { bytes[p * 4 + c] = shade }
            if y >= 8 && y < 56 {
                if x >= 24 && x <= 70 { selection.values[p] = 255 }
                if x == 71 { selection.values[p] = 160 }
                if x == 72 { selection.values[p] = 64 }
            }
        } }
        protection.values[30 * width + 70] = 255
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil,
            sourceTier: .klein4B, editSeed: 81)
        session.recolorTarget = ImageEditRecolorTarget(red: 0.2, green: 0.45, blue: 0.3)
        await session.waitForMaskRefresh()
        session.mode = .recolor
        await session.waitForMaskRefresh()
        session.edgeSoftness = 0
        await session.waitForMaskRefresh()
        session.changeSelection(selection, protection: protection)
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values[20 * width + 70] == 255
                  && session.effectiveMask.values[20 * width + 71] == 160
                  && session.effectiveMask.values[20 * width + 72] == 64,
                  "instruction recolor left the opaque/antialiased object contour uncoloured")
        try check(session.effectiveMask.values.contains { $0 > 0 && $0 < 255 },
                  "instruction recolor contour has no antialiased transition at softness zero")
        try check(session.effectiveMask.values[30 * width + 70] == 0
                  && session.effectiveMask.values[20 * width + 75] == 0,
                  "instruction recolor contour spilled into protection or beyond bounded support")
        let generated = try generatedRecolorFixture(session.current.raster)
        let composite = try session.current.raster.instructionComposite(generated, selection: session.mask,
            protection: session.selectionProtection, operation: .modify, softness: 0,
            recolorMatte: session.effectiveMask)
        let result = composite.raster
        let candidate = try ImageEditRaster(generated)
        try check(composite.mask.values == session.effectiveMask.values,
                  "instruction recolor composite changed displayed fractional coverage")
        for p in selection.values.indices {
            try check(result.pixels[p * 4 + 3] == bytes[p * 4 + 3],
                      "instruction recolor changed source alpha")
            let alpha = Double(session.effectiveMask.values[p]) / 255
            for c in 0..<3 {
                let expected = UInt8((Double(bytes[p * 4 + c]) * (1 - alpha)
                    + Double(candidate.pixels[p * 4 + c]) * alpha).rounded())
                try check(result.pixels[p * 4 + c] == expected,
                          "instruction recolor did not composite exact fractional selection alpha")
            }
        }
        try check(result.pixels[20 * width * 4 + 70 * 4 + 1] != bytes[20 * width * 4 + 70 * 4 + 1],
                  "instruction recolor did not apply its displayed object contour")
        for p in selection.values.indices where session.effectiveMask.values[p] == 0 {
            try check(Array(result.pixels[p * 4..<p * 4 + 4]) == Array(bytes[p * 4..<p * 4 + 4]),
                      "instruction recolor modified a pixel outside displayed support")
        }
        let support = session.effectiveMask.values
        session.recolorTarget = ImageEditRecolorTarget(red: 0.45, green: 0.3, blue: 0.2)
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.values == support,
                  "generative picker change moved its displayed contour")
    }

    @MainActor static func generativeRecolorRoutingChecks() async throws {
        let width = 96, height = 72
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var selection = ImageEditMask(width: width, height: height), protection = selection
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            let grey: UInt8 = x >= 24 && x < 72 && y >= 18 && y < 56 ? 0 : 175
            for c in 0..<3 { bytes[p * 4 + c] = grey }
            if x >= 26 && x < 70 && y >= 20 && y < 54 { selection.values[p] = 255 }
        } }
        let protectedPixel = 36 * width + 69
        protection.values[protectedPixel] = 255
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil,
            sourceTier: .klein9B, canUse9BEdits: false, editSeed: 719)
        session.mode = .recolor
        await session.waitForMaskRefresh()
        session.changeSelection(selection, protection: protection)
        await session.waitForMaskRefresh()
        try check(session.editModelBlocked, "clipped-black-to-white session bypassed model admission")
        try check(session.effectiveMask.values[36 * width + 25] == 0,
                  "generative recolor expanded into an unselected dark neighbouring border")
        try check(session.generationMask.values[protectedPixel] == 0
                  && session.effectiveMask.values[protectedPixel] == 0
                  && session.selectionProtection.values[protectedPixel] == 255,
                  "dark recolor refinement escaped explicit protection")
        try check(session.generationMask.values == session.mask.values,
                  "instruction recolor replaced the raw selection with a blurred garment matte")
        for p in session.mask.values.indices where session.mask.values[p] == 255 {
            try check(session.effectiveMask.values[p] == 255,
                      "instruction recolor softens opaque selected fabric")
        }
        session.replacementTier = .klein4B
        try check(!session.editModelBlocked, "explicit admitted 4B generative recolor remains blocked")
        session.recolorTarget = ImageEditRecolorTarget(red: 0, green: 0, blue: 0)
        await session.waitForMaskRefresh()
        session.clearSelection()
        await session.waitForMaskRefresh()
        try check(session.effectiveMask.isEmpty && session.generationMask.isEmpty,
                  "empty selection retained render permission")
    }

    @MainActor static func externalPhotoSessionChecks(image: CGImage) async throws {
        let session = try ImageEditSession(image: image, generationID: nil,
            sourceName: "synthetic-photo.heic", sourceTier: nil, editSeed: 719)
        try check(session.current.generationID == nil && session.sourceIDs.isEmpty
                  && session.sourceNames == ["synthetic-photo.heic"] && session.sourceTier == nil
                  && session.replacementTier == .klein4B,
                  "external photo fabricated Gallery/model provenance or lost its filename")
        session.tool = .rectangle
        session.stroke([CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.6, y: 0.7)])
        await session.waitForMaskRefresh()
        try check(!session.effectiveMask.isEmpty, "nil-ID photo cannot be selected")
        let before = session.current.raster
        let replacementBytes = [UInt8](repeating: 200, count: image.width * image.height * 4)
        let replacement = CGImage(width: image.width, height: image.height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(replacementBytes) as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let edited = try before.composite(replacement, mask: session.effectiveMask)
        for i in session.effectiveMask.values.indices where session.effectiveMask.values[i] == 0 {
            try check(Array(edited.pixels[i * 4..<i * 4 + 4]) == Array(before.pixels[i * 4..<i * 4 + 4]),
                      "external-photo apply changed unselected pixels")
        }
        var replay = GenerationReplay(rawPrompt: "Synthetic change", effectivePrompt: "Synthetic change",
            enhanceRequested: false, modelSelection: nil, loras: [], referenceCount: 1,
            referencePixelHashes: [String(repeating: "a", count: 64)])
        replay.localEdit = LocalImageEditReceipt(method: "masked-generation",
            sourcePixelSHA256: String(repeating: "a", count: 64), maskSHA256: String(repeating: "b", count: 64),
            parentGenerationID: session.current.generationID, pointX: nil, pointY: nil, colorRGB: nil,
            editMode: "modify", editModelTier: "klein4B", sourceModelTier: session.sourceTier?.rawValue)
        let decoded = try JSONDecoder().decode(GenerationReplay.self, from: JSONEncoder().encode(replay))
        try check(decoded == replay && decoded.localEdit?.parentGenerationID == nil
                  && decoded.localEdit?.sourceModelTier == nil,
                  "nil-ID photo replay invented or lost optional provenance")
        try check(!replay.forgetParentGenerations([UUID()]), "privacy cleanup changed a nil-parent replay")
        session.candidate = ImageEditSession.Candidate(raster: edited, image: try edited.image(),
            request: GenerationRequest(tier: .klein4B), seed: 719, runtime: nil, replay: replay, duration: 0)
        let savedID = UUID()
        session.accept(Generation(id: savedID, imageFileName: "synthetic-edit.png"))
        try check(session.current.generationID == savedID && session.sourceIDs == [savedID]
                  && session.sourceNames == ["synthetic-photo.heic", "synthetic-edit.png"]
                  && session.sourceTier == .klein4B && session.candidate == nil && session.canUndo,
                  "first saved photo edit failed to acquire Gallery identity/history/privacy keys")
        session.moveVersion(-1)
        await session.waitForMaskRefresh()
        try check(session.current.generationID == nil && session.sourceTier == nil
                  && session.current.raster.pixels == before.pixels && session.canRedo
                  && session.sourceIDs.contains(savedID),
                  "photo Undo lost its original pixels/nil provenance or saved-child privacy link")
        session.moveVersion(1)
        await session.waitForMaskRefresh()
        try check(session.current.generationID == savedID && session.current.raster.pixels == edited.pixels,
                  "photo Redo failed to restore the accepted edit")
    }

    @MainActor static func objectClickCycleChecks(image: CGImage) async throws {
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil)
        session.tool = .object
        let empty = session.mask
        var part = empty
        for y in 25..<45 { for x in 25..<45 { part.values[y * image.width + x] = 255 } }
        let whole = part.expanded(by: 8)
        let point = CGPoint(x: 0.36, y: 0.49)
        try check(!session.wantsWholeObject(at: point) && session.wantsWholeObject(at: point, shift: true),
                  "a new object click must start with part; Shift must start with whole")
        session.changeSelection(empty, point: point)
        await session.waitForMaskRefresh()
        session.applyObjectProposal(mask: part, automaticProtection: empty, point: point)
        await session.waitForMaskRefresh()
        try check(session.wantsWholeObject(at: point) && session.wantsWholeObject(at: point, shift: true),
                  "repeating a part click did not request the whole object")
        try check(session.wantsWholeObject(at: CGPoint(x: point.x + 2 / Double(image.width), y: point.y)),
                  "small pointer jitter unexpectedly starts a new part selection")
        try check(!session.wantsWholeObject(at: CGPoint(x: 0.8, y: 0.8)),
                  "clicking a different spot unexpectedly starts with whole object")
        session.changeSelection(empty, point: point)
        await session.waitForMaskRefresh()
        session.applyObjectProposal(mask: whole, automaticProtection: empty, point: point, wholeObject: true)
        await session.waitForMaskRefresh()
        try check(!session.wantsWholeObject(at: point) && !session.wantsWholeObject(at: point, shift: true),
                  "repeating a whole-object click did not return to part")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.mask.values == part.values && session.wantsWholeObject(at: point),
                  "Undo did not restore the previous part and its click cycle")
        session.expandSelection()
        try check(!session.wantsWholeObject(at: point), "manual expansion retained stale part/whole click state")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.wantsWholeObject(at: point), "Undo expansion did not restore the object click state")
        session.clearSelection()
        await session.waitForMaskRefresh()
        try check(!session.wantsWholeObject(at: point), "Clear retained stale object click state")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.wantsWholeObject(at: point), "Undo Clear did not restore the object click state")
        session.tool = .brush
        session.tool = .object
        try check(!session.wantsWholeObject(at: point), "changing tools retained an obsolete click cycle")
        session.applyObjectProposal(mask: part, automaticProtection: empty, point: point)
        await session.waitForMaskRefresh()
        session.versions.append(session.current)
        session.moveVersion(1)
        await session.waitForMaskRefresh()
        try check(!session.wantsWholeObject(at: point) && session.mask.isEmpty,
                  "changing the source version retained object click state")
    }

    @MainActor static func selectionProvenanceChecks(image: CGImage) async throws {
        let w = image.width, h = image.height
        let session = try ImageEditSession(image: image, generationID: nil, sourceName: nil, editSeed: 719)
        let empty = ImageEditMask(width: w, height: h)
        var first = empty, second = empty
        for y in 24..<48 {
            for x in 16..<36 { first.values[y * w + x] = 255 }
            for x in 52..<72 { second.values[y * w + x] = 255 }
        }
        var explicitProtection = empty, explicitExclusion = empty
        let protectedPixel = 32 * w + 59, excludedPixel = 34 * w + 61
        explicitProtection.values[protectedPixel] = 255
        explicitExclusion.values[excludedPixel] = 255
        session.changeSelection(first, point: CGPoint(x: 0.25, y: 0.5),
            protection: explicitProtection, manualExclusion: explicitExclusion, automaticProtection: second)
            await session.waitForMaskRefresh()
        let firstSnapshot = session.mask.values
        // The VM begins an asynchronous object request with an empty selection,
        // captures Undo once, and clears only the previous inferred neighbours.
        session.changeSelection(empty, recordUndo: true, automaticProtection: empty)
        await session.waitForMaskRefresh()
        session.applyObjectProposal(mask: second, automaticProtection: first, point: CGPoint(x: 0.65, y: 0.5))
        await session.waitForMaskRefresh()
        try check(session.mask.values[36 * w + 65] == 255
                  && session.automaticProtection.values == first.values,
                  "old automatic protection blocked a newly intentional target")
        try check(session.protection.values == explicitProtection.values
                  && session.manualExclusion.values == explicitExclusion.values,
                  "new object click silently cleared manual protection or subtraction")
        for mode in ImageEditSession.Mode.allCases {
            session.mode = mode
            await session.waitForMaskRefresh()
            for i in session.mask.values.indices
                where first.values[i] > 0 || explicitProtection.values[i] > 0 || explicitExclusion.values[i] > 0 {
                try check(session.mask.values[i] == 0 && session.generationMask.values[i] == 0
                          && session.effectiveMask.values[i] == 0,
                          "mode/removal margin refilled a forbidden neighbour or manual exclusion")
            }
        }
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.mask.values == firstSnapshot && session.automaticProtection.values == second.values
                  && session.protection.values == explicitProtection.values
                  && session.manualExclusion.values == explicitExclusion.values
                  && session.point == CGPoint(x: 0.25, y: 0.5),
                  "selection Undo failed to restore automatic and manual protection separately")
        session.mode = .remove
        await session.waitForMaskRefresh()
        session.edgeSoftness = 32
        await session.waitForMaskRefresh()
        session.expandSelection()
        for i in session.mask.values.indices
            where second.values[i] > 0 || explicitProtection.values[i] > 0 || explicitExclusion.values[i] > 0 {
            try check(session.effectiveMask.values[i] == 0 && session.generationMask.values[i] == 0,
                      "explicit expansion escaped preserved automatic/manual protection")
        }
        session.clearSelection()
        await session.waitForMaskRefresh()
        try check(session.mask.isEmpty && session.automaticProtection.isEmpty && session.protection.isEmpty
                  && session.manualExclusion.isEmpty && session.effectiveMask.isEmpty,
                  "Clear failed to reset all four selection layers")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(!session.mask.isEmpty && session.automaticProtection.values == second.values
                  && session.protection.values == explicitProtection.values
                  && session.manualExclusion.values == explicitExclusion.values,
                  "Clear Undo lost protection provenance")
        try check(session.editSeed == 719, "object selection/protection operations changed retry seed")
    }
}
#endif
