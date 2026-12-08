import Foundation

// In-memory collaborators. No production paths/defaults/stores/ML runtime are linked.
enum Quantization: Sendable { case bf16, mlx4bit, mlx6bit }
struct Flux2QuantizationConfig: Sendable { var transformer = Quantization.bf16; var textEncoder = Quantization.mlx4bit }
enum ModelTier: String, Codable, Sendable {
    case klein4B, klein9B
    var defaultQuality: QualityPreset { .standard }
    var defaultSteps: Int { 4 }
    var qualityPresets: [QualityPreset] { [.standard, .better] }
    var shortName: String { rawValue }
    var flux2Model: String { rawValue }
    func quantConfig(for: QualityPreset) -> Flux2QuantizationConfig { .init() }
}
enum QualityPreset: String, Codable, Sendable { case low, standard, medium, better, compact }
enum ImportableComponent: String, Codable, Sendable, Hashable { case transformer9B, transformer4BBF16, transformer4B, qwen8B4bit, qwen8B, qwen4B4bit, qwen4B, vae }
enum ModelRegistry {
    struct TransformerVariant {
        static func variant(for: String, quantization: Quantization) -> Self { .init() }
    }
}
struct LoRAUse: Codable, Hashable, Sendable { let path: String; let name: String; let scale: Float; var sha256: String? = nil }
struct LoRAItem { let tier: ModelTier; let url: URL; let trigger: String; let fileName: String }
struct ModelReference: Codable, Hashable, Sendable { let component: ImportableComponent }
struct ModelBundleSelection: Codable, Hashable, Sendable { var references: [ModelReference] = [] }
struct ModelRuntimeSnapshot: Codable, Hashable, Sendable {}
enum AppPaths { static let images = URL(fileURLWithPath: "/synthetic-images", isDirectory: true) }
enum StoredPath {
    static func displayURL(for name: String, in root: URL) -> URL { root.appendingPathComponent(name) }
}
enum ManagedReferenceStore {
    static func load(_ id: String) throws -> Int {
        guard let image = Int(id) else { throw CocoaError(.fileReadNoSuchFile) }
        return image
    }
    static func url(for id: String) throws -> URL { URL(fileURLWithPath: "/synthetic-managed/\(id).png") }
}
enum FileDigest { static func pixels(_ image: Int) throws -> String { String(image) } }
enum ModelsLibrary {
    nonisolated(unsafe) static var storedQualities: [ModelTier: QualityPreset] = [:]
    nonisolated(unsafe) static var preferencesUnreadable = false
    static func storedQuality(tier: ModelTier) throws -> QualityPreset {
        if preferencesUnreadable { throw CocoaError(.fileLocking) }
        return storedQualities[tier] ?? tier.defaultQuality
    }
    nonisolated(unsafe) static var preparedQualityLookups = 0
    static func preparedQuality(tier: ModelTier, current: QualityPreset) -> QualityPreset {
        preparedQualityLookups += 1
        return tier.qualityPresets.contains(current) ? current : tier.defaultQuality
    }
    static func selection(tier: ModelTier, quality: QualityPreset) throws -> ModelBundleSelection { .init() }
    static func selection(components: [ImportableComponent]) throws -> ModelBundleSelection { .init(references: components.map(ModelReference.init)) }
}
enum L10n {
    typealias Message = String
    static func tr(_ value: String) -> String { value }
    static func message(_ value: String) -> String { value }
    static func errorMessage(_ error: Error) -> String { error.localizedDescription }
}
enum SystemRAM { static let installedGB = 32 }
struct GenerationInputError: Error { let code: Int; let message: String }
/// Engine admission is a pure static method of the engine actor; only it is compiled here.
enum EngineAdmission {
    // PRODUCTION_ADMISSION
}
// This harness isolates character composition. Region runtime admission is exercised separately.
enum RegionGenerationPolicy {
    static func validateOriginalRequest(_ request: GenerationRequest, referenceCount: Int,
        hasEdit: Bool, previewEachStep: Bool, previewEveryStep: Bool, hasCheckpoint: Bool) throws {
        if let composition = request.regionComposition { _ = try composition.effectivePrompts(globalPrompt: request.prompt) }
    }
}
enum AppLog { static func info(_ value: String) {} }
enum GenerationPrivacy { @MainActor static var isDeleting = false }

enum PresetCatalog {
    static func suffix(for ids: Set<String>, ignoringHidden: Bool) -> String { ids.sorted().joined(separator: ", ") }
    static func presets(for category: Int) -> [Chip] {
        (category == 0 ? ["wide", "close"] : category == 1 ? ["studio", "forest"] : ["soft light", "sun", "overcast"]).map { Chip(id:$0) }
    }
    static func category(for id: String) -> Int? { (0...2).first { presets(for:$0).contains { $0.id == id } } }
    struct Chip { let id: String }
}
extension Int { var allowsMultiple: Bool { self == 2 } }
enum PromptPresets { static let conflicts: [String:Set<String>] = ["sun":["overcast"], "overcast":["sun"]] }
enum PromptPresetCategory { static let appendOrder = [0,1,2] }
enum PromptPresetLibrary { static let studios: [Studio] = []; struct Studio { let id: String } }
@MainActor final class CustomPresetStore {
    static let shared = CustomPresetStore()
    func unhide(_ values: [String]) {}
}
enum CustomRecipeStore {
    static func newID() -> String { "fixture-new-card" }
}
extension SceneRecipe { var displayNote: String { note } }

