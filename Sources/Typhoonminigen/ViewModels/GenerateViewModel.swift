import SwiftUI
import Observation
import CoreGraphics
import ImageIO
import CryptoKit
import Flux2Core

/// Drives one text-to-image generation: inputs, live progress + ETA, result.
@MainActor
@Observable
final class GenerateViewModel {
    // MARK: Inputs
    // The draft form (size / toggles / batch) persists across launches — losing dialed-in
    // settings to an accidental quit costs real work. The PROMPT deliberately does NOT
    // persist, for privacy: it's user content, and settings would be the only place it
    // lives outside the gallery. Seed is also not persisted: a stale fixed seed silently
    // stamps every new series.
    var prompt: String = "" {
        didSet {
            if prompt != oldValue {
                recipeRevision = UUID()
                if prompt.isEmpty {
                    draftIdentity = UUID()
                    promptGenerationIDs = []
                    promptSourcePaths = []
                    describedReferencePaths = []
                }
            }
        }
    }
    // Provenance also identifies a linked draft whose text has since changed.
    // Editing a linked draft retains its origin; clearing it or loading another recipe
    // starts a new draft. Async recipe epochs and LoRA sweeps do not change this identity.
    // These keys live only as long as their inputs and are erased with those inputs.
    private var draftIdentity = UUID()
    private var promptGenerationIDs: Set<UUID> = []
    private var promptSourcePaths: Set<String> = []
    private var seedGenerationID: UUID?
    private var restoredGenerationID: UUID?
    private var restoredSourcePath: String?
    private var formGenerationIDs: Set<UUID> {
        promptGenerationIDs.union(seedGenerationID.map { [$0] } ?? [])
    }
    /// A per-recipe choice, deliberately not persisted in global defaults.
    var characterSheet: CharacterSheetSettings? = nil
    private var recipeRevision = UUID()
    var regionEnabled = false { didSet { refreshRegionAvailability() } }
    private(set) var regionModelAvailabilityIssue: L10n.Message?
    private(set) var regionMissingModelPart: ImportableComponent?
    /// False from switching Region on until its first check answers; Generate waits for it.
    private(set) var regionModelAvailabilityChecked = false
    let regionAvailability = ModelAvailabilityProbe<(any Error)?>()
    func refreshRegionAvailability() {
        guard regionEnabled else {
            regionAvailability.supersede()
            regionModelAvailabilityIssue = nil; regionModelAvailabilityChecked = false
            regionMissingModelPart = nil
            return
        }
        // The previous answer stays on screen until the off-main check replies.
        regionAvailability.request { [weak self] in
            guard let self, self.regionEnabled else { return nil }
            let restored = self.restoredModelSelection, tier = self.tier
            let quality = ModelSetupCatalog.regionQuality(tier, self.quality)
            return .init(work: {
                do {
                    if let restored { _ = try ModelsLibrary.resolve(restored, namingFailedPart: true, explainsConnection: true) }
                    else { _ = try ModelsLibrary.selection(tier: tier, quality: quality, namingFailedPart: true, explainsConnection: true) }
                    return nil
                } catch { return error }
            }, publish: { [weak self] failure in
                guard let self, self.regionEnabled else { return }
                self.regionMissingModelPart = (failure as? ModelPartUnavailableError)?.download
                self.regionModelAvailabilityIssue = failure.map(L10n.errorMessage)
                self.regionModelAvailabilityChecked = true
            })
        }
    }
    var regionDraftAlgorithm = RegionComposition.currentAlgorithm
    var regionBackground = ""
    var regionDrafts: [RegionDescriptor] = []
    var selectedRegionID: UUID?
    var regionRestoreRevision = UUID()
    private var invalidRegionCoordinateIDs: Set<String> = []
    // A setting stays eligible for rollback until it changes after Region's entry adjustments.
    private struct RegionEntrySettings {
        var size: (width: Int, height: Int)?
        var referenceFallbackSize: (width: Int, height: Int)?
        var steps: Int?
        var quality: QualityPreset?
        var modelSelection: ModelBundleSelection?
        var enhance: Bool?
        var preview: (live: Bool, everyStep: Bool)?
    }
    private var preRegionSettings: RegionEntrySettings?
    /// Still exactly the starter draft that switching Region on creates: one blank area in its
    /// default box, no background, the current algorithm. Any edit (an area moved, resized, added,
    /// removed or reordered, or any text) makes the draft the user's work. A restored composition
    /// never matches because decoding rejects blank areas.
    var regionDraftIsUntouched: Bool {
        guard regionDrafts.count == 1, let area = regionDrafts.first else { return false }
        return area.box == [0.25, 0.25, 0.75, 0.75]
            && area.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && regionBackground.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && regionDraftAlgorithm == RegionComposition.currentAlgorithm
    }
    var hasRegionDraftContent: Bool {
        if regionDrafts.isEmpty { return !regionBackground.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return !regionDraftIsUntouched
    }
    var regionChipLabel: String {
        if regionEnabled { return L10n.tr("Region · On") }
        return hasRegionDraftContent ? L10n.tr("Region · Off") : L10n.tr("Region")
    }
    var generateLabel: String {
        if isRenderingRegion { return runStopLabel }
        if regionEnabled { return L10n.tr("Generate with regions") }
        if hasRegionDraftContent { return L10n.tr("Generate without regions") }
        return batchCount > 1 ? L10n.tr("Generate ×\(batchCount)") : L10n.tr("Generate")
    }
    var regionCompositionDraft: RegionComposition? {
        regionEnabled ? RegionComposition(algorithm: regionDraftAlgorithm, canvasWidth: width, canvasHeight: height,
            backgroundPrompt: regionBackground, regions: regionDrafts) : nil
    }
    func beginRegionEditing() {
        if !regionEnabled { setRegionEnabled(true) }
    }
    /// The single rule for every way the Region controls stop being shown (panel closed, Generate
    /// left, a recipe replacing the form, quit): an untouched visit is undone, and so is a draft
    /// left with no area, which could only fail at Generate; any other draft the user edited keeps
    /// Region on exactly as it is.
    func endRegionEditing() {
        if regionEnabled && (regionDraftIsUntouched || regionDrafts.isEmpty) { setRegionEnabled(false) }
    }
    /// Set by Quit: restored settings still persist, but no model-state work or model-store
    /// lookup may start while the app shuts down.
    private var isTerminating = false
    func endRegionEditingForTermination() {
        isTerminating = true
        endRegionEditing()
    }
    func setRegionEnabled(_ enabled: Bool) {
        let entry = enabled && !regionEnabled
            ? RegionEntrySettings(size: (width, height), steps: steps, quality: quality,
                modelSelection: restoredModelSelection, enhance: upsamplePrompt, preview: (livePreview, previewEveryStep))
            : nil
        regionEnabled = enabled
        if enabled {
            steps = min(20, steps)
            if tier == .klein9B {
                if quality != .compact { lastOrdinaryQuality[tier] = quality }
                quality = .compact
            }
            if regionDrafts.isEmpty, ramGB >= 32 {
                let canvas = RegionCanvasPreset.fullResolutionPreset(width: width, height: height)
                width = canvas.width; height = canvas.height
            }
            let factor = min(1, sqrt(Double(1024 * 1024) / Double(max(1, width * height))))
            width = max(512, min(1536, Int(Double(width) * factor) / 32 * 32))
            height = max(512, min(1536, Int(Double(height) * factor) / 32 * 32))
            while width * height > 1024 * 1024 {
                if width >= height { width -= 32 } else { height -= 32 }
            }
            upsamplePrompt = false; livePreview = false; previewEveryStep = false
            if regionDrafts.isEmpty { regionDrafts = [RegionDescriptor(prompt: "", box: [0.25, 0.25, 0.75, 0.75])] }
            selectedRegionID = selectedRegionID ?? regionDrafts.first?.id
            if let entry { preRegionSettings = entry }
        } else {
            restoreEmptyRegionSettings()
            if !hasRegionDraftContent {
                regionDraftAlgorithm = RegionComposition.currentAlgorithm
                regionBackground = ""
                regionDrafts.removeAll()
                selectedRegionID = nil
                invalidRegionCoordinateIDs.removeAll()
            }
            if tier == .klein9B, quality == .compact { useStoredQuality() }
        }
        regionDraftDidChange()
    }
    private func restoreEmptyRegionSettings() {
        let entry = preRegionSettings
        preRegionSettings = nil
        guard regionDraftIsUntouched || regionDrafts.isEmpty, let entry else { return }
        if let size = entry.size { width = size.width; height = size.height }
        if let size = entry.referenceFallbackSize {
            preReferenceSize = size
            AppRuntime.defaults.set(size.width, forKey: Self.draftWidthKey)
            AppRuntime.defaults.set(size.height, forKey: Self.draftHeightKey)
        }
        if let steps = entry.steps { self.steps = steps }
        if let quality = entry.quality, self.quality != quality {
            self.quality = quality
            restoredModelSelection = entry.modelSelection
        }
        if let enhance = entry.enhance { upsamplePrompt = enhance }
        if let preview = entry.preview {
            livePreview = preview.live; previewEveryStep = preview.everyStep
        }
    }
    /// Only an explicit choice upgrades a saved Region recipe; raw fields and seed stay intact.
    func upgradeRegionDraft() {
        guard regionDraftAlgorithm == RegionComposition.legacyAlgorithm else { return }
        regionDraftAlgorithm = RegionComposition.currentAlgorithm
        restoredEffectivePrompt = nil
        restoredArchiveGeneration = nil
        restoredEditablePrompt = nil
        regionDraftDidChange()
    }
    func regionDraftDidChange() { recipeRevision = UUID(); draftIdentity = UUID() }
    func applyRegionCanvasSize(_ width: Int, _ height: Int) {
        guard RegionCanvasPreset.supports(width: width, height: height) else { return }
        self.width = width; self.height = height
        regionDraftDidChange()
    }
    func regionCoordinateCommitStatusChanged(_ id: String, _ valid: Bool) {
        if valid { invalidRegionCoordinateIDs.remove(id) } else { invalidRegionCoordinateIDs.insert(id) }
    }
    var regionScopeIssue: L10n.Message? {
        guard let composition = regionCompositionDraft else { return nil }
        guard references.isEmpty, activeLoRASlots.isEmpty, !upsamplePrompt, characterSheet == nil else {
            return L10n.message("Region supports FLUX.2 text-to-image without references, LoRA, Enhance or Character sheet.")
        }
        guard (1...20).contains(steps), (tier != .klein9B || quality == .compact), width * height <= 1024 * 1024 else {
            return L10n.message("FLUX.2 Region uses up to 20 steps and 1 MP; Klein 9B uses Compact quality.")
        }
        if let regionModelAvailabilityIssue { return regionModelAvailabilityIssue }
        // Generate, Add to queue and Save as card wait for the first check, and say so.
        guard regionModelAvailabilityChecked else { return L10n.message("Checking…") }
        guard invalidRegionCoordinateIDs.isEmpty else { return L10n.message("Enter a number from 0 to 100.") }
        do { _ = try composition.effectivePrompts(globalPrompt: prompt); return nil }
        catch { return L10n.errorMessage(error) }
    }
    /// True when the Region message on screen is the model check's own: only then can finding
    /// or downloading a model part fix it.
    var regionShowsModelIssue: Bool {
        regionModelAvailabilityIssue != nil && regionScopeIssue == regionModelAvailabilityIssue
    }
    private func restoreRegions(_ composition: RegionComposition?) {
        preRegionSettings = nil
        let leavesRegion = regionEnabled && composition == nil
        regionEnabled = composition != nil
        // Leaving Region here must restore a real 9B rung exactly like its switch does:
        // Compact is the Region/editor rung, never an ordinary generation quality.
        if leavesRegion, tier == .klein9B, quality == .compact { useStoredQuality() }
        regionDraftAlgorithm = composition?.algorithm ?? RegionComposition.currentAlgorithm
        regionBackground = composition?.backgroundPrompt ?? ""
        regionDrafts = composition?.regions ?? []
        selectedRegionID = regionDrafts.first?.id
        invalidRegionCoordinateIDs.removeAll()
        if let composition { width = composition.canvasWidth; height = composition.canvasHeight }
        regionRestoreRevision = UUID()
    }
    @discardableResult
    func updateRegionTask(_ id: UUID, prompt: String, composition: RegionComposition, seed: UInt64?) -> Bool {
        guard id != currentItemID, let index = queue.firstIndex(where: { $0.id == id }),
              queue[index].request.regionComposition != nil else { return false }
        var request = queue[index].request
        request.prompt = prompt; request.regionComposition = composition
        request.width = composition.canvasWidth; request.height = composition.canvasHeight
        request.seed = seed ?? UInt64.random(in: 0...UInt64.max)
        do { try RegionGenerationPolicy.validateOriginalRequest(request, referenceCount: 0, hasEdit: false,
            previewEachStep: false, previewEveryStep: false, hasCheckpoint: false) }
        catch { setLocalizedError(L10n.errorMessage(error)); return false }
        queue[index].request = request; queue[index].label = queueLabel(request); queue[index].formRevision = nil
        return true
    }

    private var restoredEffectivePrompt: String?
    private var restoredEditablePrompt: String?
    private var restoredCharacterSheet: CharacterSheetSettings?
    private var restoredLoRASignature: [String] = []
    private var restoredLoRAHashes: [String: String] = [:]

    /// Selected model tier. Persisted across launches; first launch defaults by RAM
    /// (see init). Switching clears the LoRA selection — a dim-4096 adapter fused into the
    /// 4B transformer (or vice versa) is silent weight corruption: the engine only LOGS a
    /// mismatch warning and merges anyway.
    var tier: ModelTier = .klein9B {
        didSet {
            guard tier != oldValue else { return }
            if quality != .compact { lastOrdinaryQuality[oldValue] = quality }
            preRegionSettings?.steps = nil
            preRegionSettings?.quality = nil
            restoredModelSelection = nil
            AppRuntime.defaults.set(tier.rawValue, forKey: Self.tierKey)
            steps = tier.defaultSteps   // reset to the new tier's distilled default
            if tier.qualityPresets.contains(quality) { qualityNeedsPreparedCheck = true } else { useStoredQuality() }
            if regionEnabled && tier == .klein9B { quality = .compact }
            refreshRegionAvailability()
            loraSlots.removeAll()   // wrong-tier adapters must not survive a tier switch
            reloadLoRAs()
            Task { @MainActor in await syncModelState() }  // pill: is THIS tier resident?
            AppLog.info("Model tier changed")
        }
    }
    // Size persists only while it's the USER'S size: adding a reference auto-snaps the
    // dims (preReferenceSize holds the original), and persisting that snap would restore
    // a reference-derived size on relaunch with no reference in sight to explain it.
    var width: Int = 1024 {
        didSet {
            let validated = ReferenceSize.snap(width)
            if width != validated { width = validated }
            if width != oldValue { preRegionSettings?.size = nil }
            guard preReferenceSize == nil else { return }
            AppRuntime.defaults.set(width, forKey: Self.draftWidthKey)
        }
    }
    var height: Int = 1024 {
        didSet {
            let validated = ReferenceSize.snap(height)
            if height != validated { height = validated }
            if height != oldValue { preRegionSettings?.size = nil }
            guard preReferenceSize == nil else { return }
            AppRuntime.defaults.set(height, forKey: Self.draftHeightKey)
        }
    }
    var seedText: String = "" {        // empty = random
        didSet { if seedText != oldValue { seedGenerationID = nil } }
    }

    /// Denoising steps. Klein is distilled (4 = its trained sweet spot), but the engine
    /// accepts ANY step count as a pure runtime parameter — NO model reload, no engine clamp
    /// (Klein 9B renders fine at 10/20/50 steps, just slower). Not persisted
    /// (each launch starts at 4); resets to the tier default on a tier switch; clamped 1…maxSteps.
    var steps: Int = 4 {
        didSet {
            let clamped = min(Self.maxSteps, max(1, steps))
            if clamped != steps { steps = clamped }
            if steps != oldValue { preRegionSettings?.steps = nil }
        }
    }
    static let maxSteps = 50

    /// Guidance stays tier-fixed (1.0 for Klein) and has NO slider on purpose: the distilled
    /// Klein tiers are CFG-free — `usesGuidanceEmbeds` is false in the engine, so it ignores
    /// the value entirely. A guidance control here would be a fake knob (only Dev uses it).
    var guidance: Float { tier.defaultGuidance }

    /// Render-quality rung (quantization preset). Persisted; reset to the tier default when the
    /// tier changes (rungs differ per tier). Drives buildRequest's quant + the download gate.
    var quality: QualityPreset = .medium {
        didSet {
            // Any assignment, also of the same rung (a recipe pinning it after a tier switch), is a
            // choice the deferred prepared-rung check must not overwrite.
            qualityNeedsPreparedCheck = false
            guard quality != oldValue else { return }
            if quality != .compact { lastOrdinaryQuality[tier] = quality }
            // The rung right before Compact (for example the one restored at launch) is the user's.
            else if oldValue != .compact, tier.qualityPresets.contains(oldValue) {
                lastOrdinaryQuality[tier] = oldValue
            }
            preRegionSettings?.quality = nil
            restoredModelSelection = nil
            AppRuntime.defaults.set(quality.rawValue, forKey: Self.qualityKey)
            refreshRegionAvailability()
            guard !isTerminating else { return }
            Task { @MainActor in await syncModelState() }   // pill/CTA reflects the new quant
        }
    }

    private var restoredModelSelection: ModelBundleSelection?
    /// A rung chosen on the main actor without asking the model store; the next model-state
    /// check moves it to a prepared rung if it is not prepared. Any explicit choice clears it.
    private(set) var qualityNeedsPreparedCheck = false
    /// Leaving Compact or switching tier picks the rung Models keeps for the tier. At Quit this is
    /// what the next launch shows; otherwise the model-state check confirms it.
    private func useStoredQuality() {
        do { quality = try ModelsLibrary.storedQuality(tier: tier) }
        catch {
            // Preferences busy right now (Models deleting files, a file lock): keep the user's
            // last ordinary rung for this tier rather than falling to the default.
            quality = lastOrdinaryQuality[tier] ?? (tier == .klein4B ? .low : .standard)
        }
        qualityNeedsPreparedCheck = !isTerminating
    }
    /// A recipe without a usable rung falls back to the tier default without pinning it, so the
    /// model-state check may still move it to a prepared rung.
    private func useRecipeFallbackQuality() {
        quality = tier.defaultQuality
        qualityNeedsPreparedCheck = true
    }
    /// The last rung other than Compact the form had per tier, for when preferences cannot be read.
    private var lastOrdinaryQuality: [ModelTier: QualityPreset] = [:]

    // MARK: State
    var isBusy = false
    private var feedback: GenerationFeedback = .message("")
    var statusMessage: String {
        get { feedback.text(pendingCount: queue.filter { $0.id != currentItemID }.count) }
        set { feedback = .message(newValue) }
    }
    private func setLocalizedStatus(_ message: L10n.Message) {
        feedback = .localized(message)
    }
    var progress: Double = 0           // 0...1
    var etaSeconds: Double? = nil
    var currentStep: Int = 0           // last completed denoise step (for the rail)
    /// Total steps of the CURRENTLY RENDERING item — NOT the live `steps` slider. Drives the
    /// "step X of N" progress + the preview blur, so dragging the slider mid-render doesn't
    /// shift the running render's displayed total or its preview blur.
    var renderSteps: Int = 4
    var imageEditor: ImageEditSession? = nil {
        didSet {
            guard oldValue?.id != imageEditor?.id else { return }
            retireImageEditorLoad()
            oldValue?.cancelMaskRefresh()
            oldValue?.startWaitsForModelCheck = false
            imageEditStartTask?.cancel(); imageEditStartTask = nil
            imageEditCheckedSelection = nil
            imageEditMissingModelPart = nil
            imageEditCheckSlowTask?.cancel(); imageEditCheckSlowTask = nil
            cancelImageEditNaming()
            imageObjectPreparationTask?.cancel()
            imageObjectPreparationTask = nil
            imageObjectPreparationID = nil
            if imageEditor == nil { releaseSelectionModelKeptForEditor() }
        }
    }
    private var editorOpenID = UUID()
    private var editorOpenTask: Task<Void, Never>?
    private var imageObjectPreparationTask: Task<Void, Never>?
    /// Set while a preparation runs, so a click on a released model asks for it only once.
    private var imageObjectPreparationID: UUID?
    /// The editor session whose click already asked to prepare a released model again: a
    /// package that fails to prepare is not recompiled on every click. Cleared by each release.
    private var imageObjectRepreparedSession: UUID?
    /// The idle unload freed the engine but kept the object-selection model for an open editor.
    private var selectionModelKeptForEditor = false
    private var imageEditNamingTask: (id: UUID, sessionID: UUID, revision: UUID, worker: Task<String?, Never>, cancellation: ImageEditObjectNaming.Cancellation)?
    private var imageEditTask: Task<Void, Never>?
    /// Answers with the tier whose parts were checked: the fallback only when the default failed and it resolved.
    private let imageEditAvailability = ModelAvailabilityProbe<(tier: ModelTier, result: Result<ModelBundleSelection?, any Error>)>()
    /// The part the editor's last check found with no connection at all; the editor offers it for download.
    private(set) var imageEditMissingModelPart: ImportableComponent?
    /// The parts the last answer found for an editor session; Preview starts its edit with them.
    private var imageEditCheckedSelection: (session: UUID, tier: ModelTier, selection: ModelBundleSelection?)?
    /// A Preview click waiting for its model check; Stop, Close and Quit cancel it.
    private var imageEditStartTask: Task<Void, Never>?
    /// True while one of the editor's model checks runs, also behind an answer still on screen.
    private(set) var imageEditCheckPending = false
    /// Set once a check has been pending for a noticeable time; a quick one never flashes.
    private(set) var imageEditCheckSlow = false
    private var imageEditCheckSlowTask: Task<Void, Never>?
    private var editorOperationID: UUID?
    var resultImage: CGImage? = nil
    /// Immutable display facts of the image on the canvas; editing the form cannot change them.
    var resultDetails: String? = nil
    var resultModelTier: ModelTier? = nil
    var renderDetails: String? = nil
    var savingResult = false
    private var rawErrorMessage: String?
    private var localizedErrorMessage: L10n.Message?
    var errorMessage: String? {
        get { localizedErrorMessage.map(L10n.tr) ?? rawErrorMessage }
        set { rawErrorMessage = newValue; localizedErrorMessage = nil }
    }
    private func setLocalizedError(_ message: L10n.Message) {
        rawErrorMessage = nil
        localizedErrorMessage = message
    }
    @ObservationIgnored var onGenerationsDeleted: (([Generation], GenerationStore.DeletionReceipt) -> Void)?
    private(set) var privacyRevision = 0
    var lastSavedURL: URL? = nil
    var savedImageCount = 0            // bumped once per gallery save — a MONOTONIC signal the
                                       // Gallery observes; lastSavedURL toggles nil→URL→nil within
                                       // one queue run so it never reaches SwiftUI as a change
    var isModelLoaded = false          // SELECTED tier resident in RAM (drives the status pill)
    var residentTier: ModelTier? = nil // whichever tier the engine actually holds (unload button)
    // Stored (not computed) so the idle canvas doesn't re-stat the disk on every telemetry
    // tick — refreshed by syncModelState (tab switch, tier change, downloads, gen end).
    var transformerMissing = false
    var vaeMissing = false
    var modelMissing = false           // selected tier's transformer not on disk → canvas CTA
    var encoderMissing = false         // selected tier's Qwen3 encoder not on disk → CTA variant
    var lastGenSeconds: Double? = nil  // wall-clock of the last completed generation
    // Render telemetry: what the "frozen" pre-step-1 window is actually doing, the denoise pace,
    // and the app's real peak footprint — recorded per render, shown live and in the gallery.
    var renderPhase: String? = nil       // "Loading model…" / "Encoding & preparing…" until step 1
    var lastStepSeconds: Double? = nil   // smoothed seconds per denoise step (this/last render)
    private var lastTickAt: Date? = nil
    private var peakFootprintGB: Double = 0
    var lastSeed: UInt64? = nil        // seed of the last completed generation (for the canvas overlay)

    // LoRA selection (only adapters compatible with the current tier are offered).
    // UNLIMITED Add/Remove list — the engine fuses adapters sequentially and
    // their deltas SUM with NO count cap; inference RAM stays flat (they fold into the base and
    // their matrices are freed). Each entry has its own strength. Stable UUID id so the dynamic
    // list survives add/remove without ForEach identity churn.
    struct LoRASlot: Identifiable {
        let id = UUID()
        var item: LoRAItem? = nil
        var scale: Float = 1.0
    }
    var availableLoRAs: [LoRAItem] = []
    /// Every compatible adapter on disk, unfiltered by tier — drives the "switch to the
    /// other tier to use these" hint when the current tier has no matching adapters.
    private var allLoRAsOnDisk: [LoRAItem] = []
    /// Adapters on disk built for the OTHER tier (empty unless the active tier has none of its own).
    var loRAsForOtherTier: [LoRAItem] { allLoRAsOnDisk.filter { $0.tier != nil && $0.tier != tier } }
    /// The fuse list — starts empty, grows via Add LoRA (no fixed slot count).
    private var installingRestoredLoRAs = false
    var loraSlots: [LoRASlot] = [] {
        didSet {
            if !installingRestoredLoRAs, Self.slotIdentity(loraSlots) != Self.slotIdentity(oldValue) { recipeRevision = UUID() }
        }
    }
    private static func slotIdentity(_ slots: [LoRASlot]) -> [String] {
        slots.map { "\($0.id)|\($0.item?.url.path ?? "")|\($0.scale)|\($0.item?.trigger ?? "")" }
    }
    /// The slots that actually carry a selection (drives the UI notes and the request).
    var activeLoRASlots: [LoRASlot] { loraSlots.filter { $0.item != nil } }
    /// The placeholder token this slot's trigger answers to ("[trigger]", "[trigger:2]", …) —
    /// numbered by position among the TRIGGERED slots in list order, matching the request's
    /// substitution. Nil when the slot has no selection or no trigger word.
    func triggerPlaceholderToken(for slotID: UUID) -> String? {
        let triggered = activeLoRASlots.filter { $0.item?.trigger.isEmpty == false }
        guard let idx = triggered.firstIndex(where: { $0.id == slotID }) else { return nil }
        return TriggerPlaceholder.token(idx + 1)
    }
    /// True when the live prompt already carries this slot's token (flips the row note from
    /// "appended automatically" to "replaces [trigger]").
    func promptUsesTriggerPlaceholder(for slotID: UUID) -> Bool {
        guard let token = triggerPlaceholderToken(for: slotID) else { return false }
        if prompt.range(of: token, options: .caseInsensitive) != nil { return true }
        // "[trigger:1]" is the explicit spelling of the first token — honor it too.
        return token == TriggerPlaceholder.token(1)
            && prompt.range(of: "[trigger:1]", options: .caseInsensitive) != nil
    }
    var upsamplePrompt = false {
        didSet {
            if upsamplePrompt != oldValue { preRegionSettings?.enhance = nil }
            AppRuntime.defaults.set(upsamplePrompt, forKey: Self.upsampleKey)
        }
    }

    /// Add an adapter to the fuse list (deduped by file — fusing the same file twice just
    /// doubles its effect and would mislead the footer).
    func addLoRA(_ item: LoRAItem) {
        guard !loraSlots.contains(where: { $0.item?.id == item.id }) else { return }
        // MANUAL adds start at the adapter's saved sweet-spot strength (recipe/remix restores go
        // through applyLoRAUses and keep their recorded scale untouched).
        loraSlots.append(LoRASlot(item: item, scale: item.defaultScale ?? 1.0))
    }

    /// Persist the slot's CURRENT strength as this adapter's default (the value future manual
    /// adds pre-select), so a strength that avoids mutations sticks per adapter.
    func saveDefaultScale(_ slotID: UUID) {
        guard let slot = loraSlots.first(where: { $0.id == slotID }), let item = slot.item else { return }
        let scale = slot.scale
        Task { @MainActor in
            _ = await loraStore.setDefaultScale(scale, forFileName: item.fileName)
            reloadLoRAs()   // re-point slots/pickers at the fresh items so defaultScale is visible
            setLocalizedStatus("“\(item.fileName)” now defaults to strength \(scale, specifier: "%.2f").")
        }
    }

    // MARK: LoRA strength sweep

    /// The rung set every sweep renders — brackets the mutation zone (clean 0.75–0.9 vs 1.0+).
    static let sweepScales: [Float] = [0.6, 0.7, 0.8, 0.9, 1.0, 1.1]

    /// Queue one render per strength rung for ONE adapter — same prompt, SAME seed, same
    /// size/steps/other adapters — so strength is the only variable across the series. Starts
    /// right away when the queue is idle; the labels carry the strength for the gallery review.
    func sweepStrength(_ slotID: UUID) {
        guard canGenerate, ensureModelReady() else { return }
        guard let idx = loraSlots.firstIndex(where: { $0.id == slotID }), let item = loraSlots[idx].item else { return }
        idleUnloadTask?.cancel()
        errorMessage = nil
        // One shared seed: a pinned form seed is respected; otherwise draw one and reuse it.
        let seed = seedValue ?? UInt64.random(in: 0 ... UInt64.max)
        let refImages = references.map(\.image)
        let original = loraSlots[idx].scale
        // Built into a local series (not straight into `queue`) so an idle queue can take it
        // as ONE contiguous block at the head — see below.
        var series: [QueueItem] = []
        for scale in Self.sweepScales {
            loraSlots[idx].scale = scale
            let req = buildRequest(seed: seed)
            series.append(QueueItem(request: req, referenceImages: refImages,
                                    label: L10n.tr("sweep \(scale, specifier: "%.2f") · \(item.fileName)"),
                                    sourceGenerationIDs: formGenerationIDs,
                                    sourceImagePaths: promptSourcePaths.union(describedReferencePaths),
                                    formRevision: draftIdentity))
        }
        loraSlots[idx].scale = original
        if queueRunning {
            queue.append(contentsOf: series)
            queueTotal += series.count
            setLocalizedStatus("Strength sweep queued — \(series.count) renders, one seed, \(item.fileName) at 0.6→1.1.")
        } else {
            // Idle queue with drafted tasks: the sweep is what the user asked for NOW — insert
            // it as a contiguous block at the HEAD so it renders first and the drafts follow
            // (same head-insert honesty as generate(); startQueue drains the whole queue).
            let drafted = queue.count
            queue.insert(contentsOf: series, at: 0)
            // startQueue overwrites statusMessage as items run — the "what to do next" guidance
            // lives in the sweep button's tooltip instead, where it can actually be read.
            statusMessage = L10n.tr("Strength sweep — \(series.count) renders, one seed, \(item.fileName) at 0.6→1.1.")
                + (drafted > 0 ? L10n.tr(" \(drafted) drafted task(s) will follow.") : "")
            startQueue()
        }
    }

    /// Remove one adapter row by its stable id.
    func removeLoRA(_ id: LoRASlot.ID) {
        loraSlots.removeAll { $0.id == id }
    }

    /// Remove every adapter from the fuse list.
    func clearAllLoRAs() {
        loraSlots.removeAll()
    }

    // Prompt presets — camera / shot / lighting / style chips appended to the prompt at generation.
    var selectedPresetIDs: Set<String> = []

    // I2I — reference images (empty = T2I mode), capped at `maxReferences`.
    struct ReferenceSlot: Identifiable {
        let id = UUID()
        let image: CGImage
        let url: URL?   // nil when fed from the canvas result before it was saved
    }
    var references: [ReferenceSlot] = []
    struct ReferenceImport {
        let image: CGImage
        let url: URL?
        let snap: Bool
    }
    struct ReferenceReservation: Sendable {
        let ticket: OrderedImportQueue<ReferenceImport>.Ticket
        let operation: AppOperationGate.Lease
        let snap: Bool
    }
    private var referenceImports = OrderedImportQueue<ReferenceImport>()
    var pendingReferenceCount: Int { referenceImports.pendingCount }

    func reserveReferenceImport(snapToFirst: Bool = true) -> ReferenceReservation? {
        guard !GenerationPrivacy.isDeleting else { return nil }
        guard let operation = try? AppOperationGate.shared.beginOperation() else { return nil }
        let snap = snapToFirst && references.isEmpty
        guard let ticket = referenceImports.reserve(existingCount: references.count, limit: Self.maxReferences) else { return nil }
        return ReferenceReservation(ticket: ticket, operation: operation, snap: snap)
    }

    func failReferenceImport(_ reservation: ReferenceReservation) {
        finishReferenceImport(reservation, image: nil, url: nil)
    }

    private func finishReferenceImport(_ reservation: ReferenceReservation, image: CGImage?, url: URL?) {
        defer { reservation.operation.finish() }
        guard referenceImports.contains(reservation.ticket) else { return }
        let value = image.map { ReferenceImport(image: $0, url: url, snap: reservation.snap) }
        let ready = referenceImports.complete(reservation.ticket, value: value)
        for ref in ready { appendReference(ref.image, url: ref.url, snapToFirst: ref.snap && references.isEmpty) }
    }
    // 4 = the model's spec max (Flux2Config.maxReferenceImages). We feed them via the engine's
    // generate(mode:) path, which (unlike the generateImageToImage wrapper) has no 3-image guard.
    // RAM barely scales with ref count (3 refs ≈ 17.7 GB on 32 GB); TIME does (~+3.5 min/ref).
    static let maxReferences = 4
    var isDescribing = false {   // Qwen3.5-VLM is reading the references right now
        // Re-arm hook: a trainingDidBecomeIdle ping landing while a Describe/Ask/Compare holds
        // the MLX pool keeps the queue ARMED (see restartArmedQueueIfReady) — retry the deferred
        // start the moment ANY path releases the flag. A didSet (not per-call-site calls) so
        // every current and future describe path re-checks; the onDescribeIdle closure only
        // pings the TRAINER (TyphoonminigenApp wiring) and never re-reads our armed flag.
        didSet { if oldValue, !isDescribing { restartArmedQueueIfReady() } }
    }
    var vlmAnswer: String? = nil                              // "Ask AI about this image" answer
    private var describedReferencePaths: Set<String> = []
    var vlmComparison: DescribeService.ComparisonResult? = nil   // "Compare to reference" scores
    var isUpscaling = false    // Real-ESRGAN is enlarging the last result

    // Generation queue — "Generate" enqueues `batchCount` items (series of seeds) and renders
    // now; "Add to queue" composes tasks without running. Items run strictly one at a time (the
    // engine actor serializes anyway). request/label are var so a pending task can be edited.
    /// What a queued task actually does. Generation tasks carry their full request snapshot;
    /// an upscale task is self-contained (source file + factor) and runs through the SAME
    /// sequential runner — so renders and upscales line up in one Run All.
    enum QueueTaskKind: Equatable {
        case generation
        case upscale(source: URL, factor: Int)
    }

    struct QueueItem: Identifiable {
        let id = UUID()
        var request: GenerationRequest   // placeholder (never rendered) for upscale tasks
        let referenceImages: [CGImage]
        var label: String        // short prompt excerpt for the queue list
        var kind: QueueTaskKind = .generation
        var sourceGenerationIDs: Set<UUID> = []
        var sourceImagePaths: Set<String> = []
        var formRevision: UUID?
    }
    @ObservationIgnored let modelConnectionPins = ModelConnectionPins()
    var queue: [QueueItem] = [] {
        didSet {
            modelConnectionPins.update(Set(queue.flatMap { $0.request.modelSelection?.references.map(\.id) ?? [] }))
        }
    }
    var queueRunning = false
    var queueDone = 0            // finished items in the current run
    var queueTotal = 0           // total enqueued in the current run
    var batchCount = 1 {         // how many seeds "Generate" enqueues at once
        didSet { AppRuntime.defaults.set(batchCount, forKey: Self.batchKey) }
    }
    var currentItemID: QueueItem.ID? = nil
    private var lastSavedGeneration: Generation?
    private var restoredArchiveGeneration: Generation?
    var lastSavedGenID: UUID? = nil          // gallery id of the on-canvas render
    var lastResultWasCancelled = false       // the kept frame came from a stopped run
    /// Set by runUpscaleTask when Stop lands while its item is still WAITING on the single
    /// Real-ESRGAN gate (never started): the run loop then leaves the item in the queue, so
    /// Stop's "N task(s) kept" message stays true for the waiting task.
    private var stopKeepsCurrentItem = false
    private var unsavedGenerationItemID: QueueItem.ID?

    /// Seed strategy when duplicating a queued task.
    enum SeedMode: Sendable { case newRandom, same, sequential }

    // Live render preview — the engine VAE-decodes the latents after every step and the
    // canvas shows the image taking shape. Costs ~one VAE decode per step (a few seconds
    // per image at 1024²), so it's a toggle.
    var livePreview = false {
        didSet {
            if livePreview != oldValue { preRegionSettings?.preview = nil }
            AppRuntime.defaults.set(livePreview, forKey: Self.livePreviewKey)
        }
    }
    var previewImage: CGImage? = nil
    var previewStep: Int = 0
    var previewEveryStep = false {   // when livePreview is on: show EVERY step (noisy early frames) vs one clean frame at ~75%
        didSet {
            if previewEveryStep != oldValue { preRegionSettings?.preview = nil }
            AppRuntime.defaults.set(previewEveryStep, forKey: Self.previewEveryStepKey)
        }
    }

    // MARK: Internals
    private let engine: FluxEngine
    @ObservationIgnored private let imageEditModelSelection: @Sendable (ModelTier, QualityPreset) throws -> ModelBundleSelection?
    @ObservationIgnored private let imageEditToken: @Sendable (ModelTier) -> String?
    @ObservationIgnored private let imageEditObjectName: @Sendable (ImageEditRaster, ImageEditMask) throws -> String?
    private let store: GenerationStore
    private let loraStore: LoRAStore
    private let recipeLoRADiscovery: @Sendable () async -> [LoRAItem]
    private let sessionStats: SessionStats
    private var genTask: Task<Void, Never>? = nil
    private var describeTask: Task<Void, Never>? = nil
    private var archiveDescribeTask: Task<String, Error>?
    private var archiveLoadID: UUID?
    private var genStart: Date? = nil
    private var cancelledGen = false
    // Bumped at the start of every queue item. Late MainActor hops (a preview checkpoint
    // landing after cancel) and the sleeping idle-unload task check it so a stale callback
    // can't re-pin an old preview or unload right under a fresh run.
    private var generationEpoch = 0
    private var preReferenceSize: (width: Int, height: Int)? = nil  // dims to restore on Remove
    private var idleUnloadTask: Task<Void, Never>? = nil   // frees ~9–19 GB when the user walks away
    // Single-slot reload (same pattern as LoRAViewModel.reload): reloadLoRAs fires on appear,
    // every tier switch and saveDefaultScale — without cancel-before-replace, overlapping
    // discover() snapshots could apply out of order (an older list landing over a newer one).
    private var reloadLoRAsTask: Task<Void, Never>? = nil
    // Bumped per syncModelState call: its disk probe runs detached, so two overlapping syncs
    // (a download-finished ping racing the tab's .task) could resolve out of order — only the
    // freshest snapshot may land, or a stale "missing" reading would stick until the next event.
    private var modelProbeEpoch = 0
    private static let idleUnloadMinutes = 15

    init(engine: FluxEngine, store: GenerationStore, loraStore: LoRAStore, sessionStats: SessionStats,
         recipeLoRADiscovery: (@Sendable () async -> [LoRAItem])? = nil,
         imageEditModelSelection: (@Sendable (ModelTier, QualityPreset) throws -> ModelBundleSelection?)? = nil,
         imageEditToken: (@Sendable (ModelTier) -> String?)? = nil,
         imageEditObjectName: (@Sendable (ImageEditRaster, ImageEditMask) throws -> String?)? = nil) {
        self.engine = engine
        self.imageEditModelSelection = imageEditModelSelection ?? { try ModelsLibrary.selection(tier: $0, quality: $1, namingFailedPart: true, explainsConnection: true) }
        self.imageEditToken = imageEditToken ?? { HFToken.current(for: $0) }
        self.imageEditObjectName = imageEditObjectName ?? {
            try ImageEditObjectNaming.identify(image: $0.image(), selection: $1)?.name
        }
        self.store = store
        self.loraStore = loraStore
        self.recipeLoRADiscovery = recipeLoRADiscovery ?? { await loraStore.discover() }
        self.sessionStats = sessionStats
        // Restore the preset selection from the last launch, dropping ids that no longer exist
        // (e.g. a deleted custom chip) AND ids hidden via the context menu — otherwise a hidden
        // built-in would come back ALREADY selected, silently re-entering the prompt.
        let saved = AppRuntime.defaults.array(forKey: Self.presetSelectionKey) as? [String] ?? []
        selectedPresetIDs = Set(saved.filter { PresetCatalog.category(for: $0) != nil })
            .subtracting(CustomPresetStore.shared.hiddenIDs)
        // Tier: stored preference wins; on first launch auto-detect by RAM. 9B peaks at
        // ~19–20 GB phys_footprint (measured on the 32 GB M4) + ~4–5 GB macOS, so 24 GB
        // machines land at the edge — only ≥32 GB defaults to 9B.
        if let raw = AppRuntime.defaults.string(forKey: Self.tierKey),
           let storedTier = ModelTier(rawValue: raw) {
            tier = storedTier
        } else if ramGB < 32 {
            tier = .klein4B
        }
        // Seed a neutral sample prompt whenever the box would otherwise be empty on launch —
        // so first use AND a fresh start after "Remove all data" aren't an intimidating blank
        // field. The prompt is session-only (never persisted — privacy), so this re-seeds on
        // each launch until the user types their own; it never overwrites typed text mid-session.
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt = "A serene mountain lake at sunrise, soft mist over the water, pine forest, warm golden light"
        }
        // Restore the draft form (prompt intentionally absent — see its declaration).
        // The didSet observers fire on these assignments and write the same values back —
        // harmless. Width/height are validated so a corrupted default can't smuggle in an
        // unsafe generation size.
        AppRuntime.defaults.removeObject(forKey: "draftPrompt")  // scrub prompt drafts saved by older builds
        let w = AppRuntime.defaults.integer(forKey: Self.draftWidthKey)
        let h = AppRuntime.defaults.integer(forKey: Self.draftHeightKey)
        // Validate restored drafts on the engine's /16 latent grid.
        if (ReferenceSize.minSide...ReferenceSize.maxSide).contains(w) { width = ReferenceSize.snap(w) }
        if (ReferenceSize.minSide...ReferenceSize.maxSide).contains(h) { height = ReferenceSize.snap(h) }
        // Live preview defaults to Off. The default is applied ONCE, to existing installs too;
        // afterwards the user's own choice persists normally.
        if AppRuntime.defaults.bool(forKey: Self.previewDefaultOffKey) {
            if AppRuntime.defaults.object(forKey: Self.livePreviewKey) != nil {
                livePreview = AppRuntime.defaults.bool(forKey: Self.livePreviewKey)
            }
            previewEveryStep = AppRuntime.defaults.bool(forKey: Self.previewEveryStepKey)
        } else {
            // didSet does NOT fire for assignments inside init, so persist explicitly —
            // otherwise the stale stored value reloads on the next launch and the new
            // Off-default is lost after one run.
            AppRuntime.defaults.set(true, forKey: Self.previewDefaultOffKey)
            AppRuntime.defaults.set(false, forKey: Self.livePreviewKey)
            AppRuntime.defaults.set(false, forKey: Self.previewEveryStepKey)
            livePreview = false
            previewEveryStep = false
        }
        upsamplePrompt = AppRuntime.defaults.bool(forKey: Self.upsampleKey)
        let batch = AppRuntime.defaults.integer(forKey: Self.batchKey)
        if (1...8).contains(batch) { batchCount = batch }
        // Steps ALWAYS start at 4 on launch (Klein's distilled sweet spot) — explicit and hard, not
        // via tier.defaultSteps, so it can't drift if an engine default changes. A previous session's
        // value is never restored (a stale 50 would quietly cost 12-min renders). Loading a Library
        // card still applies THAT card's pinned steps; only a fresh/blank start is 4.
        steps = 4
        // Restore the quality rung — only if it's valid for the resolved tier.
        if let qraw = AppRuntime.defaults.string(forKey: Self.qualityKey),
           let q = QualityPreset(rawValue: qraw), tier.qualityPresets.contains(q) {
            quality = q
        } else {
            quality = tier.defaultQuality
        }
        lastOrdinaryQuality[tier] = quality   // init assignments do not run the observer
    }

