import Foundation
import CoreGraphics
import Flux2Core
import MLX
import Darwin

/// Output of one generation: the image plus the prompt the engine ACTUALLY used. `usedPrompt`
/// is set only when "Enhance prompt" rewrote it (so the gallery can reveal the rewrite); nil
/// otherwise (no enhancement happened, or I2I where enhancement is disabled).
struct GenerationOutput: Sendable {
    let image: CGImage
    let usedPrompt: String?
    let modelRuntime: ModelRuntimeSnapshot
    var replay: GenerationReplay? = nil
}

/// Everything needed for one generation. Sendable so it can cross the actor boundary.
struct GenerationRequest: Sendable {
    var prompt: String
    var tier: ModelTier
    var quant: Flux2QuantizationConfig
    var width: Int = 1024
    var height: Int = 1024
    var steps: Int
    var guidance: Float
    var seed: UInt64?
    /// LoRAs to fuse, in list order (no count cap; deltas sum, so order is cosmetic).
    var loras: [LoRAUse] = []
    var upsamplePrompt: Bool = false
    /// The render-quality preset's rawValue (for the gallery record / Details). nil = old/unset.
    var quality: String? = nil
    // I2I metadata (paths stored in the gallery record; actual CGImages passed separately
    // to generate()). Up to 4 references — we call generate(mode:) directly (the
    // generateImageToImage convenience wrapper caps at 3; the model spec allows 4).
    var referenceImagePaths: [String]? = nil
    var modelSelection: ModelBundleSelection? = nil
    /// The prompt is already composed; these fields restore the editable subject on Remix.
    var characterSheet: CharacterSheetSettings? = nil
    var characterSheetSubject: String? = nil
    var regionComposition: RegionComposition? = nil

    /// The transformer file this request's quant resolves to — used to gate the download
    /// (a queued item carries its own baked quant, so derive the variant from THAT, not the
    /// tier default, or a "Best/bf16" item would be checked against the qint8 file).
    var modelComponents: [ImportableComponent] {
        let transformer: ImportableComponent = tier == .klein9B ? .transformer9B
            : quant.transformer == .bf16 ? .transformer4BBF16 : .transformer4B
        let four = quant.textEncoder == .mlx4bit || quant.textEncoder == .mlx6bit
        let encoder: ImportableComponent = tier == .klein9B ? (four ? .qwen8B4bit : .qwen8B) : (four ? .qwen4B4bit : .qwen4B)
        return [transformer, encoder, .vae]
    }
}

/// Validate the original request before the ordinary engine can clamp or rewrite it.
/// A present, invalid Region must never silently become an ordinary generation.
enum RegionGenerationPolicy {
    static func validateOriginalRequest(_ request: GenerationRequest, referenceCount: Int,
        hasEdit: Bool, previewEachStep: Bool, previewEveryStep: Bool, hasCheckpoint: Bool) throws {
        guard let composition = request.regionComposition else { return }
        let prompts = try composition.effectivePrompts(globalPrompt: request.prompt)
        guard request.tier == .klein4B || request.tier == .klein9B,
              request.width == composition.canvasWidth, request.height == composition.canvasHeight,
              (1...20).contains(request.steps), request.guidance == 1,
              referenceCount == 0, (request.referenceImagePaths ?? []).isEmpty,
              !hasEdit, !previewEachStep, !previewEveryStep, !hasCheckpoint,
              request.loras.isEmpty, !request.upsamplePrompt,
              request.characterSheet == nil, request.characterSheetSubject == nil,
              !prompts.contains(where: { $0.contains("[IMG]") }),
              request.tier != .klein9B || (request.quant.transformer == .qint8
                  && request.quant.textEncoder == .mlx4bit && request.quality == QualityPreset.compact.rawValue)
        else { throw RegionValidationError.invalidRecipe }
    }
}