@MainActor final class GenerateHarness {
    var regionEnabled = false
    var regionCompositionDraft: RegionComposition?
    func endRegionEditing() {}
    func restoreRegions(_ composition: RegionComposition?) {
        regionEnabled = composition != nil; regionCompositionDraft = composition
        if let composition { width = composition.canvasWidth; height = composition.canvasHeight }
    }
    func setLocalizedError(_ text: String) { errorMessage = text }
    var prompt = "Synthetic subject"
    var characterSheet: CharacterSheetSettings?
    var tier = ModelTier.klein4B {
        didSet {
            guard tier != oldValue else { return }
            steps = tier.defaultSteps
            if !tier.qualityPresets.contains(quality) { quality = tier.defaultQuality }
            loraSlots = []
        }
    }
    var quality = QualityPreset.standard
    var width = 768, height = 512, steps = 4, ramGB = 32
    var guidance: Float = 1
    var upsamplePrompt = true
    var selectedPresetIDs: Set<String> = []
    var presetSuffix: String { selectedPresetIDs.sorted().joined(separator: ", ") }
    var recipeRevision = UUID()
    var draftIdentity = UUID()
    var promptGenerationIDs: Set<UUID> = []
    var promptSourcePaths: Set<String> = []
    var describedReferencePaths: Set<String> = []
    var restoredGenerationID: UUID?
    var restoredSourcePath: String?
    var seedGenerationID: UUID?
    var restoredEffectivePrompt: String?
    var restoredArchiveGeneration: Generation?
    var lastSavedGeneration: Generation?
    var archiveLoadID: UUID?
    var restoredEditablePrompt: String?
    var restoredCharacterSheet: CharacterSheetSettings?
    var restoredLoRASignature: [String] = []
    var currentLoRASignature: [String] { [] }
    var restoredLoRAHashes: [String:String] = [:]
    var restoredModelSelection: ModelBundleSelection?
    var statusMessage = "", seedText = ""
    func setLocalizedStatus(_ value: String) { statusMessage = L10n.tr(value) }
    var errorMessage: String?
    var isBusy = false, queueRunning = false
    var queueTotal = 0
    var preReferenceSize: (width: Int, height: Int)?
    var maxGenArea: Int { ReferenceSize.maxArea(forInstalledGB: ramGB) }
    var resultImage: Int?
    var currentItemID: UUID?
    var references: [Reference] = []
    var loraSlots: [Slot] = []
    var queue: [Item] = []
    static let maxSteps = 100
    static let aspectChips = [(w: 1, h: 1), (w: 3, h: 2)]
    struct Reference { var image: Int = 0; let url: URL? }
    struct Slot { let item: LoRAItem?; let scale: Float }
    struct Item { let id = UUID(); var request: GenerationRequest; var referenceImages: [Int] = []; var label = ""; var kind = Kind.generation; var formRevision: UUID? }
    typealias QueueItem = Item
    enum Kind { case generation, upscale }
    func clearReferences() { references = []; if let previous = preReferenceSize { width = previous.width; height = previous.height; preReferenceSize = nil } }
    func clearResultState() {}
    func applyRecipe(_ generation: Generation, archiveID: UUID? = nil) async {
        preconditionFailure("Archive loading is not exercised by this character-only fixture")
    }
    func persistPresetSelection() {}
    func selectPreset(_ id: String) { selectedPresetIDs.insert(id) }
    func applyAspect(_ w: Int, _ h: Int) { let size = Self.aspectSize(w,h); let capped = clampedSizeForRAM(size.width,size.height); width = capped.width; height = capped.height }
    func restoreSize(_ w: Int, _ h: Int) -> String? { applyRecipeSize(w, h) }
    func request(prompt: String? = nil, presetIDs: Set<String>? = nil, sheet: CharacterSheetSettings? = nil) -> GenerationRequest {
        buildRequest(seed: 42, promptOverride: prompt, presetIDsOverride: presetIDs, characterSheetOverride: sheet)
    }
    // PRODUCTION_METHODS
}

@MainActor enum AppRuntime {
    static let defaults = FixtureDefaults()
    final class FixtureDefaults {
        var values: [String: Any] = [:]
        func set(_ value: Any, forKey key: String) { values[key] = value }
    }
}
struct CGImage { let width: Int; let height: Int }

/// Production draft transitions and settings observers, with in-memory defaults and model availability.
@MainActor final class RegionRestoreHarness {
    var regionEnabled = false
    var regionDraftAlgorithm = RegionComposition.currentAlgorithm
    var regionBackground = ""
    var regionDrafts: [RegionDescriptor] = []
    var selectedRegionID: UUID?
    var invalidRegionCoordinateIDs: Set<String> = []
    var regionRestoreRevision = UUID()
    private var preRegionSettings: RegionEntrySettings?
    private var isTerminating = false
    var qualityNeedsPreparedCheck = false
    private var lastOrdinaryQuality: [ModelTier: QualityPreset] = [:]
    func useRecipeFallback() { useRecipeFallbackQuality() }
    private var preReferenceSize: (width: Int, height: Int)?
    var restoredModelSelection: ModelBundleSelection?
    var recipeRevision = UUID(), draftIdentity = UUID()
    var batchCount = 1, ramGB = 32
    var isRenderingRegion = false
    var runStopLabel = "Stop"
    var loraSlots: [Int] = []
    static let maxSteps = 50
    static let tierKey = "tier", qualityKey = "quality", draftWidthKey = "width", draftHeightKey = "height"
    static let livePreviewKey = "preview", previewEveryStepKey = "everyStep", upsampleKey = "enhance"
    func refreshRegionAvailability() {}
    func reloadLoRAs() {}
    func syncModelState() async {}
    func attachReference(width: Int, height: Int) { snapSize(toReference: CGImage(width: width, height: height)) }
    func removeReference() { restorePreReferenceSize() }
    func invalidateCoordinate() { invalidRegionCoordinateIDs.insert("synthetic") }
    var hasInvalidCoordinate: Bool { !invalidRegionCoordinateIDs.isEmpty }
    func restore(_ composition: RegionComposition?) { restoreRegions(composition) }
    // PRODUCTION_REGION_DRAFT
}

/// Only the actual editor's pure composition/save methods are extracted. Opening
/// its SwiftUI view would read preview paths and the user's custom-card stores.
@MainActor final class CardEditorHarness {
    let draft: SceneRecipe
    var title: String, studio: String, subject: String, note: String
    var chips: Set<String>
    var tier: ModelTier?
    var pinSteps: Bool, steps: Int
    var aspect: AspectChoice
    var characterSheet: CharacterSheetSettings?

    init(draft: SceneRecipe) {
        self.draft = draft
        title = draft.title; studio = draft.studio; subject = draft.subjectExample; note = draft.note
        chips = Set(draft.chipIDs); tier = draft.tier
        pinSteps = draft.steps != nil; steps = draft.steps ?? 18
        aspect = AspectChoice(draft.aspectW, draft.aspectH); characterSheet = draft.characterSheet
    }
    func fullPool(for category: Int) -> [PresetCatalog.Chip] { PresetCatalog.presets(for: category) }
    var composedPreview: String { previewPrompt }
    var availableAspects: [AspectChoice] { aspectChoices }
    func saved() -> SceneRecipe { build() }
    // PRODUCTION_EDITOR_METHODS
}

@MainActor final class DimensionViewHarness {
    let vm = GenerateHarness()
    var widthText = "", heightText = ""
    var widthDraftBase = 1024, heightDraftBase = 1024
    func sync() { syncDimensionText() }
    func commit() { commitDimensions() }
    // PRODUCTION_DIMENSION_METHODS
}