    private static let presetSelectionKey = "selectedPresetIDs"
    private static let tierKey = "selectedModelTier"
    private static let previewEveryStepKey = "previewEveryStep"
    private static let draftWidthKey = "draftWidth"
    private static let draftHeightKey = "draftHeight"
    private static let livePreviewKey = "livePreview"
    private static let previewDefaultOffKey = "previewDefaultOffApplied"   // one-time migration to Off-by-default
    private static let upsampleKey = "upsamplePrompt"
    private static let batchKey = "batchCount"
    private static let qualityKey = "qualityPreset"

    /// Physical RAM in GB (drives the tier default and the 9B-on-small-Mac warning).
    var ramGB: Int { SystemRAM.installedGB }

    /// Output area past which Klein quality degrades (mutations) — its sweet spot is
    /// ~1.05 MP regardless of tier; the engine has no working size guard of its own.
    /// 1_100_000 so 1152×1024 (1.18 MP) already warns, 1024×1024 doesn't.
    var sizeIsLarge: Bool { width * height > 1_100_000 }

    /// Max generation AREA (px) this Mac can VAE-decode without the GPU aborting. <16 GB
    /// (i.e. 8 GB) crashes above ~0.8 MP — 896²=0.80 MP works, 1024²=1.05 MP aborts (GPU
    /// command-buffer OOM → mlx check_error throw → abort). 16/32 GB take the full range.
    /// Shared with the engine's hard floor so the two clamps can't silently diverge.
    var maxGenArea: Int { ReferenceSize.maxArea(forInstalledGB: ramGB) }

    /// Clamp to `maxGenArea` on the engine's /16 grid. No-op for valid sizes that fit.
    func clampedSizeForRAM(_ w: Int, _ h: Int) -> (width: Int, height: Int) {
        ReferenceSize.capped(width: w, height: h, maxArea: maxGenArea)
    }