/// Checks only at settled pipeline boundaries; it never unloads a live MLX graph.
private final class RegionExecutionGuard: @unchecked Sendable {
    private let lock = NSLock()
    private let started = ProcessInfo.processInfo.systemUptime
    private let maximumBytes: Int
    private var lastSample: TimeInterval = 0
    private var samples: [(time: TimeInterval, swap: UInt64)] = []

    init() throws {
        maximumBytes = min(21 * 1_073_741_824, Int(Double(ProcessInfo.processInfo.physicalMemory) * 0.75))
        try check()
    }
    func check() throws {
        try Task.checkCancellation()
        lock.lock(); defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - started <= 1_800 else { throw RegionResourceError.stopped }
        guard now - lastSample >= 0.5 else { return }
        let initial = lastSample == 0
        lastSample = now
        var pressure: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &size, nil, 0) == 0,
              [1, 2, 4].contains(pressure) else { throw RegionResourceError.stopped }
        let usedSwap = try Self.swap()
        let footprint = TelemetryService.footprintGB() * 1_073_741_824
        guard pressure != 4, !initial || pressure == 1, footprint > 0, footprint <= Double(maximumBytes),
              Memory.activeMemory <= maximumBytes else { throw RegionResourceError.stopped }
        samples.removeAll { now - $0.time > 120 }
        let minimum = samples.map(\.swap).min() ?? usedSwap
        samples.append((now, usedSwap))
        if pressure >= 2, usedSwap > minimum, usedSwap - minimum >= 512 * 1_048_576 {
            throw RegionResourceError.stopped
        }
    }
    private static func swap() throws -> UInt64 {
        var value = xsw_usage(); var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &value, &size, nil, 0) == 0 else { throw RegionResourceError.stopped }
        return value.xsu_used
    }
}

private enum RegionResourceError: LocalizedError {
    case stopped
    var errorDescription: String? {
        L10n.tr("Region stopped because its time or memory safety limit was reached, or system telemetry became unavailable.")
    }
}

enum FluxEngineError: LocalizedError {
    case notLoaded
    case busy

    var errorDescription: String? {
        switch self {
        case .notLoaded: return L10n.tr("Model not loaded.")
        case .busy: return L10n.tr("Engine is busy generating.")
        }
    }
}