@main enum CharacterIntegrationChecks {
    @MainActor static func main() throws {
        let vm = GenerateHarness()
        vm.prompt = "Аня, blue coat\nidentity detail"
        vm.selectedPresetIDs = ["soft light"]
        vm.characterSheet = .init(layout: .identityThree)
        let first = vm.request()
        let subject = vm.prompt + ", soft light"
        precondition(first.characterSheetSubject == subject)
        precondition(first.prompt == CharacterSheetPrompt.build(subject: subject, settings: .init(layout: .identityThree)))
        precondition(!first.upsamplePrompt)
        vm.characterSheet = .init(layout: .storyboardNine)
        vm.prompt = "Changed future subject"
        precondition(first.characterSheet?.layout == .identityThree && first.characterSheetSubject == subject, "Queue snapshot followed later form changes")
        let normal = vm.request(prompt: "Plain scene", presetIDs: [])
        precondition(normal.characterSheet == nil && normal.characterSheetSubject == nil && normal.prompt == "Plain scene" && normal.upsamplePrompt,
                     "Regular library override inherited the form's sheet setting")
        let queued = vm.request(prompt: "Recipe character", presetIDs: [], sheet: .init(layout: .turnaroundFive))
        precondition(queued.characterSheet?.layout == .turnaroundFive && queued.characterSheetSubject == "Recipe character")
        precondition(queued.prompt.components(separatedBy: "Character turnaround sheet").count == 2 && !queued.upsamplePrompt)

        vm.queue = [.init(request: first)]
        let itemID = vm.queue[0].id
        vm.updateTask(itemID, prompt: first.prompt, width: 768, height: 512, seed: 43, steps: 8, quality: .better)
        precondition(vm.queue[0].request.characterSheet == first.characterSheet && vm.queue[0].request.characterSheetSubject == subject,
                     "Non-prompt queue edits lost the editable sheet")
        vm.updateTask(itemID, prompt: "Hand-edited literal prompt", width: 768, height: 512, seed: 43, steps: 8, quality: .better)
        precondition(vm.queue[0].request.characterSheet == nil && vm.queue[0].request.characterSheetSubject == nil,
                     "Rewritten literal prompt retained stale structured settings")
        vm.currentItemID = itemID
        vm.updateTask(itemID, prompt: "Forbidden running edit", width: 768, height: 512, seed: 43, steps: 8, quality: .better)
        precondition(vm.queue[0].request.prompt == "Hand-edited literal prompt")

        for crossTier in [false,true] {
            for aspect in [false,true] {
                let fixture = GenerateHarness()
                fixture.steps = 17; fixture.quality = .better
                fixture.references = [.init(url: URL(fileURLWithPath:"/synthetic/ref"))]
                fixture.preReferenceSize = (width:768,height:512)
                fixture.width = 1024; fixture.height = 1024
                let scene = SceneRecipe(id:"fixture-parity",studio:"fixture",title:"Conflict fixture",subjectExample:"subject",chipIDs:["wide","close","studio","forest","sun","overcast"],note:"",badge:.green,featured:false,
                    tier:crossTier ? .klein9B : nil,aspectW:aspect ? 3 : nil,aspectH:aspect ? 2 : nil,seed:42)
                _ = fixture.enqueueScene(scene)
                let queuedScene = fixture.queue.last!.request
                precondition(fixture.references.count == 1 && fixture.tier == .klein4B, "Add to queue changed the form")
                _ = fixture.loadScene(scene)
                let loadedScene = fixture.request()
                precondition(queuedScene.prompt == loadedScene.prompt && queuedScene.steps == loadedScene.steps
                    && queuedScene.quality == loadedScene.quality && queuedScene.width == loadedScene.width
                    && queuedScene.height == loadedScene.height && queuedScene.tier == loadedScene.tier
                    && queuedScene.upsamplePrompt == loadedScene.upsamplePrompt, "Load and Add to queue diverged")
                precondition(fixture.selectedPresetIDs == ["close","forest","overcast"], "ordered conflict policy differs")
            }
        }
        vm.restoredEffectivePrompt = "A trigger phrase without any automatic trigger duplication"
        vm.restoredEditablePrompt = vm.prompt
        vm.selectedPresetIDs = []
        vm.restoredCharacterSheet = vm.characterSheet
        vm.upsamplePrompt = false
        precondition(vm.request().prompt == vm.restoredEffectivePrompt && !vm.request().upsamplePrompt)
        vm.upsamplePrompt = true
        precondition(vm.request().prompt != vm.restoredEffectivePrompt, "Enhance choice ignored after Remix")
        vm.upsamplePrompt = false
        let savedSheet = vm.characterSheet
        vm.characterSheet = .init(layout: .studiesTen)
        precondition(vm.request().prompt != vm.restoredEffectivePrompt, "Changed sheet reused stale effective prompt")
        vm.characterSheet = savedSheet
        vm.prompt += " edited"
        precondition(vm.request().prompt != vm.restoredEffectivePrompt)
        vm.restoredEffectivePrompt = nil; vm.restoredEditablePrompt = nil

        let oldJSON = #"{"id":"fixture-old","studio":"cinema","title":"Old","subjectExample":"Ordinary scene","chipIDs":[],"note":"","badge":"green","featured":false}"#
        let old = try JSONDecoder().decode(SceneRecipe.self, from: Data(oldJSON.utf8))
        precondition(old.characterSheet == nil)
        precondition(vm.loadScene(old) && vm.characterSheet == nil, "Old recipe left sheet mode on")
        vm.characterSheet = .init(layout: .studiesTen)
        vm.prompt = "Complete character, 雨\nsecond line"
        vm.width = 1280; vm.height = 768
        let card = vm.draftCardFromCurrentState()
        precondition(card.aspectW != nil && card.aspectH != nil && abs(Double(card.aspectW!) / Double(card.aspectH!) - 5.0 / 3.0) < 0.0001, "Custom sheet ratio lost in card")
        precondition(card.characterSheet?.layout == .studiesTen && card.subjectExample == vm.prompt)
        let roundtrip = try JSONDecoder().decode(SceneRecipe.self, from: JSONEncoder().encode(card))
        vm.characterSheet = nil
        precondition(vm.loadScene(roundtrip) && vm.characterSheet?.layout == .studiesTen)
        let restored = vm.request()
        precondition(restored.characterSheetSubject == card.subjectExample && restored.prompt == CharacterSheetPrompt.build(subject: card.subjectExample, settings: card.characterSheet!), "Saved card was wrapped twice")

        // Archive cards reuse the exact production queue/editor/draft paths; only image
        // loading and the GPU are replaced by a deterministic integer reference fixture.
        let archiveVM = GenerateHarness()
        let archiveSheet = CharacterSheetSettings(layout: .identityThree)
        let archiveSubject = "Fictional archivist in a blue coat"
        let archiveEffective = CharacterSheetPrompt.build(subject: archiveSubject, settings: archiveSheet)
        let archiveLoRA = LoRAUse(path: "/synthetic-adapter.safetensors", name: "synthetic", scale: 0.5)
        var archived = Generation(prompt: archiveEffective, seed: 90210, modelTier: "klein4B", steps: 7,
            guidance: 1, quality: "standard", width: 896, height: 1184,
            loras: [archiveLoRA], imageFileName: "synthetic-result.png")
        archived.managedReferenceIDs = ["7"]
        archived.characterSheet = archiveSheet; archived.characterSheetSubject = archiveSubject
        archived.replay = GenerationReplay(rawPrompt: archiveEffective, effectivePrompt: archiveEffective,
            enhanceRequested: false, modelSelection: .init(), loras: [archiveLoRA],
            referenceCount: 1, referencePixelHashes: ["7"])
        let archiveCard = SceneRecipe(id: "archive-sheet", studio: "fixture", title: "Archive",
            subjectExample: archiveSubject, chipIDs: [], note: "", badge: .green, featured: false,
            tier: .klein4B, steps: 7, quality: .standard, aspectW: 896, aspectH: 1184, seed: 90210,
            characterSheet: archiveSheet, managedReferenceIDs: ["7"], archivedGeneration: archived)
        precondition(archiveVM.enqueueScene(archiveCard) == 1)
        let exactArchive = archiveVM.queue[0]
        precondition(exactArchive.request.prompt == archiveEffective && exactArchive.request.characterSheetSubject == archiveSubject,
                     "Archived queue sheet was omitted or wrapped twice")
        precondition(exactArchive.request.width == 896 && exactArchive.request.height == 1184
            && exactArchive.request.seed == 90210 && exactArchive.request.steps == 7 && exactArchive.referenceImages == [7],
                     "Archived queue lost exact dimensions/settings/reference pixels")
        let archiveEditor = CardEditorHarness(draft: archiveCard)
        archiveEditor.subject = "Edited archivist"
        archiveEditor.aspect = AspectChoice(3, 4)
        archiveEditor.tier = .klein9B
        let changedArchive = archiveEditor.saved()
        precondition(changedArchive.archivedGeneration == archived && changedArchive.managedReferenceIDs == ["7"],
                     "Card editor lost the archive or managed references")
        _ = archiveVM.enqueueScene(changedArchive)
        let changedRequest = archiveVM.queue.last!.request
        precondition(changedRequest.prompt == CharacterSheetPrompt.build(subject: "Edited archivist", settings: archiveSheet)
            && changedRequest.characterSheetSubject == "Edited archivist" && changedRequest.loras.isEmpty,
                     "Edited archive ignored the subject or retained cross-tier adapters")
        precondition(changedRequest.width == 864 && changedRequest.height == 1152,
                     "Archived aspect edit treated 3:4 as three by four pixels")
        archiveVM.restoredArchiveGeneration = archived
        archiveVM.references = [.init(image: 7, url: URL(fileURLWithPath: "/synthetic-managed/7.png"))]
        archiveVM.characterSheet = archiveSheet; archiveVM.prompt = archiveSubject
        archiveVM.width = 896; archiveVM.height = 1184; archiveVM.seedText = "90210"
        let redrafted = archiveVM.draftCardFromCurrentState()
        precondition(redrafted.archivedGeneration == archived && redrafted.subjectExample == archiveSubject,
                     "Save after Remix lost the reference archive or double-composed the sheet")
        for typed in ["1,234,567", "1 234 567", " 1234567 "] {
            archiveVM.seedText = typed
            precondition(archiveVM.draftCardFromCurrentState().seed == 1_234_567,
                         "Save as card dropped a seed that Generate accepts")
        }
        archiveVM.seedText = "90210"
        var missingArchive = archiveCard
        missingArchive.managedReferenceIDs = ["missing"]
        let beforeMissing = archiveVM.queue.count
        _ = archiveVM.enqueueScene(missingArchive)
        precondition(archiveVM.queue.count == beforeMissing && archiveVM.errorMessage != nil,
                     "A missing archive reference silently queued a different image")
        let composition = RegionComposition(canvasWidth: 1024, canvasHeight: 800,
            regions: [.init(prompt: "A red cube", box: [0, 0, 0.5, 1])])
        let global = "A plain studio"
        var regionArchive = Generation(prompt: global, seed: 99, modelTier: "klein4B", steps: 4,
            guidance: 1, quality: "standard", width: 1024, height: 800, imageFileName: "region.png")
        regionArchive.replay = GenerationReplay(rawPrompt: global,
            effectivePrompt: try composition.effectiveGlobalPrompt(globalPrompt: global), enhanceRequested: false,
            modelSelection: .init(), loras: [], referenceCount: 0, referencePixelHashes: [], regionComposition: composition)
        let regionArchiveCard = SceneRecipe(id: "archive-region", studio: "fixture", title: "Region",
            subjectExample: global, chipIDs: [], note: "", badge: .green, featured: false,
            tier: .klein4B, steps: 4, quality: .standard, aspectW: 1024, aspectH: 800, seed: 99,
            regionComposition: composition, archivedGeneration: regionArchive)
        _ = archiveVM.enqueueScene(regionArchiveCard)
        precondition(archiveVM.queue.last!.request.prompt == global
            && archiveVM.queue.last!.request.regionComposition == composition,
                     "Region archive pre-composed its global prompt or lost its regions")
        // A corrupt or hand-edited card must not pass a zero, negative or huge step count on.
        for (stored, expected) in [(-4, 1), (0, 1), (10_000, GenerateHarness.maxSteps)] {
            var corrupt = Generation(prompt: archiveEffective, seed: 90210, modelTier: "klein4B", steps: stored,
                guidance: 1, quality: "standard", width: 896, height: 1184,
                loras: [archiveLoRA], imageFileName: "synthetic-result.png")
            corrupt.managedReferenceIDs = ["7"]
            corrupt.replay = archived.replay
            let corruptCard = SceneRecipe(id: "archive-corrupt-steps", studio: "fixture", title: "Corrupt",
                subjectExample: archiveSubject, chipIDs: [], note: "", badge: .green, featured: false,
                tier: .klein4B, quality: .standard, aspectW: 896, aspectH: 1184, seed: 90210,
                managedReferenceIDs: ["7"], archivedGeneration: corrupt)
            let before = archiveVM.queue.count
            precondition(archiveVM.enqueueScene(corruptCard) == before + 1
                && archiveVM.queue.last!.request.steps == expected,
                         "Archive quick-add passed an invalid stored step count to the queue")
            var hostile = archiveVM.queue.last!.request
            hostile.steps = stored
            let admitted = try EngineAdmission.admittedRequest(hostile, referenceCount: 1, isLocalEdit: false, hasEditMask: false)
            precondition(admitted.steps == min(50, max(1, stored)), "Engine admission passed an invalid step count to the scheduler")
        }
        // Region on 9B runs on Compact; a privacy reset that turns Region off must not leave it there.
        let regionReset = RegionRestoreHarness()
        regionReset.restore(composition)
        regionReset.quality = .compact
        regionReset.restore(nil)
        precondition(!regionReset.regionEnabled && regionReset.quality == .standard,
                     "Turning Region off through a reset left Klein 9B on the editor-only Compact quality")
        regionReset.tier = .klein4B; regionReset.quality = .compact
        regionReset.restore(nil)
        precondition(regionReset.quality == .compact, "A reset without Region changed the quality")
        try checkRegionDraft(composition, regionArchiveCard: regionArchiveCard)
        print("PASS Archive card integration: exact references/settings, single sheet composition, editable subject/aspect, cross-tier adapters, save-after-Remix, missing-reference refusal and Region global prompt")

        let editorDraft = SceneRecipe(id: "fixture-source-stable-id", studio: "fixture-section", title: "Original title",
            subjectExample: "  One fictional character, blue coat\nconsistent identity  ", chipIDs: ["soft light"],
            note: "Source attribution remains attached", badge: .green, featured: false,
            tier: .klein9B, steps: 4, quality: .better, aspectW: 5, aspectH: 3, seed: 314,
            characterSheet: .init(layout: .identityThree))
        let editor = CardEditorHarness(draft: editorDraft)
        precondition(AspectChoice.all.contains(AspectChoice(5, 3)), "Recommended turnaround ratio is missing")
        precondition(editor.availableAspects.filter { $0 == editor.aspect }.count == 1,
                     "Current standard aspect is missing or duplicated")
        let rawSubject = editorDraft.subjectExample.trimmingCharacters(in: .whitespacesAndNewlines)
        let basePreview = rawSubject + ", soft light"
        for layout in CharacterSheetLayout.allCases {
            editor.characterSheet = .init(layout: layout)
            precondition(editor.composedPreview == CharacterSheetPrompt.build(subject: basePreview, settings: .init(layout: layout)),
                         "Editor preview omitted/doubled the selected layout or applied it before chips")
            let edited = editor.saved()
            precondition(edited.characterSheet?.layout == layout && edited.subjectExample == rawSubject,
                         "Editor saved stale sheet settings or a pre-wrapped subject")
            precondition(edited.id == editorDraft.id && edited.studio == editorDraft.studio && edited.note == editorDraft.note,
                         "Editor lost stable identity/section/source attribution")
            precondition(edited.chipIDs == editorDraft.chipIDs && edited.seed == editorDraft.seed && edited.quality == editorDraft.quality
                         && edited.tier == editorDraft.tier && edited.steps == editorDraft.steps
                         && edited.aspectW == editorDraft.aspectW && edited.aspectH == editorDraft.aspectH,
                         "Changing a sheet layout changed unrelated pinned settings")
            precondition(vm.loadScene(edited))
            precondition(vm.request().prompt == editor.composedPreview, "Saved card render differed from editor preview")
        }
        editor.characterSheet = nil
        precondition(editor.composedPreview == basePreview && editor.saved().characterSheet == nil,
                     "Off failed to remove the layout from both preview and saved recipe")
        precondition(editorDraft.characterSheet?.layout == .identityThree, "Staged editor changes mutated the original draft")
        editor.aspect = AspectChoice(6, 5)
        precondition(!AspectChoice.all.contains(editor.aspect) && editor.availableAspects.last == editor.aspect
                     && editor.availableAspects.filter { $0 == editor.aspect }.count == 1,
                     "Existing custom aspect has no visible picker tag or is duplicated")
        precondition(editor.saved().aspectW == 6 && editor.saved().aspectH == 5,
                     "Offering a custom aspect silently changed the saved ratio")
        editor.aspect = AspectChoice(nil, nil)
        precondition(editor.availableAspects == AspectChoice.all && editor.saved().aspectW == nil && editor.saved().aspectH == nil)
        let typed = GenerateHarness()
        let dimensionView = DimensionViewHarness()
        dimensionView.sync()
        dimensionView.widthText = "1280"; dimensionView.heightText = "1008"
        dimensionView.commit()
        let focusRequest = dimensionView.vm.request()
        precondition(focusRequest.width == 1280 && focusRequest.height == 1008,
                     "capture action ignored a still-focused dimension draft")
        dimensionView.widthText = "bad"; dimensionView.heightText = ""
        dimensionView.commit()
        precondition(dimensionView.widthText == "1280" && dimensionView.heightText == "1008",
                     "capture action did not show the reverted values")
        dimensionView.widthText = "1536"; dimensionView.heightText = "1536"
        dimensionView.vm.width = 1152; dimensionView.vm.height = 864
        dimensionView.commit()
        precondition(dimensionView.vm.width == 1152 && dimensionView.vm.height == 864
                     && dimensionView.widthText == "1152" && dimensionView.heightText == "864",
                     "panel dismissal overwrote a newer external recipe size")
        dimensionView.vm.regionEnabled = true
        dimensionView.heightText = "1008"
        dimensionView.commit()
        precondition(dimensionView.vm.height == 1024, "capture action bypassed Region's /32 rounding")
        typed.width = ReferenceSize.committed("1280", previous: typed.width)
        typed.height = ReferenceSize.committed("1008", previous: typed.height)
        precondition(!typed.aspectIsActive(1, 1) && !typed.aspectIsActive(4, 3), "custom typed size kept a stale aspect highlight")
        precondition(typed.width * typed.height > 1_100_000, "custom size must trigger the existing area warning")
        let typedRequest = typed.request()
        precondition(typedRequest.width == 1280 && typedRequest.height == 1008, "typed size changed in request snapshot")
        typed.queue = [.init(request: typedRequest)]
        let typedID = typed.queue[0].id
        typed.updateTask(typedID, prompt: typedRequest.prompt, width: 1280, height: 1008,
                         seed: 42, steps: 4, quality: .standard)
        precondition(typed.queue[0].request.width == 1280 && typed.queue[0].request.height == 1008,
                     "Queue edit changed a valid typed size")
        typed.updateTask(typedID, prompt: typedRequest.prompt, width: 1000, height: 1000,
                         seed: 42, steps: 4, quality: .standard)
        precondition(typed.queue[0].request.width == 1008 && typed.queue[0].request.height == 1008,
                     "Queue edit did not use nearest /16 validation")
        typed.width = 512; typed.height = 512
        precondition(typed.restoreSize(1280, 1008) == nil && typed.width == 1280 && typed.height == 1008,
                     "Remix lost an exact /16 size")
        precondition(typed.restoreSize(1000, 1000) != nil && typed.width == 1008 && typed.height == 1008,
                     "Remix unnecessarily normalized area instead of rounding sides")
        precondition(typed.aspectIsActive(1, 1), "typed square did not update its aspect highlight")
        precondition(typed.restoreSize(1, Int.max) != nil && typed.width == 512 && typed.height == 1536,
                     "Remix failed to clamp stored sides")
        precondition(typed.restoreSize(0, -1) != nil && typed.width == 512 && typed.height == 1536,
                     "invalid stored dimensions replaced the previous valid size")
        for (w, h, expectedW, expectedH) in [(1, 1, 1024, 1024), (4, 3, 1152, 864),
            (3, 2, 1248, 832), (16, 9, 1312, 736), (3, 4, 864, 1152),
            (2, 3, 832, 1248), (9, 16, 736, 1312)] {
            let preset = GenerateHarness.aspectSize(w, h)
            precondition(preset.width == expectedW && preset.height == expectedH, "existing aspect preset changed")
        }
        typed.ramGB = 8; typed.width = 1280; typed.height = 1008
        let lowRAM = typed.request()
        precondition(lowRAM.width == typed.width && lowRAM.height == typed.height
                     && lowRAM.width * lowRAM.height <= ReferenceSize.lowRAMMaxArea,
                     "low-RAM request did not record its actual capped dimensions")
        typed.regionEnabled = true
        typed.width = 1024; typed.height = 800
        typed.regionCompositionDraft = RegionComposition(canvasWidth: 1024, canvasHeight: 800,
            regions: [.init(prompt: "Synthetic object", box: [0, 0, 1, 1])])
        let regionRequest = typed.request()
        precondition(regionRequest.width % 32 == 0 && regionRequest.height % 32 == 0,
                     "Region request escaped its separate /32 grid")
        print("PASS Typed size integration: exact 1280×1008 form/request/Queue/Remix, nearest /16 rounding, clamps, aspect highlighting, preserved presets, RAM snapshots and Region grid")
        print("PASS Character integration: actual buildRequest/loadScene/draftCard/updateTask and card-editor preview/save with isolated collaborators; single wrapping, overrides, queue snapshots/edits, old recipe absence, all \(CharacterSheetLayout.allCases.count) editor layouts/Off and preserved recipe pins")
    }