    // NOTE: no isBusy gate — while the queue runs the same button ADDS to the queue
    // (an isBusy check here would silently swallow every "Add to queue" click).
    var canGenerate: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && !isDescribing   // VLM holds ~3 GB + GPU — finish describing before generating
        && archiveLoadID == nil
        && pendingReferenceCount == 0
        && !AppOperationGate.shared.isInMaintenance
        && !GenerationPrivacy.isDeleting
        && regionScopeIssue == nil
        && !seedIsInvalid  // disable button instead of showing an error after tap
    }

    /// Accept digits or a conventional thousands-grouped seed; never strip signs or words.
    static func seedDigits(_ text: String) -> String? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func digits(_ text: String) -> Bool { !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) } }
        if raw.isEmpty || digits(raw) { return raw }
        for separator in [",", " ", "\u{00a0}", "\u{202f}"] where raw.contains(separator) {
            let groups = raw.components(separatedBy: separator)
            if groups.count > 1, let first = groups.first, (1...3).contains(first.count),
               digits(first), groups.dropFirst().allSatisfy({ $0.count == 3 && digits($0) }) {
                return groups.joined()
            }
        }
        return nil
    }

    var seedValue: UInt64? {
        return Self.seedDigits(seedText).flatMap(UInt64.init)
    }

    var seedIsInvalid: Bool {
        return !seedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seedValue == nil
    }

    /// Human-friendly time of the last generation, e.g. "47 s" or "2 min 27 s".
    var lastGenText: String? {
        guard let s = lastGenSeconds else { return nil }
        if s < 60 { return String(format: "%.0f s", s) }
        return L10n.tr("\(Int(s) / 60) min \(Int(s) % 60) s")
    }

    // MARK: Actions

    /// Generate-screen primary: enqueue `batchCount` items (one per seed) and start the run if
    /// the queue is idle. With a fixed seed the series uses seed, seed+1, … (reproducible).
    func generate() {
        guard canGenerate, ensureModelReady() else { return }
        idleUnloadTask?.cancel()
        errorMessage = nil
        if queueRunning {
            guard enqueueFromForm() else { return }
            feedback = .queued
            AppLog.info("Generation tasks added to queue")
            return
        }
        // Idle queue holding DRAFTED tasks: Generate means "render THIS now", so the fresh
        // batch head-inserts at index 0 and the drafts follow — startQueue drains the whole
        // queue, and silently rendering every draft BEFORE the user's explicit ask would be the
        // same trap enqueueUpscales documents. Here the drafts still run, but after the ask
        // and with an honest note.
        let drafted = queue.count
        guard enqueueFromForm() else { return } // Relocate the successfully captured batch below.
        if drafted > 0 {
            let fresh = Array(queue[drafted...])
            queue.removeSubrange(drafted...)
            queue.insert(contentsOf: fresh, at: 0)
            setLocalizedStatus("Rendering now — \(drafted) drafted task(s) will follow.")
            AppLog.info("Generation task placed before drafted tasks")
        }
        startQueue()
    }

    /// "Add to queue": compose a task (or batch) from the current form WITHOUT starting the run
    /// — build a list of different prompts, then "Run all" on the Queue tab.
    func addTaskToQueue() {
        guard canGenerate else { return }
        // Drafting does not use the resident model. Keep its existing idle deadline;
        // starting the queue cancels the timer when GPU work actually begins.
        errorMessage = nil
        guard enqueueFromForm() else { return }
        feedback = .queued
        AppLog.info("Generation tasks added to queue")
    }

    /// Library quick-add: append ONE task built from a scene recipe — its subject +
    /// chips, combined with the CURRENT technical settings (tier, size, LoRA). Doesn't touch the form
    /// or the canvas and works while a render runs, so you can line up several scenes and walk away.
    /// Each add gets its OWN random seed (a varied batch must not share one — pin a specific seed
    /// later via the Queue editor). Returns the new queue length.
    @discardableResult
    func enqueueScene(_ recipe: SceneRecipe) -> Int {
        do { try recipe.validateRegion() } catch { setLocalizedError(L10n.errorMessage(error)); return queue.count }
        guard !GenerationPrivacy.isDeleting else { return queue.count }
        if let archived = recipe.archivedGeneration {
            errorMessage = nil
            do {
                let ids = recipe.managedReferenceIDs ?? archived.managedReferenceIDs ?? []
                let images = try ids.map { try ManagedReferenceStore.load($0) }
                guard images.count == (archived.replay?.referenceCount ?? ids.count),
                      archived.replay?.referencePixelHashes == nil || archived.replay?.referencePixelHashes == ids,
                      let targetTier = recipe.tier ?? ModelTier(rawValue: archived.modelTier) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let requestedQuality = recipe.quality ?? archived.quality.flatMap(QualityPreset.init(rawValue:))
                let targetQuality: QualityPreset = recipe.regionComposition != nil && targetTier == .klein9B
                    ? .compact : (requestedQuality.flatMap { targetTier.qualityPresets.contains($0) ? $0 : nil } ?? targetTier.defaultQuality)
                let w = recipe.aspectW ?? archived.width, h = recipe.aspectH ?? archived.height
                let pinned = w < 512 || h < 512 ? Self.aspectSize(w, h) : (width: w, height: h)
                let size = clampedSizeForRAM(pinned.width, pinned.height)
                let suffix = PresetCatalog.suffix(for: normalizedPresetIDs(recipe.chipIDs), ignoringHidden: true)
                let cardPrompt = recipe.subjectExample + (suffix.isEmpty ? "" : ", " + suffix)
                let effective = recipe.characterSheet.map { CharacterSheetPrompt.build(subject: cardPrompt, settings: $0) } ?? cardPrompt
                let req = GenerationRequest(prompt: effective, tier: targetTier,
                    quant: targetTier.quantConfig(for: targetQuality), width: size.width, height: size.height,
                    steps: min(Self.maxSteps, max(1, recipe.steps ?? archived.steps)), guidance: archived.guidance,
                    seed: recipe.seed ?? UInt64.random(in: 0...UInt64.max),
                    loras: targetTier.rawValue == archived.modelTier ? (archived.replay?.loras ?? archived.loras ?? []) : [],
                    upsamplePrompt: false,
                    quality: targetQuality.rawValue, referenceImagePaths: try ids.map { try ManagedReferenceStore.url(for: $0).path },
                    modelSelection: targetTier.rawValue == archived.modelTier && targetQuality.rawValue == archived.quality
                        ? archived.modelSelection : (try? ModelsLibrary.selection(tier: targetTier, quality: targetQuality)),
                    characterSheet: recipe.characterSheet,
                    characterSheetSubject: recipe.characterSheet == nil ? nil : cardPrompt,
                    regionComposition: recipe.regionComposition)
                try RegionGenerationPolicy.validateOriginalRequest(req, referenceCount: images.count, hasEdit: false,
                    previewEachStep: false, previewEveryStep: false, hasCheckpoint: false)
                queue.append(QueueItem(request: req, referenceImages: images, label: queueLabel(req)))
                if queueRunning { queueTotal += 1 }
                return queue.count
            } catch {
                setLocalizedError("This archive is missing a saved reference. Restore it before generating.")
                return queue.count
            }
        }
        errorMessage = nil   // a stale render error would otherwise hide the "Added — N in queue" confirmation in the Library
        // The scene's chips apply via buildRequest's ignoringHidden suffix — no need to permanently
        // un-hide them globally (a queue-add must not mutate the user's hidden-chip set).
        // Each Library add gets its OWN random seed: queuing a batch of DIFFERENT scenes must not
        // stamp them all with the form's pinned seed (a fixed seed is for reproducing ONE
        // composition, not a varied batch). Pin a specific seed by editing the task in the Queue.
        // A recipe with a pinned seed reproduces its bundled preview; otherwise a fresh random one.
        let seed = recipe.seed ?? UInt64.random(in: 0 ... UInt64.max)
        // A recipe pinned to the OTHER tier can't take the form's LoRAs (a cross-tier fuse is
        // silent weight corruption) — exclude them from the BUILD itself, not just the request:
        // buildRequest bakes each adapter's trigger word into the prompt, so clearing req.loras
        // after the fact would leave dangling trigger words steering the render.
        let crossTier = recipe.tier.map { $0 != tier } ?? false
        var req = buildRequest(seed: seed,
                               promptOverride: recipe.subjectExample,
                               presetIDsOverride: normalizedPresetIDs(recipe.chipIDs),
                               characterSheetOverride: recipe.characterSheet,
                               includeLoRAs: !crossTier && recipe.regionComposition == nil, regionOverride: recipe.regionComposition)
        // Bake the recipe's pinned settings so a QUEUED scene renders like its preview too (the
        // loadScene path does this via the form; the queue path bakes them straight into the request).
        if let t = recipe.tier, t != req.tier {
            req.tier = t
            req.loras = []   // belt-and-braces — includeLoRAs:false above already excluded them (and their triggers)
            // Clamp to the TARGET tier's rungs like the sibling branch below: a 4B card pinned to
            // Low, tier-flipped to 9B in the editor, would otherwise hit quantConfig's default
            // fallback (qint8 — a rung 9B never offers) and silently degrade every render.
            let inherited = t.qualityPresets.contains(quality) ? quality : t.defaultQuality
            let q = recipe.quality.flatMap { t.qualityPresets.contains($0) ? $0 : nil } ?? inherited
            req.steps = t.defaultSteps
            req.quality = q.rawValue
            req.quant = t.quantConfig(for: q)
        } else if let q = recipe.quality, req.tier.qualityPresets.contains(q) {
            req.quality = q.rawValue
            req.quant = req.tier.quantConfig(for: q)
        }
        if let s = recipe.steps { req.steps = min(Self.maxSteps, max(1, s)) }
        if recipe.aspectW == nil || recipe.aspectH == nil, let previous = preReferenceSize {
            let c = clampedSizeForRAM(previous.width, previous.height)
            req.width = c.width; req.height = c.height
        }
        if let w = recipe.aspectW, let h = recipe.aspectH {
            let sz = Self.aspectSize(w, h)
            let c = clampedSizeForRAM(sz.width, sz.height)
            req.width = c.width
            req.height = c.height
        }
        // A scene is text-to-image — don't inherit the form's leftover references (that would
        // silently turn it into an I2I run). buildRequest already empties refPaths for an override.
        if recipe.regionComposition != nil, req.tier == .klein9B {
            req.quality = QualityPreset.compact.rawValue
            req.quant = req.tier.quantConfig(for: .compact)
        }
        req.modelSelection = try? ModelsLibrary.selection(components: req.modelComponents)
        if let region = recipe.regionComposition {
            req.width = region.canvasWidth; req.height = region.canvasHeight; req.upsamplePrompt = false
            do { try RegionGenerationPolicy.validateOriginalRequest(req, referenceCount: 0, hasEdit: false,
                previewEachStep: false, previewEveryStep: false, hasCheckpoint: false) }
            catch { setLocalizedError(L10n.errorMessage(error)); return queue.count }
        }
        queue.append(QueueItem(request: req, referenceImages: [], label: queueLabel(req)))
        if queueRunning { queueTotal += 1 }
        AppLog.info("Scene added to queue")
        return queue.count
    }

    /// Inline-edit a PENDING queued task (prompt / size / seed). Size is clamped to Klein's
    /// 512–1536 range and snapped to /16; a nil seed renders random. The task that
    /// is currently rendering can't be edited.
    func updateTask(_ id: UUID, prompt: String, width: Int, height: Int, seed: UInt64?, steps: Int, quality: QualityPreset) {
        guard id != currentItemID, let idx = queue.firstIndex(where: { $0.id == id }),
              queue[idx].kind == .generation, queue[idx].request.regionComposition == nil else { return }   // Region has its own atomic editor
        if queue[idx].request.prompt != prompt {
            queue[idx].formRevision = nil
            // The queue editor edits the composed prompt. A manual rewrite no longer
            // has an exact structured subject to restore; retain the literal recipe.
            queue[idx].request.characterSheet = nil
            queue[idx].request.characterSheetSubject = nil
        }
        queue[idx].request.prompt = prompt
        queue[idx].request.steps = min(Self.maxSteps, max(1, steps))
        // Quality change also re-derives the quant the pipeline loads with.
        queue[idx].request.quality = quality.rawValue
        queue[idx].request.quant = queue[idx].request.tier.quantConfig(for: quality)
        if queue[idx].request.modelSelection?.references.map(\.component) != queue[idx].request.modelComponents {
            queue[idx].request.modelSelection = try? ModelsLibrary.selection(components: queue[idx].request.modelComponents)
        }
        // Snap to /16 AND clamp to the RAM-safe area, so an edited task can't store a recipe whose
        // recorded size disagrees with the pixels actually rendered (the engine re-clamps its copy).
        let c = ReferenceSize.capped(width: width, height: height, maxArea: maxGenArea)
        queue[idx].request.width = c.width
        queue[idx].request.height = c.height
        queue[idx].request.seed = seed
        queue[idx].label = queueLabel(queue[idx].request)
        // Surface a silent size adjustment (out-of-range / RAM cap / /16 snap) instead of just
        // saving a different size than the user typed.
        if c.width != width || c.height != height {
            setLocalizedStatus("Task \(idx + 1) updated — size adjusted to \(c.width)×\(c.height).")
        } else {
            setLocalizedStatus("Task \(idx + 1) updated")
        }
    }

    /// Cross-queue handoff: "Run all" pressed while the trainer holds the GPU ARMS the queue
    /// instead of failing against the busy engine; TrainingViewModel pings `trainingDidBecomeIdle()`
    /// when its runs/queue/captioning are all done and the armed queue starts by itself.
    var queueArmedAfterTraining = false
    var isTrainingBusy: (() -> Bool)? = nil   // wired in TyphoonminigenApp
    /// Reverse handoff (wired in TyphoonminigenApp): fired after Describe/Ask/Compare release the
    /// engine latch, so a queued training/caption job that bailed against it can start now.
    var onDescribeIdle: (() -> Void)? = nil
    /// Second reverse handoff (wired in TyphoonminigenApp): fired when the generation queue ends —
    /// finished, failed, or stopped — and the engine is free. A queued training/caption job that
    /// bailed against a running render sits re-inserted at the trainer's queue head; without this
    /// ping nothing ever re-drains it and it stalls despite the "starts automatically" promise.
    var onGenerationIdle: (() -> Void)? = nil

    /// Queue-tab "Run all": start the composed queue.
    func runAll() {
        guard !GenerationPrivacy.isDeleting else { return }
        guard !isDescribing else {
            setLocalizedError("Finish describing the reference first — it's using the GPU.")
            return
        }
        guard !queueRunning, !queue.isEmpty, !isBusy, editorOperationID == nil else { return }
        // Gate on what the QUEUE will actually render, not the form's tier/quality chip
        // (ensureModelReady reads self.tier): otherwise a runnable all-4B queue would refuse to
        // start because the form sits on an undownloaded 9B — and the armed-after-training auto-start
        // funnels through here with whatever the form happens to show. First missing item wins
        // the error. Upscale-only queues skip entirely (Real-ESRGAN needs no transformer);
        // model presence per (tier, variant) is probed once — isDownloaded walks a multi-GB
        // directory, and a long single-tier queue must not repeat that walk per item.
        var probed = Set<ModelBundleSelection>()
        for idx in queue.indices {
            guard case .generation = queue[idx].kind else { continue }
            do {
                if queue[idx].request.modelSelection == nil {
                    queue[idx].request.modelSelection = try ModelsLibrary.selection(components: queue[idx].request.modelComponents)
                }
                if let selection = queue[idx].request.modelSelection, probed.insert(selection).inserted {
                    try ExternalModels.requireGenerationSources(queue[idx].request)
                }
            } catch {
                setLocalizedError(L10n.errorMessage(error)); statusMessage = ""
                return
            }
        }
        idleUnloadTask?.cancel()
        errorMessage = nil
        startQueue()   // arms instead of starting while the trainer holds the GPU (gate lives there)
    }

    // MARK: Queued upscales

    /// Queue one ×N upscale per source image (gallery batch action). Self-contained tasks —
    /// they run in queue order, each with its own error isolation, and start right away when
    /// the queue is idle (fire-and-forget: select the keepers, queue ×4, walk away).
    func enqueueUpscales(_ sources: [URL], factor: Int) {
        guard !GenerationPrivacy.isDeleting else { return }
        guard !sources.isEmpty else { return }
        for src in sources {
            // The request field is a never-rendered placeholder (kind drives execution).
            let placeholder = GenerationRequest(prompt: "", tier: tier, quant: tier.quantConfig(for: quality),
                                                steps: 1, guidance: 1.0, seed: 0)
            queue.append(QueueItem(request: placeholder, referenceImages: [],
                                   label: "×\(factor) · \(src.lastPathComponent)",
                                   kind: .upscale(source: src, factor: factor)))
        }
        if queueRunning {
            queueTotal += sources.count
            setLocalizedStatus(sources.count == 1
                ? L10n.message("Queued \(sources.count) upscale ×\(factor).")
                : L10n.message("Queued \(sources.count) upscales ×\(factor)."))
        } else if queue.allSatisfy({ if case .upscale = $0.kind { return true } else { return false } }) {
            setLocalizedStatus(sources.count == 1
                ? L10n.message("Upscaling \(sources.count) image ×\(factor)…")
                : L10n.message("Upscaling \(sources.count) images ×\(factor)…"))
            startQueue()
        } else {
            // The idle queue holds DRAFTED generation tasks — auto-starting the upscales would
            // silently fire those renders too. Leave the composed queue to an explicit Run all.
            setLocalizedStatus(sources.count == 1
                ? L10n.message("Queued \(sources.count) upscale ×\(factor) — the queue has drafted tasks; press Run all when ready.")
                : L10n.message("Queued \(sources.count) upscales ×\(factor) — the queue has drafted tasks; press Run all when ready."))
        }
    }

    /// Run one queued upscale. The source can vanish between enqueue and run (Finder delete,
    /// gallery delete) — skip with a readable note instead of failing the whole queue.
    private func runUpscaleTask(source: URL, factor: Int) async -> Bool {
        guard FileManager.default.fileExists(atPath: source.path) else {
            setLocalizedError("Upscale skipped — \(source.lastPathComponent) is gone (moved or deleted).")
            return false
        }
        errorMessage = nil
        // Per-item live state: without this the mixed queue would keep the PREVIOUS render's
        // "100% · step N/N" on the header/rail through every upscale item.
        progress = 0
        etaSeconds = nil
        currentStep = 0
        // A queued upscale is real work exactly like a render item: the footer's Stop button
        // gates on isBusy and the rail's state word reads it too — without this an upscale-only
        // queue would show "idle" with no way to stop, and runOne only flips the flag for GENERATION
        // items (the upscale dispatch happens before it). The queue-end block resets it, same as
        // for renders. isUpscaling swings alongside so the rail can say "upscaling" (not the
        // "warming up" lie of step 0) and the canvas ×2/×4 buttons pause for the duration.
        isBusy = true
        isUpscaling = true
        renderPhase = L10n.tr("Upscaling ×\(factor)…")
        setLocalizedStatus("Upscaling ×\(factor) — \(source.lastPathComponent)…")
        defer {
            renderPhase = nil
            isUpscaling = false
        }
        while true {
            // A DIRECT upscale (canvas ×2/×4, gallery detail) may hold the single Real-ESRGAN
            // gate — WAIT for it instead of burning the whole queued batch on instant "busy".
            while UpscaleService.isBusy {
                setLocalizedStatus("Waiting for the current upscale to finish…")
                try? await Task.sleep(for: .milliseconds(500))
                if cancelledGen || Task.isCancelled {
                    // Stop while still WAITING (nothing ran): leave the item queued — the run
                    // loop honors this flag, keeping Stop's "N task(s) kept" promise instead of
                    // silently consuming a task that never started.
                    stopKeepsCurrentItem = true
                    return false
                }
            }
            do {
                let out = try await UpscaleService.upscale(source, scale: factor,
                    onStatus: { msg in Task { @MainActor in self.statusMessage = msg } })
                setLocalizedStatus("Upscaled ×\(factor): \(out.lastPathComponent)")
                AppLog.info("Queued upscale completed")
                return true
            } catch UpscaleService.UpscaleError.busy {
                continue   // lost the check-then-acquire race — back to the wait loop
            } catch {
                setLocalizedError("Upscale failed for \(source.lastPathComponent): \(L10n.error(error))")
                AppLog.error("Queue upscale (1 operation failed)")
                return false
            }
        }
    }

    func disarmAfterTraining() {
        queueArmedAfterTraining = false
        statusMessage = ""
    }

    /// Called by the training side the moment it's fully idle — fire the armed queue (re-runs
    /// every runAll gate, so a queue that emptied or a busy engine is handled, not assumed).
    func trainingDidBecomeIdle() {
        restartArmedQueueIfReady()
    }

    /// Fire the armed queue only when nothing blocks it anymore (training idle AND no VLM
    /// describe on the shared MLX pool) — and KEEP the arm otherwise. Disarming before runAll
    /// would let a Describe running at that instant hit runAll's isDescribing guard and kill
    /// the auto-start for good. The retry fires from isDescribing's didSet the moment the
    /// describe releases the flag.
    private func restartArmedQueueIfReady() {
        guard queueArmedAfterTraining, !isBusy, editorOperationID == nil, !queueRunning,
              !isDescribing, isTrainingBusy?() != true else { return }
        queueArmedAfterTraining = false
        runAll()
    }

    /// The selected model + encoder must be on disk before a run — otherwise the engine fetches
    /// gigabytes silently mid-generation. (Queued mixed-tier items are re-checked per item.)
    private func ensureModelReady() -> Bool {
        do {
            let selection = try restoredModelSelection ?? ModelsLibrary.selection(tier: tier, quality: quality, namingFailedPart: true)
            _ = try ModelsLibrary.resolve(selection, namingFailedPart: true)
            return true
        } catch {
            setLocalizedError(L10n.errorMessage(error)); statusMessage = ""
            return false
        }
    }

    /// Append `batchCount` tasks built from the CURRENT form (does not start the run).
    private func enqueueFromForm() -> Bool {
        let baseSeed = seedValue
        let refImages = references.map(\.image)   // snapshot — items keep their own references
        let count = regionEnabled ? 1 : max(1, batchCount)
        for i in 0 ..< count {
            let seed = baseSeed.map { $0 &+ UInt64(i) } ?? UInt64.random(in: 0 ... UInt64.max)
            let req = buildRequest(seed: seed)
            do { try RegionGenerationPolicy.validateOriginalRequest(req, referenceCount: refImages.count, hasEdit: false,
                previewEachStep: false, previewEveryStep: false, hasCheckpoint: false) }
            catch { setLocalizedError(L10n.errorMessage(error)); return false }
            queue.append(QueueItem(request: req, referenceImages: refImages, label: queueLabel(req),
                                   sourceGenerationIDs: formGenerationIDs,
                                    sourceImagePaths: promptSourcePaths.union(describedReferencePaths),
                                   formRevision: draftIdentity))
        }
        if queueRunning { queueTotal += count }
        return true
    }

    /// Assemble the effective request from the CURRENT form state (prompt + LoRA trigger +
    /// preset phrases + size + references' paths).
    /// `promptOverride`/`presetIDsOverride` let the Library queue a SCENE (its own subject + chips)
    /// without disturbing the form; nil = use the live form (the normal Generate / Add-to-queue path).
    /// `includeLoRAs: false` builds WITHOUT the form's adapters — prompt triggers included: a
    /// cross-tier scene can't fuse them, and stripping req.loras afterwards would leave their
    /// trigger words baked into the prompt (dangling steering with no adapter behind it).
    private func buildRequest(seed: UInt64, promptOverride: String? = nil, presetIDsOverride: Set<String>? = nil,
                              characterSheetOverride: CharacterSheetSettings? = nil,
                              includeLoRAs: Bool = true, regionOverride: RegionComposition? = nil) -> GenerationRequest {
        // Belt-and-braces: never let a wrong-tier adapter into a request. The tier didSet
        // clears the selections, but if any window ever lets one slip through, the engine
        // would FUSE it with only a log warning (dim 3072 vs 4096 = corrupted weights).
        // Also dedupe by file — fusing the same adapter twice doubles its effect.
        var seenFiles = Set<String>()
        let activeLoRAs: [(item: LoRAItem, scale: Float)] = !includeLoRAs ? [] : loraSlots.compactMap { slot in
            guard let item = slot.item, item.tier == tier,
                  seenFiles.insert(item.url.path).inserted else { return nil }   // same key as the engine's dedupe
            return (item, slot.scale)
        }
        // Auto-append each selected LoRA's trigger word so it's never forgotten.
        // A literal [trigger] / [trigger:N] places the word mid-sentence instead — resolved
        // FIRST, so a substituted trigger satisfies the word-boundary check below (no double
        // add) and the request/recipe carry the prompt the model actually saw.
        var effectivePrompt = TriggerPlaceholder.resolve(
            in: promptOverride ?? prompt,
            triggers: activeLoRAs.compactMap { $0.item.trigger.isEmpty ? nil : $0.item.trigger })
        for (item, _) in activeLoRAs where !item.trigger.isEmpty {
            // Word-boundary match, not substring: a trigger "art" must still be added to a
            // prompt that only contains "smart" (the UI promised the trigger would be added).
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: item.trigger) + "\\b"
            if effectivePrompt.range(of: pattern, options: [.regularExpression, .caseInsensitive]) == nil {
                effectivePrompt += (effectivePrompt.isEmpty ? "" : ", ") + item.trigger
            }
        }
        // A Library scene (override args set) is its OWN composition — it must not inherit the
        // form's leftover references or write back to the form/status.
        let isOverride = promptOverride != nil || presetIDsOverride != nil
        // Append selected preset phrases (camera/technical last so the subject stays front-loaded).
        // A scene queued from the Library passes its OWN chip ids here instead of the form's,
        // ignoringHidden so a chip the user hid still applies WITHOUT globally un-hiding it.
        let suffix = presetIDsOverride.map { PresetCatalog.suffix(for: $0, ignoringHidden: true) } ?? presetSuffix
        if !suffix.isEmpty {
            effectivePrompt += (effectivePrompt.isEmpty ? "" : ", ") + suffix
        }
        let exactReplay = !isOverride && prompt == restoredEditablePrompt && selectedPresetIDs.isEmpty
            && characterSheet == restoredCharacterSheet && !upsamplePrompt
            && currentLoRASignature == restoredLoRASignature
        let sheet = isOverride ? characterSheetOverride : characterSheet
        let sheetSubject = sheet == nil ? nil : effectivePrompt
        if let sheet {
            effectivePrompt = CharacterSheetPrompt.build(subject: effectivePrompt, settings: sheet)
        }
        if exactReplay, let restoredEffectivePrompt { effectivePrompt = restoredEffectivePrompt }
        // A scene is text-to-image — never bake the form's reference PATHS into it (that would turn
        // a T2I scene into a silent I2I run). Only the live form contributes references.
        let refPaths = isOverride ? [] : references.map { $0.url?.path ?? "" }
        // 8 GB safety: clamp to a size the GPU can actually decode (≥1 MP aborts on 8 GB).
        // Done HERE so the request AND the saved recipe carry the real size, and the form
        // updates to show what actually ran.
        let region = isOverride ? regionOverride : regionCompositionDraft
        let capped = ReferenceSize.capped(width: width, height: height, maxArea: maxGenArea,
                                          grain: region == nil ? ReferenceSize.grain : 32)
        // Only the live-form Generate path may write back to the form/status. A Library scene
        // stays side-effect-free — it bakes the capped size into the request only.
        if !isOverride, capped.width != width || capped.height != height {
            setLocalizedStatus("Size capped to \(capped.width)×\(capped.height) — \(ramGB) GB runs out of GPU memory above ~0.8 MP.")
            width = capped.width
            height = capped.height
        }
        return GenerationRequest(
            prompt: effectivePrompt,
            tier: tier,
            quant: tier.quantConfig(for: quality),
            width: capped.width,
            height: capped.height,
            steps: steps,
            guidance: guidance,
            seed: seed,
            loras: activeLoRAs.map { LoRAUse(path: $0.item.url.path, name: $0.item.fileName, scale: $0.scale,
                sha256: exactReplay ? restoredLoRAHashes[$0.item.fileName] : nil) },
            // With references the engine's upsampling would load a 24 GB Mistral VLM
            // (swap-freeze on 32 GB) — force it off in I2I. FluxEngine enforces this too.
            // Decided from THIS REQUEST's references: a scene (isOverride) is T2I by
            // construction, so only the toggle matters — the FORM's leftover references
            // must not silently switch a queued scene's upsampling off.
            upsamplePrompt: upsamplePrompt && !exactReplay && (isOverride || references.isEmpty) && sheet == nil,
            quality: quality.rawValue,   // record the rung so the gallery/queue show it
            referenceImagePaths: refPaths.isEmpty ? nil : refPaths,
            modelSelection: (isOverride ? nil : restoredModelSelection) ?? (try? ModelsLibrary.selection(tier: tier, quality: quality)),
            characterSheet: sheet,
            characterSheetSubject: sheetSubject,
            regionComposition: isOverride ? regionOverride : regionCompositionDraft
        )
    }

    private func queueLabel(_ req: GenerationRequest) -> String {
        let words = (req.characterSheetSubject ?? req.prompt).split(separator: " ").prefix(5).joined(separator: " ")
        return words.isEmpty ? L10n.tr("(empty prompt)") : words
    }

    /// Remove a PENDING task (the running one can only be stopped).
    func removeQueued(_ id: QueueItem.ID) {
        let before = queue.count
        queue.removeAll { $0.id == id && $0.id != currentItemID }
        if queue.count < before, queueRunning { queueTotal -= 1 }   // keep "Image N of M" honest
    }

    /// Duplicate a task `count` times with the chosen seed strategy. Copies land right
    /// after the source, so "same prompt × many seeds" reads in order. Generation tasks only —
    /// duplicating an upscale of the same file would just overwrite its own output.
    func duplicateTask(_ id: QueueItem.ID, count: Int, seedMode: SeedMode) {
        guard let idx = queue.firstIndex(where: { $0.id == id }), queue[idx].kind == .generation else { return }
        let src = queue[idx]
        // A source with no pinned seed renders a fresh random seed; "same"/"sequential" copies
        // would otherwise all get 0 (matching neither the source nor the intent). Resolve one
        // concrete seed, and pin the source too (unless it's mid-render) so the copies relate to it.
        let baseSeed = src.request.seed ?? UInt64.random(in: 0 ... UInt64.max)
        if src.request.seed == nil, seedMode != .newRandom, src.id != currentItemID {
            queue[idx].request.seed = baseSeed
        }
        var copies: [QueueItem] = []
        for i in 0 ..< max(1, count) {
            var req = src.request
            switch seedMode {
            case .same:       req.seed = baseSeed
            case .sequential: req.seed = baseSeed &+ UInt64(i + 1)
            case .newRandom:  req.seed = UInt64.random(in: 0 ... UInt64.max)
            }
            copies.append(QueueItem(request: req, referenceImages: src.referenceImages, label: src.label,
                                    sourceGenerationIDs: src.sourceGenerationIDs, sourceImagePaths: src.sourceImagePaths,
                                    formRevision: src.formRevision))
        }
        queue.insert(contentsOf: copies, at: idx + 1)
        if queueRunning { queueTotal += copies.count }
    }

    /// Move a PENDING task up/down. The running task (always at the front) can't move.
    func moveTask(_ id: QueueItem.ID, up: Bool) {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        let target = up ? idx - 1 : idx + 1
        guard queue.indices.contains(target),
              queue[idx].id != currentItemID, queue[target].id != currentItemID else { return }
        queue.swapAt(idx, target)
    }

    /// Jump a pending task to the front of the queue. It lands just AFTER the currently-running
    /// item (which never moves), or at index 0 when nothing is running.
    func moveTaskToTop(_ id: QueueItem.ID) {
        guard let idx = queue.firstIndex(where: { $0.id == id }), queue[idx].id != currentItemID else { return }
        let dest = queue.firstIndex(where: { $0.id == currentItemID }).map { $0 + 1 } ?? 0
        guard idx != dest else { return }
        let item = queue.remove(at: idx)
        queue.insert(item, at: min(dest, queue.count))
    }

    /// Empty the queue of PENDING tasks (a running task keeps going — use Stop for that).
    func clearQueue() {
        queue.removeAll { $0.id != currentItemID }
        if queueRunning { queueTotal = queueDone + queue.count }
    }

    /// Whether any queued (pending or running) generation item references this LoRA file —
    /// the LoRA tab warns before deleting an adapter the queue is about to need.
    /// Matched by file name (requests store absolute paths; recipe-restored uses may carry the
    /// name only) — upscale items hold a never-rendered placeholder request and never count.
    func queuedItemsReference(loraFileName: String) -> Bool {
        queue.contains { item in
            guard case .generation = item.kind else { return false }
            return item.request.loras.contains {
                ($0.path as NSString).lastPathComponent == loraFileName || $0.name == loraFileName
            }
        }
    }

    private func startQueue() {
        guard !queueRunning, !queue.isEmpty, !isBusy, editorOperationID == nil,
              !GenerationPrivacy.isDeleting else { return }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { setLocalizedError(L10n.errorMessage(error)); return }
        // Cross-queue handoff gate — EVERY starter funnels through here (Generate button, Run all,
        // strength sweep): while the trainer holds the GPU, ARM instead of draining the queue
        // against the engine's busy latch (each item would fail instantly and be consumed).
        if isTrainingBusy?() == true {
            queueArmedAfterTraining = true
            setLocalizedStatus("Waiting for the training to finish — the queue starts automatically.")
            return
        }
        queueRunning = true
        cancelledGen = false
        queueDone = 0
        queueTotal = queue.count
        genTask = Task { @MainActor [weak self] in
            defer { operation.finish() }
            guard let self else { return }
            var succeeded = 0, attempted = 0
            var waitingForSave = false
            var runNotes: [String] = []   // per-item skip/failure reasons — runOne clears errorMessage each item, so capture it here
            while let item = self.queue.first, !Task.isCancelled, !self.cancelledGen {
                self.currentItemID = item.id
                self.stopKeepsCurrentItem = false
                let madeImage = await self.runOne(item)
                if self.unsavedGenerationItemID == item.id {
                    // Keep the only finished frame on the canvas and leave this item plus
                    // all pending work queued. Another render would erase that frame.
                    waitingForSave = true
                    break
                }
                if madeImage { succeeded += 1 }
                else if self.stopKeepsCurrentItem {
                    // Stop arrived while a queued upscale was still WAITING on the Real-ESRGAN
                    // gate — nothing ran, so the item STAYS queued (Stop's "tasks kept" promise)
                    // and doesn't count as attempted/failed.
                    break
                }
                else if let note = self.errorMessage { runNotes.append(note) }
                attempted += 1
                // Remove the item we just ran BY ID (safe under reorder/duplicate), not by position.
                self.queue.removeAll { $0.id == self.currentItemID }
                self.queueDone += 1
                if self.cancelledGen { break }   // Stop: leave remaining tasks queued for "Run all"
            }
            let stopped = self.cancelledGen
            let wasSeries = self.queueTotal > 1
            self.currentItemID = nil
            self.cancelledGen = false
            self.queueRunning = false
            self.genTask = nil
            self.isBusy = false
            self.renderPhase = nil   // no lingering "Loading…" after a failed/cancelled item
            self.queueDone = 0
            self.queueTotal = 0
            self.scheduleIdleUnload()
            // Engine is free now — let the trainer re-drain a queued run/caption job that bailed
            // against this render (mirror of onDescribeIdle; idle-unload re-checks the latch, so a
            // chained training isn't raced by the unload timer).
            self.onGenerationIdle?()

            // Preserve runOne's unsaved status/error; this was not a completed queue.
            if waitingForSave { return }

            let failed = attempted - succeeded
            if stopped {
                self.setLocalizedStatus(self.queue.isEmpty
                    ? L10n.message("Stopped.")
                    : L10n.message("Stopped — \(self.queue.count) task(s) kept. Run all to resume."))
                AppLog.info("Run stopped")
            } else if wasSeries {
                // "N images ready" and the success sound only when the run made something.
                if succeeded > 0 { QueueNotifier.notifyFinished(count: succeeded) }
                AppLog.info("Queue finished")
                // Don't let the last item's success message hide that earlier items were skipped/failed.
                if failed > 0 {
                    self.errorMessage = nil
                    self.statusMessage = L10n.tr("Queue finished: \(succeeded) made, \(failed) skipped/failed.")
                        + (runNotes.first.map { L10n.tr(" First issue: \($0)") } ?? "")
                }
            } else if succeeded == 1,
                      let secs = self.lastGenSeconds, secs > 60,
                      !NSApplication.shared.isActive {
                // Single renders past a minute (multi-ref I2I runs 6–10 min) — ping the user if
                // they switched away; silent when they're watching the canvas.
                QueueNotifier.notifyFinished(count: 1)
            }
        }
    }

    /// A temporary refusal that is never about the task itself (app/engine busy, a model
    /// volume offline): the run stops and keeps the task and the rest of the queue for a retry.
    private static func isAvailabilityFailure(_ error: Error) -> Bool {
        error is AppOperationGate.AdmissionError || (error as? FluxEngineError) == .busy
            || (error as? ExternalModelError) == .unavailable
    }

    /// After any other failure: would the task run unchanged once something outside it
    /// returns? True when this model's shared source fails (every remaining task would fail
    /// the same way), the task's own pinned source is on an offline volume, or one of its
    /// LoRAs is on a volume that is not mounted. A file that is gone or changed on a reachable
    /// volume belongs to the task: it is skipped with its error and the run continues.
    nonisolated private static func sourcesAreAway(for request: GenerationRequest) -> Bool {
        if (try? ModelsLibrary.resolve(ModelsLibrary.selection(components: request.modelComponents))) == nil { return true }
        do { try ExternalModels.requireGenerationSources(request) }
        catch { if (error as? ExternalModelError) == .unavailable { return true } }
        return request.loras.contains { volumeIsAway($0.path) }
    }

    /// A path on a removable or network volume ("/Volumes/<name>/…") whose mount point is gone.
    nonisolated static func volumeIsAway(_ path: String,
                                         exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count > 3, parts[1] == "Volumes" else { return false }
        return !exists("/Volumes/" + parts[2])
    }

    /// Run ONE queue item through the engine, updating all the live observables.
    /// Returns true only if this item produced an image that was actually saved to the gallery,
    /// so the queue counts/announces REAL finished images (not failed/cancelled attempts).
    @discardableResult
    private func runOne(_ item: QueueItem) async -> Bool {
        // Upscale tasks don't touch the engine at all — dispatch before the model guard.
        if case .upscale(let source, let factor) = item.kind {
            return await runUpscaleTask(source: source, factor: factor)
        }
        var item = item
        unsavedGenerationItemID = nil
        do {
            if item.request.modelSelection == nil {
                item.request.modelSelection = try ModelsLibrary.selection(components: item.request.modelComponents)
            }
            try ExternalModels.requireGenerationSources(item.request)
        }
        catch {
            // Offline or unprepared model files stop the run and keep this task and every pending
            // one for Run all; a source that only this task's recipe gets wrong skips the task.
            let request = item.request
            setLocalizedError(L10n.errorMessage(error))
            var keepsQueue = Self.isAvailabilityFailure(error)
            if !keepsQueue {
                keepsQueue = await Task.detached { Self.sourcesAreAway(for: request) }.value
            }
            if keepsQueue { cancelledGen = true; stopKeepsCurrentItem = true }
            return false
        }
        generationEpoch += 1
        let epoch = generationEpoch
        resultImage = nil
        resultDetails = nil
        resultModelTier = nil
        renderDetails = L10n.tr("\(item.request.width) × \(item.request.height) · \(item.request.tier.displayName)")
        savingResult = false
        vlmAnswer = nil          // a new render → the previous result's AI insights are stale
        vlmComparison = nil
        // Clear the previous render's saved-file URL up front: until THIS item saves, the
        // canvas save/drag/upscale must not act on the prior image (buttons disable on nil).
        // The gallery id + cancelled flag clear WITH it: if this item's save fails they'd
        // otherwise keep pointing at the PREVIOUS record, and the footer's "Delete this kept
        // image" (gated on lastResultWasCancelled) would delete the wrong gallery entry.
        lastSavedURL = nil
        lastSavedGenID = nil
        lastSavedGeneration = nil
        lastResultWasCancelled = false
        previewImage = nil
        previewStep = 0
        progress = 0
        etaSeconds = nil
        currentStep = 0
        renderSteps = item.request.steps   // this render's fixed total (the slider may change mid-run)
        lastGenSeconds = nil
        errorMessage = nil   // a prior queue item's error must not hide this item's outcome
        isBusy = true
        cancelledGen = false
        setLocalizedStatus(queueTotal > 1 ? L10n.message("Image \(queueDone + 1) of \(queueTotal)…") : L10n.message("Preparing…"))
        // Telemetry: the pre-step-1 window gets an honest label (load/encode — only the split at
        // the first step tick is exact), the pace/peak trackers reset per render. The resident
        // check asks the ENGINE about THIS item's tier+quant — the form-tier isModelLoaded flag
        // goes stale after trainings and lies for mixed-tier / quant-switch queue items.
        let preparingPhase = L10n.tr("Preparing…")
        renderPhase = preparingPhase
        lastStepSeconds = nil
        lastTickAt = nil
        peakFootprintGB = TelemetryService.footprintGB()
        // Sample through loading/encoding/decoding too, not only at denoising callbacks.
        let memorySampler = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generationEpoch == epoch else { return }
                self.peakFootprintGB = max(self.peakFootprintGB, TelemetryService.footprintGB())
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { memorySampler.cancel(); savingResult = false }
        genStart = Date()
        Task { @MainActor in
            let resident = await engine.isResident(tier: item.request.tier, quant: item.request.quant, selection: item.request.modelSelection)
            guard self.generationEpoch == epoch, self.isBusy, self.renderPhase == preparingPhase else { return }
            self.renderPhase = resident ? L10n.tr("Encoding & preparing…") : L10n.tr("Loading model weights…")
        }
        AppLog.info("Generation started")
        let token = HFToken.current(for: item.request.tier)
        let wantPreview = item.request.regionComposition == nil && livePreview
        let wantEveryStep = item.request.regionComposition == nil && previewEveryStep
        // Pin a concrete seed BEFORE generating. A nil (random) seed makes the engine roll its
        // OWN seed we can't read back — recording the literal 0 then lies on the canvas overlay,
        // the gallery record, the PNG filename and the embedded recipe (irreproducible). Resolve
        // it here and feed the SAME value to the engine and to store.save so they all agree.
        // (enqueueFromForm/enqueueScene already resolve concrete seeds; this covers any remaining
        // nil-seed item — e.g. duplicate "same seed" on a nil-seed source.)
        let seed = item.request.seed ?? UInt64.random(in: 0 ... UInt64.max)
        var request = item.request
        request.seed = seed
        do {
            let output = try await engine.generate(
                request,
                hfToken: token,
                referenceImages: item.referenceImages,
                onDownload: { _, message in
                    Task { @MainActor in
                        // Same epoch/isBusy guard as onStep/onCheckpoint — a late download hop
                        // must not stamp a stale "Downloading…" line over the NEXT item's (or
                        // the idle footer's) status after this one finished or was cancelled.
                        guard self.generationEpoch == epoch, self.isBusy,
                              !(self.isRenderingRegion && self.cancelledGen) else { return }
                        self.statusMessage = message
                        // Loading/downloading progress IS the current phase — kill the frozen look.
                        self.renderPhase = message
                    }
                },
                onStep: { current, total in
                    Task { @MainActor in
                        // Same epoch/isBusy guard as onCheckpoint — a late progress hop must not
                        // write onto the NEXT item's rail after this one finished or was cancelled.
                        guard self.generationEpoch == epoch, self.isBusy,
                              !(self.isRenderingRegion && self.cancelledGen) else { return }
                        self.updateProgress(current: current, total: total)
                    }
                },
                previewEachStep: wantPreview,
                previewEveryStep: wantEveryStep,
                onCheckpoint: { step, img in
                    Task { @MainActor in
                        // A checkpoint hop can land after cancel/finish — don't re-pin a
                        // stale ~4-9 MB preview over the cleared state.
                        guard self.generationEpoch == epoch, self.isBusy,
                              !(self.isRenderingRegion && self.cancelledGen) else { return }
                        self.previewImage = img
                        self.previewStep = step
                    }
                }
            )
            // Stop can win the actor hop after the engine's final checkpoint.
            // Check again before publishing or entering the atomic Gallery save.
            if request.regionComposition != nil { try Task.checkCancellation() }
            let image = output.image
            generationEpoch += 1 // queued engine callbacks must not overwrite saving/result state
            // The engine can't abort mid-flight, so a cancelled run still finishes its
            // frame — the compute is spent either way. KEEP the image rather than silently
            // discarding a finished render.
            resultImage = image
            resultDetails = L10n.tr("\(image.width) × \(image.height) · \(request.steps) steps · \(request.tier.displayName)")
            resultModelTier = request.tier
            savingResult = true
            previewImage = nil
            progress = 1
            etaSeconds = 0
            lastSeed = seed
            lastGenSeconds = genStart.map { Date().timeIntervalSince($0) }
            setLocalizedStatus("Image created — saving to Gallery…")
            AppLog.info("Image created")
            peakFootprintGB = max(peakFootprintGB, TelemetryService.footprintGB())
            renderPhase = L10n.tr("Saving to Gallery…")
            // Persist to the gallery FIRST, refresh the model pill after: syncModelState awaits
            // an engine hop + a detached disk probe (seconds under a saturated disk), and running
            // it before the save would open a window where the canvas already shows the image but
            // lastSavedURL is still nil — drag would vend an empty file and canvas "save" would stamp
            // a false "the gallery copy is gone" note. The sync is a pure disk-presence/residency
            // refresh; nothing in store.save reads its flags, so this order is free.
            // Surface save failures instead of swallowing them with try?
            var saved = false
            do {
                let savedResult = try await store.saveWithReceipt(image: image, request: request, seed: seed, duration: lastGenSeconds, enhancedPrompt: output.usedPrompt,
                                               secondsPerStep: lastStepSeconds, peakRAMGB: peakFootprintGB > 0 ? peakFootprintGB : nil,
                                               modelRuntime: output.modelRuntime, replay: output.replay, referenceImages: item.referenceImages)
                let gen = savedResult.generation
                if !savedResult.receipt.isEmpty {
                    forgetGenerations([], receipt: savedResult.receipt)
                    onGenerationsDeleted?([], savedResult.receipt)
                }
                statusMessage = cancelledGen ? L10n.tr("Cancelled — the finished image was kept (see Gallery)") : L10n.tr("Done")
                lastSavedURL = gen.imageURL
                lastSavedGenID = gen.id
                lastSavedGeneration = gen
                rememberSavedGeneration(gen.id, formRevision: item.formRevision)
                savedImageCount += 1   // live gallery refresh: monotonic, so .onChange always fires per queued image
                lastResultWasCancelled = cancelledGen   // a frame kept after Stop offers a one-tap delete
                saved = true
            } catch {
                if let receipt = (error as? GenerationStore.DeletionFailure)?.receipt {
                    forgetGenerations([], receipt: receipt)
                    onGenerationsDeleted?([], receipt)
                }
                // lastSavedURL/GenID/WasCancelled were already cleared at item start (and nothing
                // set them since) — re-clear as belt-and-braces so the canvas save/drag/upscale
                // and the footer's "Delete this kept image" can never act on a PREVIOUS item's
                // record while the user tries to rescue this one.
                lastSavedGenID = nil
                lastSavedGeneration = nil
                lastResultWasCancelled = false
                setLocalizedStatus("Image created — not saved")
                setLocalizedError("Image created but couldn't be saved: \(L10n.error(error))")
                unsavedGenerationItemID = item.id
            }
            savingResult = false
            renderPhase = nil
            await syncModelState()  // tier-aware: the pill answers "is MY tier resident?"
            sessionStats.generationCount += 1
            return saved   // image created AND saved → a real finished image
        } catch is CancellationError {
            if item.request.regionComposition != nil { cancelledGen = true; stopKeepsCurrentItem = true }
            setLocalizedStatus("Cancelled")
            previewImage = nil
            progress = 0   // a partial progress value must not read as "done · 100%" on the rail
            renderPhase = nil   // a stale "Loading model weights…" must not survive into the next item
            await syncModelState()
            return false
        } catch {
            setLocalizedError(L10n.errorMessage(error))
            setLocalizedStatus("Error")
            previewImage = nil
            progress = 0   // ditto — a failed render is not 100% done
            renderPhase = nil
            // A source that vanished mid-render can surface as any engine error: probe it again.
            let request = item.request
            var keepsQueue = request.regionComposition != nil || Self.isAvailabilityFailure(error)
            if !keepsQueue {
                keepsQueue = await Task.detached { Self.sourcesAreAway(for: request) }.value
            }
            if keepsQueue { cancelledGen = true; stopKeepsCurrentItem = true }
            await syncModelState()  // keep the unload button in sync with the still-resident weights
            AppLog.error("Generation error (1 operation failed)")
            return false
        }
    }

    /// Auto-unload: a generation just finished — if the user walks away, release the ~9–19 GB
    /// the resident model holds. Any new generation cancels the timer; manual unload too.
    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        guard isModelLoaded || residentTier != nil else { return }
        let epoch = generationEpoch
        idleUnloadTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleUnloadMinutes * 60))
            // !isDescribing is load-bearing (re-checked after the actor hop below): a VLM
            // describe holds the global MLX pool but isn't a generation, so isBusy is false.
            guard !Task.isCancelled, let self, !self.isBusy, !self.isDescribing,
                  epoch == self.generationEpoch else { return }
            // Ask the ENGINE, not isModelLoaded: after a tier switch the pill goes false
            // while the other tier's weights are still resident — those must still be freed.
            guard await self.engine.isLoaded else { return }
            // Re-check the epoch after the actor hop too: a generation that started in the
            // gap shouldn't have its status overwritten (the engine's busy guard already
            // protects the weights themselves).
            if await self.engine.freeMemory(), epoch == self.generationEpoch, !self.isBusy, !self.isDescribing {
                // Without an editor, release the optional object-selection helper like the manual
                // unload. An open editor keeps it: clicking objects and painting don't reset this timer.
                if self.imageEditor == nil {
                    await Task.detached(priority: .utility) { ImagePromptedSegmentation.shared.unload() }.value
                    self.imageObjectRepreparedSession = nil
                    // Work that started during the release owns the model state and the status line;
                    // an editor it opened prepares the model on its first object click.
                    guard !Task.isCancelled, epoch == self.generationEpoch, !self.isBusy, !self.isDescribing else { return }
                    // An editor opened during the release had its preparation refused.
                    if self.imageEditor != nil {
                        self.selectionModelKeptForEditor = true
                        if self.imageObjectPreparationID == nil { self.prepareImageObjectSelection() }
                    }
                } else {
                    self.selectionModelKeptForEditor = true   // released when the editor closes
                }
                self.isModelLoaded = false
                self.residentTier = nil
                self.setLocalizedStatus("Model auto-unloaded after \(Self.idleUnloadMinutes) min idle")
                AppLog.info("Idle model unloaded")
            }
        }
    }

    /// The running request owns Stop behavior, even if the form is changed during a run.
    var isRenderingRegion: Bool {
        queueRunning && currentItemID.flatMap { id in queue.first { $0.id == id } }?.request.regionComposition != nil
    }
    var isStopRequested: Bool { queueRunning && cancelledGen }
    var runStopLabel: String {
        isStopRequested ? L10n.tr("Stopping…")
            : isRenderingRegion ? L10n.tr("Stop") : L10n.tr("Stop after this image")
    }

    /// Region cooperates with the engine's settled pipeline checkpoints. The engine's
    /// failure path drains GPU streams before releasing its model and operation lease.
    /// Other generation/upscale requests retain their existing finish-frame behavior.
    func cancel() {
        guard queueRunning, !cancelledGen else { return }
        cancelledGen = true
        if isRenderingRegion, !savingResult {
            genTask?.cancel()
            setLocalizedStatus("Stopping at the next safe step…")
            AppLog.info("Region stop requested at the next safe pipeline boundary")
            return
        }
        // The image already rendering can't be interrupted (the engine's GPU step is a
        // blocking call) — say so honestly instead of promising a stop that never lands.
        let pending = max(0, queue.count - 1)
        statusMessage = pending > 0
            ? L10n.tr("The current image can't be interrupted — it'll finish, then stop. \(pending) task(s) kept for Run all.")
            : L10n.tr("The current image can't be interrupted — it'll finish, then stop.")
        AppLog.info("Run stop requested; current image will finish")
    }

    /// Quit cancels at a settled engine boundary. Admission is already closed.
    func cancelForTermination() {
        queueArmedAfterTraining = false
        cancelledGen = true
        genTask?.cancel()
        imageEditTask?.cancel()
        imageEditStartTask?.cancel()
        describeTask?.cancel()
        archiveDescribeTask?.cancel()
        idleUnloadTask?.cancel()
        editorOpenTask?.cancel()
        imageObjectPreparationTask?.cancel()
        cancelImageEditNaming()
        onGenerationIdle = nil
        onDescribeIdle = nil
    }

    /// A completed item establishes the provenance of its form and sibling tasks
    /// composed from that same draft, including duplicates with different seeds.
    private func rememberSavedGeneration(_ id: UUID, formRevision: UUID?) {
        guard let formRevision else { return }
        if formRevision == draftIdentity { promptGenerationIDs.insert(id) }
        for index in queue.indices where queue[index].formRevision == formRevision {
            queue[index].sourceGenerationIDs.insert(id)
        }
    }

    /// Remove retained copies of a deleted gallery recipe/result, including queued I2I inputs.
    func forgetGenerations(_ removed: [Generation], receipt: GenerationStore.DeletionReceipt = .init()) {
        guard !removed.isEmpty || !receipt.isEmpty else { return }
        privacyRevision &+= 1
        let ids = Set(removed.map(\.id)).union(receipt.ids)
        let seeds = Set(removed.map(\.seed)).union(receipt.tokens.compactMap(UInt64.init))
        let names = GenerationPrivacy.referenceNames(for: Set(removed.map(\.imageFileName)).union(receipt.imageFileNames))
        let prompts = GenerationPrivacy.prompts(for: removed).union(receipt.prompts)
            .filter { !$0.isEmpty }
        // Only this direction is intentional: a shorter, independent fragment survives,
        // but a draft/task retaining the complete deleted prompt must be forgotten.
        let matchesPrompt: (String) -> Bool = { text in prompts.contains { text.contains($0) } }
        let matches: (String) -> Bool = { names.contains(URL(fileURLWithPath: $0).lastPathComponent) }
        // A card archive loaded into the form outlives its Gallery source without pointing at it.
        if let archive = restoredArchiveGeneration,
           let detached = try? CustomRecipePreviewCleanup.detaching(archive, ids: ids, names: names) {
            restoredArchiveGeneration = detached
        }
        if let editor = imageEditor,
           !editor.sourceIDs.isDisjoint(with: ids) || !editor.sourceNames.isDisjoint(with: names)
            || matchesPrompt(editor.prompt) || editor.candidate.map({ matchesPrompt($0.request.prompt) }) == true {
            imageEditor = nil
        }
        let matchingResult = lastSavedGenID.map(ids.contains) ?? false
        let matchingDescription = describedReferencePaths.contains(where: matches)
            || references.contains { $0.url.map { matches($0.path) } ?? false }
        let matchingDraft = !formGenerationIDs.isDisjoint(with: ids)
            || promptSourcePaths.contains(where: matches) || matchingDescription || matchesPrompt(prompt) || matchesPrompt(regionBackground) || regionDrafts.contains { matchesPrompt($0.prompt) }
        let matchingRestored = restoredGenerationID.map(ids.contains) == true
            || restoredSourcePath.map(matches) == true
        // Invalidate pending Remix/reference decodes before they can restore a removed source.
        archiveLoadID = nil
        recipeRevision = UUID()
        referenceImports.reset()
        describedReferencePaths = describedReferencePaths.filter { !matches($0) }
        references.removeAll { $0.url.map { matches($0.path) } ?? matchingResult }
        if references.isEmpty { restorePreReferenceSize() }
        let before = queue.count
        queue.removeAll { item in
            if case .upscale(let source, _) = item.kind, matches(source.path) { return true }
            return !item.sourceGenerationIDs.isDisjoint(with: ids)
                || item.sourceImagePaths.contains(where: matches)
                || (item.request.referenceImagePaths ?? []).contains(where: matches)
                || matchesPrompt(item.request.prompt) || (item.request.regionComposition.map { matchesPrompt($0.backgroundPrompt) || $0.regions.contains { matchesPrompt($0.prompt) } } ?? false)
        }
        if queueRunning { queueTotal -= before - queue.count }
        if matchingDraft { endRegionEditing(); prompt = ""; restoreRegions(nil) }
        promptGenerationIDs.subtract(ids)
        promptSourcePaths = promptSourcePaths.filter { !matches($0) }
        if seedGenerationID.map(ids.contains) == true { seedGenerationID = nil }
        if matchingRestored || matchingDraft {
            restoredGenerationID = nil
            restoredSourcePath = nil
            restoredEffectivePrompt = nil
            restoredArchiveGeneration = nil
            restoredEditablePrompt = nil
            restoredCharacterSheet = nil
            restoredLoRAHashes = [:]
        }
        if let seed = seedValue, seeds.contains(seed) { seedText = "" }
        if matchingResult { clearResultState() }
        // VLM prose and errors may describe the deleted pixels or contain their file path.
        vlmAnswer = nil
        vlmComparison = nil
        errorMessage = nil
        statusMessage = ""
        GenerationPrivacy.clearPasteboards(containing: GenerationPrivacy.tokens(for: removed) + receipt.tokens)
        forgetDeletedReferenceAssets()
    }

    /// A card can be the last disk owner of a restored reference. Forget its in-memory
    /// form/queue copies once the store has removed that asset as well.
    func forgetDeletedReferenceAssets() {
        let root = AppPaths.managedReferences.standardizedFileURL.path + "/"
        func missing(_ path: String) -> Bool {
            path.hasPrefix(root) && !FileManager.default.fileExists(atPath: path)
        }
        func missingAssets(in generation: Generation?) -> Bool {
            (generation?.managedReferenceIDs ?? []).contains { id in
                guard let url = try? ManagedReferenceStore.url(for: id) else { return true }
                return missing(url.path)
            }
        }
        // Removing visible slots must not hide a retained archive's private identities
        // from last-owner deletion. The saved result can retain the same metadata too.
        let missingSavedMetadata = missingAssets(in: lastSavedGeneration)
        let missingArchiveMetadata = missingAssets(in: restoredArchiveGeneration)
        let hadMissing = references.contains { $0.url.map { missing($0.path) } ?? false }
        let before = queue.count
        queue.removeAll { ($0.request.referenceImagePaths ?? []).contains(where: missing) }
        if queueRunning { queueTotal -= before - queue.count }
        guard hadMissing || missingSavedMetadata || missingArchiveMetadata || before != queue.count else { return }
        privacyRevision &+= 1
        archiveLoadID = nil
        recipeRevision = UUID()
        archiveDescribeTask?.cancel()
        clearReferences()
        prompt = ""
        restoredEffectivePrompt = nil
        restoredArchiveGeneration = nil
        if missingSavedMetadata { lastSavedGeneration = nil }
        restoredEditablePrompt = nil
        restoredGenerationID = nil
        describedReferencePaths = []
        promptSourcePaths = []
        vlmAnswer = nil
        vlmComparison = nil
        statusMessage = ""
    }

    func forgetAllGenerationData() {
        restoreRegions(nil)
        imageEditor = nil
        // The clipboard can outlive a prior process whose gallery was never loaded here.
        // Whole-data removal includes it explicitly in the confirmation dialog.
        GenerationPrivacy.clearPasteboards(matching: [], all: true)
        privacyRevision &+= 1
        archiveLoadID = nil
        recipeRevision = UUID()
        describeTask?.cancel()
        archiveDescribeTask?.cancel()
        referenceImports.reset()
        references = []
        describedReferencePaths = []
        promptGenerationIDs = []
        promptSourcePaths = []
        seedGenerationID = nil
        restoredGenerationID = nil
        restoredSourcePath = nil
        restoredEffectivePrompt = nil
        restoredArchiveGeneration = nil
        restoredEditablePrompt = nil
        restoredCharacterSheet = nil
        restoredLoRAHashes = [:]
        preReferenceSize = nil
        queue = []
        currentItemID = nil
        queueTotal = 0
        queueDone = 0
        prompt = ""
        seedText = ""
        clearResultState()
        vlmAnswer = nil
        vlmComparison = nil
        errorMessage = nil
        statusMessage = ""
    }

    /// Discard the image now on the canvas through the same durable privacy cleanup as Gallery.
    func deleteLastResult() {
        guard let id = lastSavedGenID, !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { setLocalizedError(L10n.errorMessage(error)); return }
        GenerationPrivacy.isDeleting = true
        Task {
            defer { GenerationPrivacy.isDeleting = false; operation.finish() }
            // Quit may close admission while this task waits for the store: the deletion the
            // user confirmed continues under its admitted lease (AppOperationGate.current).
            let snapshot = await AppOperationGate.current.withValue(operation) { await store.allWithReceipt() }
            let victims = snapshot.generations.filter { $0.id == id }
            var failure: Error?
            var receipt = snapshot.receipt
            do { receipt = receipt.merging(try await AppOperationGate.current.withValue(operation) { try await store.deleteManyWithReceipt([id]) }) }
            catch {
                receipt = receipt.merging((error as? GenerationStore.DeletionFailure)?.receipt ?? .init())
                failure = error
            }
            let live = await store.generations
            let removed = victims.filter { victim in !live.contains { $0.id == victim.id } }
            forgetGenerations(removed, receipt: receipt)
            onGenerationsDeleted?(removed, receipt)
            if let failure { setLocalizedError(L10n.errorMessage(failure)) }
            else { setLocalizedStatus("Deleted that image.") }
        }
    }

    /// The Edit image and Region parts of the selected model that do not resolve right now.
    private(set) var editingPartsMissing: [ImportableComponent] = []
    /// The editing parts with no connection at all, the only ones a Download button can fetch.
    private(set) var editingPartsToDownload: [ImportableComponent] = []
    /// A generation part is connected but cannot be used right now (folder moved, disk not
    /// connected), as opposed to never connected.
    private(set) var generationPartUnavailable = false
    /// Which connected part cannot be used and why, in the words Models uses for that connection.
    private(set) var generationPartIssue: L10n.Message?
    /// The unavailable part's disk is not connected: plugging it in and retrying repairs it.
    private(set) var generationPartDiskMissing = false

    /// Sync isModelLoaded from the engine (call on appear so System-tab frees are
    /// reflected). Tier-aware: with two tiers, "loaded" means the CURRENTLY SELECTED tier
    /// is the resident one — after a switch the other tier's weights may still be in RAM,
    /// and the pill must not claim them as ours.
    func syncModelState() async {
        // Snapshot the selection up front — a tier/quality change mid-probe re-enters here
        // with the fresh values (both didSets call syncModelState), so probing the snapshot
        // is safe and the Sendable capture for the detached task is explicit.
        let tier = self.tier
        let quality = self.quality
        modelProbeEpoch += 1
        let epoch = modelProbeEpoch
        let loadedTier = await engine.loadedTier
        // Every write waits for its epoch check: an older sync resuming late must not
        // overwrite the state a newer one already published.
        guard epoch == modelProbeEpoch else { return }
        residentTier = loadedTier
        isModelLoaded = (loadedTier == tier)
        // Disk probing OFF the main actor: isDownloaded enumerates a multi-GB model directory
        // — done inline, that sync I/O would run on the main thread and, under a saturated disk,
        // stall the very UI these flags exist to keep responsive.
        let restored = restoredModelSelection
        let checksQuality = qualityNeedsPreparedCheck
        let probe = await Task.detached(priority: .userInitiated) {
            let prepared = checksQuality ? ModelsLibrary.preparedQuality(tier: tier, current: quality) : quality
            let parts = ModelSetupCatalog.generation(tier, quality)
            let selected = restored ?? (try? ModelsLibrary.selection(tier: tier, quality: quality))
            // A part with no connection is downloaded; any other failure is a connected part that is
            // unavailable (folder moved, disk not connected), which finding its folder repairs.
            var partUnavailable = false
            func resolves(_ check: () throws -> URL) -> Bool {
                do { _ = try check(); return true } catch {
                    if case ModelSetupError.missing = error {} else { partUnavailable = true }
                    return false
                }
            }
            let transformerOK = resolves { try restored.map { try ModelsLibrary.resolveReference($0.transformer) } ?? ModelsLibrary.componentURL(parts[0]) }
            let encoderOK = resolves { try restored.map { try ModelsLibrary.resolveReference($0.encoder) } ?? ModelsLibrary.componentURL(parts[1]) }
            let vaeOK = resolves { try restored.map { try ModelsLibrary.resolveReference($0.vae) } ?? ModelsLibrary.componentURL(.vae) }
            // Each connected part that cannot be used is named with the reason Models shows, part by
            // part, so a part never connected beside it cannot hide it.
            var unavailable: ModelPartUnavailableError?
            if partUnavailable {
                if let restored {
                    do { _ = try ModelsLibrary.resolve(restored, namingFailedPart: true, explainsConnection: true) }
                    catch let error as ModelPartUnavailableError where error.download == nil { unavailable = error }
                    catch {}
                } else {
                    unavailable = parts.lazy.compactMap { ModelsLibrary.unavailablePart($0) }.first
                }
            }
            var editMissing: [ImportableComponent] = [], editDownloads: [ImportableComponent] = []
            for part in ModelSetupCatalog.editing(tier, quality) {
                do { _ = try ModelsLibrary.componentURL(part) } catch {
                    editMissing.append(part)
                    if case ModelSetupError.missing = error { editDownloads.append(part) }
                }
            }
            return (transformerMissing: !transformerOK, encoderMissing: !encoderOK, vaeMissing: !vaeOK,
                    partUnavailable: partUnavailable, selection: selected, prepared: prepared,
                    editMissing: editMissing, editDownloads: editDownloads, unavailable: unavailable)
        }.value
        let holdsWeights = await engine.holdsWeights(tier: tier, quant: tier.quantConfig(for: quality), selection: probe.selection)
        guard epoch == modelProbeEpoch else { return }   // a newer sync superseded this snapshot
        isModelLoaded = holdsWeights
        transformerMissing = probe.transformerMissing
        vaeMissing = probe.vaeMissing
        modelMissing = probe.transformerMissing || probe.vaeMissing
        encoderMissing = probe.encoderMissing
        generationPartUnavailable = probe.partUnavailable
        generationPartIssue = probe.unavailable.map { L10n.errorMessage($0) }
        if case .disk = probe.unavailable?.problem { generationPartDiskMissing = true } else { generationPartDiskMissing = false }
        editingPartsMissing = probe.editMissing
        editingPartsToDownload = probe.editDownloads
        if checksQuality, qualityNeedsPreparedCheck, self.tier == tier, self.quality == quality {
            qualityNeedsPreparedCheck = false
            if probe.prepared != quality { self.quality = probe.prepared }   // starts its own check
        }
        refreshRegionAvailability()
        refreshImageEditAvailability()
    }

    /// Load LoRAs compatible with the current tier (call on appear / tier change).
    func reloadLoRAs() {
        // Cancel a prior reload so an older discover() snapshot can't land after a newer one
        // (fires on appear, every tier switch and saveDefaultScale — a rapid 4B↔9B flip could
        // otherwise apply the stale tier's list last). Same
        // single-slot pattern as LoRAViewModel.reload. [weak self] = no retain cycle.
        reloadLoRAsTask?.cancel()
        reloadLoRAsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let all = await self.loraStore.discover()
            guard !Task.isCancelled else { return }   // a newer reload owns the slot now
            self.allLoRAsOnDisk = all
            self.availableLoRAs = all.filter { $0.tier == self.tier }
            // Re-point each row's selection to the fresh item (picks up trigger edits), then
            // drop any row whose file is gone / no longer tier-compatible.
            for i in self.loraSlots.indices {
                if let sel = self.loraSlots[i].item {
                    self.loraSlots[i].item = self.availableLoRAs.first { $0.id == sel.id }
                }
            }
            self.loraSlots.removeAll { $0.item == nil }
        }
    }

    var isI2IMode: Bool { !references.isEmpty }

    // MARK: Aspect-ratio chips

    /// One-tap output formats — seven presets. Every chip lands near Klein's ~1 MP
    /// sweet spot in the ratio's canonical orientation (landscape first, then portrait) — the
    /// swap button flips it. aspectSize() preserves each existing /32 preset format.
    static let aspectChips: [(label: String, w: Int, h: Int)] = [
        ("1:1", 1, 1), ("4:3", 4, 3), ("3:2", 3, 2), ("16:9", 16, 9),
        ("3:4", 3, 4), ("2:3", 2, 3), ("9:16", 9, 16)
    ]

    /// Friendly name for a chip's ratio (shown in its tooltip).
    static func aspectName(_ rw: Int, _ rh: Int) -> String {
        switch (rw, rh) {
        case (1, 1):   return L10n.tr("Square")
        case (4, 3):   return L10n.tr("Landscape 4:3")
        case (3, 2):   return L10n.tr("Landscape 3:2")
        case (16, 9):  return L10n.tr("Wide 16:9")
        case (3, 4):   return L10n.tr("Portrait 3:4")
        case (2, 3):   return L10n.tr("Portrait 2:3")
        case (9, 16):  return L10n.tr("Vertical 9:16")
        default:       return "\(rw):\(rh)"
        }
    }

    /// Preserve the chip's concrete /32 pixel format near Klein's ~1 MP sweet spot.
    /// Typed sizes use /16; keeping this preset grid preserves existing Library previews.
    /// Searches /32 pairs in 512–1536 with area 0.85–1.10 MP, minimizing ratio error (larger
    /// area breaks ties). Yields 1:1=1024², 4:3=1152×864, 3:2=1248×832, 16:9=1312×736 (the
    /// portrait chips mirror those) — all /32, all <1.1 MP; 1:1/4:3/3:2 stay EXACT, 16:9/9:16
    /// drift ≤0.27%.
    static func aspectSize(_ rw: Int, _ rh: Int) -> (width: Int, height: Int) {
        guard rw > 0, rh > 0 else { return (1024, 1024) }
        let target = Double(rw) / Double(rh)
        let grain = ReferenceSize.presetGrain
        let lo = ReferenceSize.minSide, hi = ReferenceSize.maxSide
        let minArea = 850_000, maxArea = 1_100_000
        // 1024×1024 is on the /32 grid and inside the area band, so the search below always
        // replaces this start value; it is the result only if the band were empty.
        var best = (width: 1024, height: 1024)
        var bestErr = Double.infinity
        var bestArea = 0
        var w = lo
        while w <= hi {
            var h = lo
            while h <= hi {
                let area = w * h
                if area >= minArea, area <= maxArea {
                    let err = abs(Double(w) / Double(h) - target)
                    if err < bestErr - 1e-9 || (abs(err - bestErr) < 1e-9 && area > bestArea) {
                        bestErr = err; bestArea = area; best = (w, h)
                    }
                }
                h += grain
            }
            w += grain
        }
        return best
    }

    func applyAspect(_ rw: Int, _ rh: Int) {
        if regionEnabled, let preset = RegionCanvasPreset.all.first(where: {
            $0.ratioWidth == rw && $0.ratioHeight == rh
        }) {
            applyRegionCanvasSize(preset.width, preset.height)
            return
        }
        let size = Self.aspectSize(rw, rh)
        width = size.width
        height = size.height
    }

    /// Active when the form's current aspect RATIO matches the chip (within a small tolerance),
    /// not an exact pixel match: on <16 GB the RAM cap rewrites the form size after a render
    /// (preserving aspect), and an exact-size test would then wrongly de-highlight the chip.
    /// The ratio still distinguishes orientation (16:9 ≠ 9:16) and every chip (1:1/4:3/3:2).
    func aspectIsActive(_ rw: Int, _ rh: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        let target = Double(rw) / Double(rh)
        let current = Double(width) / Double(height)
        // 0.03, not 0.02: the <16 GB RAM cap can drift 3:2 (1248×832) to 1088×736 — a 0.0217 ratio
        // shift that 0.02 would wrongly de-highlight. The smallest gap between chip ratios is ~0.20, so
        // 0.03 still can't cross-highlight a neighbouring aspect.
        return abs(current - target) < 0.03
    }

    func swapOrientation() {
        let w = width
        width = height
        height = w
    }

    // MARK: Remix — restore a stored recipe into the form

    /// Clear the on-canvas result + its action targets so a freshly-loaded recipe doesn't leave
    /// the PREVIOUS render live underneath — save/upscale/drag/to-I2I/pin-seed would act on it.
    private func clearResultState() {
        recipeRevision = UUID()
        restoredEffectivePrompt = nil
        restoredArchiveGeneration = nil
        restoredEditablePrompt = nil
        restoredLoRAHashes = [:]
        restoredGenerationID = nil
        restoredSourcePath = nil
        resultImage = nil
        resultDetails = nil
        resultModelTier = nil
        renderDetails = nil
        savingResult = false
        previewImage = nil
        previewStep = 0
        lastSavedURL = nil
        lastSavedGenID = nil
        lastSavedGeneration = nil
        lastSeed = nil
        lastResultWasCancelled = false
        progress = 0
        etaSeconds = nil
        lastGenSeconds = nil
    }

    /// Apply a recipe's size, validated/clamped to Klein's range (snap if out of range or not
    /// /16). Returns a note when it had to adjust. Both recipe paths go through this so Remix
    /// can't push an unvalidated size (e.g. from a hand-edited record) into the engine.
    private func applyRecipeSize(_ w: Int, _ h: Int) -> String? {
        if ReferenceSize.isValidSide(w), ReferenceSize.isValidSide(h) {
            width = w; height = h
            return nil
        }
        if w > 0, h > 0 {
            width = ReferenceSize.snap(w); height = ReferenceSize.snap(h)
            return L10n.tr("size \(w)×\(h) adjusted to \(width)×\(height) for Klein")
        }
        return L10n.tr("stored size \(w)×\(h) is invalid — kept \(width)×\(height)")
    }

    /// Gallery "Remix": load a record's full recipe (prompt with everything baked in, seed,
    /// size, tier, LoRA set, references) back into the form. Presets are CLEARED — their
    /// phrases are already inside the stored prompt and would double up. Missing files
    /// (deleted LoRA / moved reference) are skipped with an honest note.
    func applyRecipe(_ gen: Generation, archiveID: UUID? = nil) async {
        guard !GenerationPrivacy.isDeleting else { return }
        if let archiveID {
            guard archiveLoadID == archiveID else { return }
        } else { archiveLoadID = nil }
        if gen.replay?.localEdit != nil {
            openImageEditor(gen)
            setLocalizedStatus("Continue from the saved edit. Select a new area and describe the change.")
            return
        }
        errorMessage = nil   // a stale error would hide every confirmation/notice below (footer shows one)
        do { try RegionPersistencePolicy.validateGeneration(gen) } catch { setLocalizedError(L10n.errorMessage(error)); return }
        endRegionEditing()
        // Same rule as loadScene: while a render runs, load the recipe into the FORM only so the
        // user can press Add to queue; the running render already snapshotted its inputs. A hard
        // block here would leave the first recipe in the form for every later Remix, and Add to
        // queue would repeat it.
        let running = isBusy || queueRunning
        if running {
            recipeRevision = UUID()   // still invalidate pending LoRA/reference restores of an earlier Remix
        } else {
            clearResultState()   // idle: the recipe describes a NEW pending render — drop the old result
        }
        draftIdentity = UUID()
        describedReferencePaths = []
        promptSourcePaths = []
        var notes: [String] = []
        if let t = ModelTier(rawValue: gen.modelTier) {
            tier = t   // didSet no-ops when unchanged; otherwise persists + reloads LoRA list
        } else {
            notes.append(L10n.tr("unknown model \u{201C}\(gen.modelTier)\u{201D} — kept \(tier.shortName)"))
        }
        restoredModelSelection = gen.modelSelection
        characterSheet = gen.characterSheetSubject == nil ? nil : gen.characterSheet
        prompt = gen.regionComposition != nil ? (gen.replay?.rawPrompt ?? gen.prompt) : (characterSheet == nil ? (gen.replay?.effectivePrompt ?? gen.enhancedPrompt ?? gen.prompt) : (gen.characterSheetSubject ?? gen.prompt))
        upsamplePrompt = false
        seedText = String(gen.seed)
        promptGenerationIDs = [gen.id]
        seedGenerationID = gen.id
        restoredGenerationID = gen.id
        restoredSourcePath = nil
        // Steps + quality are part of the recipe too — without them a same-seed Remix renders a
        // DIFFERENT image (the step count and the rung's transformer/encoder quant both change
        // the output). Applied AFTER `tier` above (its didSet resets both to the tier defaults),
        // clamped/validated exactly like loadScene's pinned settings.
        steps = min(Self.maxSteps, max(1, gen.steps))
        if gen.regionComposition != nil, tier == .klein9B {
            quality = .compact
        } else if let q = gen.quality.flatMap(QualityPreset.init(rawValue:)), tier.qualityPresets.contains(q) {
            quality = q
        } else {
            useRecipeFallbackQuality()   // old record (nil) or a rung this tier doesn't offer
        }
        clearPresets()
        clearReferences()
        let managedIDs = gen.managedReferenceIDs ?? []
        let refPaths = managedIDs.isEmpty
            ? (gen.referenceImagePaths ?? gen.referenceImagePath.map { [$0] } ?? [])
            : managedIDs.compactMap { try? ManagedReferenceStore.url(for: $0).path }
        let refHashes = gen.regionComposition == nil
            ? (gen.referenceImagePixelHashes ?? gen.replay?.referencePixelHashes ?? [])
            : (gen.replay?.referencePixelHashes ?? [])
        var missingRefs = max(0, (gen.replay?.referenceCount ?? refPaths.count) - refPaths.count)
        if !managedIDs.isEmpty {
            do {
                guard managedIDs.count <= Self.maxReferences,
                      managedIDs.count == (gen.replay?.referenceCount ?? managedIDs.count),
                      gen.replay?.referencePixelHashes == nil || gen.replay?.referencePixelHashes == managedIDs else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let restored = try managedIDs.map { id in
                    ReferenceSlot(image: try ManagedReferenceStore.load(id), url: try ManagedReferenceStore.url(for: id))
                }
                references = restored
            } catch {
                clearReferences()
                prompt = ""
                setLocalizedError("This archive is missing a saved reference. Restore it before generating.")
                return
            }
        }
        for (index, path) in (managedIDs.isEmpty ? refPaths : []).prefix(Self.maxReferences).enumerated() {
            if FileManager.default.fileExists(atPath: path) {
                // snapToFirst:false — refs are appended asynchronously (off-main decode), so the
                // first one's auto-snap would land AFTER applyRecipeSize and overwrite the recipe's
                // stored size. The recipe's size must win.
                let expected = index < refHashes.count ? refHashes[index] : nil
                addReference(from: URL(fileURLWithPath: path), snapToFirst: false, expectedPixelHash: expected)
            } else {
                missingRefs += 1
            }
        }
        if missingRefs > 0 {
            notes.append((missingRefs > 1
                ? L10n.tr("\(missingRefs) references no longer on disk")
                : L10n.tr("\(missingRefs) reference no longer on disk")))
        }
        // Size AFTER references — the first reference auto-snaps dims, the recipe's size wins.
        // Validated like the PNG-drop path (a hand-edited record could carry a bad size).
        if let note = applyRecipeSize(gen.width, gen.height) { notes.append(note) }
        restoredModelSelection = gen.modelSelection
        // The async ref appends haven't run yet (references is still empty here), so gate on
        // refPaths (known synchronously): after a remix, removing the references restores the
        // RECIPE's size — not a reference-snapped one (snapToFirst:false above prevents the snap).
        if !refPaths.isEmpty { preReferenceSize = (width, height) }
        let uses = gen.replay?.loras ?? gen.loras
            ?? gen.loraName.map { [LoRAUse(path: "", name: $0, scale: gen.loraScale ?? 1.0)] }
            ?? []
        let revision = recipeRevision
        notes.append(contentsOf: await applyLoRAUses(uses, revision: revision))
        guard recipeRevision == revision else { return }
        restoredEffectivePrompt = gen.regionComposition != nil ? (gen.replay?.rawPrompt ?? gen.prompt) : (gen.replay?.effectivePrompt ?? gen.enhancedPrompt ?? gen.prompt)
        restoredEditablePrompt = prompt
        restoredCharacterSheet = characterSheet
        restoredLoRASignature = currentLoRASignature
        restoredLoRAHashes = Dictionary(uses.compactMap { use in use.sha256.map { (use.name, $0) } }, uniquingKeysWith: { first, _ in first })
        if gen.replay == nil { notes.append(L10n.tr("Legacy recipe: some model, LoRA or reference identities are unknown.")) }
        notes.append(L10n.tr("Using the saved effective prompt; Enhance will not rewrite it again."))
        restoreRegions(gen.replay?.regionComposition)
        statusMessage = (running ? L10n.tr("Recipe loaded into the form — press Add to queue")
                                 : L10n.tr("Recipe loaded — review and press Generate"))
            + (notes.isEmpty ? "" : L10n.tr(". Note: \(notes.joined(separator: "; "))"))
        restoredArchiveGeneration = gen
        AppLog.info("Remix: recipe restored")
    }

    /// Canvas drop: read the recipe embedded in a PNG (ours, or any A1111-schema file) and
    /// apply it through the same path as Remix. No recipe → explain instead of guessing.
    func applyDroppedRecipe(from url: URL) {
        guard !GenerationPrivacy.isDeleting else { return }
        archiveLoadID = nil
        let privacyRevision = privacyRevision
        Task { @MainActor [weak self] in
            guard let self, self.privacyRevision == privacyRevision, !GenerationPrivacy.isDeleting else { return }
            errorMessage = nil   // a stale error would hide the notices/confirmation below (footer shows one)
            guard !isBusy, !queueRunning else {
                setLocalizedStatus("A render is running — finish or cancel it, then drop the PNG again.")
                return
            }
            guard let text = PNGMetadata.parameters(fromPNGAt: url) else {
                setLocalizedStatus("No recipe inside \u{201C}\(url.lastPathComponent)\u{201D} — images made here carry one. To use it as a reference instead, drop it on the References box.")
                return
            }
            let recipe = PNGMetadata.recipe(from: text)
            let replay: GenerationReplay?
            do {
                replay = try GenerationReplay.decodeRecipe(recipe.replayJSON, recipePresent: recipe.replayWasPresent)
                try RegionPersistencePolicy.validatePNGEnvelope(recipe, replay: replay)
                try RegionPersistencePolicy.validatePNGHeader(url, replay: replay)
            } catch { setLocalizedError(L10n.errorMessage(error)); return }
            if replay?.localEdit != nil {
                setLocalizedStatus("This PNG is a local edit. Open it from Gallery to continue editing; a text recipe cannot restore its selection.")
                return
            }
            endRegionEditing()
            clearResultState()   // the dropped recipe describes a NEW pending render
            draftIdentity = UUID()
            describedReferencePaths = []
            seedGenerationID = nil
            var notes: [String] = []
            if let model = recipe.modelName {
                if model.localizedCaseInsensitiveContains("klein 4b") {
                    tier = .klein4B
                } else if model.localizedCaseInsensitiveContains("klein 9b") {
                    tier = .klein9B
                } else {
                    notes.append(L10n.tr("made with \u{201C}\(model)\u{201D} — rendering on \(tier.shortName)"))
                }
            }
            characterSheet = recipe.characterSheetSubject == nil ? nil : recipe.characterSheetLayout
                .flatMap(CharacterSheetLayout.init(rawValue:)).map { CharacterSheetSettings(layout: $0) }
            if !recipe.prompt.isEmpty {
                prompt = replay?.regionComposition != nil ? (replay?.rawPrompt ?? recipe.prompt) : (characterSheet == nil ? (replay?.effectivePrompt ?? recipe.prompt) : (recipe.characterSheetSubject ?? recipe.prompt))
            }
            upsamplePrompt = false
            seedText = recipe.seed.map(String.init) ?? ""
            promptGenerationIDs = []
            promptSourcePaths = [url.path]
            restoredGenerationID = nil
            restoredSourcePath = url.path
            // Steps/quality AFTER tier (its didSet resets both). Without recipe.steps a
            // same-seed drop-restore would silently render at the form's steps.
            if let s = recipe.steps { steps = min(Self.maxSteps, max(1, s)) }
            if replay?.regionComposition != nil, tier == .klein9B {
                quality = .compact
            } else if let q = recipe.quality.flatMap(QualityPreset.init(rawValue:)), tier.qualityPresets.contains(q) {
                quality = q
            } else {
                // Old/foreign PNGs carry no "Quality:" key (and a tampered one may not fit the
                // tier) — restore with the tier default, like a fresh form, never crash.
                useRecipeFallbackQuality()
            }
            restoredModelSelection = replay?.modelSelection
            clearPresets()
            clearReferences()
            if let w = recipe.width, let h = recipe.height {
                if let note = applyRecipeSize(w, h) { notes.append(note) }
            }
            if recipe.hadNegativePrompt {
                notes.append(L10n.tr("negative prompt skipped (Klein doesn't use one)"))
            }
            let uses = replay?.loras ?? recipe.loras.map { LoRAUse(path: "", name: $0.name, scale: $0.scale) }
            let revision = recipeRevision
            notes.append(contentsOf: await applyLoRAUses(uses, revision: revision))
            guard recipeRevision == revision else { return }
            restoredEffectivePrompt = replay?.regionComposition != nil ? (replay?.rawPrompt ?? recipe.prompt) : (replay?.effectivePrompt ?? recipe.prompt)
            restoredEditablePrompt = prompt
            restoredCharacterSheet = characterSheet
            restoredLoRASignature = currentLoRASignature
            restoredLoRAHashes = Dictionary(uses.compactMap { use in use.sha256.map { (use.name, $0) } }, uniquingKeysWith: { first, _ in first })
            if let count = replay?.referenceCount, count > 0 {
                notes.append(L10n.tr("This recipe used \(count) reference images. Their pixels are not embedded; add the originals before generating."))
            }
            if replay == nil { notes.append(L10n.tr("Legacy recipe: some model, LoRA or reference identities are unknown.")) }
            notes.append(L10n.tr("Using the saved effective prompt; Enhance will not rewrite it again."))
            restoreRegions(replay?.regionComposition)
            statusMessage = L10n.tr("Recipe restored from \(url.lastPathComponent)")
                + (notes.isEmpty ? "" : L10n.tr(". Note: \(notes.joined(separator: "; "))"))
            AppLog.info("Recipe restored from PNG")
        }
    }

    private var currentLoRASignature: [String] {
        loraSlots.compactMap { slot in
            slot.item.map { "\($0.url.path)|\(slot.scale)|\($0.trigger)" }
        }.sorted()
    }

    /// Point the LoRA slots at library items matching the given uses (by file name, against
    /// the CURRENT tier's list). Returns notes for adapters that aren't available anymore.
    private func applyLoRAUses(_ uses: [LoRAUse], revision: UUID) async -> [String] {
        installingRestoredLoRAs = true
        loraSlots.removeAll()
        installingRestoredLoRAs = false
        guard !uses.isEmpty else { return [] }
        let requestedTier = tier
        let all = await recipeLoRADiscovery()
        guard recipeRevision == revision, tier == requestedTier else { return [] }
        let available = all.filter { $0.tier == requestedTier }
        var restored: [LoRASlot] = []
        var notes: [String] = []
        var seen = Set<String>()
        for use in uses {
            guard use.scale.isFinite else { notes.append(L10n.tr("Invalid LoRA scale — skipped.")); continue }
            // Dedupe by name: the engine fuses each adapter once, so adding the same file
            // twice would only mislead the footer (no double effect).
            guard seen.insert(use.name).inserted else { continue }
            if let item = available.first(where: { $0.fileName == use.name }) {
                if let expected = use.sha256 {
                    let actual = await Task.detached { try? FileDigest.sha256(item.url) }.value
                    guard actual == expected else { notes.append(L10n.tr("LoRA \(use.name) has changed since this recipe was saved — skipped.")); continue }
                }
                // Clamp to the slider's range — a tampered/foreign recipe could carry any scale.
                restored.append(LoRASlot(item: item, scale: min(max(use.scale, 0), 1.5)))
            } else {
                notes.append(L10n.tr("LoRA \u{201C}\(use.name)\u{201D} isn't in the library — skipped"))
            }
        }
        guard recipeRevision == revision, tier == requestedTier else { return [] }
        availableLoRAs = available
        installingRestoredLoRAs = true
        loraSlots = restored
        installingRestoredLoRAs = false
        return notes
    }

    // MARK: Prompt presets

    /// Selected preset phrases assembled in BFL append order (style → shot → lighting → camera).
    /// Goes through PresetCatalog so the user's own chips participate too.
    var presetSuffix: String { PresetCatalog.suffix(for: selectedPresetIDs) }
    var hasPresets: Bool { !selectedPresetIDs.isEmpty }

    func togglePreset(_ id: String) {
        if selectedPresetIDs.contains(id) {
            selectedPresetIDs.remove(id)
            persistPresetSelection()
            return
        }
        selectPreset(id)
    }

    /// Single-select categories replace their sibling; physically contradictory multi chips
    /// (hard sun ↔ overcast…) replace each other via the conflict map.
    private func normalizedPresetIDs(_ ids: [String]) -> Set<String> {
        var selected = Set<String>()
        for id in ids {
            guard let category = PresetCatalog.category(for: id) else { continue }
            if !category.allowsMultiple {
                selected.subtract(PresetCatalog.presets(for: category).map(\.id))
            }
            if let conflicts = PromptPresets.conflicts[id] { selected.subtract(conflicts) }
            selected.insert(id)
        }
        return selected
    }

    /// Idempotent select — used by toggle and by the LOOK bundles (a toggle would deselect
    /// chips a bundle shares with the current selection).
    func selectPreset(_ id: String) {
        selectedPresetIDs = normalizedPresetIDs(selectedPresetIDs.sorted() + [id])
        persistPresetSelection()
    }

    /// A LOOK bundle is "active" when every one of its chips is selected.
    func bundleIsActive(_ bundle: PresetBundle) -> Bool {
        Set(bundle.chipIDs).isSubset(of: selectedPresetIDs)
    }

    /// Apply a LOOK: clear current selection, then set the bundle's chips (re-tap clears).
    /// Chips the user hid via right-click are unhidden first — hidden ids are filtered out
    /// of the prompt assembly, so leaving them hidden would silently break the look.
    func applyBundle(_ bundle: PresetBundle) {
        if bundleIsActive(bundle) {
            clearPresets()
            return
        }
        CustomPresetStore.shared.unhide(bundle.chipIDs)
        selectedPresetIDs.removeAll()
        for id in bundle.chipIDs { selectPreset(id) }
    }

    func clearPresets() {
        selectedPresetIDs.removeAll()
        persistPresetSelection()
    }

    /// One-tap from the Library: seed the recipe's example subject into the prompt and apply its
    /// chips. Styling lives entirely in the chips (centrally updatable) — no baked prompt string,
    /// so a chip phrase edit can never make a scene drift. The recipe's `note` is shown in the
    /// status line. Returns false if a render is running.
    @discardableResult
    func loadScene(_ recipe: SceneRecipe) -> Bool {
        archiveLoadID = nil
        do { try recipe.validateRegion() } catch { setLocalizedError(L10n.errorMessage(error)); return false }
        if let archived = recipe.archivedGeneration {
            guard !GenerationPrivacy.isDeleting else { return false }
            let loadID = UUID()
            archiveLoadID = loadID
            Task { @MainActor in
                defer { if archiveLoadID == loadID { archiveLoadID = nil } }
                guard archiveLoadID == loadID, !GenerationPrivacy.isDeleting else { return }
                await applyRecipe(archived, archiveID: loadID)
                guard archiveLoadID == loadID, !GenerationPrivacy.isDeleting, errorMessage == nil else { return }
                prompt = recipe.subjectExample
                if let t = recipe.tier { tier = t }
                if let q = recipe.quality, tier.qualityPresets.contains(q) { quality = q }
                if tier.rawValue != archived.modelTier || quality.rawValue != archived.quality { restoredModelSelection = nil }
                selectedPresetIDs = normalizedPresetIDs(recipe.chipIDs)
                CustomPresetStore.shared.unhide(recipe.chipIDs)
                persistPresetSelection()
                characterSheet = recipe.characterSheet
                if let s = recipe.steps { steps = min(Self.maxSteps, max(1, s)) }
                if let w = recipe.aspectW, let h = recipe.aspectH {
                    let pinned = w < 512 || h < 512 ? Self.aspectSize(w, h) : (width: w, height: h)
                    _ = applyRecipeSize(pinned.width, pinned.height)
                }
                seedText = recipe.seed.map(String.init) ?? ""
                // The card owns its archive independently of the original Gallery row.
                promptGenerationIDs = []
                seedGenerationID = nil
                restoredGenerationID = nil
            }
            return true
        }
        do { try recipe.validateRegion() } catch { setLocalizedError(L10n.errorMessage(error)); return false }
        endRegionEditing()
        recipeRevision = UUID()
        restoredEffectivePrompt = nil
        restoredArchiveGeneration = nil
        restoredEditablePrompt = nil
        restoredLoRAHashes = [:]
        restoredModelSelection = nil
        errorMessage = nil
        // A scene is text-to-image: drop any leftover I2I references (and their size snap) so that
        // tapping a scene then pressing Generate can't silently run an I2I off a stale reference.
        // (enqueueScene forces refs empty for the QUEUE path; this covers the tap-card → Generate
        // path, mirroring Remix / PNG-drop which also clear on load.)
        clearReferences()
        // While a render runs, the canvas belongs to it — load the scene into the FORM only (so the
        // user can tweak it and Add to queue) without wiping the in-flight preview. The running render
        // already snapshotted its inputs, so changing the form can't disturb it.
        let running = isBusy || queueRunning
        if !running { clearResultState() }   // idle: a scene describes a NEW pending render — drop the old result
        draftIdentity = UUID()
        describedReferencePaths = []
        prompt = recipe.subjectExample
        promptGenerationIDs = []
        promptSourcePaths = []
        restoredGenerationID = nil
        restoredSourcePath = nil
        seedGenerationID = nil
        characterSheet = recipe.characterSheet
        selectedPresetIDs.removeAll()
        CustomPresetStore.shared.unhide(recipe.chipIDs)   // hidden ids drop out of the prompt assembly
        selectedPresetIDs = normalizedPresetIDs(recipe.chipIDs)
        persistPresetSelection()
        // Pinned settings reproduce the recipe's bundled preview: load → Generate → the same image.
        // Order matters — the `tier` setter's didSet resets steps/quality to the tier default, so
        // apply tier FIRST, then override steps/quality/size/seed. Switch tier only if it's on disk;
        // otherwise keep the current one and say which tier the preview was made on.
        var settingsNote = ""
        if let t = recipe.tier, t != tier { tier = t }
        if let t = recipe.tier, (try? ModelsLibrary.selection(tier: t, quality: recipe.quality ?? t.defaultQuality)) == nil {
            settingsNote = L10n.tr(" Install or connect the selected model before generating.")
        }
        if recipe.regionComposition != nil, tier == .klein9B { quality = .compact }
        else if let q = recipe.quality, tier.qualityPresets.contains(q) { quality = q }
        if let s = recipe.steps { steps = min(Self.maxSteps, max(1, s)) }
        if let w = recipe.aspectW, let h = recipe.aspectH { applyAspect(w, h) }
        restoreRegions(recipe.regionComposition)
        // Mirror Remix/PNG-drop: a seedless recipe CLEARS the field — a leftover pinned seed
        // would silently stamp the same composition onto every render of the new scene.
        seedText = recipe.seed.map(String.init) ?? ""
        statusMessage = (running
            ? L10n.tr("Scene loaded into the form — press Add to queue. ") + recipe.displayNote
            : L10n.tr("Scene loaded — edit the subject, then Generate. ") + recipe.displayNote) + settingsNote
        AppLog.info("Scene loaded")
        return true
    }

    /// Snapshot the current Generate form into a draft custom card ("Save as card"). The user fills
    /// in the title + section in the editor; everything else — subject, chips, and the pinned
    /// tier/steps/quality/aspect/seed — is captured so loading the card reproduces what's on screen.
    func draftCardFromCurrentState() -> SceneRecipe {
        let orderedChips = PromptPresetCategory.appendOrder.flatMap { cat in
            PresetCatalog.presets(for: cat).map(\.id).filter { selectedPresetIDs.contains($0) }
        }
        // Prefer a named ratio, and retain custom ratios too (for example a 5:3
        // turnaround). Cards pin the aspect; gallery/PNG recipes retain exact pixels.
        // Iterate the REAL chip list, not a hand-copied one: a stale copy silently drops the
        // aspect pin for the chips it misses — the saved card would then render at whatever
        // size the form happened to hold on load. 4:5 is appended explicitly: it's
        // not a UI chip, but dozens of built-in recipes pin it — saving a card from a loaded
        // 4:5 scene must keep the pin (3:4 is 0.75 vs 0.80, outside the 0.03 match tolerance).
        var aw: Int?, ah: Int?
        for (w, h) in Self.aspectChips.map({ ($0.w, $0.h) }) + [(4, 5)] where aspectIsActive(w, h) {
            aw = w; ah = h; break
        }
        if aw == nil, width > 0, height > 0 { aw = width; ah = height }
        let id = CustomRecipeStore.newID()
        // The editor stages the canvas preview in memory. Do not write a sidecar for a
        // draft that may be cancelled and never acquire an indexed card.
        let archive = (lastSavedGeneration ?? restoredArchiveGeneration).flatMap { saved -> Generation? in
            guard saved.managedReferenceIDs?.isEmpty == false,
                  references.count == saved.managedReferenceIDs?.count,
                  references.compactMap({ try? FileDigest.pixels($0.image) }) == saved.managedReferenceIDs else { return nil }
            return saved
        }
        let cardRequest = buildRequest(seed: seedValue ?? 0)
        return SceneRecipe(
            id: id,
            studio: PromptPresetLibrary.studios.first?.id ?? "cinema",
            title: "", subjectExample: regionEnabled || archive != nil
                ? (cardRequest.characterSheetSubject ?? cardRequest.prompt) : prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            chipIDs: regionEnabled || archive != nil ? [] : orderedChips, note: "", badge: .green, featured: false,
            tier: tier, steps: steps, quality: quality,
            aspectW: archive == nil ? aw : width, aspectH: archive == nil ? ah : height,
            seed: seedValue ?? archive?.seed,
            characterSheet: characterSheet, regionComposition: regionCompositionDraft,
            managedReferenceIDs: archive?.managedReferenceIDs, archivedGeneration: archive)
    }

    /// Deselect one chip AND persist — mutating `selectedPresetIDs` directly would lose the
    /// removal on quit (the chip would come back selected).
    func deselectPreset(_ id: String) {
        selectedPresetIDs.remove(id)
        persistPresetSelection()
    }

    /// Selection survives relaunches (tiny, lives in UserDefaults).
    private func persistPresetSelection() {
        AppRuntime.defaults.set(Array(selectedPresetIDs), forKey: Self.presetSelectionKey)
    }

    /// Live word count of prompt + appended preset phrases. Klein's encoder caps at 512
    /// tokens and ~40–70 words is the sweet spot — the counter goes green inside that band.
    var promptWordCount: Int {
        let subject = prompt + " " + presetSuffix
        let composed = characterSheet.map { CharacterSheetPrompt.build(subject: subject, settings: $0) } ?? subject
        return composed
            .split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\n" })
            .count
    }
    var promptIsLong: Bool { promptWordCount > (characterSheet == nil ? 70 : 300) }

    /// One component the selected tier+quality needs to run.
    struct MissingAsset: Identifiable { let label: String; let gb: Int; var id: String { label } }

    /// The components for the selected tier+quality that are NOT on disk yet, with sizes — drives the
    /// per-item breakdown on the canvas "models required" CTA (what to download + how much).
    /// Presence comes from the CACHED flags (syncModelState) — this renders inside the body, and
    /// re-probing the disk per frame is what the flags avoid; the variant/size lookups are pure.
    var missingAssets: [MissingAsset] {
        var out: [MissingAsset] = []
        if transformerMissing {
            let tv = tier.transformerVariant(for: quality)
            out.append(MissingAsset(label: L10n.tr("\(tier.shortName) transformer · \(quality.label)"), gb: tv.estimatedSizeGB))
        }
        if encoderMissing {
            out.append(MissingAsset(label: L10n.tr("\(tier.shortName) text encoder"), gb: tier.encoderVariant(for: quality).estimatedSizeGB))
        }
        if vaeMissing { out.append(MissingAsset(label: L10n.tr("Shared image decoder · 168 MB"), gb: 0)) }
        return out
    }

    var missingAssetsTotalGB: Int { missingAssets.reduce(0) { $0 + $1.gb } }

    /// Non-nil when the selected quality needs a download before it can run (e.g. 4B "Best"
    /// pulls the 8 GB bf16 transformer).
    /// Cached flags only (see missingAssets) — this line sits in the model card's body.
    var qualityDownloadHint: String? {
        // A connected part that moved or whose disk is unplugged needs no download: say what happened.
        if generationPartUnavailable {
            return generationPartIssue.map(L10n.tr)
                ?? L10n.tr("External model unavailable. Reconnect the disk or network share, then Retry or Locate it in Models. The saved connection is retained.")
        }
        var gb = 0
        if transformerMissing { gb += tier.transformerVariant(for: quality).estimatedSizeGB }
        if encoderMissing { gb += tier.encoderVariant(for: quality).estimatedSizeGB }
        guard gb > 0 || vaeMissing else { return nil }
        if gb == 0 { return L10n.tr("The image decoder needs preparing — open Models.") }
        return L10n.tr("Requires ~\(gb) GB download for \(quality.label) — open the Models tab.")
    }

    /// Export a copy of the current result to a user-chosen location (canvas "save").
    /// Prefers copying the gallery file — byte-identical AND keeps the embedded recipe;
    /// re-encoding from the CGImage (the fallback) would strip the tEXt chunk.
    func saveResultAs() {
        guard !GenerationPrivacy.isDeleting else { return }
        guard let img = resultImage else { return }
        let panel = NSSavePanel()
        panel.title = L10n.tr("Save image")
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "typhoonminigen_\(lastSeed.map(String.init) ?? "image").png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let fm = FileManager.default
            if let src = lastSavedURL, fm.fileExists(atPath: src.path) {
                // Saving INTO the gallery folder over the original would copy the file onto
                // itself — permanently destroying the only copy. APFS is case-insensitive, so
                // compare case-insensitively (foo.png == FOO.png are the same file).
                guard url.standardizedFileURL.path.caseInsensitiveCompare(src.standardizedFileURL.path) != .orderedSame else {
                    errorMessage = nil   // don't let a stale error hide this notice
                    setLocalizedStatus("That IS the gallery original — pick a different folder or name.")
                    return
                }
                // Copy to a temp sibling, then atomically swap in — a failed copy can't
                // lose the file the user chose to overwrite.
                let tmp = url.deletingLastPathComponent().appendingPathComponent(".tmsave-\(UUID().uuidString).png")
                do {
                    try fm.copyItem(at: src, to: tmp)
                    if fm.fileExists(atPath: url.path) {   // the panel already confirmed replacing
                        _ = try fm.replaceItemAt(url, withItemAt: tmp)
                    } else {
                        try fm.moveItem(at: tmp, to: url)
                    }
                } catch {
                    try? fm.removeItem(at: tmp)
                    throw error
                }
                errorMessage = nil
                setLocalizedStatus("Saved to \(url.lastPathComponent)")
            } else {
                // No gallery original on disk → re-encode the in-memory pixels. The recipe
                // metadata lives ONLY in the gallery PNG, so this copy has none — say so.
                let rep = NSBitmapImageRep(cgImage: img)
                guard let data = rep.representation(using: .png, properties: [:]) else {
                    setLocalizedError("Couldn't encode the image as PNG.")
                    return
                }
                try data.write(to: url, options: .atomic)
                errorMessage = nil
                setLocalizedStatus("Saved to \(url.lastPathComponent) (no recipe metadata — the gallery copy is gone)")
            }
            AppLog.info("Image saved")
        } catch {
            setLocalizedError("Couldn't save: \(L10n.error(error))")
            AppLog.error("Image save failed (1 operation failed)")
        }
    }

    /// Real-ESRGAN ×2/×4 on the saved result, written next to the original.
    func upscaleResult(scale: Int) {
        guard !GenerationPrivacy.isDeleting else { return }
        guard let src = lastSavedURL, !isUpscaling else { return }
        guard FileManager.default.fileExists(atPath: src.path) else {
            // The result was deleted from the gallery after generating.
            lastSavedURL = nil
            setLocalizedError("That image was deleted from the gallery — generate a new one first.")
            return
        }
        isUpscaling = true
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let out = try await UpscaleService.upscale(src, scale: scale,
                    onStatus: { msg in Task { @MainActor in self.statusMessage = msg } })
                // No auto-reveal in Finder: the focus steal makes users open the PNG by
                // accident. Gallery has a Finder button.
                self.setLocalizedStatus("Upscaled ×\(scale) — saved next to the original (\(out.lastPathComponent))")
                AppLog.info("Upscaled")
            } catch {
                self.setLocalizedError("Upscale failed: \(L10n.error(error))")
                AppLog.error("Upscale (1 operation failed)")
            }
            self.isUpscaling = false
        }
    }

    /// Pin the last result's seed into the Seed field (canvas "pin seed") so follow-up
    /// renders iterate on the same composition instead of rolling a new one.
    func pinLastSeed() {
        guard let seed = lastSeed else { return }
        seedText = String(seed)
        seedGenerationID = lastSavedGenID
        errorMessage = nil   // a stale error would hide this confirmation (footer shows one or the other)
        setLocalizedStatus("Seed \(seed) pinned — clear the Seed field to go random again")
    }

    /// Feed the just-generated image back in as another I2I reference (canvas "to I2I").
    func useResultAsReference() {
        guard !GenerationPrivacy.isDeleting else { return }
        guard let img = resultImage else { return }
        guard references.count < Self.maxReferences else {
            errorMessage = nil
            setLocalizedStatus("\(Self.maxReferences) references max")
            return
        }
        guard let reservation = reserveReferenceImport() else { return }
        if let url = lastSavedURL {
            addReference(from: url, reservation: reservation)
        } else {
            do { addReference(fromImageData: try ImageSaver.pngData(img), reservation: reservation) }
            catch { failReferenceImport(reservation); setLocalizedError(L10n.errorMessage(error)) }
        }
    }

    /// Opens an NSOpenPanel to pick reference images for I2I (up to the remaining free slots).
    func selectReferenceImages() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("Choose reference images")
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .bmp, .gif]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        // Reservations preserve picker order; only the first successfully decoded image
        // sets the size, even if an earlier selection is unreadable.
        for url in panel.urls { addReference(from: url) }
    }

    /// Pick any PNG made here and restore its recipe — prompt, seed, size, model, LoRA — into
    /// the form. Routes through applyDroppedRecipe so it shares the busy guard, the size
    /// validation, and the honest "no recipe inside" message.
    func importRecipeFromPNG() {
        let panel = NSOpenPanel()
        panel.title = L10n.tr("Import recipe from a PNG")
        panel.allowedContentTypes = [.png]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.urls.first else { return }
        applyDroppedRecipe(from: url)
    }

    /// Load one reference from disk into a free slot. Decoded DOWNSAMPLED to ≤1448 px on the
    /// long side (~2 MP ≈ 8 MB RGBA): the engine shrinks references to ≤1024² area anyway, so
    /// keeping more pixels in memory (queue items retain these images) buys nothing.
    func addReference(from url: URL, snapToFirst: Bool = true,
                      reservation: ReferenceReservation? = nil, expectedPixelHash: String? = nil) {
        guard let reservation = reservation ?? reserveReferenceImport(snapToFirst: snapToFirst),
              referenceImports.contains(reservation.ticket) else { return }
        Task { @MainActor [weak self] in
            let cg = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                ReferenceImageLoader.load(url)
            }.value
            guard let self, self.referenceImports.contains(reservation.ticket) else { return }
            if let expectedPixelHash, let image = cg {
                let hash = await Task.detached { try? FileDigest.pixels(image) }.value
                guard self.referenceImports.contains(reservation.ticket) else { return }
                if hash != expectedPixelHash {
                    self.setLocalizedError("A reference image has changed since this recipe was saved — skipped.")
                    self.finishReferenceImport(reservation, image: nil, url: nil)
                    return
                }
            }
            if cg == nil { self.setLocalizedError("Couldn't read the selected image — unsupported or damaged.") }
            self.finishReferenceImport(reservation, image: cg, url: url)
        }
    }

    func addReference(fromImageData data: Data, url: URL? = nil, snapToFirst: Bool = true,
                      reservation: ReferenceReservation? = nil) {
        guard let reservation = reservation ?? reserveReferenceImport(snapToFirst: snapToFirst),
              referenceImports.contains(reservation.ticket) else { return }
        Task { @MainActor [weak self] in
            let cg = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                ReferenceImageLoader.load(data)
            }.value
            guard let self, self.referenceImports.contains(reservation.ticket) else { return }
            if cg == nil { self.setLocalizedError("Couldn't read the dropped image — unsupported or damaged.") }
            self.finishReferenceImport(reservation, image: cg, url: url)
        }
    }

    private func appendReference(_ img: CGImage, url: URL?, snapToFirst: Bool = true) {
        // The snap decision is made SYNCHRONOUSLY at call time (see addReference) so it survives
        // concurrent off-main decode: with several files the first-PICKED may not be the first to
        // decode, and a `references.isEmpty` test here would then snap to the wrong file (or none).
        if snapToFirst { snapSize(toReference: img) }
        references.append(ReferenceSlot(image: img, url: url))
    }

    /// Match the generation size to the FIRST reference's aspect, CLAMPED to 512–1536 and
    /// rounded to /16. A raw 12 MP photo must never set a 12 MP generation — output latents
    /// scale quadratically and the engine has no working size guard (its hard stop is dead code).
    private func snapSize(toReference img: CGImage) {
        guard let snapped = ReferenceSize.snapped(width: img.width, height: img.height) else { return }
        if preReferenceSize == nil {
            preReferenceSize = (width, height)
            // A new reference owns the visible size. Keep the ordinary size for
            // Remove if this Region visit is discarded.
            let ordinarySize = preRegionSettings?.size
            preRegionSettings?.referenceFallbackSize = ordinarySize
            preRegionSettings?.size = nil
        }
        width = snapped.width
        height = snapped.height
    }

    /// The selected vision model looks at every reference and APPENDS its description to the prompt
    /// editor — visible and editable, so the user stays in control of what gets generated.
    func describeReferences() {
        guard !GenerationPrivacy.isDeleting else { return }
        // Also gate on queueRunning: runAll() sets queueRunning synchronously while the engine's
        // busy/describing flags only flip after an async hop, so without this a user could press
        // Run-all then immediately Describe, launching the VLM concurrently with a denoise/VAE-decode
        // on the shared global MLX/Metal pool (buffer corruption / SIGABRT).
        guard !references.isEmpty, !isBusy, !queueRunning, !isDescribing else { return }
        isDescribing = true
        idleUnloadTask?.cancel()   // the VLM holds the global MLX pool — don't let the 15-min idle timer clear it mid-describe
        errorMessage = nil
        let imgs = references.map(\.image)
        let sourcePaths = references.compactMap { $0.url?.path }
        let userContext = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        AppLog.info("VLM describe started")
        describeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Tell the engine a describe is in flight so freeMemory()/Clear-cache (any tab)
            // refuse to tear down the global MLX pool under the running VLM inference. If the
            // engine is mid-unload or generating RIGHT NOW (a freeMemory()/Clear-cache from any
            // tab sets no VM flag this button could see), it refuses — bail instead of loading the
            // VLM into a pool being torn down (the unload→Describe race).
            guard let engineOwner = await self.engine.beginVisionOperation() else {
                self.isDescribing = false
                self.setLocalizedStatus("Busy right now — try Describe again in a moment.")
                self.scheduleIdleUnload()
                return
            }
            // The vision claim has released FLUX; keep the residency pill in sync.
            self.residentTier = nil
            self.isModelLoaded = false
            do {
                let texts = try await DescribeService.describe(
                    images: imgs,
                    context: userContext.isEmpty ? nil : userContext,
                    onStatus: { msg in Task { @MainActor in self.statusMessage = msg } }
                )
                // Cancel can land during the LAST image's inference, after which describe
                // returns normally — honor it instead of reporting success.
                try Task.checkCancellation()
                let block = texts.enumerated()
                    .map { texts.count > 1 ? "Reference \($0.offset + 1): \($0.element)" : $0.element }
                    .joined(separator: "\n")
                self.prompt += (self.prompt.isEmpty ? "" : "\n") + block
                self.describedReferencePaths.formUnion(sourcePaths)
                self.setLocalizedStatus("Description added to the prompt — edit it freely")
                AppLog.info("Reference description completed")
            } catch is CancellationError {
                self.setLocalizedStatus("Describe cancelled")
                AppLog.info("VLM describe cancelled by user")
            } catch {
                self.setLocalizedError("Describe failed: \(L10n.error(error))")
                self.statusMessage = ""
                AppLog.error("VLM describe (1 operation failed)")
            }
            await self.engine.endExternalOperation(engineOwner)
            self.isDescribing = false
            self.scheduleIdleUnload()   // re-arm the idle timer now that the VLM has released the pool
            self.onDescribeIdle?()      // a queued training/caption job may have bailed against the latch
        }
    }

    /// Local archive captioning shares the same exclusive GPU lease as Generate's Describe.
    /// The caller owns editable draft text; no prompt or source path is logged or uploaded.
    func describeForArchive(imageURL: URL) async throws -> String {
        guard !GenerationPrivacy.isDeleting, !isBusy, !queueRunning, !isDescribing,
              isTrainingBusy?() != true else { throw FluxEngineError.busy }
        let revision = privacyRevision
        isDescribing = true
        idleUnloadTask?.cancel()
        let task = Task { @MainActor [self] () throws -> String in
            guard let image = ReferenceImageLoader.load(imageURL) else { throw CocoaError(.fileReadCorruptFile) }
            guard let owner = await engine.beginVisionOperation() else { throw FluxEngineError.busy }
            residentTier = nil
            isModelLoaded = false
            do {
                let texts = try await DescribeService.describe(images: [image], context: nil,
                    onStatus: { _ in })
                try Task.checkCancellation()
                guard privacyRevision == revision, !GenerationPrivacy.isDeleting else { throw CancellationError() }
                await engine.endExternalOperation(owner)
                return texts.joined(separator: "\n")
            } catch {
                await engine.endExternalOperation(owner)
                throw error
            }
        }
        archiveDescribeTask = task
        defer {
            archiveDescribeTask = nil
            isDescribing = false
            scheduleIdleUnload()
            onDescribeIdle?()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    /// Stop the VLM describe, so a stuck describe can't latch `isDescribing` and disable
    /// Generate until relaunch. Takes effect at the next image boundary; model files are
    /// prepared separately in Models.
    func cancelDescribe() {
        describeTask?.cancel()
        archiveDescribeTask?.cancel()
        setLocalizedStatus("Cancelling describe…")
    }

    /// Ask the local Qwen3.5-VLM a free-form question about the latest result (or the first reference
    /// if nothing's rendered yet). Reuses the Describe machinery + the engine's MLX-pool gate, and
    /// shares `isDescribing` so Describe/Ask/Compare are mutually exclusive on the global pool.
    func askAboutImage(_ question: String) {
        guard !GenerationPrivacy.isDeleting else { return }
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let image = resultImage ?? references.first?.image,
              !isBusy, !queueRunning, !isDescribing else { return }
        isDescribing = true
        idleUnloadTask?.cancel()
        errorMessage = nil
        vlmAnswer = nil
        AppLog.info("VLM ask started")
        describeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let engineOwner = await self.engine.beginVisionOperation() else {
                self.isDescribing = false
                self.setLocalizedStatus("Busy right now — try again in a moment.")
                self.scheduleIdleUnload()
                return
            }
            // The vision claim has released FLUX; keep the residency pill in sync.
            self.residentTier = nil
            self.isModelLoaded = false
            do {
                let answer = try await DescribeService.ask(
                    about: image, question: q,
                    onStatus: { msg in Task { @MainActor in self.statusMessage = msg } }
                )
                try Task.checkCancellation()
                self.vlmAnswer = answer
                self.setLocalizedStatus("Answer ready")
                AppLog.info("VLM ask done")
            } catch is CancellationError {
                self.setLocalizedStatus("Cancelled")
            } catch {
                self.setLocalizedError("Ask failed: \(L10n.error(error))")
                self.statusMessage = ""
                AppLog.error("VLM ask (1 operation failed)")
            }
            await self.engine.endExternalOperation(engineOwner)
            self.isDescribing = false
            self.scheduleIdleUnload()
            self.onDescribeIdle?()
        }
    }

    /// Score the latest result against the first reference with the local VLM (scene + style, 0–10).
    /// Needs both a result and a reference; same gate/exclusivity as askAboutImage.
    func compareToReference() {
        guard !GenerationPrivacy.isDeleting else { return }
        guard let generated = resultImage, let reference = references.first?.image,
              !isBusy, !queueRunning, !isDescribing else { return }
        isDescribing = true
        idleUnloadTask?.cancel()
        errorMessage = nil
        vlmComparison = nil
        AppLog.info("VLM compare started")
        describeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let engineOwner = await self.engine.beginVisionOperation() else {
                self.isDescribing = false
                self.setLocalizedStatus("Busy right now — try again in a moment.")
                self.scheduleIdleUnload()
                return
            }
            // The vision claim has released FLUX; keep the residency pill in sync.
            self.residentTier = nil
            self.isModelLoaded = false
            do {
                let cmp = try await DescribeService.compare(
                    reference: reference, generated: generated,
                    onStatus: { msg in Task { @MainActor in self.statusMessage = msg } }
                )
                try Task.checkCancellation()
                self.vlmComparison = cmp
                self.setLocalizedStatus("Comparison ready")
                AppLog.info("VLM compare done")
            } catch is CancellationError {
                self.setLocalizedStatus("Cancelled")
            } catch {
                self.setLocalizedError("Compare failed: \(L10n.error(error))")
                self.statusMessage = ""
                AppLog.error("VLM compare (1 operation failed)")
            }
            await self.engine.endExternalOperation(engineOwner)
            self.isDescribing = false
            self.scheduleIdleUnload()
            self.onDescribeIdle?()
        }
    }

    func removeReference(_ id: ReferenceSlot.ID) {
        references.removeAll { $0.id == id }
        if references.isEmpty { restorePreReferenceSize() }
    }

    func clearReferences() {
        referenceImports.reset()
        references.removeAll()
        restorePreReferenceSize()
    }

    private func restorePreReferenceSize() {
        if let prior = preReferenceSize {
            let regionFallback = preRegionSettings?.referenceFallbackSize
            preRegionSettings?.referenceFallbackSize = nil
            preReferenceSize = nil   // first — so the restored size persists as the draft size
            width = prior.width
            height = prior.height
            preRegionSettings?.size = regionFallback
        }
    }

    func clearPreview() {
        resultImage = nil
        resultModelTier = nil
        progress = 0
        etaSeconds = nil
        lastGenSeconds = nil
        statusMessage = ""
    }

    /// Unload the resident model and clear MLX caches to reclaim RAM.
    func freeMemory() {
        idleUnloadTask?.cancel()
        Task { @MainActor in
            self.errorMessage = nil
            self.setLocalizedStatus("Unloading model…")
            let freed = await self.engine.freeMemory()
            if freed {
                await Task.detached(priority: .userInitiated) { ImagePromptedSegmentation.shared.unload() }.value
                self.imageObjectRepreparedSession = nil
                self.isModelLoaded = false
                self.residentTier = nil
                self.setLocalizedStatus("Memory freed")
            } else {
                self.statusMessage = self.isDescribing
                    ? L10n.tr("Describing a reference — unload deferred until it finishes.")
                    : L10n.tr("Generation in progress — unload deferred.")
            }
        }
    }

    // MARK: Local image edits

    func openImageEditor() {
        guard let image = resultImage else { return }
        openImageEditor(image: image, id: lastSavedGenID, name: lastSavedURL?.lastPathComponent,
                        sourceTier: resultModelTier)
    }

    func openImageEditor(image: CGImage, id: UUID?, name: String?, sourceTier: ModelTier? = nil) {
        guard !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        retireImageEditorLoad()
        do {
            let tiers = ImageEditModelPolicy.openingTiers(appTier: tier, sourceTier: sourceTier,
                                                          installedLimit: maxGenArea, installedGB: ramGB)
            imageEditor = try ImageEditSession(image: image, generationID: id, sourceName: name,
                sourceTier: sourceTier, canUse9BEdits: ImageEditModelPolicy.canEditNineB(installedGB: ramGB),
                defaultTier: tiers.preferred, fallbackTier: tiers.fallback)
            refreshImageEditAvailability()
            prepareImageObjectSelection()
        }
        catch { setLocalizedError(L10n.errorMessage(error)) }
    }

    /// Also called when the editor's optional download finishes, so selection
    /// improves in the current editing session without closing and reopening it.
    func prepareImageObjectSelection() {
        guard imageEditor != nil else { return }
        imageObjectPreparationTask?.cancel()
        guard let lease = try? AppOperationGate.shared.beginOperation() else { return }
        let id = UUID()
        imageObjectPreparationID = id
        let task = ImagePromptedSegmentation.shared.prepare(
            resolveDirectory: { try ModelsLibrary.componentURL(.sam21Tiny) },
            completion: { lease.finish() })
        imageObjectPreparationTask = task
        Task { @MainActor [weak self] in
            await task?.value
            if self?.imageObjectPreparationID == id { self?.imageObjectPreparationID = nil }
        }
    }

    /// The idle unload kept the object-selection model for an open editor. When the last editor
    /// closes and the engine is still unloaded, release it with the idle path's guards: no
    /// render or describe started and no editor reopened meanwhile. A resident engine leaves
    /// both to its own idle timer.
    private func releaseSelectionModelKeptForEditor() {
        guard selectionModelKeptForEditor, imageEditor == nil else { return }
        selectionModelKeptForEditor = false
        let epoch = generationEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            let engineLoaded = await self.engine.isLoaded
            guard !engineLoaded, self.imageEditor == nil, epoch == self.generationEpoch,
                  !self.isBusy, !self.isDescribing else { return }
            await Task.detached(priority: .utility) { ImagePromptedSegmentation.shared.unload() }.value
            self.imageObjectRepreparedSession = nil
        }
    }

    private func retireImageEditorLoad() {
        editorOpenID = UUID()
        editorOpenTask?.cancel()
        editorOpenTask = nil
    }
    private func loadImageEditor(id: UUID?, name: String?, sourceTier: ModelTier?,
                                 loader: @escaping @Sendable () throws -> CGImage) {
        retireImageEditorLoad()
        let requestID = editorOpenID, privacy = privacyRevision
        editorOpenTask = Task { @MainActor in
            do {
                let lease = try AppOperationGate.shared.beginOperation()
                let worker = Task.detached(priority: .userInitiated) {
                    defer { lease.finish() }
                    try Task.checkCancellation()
                    return try loader()
                }
                let image = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                guard !Task.isCancelled, editorOpenID == requestID, privacyRevision == privacy else { return }
                openImageEditor(image: image, id: id, name: name, sourceTier: sourceTier)
            } catch {
                guard !Task.isCancelled, editorOpenID == requestID, privacyRevision == privacy else { return }
                setLocalizedError(L10n.errorMessage(error))
            }
        }
    }

    private func beginEditorOperation() -> UUID {
        let owner = UUID()
        editorOperationID = owner
        isBusy = true
        return owner
    }
    /// Edit image holds the engine (naming, rendering or saving). Generate shows only a compact
    /// status for it, never the edit's progress or result as its own render.
    var editorRendering: Bool { editorOperationID != nil }
    private func finishEditorOperation(_ owner: UUID) {
        guard editorOperationID == owner else { return }
        editorOperationID = nil
        isBusy = false; renderPhase = nil; progress = 0; etaSeconds = nil
        restartArmedQueueIfReady()
    }

    func openImageEditor(_ generation: Generation) {
        guard !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        loadImageEditor(id: generation.id, name: generation.imageFileName,
                        sourceTier: ModelTier(rawValue: generation.modelTier)) {
            guard let source = CGImageSourceCreateWithURL(generation.imageURL as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
            return image
        }
    }

    func selectPhotoForEditing() {
        guard !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        let revision = privacyRevision
        let panel = NSOpenPanel()
        panel.title = L10n.tr("Edit a photo…")
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = false
        guard panel.runModal() == .OK, let url = panel.url, privacyRevision == revision else { return }
        openImageEditor(from: url)
    }

    func openImageEditor(from url: URL) {
        guard !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        loadImageEditor(id: nil, name: url.lastPathComponent, sourceTier: nil) {
            try ImageEditPhotoLoader.load(from: url)
        }
    }

    func selectEditObject(at point: CGPoint, shift: Bool = false) {
        selectEditSubject(at: point, shift: shift)
    }

    private func selectEditSubject(at point: CGPoint, shift: Bool) {
        guard let session = imageEditor, !session.locked, !isBusy, !GenerationPrivacy.isDeleting else { return }
        let protecting = session.tool == .protect
        let wholeObject = protecting || session.wantsWholeObject(at: point, shift: shift)
        let previousMask = session.mask
        guard !protecting || !previousMask.isEmpty else { return }
        // A new click must never apply the command to an earlier object's mask.
        if !protecting {
            let empty = ImageEditMask(width: session.mask.width, height: session.mask.height)
            session.changeSelection(empty, point: point, automaticProtection: empty)
        }
        session.selecting = true; session.error = nil
        let revision = session.revision, image = session.current.image
        let privacy = privacyRevision
        Task { @MainActor in
            defer { session.selecting = false }
            do {
                let lease = try AppOperationGate.shared.beginOperation()
                defer { lease.finish() }
                let (selected, modelReleased) = try await Task.detached(priority: .userInitiated) {
                    // Source verification and model lookup stay off the UI
                    // thread. Missing/offline optional weights use Vision.
                    let modelDirectory = try? ModelsLibrary.componentURL(.sam21Tiny)
                    let proposal = try ImageObjectSelection.proposal(image: image, point: point,
                        wholeObject: wholeObject, modelDirectory: modelDirectory)
                    return (proposal, modelDirectory.map { !ImagePromptedSegmentation.shared.isReady(directory: $0) } ?? false)
                }.value
                // An installed model that an unload released is prepared again for the next click,
                // once per release and editor session, and never while a preparation runs.
                if modelReleased, imageObjectPreparationID == nil, imageObjectRepreparedSession != session.id {
                    imageObjectRepreparedSession = session.id
                    prepareImageObjectSelection()
                }
                guard imageEditor?.id == session.id, session.revision == revision,
                      session.current.image === image, privacyRevision == privacy,
                      !GenerationPrivacy.isDeleting else { return }
                if let selected {
                    if protecting {
                        // Protect even the uncertain fringe; feathering the edit must
                        // never blend generated pixels back into a protected object.
                        session.protectSelection(selected.mask, at: point)
                    } else {
                        session.applyObjectProposal(mask: selected.mask,
                            automaticProtection: selected.automaticProtection, point: point,
                            wholeObject: wholeObject)
                    }
                }
                else {
                    session.setLocalizedError(protecting
                        ? L10n.message("Object not found. Use Subtract selection to exclude it from the highlighted area before previewing.")
                        : L10n.message("Object not found. Paint over it with Brush or drag an Area around it."))
                }
            } catch {
                guard imageEditor?.id == session.id, session.revision == revision,
                      session.current.image === image, privacyRevision == privacy,
                      !GenerationPrivacy.isDeleting else { return }
                session.setLocalizedError(L10n.errorMessage(error))
            }
        }
    }

    /// Preview asks for a fresh answer, folded into any check still pending, and waits for it off
    /// the main actor: the model store can be locked for minutes while Models verifies a source.
    /// Stop or closing the editor while it waits starts nothing.
    func generateImageEdit() {
        guard let session = imageEditor, !session.locked, !session.masksPending, !session.startWaitsForModelCheck,
              !isBusy, !queueRunning, !isDescribing, !GenerationPrivacy.isDeleting else { return }
        session.error = nil
        // A memory limit is decided here and now; there is nothing to wait for.
        if let issue = imageEditMemoryIssue(session) {
            refreshImageEditAvailability()
            session.setLocalizedError(issue)
            return
        }
        // The editor stays locked while it waits, so the edit starts on what was on screen.
        session.startWaitsForModelCheck = true
        refreshImageEditAvailability()
        let id = session.id
        imageEditStartTask = Task { @MainActor [weak self] in
            await self?.imageEditAvailability.settled()
            guard !Task.isCancelled, let self, let session = self.imageEditor, session.id == id,
                  session.startWaitsForModelCheck else { return }
            session.startWaitsForModelCheck = false
            self.imageEditStartTask = nil
            self.startImageEdit()
        }
    }

    private func startImageEdit() {
        guard let session = imageEditor else { return }
        // After a wait other work may have started; say why nothing starts.
        guard !session.locked, !session.masksPending, !isBusy, !queueRunning,
              !isDescribing, !GenerationPrivacy.isDeleting else {
            session.setLocalizedError(L10n.errorMessage(AppOperationGate.AdmissionError.busy))
            return
        }
        if let issue = session.modelAvailabilityIssue {
            session.setLocalizedError(issue)
            return
        }
        // The tier changed after the answer: ask again rather than resolve here.
        guard let checked = imageEditCheckedSelection, checked.session == session.id,
              checked.tier == session.replacementTier else {
            generateImageEdit(); return
        }
        guard !session.mask.isEmpty, !session.effectiveMask.isEmpty else {
            session.setLocalizedError(L10n.errorMessage(ImageEditError.emptyMask)); return
        }
        if session.mode == .remove,
           session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           session.removalNamingRevision != session.revision {
            let revision = session.revision
            generationEpoch += 1
            let namingEpoch = generationEpoch
            session.busy = true; session.stopRequested = false
            let owner = beginEditorOperation()
            session.setLocalizedPhase("Preparing local edit…")
            imageEditTask = Task { @MainActor in
                await refreshImageEditRemovalName()
                session.busy = false
                imageEditTask = nil
                guard generationEpoch == namingEpoch else {
                    if editorOperationID == owner { editorOperationID = nil }
                    return
                }
                // Continue the editor transaction before offering the armed queue.
                guard editorOperationID == owner else { return }
                editorOperationID = nil; isBusy = false
                guard !session.stopRequested, imageEditor?.id == session.id,
                      session.revision == revision, session.removalNamingRevision == revision,
                      !GenerationPrivacy.isDeleting else { restartArmedQueueIfReady(); return }
                startImageEdit()
                restartArmedQueueIfReady()
            }
            return
        }
        session.resetRenderDiagnostics()
        let rawInstruction = session.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedInstruction = session.mode == .remove && rawInstruction.isEmpty
            ? session.suggestedRemovalObject.map { "the " + $0 } ?? rawInstruction : rawInstruction
        let operation = ImageEditOperation(rawValue: session.mode.rawValue) ?? .modify
        let crop: ImageEditCrop
        let instructionMask: ImageEditMask
        do {
            crop = try ImageEditCrop.instructionContext(mask: session.generationMask,
                maximumArea: ImageEditModelPolicy.maximumArea(for: session.replacementTier, installedLimit: maxGenArea),
                operation: operation)
            instructionMask = try session.mask.cropped(to: crop)
        } catch { session.setLocalizedError(L10n.errorMessage(error)); return }
        var instruction = resolvedInstruction
        guard !session.mode.requiresPrompt || !instruction.isEmpty else {
            session.setLocalizedError("Describe the change inside the selection."); return
        }
        if session.mode == .remove {
            instruction = ImageEditVariantPolicy.removalInstruction(request: instruction, mask: instructionMask)
        } else if session.mode == .recolor {
            let surfaceRequest = session.recolorSurface == .hair ? "hair. " + instruction : instruction
            instruction = ImageEditVariantPolicy.recolorInstruction(target: session.recolorTarget,
                request: surfaceRequest, mask: instructionMask)
        } else if session.mode == .replace {
            instruction = ImageEditVariantPolicy.replacementInstruction(request: instruction, mask: instructionMask)
        } else if session.mode == .modify {
            instruction = ImageEditVariantPolicy.materialInstruction(request: instruction, mask: instructionMask)
        }
        let mode = session.mode, source = session.current, point = session.point
        let selectionMask = session.generationMask, edgeSoftness = session.edgeSoftness
        let userSelection = session.mask, protection = session.selectionProtection
        let hairMatte = mode == .recolor && session.recolorSurface == .hair ? session.effectiveMask : nil
        let personMatte = session.personMatte
        let sourceTier = session.sourceTier
        if mode == .add {
            instruction = ImageEditAddition.instruction(rawInstruction, mask: selectionMask, crop: crop)
        }
        let editTier = session.replacementTier, editQuality = session.replacementQuality
        let seed = session.editSeed
        // Native instruction editing uses untouched selection context without a
        // model mask. Small selections retain native detail in a focused crop;
        // larger selections use a bounded aspect-fit canvas.
        let recolorTarget = session.mode == .recolor ? session.recolorTarget : nil
        let renderSize = crop.renderSize(maxArea: ImageEditModelPolicy.maximumArea(for: editTier, installedLimit: maxGenArea))
        let editRequest = GenerationRequest(prompt: instruction, tier: editTier, quant: editTier.quantConfig(for: editQuality),
            width: renderSize.width, height: renderSize.height,
            steps: session.editSteps, guidance: editTier.defaultGuidance, seed: seed,
            upsamplePrompt: false, quality: editQuality.rawValue, modelSelection: checked.selection)
        session.busy = true; session.stopRequested = false; session.error = nil
        session.setLocalizedPhase("Preparing local edit…"); session.progress = nil
        let owner = beginEditorOperation()
        renderPhase = session.phase; currentStep = 0; progress = 0
        renderSteps = editRequest.steps
        // Ordinary generation's timer cannot estimate an edit (or its retries,
        // decoding and verification). Show measured steps without a false ETA.
        genStart = nil; etaSeconds = nil; lastTickAt = nil; lastStepSeconds = nil
        session.verificationIssue = nil
        let automaticRetries = session.automaticRetries
        let plannedAttempts = automaticRetries && (mode == .replace || mode == .remove) ? 3 : 1
        generationEpoch += 1; idleUnloadTask?.cancel(); idleUnloadTask = nil
        imageEditTask = Task { @MainActor in
            let start = Date()
            defer {
                generationEpoch += 1 // retire callbacks even on cancellation or failure
                imageEditTask = nil
                session.busy = false; session.progress = nil
                finishEditorOperation(owner)
                scheduleIdleUnload()
            }
            do {
                let lease = try AppOperationGate.shared.beginOperation()
                defer { lease.finish() }
                let verifiesInstruction = ImageEditInstructionVerificationPolicy.requiresVerification(operation: operation)
                var attempt = ImageEditInstructionAttempt.initial
                while true {
                    guard !session.stopRequested, imageEditor?.id == session.id,
                          !GenerationPrivacy.isDeleting else { throw CancellationError() }
                    let maskedFallback = attempt == .maskedFallback
                    let maximumArea = ImageEditModelPolicy.maximumArea(for: editTier, installedLimit: maxGenArea,
                        maskedGeneration: maskedFallback)
                    let actualGenerationMask: ImageEditMask
                    if maskedFallback {
                        let softness = edgeSoftness.isFinite ? Int(min(32, max(0, edgeSoftness))) : 12
                        actualGenerationMask = mode == .remove
                            ? userSelection.removalRegion(softness: softness, protection: protection)
                            : userSelection.replacementInstructionRegion(softness: softness, protection: protection)
                    } else { actualGenerationMask = selectionMask }
                    if attempt == .retry { session.setLocalizedPhase("Retrying the complete object edit…") }
                    if maskedFallback { session.setLocalizedPhase("Trying a masked object edit…") }
                    let prepared = try await Task.detached(priority: .userInitiated) {
                        try ImageEditPreparedContext(source: source.raster, generationMask: actualGenerationMask,
                            operation: operation,
                            maximumArea: maximumArea, maskedFallback: maskedFallback)
                    }.value
                    let actualSeed = ImageEditInstructionVerificationPolicy.seed(for: attempt, initialSeed: seed)
                    var actualRequest = editRequest
                    actualRequest.width = prepared.renderWidth; actualRequest.height = prepared.renderHeight
                    actualRequest.seed = actualSeed
                    if maskedFallback {
                        let instructionMask = try userSelection.cropped(to: prepared.crop)
                        if mode == .remove {
                            actualRequest.prompt = ImageEditVariantPolicy.removalInstruction(
                                request: resolvedInstruction, mask: instructionMask)
                        } else {
                            actualRequest.prompt = ImageEditVariantPolicy.replacementInstruction(
                                request: rawInstruction, mask: instructionMask)
                        }
                    }
                    if attempt != .initial {
                        actualRequest.prompt = ImageEditInstructionVerificationPolicy.strongerInstruction(
                            operation: operation, request: actualRequest.prompt)
                    }
                    let localSource = try prepared.reference.image()
                    guard !session.stopRequested, imageEditor?.id == session.id,
                          !GenerationPrivacy.isDeleting else { throw CancellationError() }
                    let maskImage = try prepared.denoisingMask?.image()
                    let options = maskedFallback ? Flux2Inpaint.Options(sourceAsReference: true, strength: 1) : nil
                    renderSteps = actualRequest.steps
                    currentStep = 0; etaSeconds = nil
                    lastTickAt = nil; lastStepSeconds = nil
                    session.progress = progress
                    let diagnosticRoute: ImageEditSession.RenderRoute = maskedFallback ? .maskedFallback : .instruction
                    let diagnosticAttempt = attempt == .initial ? 1 : attempt == .retry ? 2 : 3
                    session.beginRenderAttempt(route: diagnosticRoute, attempt: diagnosticAttempt,
                        measuredMaximumArea: maximumArea)
                    let attemptEpoch = generationEpoch
                    let onStep: @Sendable (Int, Int) -> Void = { current, total in
                        Task { @MainActor in
                            guard self.imageEditor?.id == session.id, session.busy, !session.stopRequested,
                                  !GenerationPrivacy.isDeleting, self.generationEpoch == attemptEpoch else { return }
                            guard total > 0, current > self.currentStep else { return }
                            let previousProgress = self.progress
                            self.updateProgress(current: current, total: total)
                            self.progress = max(previousProgress,
                                (Double(diagnosticAttempt - 1) + min(1, Double(current) / Double(total))) / Double(plannedAttempts))
                            // Only intervals between this attempt's own steps supply pace.
                            self.etaSeconds = self.lastStepSeconds.map {
                                $0 * Double(max(0, total - current) + (plannedAttempts - diagnosticAttempt) * total)
                            }
                            session.setLocalizedPhase(L10n.message("Attempt \(diagnosticAttempt) of \(plannedAttempts) · step \(current) / \(total)"))
                            session.progress = self.progress
                        }
                    }
                    let output = try await engine.generate(actualRequest, hfToken: imageEditToken(actualRequest.tier),
                        referenceImages: [localSource], isLocalEdit: true,
                        editMask: maskImage, editOptions: options, onDownload: { _, _ in }, onStep: onStep)
                    guard generationEpoch == attemptEpoch, !session.stopRequested,
                          imageEditor?.id == session.id, !GenerationPrivacy.isDeleting else { throw CancellationError() }
                    session.recordRenderDiagnostics(width: output.image.width, height: output.image.height,
                        route: diagnosticRoute, attempt: diagnosticAttempt, measuredMaximumArea: maximumArea)
                    generationEpoch += 1 // a previous attempt cannot overwrite retry/finalizing
                    let actualDenoisingSteps = renderSteps
                    session.setLocalizedPhase("Preserving the surrounding image…"); session.progress = progress; etaSeconds = nil
                    let (raster, compositedMask, boundaryRisk, verification) = try await Task.detached(priority: .userInitiated) {
                        () throws -> (ImageEditRaster, ImageEditMask, Bool, ImageEditInstructionVerificationResult?) in
                        let candidate = try prepared.fullFrameCandidate(output.image, source: source.raster)
                        let check = verifiesInstruction ? try source.raster.instructionVerification(candidate: candidate,
                            selection: userSelection, protection: protection, operation: operation) : nil
                        let composite = try source.raster.instructionComposite(candidate,
                            selection: userSelection, protection: protection, operation: operation,
                            softness: edgeSoftness.isFinite ? Int(min(32, max(0, edgeSoftness))) : 12,
                            recolorMatte: hairMatte, personMatte: personMatte,
                            restrictToSourceObject: mode == .modify || (mode == .recolor && hairMatte == nil))
                        let finalCheck = verifiesInstruction ? try source.raster.instructionVerification(
                            candidate: composite.raster.image(), selection: userSelection,
                            protection: protection, operation: operation) : nil
                        // Every preview preserves source pixels outside blend support,
                        // including results the user may explicitly save unverified.
                        let result = check?.accepted == false ? check
                            : finalCheck?.issue == .passed && check?.issue == .retainedObjectStructure ? check : finalCheck
                        return (composite.raster, composite.mask, composite.boundaryRisk, result)
                    }.value
                    guard !session.stopRequested, imageEditor?.id == session.id,
                          !GenerationPrivacy.isDeleting else { throw CancellationError() }
                    session.verificationIssue = verification?.issue
                    session.verificationNearlyUnchanged = verification?.metrics.isNearlyUnchanged
                    if automaticRetries, let verification,
                       let next = ImageEditInstructionVerificationPolicy.next(after: attempt, verification: verification) {
                        attempt = next
                        continue
                    }
                    let unresolved = verification?.accepted == false
                    let sourceHash = try FileDigest.pixels(source.image)
                    guard var replay = output.replay else { throw ImageEditError.missingGenerationDetails }
                    replay.rawPrompt = rawInstruction
                    let methodBase = maskedFallback ? "masked-fallback-instruction-alpha-v6"
                        : "instruction-generation-alpha-v6"
                    let method = personMatte != nil && (mode == .recolor || mode == .modify || mode == .replace)
                        ? methodBase + "-person-v1" : methodBase
                    replay.localEdit = LocalImageEditReceipt(method: method,
                        sourcePixelSHA256: sourceHash,
                        maskSHA256: SHA256.hash(data: Data(compositedMask.values)).map { String(format: "%02x", $0) }.joined(),
                        parentGenerationID: source.generationID, pointX: point.map { Double($0.x) }, pointY: point.map { Double($0.y) },
                        colorRGB: recolorTarget.map { [$0.red, $0.green, $0.blue] },
                        crop: [prepared.crop.x, prepared.crop.y, prepared.crop.width, prepared.crop.height],
                        renderWidth: actualRequest.width, renderHeight: actualRequest.height,
                        edgeSoftness: edgeSoftness, editMode: mode.rawValue,
                        generationMaskSHA256: prepared.denoisingMask.map {
                            SHA256.hash(data: Data($0.values)).map { String(format: "%02x", $0) }.joined()
                        },
                        editStrength: 1, editSeed: actualSeed, editModelTier: editTier.rawValue,
                        sourceModelTier: sourceTier?.rawValue,
                        referenceConditioning: maskedFallback ? (mode == .remove ? "smooth-prefill" : "source")
                            : (prepared.crop.width == source.raster.width && prepared.crop.height == source.raster.height
                                ? "original-full-image" : "original-selection-context"),
                        selectionBounds: compositedMask.pixelBounds,
                        verificationIssue: verification?.issue.rawValue)
                    var savedRequest = actualRequest
                    savedRequest.width = raster.width; savedRequest.height = raster.height
                    savedRequest.steps = actualDenoisingSteps
                    // The result overlay must show the exact support used to write
                    // the candidate, including any bounded continuation growth.
                    session.effectiveMask = compositedMask
                    session.maskImage = try compositedMask.displayImage()
                    session.candidate = ImageEditSession.Candidate(raster: raster, image: try raster.image(),
                        request: savedRequest, seed: actualSeed, runtime: output.modelRuntime,
                        replay: replay, duration: Date().timeIntervalSince(start), boundaryRisk: boundaryRisk,
                        instructionFailure: unresolved)
                    progress = 1; session.progress = 1
                    break
                }
                session.compare = false
            } catch is CancellationError {
                session.setLocalizedPhase("Stopped.")
                // The engine has settled and drained its GPU work before returning.
                // Preserve the selection, source pixels and accepted history.
            } catch { session.setLocalizedError(L10n.errorMessage(error)) }
            await syncModelState()
        }
    }

    /// Keep the editor locked until the task actually returns from its safe step.
    /// Setting a discard flag alone cannot interrupt an in-flight denoising loop.
    var canCancelImageEdit: Bool { imageEditor?.busy == true && imageEditTask != nil }

    func cancelImageEdit() {
        if let session = imageEditor, session.startWaitsForModelCheck {
            session.startWaitsForModelCheck = false
            imageEditStartTask?.cancel(); imageEditStartTask = nil
            return
        }
        guard let session = imageEditor, session.busy, let imageEditTask,
              !session.stopRequested else { return }
        session.stopRequested = true
        session.setLocalizedPhase("Stopping at the next safe step…")
        renderPhase = session.phase
        etaSeconds = nil
        imageEditTask.cancel()
        cancelImageEditNaming()
    }

    private func cancelImageEditNaming() {
        imageEditNamingTask?.worker.cancel()
        imageEditNamingTask?.cancellation.cancel()
        imageEditNamingTask = nil
    }
    /// Apple Vision runs locally on the selected crop; stale results never name
    /// a newer selection, and a typed description always takes precedence.
    func refreshImageEditRemovalName() async {
        guard let session = imageEditor, session.mode == .remove,
              session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !session.mask.isEmpty, session.removalNamingRevision != session.revision,
              !GenerationPrivacy.isDeleting else { cancelImageEditNaming(); return }
        let revision = session.revision
        if let active = imageEditNamingTask,
           active.sessionID != session.id || active.revision != revision { cancelImageEditNaming() }
        if imageEditNamingTask == nil {
            let source = session.current.raster, mask = session.mask, identify = imageEditObjectName
            let lease: AppOperationGate.Lease
            do { lease = try AppOperationGate.shared.beginOperation() }
            catch { session.setLocalizedError(L10n.errorMessage(error)); return }
            let cancellation = ImageEditObjectNaming.Cancellation()
            let worker = Task.detached(priority: .userInitiated) {
                defer { lease.finish() }
                guard !Task.isCancelled else { return nil as String? }
                return ImageEditObjectNaming.cancellationContext.withValue(cancellation) {
                    try? identify(source, mask)
                }
            }
            imageEditNamingTask = (UUID(), session.id, revision, worker, cancellation)
        }
        guard let active = imageEditNamingTask else { return }
        let name = await withTaskCancellationHandler {
            await active.worker.value
        } onCancel: { active.worker.cancel(); active.cancellation.cancel() }
        if imageEditNamingTask?.id == active.id { imageEditNamingTask = nil }
        guard !Task.isCancelled, !active.worker.isCancelled, imageEditor?.id == session.id,
              session.revision == revision, session.mode == .remove,
              session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !GenerationPrivacy.isDeleting else { return }
        session.removalObjectName = name
        session.removalNamingRevision = revision
    }

    /// Refresh on opening/model/mode changes, not while drawing each brush pixel.
    /// Generation rechecks this boundary in case a connected model went offline.
    /// Memory limits need no disk access, so they answer at once.
    private func imageEditMemoryIssue(_ session: ImageEditSession) -> L10n.Message? {
        if session.editModelBlocked || (session.replacementTier == .klein9B &&
            !ImageEditModelPolicy.canEditNineB(installedGB: ramGB)) {
            return L10n.message("Klein 9B editing requires a verified path and at least 32 GB of memory. Choose Klein 4B explicitly to continue.")
        }
        guard ImageEditModelPolicy.maximumArea(for: session.replacementTier,
            installedLimit: maxGenArea, installedGB: ramGB) >= 512 * 512 else {
            return L10n.message("Klein 4B editing requires at least 24 GB of memory.")
        }
        return nil
    }

    /// "Checking…" shows only for a check that takes noticeably long, and never under a memory
    /// limit that no check will change.
    var imageEditCheckingVisible: Bool {
        guard imageEditCheckSlow, let session = imageEditor else { return false }
        return imageEditMemoryIssue(session) == nil
    }

    /// For opening, focus, Models changes and Preview: the model parts are checked off the main
    /// actor and only the answer is published, to the session that asked. Until then the editor
    /// keeps its previous answer; a new session keeps Preview disabled until its first answer.
    func refreshImageEditAvailability() {
        guard let session = imageEditor else { return }
        if let issue = imageEditMemoryIssue(session) {
            imageEditAvailability.supersede()
            session.modelAvailabilityIssue = issue
            session.canFindModelFolder = false
            imageEditMissingModelPart = nil
            imageEditCheckedSelection = nil
            session.modelAvailabilityChecked = true
            return
        }
        imageEditAvailability.onSettled = { [weak self] in
            self?.imageEditCheckPending = false; self?.imageEditCheckSlow = false
            self?.imageEditCheckSlowTask?.cancel(); self?.imageEditCheckSlowTask = nil
        }
        imageEditCheckPending = true
        if imageEditCheckSlowTask == nil && !imageEditCheckSlow {
            imageEditCheckSlowTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self, self.imageEditCheckPending else { return }
                self.imageEditCheckSlow = true
                self.imageEditCheckSlowTask = nil
            }
        }
        imageEditAvailability.request { [weak self] in
            guard let self, let session = self.imageEditor else { return nil }
            // The opening check starts from the default tier and may fall back. Later checks, a
            // picker choice, a running edit, a waiting Preview or a preview on screen check the
            // tier on screen, so the picker never moves under the user.
            let automatic = session.followsDefaultTier
            let id = session.id, tier = automatic ? session.defaultTier : session.replacementTier
            let quality = ImageEditSession.editQuality(for: tier)
            let fallback = automatic ? session.fallbackTier.map { ($0, ImageEditSession.editQuality(for: $0)) } : nil
            let select = self.imageEditModelSelection
            return .init(work: {
                let answer = Result { try select(tier, quality) }
                if case .failure = answer, case let (fallbackTier, fallbackQuality)? = fallback,
                   case .success(let selection) = Result(catching: { try select(fallbackTier, fallbackQuality) }) {
                    return (fallbackTier, .success(selection))
                }
                return (tier, answer)
            }, publish: { [weak self] answer in
                guard let self, let session = self.imageEditor, session.id == id else { return }
                if answer.tier != session.replacementTier {
                    // Only the automatic default moves. A choice or an edit that came meanwhile asks
                    // again for the tier on screen, so the editor still gets its answer.
                    guard session.followsDefaultTier else { self.refreshImageEditAvailability(); return }
                    session.replacementTier = answer.tier
                }
                switch answer.result {
                case .success(let selection):
                    if let issue = session.modelAvailabilityIssue, session.error == L10n.tr(issue) { session.error = nil }
                    session.modelAvailabilityIssue = nil
                    session.canFindModelFolder = false
                    self.imageEditMissingModelPart = nil
                    self.imageEditCheckedSelection = (id, answer.tier, selection)
                case .failure(let error):
                    session.modelAvailabilityIssue = L10n.errorMessage(error)
                    session.canFindModelFolder = true
                    self.imageEditMissingModelPart = (error as? ModelPartUnavailableError)?.download
                    self.imageEditCheckedSelection = nil
                }
                session.modelAvailabilityChecked = true
            })
        }
    }

    /// Saving an edit waits for Generate, the queue and a Gallery deletion. Save & continue is
    /// disabled on this same condition, so a click is never ignored without a sign.
    var imageEditSaveBlocked: Bool { isBusy || queueRunning || GenerationPrivacy.isDeleting }

    func acceptImageEdit(allowUnverified: Bool = false) {
        guard let session = imageEditor, let candidate = session.candidate,
              !candidate.instructionFailure || allowUnverified,
              candidate.replay.localEdit != nil,
              !session.busy, !imageEditSaveBlocked else { return }
        var replay = candidate.replay
        if candidate.instructionFailure { replay.localEdit?.savedUnverified = true }
        session.error = nil
        session.busy = true; session.setLocalizedPhase("Saving…")
        let owner = beginEditorOperation()
        Task { @MainActor in
            defer { session.busy = false; finishEditorOperation(owner) }
            do {
                let lease = try AppOperationGate.shared.beginOperation()
                defer { lease.finish() }
                let saved = try await store.saveWithReceipt(image: candidate.image, request: candidate.request,
                    seed: candidate.seed, duration: candidate.duration, modelRuntime: candidate.runtime, replay: replay)
                if !saved.receipt.isEmpty {
                    forgetGenerations([], receipt: saved.receipt)
                    onGenerationsDeleted?([], saved.receipt)
                }
                savedImageCount += 1
                // The edit lives in its window: the Generate canvas keeps its own render, and the
                // editor marks the new version as saved to the Gallery.
                guard imageEditor?.id == session.id else { return }
                session.accept(saved.generation, allowUnverified: allowUnverified)
            } catch { session.setLocalizedError("Could not save the edit: \(L10n.error(error))") }
        }
    }

    // NB: no "Step N/M" status here — the visible status line is for EVENTS (queued /
    // saved / unloaded…); live step progress already renders in the rail, canvas and header.
    private func updateProgress(current: Int, total: Int) {
        guard total > 0 else { return }
        // Denoise is running — retire the stale "Preparing…"/"Image X of Y…" line (the
        // rail, canvas and header carry the live progress from here). NOT when the user
        // just cancelled: "Cancelling…" must stay visible until the frame finishes.
        if current == 1, !cancelledGen { statusMessage = "" }
        renderPhase = nil   // first tick = the load/encode window is over
        currentStep = current
        renderSteps = total   // authoritative total from the engine for THIS render
        progress = Double(current) / Double(total)
        if let start = genStart, current > 0 {
            let perStep = Date().timeIntervalSince(start) / Double(current)
            etaSeconds = perStep * Double(total - current)
        }
        // Telemetry: smoothed tick-to-tick pace (only BETWEEN ticks — the first includes the
        // whole load+encode window and would lie) + running peak of the real app footprint.
        let now = Date()
        if let last = lastTickAt, current > 1 {
            let dt = now.timeIntervalSince(last)
            lastStepSeconds = lastStepSeconds.map { $0 * 0.6 + dt * 0.4 } ?? dt
        }
        lastTickAt = now
        peakFootprintGB = max(peakFootprintGB, TelemetryService.footprintGB())
    }
}

