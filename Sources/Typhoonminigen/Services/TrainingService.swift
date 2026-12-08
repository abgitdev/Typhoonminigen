import Foundation
import CoreGraphics
import ImageIO
import AppKit
import CryptoKit
import MLX
import Flux2Core
import FluxTextEncoders

/// Drives a LoRA training RUN through the pinned engine's clean GUI API, OUTSIDE the
/// FluxEngine actor (exactly like `DescribeService` runs the VLM). The proven recipe:
/// `LoRATrainingHelper.prepareTrainingDataMemoryOptimized` (load VAE → encode → unload →
/// load text encoder → encode → unload) → `loadTransformerForTraining` (the ~8 GB
/// non-distilled base, from its selected local path) → `TrainingSession.start` (runs the
/// trainer synchronously).
///
/// GPU single-flight (training and image generation must never be resident together in 32 GB)
/// is owned by the CALLER (`TrainingViewModel.startRun`), which claims the engine with
/// `engine.beginVisionOperation()` before calling in — the same bracket the Describe path uses.
enum TrainingService {

    enum Phase: Sendable { case preparing, loadingModel, previewing }

    enum TrainingError: LocalizedError {
        case notEnoughImages(Int)
        var errorDescription: String? {
            switch self {
            case .notEnoughImages(let n):
                return L10n.tr("Need at least 4 images to train — found \(n).")
            }
        }
    }

    // MARK: - Folder → training images