    @MainActor static func checkRegionDraft(_ composition: RegionComposition, regionArchiveCard: SceneRecipe) throws {
        let form = RegionRestoreHarness()
        form.width = 1312; form.height = 1032; form.steps = 32; form.quality = .better
        form.upsamplePrompt = true; form.livePreview = true; form.previewEveryStep = true
        form.restoredModelSelection = .init(references: [.init(component: .vae)])
        let selection = form.restoredModelSelection
        let revision = form.recipeRevision, identity = form.draftIdentity
        form.beginRegionEditing()
        precondition(form.regionEnabled && form.regionDrafts.count == 1 && form.steps == 20 && form.quality == .compact)
        precondition(form.regionChipLabel == "Region · On" && form.generateLabel == "Generate with regions")
        precondition(form.recipeRevision != revision && form.draftIdentity != identity)
        form.regionDrafts[0].prompt = " \n"
        form.regionBackground = "\t"
        form.invalidateCoordinate()
        form.setRegionEnabled(false)
        precondition(form.regionDrafts.isEmpty && form.regionBackground.isEmpty && form.selectedRegionID == nil && !form.hasInvalidCoordinate)
        precondition(form.width == 1312 && form.height == 1040 && form.steps == 32 && form.quality == .better)
        precondition(form.restoredModelSelection == selection && form.upsamplePrompt && form.livePreview && form.previewEveryStep)
        precondition(form.regionChipLabel == "Region" && form.generateLabel == "Generate")
        form.batchCount = 3
        form.regionDrafts = [.init(prompt: "\t", box: [0.25, 0.25, 0.75, 0.75])]
        precondition(form.regionChipLabel == "Region" && form.generateLabel == "Generate ×3")
        form.regionDrafts = [.init(prompt: "\t", box: [0.1, 0.1, 0.9, 0.9])]
        precondition(form.regionChipLabel == "Region · Off" && form.generateLabel == "Generate without regions",
                     "A moved area is the user's draft even without text")
        form.regionDrafts = []

        form.beginRegionEditing()
        let capped = (form.width, form.height)
        form.applyRegionCanvasSize(768, 1024)
        form.applyRegionCanvasSize(capped.0, capped.1)
        form.steps = 9; form.steps = 20
        form.livePreview = true
        form.endRegionEditing()
        precondition(!form.regionEnabled && form.regionDrafts.isEmpty)
        precondition(form.width == capped.0 && form.height == capped.1 && form.steps == 20)
        precondition(form.livePreview && !form.previewEveryStep, "An explicit preview change must survive closing Region")

        form.beginRegionEditing()
        form.regionBackground = "Synthetic background"
        let contentRevision = form.recipeRevision
        form.endRegionEditing()
        precondition(form.regionEnabled && form.recipeRevision == contentRevision, "Closing with background content only hides controls")
        form.setRegionEnabled(false)
        precondition(form.regionChipLabel == "Region · Off" && form.generateLabel == "Generate without regions")
        precondition(form.regionBackground == "Synthetic background" && form.regionDrafts.count == 1 && form.quality == .standard)

        let offCard = SceneRecipe(id: "fixture-off-region", studio: "fixture", title: "Ordinary",
            subjectExample: "Synthetic subject", chipIDs: [], note: "", badge: .green, featured: false)
        let loaded = try JSONDecoder().decode(SceneRecipe.self, from: JSONEncoder().encode(offCard))
        form.restore(loaded.regionComposition)
        precondition(!form.regionEnabled && form.regionDrafts.isEmpty && form.regionChipLabel == "Region" && form.generateLabel == "Generate ×3")
        let loadedRegion = try JSONDecoder().decode(SceneRecipe.self, from: JSONEncoder().encode(regionArchiveCard))
        form.restore(loadedRegion.regionComposition)
        form.endRegionEditing()
        precondition(form.regionEnabled && form.regionDrafts == composition.regions && form.regionDraftAlgorithm == composition.algorithm)
        precondition(form.width == composition.canvasWidth && form.height == composition.canvasHeight)

        for attachBeforeRegion in [true, false] {
            let referenceForm = RegionRestoreHarness()
            referenceForm.tier = .klein4B
            referenceForm.width = 1312; referenceForm.height = 1040
            if attachBeforeRegion { referenceForm.attachReference(width: 1232, height: 944) }
            referenceForm.beginRegionEditing()
            if !attachBeforeRegion { referenceForm.attachReference(width: 1232, height: 944) }
            referenceForm.endRegionEditing()
            let snapped = ReferenceSize.snapped(width: 1232, height: 944)!
            precondition(referenceForm.width == snapped.width && referenceForm.height == snapped.height)
            precondition(AppRuntime.defaults.values["width"] as? Int == 1312 && AppRuntime.defaults.values["height"] as? Int == 1040)
            referenceForm.removeReference()
            precondition(referenceForm.width == 1312 && referenceForm.height == 1040)
        }
        let removedInRegion = RegionRestoreHarness()
        removedInRegion.width = 1312; removedInRegion.height = 1040
        removedInRegion.beginRegionEditing()
        removedInRegion.attachReference(width: 1232, height: 944)
        removedInRegion.removeReference()
        removedInRegion.endRegionEditing()
        precondition(removedInRegion.width == 1312 && removedInRegion.height == 1040)
        try checkRegionDraftEdits()
        print("PASS Region draft labels, empty-visit rollback, explicit edits, reference sizing, and saved ordinary and Region cards")
    }