// MARK: - [trigger] placeholder

/// One trigger-placement convention shared by Generate prompts and training validation
/// prompts: a literal `[trigger]` (or `[trigger:1]`) in the text is replaced by the FIRST
/// trigger word, `[trigger:2]` by the second, and so on — numbered in Add-LoRA slot order,
/// counting only adapters that have a trigger. Tokens with no matching trigger are left
/// exactly as typed (the saved recipe must show what the model really received), and when
/// no token is present the caller's existing auto-append/prepend behavior stays the fallback.
/// Not an actor-isolated type on purpose — the trainer calls `resolve` from detached tasks.
enum TriggerPlaceholder {
    /// The token that addresses the `n`-th trigger word (1-based): `[trigger]`, `[trigger:2]`, …
    static func token(_ n: Int) -> String { n <= 1 ? "[trigger]" : "[trigger:\(n)]" }

    /// True when `text` contains any `[trigger]` / `[trigger:N]` token (case-insensitive).
    static func containsToken(_ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Replace every token that has a matching entry in `triggers` (1-based; `[trigger]` = #1).
    /// Pure string substitution — never adds, drops or reorders anything else.
    static func resolve(in prompt: String, triggers: [String]) -> String {
        guard !triggers.isEmpty, containsToken(prompt),
              let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return prompt }
        let ns = prompt as NSString
        let result = NSMutableString(string: prompt)
        // Back-to-front so earlier match ranges stay valid while we splice.
        for match in regex.matches(in: prompt, range: NSRange(location: 0, length: ns.length)).reversed() {
            var n = 1
            if match.range(at: 1).location != NSNotFound {
                guard let parsed = Int(ns.substring(with: match.range(at: 1))) else { continue }
                n = parsed
            }
            guard (1 ... triggers.count).contains(n) else { continue }   // unmatched → left as typed
            result.replaceCharacters(in: match.range, with: triggers[n - 1])
        }
        return result as String
    }

    private static let pattern = #"\[trigger(?::(\d+))?\]"#
}