    /// Load a folder of images into the engine's `TrainingImage`s, picking up a sibling
    /// `<name>.txt` caption if present. Requires at least 4 images.
    ///
    /// Decodes DOWNSAMPLED via ImageIO, not full-res NSImage: a 12 MP photo decoded whole is
    /// ~48 MB, and a full dataset of those would stay pinned through the ~8 GB base-transformer
    /// load — the training path's biggest avoidable allocation. `maxPixel` should be 2× the run's
    /// training resolution: the engine's `resizeToValidDimensions` still does the exact final fit,
    /// and the 2× headroom keeps that step a quality downscale (never an upscale).
    /// `kCGImageSourceCreateThumbnailWithTransform` bakes the EXIF orientation into the pixels,
    /// matching how NSImage renders it.
    ///
    /// Returns the loaded images PLUS the filenames that failed to decode. A truncated JPEG must
    /// not vanish without a trace ("24 images" silently training on 23), so every drop is
    /// logged with a reason AND handed back so the callers' phase line can say
    /// "23 of 24 images loaded (1 unreadable — see Logs)".
    static func loadImages(from folder: URL, maxPixel: Int)
        throws -> (images: [LoRATrainingHelper.TrainingImage], unreadable: [String]) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                   options: [.skipsHiddenFiles])) ?? []
        var out: [LoRATrainingHelper.TrainingImage] = []
        var unreadable: [String] = []
        for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where WorkshopDatasetService.imageExtensions.contains(url.pathExtension.lowercased()) {
            // Per-image pool: ImageIO's transient decode buffers die with the iteration,
            // not accumulated across the whole batch.
            autoreleasepool {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixel)
                ]
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    AppLog.error("Training: 1 image skipped — unreadable image header")
                    unreadable.append(url.lastPathComponent)
                    return
                }
                guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                    AppLog.error("Training: 1 image skipped — image data failed to decode")
                    unreadable.append(url.lastPathComponent)
                    return
                }
                let txt = url.deletingPathExtension().appendingPathExtension("txt")
                let caption = (try? String(contentsOf: txt, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                out.append(.init(filename: url.lastPathComponent, image: cg, caption: caption))
            }
        }
        guard out.count >= 4 else { throw TrainingError.notEnoughImages(out.count) }
        return (images: out, unreadable: unreadable)
    }

    // MARK: - Live training run

    /// Events streamed from a real training run. Pre-training progress (`phase`) comes from this
    /// service; everything from `status` on comes from the engine's `TrainingObserver` (via `RunObserver`).
    enum RunEvent: Sendable {
        case phase(Phase, String)            // preparing / loadingModel / previewing, with a message
        case status(String)                  // engine TrainingStatus rawValue (running/paused/checkpointing/…)
        case step(Int, Int, Float)           // step, totalSteps, loss
        case checkpoint(Int, URL)            // step, checkpoint directory
        case validation(Int, [URL])          // step, validation image URLs
        case paused(Int)                     // paused at step
        case resumed(Int)                    // resumed at step
        case finished(Bool, String)          // success, message
        case notice(String)
    }

    /// Drive a REAL training run through the engine's GUI API. Reads the frozen dataset + the run's
    /// locked parameters, maps them to `SimpleLoRAConfig`, and runs with validation, checkpoints
    /// and DOP. The `session` (created + observed by the caller, `@unchecked Sendable`) is what
    /// the caller uses to pause/resume/stop. The GPU must already be claimed by the caller.
    static func runTraining(
        run: TrainingRun,
        session: TrainingSession,
        onPhase: @escaping @Sendable (Phase, String) -> Void,
        onNotice: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws {
        try AppRuntime.requireExternalExecution()
        onPhase(.preparing, L10n.tr("Reading images…"))
        let params = run.params
        let tier = run.tier
        let trigger = run.triggerWord
        let outputDir = run.outputDir
        let datasetDir = run.datasetDir

        try await Task.detached(priority: .userInitiated) {
            // Clear STALE `.pause`/`.stop` control files left by a previous life of the app. The
            // engine's TrainingController signals pause/stop via marker files in outputDir and only
            // removes them in notifyFinished — quit the app while paused (or right after Stop) and
            // the marker SURVIVES, so the next Resume would run the whole multi-minute
            // prepare/encode/base-load only to instantly re-pause or self-stop at the first loop
            // check. The engine's CLI calls this before every start; mirror it. Safe against a
            // legitimate Stop pressed during THIS prep: `session.stop()` also sets the controller's
            // in-memory `_stopRequested` flag, which file cleanup can't touch. (`.checkpoint` needs
            // no cleanup — the engine deletes that marker itself the moment it reads it.)
            TrainingController.cleanupControlFiles(outputDir: outputDir)

            try await session.controller.preparationBarrier()
            let selection = try ModelsLibrary.selection(components: ModelSetupCatalog.training(tier))
            let paths = try ModelsLibrary.resolve(selection)
            let previewQuality = (try? ModelsLibrary.preferences.read().qualities[tier.rawValue]).flatMap(QualityPreset.init(rawValue:)) ?? tier.defaultQuality
            let previewSelection = try? ModelsLibrary.selection(tier: tier, quality: previewQuality)
            let previewPaths = previewSelection.flatMap { try? ModelsLibrary.resolve($0) }
            if previewPaths == nil, !params.validationPrompts.isEmpty {
                onNotice(L10n.tr("Validation previews skipped: the selected image model is unavailable. Training can continue."))
            }
            // Build the frozen configuration before allocating the base transformer.
            // The session renders baseline/validation with training owners released.
            // Map the locked params → engine config.
            var cfg = SimpleLoRAConfig(outputDir: outputDir)
            cfg.rank = params.rank
            cfg.alpha = params.alpha
            cfg.learningRate = params.learningRate
            cfg.weightDecay = params.weightDecay
            cfg.maxSteps = params.maxSteps
            cfg.batchSize = params.batchSize
            cfg.gradientAccumulationSteps = params.gradientAccumulationSteps
            cfg.saveEveryNSteps = params.saveEveryNSteps
            cfg.logEveryNSteps = 1
            cfg.timestepSampling = SimpleLoRAConfig.TimestepSamplingMode(rawValue: params.timestepSampling.rawValue) ?? .balanced
            cfg.lossWeighting = SimpleLoRAConfig.LossWeightingMode(rawValue: params.lossWeighting.rawValue) ?? .bellShaped
            cfg.gradientCheckpointing = true        // MANDATORY (without it the 4B graph OOMs at 76 GB)
            cfg.triggerWord = trigger
            cfg.dopEnabled = params.dopEnabled
            cfg.dopMultiplier = params.dopMultiplier
            cfg.dopPreservationClass = params.dopClass
            cfg.validationEveryNSteps = params.validationEveryNSteps
            cfg.validationSeed = params.validationSeed
            // Validation generates previews via the inference pipeline → needs the DISTILLED model.
            // If it isn't installed, SKIP validation so training still completes on a base-only
            // setup. Otherwise the engine throws "transformer weights not found" mid-run.
            let hi = params.maxResolution >= 1024
            cfg.validationModelPaths = previewPaths
            cfg.validationQuantization = tier.quantConfig(for: previewQuality)
            cfg.validationPrompts = previewPaths != nil
                ? params.validationPrompts.map { vp in
                    // [trigger] placeholder (one convention with Generate prompts): substitute
                    // the real trigger app-side and turn the engine's prepend OFF for that
                    // prompt, so the trigger can sit mid-sentence. No placeholder → the
                    // stored applyTrigger toggle decides.
                    let resolved = TriggerPlaceholder.resolve(
                        in: vp.prompt, triggers: trigger.isEmpty ? [] : [trigger])
                    return SimpleLoRAConfig.ValidationPromptConfig(
                        prompt: resolved, is512: !hi, is1024: hi,
                        applyTrigger: resolved != vp.prompt ? false : vp.applyTrigger,
                        // Per-prompt seed override; the run seed stays the default.
                        seed: vp.seed ?? params.validationSeed)
                  }
                : []

            let datasetIdentity: TrainingProvenance
            if let original = run.provenance {
                try original.verify(dataset: datasetDir)
                datasetIdentity = original
            } else {
                datasetIdentity = try TrainingProvenance.capture(dataset: datasetDir, origin: "legacy-continuation-observation")
            }
            let resume = TrainingState.findLatestCheckpoint(in: outputDir)
            if let resume, try supersedeStalePreviewRequest(in: resume.stateURL.deletingLastPathComponent(),
                                                            step: resume.step, config: cfg, modelType: tier.flux2Model) {
                onNotice(L10n.tr("Part of training was skipped. Check the run details."))
            }
            var receipt = TrainingExecutionReceipt(sessionID: run.runtime.sessionID ?? UUID(), runID: run.id, dataset: datasetIdentity,
                params: params, trigger: trigger, models: selection, validationModels: previewSelection,
                appVersion: AppVersion.current + " (" + AppVersion.build + ")",
                appRevision: BuildIdentity.app,
                engineRevision: BuildIdentity.engine,
                capturedAt: Date())
            receipt.resumedStep = resume?.step
            receipt.weightsOnlyResume = run.weightsOnlyResume == true
            if let resume {
                let directory = resume.stateURL.deletingLastPathComponent()
                let files = ["training_state.json", "lora.safetensors", "optimizer_state.safetensors",
                             "accumulated_gradients.safetensors", "validation_request.json"].filter {
                    FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
                }
                receipt.resumedCheckpoint = try TrainingProvenance.capture(dataset: directory, origin: "resume-checkpoint", selectedFiles: files)
            }
            let helper = LoRATrainingHelper()
            let kleinVariant: KleinVariant = tier == .klein9B ? .klein9B : .klein4B
            let teLoader: @Sendable () async throws -> any TrainingTextEncoder = {
                try await loadTextEncoder(variant: kleinVariant, path: paths.textEncoder)
            }

            // Decode INSIDE this task, downsampled to 2× the training resolution (see loadImages),
            // then release the bitmaps (`images = []`) the moment latents + embeddings exist —
            // BEFORE the ~8 GB base transformer loads. The engine only needs the pixels during
            // prepare; the caption re-key below works from the lightweight filename/caption pairs.
            let loaded = try loadImages(from: datasetDir,        // frozen dataset + sibling .txt captions
                                        maxPixel: params.maxResolution * 2)
            var images = loaded.images
            try datasetIdentity.verify(dataset: datasetDir)
            receipt.loadedImageNames = images.map(\.filename)
            receipt.skippedImageNames = loaded.unreadable
            try receipt.save(in: outputDir)
            // A drop here is otherwise invisible ("24 images" trains on 23): loadImages already
            // logged each unreadable file, this phase line makes the shrunken count VISIBLE in the
            // run UI (handleRunEvent mirrors it into runtime.message, so it also persists).
            if !loaded.unreadable.isEmpty {
                onNotice(L10n.tr("\(loaded.unreadable.count) unreadable training images were skipped."))
                onPhase(.preparing, L10n.tr("\(images.count) of \(images.count + loaded.unreadable.count) images loaded (\(loaded.unreadable.count) unreadable — see Logs)"))
            }
            let captionPairs = images.map { (filename: $0.filename, caption: $0.caption) }

            // PHASE 1+2 — encode latents (VAE) + embeddings (text encoder), each loaded then unloaded.
            onPhase(.preparing, L10n.tr("Encoding dataset…"))
            let (latents, embeddings) = try await helper.prepareTrainingDataMemoryOptimized(
                images: images,
                vaeLoader: { try await loadVAE(path: paths.vae) },
                textEncoderLoader: teLoader,
                triggerWord: trigger,
                maxResolution: params.maxResolution,
                control: session.controller,
                progressCallback: { phase, _, _ in onPhase(.preparing, phase) })
            images = []   // the latents replace the bitmaps — free them before the base load

            // CRITICAL caption↔image pairing: `embeddings` comes back keyed by CAPTION TEXT, but
            // the engine's training loop pairs each latent to its caption BY IMAGE FILENAME
            // (SimpleLoRATrainer.findCaption → embeddings[filename]). With distinct
            // per-image captions every lookup misses and the loop silently falls
            // back to `embeddings.keys.first`, training ALL images against one
            // arbitrary caption. Re-key by filename so each latent resolves to its
            // OWN caption. (App-side workaround; the engine is not forked.)
            var embeddingsByFilename: [String: CachedEmbeddingEntry] = [:]
            for pair in captionPairs {
                let full = trigger.isEmpty ? pair.caption : "\(trigger), \(pair.caption)"
                if let entry = embeddings[full] { embeddingsByFilename[pair.filename] = entry }
            }

            try await session.controller.preparationBarrier()
            // Each training segment owns its lazy DOP encoder. A preview must not
            // retain the previous segment's encoder through a suspended closure.
            let teFactory: TrainingSession.TextEncoderFactory?
            if params.dopEnabled {
                teFactory = { helper.createLazyTextEncoderClosure(loader: teLoader) }
            } else {
                teFactory = nil
            }
            let transformerLoader: TrainingSession.TransformerLoader = {
                try await session.controller.preparationBarrier()
                onPhase(.loadingModel, L10n.tr("Loading base model…"))
                let transformer = try await helper.loadTransformerForTraining(
                    modelType: tier.flux2Model, weightsPath: paths.transformer)
                try await session.controller.preparationBarrier()
                return transformer
            }

            // start() blocks synchronously on this thread; the observer (already attached by the caller,
            // held strongly by the caller) reports progress. resumeMode .autoResume → fresh when no
            // checkpoint exists, resumes from the latest on a re-launch / resume.
            guard TrainingState.findLatestCheckpoint(in: outputDir)?.step == receipt.resumedStep else { throw DataMigration.Failure.conflict }
            if let resume, let original = receipt.resumedCheckpoint { try original.verify(dataset: resume.stateURL.deletingLastPathComponent()) }
            try await session.start(
                config: cfg,
                modelType: tier.flux2Model,
                resumeMode: .autoResume,
                transformerLoader: transformerLoader,
                cachedLatents: latents,
                cachedEmbeddings: embeddingsByFilename,
                textEncoderFactory: teFactory,
                weightsOnlyResume: run.weightsOnlyResume == true)
        }.value
    }

    // MARK: - Checkpoint preview request

    /// The engine commits a checkpoint's preview work as `validation_request.json` and refuses
    /// to resume when that request was made for another preview setup: a changed quality, a
    /// moved or relinked model, or a preview model that is no longer available. Such a request
    /// can never be honoured, so Resume/Extend would fail forever. Like a fresh run, the session
    /// uses the current setup and the stale request is removed. Checkpoint weights, optimizer
    /// and state stay untouched; already rendered previews stay listed in `validation_images.json`.
    /// Returns true when unfinished preview work was dropped. File IO — call OFF the main actor.
    static func supersedeStalePreviewRequest(in checkpoint: URL, step: Int, config: SimpleLoRAConfig,
                                             modelType: Flux2Model) throws -> Bool {
        struct StoredRequest: Decodable {
            struct Image: Decodable { let fileName: String }
            let version: Int
            let step: Int
            let configurationDigest: String
            let expectedImages: [Image]
        }
        let fm = FileManager.default
        let file = checkpoint.appendingPathComponent("validation_request.json")
        guard fm.fileExists(atPath: file.path) else { return false }
        // An unreadable request would make the engine fail the same way; it is stale too.
        let stored = try? JSONDecoder().decode(StoredRequest.self, from: Data(contentsOf: file))
        if let stored, stored.version == 1, stored.step == step,
           stored.configurationDigest == (try previewRequestDigest(config: config, modelType: modelType)) {
            return false   // same setup: the engine finishes any outstanding preview itself
        }
        let rendered = (try? Data(contentsOf: checkpoint.appendingPathComponent("validation_images.json")))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let finished = stored.map { Set($0.expectedImages.map(\.fileName)).isSubset(of: rendered) } ?? false
        try fm.removeItem(at: file)
        return !finished
    }

    /// The engine's preview-request identity (`TrainingPreviewRequest.configurationDigest`).
    /// Must stay byte-for-byte equal to the engine; `check_training_ownership` compares them.
    static func previewRequestDigest(config: SimpleLoRAConfig, modelType: Flux2Model) throws -> String {
        let prompts: [[String: Any]] = config.validationPrompts.map { prompt in
            ["prompt": prompt.prompt, "is512": prompt.is512, "is1024": prompt.is1024,
             "applyTrigger": prompt.applyTrigger, "seed": String(prompt.seed ?? config.validationSeed),
             "referenceImage": prompt.referenceImage?.standardizedFileURL.path ?? ""]
        }
        let quantizationEncoder = JSONEncoder()
        quantizationEncoder.outputFormatting = [.sortedKeys]
        let quantization = try quantizationEncoder.encode(config.validationQuantization ?? .balanced)
        let paths = config.validationModelPaths
        let identity: [String: Any] = [
            "model": modelType.rawValue, "prompts": prompts,
            "trigger": config.triggerWord ?? "", "steps": config.validationSteps,
            "quantization": String(decoding: quantization, as: UTF8.self),
            "transformer": paths?.transformer.standardizedFileURL.path ?? "",
            "textEncoder": paths?.textEncoder.standardizedFileURL.path ?? "",
            "vae": paths?.vae.standardizedFileURL.path ?? ""
        ]
        let data = try JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Forge support

    /// Base (training) and preview model availability for the training screens. Validating the
    /// registry lists folders, takes the catalog lock and reads every safetensors header — on a
    /// NAS or external disk that is slow — so it runs OFF the main actor, never in a view body.
    static func modelReadiness(tier: ModelTier) async -> (base: Bool, preview: Bool) {
        await Task.detached(priority: .userInitiated) {
            (base: baseModelPresent(tier: tier), preview: validationModelPresent(tier: tier))
        }.value
    }

    /// Are the explicitly selected training components available, including the BASE
    /// transformer and text encoder? Missing components must be set up in Models.
    private static func baseModelPresent(tier: ModelTier) -> Bool {
        (try? ModelsLibrary.selection(components: ModelSetupCatalog.training(tier))) != nil
    }

    /// Whether the tier's DISTILLED inference model is on disk. Validation PREVIEWS are generated by
    /// the inference pipeline (Flux2Pipeline), which needs the distilled transformer + encoder — NOT the
    /// training base. When it's absent, training still runs fine but validation must be skipped (the engine
    /// would otherwise throw "transformer weights not found"). The base is what training itself uses.
    private static func validationModelPresent(tier: ModelTier) -> Bool {
        let quality = (try? ModelsLibrary.preferences.read().qualities[tier.rawValue]).flatMap(QualityPreset.init(rawValue:)) ?? tier.defaultQuality
        return (try? ModelsLibrary.selection(tier: tier, quality: quality)) != nil
    }

    /// Planning estimate in GiB, derived from limited historical 512px/GC observations.
    /// Resolution/DOP increments are heuristics, not measurements of the selected run.
    /// Rank, batch size, dataset caching and validation can change the actual peak.
    /// Retain these conservative floors; passing the gate is not a memory guarantee.
    static func estimatedPeakGB(tier: ModelTier, resolution: Int, dopEnabled: Bool) -> Int {
        let base = tier == .klein9B ? 34 : 22          // Conservative historical floors; not a measurement of this run.
        let resBump = resolution >= 1024 ? 6 : (resolution >= 768 ? 3 : 0)
        let dopBump = dopEnabled ? 4 : 0               // DOP keeps the ~4 GB text encoder co-resident during training
        return base + resBump + dopBump
    }

    /// HARD RAM gate: a training whose estimated peak exceeds physical RAM can freeze the machine
    /// (observed with 9B on 32 GB) — macOS swap cannot absorb a working set this hot. Blocks
    /// forge, Start, Resume, Extend and the queue. Big-RAM Macs (Studio 64 GB+) pass untouched.
    static func exceedsPhysicalRAM(tier: ModelTier, resolution: Int, dopEnabled: Bool) -> Bool {
        let installed = SystemRAM.installedGB
        return estimatedPeakGB(tier: tier, resolution: resolution, dopEnabled: dopEnabled) > installed
    }

    /// Step number of a `checkpoint_NNNNNN` directory.
    private static func checkpointStep(_ dir: URL) -> Int? { Int(dir.lastPathComponent.split(separator: "_").last ?? "") }

    /// Delete the (large, resume-only) optimizer states from a finished run's checkpoints. The LoRA
    /// weights (`lora.safetensors`) stay — checkpoints remain reviewable + publishable — saving ~370 MB
    /// per checkpoint. With `keepLatest` the NEWEST checkpoint's state survives so "Extend training"
    /// can resume with AdamW momentum intact (without it the engine resumes with fresh momentum).
    static func trimOptimizerStates(in outputDir: URL, keepLatest: Bool = false) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) else { return }
        let checkpoints = entries.filter { $0.lastPathComponent.hasPrefix("checkpoint_") && (try? StoredPath.child($0.lastPathComponent, in: outputDir)) != nil }
        let latestStep = checkpoints.compactMap(checkpointStep).max()
        for dir in checkpoints {
            if keepLatest, let s = checkpointStep(dir), s == latestStep { continue }
            try? fm.removeItem(at: dir.appendingPathComponent("optimizer_state.safetensors"))
        }
    }

    /// Rolling checkpoint retention ("keep last N"): strip the HEAVY files — `lora.safetensors`,
    /// `optimizer_state.safetensors` and `training_state.json` — from every checkpoint dir older
    /// than the newest `keep`, so multi-checkpoint overnight runs don't fill the disk. Validation
    /// PNGs are NEVER touched, so the compare matrix stays complete end-to-end. Exempt from
    /// pruning: the steps in `exempt` (the published checkpoint) and the checkpoint nearest the
    /// engine's best-loss step (read from the newest `training_state.json`). `training_state.json` goes WITH the weights
    /// so the engine's resume-from-latest can never land on a weightless checkpoint. Distinct from
    /// `trimOptimizerStates` (the post-run optimizer-only trim) — this runs DURING the run and
    /// removes the weights too. Returns the bytes freed. File IO — call OFF the main actor.
    @discardableResult
    static func pruneCheckpoints(in outputDir: URL, keepLast keep: Int, exempt: Set<Int>) -> Int64 {
        guard keep > 0 else { return 0 }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: outputDir, includingPropertiesForKeys: nil) else { return 0 }
        let checkpoints = entries.filter { $0.lastPathComponent.hasPrefix("checkpoint_") && (try? StoredPath.child($0.lastPathComponent, in: outputDir)) != nil }
            .compactMap { dir in checkpointStep(dir).map { (step: $0, dir: dir) } }
            .sorted { $0.step > $1.step }                      // newest first
        guard checkpoints.count > keep else { return 0 }
        var protected = Set(checkpoints.prefix(keep).map(\.step)).union(exempt)
        // Best-loss exemption: it's often the checkpoint worth publishing later.
        struct StateProbe: Decodable { let bestLossStep: Int? }
        if let newest = checkpoints.first,
           let data = try? Data(contentsOf: newest.dir.appendingPathComponent("training_state.json")),
           let probe = try? JSONDecoder().decode(StateProbe.self, from: data),
           let best = probe.bestLossStep,
           // Checkpoints exist only every saveEveryNSteps, so the best-loss STEP is rarely one:
           // keep the newest checkpoint at or before it — the saved weights closest to the best loss.
           let nearest = checkpoints.map(\.step).filter({ $0 <= best }).max() {
            protected.insert(nearest)
        }
        var freed: Int64 = 0
        for cp in checkpoints where !protected.contains(cp.step) {
            for name in ["lora.safetensors", "optimizer_state.safetensors", "accumulated_gradients.safetensors", "training_state.json"] {
                let file = cp.dir.appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: file.path) else { continue }
                let size = (attrs[.size] as? Int64) ?? 0
                if (try? fm.removeItem(at: file)) != nil { freed += size }
            }
        }
        return freed
    }

    /// Snapshot-on-forge: copy a workshop's images (+ their BARE sibling `.txt` captions) into a run's
    /// dataset dir so later workshop edits never change an already-forged training. With `mirror` on,
    /// every image also gets a horizontally flipped `_flip.png` sibling sharing the same caption —
    /// the augmentation lives in the FROZEN snapshot only, originals untouched, and the engine sees
    /// the copies as ordinary files. Returns the count actually written (originals + flips) AND the
    /// count silently lost on the way (missing source / failed copy / failed flip) — every drop is
    /// also logged, so "12 images frozen" can never quietly mean "of my 15".
    /// File IO — call it OFF the main actor.
    @discardableResult
    static func freezeDataset(from workshop: Workshop, to datasetDir: URL,
                              mirror: Bool = false) throws -> (written: Int, skipped: Int) {
        let fm = FileManager.default
        if fm.fileExists(atPath: datasetDir.path) { try fm.removeItem(at: datasetDir) }
        try fm.createDirectory(at: datasetDir, withIntermediateDirectories: true)
        var n = 0
        var skipped = 0
        var copied: [(dest: URL, caption: String)] = []
        // Stems already frozen in this snapshot (lowercased — APFS default is case-insensitive).
        // The caption sidecar is `<stem>.txt`, so two dataset files sharing a stem ("photo.jpg" +
        // "photo.png") would freeze ONE caption file — the second write clobbers the first, and
        // loadImages then feeds BOTH images the surviving caption. Import uniquifies on the
        // stem, but older workshops can still carry colliders — rename the
        // second file inside the SNAPSHOT only (originals untouched; the engine pairs captions by
        // the frozen filename, so a rename here is transparent to training).
        var seenStems = Set<String>()
        for ref in workshop.images {
            guard StoredPath.isComponent(ref.fileName) else { throw StoredPath.Failure.invalidName }
            // Old workshop symlinks are materialized here too; they never survive into a run.
            let src = workshop.imagesDir.appendingPathComponent(ref.fileName)
            guard fm.fileExists(atPath: src.path) else {
                AppLog.error("Freeze: 1 workshop image is missing — skipped")
                skipped += 1
                continue
            }
            // Mint a stem-unique snapshot name — same unique-name loop as writeMirroredCopy below.
            let base = (ref.fileName as NSString).deletingPathExtension
            let ext = (ref.fileName as NSString).pathExtension
            var destName = ref.fileName
            var i = 1
            while seenStems.contains((destName as NSString).deletingPathExtension.lowercased()) {
                destName = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
                i += 1
            }
            if destName != ref.fileName {
                AppLog.warn("Freeze: 1 duplicate caption stem renamed")
            }
            let dest = try StoredPath.child(destName, in: datasetDir)
            do { try WorkshopDatasetService.materializeImage(from: src, to: dest) } catch {
                AppLog.error("Freeze: 1 image could not be copied")
                skipped += 1
                continue
            }
            seenStems.insert((destName as NSString).deletingPathExtension.lowercased())
            let caption = ref.caption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty {
                // BARE caption only — the trigger word is prepended by the engine at train time.
                let txt = dest.deletingPathExtension().appendingPathExtension("txt")
                do { try caption.write(to: txt, atomically: true, encoding: .utf8) } catch {
                    throw error
                }
            }
            copied.append((dest, caption))
            n += 1
        }
        // Second pass AFTER every original is in place, so a generated "_flip" name can never
        // collide with (and silently drop) a real dataset file that happens to carry that suffix.
        if mirror {
            for item in copied {
                guard let flipURL = writeMirroredCopy(of: item.dest, in: datasetDir, seenStems: &seenStems) else {
                    AppLog.error("Freeze: 1 mirrored image copy failed — skipped")
                    skipped += 1
                    continue
                }
                if !item.caption.isEmpty {
                    // Same caption — both filenames resolve to the same embedding at train time.
                    let txt = flipURL.deletingPathExtension().appendingPathExtension("txt")
                    do { try item.caption.write(to: txt, atomically: true, encoding: .utf8) } catch {
                        throw error
                    }
                }
                n += 1
            }
        }
        return (written: n, skipped: skipped)
    }

    /// Decode → flip-X → write `<stem>_flip.png` next to the frozen original. Decodes full-res via
    /// NSImage on purpose — the mirror must keep the original's full resolution in the frozen
    /// snapshot (loadImages downsamples both identically at train time), and the PNG re-encode
    /// drops any EXIF orientation ambiguity. Returns the written URL.
    private static func writeMirroredCopy(of imageURL: URL, in datasetDir: URL,
                                          seenStems: inout Set<String>) -> URL? {
        // One pool per call: NSImage/NSBitmapImageRep autorelease full-res decode + PNG-encode
        // buffers (~48 MB each on a 12 MP photo), and freezeDataset calls this across the whole
        // dataset — without the pool they'd all pile up until the forge task ends.
        autoreleasepool { () -> URL? in
            guard let ns = NSImage(contentsOf: imageURL),
                  let cg = ns.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let w = cg.width, h = cg.height
            guard w > 0, h > 0,
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.translateBy(x: CGFloat(w), y: 0)
            ctx.scaleBy(x: -1, y: 1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let flipped = ctx.makeImage() else { return nil }
            // Unique by STEM against everything pass 1 froze, not just by exact .png filename:
            // an original pair like "a_flip.jpg" + "a.png" would pass a fileExists("a_flip.png")
            // check, then a.png's flip caption writes "a_flip.txt" — clobbering a_flip.jpg's own
            // caption (the same per-stem integrity rule the originals' rename enforces).
            let stem = imageURL.deletingPathExtension().lastPathComponent
            var flipStem = "\(stem)_flip"
            var i = 2
            while seenStems.contains(flipStem.lowercased())
                || FileManager.default.fileExists(atPath: datasetDir.appendingPathComponent("\(flipStem).png").path) {
                flipStem = "\(stem)_flip-\(i)"
                i += 1
            }
            let dest = datasetDir.appendingPathComponent("\(flipStem).png")
            let rep = NSBitmapImageRep(cgImage: flipped)
            guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
            do { try data.write(to: dest, options: .atomic) } catch { return nil }
            seenStems.insert(flipStem.lowercased())
            return dest
        }
    }

    // MARK: - Model loaders (mirror TrainLoRACommand.swift)

    private static func loadVAE(path: URL) async throws -> AutoencoderKLFlux2 {
        let sub = path.appendingPathComponent("vae")
        let weightsPath = FileManager.default.fileExists(atPath: sub.path) ? sub : path
        let vae = AutoencoderKLFlux2()
        let weights = try Flux2WeightLoader.loadWeights(from: weightsPath)
        try Flux2WeightLoader.applyVAEWeights(weights, to: vae)
        eval(vae.parameters())
        return vae
    }

    @MainActor
    private static func loadTextEncoder(variant: KleinVariant = .klein4B, path: URL) async throws -> any TrainingTextEncoder {
        let enc = KleinTextEncoder(variant: variant, quantization: .mlx4bit)
        do { try await enc.load(from: path) }
        catch { enc.unload(); throw error }
        return enc
    }

}