    /// Any edit of the starter draft makes the visit deliberate; only an untouched visit, or one
    /// that leaves no area, is undone.
    @MainActor static func checkRegionDraftEdits() throws {
        typealias Edit = (String, (RegionRestoreHarness) -> Void)
        let edits: [Edit] = [
            ("moved", { $0.regionDrafts[0].box = [0.3, 0.25, 0.8, 0.75] }),
            ("resized", { $0.regionDrafts[0].box = [0.25, 0.25, 0.9, 0.75] }),
            ("added", { $0.regionDrafts.append(.init(prompt: "", box: [0.25, 0.25, 0.75, 0.75])) }),
            ("reordered", {
                $0.regionDrafts.append(.init(prompt: "", box: [0.1, 0.1, 0.4, 0.4]))
                $0.regionDrafts.swapAt(0, 1)
            }),
            ("typed", { $0.regionDrafts[0].prompt = "Synthetic object" }),
            ("background", { $0.regionBackground = "Synthetic background" }),
        ]
        for (name, edit) in edits {
            let form = RegionRestoreHarness()
            form.tier = .klein9B
            form.width = 1312; form.height = 1040; form.steps = 32; form.quality = .better
            form.upsamplePrompt = true; form.livePreview = true
            form.beginRegionEditing()
            precondition(form.regionDraftIsUntouched, "the starter draft is untouched")
            edit(form)
            precondition(!form.regionDraftIsUntouched, "\(name) area left the draft untouched")
            let drafts = form.regionDrafts, background = form.regionBackground
            let capped = (form.width, form.height)
            form.endRegionEditing()
            precondition(form.regionEnabled && form.regionDrafts == drafts && form.regionBackground == background,
                         "closing the controls after a \(name) edit discarded the draft")
            precondition(form.regionChipLabel == "Region · On" && form.generateLabel == "Generate with regions")
            form.setRegionEnabled(false)
            precondition(form.regionDrafts == drafts || (drafts.isEmpty && background.isEmpty),
                         "switching Region off after a \(name) edit discarded the draft")
            precondition(form.width == capped.0 && form.height == capped.1 && form.steps == 20
                         && !form.upsamplePrompt && !form.livePreview,
                         "a deliberate \(name) session rolled back its Region settings")
            if !drafts.isEmpty {
                precondition(form.regionChipLabel == "Region · Off" && form.generateLabel == "Generate without regions",
                             "a \(name) draft lost its off labels")
            } else {
                precondition(form.regionChipLabel == "Region" && form.generateLabel == "Generate")
            }
        }

        // Deleting the only area leaves nothing to generate: closing undoes the visit like an
        // untouched one, and a background typed meanwhile stays in the draft.
        for background in ["", "Synthetic background"] {
            let emptied = RegionRestoreHarness()
            emptied.tier = .klein9B
            emptied.width = 1312; emptied.height = 1040; emptied.steps = 32; emptied.quality = .better
            emptied.upsamplePrompt = true; emptied.livePreview = true
            emptied.beginRegionEditing()
            emptied.regionDrafts.removeAll()
            emptied.regionBackground = background
            precondition(!emptied.regionDraftIsUntouched)
            emptied.endRegionEditing()
            precondition(!emptied.regionEnabled && emptied.regionDrafts.isEmpty && emptied.regionBackground == background,
                         "closing an empty Region draft left Region on or lost the background")
            precondition(emptied.width == 1312 && emptied.height == 1040 && emptied.steps == 32
                         && emptied.quality == .better && emptied.upsamplePrompt && emptied.livePreview,
                         "closing an empty Region draft kept the Region settings")
            precondition(background.isEmpty
                         ? emptied.regionChipLabel == "Region" && emptied.generateLabel == "Generate"
                         : emptied.regionChipLabel == "Region · Off" && emptied.generateLabel == "Generate without regions")
        }

        // The panel's own switch creates the starter area before Region turns on.
        let panel = RegionRestoreHarness()
        panel.width = 1312; panel.height = 1040; panel.steps = 32
        panel.regionDrafts = [.init(prompt: "", box: [0.25, 0.25, 0.75, 0.75])]
        panel.setRegionEnabled(true)
        panel.endRegionEditing()
        precondition(!panel.regionEnabled && panel.regionDrafts.isEmpty && panel.steps == 32
                     && panel.width == 1312 && panel.height == 1040, "the panel switch starter was not undone")

        // Leaving Generate or quitting with an untouched visit puts the persisted settings back.
        let quit = RegionRestoreHarness()
        quit.tier = .klein9B
        quit.width = 1312; quit.height = 1040; quit.quality = .better
        quit.upsamplePrompt = true; quit.livePreview = true; quit.previewEveryStep = true
        quit.beginRegionEditing()
        precondition(AppRuntime.defaults.values["quality"] as? String == QualityPreset.compact.rawValue
                     && AppRuntime.defaults.values["enhance"] as? Bool == false)
        quit.endRegionEditingForTermination()
        precondition(!quit.regionEnabled && quit.quality == .better)
        precondition(AppRuntime.defaults.values["width"] as? Int == 1312 && AppRuntime.defaults.values["height"] as? Int == 1040
                     && AppRuntime.defaults.values["quality"] as? String == QualityPreset.better.rawValue
                     && AppRuntime.defaults.values["enhance"] as? Bool == true
                     && AppRuntime.defaults.values["preview"] as? Bool == true
                     && AppRuntime.defaults.values["everyStep"] as? Bool == true,
                     "an untouched visit left Region settings in the persisted draft")
        quit.endRegionEditing()
        precondition(!quit.regionEnabled && quit.quality == .better, "a second exit changed the restored settings")

        try checkStoredQualityRung()
    }

