import Foundation
import CoreGraphics

/// CPU-only substitute for the engine boundary. The actual VM and store remain unchanged.
enum UXGenerationEngine {
    static func generate(_ request: GenerationRequest,
                         onDownload: @escaping @Sendable (Double, String) -> Void,
                         onStep: @escaping @Sendable (Int, Int) -> Void,
                         onCheckpoint: @escaping @Sendable (Int, CGImage) -> Void) async throws -> GenerationOutput {
        guard AppRuntime.isIsolated, let selection = request.modelSelection else { throw AppRuntime.Failure.invalidContext }
        let ctx = CGContext(data: nil, width: request.width, height: request.height, bitsPerComponent: 8, bytesPerRow: request.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0,y: 0,width: request.width,height: request.height))
        let image = ctx.makeImage()!
        Task.detached {
            try? await Task.sleep(for: .milliseconds(200))
            onDownload(0.5, "Late synthetic loading callback")
            onStep(1, 999)
            onCheckpoint(1, image)
        }
        let replay = try request.regionComposition.map { composition in
            try composition.validate()
            return GenerationReplay(rawPrompt: request.prompt,
                effectivePrompt: try composition.effectiveGlobalPrompt(globalPrompt: request.prompt),
                enhanceRequested: false, modelSelection: selection, loras: [], referenceCount: 0,
                referencePixelHashes: [], regionComposition: composition)
        }
        return GenerationOutput(image: image, usedPrompt: nil,
            modelRuntime: ModelRuntimeSnapshot(selection: selection, transformerPrecision: "synthetic", encoderPrecision: "synthetic", vaePrecision: "synthetic"), replay: replay)
    }
}

final class SaveBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var waiting = false
    private var fail = true
    var entered: Bool { lock.lock(); defer { lock.unlock() }; return waiting }
    func release(failing: Bool) { lock.lock(); fail = failing; lock.unlock(); gate.signal() }
    func checkpoint(_ phase: String) throws {
        guard phase == "before-index-write" else { return }
        lock.lock(); waiting = true; lock.unlock()
        guard gate.wait(timeout: .now() + 15) == .success else { throw CocoaError(.fileWriteUnknown) }
        lock.lock(); let refused = fail; waiting = false; lock.unlock()
        if refused { throw CocoaError(.fileWriteNoPermission) }
    }
}

extension UXChecks {
    @MainActor static func checkGenerationState(engine: FluxEngine, loras: LoRAStore, root: URL) async throws {
        func reference(_ component: ImportableComponent) -> ModelArtifactReference {
            ModelArtifactReference(ExternalModelStore.Record(component: component,
                source: root.appendingPathComponent("synthetic-model"), bookmark: nil, volumeID: nil,
                volumeRelativePath: nil, manifest: [], protectedPaths: []))
        }
        let selection = ModelBundleSelection(transformer: reference(.transformer4BBF16), encoder: reference(.qwen4B4bit), vae: reference(.vae))
        let request = GenerationRequest(prompt: "Synthetic image", tier: .klein4B, quant: ModelTier.klein4B.quantConfig(for: .better),
            width: 128,height: 96,steps: 4,guidance: 1,seed: 42,modelSelection: selection)
        let gate = SaveBarrier()
        let dir = root.appendingPathComponent("generation-state")
        let store = GenerationStore(locations: .init(index: dir.appendingPathComponent("index.json"),images: dir.appendingPathComponent("images"),thumbnails: dir.appendingPathComponent("thumbs")),checkpoint: gate.checkpoint)
        let vm = GenerateViewModel(engine: engine,store: store,loraStore: loras,sessionStats: SessionStats())
        for failing in [true, false] {
            let task = Task { await vm.fixtureRunOne(request) }
            for _ in 0..<200 where !gate.entered { try await Task.sleep(for: .milliseconds(10)) }
            try check(gate.entered, "reached real gallery persistence boundary")
            try check(vm.savingResult && vm.lastSavedURL == nil && vm.resultImage != nil && vm.statusMessage != "Done", "created image is not announced as saved")
            vm.width = 1024; vm.height = 512; vm.steps = 12
            try check(vm.resultDetails?.contains("128") == true && vm.resultDetails?.contains("4 steps") == true, "completed frame keeps actual request facts")
            try await Task.sleep(for: .milliseconds(350))
            try check(vm.previewImage == nil && vm.renderPhase == "Saving to Gallery…" && vm.renderSteps == 4, "late engine callbacks cannot overwrite saving state")
            gate.release(failing: failing)
            let saved = await task.value
            try check(saved != failing && !vm.savingResult, "save outcome follows actual store result")
            if failing {
                try check(vm.lastSavedURL == nil && vm.lastSavedGenID == nil && vm.errorMessage != nil && vm.statusMessage == "Image created — not saved", "failed save keeps image and exposes unsaved state")
            } else {
                try check(vm.lastSavedURL != nil && vm.lastSavedGenID != nil && vm.statusMessage == "Done", "successful save enables result actions")
                let records = await store.all()
                try check(records.count == 1 && records[0].width == 128 && records[0].steps == 4, "actual gallery committed exact frame metadata")
            }
        }
        vm.isBusy = false
    }
}