/// Bridges the engine's `TrainingObserver` callbacks (fired serially off-main from the training loop)
/// to the app's `@Sendable` event sink for a REAL run. `@unchecked Sendable` is sound: callbacks are
/// serial and only forward into the thread-safe sink. The caller holds this strongly (the controller
/// keeps observers weakly).
final class RunObserver: TrainingObserver, @unchecked Sendable {
    private let sink: @Sendable (TrainingService.RunEvent) -> Void
    init(sink: @escaping @Sendable (TrainingService.RunEvent) -> Void) { self.sink = sink }

    func trainingStatusChanged(_ status: TrainingStatus) { sink(.status(status.rawValue)) }
    func trainingStepCompleted(step: Int, totalSteps: Int, loss: Float) { sink(.step(step, totalSteps, loss)) }
    func trainingCheckpointSaved(step: Int, path: URL) { sink(.checkpoint(step, path)) }
    func trainingValidationCompleted(step: Int, images: [URL]) { sink(.validation(step, images)) }
    /// Baseline/validation previews take minutes (preview model load, renders, base reload).
    func trainingPreviewWillStart(step _: Int?) { sink(.phase(.previewing, L10n.tr("Rendering…"))) }
    func trainingFinished(success: Bool, message: String) { sink(.finished(success, message)) }
    func trainingPaused(atStep: Int) { sink(.paused(atStep)) }
    func trainingResumed(atStep: Int) { sink(.resumed(atStep)) }
    func trainingWarning(_ code: String) {
        let message: String
        switch code {
        case "dop-caption-skipped": message = L10n.tr("Some DOP preservation captions could not be encoded; preservation is incomplete.")
        case "dop-disabled": message = L10n.tr("DOP preservation was requested but is unavailable for this run.")
        case "training-embedding-skipped": message = L10n.tr("A training input was skipped because its text embedding is unavailable.")
        default: message = L10n.tr("Part of training was skipped. Check the run details.")
        }
        sink(.notice(message))
    }
}