    /// Leaving Region (or switching tier) picks the rung Models keeps for the tier from its
    /// preferences, never by asking the model store on the main actor; at Quit that rung is what
    /// the next launch reads, never Compact and never a silent fall to the default.
    @MainActor static func checkStoredQualityRung() throws {
        ModelsLibrary.storedQualities = [.klein9B: .better]   // stands in for the user's prepared Best
        let lookups = ModelsLibrary.preparedQualityLookups
        func persisted() -> String? { AppRuntime.defaults.values["quality"] as? String }

        let fourB = RegionRestoreHarness()
        fourB.tier = .klein4B; fourB.quality = .medium
        fourB.beginRegionEditing()
        fourB.endRegionEditingForTermination()
        precondition(fourB.quality == .medium && persisted() == QualityPreset.medium.rawValue, "Quit changed a 4B rung")

        let kept = RegionRestoreHarness()
        kept.tier = .klein9B; kept.quality = .standard
        kept.beginRegionEditing()
        kept.endRegionEditingForTermination()
        precondition(kept.quality == .standard && persisted() == QualityPreset.standard.rawValue,
                     "Quit did not restore the 9B entry rung")

        let dropped = RegionRestoreHarness()
        dropped.tier = .klein4B; dropped.quality = .medium
        dropped.width = 1312; dropped.height = 1040; dropped.upsamplePrompt = true
        dropped.beginRegionEditing()
        dropped.tier = .klein9B   // inside the visit: the entry rung no longer applies, Compact is set
        precondition(dropped.quality == .compact)
        dropped.endRegionEditingForTermination()
        precondition(!dropped.regionEnabled && dropped.quality == .better && persisted() == QualityPreset.better.rawValue
                     && !dropped.qualityNeedsPreparedCheck
                     && AppRuntime.defaults.values["width"] as? Int == 1312 && AppRuntime.defaults.values["height"] as? Int == 1040
                     && AppRuntime.defaults.values["enhance"] as? Bool == true,
                     "Quit persisted Compact or the default instead of the stored 9B rung")

        let emptied = RegionRestoreHarness()
        emptied.tier = .klein9B; emptied.quality = .compact
        emptied.restore(RegionComposition(canvasWidth: 1024, canvasHeight: 800,
            regions: [.init(prompt: "Synthetic object", box: [0, 0, 1, 1])]))
        emptied.regionDrafts.removeAll()
        emptied.endRegionEditingForTermination()
        precondition(!emptied.regionEnabled && emptied.quality == .better && persisted() == QualityPreset.better.rawValue,
                     "an emptied restored composition persisted Compact at Quit")

        // The remembered rung follows every ordinary rung of the tier, also one a tier switch kept
        // without assigning it, and the rung right before a Region card set Compact.
        let before = RegionRestoreHarness()
        before.tier = .klein9B; before.quality = .standard
        before.tier = .klein4B; before.quality = .better
        before.tier = .klein9B   // Better is offered on both: kept, no assignment
        before.restore(RegionComposition(canvasWidth: 1024, canvasHeight: 800,
            regions: [.init(prompt: "Synthetic object", box: [0, 0, 1, 1])]))
        before.quality = .compact   // as a Klein 9B Region card sets it
        before.regionDrafts.removeAll()
        ModelsLibrary.preferencesUnreadable = true
        before.endRegionEditingForTermination()
        ModelsLibrary.preferencesUnreadable = false
        precondition(before.quality == .better, "a stale remembered rung was saved at Quit")

        // A recipe without a usable rung is not a pin: the model-state check may still correct it.
        let fallback = RegionRestoreHarness()
        fallback.tier = .klein4B; fallback.quality = .better
        fallback.tier = .klein9B
        fallback.useRecipeFallback()
        precondition(fallback.quality == ModelTier.klein9B.defaultQuality && fallback.qualityNeedsPreparedCheck,
                     "a recipe's fallback rung was treated as a pin")

        // Preferences unreadable at Quit (Models deleting files): the last ordinary 9B rung the
        // form had is kept, not the default.
        let busy = RegionRestoreHarness()
        busy.tier = .klein9B; busy.quality = .better
        busy.tier = .klein4B; busy.quality = .medium
        busy.beginRegionEditing()
        busy.tier = .klein9B
        ModelsLibrary.preferencesUnreadable = true
        busy.endRegionEditingForTermination()
        ModelsLibrary.preferencesUnreadable = false
        precondition(busy.quality == .better && persisted() == QualityPreset.better.rawValue,
                     "unreadable preferences at Quit fell to the default rung")

        // Closing Region in the running app picks the same rung and leaves the model-store check
        // to the off-main model-state probe.
        let closed = RegionRestoreHarness()
        closed.tier = .klein4B; closed.quality = .medium
        closed.beginRegionEditing()
        closed.tier = .klein9B
        closed.endRegionEditing()
        precondition(closed.quality == .better && closed.qualityNeedsPreparedCheck, "closing Region did not defer its rung check")
        closed.quality = .standard
        precondition(!closed.qualityNeedsPreparedCheck, "an explicit rung choice kept the pending check")
        closed.tier = .klein4B
        precondition(closed.qualityNeedsPreparedCheck, "a tier switch did not ask for a rung check")
        // Remix, a Library card and an archived card set the tier, then pin their rung. Pinning the
        // rung the form already had is still the recipe's choice: no later check replaces it, and
        // the recipe's model selection stays.
        let pinned = RegionRestoreHarness()
        pinned.tier = .klein4B; pinned.quality = .better
        let selection = ModelBundleSelection(references: [.init(component: .vae)])
        for recipeTier in [ModelTier.klein9B, .klein4B] {
            pinned.tier = recipeTier
            precondition(pinned.qualityNeedsPreparedCheck && pinned.quality == .better)
            pinned.restoredModelSelection = selection
            pinned.quality = .better
            precondition(!pinned.qualityNeedsPreparedCheck && pinned.quality == .better
                         && pinned.restoredModelSelection == selection,
                         "a recipe's pinned rung was left to the deferred prepared-rung check")
        }
        precondition(ModelsLibrary.preparedQualityLookups == lookups, "the main actor asked the model store for a rung")
        ModelsLibrary.storedQualities = [:]
        print("PASS Region rung: stored Models rung on close, tier switch and Quit; no store lookup on the main actor")
    }
}
