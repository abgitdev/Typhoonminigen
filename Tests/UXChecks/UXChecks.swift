import Foundation
import SwiftUI
import AppKit
import Flux2Core
import MLX

final class WriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    func set(_ value: Bool) { lock.lock(); refused = value; lock.unlock() }
    func check() throws {
        lock.lock(); let fail = refused; lock.unlock()
        if fail { throw NSError(domain: "Synthetic write refusal", code: 1) }
    }
}

@main struct UXChecks {
    @MainActor static func check(_ condition: Bool, _ name: String) throws {
        guard condition else { throw NSError(domain: name, code: 1) }
        print("PASS " + name)
    }
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        Task { @MainActor in
            do { try await run(); print("PASS UX fixtures complete"); app.terminate(nil) }
            catch { print("FAIL \(error)"); exit(1) }
        }
        app.run()
    }
    @MainActor static func run() async throws {
        try check(AppRuntime.isIsolated, "explicit isolation")
        try AppRuntime.prepare(); AppPaths.bootstrap()
        let output = AppRuntime.context.root!
        let engine = FluxEngine(), loras = LoRAStore(), fault = WriteFault()
        let store = TrainingStore(beforeWrite: { _ in try fault.check() })
        let workshop = Workshop(name: "Synthetic accessibility workshop", triggerWord: "fixture")
        _ = try await store.upsert(workshop)
        let params = TrainingParams.defaults(tier: "klein4B", conceptType: .object)
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic training with a deliberately long descriptive title", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        run.status = .training; run.runtime.sessionID = UUID(); run.runtime.eventRevision = 0
        run.runtime.currentStep = 3
        _ = try await store.upsert(run); _ = try await store.beginRuntimeSession(run)
        let training = TrainingViewModel(store: store, engine: engine, loraStore: loras)
        training.fixtureArm(run)
        training.fixtureStaleEvent()
        try check(training.activeRun?.runtime.currentStep == 3, "stale session events rejected")
        training.pauseRun()
        try check(training.pauseRequested && training.activeRun?.status == .training, "pause request is not a committed pause")
        training.fixtureEvent(.step(4, 100, 0.1))
        try check(training.controlStatus?.contains("Pausing") == true, "late step preserves pending pause")
        training.fixtureEvent(.paused(4))
        try check(!training.pauseRequested && training.activeRun?.status == .paused, "engine pause acknowledgement")
        training.resumeRun()
        try check(training.resumeRequested && training.activeRun?.status == .paused, "resume request waits for acknowledgement")
        training.fixtureEvent(.resumed(4))
        try check(!training.resumeRequested && training.activeRun?.status == .training, "engine resume acknowledgement")
        training.checkpointRun()
        try check(training.checkpointRequested, "checkpoint pending until saved")
        let checkpoint = run.outputDir.appendingPathComponent("checkpoint_000004")
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        training.fixtureEvent(.checkpoint(4, checkpoint))
        try check(!training.checkpointRequested, "checkpoint receipt clears pending request")
        training.fixtureEvent(.notice("Synthetic validation was skipped."))
        training.fixtureEvent(.notice("Synthetic validation was skipped."))
        training.fixtureEvent(.phase(.loadingModel, "Loading…"))
        try check(training.activeRun?.runtime.notices?.count == 1, "notice retained across phases and deduplicated")
        try await Task.sleep(for: .milliseconds(200))
        training.fixtureFinish()
        try check(training.lastAction == nil, "no success before final persistence")
        fault.set(true)
        let failed = await training.fixturePersist()
        try check(!failed && training.lastAction?.isError == true, "failed final save remains explicit")
        try check(training.unsavedRunStateID == run.id && !training.canStart(run) && training.hasPendingFinalState, "unsaved state parks further training")
        fault.set(false)
        await training.retryRunState()
        try check(training.unsavedRunStateID == nil && training.activeRun == nil && !training.retryingRunState && !training.hasPendingFinalState && training.lastAction?.isError == false, "public retry commits outcome and releases retained state")
        let saved = await store.run(run.id)
        try check(saved?.runtime.notices?.count == 1, "notice survives store reload")
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(run.runtime)) as! [String: Any]
        legacy.removeValue(forKey: "notices")
        let decoded = try JSONDecoder().decode(TrainingRuntime.self, from: JSONSerialization.data(withJSONObject: legacy))
        try check(decoded.notices == nil, "legacy runtime decodes without notices")
        try await checkNonFiniteLoss(store: store, engine: engine, loras: loras, workshop: workshop, params: params)
        try await checkTrainingResidue(root: output, workshop: workshop, params: params)
        try await checkResumableCheckpoint(store: store, engine: engine, loras: loras, workshop: workshop, params: params)
        try await checkDeleteWhileFinalizing(store: store, engine: engine, loras: loras, workshop: workshop, params: params)
        try checkBestLossRetention(root: output)
        try await checkPreviewPhase(store: store, engine: engine, loras: loras, workshop: workshop, params: params)
        try await checkCheckpointMirrorRecovery(root: output, workshop: workshop, params: params)
        try checkModelCardResidue(root: output)
        try check(ByteFormat.memory(Int64(1_073_741_824), locale: Locale(identifier: "en_US_POSIX")) == "1 GiB", "binary memory units")
        try check(TrainingService.estimatedPeakGB(tier: .klein4B, resolution: 512, dopEnabled: false) >= 22 && TrainingService.estimatedPeakGB(tier: .klein9B, resolution: 512, dopEnabled: false) >= 34, "existing RAM protection floors retained")

        try await checkGenerationState(engine: engine, loras: loras, root: output)
        try await checkCustomPreview(root: output)
        try await checkGenerationRecovery(engine: engine, loras: loras, root: output)
        let gen = GenerateViewModel(engine: engine, store: GenerationStore(), loraStore: loras, sessionStats: SessionStats())
        let bitmap = CGContext(data: nil, width: 128, height: 96, bitsPerComponent: 8, bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(NSColor.systemTeal.cgColor); bitmap.fill(CGRect(x: 0,y: 0,width: 128,height: 96))
        gen.resultImage = bitmap.makeImage(); gen.resultDetails = "128 × 96 · 4 steps · Klein 4B"
        gen.width = 1024; gen.height = 512; gen.steps = 12
        try check(gen.resultDetails == "128 × 96 · 4 steps · Klein 4B", "result facts independent of editable form")
        var compareParams = params
        compareParams.validationPrompts = [ValidationPrompt(prompt: String(repeating: "A synthetic object with a long descriptive prompt. ", count: 20)), ValidationPrompt(prompt: "A second synthetic object")]
        let compareRun = TrainingRun(workshopId: workshop.id, name: "Synthetic comparison", triggerWord: "fixture", conceptType: .object, imageCount: 4, params: compareParams)
        var comparisonRows: [ValidationMatrix.Row] = []
        for row in 0..<2 {
            var images: [Int:URL] = [:]
            for col in 0..<2 {
                bitmap.setFillColor((row == 1 && col == 1 ? NSColor.systemGreen : NSColor.systemOrange).cgColor)
                bitmap.fill(CGRect(x:0,y:0,width:128,height:96))
                images[col] = try ImageSaver.savePNG(bitmap.makeImage()!, into: output, name: "compare-\(row)-\(col).png")
            }
            comparisonRows.append(.init(label: row == 0 ? "No LoRA" : "Step 4",step: row == 0 ? nil : 4,images: images))
        }
        let comparison = ValidationMatrix(promptIndices: [0,1], rows: comparisonRows)
        let telemetry = TelemetryService(); telemetry.start()
        let system = SystemViewModel(engine: engine, telemetry: telemetry, store: GenerationStore())
        let host = NSHostingView(rootView: themed(GenerateView(vm: gen, telemetry: telemetry)))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 80,y: 70,width: 860,height: 600), styleMask: [.titled,.closable,.resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Typhoon UX isolated check"; window.contentView = host
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        // Measure the real detail buttons, including style padding, in every locale.
        let galleryImage = try ImageSaver.savePNG(bitmap.makeImage()!, into: AppPaths.images, name: "synthetic-gallery-layout.png")
        let galleryRecord = Generation(prompt: "Synthetic Gallery layout", seed: 1,
            modelTier: ModelTier.klein4B.rawValue, steps: 4, guidance: 1,
            width: 128, height: 96, imageFileName: galleryImage.lastPathComponent)
        let galleryVM = GalleryViewModel(store: GenerationStore())
        galleryVM.generations = [galleryRecord]; galleryVM.selected = galleryRecord
        let language = L10n.preferences.selection
        var clippedActions: [String] = []
        window.setContentSize(NSSize(width: 680, height: 700))
        for locale in AppLanguage.supported {
            L10n.preferences.selection = locale
            GalleryActionWidths.values = [:]
            host.rootView = themed(fixtureGalleryDetail(galleryRecord, vm: galleryVM).id(locale.rawValue))
            try await capture(host, output.appendingPathComponent("gallery-actions-\(locale.rawValue).png"))
            for key in ["Edit image", "Remix", "Finder", "Delete", "Close"] {
                let label = NSHostingView(rootView: Text(L10n.tr(L10n.Message(stringLiteral: key))).font(.fx(13, weight: .semibold)))
                let minimum = label.fittingSize.width + (key == "Close" ? 32 : 28)
                let actual = GalleryActionWidths.values[key] ?? 0
                if actual + 1 < minimum {
                    clippedActions.append("\(locale.rawValue):\(key)")
                    print("FAIL Gallery action width \(locale.rawValue) \(key): \(actual) < \(minimum)")
                }
            }
        }
        L10n.preferences.selection = language
        try check(clippedActions.isEmpty, "Gallery detail action labels fit in all 12 locales")
        // An upscale is a sidecar of its own Gallery item: found for that item only, largest first.
        try check(fixtureUpscaleSidecar(of: galleryImage) == nil, "no upscale shown before one exists")
        let neighbour = try ImageSaver.savePNG(bitmap.makeImage()!, into: AppPaths.images, name: "synthetic-gallery-neighbour.png")
        let stem = galleryImage.deletingPathExtension().lastPathComponent
        let x2 = galleryImage.deletingLastPathComponent().appendingPathComponent(stem + "_x2.png")
        try FileManager.default.copyItem(at: galleryImage, to: x2)
        try check(fixtureUpscaleSidecar(of: galleryImage)?.url == x2 && fixtureUpscaleSidecar(of: galleryImage)?.scale == 2, "a ×2 upscale belongs to its item")
        try check(fixtureUpscaleSidecar(of: neighbour) == nil, "another item never shows this item's upscale")
        let x4 = galleryImage.deletingLastPathComponent().appendingPathComponent(stem + "_x4.png")
        try FileManager.default.copyItem(at: galleryImage, to: x4)
        try check(fixtureUpscaleSidecar(of: galleryImage)?.scale == 4, "the largest upscale is offered")
        host.rootView = themed(fixtureGalleryDetail(galleryRecord, vm: galleryVM))
        try await capture(host, output.appendingPathComponent("gallery-upscale-toggle.png"))
        for file in [x2, x4, neighbour] { try FileManager.default.removeItem(at: file) }

        for theme in [AppTheme.amber, .porcelain, .storm, .aurora, .glass] {
            AppAppearance.shared.theme = theme
            for width in [860.0, 1440.0] {
                window.setContentSize(NSSize(width: width,height: width == 860 ? 600 : 900))
                host.rootView = themed(GenerateView(vm: gen, telemetry: telemetry))
                try await capture(host, output.appendingPathComponent("generate-\(theme.rawValue)-\(Int(width)).png"))
            }
            window.setContentSize(NSSize(width: 860,height: 600))
            host.rootView = themed(ScrollView { SystemView(vm: system, stats: SessionStats()).padding(20) })
            try await capture(host, output.appendingPathComponent("system-\(theme.rawValue).png"))
        }
        host.rootView = themed(UXDecodeCheck(run: compareRun,matrix: comparison))
        try await Task.sleep(for: .milliseconds(1400))
        let decodeOutput = output.appendingPathComponent("comparison-decoder-barrier.png")
        try await capture(host,decodeOutput)
        guard let decoded = NSBitmapImageRep(data: try Data(contentsOf: decodeOutput)),
              let center = decoded.colorAt(x: decoded.pixelsWide / 2,y: decoded.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { throw CocoaError(.fileReadCorruptFile) }
        try check(center.greenComponent > center.redComponent * 1.5, "late slow decode cannot replace selected comparison frame")
        training.fixtureArm(run); training.pauseRun()
        window.setContentSize(NSSize(width: 860,height: 700))
        host.rootView = themed(RunView(vm: training,runID: run.id,onClose: {}))
        try await capture(host,output.appendingPathComponent("training-pausing.png"))
        training.fixtureEvent(.paused(4))
        try await capture(host,output.appendingPathComponent("training-paused.png"))
        training.finalizingRunID = run.id
        try await capture(host,output.appendingPathComponent("training-finalizing.png"))
        training.finalizingRunID = nil
        host.rootView = themed(UXNavigation(training: training, runID: run.id, gen: gen, telemetry: telemetry, system: system, compareRun: compareRun, comparison: comparison))
        try await capture(host, output.appendingPathComponent("interactive.png"))
        try Data("ready".utf8).write(to: output.appendingPathComponent("ready"))
        while FileManager.default.fileExists(atPath: output.appendingPathComponent("interactive").path) {
            try await Task.sleep(for: .milliseconds(250))
        }
        telemetry.stop(); window.close()
    }
    /// A diverging run reports NaN/Inf losses: the run state must stay saveable, and the stop
    /// must not leave a checkpoint of the diverged weights as the newest resumable one.
    @MainActor static func checkNonFiniteLoss(store: TrainingStore, engine: FluxEngine, loras: LoRAStore,
                                              workshop: Workshop, params: TrainingParams) async throws {
        let fm = FileManager.default
        var keepOne = params
        keepOne.keepLastCheckpoints = 1
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic diverging training", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: keepOne)
        run.status = .training; run.runtime.sessionID = UUID(); run.runtime.eventRevision = 0
        run.runtime.checkpoints = [TrainingCheckpoint(step: 100, dirName: "checkpoint_000100")]
        func checkpoint(_ step: Int) throws -> URL {
            let dir = run.outputDir.appendingPathComponent(String(format: "checkpoint_%06d", step))
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: dir.appendingPathComponent("lora.safetensors"))
            try TrainingState(currentStep: step, totalSteps: 300, configHash: "fixture", modelType: "klein4B", loraRank: 32, loraAlpha: 32)
                .save(to: dir.appendingPathComponent("training_state.json"))
            return dir
        }
        let good = try checkpoint(100)
        _ = try await store.upsert(run); _ = try await store.beginRuntimeSession(run)
        let training = TrainingViewModel(store: store, engine: engine, loraStore: loras)
        training.fixtureArm(run)
        training.fixtureEvent(.step(101, 300, 0.5))
        training.fixtureEvent(.step(102, 300, .nan))
        training.fixtureEvent(.step(103, 300, .infinity))
        try check(training.activeRun?.runtime.lossHistory == [0.5] && !training.stopRequested, "non-finite losses stay out of the run history")
        // A scheduled save the engine made before it saw the stop: diverged weights.
        training.fixtureEvent(.checkpoint(103, try checkpoint(103)))
        training.fixtureEvent(.step(104, 300, -.infinity))
        try check(training.stopRequested, "repeated non-finite losses stop the run")
        try check(training.activeRun?.runtime.checkpoints.map(\.step) == [100],
                  "no checkpoint of the diverged weights is recorded")
        // Retention runs in a task the checkpoint event queued: let it start, then wait for the store.
        await Task { @MainActor in }.value
        _ = await store.run(run.id)
        try check(fm.fileExists(atPath: good.appendingPathComponent("lora.safetensors").path),
                  "retention does not prune the last good checkpoint")
        training.fixtureFinish()
        let saved = await training.fixturePersist()
        try check(saved && training.unsavedRunStateID == nil && training.activeRun?.status == .failed
                  && training.activeRun?.runtime.message == L10n.tr("Stopped."),
                  "a diverged run ends as Failed (reason: Stopped.) and its state saves")
        await training.fixtureDiscardDiverged(run)
        await training.fixtureReload()
        guard let reloaded = training.runs.first(where: { $0.id == run.id }) else { throw CocoaError(.fileNoSuchFile) }
        try check(reloaded.status == .failed && reloaded.runtime.checkpoints.map(\.step) == [100]
                  && training.latestCheckpointStep(reloaded) == 100,
                  "the last good checkpoint stays the newest and resumable")
        guard var stored = await store.run(run.id) else { throw CocoaError(.fileNoSuchFile) }
        stored.runtime.lossHistory += [.nan, 0.25, .infinity]
        _ = try await store.upsert(stored)
        let history = await store.run(run.id)?.runtime.lossHistory
        try check(history == [0.5, 0.25], "a history holding non-finite values saves and reloads")
        try await store.deleteRun(run.id)
    }

    /// Training residue: an interrupted forge (.forge-) or publish (.publish-) must not keep
    /// private copies, while run folders — checkpoints and LoRA weights — are never swept,
    /// whatever the index says (missing, or not listing a folder).
    @MainActor static func checkTrainingResidue(root: URL, workshop: Workshop, params: TrainingParams) async throws {
        let fm = FileManager.default
        func write(_ text: String, _ url: URL) throws {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        func snapshot(_ folder: URL) -> [String: Data] {
            var files: [String: Data] = [:]
            for case let url as URL in fm.enumerator(at: folder, includingPropertiesForKeys: nil) ?? FileManager.DirectoryEnumerator() {
                files[url.path.replacingOccurrences(of: folder.path, with: "")] = (try? Data(contentsOf: url)) ?? Data()
            }
            return files
        }
        func trainedRun(_ runs: URL) throws -> URL {
            let folder = runs.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try write("weights", folder.appendingPathComponent("checkpoint_000100/lora.safetensors"))
            try write("{}", folder.appendingPathComponent("checkpoint_000100/training_state.json"))
            try write("final", folder.appendingPathComponent("lora_final.safetensors"))
            try write("pixels", folder.appendingPathComponent("dataset/photo.jpg"))
            return folder
        }
        // (a) runs.json missing: launch sweep, run delete and workshop delete keep every run folder.
        let missing = root.appendingPathComponent("residue-missing-\(UUID().uuidString)")
        try fm.createDirectory(at: missing, withIntermediateDirectories: true)
        try JSONEncoder().encode([workshop]).write(to: missing.appendingPathComponent("workshops.json"))
        let runsA = missing.appendingPathComponent("Runs")
        _ = try trainedRun(runsA)
        let datasetOnly = runsA.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try write("pixels", datasetOnly.appendingPathComponent("dataset/photo.jpg"))
        let before = snapshot(runsA)
        let withoutIndex = TrainingStore(root: missing)
        try await withoutIndex.sweepResidue()
        try await withoutIndex.deleteRun(UUID())
        try await withoutIndex.deleteWorkshop(workshop.id)
        try check(snapshot(runsA) == before && before.count >= 8,
                  "with runs.json missing, launch, run delete and workshop delete leave run folders byte-identical")
        // (b)-(d) index present.
        let present = root.appendingPathComponent("residue-present-\(UUID().uuidString)")
        let runsB = present.appendingPathComponent("Runs")
        let store = TrainingStore(root: present)
        _ = try await store.upsert(workshop)
        let recorded = TrainingRun(workshopId: workshop.id, name: "Synthetic recorded run", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        _ = try await store.upsert(recorded)
        try write("pixels", runsB.appendingPathComponent(recorded.id.uuidString + "/dataset/photo.jpg"))
        let unlisted = try trainedRun(runsB)
        let unlistedBefore = snapshot(unlisted)
        let forge = present.appendingPathComponent(".forge-\(UUID().uuidString)", isDirectory: true)
        try write("private pixels", forge.appendingPathComponent("dataset/photo.jpg"))
        try write("private caption", forge.appendingPathComponent("dataset/photo.txt"))
        let forgeWithResult = present.appendingPathComponent(".forge-\(UUID().uuidString)", isDirectory: true)
        try write("weights", forgeWithResult.appendingPathComponent("checkpoint_000100/lora.safetensors"))
        let publish = present.appendingPathComponent(".publish-\(UUID().uuidString)", isDirectory: true)
        try write("adapter", publish.appendingPathComponent("fixture-klein4B.safetensors"))
        let live = present.appendingPathComponent(".forge-\(UUID().uuidString)", isDirectory: true)
        try write("pixels", live.appendingPathComponent("dataset/photo.jpg"))
        TrainingStaging.begin(live)
        let outside = root.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try write("pixels", outside.appendingPathComponent("dataset/photo.jpg"))
        let linked = present.appendingPathComponent(".forge-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: linked, withDestinationURL: outside)
        try await store.sweepResidue()
        try check(!fm.fileExists(atPath: forge.path), "a forge leftover holding only dataset copies is removed")
        try check(!fm.fileExists(atPath: publish.path), "a publish staging leftover is removed")
        try check(snapshot(unlisted) == unlistedBefore,
                  "a run folder with checkpoints survives even when the index does not list it")
        try check(fm.fileExists(atPath: forgeWithResult.path) && fm.fileExists(atPath: live.path)
                  && fm.fileExists(atPath: linked.path) && fm.fileExists(atPath: outside.appendingPathComponent("dataset/photo.jpg").path),
                  "staging holding a result, a forge in progress and symlinks are left alone")
        try await store.deleteRun(recorded.id)
        try check(snapshot(unlisted) == unlistedBefore && !fm.fileExists(atPath: runsB.appendingPathComponent(recorded.id.uuidString).path),
                  "deleting a run removes its own folder and no other run folder")
        TrainingStaging.end(live)
        // A forge becomes a run folder only together with its record.
        let forged = TrainingRun(workshopId: workshop.id, name: "Synthetic forged run", triggerWord: "fixture", conceptType: .object, imageCount: 1, params: params)
        let staging = present.appendingPathComponent(".forge-\(forged.id.uuidString)", isDirectory: true)
        try write("pixels", staging.appendingPathComponent("dataset/photo.jpg"))
        _ = try await store.upsert(forged, forgedFrom: staging)
        let forgedRecorded = await store.run(forged.id) != nil
        try check(!fm.fileExists(atPath: staging.path) && fm.fileExists(atPath: runsB.appendingPathComponent(forged.id.uuidString + "/dataset/photo.jpg").path)
                  && forgedRecorded, "a forged dataset moves into Runs together with its record")
        try fm.removeItem(at: missing); try fm.removeItem(at: present); try fm.removeItem(at: outside)
    }

    /// Retention strips weights + state from old checkpoints; the engine resumes only from one
    /// that still has both. Resume/Extend must not be offered from a preview-only checkpoint.
    @MainActor static func checkResumableCheckpoint(store: TrainingStore, engine: FluxEngine, loras: LoRAStore,
                                                    workshop: Workshop, params: TrainingParams) async throws {
        let fm = FileManager.default
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic pruned training", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        run.status = .completed
        run.runtime.checkpoints = [TrainingCheckpoint(step: 100, dirName: "checkpoint_000100"), TrainingCheckpoint(step: 200, dirName: "checkpoint_000200")]
        run.runtime.lossHistory = Array(repeating: 0.2, count: 300)
        func checkpoint(_ step: Int, weights: Bool) throws {
            let dir = run.outputDir.appendingPathComponent(String(format: "checkpoint_%06d", step))
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("png".utf8).write(to: dir.appendingPathComponent("prompt_0_trigger_512x512.png"))
            guard weights else { return }
            try Data("weights".utf8).write(to: dir.appendingPathComponent("lora.safetensors"))
            try TrainingState(currentStep: step, totalSteps: 300, configHash: "fixture", modelType: "klein4B", loraRank: 32, loraAlpha: 32)
                .save(to: dir.appendingPathComponent("training_state.json"))
        }
        try checkpoint(100, weights: true)
        try checkpoint(200, weights: false)   // pruned by retention: preview only
        _ = try await store.upsert(run)
        let training = TrainingViewModel(store: store, engine: engine, loraStore: loras)
        await training.fixtureReload()   // awaits the store read and the disk scan, no time limit
        guard let loaded = training.runs.first(where: { $0.id == run.id }) else { throw CocoaError(.fileNoSuchFile) }
        try check(training.latestCheckpointStep(loaded) == 100 && training.canExtend(loaded),
                  "Extend continues from the newest checkpoint that still has weights")
        try fm.removeItem(at: loaded.outputDir.appendingPathComponent("checkpoint_000100/lora.safetensors"))
        await training.fixtureReload()
        try check(training.latestCheckpointStep(loaded) == nil && !training.canExtend(loaded),
                  "no Resume/Extend from preview-only checkpoints")
        try await store.deleteRun(run.id)
    }

    /// A run deleted while its final state is being saved must not park the trainer for good.
    @MainActor static func checkDeleteWhileFinalizing(store: TrainingStore, engine: FluxEngine, loras: LoRAStore,
                                                      workshop: Workshop, params: TrainingParams) async throws {
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic finishing training", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        run.status = .training; run.runtime.sessionID = UUID(); run.runtime.eventRevision = 0
        _ = try await store.upsert(run); _ = try await store.beginRuntimeSession(run)
        let training = TrainingViewModel(store: store, engine: engine, loraStore: loras)
        training.fixtureArm(run)
        training.fixtureFinish()
        training.finalizingRunID = run.id
        training.deleteRun(run)
        // State-driven: a delete task, if one was started, ran its first part before this
        // barrier and queued its store delete before the read below.
        await Task { @MainActor in }.value
        let stillRecorded = await store.run(run.id) != nil
        try check(stillRecorded && training.lastAction == nil, "a run cannot be deleted while its final state is saved")
        try await store.deleteRun(run.id)   // the delete won the race before the guard existed
        let saved = await training.fixturePersist()
        training.finalizingRunID = nil
        try check(saved && training.unsavedRunStateID == nil && !training.hasPendingFinalState,
                  "a run deleted during finalization does not park the trainer")
    }

    /// "The best-loss checkpoint is never pruned": the best step is rarely a checkpoint step.
    @MainActor static func checkBestLossRetention(root: URL) throws {
        let fm = FileManager.default
        let output = root.appendingPathComponent("retention-\(UUID().uuidString)")
        for step in [100, 200, 300] {
            let dir = output.appendingPathComponent(String(format: "checkpoint_%06d", step))
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("weights".utf8).write(to: dir.appendingPathComponent("lora.safetensors"))
            var state = TrainingState(currentStep: step, totalSteps: 300, configHash: "fixture", modelType: "klein4B", loraRank: 32, loraAlpha: 32)
            state.bestLossStep = 244
            try state.save(to: dir.appendingPathComponent("training_state.json"))
        }
        TrainingService.pruneCheckpoints(in: output, keepLast: 1, exempt: [])
        func kept(_ step: Int) -> Bool {
            fm.fileExists(atPath: output.appendingPathComponent(String(format: "checkpoint_%06d/lora.safetensors", step)).path)
        }
        try check(kept(300) && kept(200) && !kept(100), "retention keeps the checkpoint nearest the best loss")
        try fm.removeItem(at: output)
    }

    /// The multi-minute preview phase must be visible in the run monitor.
    @MainActor static func checkPreviewPhase(store: TrainingStore, engine: FluxEngine, loras: LoRAStore,
                                             workshop: Workshop, params: TrainingParams) async throws {
        final class Received: @unchecked Sendable { var events: [TrainingService.RunEvent] = [] }
        let received = Received()
        let observer = RunObserver { received.events.append($0) }
        observer.trainingPreviewWillStart(step: 100)
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic previewing training", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        run.status = .training; run.runtime.sessionID = UUID(); run.runtime.eventRevision = 0
        _ = try await store.upsert(run); _ = try await store.beginRuntimeSession(run)
        let training = TrainingViewModel(store: store, engine: engine, loraStore: loras)
        training.fixtureArm(run)
        for event in received.events { training.fixtureEvent(event) }
        try check(training.controlStatus == L10n.tr("Rendering…") && training.activeRun?.status == .training,
                  "validation preview phase shows in the run monitor")
        try await store.deleteRun(run.id)
    }

    /// A checkpoint saved by the engine whose event never reached runs.json (crash or quit
    /// deadline) must appear in the review after relaunch.
    @MainActor static func checkCheckpointMirrorRecovery(root: URL, workshop: Workshop, params: TrainingParams) async throws {
        let fm = FileManager.default
        let trainingRoot = root.appendingPathComponent("relaunch-\(UUID().uuidString)")
        var run = TrainingRun(workshopId: workshop.id, name: "Synthetic interrupted training", triggerWord: "fixture", conceptType: .object, imageCount: 2, params: params)
        run.status = .training
        run.runtime.checkpoints = [TrainingCheckpoint(step: 100, dirName: "checkpoint_000100")]
        let output = trainingRoot.appendingPathComponent("Runs/" + run.id.uuidString)
        for (step, weights) in [(100, true), (200, true), (300, false)] {
            let dir = output.appendingPathComponent(String(format: "checkpoint_%06d", step))
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try TrainingState(currentStep: step, totalSteps: 300, configHash: "fixture", modelType: "klein4B", loraRank: 32, loraAlpha: 32)
                .save(to: dir.appendingPathComponent("training_state.json"))
            if weights { try Data("weights".utf8).write(to: dir.appendingPathComponent("lora.safetensors")) }
        }
        try fm.createDirectory(at: trainingRoot, withIntermediateDirectories: true)
        try JSONEncoder().encode([run]).write(to: trainingRoot.appendingPathComponent("runs.json"))
        let relaunched = TrainingStore(root: trainingRoot)
        let recovered = await relaunched.run(run.id)
        try check(recovered?.runtime.checkpoints.map(\.step) == [100, 200] && recovered?.status == .paused,
                  "checkpoints saved but never recorded reappear after relaunch")
        try fm.removeItem(at: trainingRoot)
    }

    /// Model-card staging and backups left by an interrupted publish must not outlive it.
    @MainActor static func checkModelCardResidue(root: URL) throws {
        let fm = FileManager.default
        let cards = root.appendingPathComponent("cards-\(UUID().uuidString)", isDirectory: true)
        func card(_ name: String) -> TrainingModelCard {
            TrainingModelCard(libraryFileName: name, runID: UUID().uuidString, runName: "Synthetic run", workshopName: "Synthetic workshop",
                              trigger: "fixture", tier: "klein4B", conceptType: nil, publishedStep: nil, maxSteps: 300, rank: 32, alpha: 32,
                              learningRate: 1e-4, resolution: 512, imageCount: 2, dopEnabled: false, dopClass: nil, mirrored: nil,
                              lossHistory: [], validation: [], validationStep: nil, trainedAt: nil, publishedAt: Date())
        }
        func plant(_ folder: String, _ name: String) throws {
            let dir = cards.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try JSONEncoder().encode(card(name)).write(to: dir.appendingPathComponent("card.json"))
        }
        try ModelCardStore.write(card("kept.safetensors"), copyingImages: [], root: cards)
        let staging = ".card-\(UUID().uuidString)", stale = ".previous-\(UUID().uuidString)", orphaned = ".previous-\(UUID().uuidString)"
        try plant(staging, "kept.safetensors")
        try plant(stale, "kept.safetensors")        // cleanup failed after a successful republish
        try plant(orphaned, "swapped.safetensors")  // the process ended between the two moves
        try ModelCardStore.write(card("next.safetensors"), copyingImages: [], root: cards)
        let left = try fm.contentsOfDirectory(atPath: cards.path).filter { $0.hasPrefix(".card-") || $0.hasPrefix(".previous-") }
        try check(left.isEmpty, "interrupted model-card staging and backups are cleaned up")
        try check(ModelCardStore.load(forLibraryFile: "swapped.safetensors", root: cards) != nil
                  && ModelCardStore.load(forLibraryFile: "kept.safetensors", root: cards) != nil,
                  "a card caught between its two moves is restored, the installed card is kept")
        try fm.removeItem(at: cards)
    }

    @MainActor static func themed<V: View>(_ view: V) -> AnyView { AnyView(UXThemeShell(content: view)) }
    @MainActor static func capture(_ host: NSHostingView<AnyView>, _ file: URL) async throws {
        try await Task.sleep(for: .milliseconds(250)); host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw NSError(domain: "capture",code: 1) }
        host.cacheDisplay(in: host.bounds,to: rep)
        try rep.representation(using: .png,properties: [:])!.write(to: file)
    }
}

private struct UXNavigation: View {
    let training: TrainingViewModel
    let runID: UUID
    let gen: GenerateViewModel
    let telemetry: TelemetryService
    let system: SystemViewModel
    let compareRun: TrainingRun
    let comparison: ValidationMatrix
    @State private var tab = 0
    var body: some View {
        VStack {
            Picker("Fixture screen", selection: $tab) {
                Text("Generate").tag(0); Text("Training").tag(1); Text("System").tag(2); Text("Compare").tag(3)
            }.pickerStyle(.segmented).padding(8)
            switch tab {
            case 1: RunView(vm: training,runID: runID,onClose: { tab = 0 })
            case 2: ScrollView { SystemView(vm: system,stats: SessionStats()).padding(20) }
            case 3: CheckpointCompareGrid(run: compareRun,matrix: comparison,hasWeights: { _ in false },onPublish: { _ in }).padding(20)
            default: GenerateView(vm: gen,telemetry: telemetry)
            }
        }
    }
}

private struct UXThemeShell<Content: View>: View {
    let content: Content
    var body: some View {
        content.environment(\.colorScheme, AppAppearance.shared.theme.colorScheme)
            .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
    }
}