/// The heart of the app: a single long-lived `Flux2Pipeline` wrapped in an actor.
///
/// Being an actor serializes generation, tier-switching, LoRA loading and memory
/// freeing for free — you can never generate while switching tiers. Holds at most
/// ONE model resident (32 GB budget); switching tiers unloads the previous one.
actor FluxEngine {
    private var pipeline: Flux2Pipeline?
    private(set) var loadedTier: ModelTier?
    private var loadedSelection: ModelBundleSelection?
    private(set) var loadedQuant: Flux2QuantizationConfig?
    /// Fusion identity: the requested LoRAUse plus a content stamp (size + mtime), so
    /// overwriting a .safetensors with a retrained file of the same name is detected and
    /// forces a clean weight reload. Kept out of LoRAUse so gallery records stay
    /// pure path/name/scale.
    private struct FusedLoRA: Hashable {
        let use: LoRAUse
        let stamp: String
    }
    private static func fileStamp(_ path: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return "\(size)-\(mtime)"
    }

    /// The LoRA set currently FUSED into the resident transformer weights.
    private var appliedLoRAs: [FusedLoRA] = []
    private var busy = false   // true during a generation; blocks teardown (actor-reentrancy guard)
    /// True while a VLM Describe is holding the process-global MLX buffer pool. The VLM runs
    /// OUTSIDE this actor (via FluxTextEncoders.shared), so begin/endExternalOperation set this
    /// around it; freeMemory() honors it so an idle/manual/cross-tab unload can't clear the pool mid-describe.
    private var describing = false
    private var externalOperation: AppOperationGate.Lease?

    var isLoaded: Bool { pipeline != nil }

    func holdsArtifact(_ id: String) -> Bool {
        busy || describing || loadedSelection?.references.contains(where: { $0.id == id }) == true
    }

    private var externalOwner: UUID?

    /// Acquire ownership before teardown; retain it through every suspension and pool flush.
    /// Only the returned token may release this operation, including after a cancelled caller.
    func beginExternalOperation() -> UUID? {
        guard !busy, !describing,
              let operation = try? AppOperationGate.shared.beginOperation() else { return nil }
        let owner = UUID()
        externalOwner = owner
        externalOperation = operation
        describing = true
        return owner
    }

    func beginVisionOperation() async -> UUID? {
        guard let owner = beginExternalOperation() else { return nil }
        await tearDown()
        return owner
    }

    func endExternalOperation(_ owner: UUID) {
        guard describing, externalOwner == owner else { return }
        // A completed Swift task can still leave submitted Metal work in flight.
        // Drain both streams while this owner still excludes generation/teardown.
        MLX.Stream.gpu.synchronize()
        MLX.Stream.cpu.synchronize()
        Memory.clearCache()
        externalOwner = nil
        describing = false
        externalOperation?.finish()
        externalOperation = nil
    }

    /// Whether the RESIDENT pipeline already matches a request (tier AND quant) — the honest
    /// "will generate() start stepping right away or load weights first" signal for telemetry.
    func isResident(tier: ModelTier, quant: Flux2QuantizationConfig, selection: ModelBundleSelection? = nil) -> Bool {
        tier != .klein9B && holdsWeights(tier: tier, quant: quant, selection: selection)
    }

    /// Whether weights matching the request are held in memory, including the 9B transformer
    /// kept between renders (which still reloads its encoder first): the status pill's "in memory".
    func holdsWeights(tier: ModelTier, quant: Flux2QuantizationConfig, selection: ModelBundleSelection? = nil) -> Bool {
        pipeline != nil && loadedTier == tier && sameQuant(loadedQuant, quant)
            && (loadedSelection == nil && selection == nil || selection.map { loadedSelection?.matchesIdentity($0) == true } == true)
    }

    // MARK: Loading / tier switching

    /// Ensure a pipeline matching `tier` + `quant` is loaded; reuse if already matching,
    /// otherwise unload the previous model first (memory budget allows only one).
    /// Private: must only be called from generate(), which already holds `busy`.
    private func ensureLoaded(
        tier: ModelTier,
        quant: Flux2QuantizationConfig,
        selection: ModelBundleSelection,
        hfToken: String?,
        onDownload: @escaping @Sendable (Double, String) -> Void = { _, _ in }
    ) async throws {
        // Klein generation unloads Qwen after encoding but retains its transformer.
        // Reusing 9B would load the next Qwen alongside the ~18 GB transformer,
        // causing severe paging on a 32 GB Mac. Release that pipeline BEFORE the
        // next encoder load. Idle residency and the 15-minute unload timer remain.
        if tier != .klein9B, pipeline != nil, loadedTier == tier, sameQuant(loadedQuant, quant), loadedSelection?.matchesIdentity(selection) == true {
            return
        }
        // Different tier/quant (or nothing loaded) → tear the old one down FIRST.
        // Must use tearDown() (no busy-guard), NOT freeMemory() — generate() holds `busy`,
        // and freeMemory() would no-op, skipping clearAll() and leaking the old model.
        if pipeline != nil {
            AppLog.info("Preparing model; releasing previous pipeline")
            await tearDown()
        }

        let p = Flux2Pipeline(
            model: tier.flux2Model,
            quantization: quant,
            memoryOptimization: MemoryOptimizationConfig.recommended(forRAMGB: ModelRegistry.systemRAMGB),
            hfToken: hfToken,
            modelPaths: try ModelsLibrary.resolve(selection)
        )
        try await p.loadModels(progressCallback: onDownload)
        pipeline = p
        loadedTier = tier
        loadedQuant = quant
        loadedSelection = selection
        appliedLoRAs = []
    }

    /// Pure admission shared by generation and recording dependencies. The
    /// returned request is exactly the object supplied to the native pipeline.
    nonisolated static func admittedRequest(_ original: GenerationRequest,
        referenceCount: Int, isLocalEdit: Bool, hasEditMask: Bool,
        installedGB: Int = SystemRAM.installedGB) throws -> GenerationRequest {
        var req = original
        // Ordinary generation uses the VAE×patch /16 grid. Region and local editing have
        // separately validated /32 canvases; RGBA display normalization handles row stride.
        let sizeGrain = isLocalEdit || hasEditMask || req.regionComposition != nil ? 32 : ReferenceSize.grain
        req.width = ReferenceSize.snap(req.width, grain: sizeGrain)
        req.height = ReferenceSize.snap(req.height, grain: sizeGrain)
        // The Steps control's 1…50 range (GenerateViewModel.maxSteps): a corrupt recipe must
        // never hand the scheduler a non-positive or unbounded step count.
        req.steps = min(50, max(1, req.steps))
        if referenceCount > 0 { req.upsamplePrompt = false }
        if req.characterSheet != nil { req.upsamplePrompt = false }

        // Hard memory floor (belt-and-braces — the VM clamps too): on <16 GB the GPU aborts
        // (mlx::core::gpu::check_error throw → SIGABRT) above ~0.8 MP. Clamp so NO path
        // (queue, inline-edited task, restored recipe) can OOM-crash the app.
        let installedLimit = ReferenceSize.maxArea(forInstalledGB: installedGB)
        let maxArea = !isLocalEdit && !hasEditMask ? installedLimit
            : ImageEditModelPolicy.maximumArea(for: req.tier, installedLimit: installedLimit,
                installedGB: installedGB, maskedGeneration: hasEditMask)
        if req.width > 0, req.height > 0, req.width * req.height > maxArea {
            let capped = ReferenceSize.capped(width: req.width, height: req.height,
                                              maxArea: maxArea, grain: sizeGrain)
            let cw = capped.width, ch = capped.height
            req.width = cw
            req.height = ch
        }

        if isLocalEdit || hasEditMask {
            guard let canvas = ImageEditModelPolicy.cappedCanvas(
                width: req.width, height: req.height, maximumArea: maxArea) else {
                throw GenerationInputError(code: 7, message: L10n.message("The local-edit canvas exceeds the available memory limit."))
            }
            req.width = canvas.width
            req.height = canvas.height
        }

        return req
    }

    // MARK: Generation

    func generate(
        _ req: GenerationRequest,
        hfToken: String?,
        referenceImages: [CGImage] = [],   // empty → T2I; 1–4 → I2I (passed separately to keep GenerationRequest Sendable)
        isLocalEdit: Bool = false,        // instruction edits retain edit admission/canvas bounds without a model mask
        editMask: CGImage? = nil,          // transient grayscale selection, never stored as a reference
        editOptions: Flux2Inpaint.Options? = nil,
        onDownload: @escaping @Sendable (Double, String) -> Void = { _, _ in },
        onStep: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
        previewEachStep: Bool = false,   // live preview: VAE-decode + onCheckpoint at a checkpoint interval
        previewEveryStep: Bool = false,  // when previewEachStep: decode EVERY step (interval 1) vs once at ~75%
        onCheckpoint: @escaping @Sendable (Int, CGImage) -> Void = { _, _ in }
    ) async throws -> GenerationOutput {
        try AppRuntime.requireExternalExecution()
        try RegionGenerationPolicy.validateOriginalRequest(req, referenceCount: referenceImages.count,
            hasEdit: isLocalEdit || editMask != nil || editOptions != nil, previewEachStep: previewEachStep,
            previewEveryStep: previewEveryStep, hasCheckpoint: previewEachStep)
        if editOptions != nil, editMask == nil {
            throw GenerationInputError(code: 4, message: L10n.message("Local-edit options require a selection."))
        }
        if isLocalEdit || editMask != nil {
            guard req.tier == .klein4B || (req.tier == .klein9B && ImageEditModelPolicy.canEditNineB(installedGB: SystemRAM.installedGB)) else {
                throw GenerationInputError(code: 3, message: L10n.message("Klein 9B editing requires a verified path and at least 32 GB of memory. Choose Klein 4B explicitly to continue."))
            }
            if req.tier == .klein9B {
                guard req.quant.transformer == .qint8, req.quant.textEncoder == .mlx4bit,
                      req.quality == QualityPreset.compact.rawValue else {
                    throw GenerationInputError(code: 6, message: L10n.message("Klein 9B editing uses Compact quality: an 8-bit image model and a 4-bit text encoder."))
                }
            }
            guard referenceImages.count == 1 else {
                throw GenerationInputError(code: 2, message: L10n.message("A local edit requires one source image and a matching grayscale selection."))
            }
            if let editMask {
                guard editMask.width == referenceImages[0].width,
                      editMask.height == referenceImages[0].height,
                      editMask.bitsPerPixel == 8, editMask.colorSpace?.model == .monochrome else {
                    throw GenerationInputError(code: 2, message: L10n.message("A local edit requires one source image and a matching grayscale selection."))
                }
            }
        }
        // Block while a VLM Describe holds the process-global MLX pool too — the Queue "Run all"
        // path isn't UI-gated against describe, and running a denoise/VAE-decode (or a tier-switch
        // tearDown→clearCache) on the pool the VLM is using corrupts buffers / SIGABRTs.
        let operation = try AppOperationGate.shared.beginOperation()
        defer { operation.finish() }
        guard !busy, !describing else { throw FluxEngineError.busy }
        busy = true
        defer { busy = false }

        let requestedSelection = try req.modelSelection ?? ModelsLibrary.selection(components: req.modelComponents)
        let selection = try ModelsLibrary.described(requestedSelection)
        guard selection.references.map(\.component) == req.modelComponents else { throw ExternalModelError.changed }
        _ = try ModelsLibrary.resolve(selection)

        // Hard safety override. The engine's "Klein I2I with upsampling" branch loads the
        // Mistral-Small 24 GB VLM, which swap-freezes a 32 GB Mac (and re-downloads 24 GB
        // first). Blocked HERE (not only in the UI) so no UI change can reopen the
        // freeze. The other Mistral door, interpretImagePaths, is not part of
        // GenerationRequest — every engine call below passes a nil literal.
        let req = try Self.admittedRequest(req, referenceCount: referenceImages.count,
            isLocalEdit: isLocalEdit, hasEditMask: editMask != nil)

        // Recheck after ordinary RAM/canvas normalization: spatial coordinates bind to this canvas.
        try RegionGenerationPolicy.validateOriginalRequest(req, referenceCount: referenceImages.count,
            hasEdit: isLocalEdit || editMask != nil || editOptions != nil, previewEachStep: previewEachStep,
            previewEveryStep: previewEveryStep, hasCheckpoint: previewEachStep)
        let regionConfiguration = try req.regionComposition.map { composition in
            try Flux2RegionConfiguration(algorithm: composition.algorithm, regions: composition.regions.map {
                try Flux2RegionDescriptor(prompt: $0.prompt, box: $0.box)
            })
        }
        let effectiveRegionPrompt = try req.regionComposition?.effectiveGlobalPrompt(globalPrompt: req.prompt)
        let regionGuard = try regionConfiguration.map { _ in try RegionExecutionGuard() }
        let previousMemoryLimit = regionConfiguration == nil ? nil : Memory.memoryLimit
        if regionConfiguration != nil {
            Memory.memoryLimit = min(Memory.memoryLimit, 20 * 1_073_741_824,
                Int(Double(ProcessInfo.processInfo.physicalMemory) * 0.70))
        }
        defer { if let previousMemoryLimit { Memory.memoryLimit = previousMemoryLimit } }

        // The engine FUSES LoRAs into the transformer weights and cannot unfuse them
        // (LoRAManager.clearWeightsAfterFusion: "cannot be unfused without reloading the base
        // model"); unloadAllLoRAs() only clears bookkeeping. So when the resident weights carry
        // a different LoRA SET (file, scale, or count) than requested, reload clean weights
        // from disk first — otherwise old LoRAs stay baked in (off/removed), stack with new
        // ones (switch), or merge twice (scale change). Compared as Sets: deltas SUM, so
        // slot order doesn't matter and a reorder must not cost a ~50 s reload.
        // Belt-and-braces dedupe by file: fusing the same adapter twice doubles its effect.
        var replayLoRAs: [LoRAUse] = []
        for use in req.loras {
            guard use.scale.isFinite else { throw GenerationInputError(code: 1, message: L10n.message("LoRA scale must be finite.")) }
            let hash = try FileDigest.sha256(URL(fileURLWithPath: use.path))
            if let expected = use.sha256, expected != hash { throw ExternalModelError.changed }
            replayLoRAs.append(LoRAUse(path: use.path, name: use.name, scale: use.scale, sha256: hash))
        }
        var replay = GenerationReplay(rawPrompt: req.prompt, effectivePrompt: req.prompt,
            enhanceRequested: req.upsamplePrompt, modelSelection: selection, loras: replayLoRAs,
            referenceCount: referenceImages.count, referencePixelHashes: try referenceImages.map(FileDigest.pixels))
        replay.regionComposition = req.regionComposition
        var seenPaths = Set<String>()
        let wantLoRAs = replayLoRAs.filter { seenPaths.insert($0.path).inserted }
        let wantFused = wantLoRAs.map { FusedLoRA(use: $0, stamp: Self.fileStamp($0.path)) }
        let loraChanged = Set(wantFused) != Set(appliedLoRAs)
        if loraChanged, !appliedLoRAs.isEmpty, pipeline != nil {
            AppLog.info("LoRA selection changed — reloading clean model weights")
            await tearDown()
        }

        do {
            try await ensureLoaded(tier: req.tier, quant: req.quant, selection: selection, hfToken: hfToken, onDownload: onDownload)
            guard let pipeline else { throw FluxEngineError.notLoaded }

            // Fuse the requested set when it isn't already in the weights. (After the teardown
            // above appliedLoRAs is empty again, so this also performs the post-reload merge.
            // Sequential loadLoRA is safe: each merge applies only its own deltas — net A+B.)
            if Set(wantFused) != Set(appliedLoRAs) {
                pipeline.unloadAllLoRAs()
                appliedLoRAs = []
                for lora in wantFused {
                    let applied = try pipeline.loadLoRA(LoRAConfig(filePath: lora.use.path, scale: lora.use.scale))
                    guard applied.numLayers > 0 else { throw FluxEngineError.notLoaded }
                    // Recorded ONE BY ONE so a throw on the NEXT adapter leaves the bookkeeping
                    // truthful (non-empty partial set) — the teardown gate above then reloads
                    // clean weights on the next request instead of doubling the baked adapter.
                    appliedLoRAs.append(lora)
                    AppLog.info("LoRA fused")
                }
            }

            // Live preview: the engine VAE-decodes the latents every `checkpointInterval` steps
            // and hands a CGImage to onCheckpoint. Early Klein steps are pure noise mush, so by
            // default interval = steps-1 = ONE preview at the second-to-last step (75% for 4 steps),
            // the first moment it reads as an image, for a single extra VAE decode. previewEveryStep
            // sets interval = 1 (a frame after EVERY step, incl. the noisy early ones, at the cost
            // of one extra VAE decode per step).
            let checkpointInterval: Int? = previewEachStep ? (previewEveryStep ? 1 : max(1, req.steps - 1)) : nil
            // Normalise the preview frame to 32-bit RGBA too, so live preview doesn't tear on screen.
            let checkpointCallback: (@Sendable (Int, CGImage) -> Void)? = previewEachStep
                ? { @Sendable step, img in onCheckpoint(step, Self.displayNormalized(img)) }
                : nil

            if !referenceImages.isEmpty {
                // Call the lower-level generate(mode:) directly instead of generateImageToImage():
                // the convenience wrapper hard-caps refs at 3 (`guard images.count <= 3`), but the
                // model spec is 4 (Flux2Config.maxReferenceImages == 4) and this public path has NO
                // such guard — it routes straight to the per-image reference encoder. interpretImagePaths
                // stays nil here too (Mistral fuse; tools/check_mistral_fuses.sh checks every call site).
                // Upsampling is forced off for I2I above, so there is no enhanced prompt to reveal.
                if editMask != nil {
                    let result = try await pipeline.generateWithResult(
                        mode: .imageToImage(images: referenceImages, mask: editMask),
                        prompt: req.prompt, interpretImagePaths: nil,
                        height: req.height, width: req.width, steps: req.steps,
                        guidance: req.guidance, seed: req.seed, upsamplePrompt: false,
                        inpaintOptions: editOptions,
                        checkpointInterval: checkpointInterval,
                        onProgress: onStep, onCheckpoint: checkpointCallback)
                    try Task.checkCancellation()
                    return GenerationOutput(image: Self.displayNormalized(result.image), usedPrompt: result.usedPrompt,
                        modelRuntime: try runtimeSnapshot(selection: selection, quant: req.quant), replay: replay)
                }
                let result = try await pipeline.generate(
                    mode: .imageToImage(images: referenceImages, mask: editMask),
                    prompt: req.prompt,
                    interpretImagePaths: nil,
                    height: req.height,
                    width: req.width,
                    steps: req.steps,
                    guidance: req.guidance,
                    seed: req.seed,
                    upsamplePrompt: req.upsamplePrompt,
                    checkpointInterval: checkpointInterval,
                    onProgress: onStep,
                    onCheckpoint: checkpointCallback
                )
                try Task.checkCancellation()
                return GenerationOutput(image: Self.displayNormalized(result), usedPrompt: nil,
                                        modelRuntime: try runtimeSnapshot(selection: selection, quant: req.quant), replay: replay)
            } else {
                // T2I via the *WithResult* variant: identical params to generateTextToImage (a nil
                // image-interpret path — the Mistral fuse, kept at every call site), so the image is
                // produced exactly the same way. It additionally returns the prompt the engine actually
                // used, so the UI can REVEAL what "Enhance prompt" rewrote it to.
                let r = try await pipeline.generateTextToImageWithResult(
                    prompt: effectiveRegionPrompt ?? req.prompt,
                    interpretImagePaths: nil,
                    height: req.height,
                    width: req.width,
                    steps: req.steps,
                    guidance: req.guidance,
                    seed: req.seed,
                    upsamplePrompt: req.upsamplePrompt,
                    regionConfiguration: regionConfiguration,
                    regionExecutionCheckpoint: regionGuard.map { guardState in
                        { @Sendable in try guardState.check() }
                    },
                    checkpointInterval: checkpointInterval,
                    onProgress: onStep,
                    onCheckpoint: checkpointCallback
                )
                let enhanced = (r.wasUpsampled && !r.usedPrompt.isEmpty && r.usedPrompt != r.originalPrompt)
                    ? r.usedPrompt : nil
                replay.effectivePrompt = effectiveRegionPrompt ?? enhanced ?? req.prompt
                let output = GenerationOutput(image: Self.displayNormalized(r.image), usedPrompt: enhanced,
                    modelRuntime: try runtimeSnapshot(selection: selection, quant: req.quant), replay: replay)
                // Region releases its transformer before VAE decode. Release the remaining encoder/
                // VAE references too, keeping app residency and LoRA bookkeeping honest.
                if regionConfiguration != nil {
                    await tearDown()
                    try Task.checkCancellation()
                }
                return output
            }
        } catch {
            // External storage can disappear between validation and lazy tensor loading.
            // Never reuse a pipeline whose load/generation failed partway through.
            await tearDown()
            throw error
        }
    }

    private func runtimeSnapshot(selection: ModelBundleSelection, quant: Flux2QuantizationConfig) throws -> ModelRuntimeSnapshot {
        guard let transformer = selection.transformer.details, let encoder = selection.encoder.details,
              let vae = selection.vae.details,
              transformer.tensorSchemaVerified, encoder.tensorSchemaVerified, vae.tensorSchemaVerified else {
            throw ExternalModelError.incomplete
        }
        // The pinned loader converts BFL BF16 tensors to F16. Quanto sources are
        // dequantized to F16 then quantized to native MLX with the requested bits.
        let transformerPrecision = quant.transformer == .bf16
            ? transformer.storedPrecision.replacingOccurrences(of: "BF16", with: "F16")
            : "MLX affine \(quant.transformer.bits)-bit · group \(quant.transformer.groupSize)"
        return ModelRuntimeSnapshot(selection: selection, transformerPrecision: transformerPrecision,
                                    encoderPrecision: encoder.storedPrecision, vaePrecision: vae.storedPrecision)
    }

    /// Re-render the engine's CGImage into the standard 32-bit premultiplied RGBA format.
    /// The pipeline returns a 24-bit (bitsPerPixel 24, alpha none, row stride = width×3) image —
    /// an unusual format that the GPU display layer uploads with a misaligned row stride at some
    /// widths (e.g. 720, 736), painting horizontal tear bands ON SCREEN. The underlying pixels are
    /// correct (mlx-swift asArray copies tight logical data; the saved PNG is fine), so this is a
    /// pure display-format fix: 32-bit RGBA is what CoreAnimation/Metal handle natively at ANY
    /// width. Normalising once here makes the canvas, gallery thumbnails, save and drag-out all
    /// robust regardless of size. Returns the original on the (unexpected) failure path.
    nonisolated static func displayNormalized(_ img: CGImage) -> CGImage {
        let w = img.width, h = img.height
        guard w > 0, h > 0,
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return img }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? img
    }

    // MARK: Memory

    /// Public "free memory" action. No-op (returns false) while a generation OR a VLM describe
    /// is in flight — you can't tear down a pipeline / clear the global MLX pool from under
    /// either. Returns true if it actually unloaded.
    @discardableResult
    func freeMemory() async -> Bool {
        guard !busy, !describing else { return false }
        // Hold `busy` across tearDown's suspension points (clearAll awaits unloadTextEncoder).
        // Without it the actor is reentrant here: a generate() entering mid-teardown would see
        // busy==false, pass its guard, and ensureLoaded would early-return on the still-non-nil
        // pipeline that clearAll is gutting → crash / garbage render. With the flag, that
        // concurrent generate() throws .busy instead.
        busy = true
        defer { busy = false }
        await tearDown()
        return true
    }

    /// Actually unload the resident model + clear MLX caches. Private + NO busy-guard, so it
    /// can run during a tier switch inside generate() (which holds `busy`).
    private func tearDown() async {
        // eval([]), used by the engine dependency, evaluates no arrays and is not
        // a device fence. Join submitted work before dropping its model owners;
        // quitting can otherwise destroy MLX/Metal state beneath that work.
        // The app and its engine use only the default GPU and CPU streams.
        MLX.Stream.gpu.synchronize()
        MLX.Stream.cpu.synchronize()
        await pipeline?.clearAll()
        pipeline = nil
        loadedTier = nil
        loadedQuant = nil
        loadedSelection = nil
        appliedLoRAs = []
        MLX.Stream.gpu.synchronize()
        MLX.Stream.cpu.synchronize()
        Memory.clearCache()
    }

    // MARK: Helpers

    private func sameQuant(_ a: Flux2QuantizationConfig?, _ b: Flux2QuantizationConfig) -> Bool {
        guard let a else { return false }
        return a.transformer == b.transformer && a.textEncoder == b.textEncoder
    }
}

private struct GenerationInputError: LocalizedError, CustomNSError {
    let code: Int
    let message: L10n.Message
    static var errorDomain: String { "GenerationInput" }
    var errorCode: Int { code }
    var errorDescription: String? { L10n.tr(message) }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
}
