import Foundation
import CoreGraphics
import CryptoKit

// Only unrelated carriers are replaced. Production edit methods are inserted
// verbatim by check_image_edit_integration.py, under strict Swift 6 concurrency.
enum L10n {
    typealias Message = String
    static func tr(_ s: String) -> String { s }
    static func message(_ s: String) -> String { s }
    static func errorMessage(_ e: any Error) -> String { "synthetic failure" }
    static func error(_ e: any Error) -> String { "synthetic failure" }
}
enum QualityPreset: String, Sendable { case compact, better, best }
struct Flux2QuantizationConfig: Sendable {}
enum ModelTier: String, Sendable {
    case klein4B, klein9B
    var defaultSteps: Int { 4 }
    var defaultGuidance: Float { 1 }
    func quantConfig(for quality: QualityPreset) -> Flux2QuantizationConfig { .init() }
}
struct ModelBundleSelection: Codable, Hashable, Sendable {}
struct ModelRuntimeSnapshot: Sendable {}
struct LoRAUse: Codable, Hashable, Sendable {
    let path: String, name: String, scale: Float, sha256: String?
}
struct GenerationRequest: Sendable {
    var prompt: String
    var tier: ModelTier
    var quant: Flux2QuantizationConfig
    var width: Int, height: Int, steps: Int
    var guidance: Float
    var seed: UInt64?
    var upsamplePrompt: Bool
    var quality: String?
    var modelSelection: ModelBundleSelection?
}
struct Generation: Sendable {
    let id: UUID
    let imageFileName: String
    var imageURL: URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(imageFileName) }
}
typealias GenerationOutput = Output
enum TelemetryService { static func footprintGB() -> Double { 0 } }
struct Output: Sendable {
    let image: CGImage
    let modelRuntime: ModelRuntimeSnapshot
    let replay: GenerationReplay?
}
enum Flux2Inpaint {
    struct Options: Sendable {
        let sourceAsReference: Bool
        let strength: Float
    }
}
enum ModelsLibrary {
    final class RegionModelAvailability: @unchecked Sendable {
        private let lock = NSLock()
        private var missing = false
        private var unavailable: ModelConnectionProblem?
        func setMissing(_ value: Bool) { lock.withLock { missing = value } }
        /// A connected part that cannot be used now, for the given reason.
        func setUnavailable(_ problem: ModelConnectionProblem?) { lock.withLock { unavailable = problem } }
        func check() throws {
            if lock.withLock({ missing }) { throw ModelPartUnavailableError(download: .encoder) }
            if let problem = lock.withLock({ unavailable }) { throw ModelPartUnavailableError(download: nil, problem: problem) }
        }
    }
    static let regionParts = RegionModelAvailability()
    static func selection(tier: ModelTier, quality: QualityPreset, namingFailedPart: Bool = false,
                          explainsConnection: Bool = false) throws -> ModelBundleSelection {
        if explainsConnection { try regionParts.check() }
        return .init()
    }
    static func resolve(_ selection: ModelBundleSelection, namingFailedPart: Bool, explainsConnection: Bool) throws {
        if explainsConnection { try regionParts.check() }
    }
    static func preparedQuality(tier: ModelTier, current: QualityPreset) -> QualityPreset { current }
    /// The encoder stands for a connected part that cannot be used now.
    static func unavailablePart(_ component: ImportableComponent) -> ModelPartUnavailableError? {
        guard component == .encoder else { return nil }
        do { try regionParts.check(); return nil }
        catch let error as ModelPartUnavailableError where error.download == nil { return error }
        catch { return nil }
    }
    static func componentURL(_ component: ImportableComponent) throws -> URL {
        guard ImagePromptedSegmentation.shared.isAvailable else { throw CocoaError(.fileNoSuchFile) }
        return URL(fileURLWithPath: "/synthetic-selection-model")
    }
}
enum ImportableComponent { case sam21Tiny, transformer, encoder, vae }
struct ModelPartUnavailableError: Error {
    let download: ImportableComponent?
    var problem: ModelConnectionProblem? = nil
}
enum ModelConnectionProblem: Equatable, Sendable { case disk(String?), folder }
enum ModelSetupError: Error { case missing(String) }
enum ModelSetupCatalog {
    static func generation(_ tier: ModelTier, _ quality: QualityPreset) -> [ImportableComponent] { [.transformer, .encoder] }
    static func editing(_ tier: ModelTier, _ quality: QualityPreset) -> [ImportableComponent] { [.transformer, .encoder, .vae] }
    static func regionQuality(_ tier: ModelTier, _ quality: QualityPreset) -> QualityPreset { tier == .klein9B ? .compact : quality }
}
extension ModelsLibrary {
    static func resolveReference(_ component: ImportableComponent) throws -> URL { throw CocoaError(.fileNoSuchFile) }
}
extension ModelBundleSelection {
    var transformer: ImportableComponent { .transformer }
    var encoder: ImportableComponent { .encoder }
    var vae: ImportableComponent { .vae }
}

/// Residency as the engine reports it. The first probe can be held at its actor hop
/// so an older model-state sync resumes after a newer one, as tier switches allow.
actor ResidencyEngineDouble {
    private(set) var loadedTier: ModelTier?
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }
    func load(_ tier: ModelTier?) { loadedTier = tier }
    func holdNextProbe() { holdNext = true }
    func releaseProbe() { held?.resume(); held = nil }
    private func probe() async {
        guard holdNext else { return }
        holdNext = false
        await withCheckedContinuation { held = $0 }
    }
    var isLoaded: Bool { loadedTier != nil }
    func freeMemory() -> Bool {
        loadedTier = nil
        return true
    }
    func holdsWeights(tier: ModelTier, quant: Flux2QuantizationConfig, selection: ModelBundleSelection?) async -> Bool {
        await probe()
        return loadedTier == tier
    }
    /// The engine's step-ready signal: a 9B transformer kept between renders reloads its encoder first.
    func isResident(tier: ModelTier, quant: Flux2QuantizationConfig, selection: ModelBundleSelection?) async -> Bool {
        await probe()
        return tier != .klein9B && loadedTier == tier
    }
}

@MainActor final class ResidencySyncDouble {
    let engine = ResidencyEngineDouble()
    var tier = ModelTier.klein4B
    var quality = QualityPreset.better
    var restoredModelSelection: ModelBundleSelection?
    var residentTier: ModelTier?
    var isModelLoaded = false
    var transformerMissing = false, vaeMissing = false, modelMissing = false, encoderMissing = false
    var qualityNeedsPreparedCheck = false
    var editingPartsMissing: [ImportableComponent] = []
    var editingPartsToDownload: [ImportableComponent] = []
    var generationPartUnavailable = false
    var generationPartIssue: String?
    var generationPartDiskMissing = false
    private var modelProbeEpoch = 0
    func refreshRegionAvailability() {}
    func refreshImageEditAvailability() {}
    // PRODUCTION_SYNC_MODEL_STATE
}

/// A model store on disk for the editor repair check: a part resolves only while its folder is
/// connected in the registry file and still exists, as the real store decides.
final class TemporaryModelStore: @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("editor-repair-\(UUID().uuidString)")
    private let lock = NSLock()
    private var registry: URL { root.appendingPathComponent("connections.json") }
    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }
    private func connections() -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: registry))) ?? [:]
    }
    /// Find my models: the found folder is written to the registry.
    func connect(_ part: ImportableComponent) throws {
        let folder = root.appendingPathComponent("\(part)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try lock.withLock {
            var map = connections()
            map["\(part)"] = folder.path
            try JSONEncoder().encode(map).write(to: registry, options: .atomic)
        }
    }
    func selection() throws -> ModelBundleSelection {
        let map = lock.withLock { connections() }
        for part in [ImportableComponent.transformer, .encoder, .vae] {
            guard let path = map["\(part)"] else { throw ModelPartUnavailableError(download: part) }
            guard FileManager.default.fileExists(atPath: path) else { throw CocoaError(.fileNoSuchFile) }
        }
        return .init()
    }
}

/// Models' refresh as the editor sees it: the App passes each refresh to the editor's probe
/// (`gvm?.refreshImageEditAvailability()` in TyphoonminigenApp, checked by its text).
@MainActor final class ModelsRefreshDouble {
    var onChange: (() -> Void)?
    func refresh() { onChange?() }
}

@MainActor final class RegionModelProbeDouble {
    var restoredModelSelection: ModelBundleSelection?
    var tier = ModelTier.klein9B
    var quality = QualityPreset.best
    var prompt = "Synthetic prompt"
    var selectedRegion = UUID()
    // PRODUCTION_REGION_MODEL_PROBE
}

/// The idle timer fires at once here; the production method decides what it releases.
@MainActor final class IdleUnloadDouble {
    let engine = ResidencyEngineDouble()
    static let idleUnloadMinutes = 0
    // Mirrors the production editor didSet: closing the last editor may release the kept model.
    var imageEditor: NSObject? { didSet { if imageEditor == nil { releaseSelectionModelKeptForEditor() } } }
    var preparations = 0
    func prepareImageObjectSelection() { preparations += 1 }
    var imageObjectPreparationID: UUID?
    var imageObjectRepreparedSession: UUID?
    var selectionModelKeptForEditor = false
    var idleUnloadTask: Task<Void, Never>?
    var isModelLoaded = true
    var residentTier: ModelTier? = .klein4B
    var generationEpoch = 0
    var isBusy = false, isDescribing = false
    var statusMessage = ""
    func setLocalizedStatus(_ text: String) { statusMessage = text }
    func arm() { scheduleIdleUnload() }
    // PRODUCTION_IDLE_UNLOAD
    // PRODUCTION_RELEASE_KEPT_SELECTION
}
enum AppLog { static func info(_ message: String) {} }
struct ActionMessage {
    let isError: Bool
    static func ok(localized: String) -> Self { .init(isError: false) }
    static func error(localized: String) -> Self { .init(isError: true) }
}
final class ImagePromptedSegmentation: @unchecked Sendable {
    static let shared = ImagePromptedSegmentation()
    private let lock = NSLock()
    private var resident = false
    private var available = false
    var isResident: Bool { lock.lock(); defer { lock.unlock() }; return resident }
    var isAvailable: Bool { lock.lock(); defer { lock.unlock() }; return available }
    func setAvailable(_ value: Bool) { lock.lock(); defer { lock.unlock() }; available = value }
    func warmUp(directory: URL) throws { setResident(true) }
    func prepare(resolveDirectory: @escaping @Sendable () throws -> URL,
                 completion: @escaping @Sendable () -> Void = {}) -> Task<Void, Never>? {
        lock.withLock { preparations += 1 }
        let fails = lock.withLock { failsPreparation }
        return Task.detached {
            defer { completion() }
            guard !Task.isCancelled, (try? resolveDirectory()) != nil, !fails else { return }
            self.setResident(true)
        }
    }
    // An installed package that never compiles: preparation ends without a model.
    private var preparations = 0
    private var failsPreparation = false
    var preparationCount: Int { lock.withLock { preparations } }
    func setFailsPreparation(_ value: Bool) { lock.withLock { failsPreparation = value } }
    func setResident(_ value: Bool) { lock.lock(); defer { lock.unlock() }; resident = value }
    func isReady(directory: URL) -> Bool { isResident }
    // An unload can be held mid-release, so work can start while it runs.
    private var holdNext = false
    private var held: DispatchSemaphore?
    var isUnloading: Bool { lock.withLock { held != nil } }
    func holdNextUnload() { lock.withLock { holdNext = true } }
    func releaseUnload() { lock.withLock { held }?.signal() }
    func unload() {
        let gate: DispatchSemaphore? = lock.withLock {
            guard holdNext else { return nil }
            holdNext = false; held = DispatchSemaphore(value: 0)
            return held
        }
        gate?.wait()
        lock.withLock { held = nil }
        setResident(false)
    }
}
enum HFToken { static func current(for tier: ModelTier) -> String? { nil } }
@MainActor enum GenerationPrivacy { static var isDeleting = false }

// Selection inference is a deterministic CPU test carrier. The exact production
// VM performs admission, part/whole routing, protection and stale-result checks.
enum ImageObjectSelection {
    struct Proposal: Sendable {
        let mask: ImageEditMask
        let automaticProtection: ImageEditMask
    }
    static let responses = ObjectSelectionResponses()
    static func proposal(image: CGImage, point: CGPoint, wholeObject: Bool, modelDirectory: URL?) throws -> Proposal? {
        try responses.select(wholeObject: wholeObject)
    }
}
final class ObjectSelectionResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var part: ImageEditMask?
    private var whole: ImageEditMask?
    private var waiting: DispatchSemaphore?
    private var fails = false
    private var requests: [Bool] = []
    var calls: [Bool] { lock.lock(); defer { lock.unlock() }; return requests }
    func configure(part: ImageEditMask, whole: ImageEditMask, wait: Bool = false, fails: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        self.part = part; self.whole = whole; self.fails = fails
        waiting = wait ? DispatchSemaphore(value: 0) : nil
        requests = []
    }
    func finish() { lock.lock(); let semaphore = waiting; lock.unlock(); semaphore?.signal() }
    func select(wholeObject: Bool) throws -> ImageObjectSelection.Proposal? {
        lock.lock()
        requests.append(wholeObject)
        let mask = wholeObject ? whole : part, semaphore = waiting, fail = fails
        lock.unlock()
        semaphore?.wait()
        if fail { throw CocoaError(.fileReadUnknown) }
        return mask.map { .init(mask: $0, automaticProtection: .init(width: $0.width, height: $0.height)) }
    }
}

@MainActor final class EngineDouble {
    struct Call {
        let request: GenerationRequest
        let reference: CGImage
        let mask: CGImage?
        let options: Flux2Inpaint.Options?
        let isLocalEdit: Bool
    }
    var calls: [Call] = []
    var canFreeMemory = true
    var isLoaded: Bool { get async { false } }   // the production engine answers across an actor hop
    func freeMemory() async -> Bool { canFreeMemory }
    var cancel: (() -> Void)?
    var fail = false
    var observeProgress: (() -> Void)?
    var outputImage: CGImage?
    var outputImages: [CGImage] = []
    var stepCallbacks: [@Sendable (Int, Int) -> Void] = []
    var holdAtSafeBoundary = false
    var safeBoundary: CheckedContinuation<Void, Never>?
    var active = false
    var cancellationObserved = false
    func generate(_ request: GenerationRequest, hfToken: String?, referenceImages: [CGImage],
                  isLocalEdit: Bool, editMask: CGImage?, editOptions: Flux2Inpaint.Options?,
                  onDownload: @escaping @Sendable (Double, String) -> Void,
                  onStep: @escaping @Sendable (Int, Int) -> Void) async throws -> Output {
        calls.append(.init(request: request, reference: referenceImages[0], mask: editMask, options: editOptions, isLocalEdit: isLocalEdit))
        active = true
        defer { active = false }
        stepCallbacks.append(onStep)
        if fail { throw CocoaError(.fileReadUnknown) }
        cancel?()
        if holdAtSafeBoundary {
            await withCheckedContinuation { safeBoundary = $0 }
            safeBoundary = nil
            if Task.isCancelled { cancellationObserved = true }
            try Task.checkCancellation()
        }
        // Like the engine: the request's step count is the total it reports.
        for step in 1...request.steps {
            onStep(step, request.steps)
            try await Task.sleep(for: .milliseconds(2))
            observeProgress?()
        }
        let background: [UInt8] = [40, 65, 35, 255]
        let rgba = Array(repeating: background, count: 64 * 64).flatMap { $0 }
        let image = calls.count <= outputImages.count ? outputImages[calls.count - 1] : outputImage ?? IntegrationChecks.image(rgba, 64, 64)
        let replay = GenerationReplay(rawPrompt: request.prompt, effectivePrompt: request.prompt,
            enhanceRequested: false, modelSelection: request.modelSelection, loras: [],
            referenceCount: 1, referencePixelHashes: [try FileDigest.pixels(referenceImages[0])])
        return Output(image: image, modelRuntime: .init(), replay: replay)
    }
}

@MainActor final class StoreDouble {
    struct Receipt { var isEmpty: Bool = false }
    struct Saved { let generation: Generation; let receipt: Receipt }
    var calls = 0
    var fail = false
    var lastReplay: GenerationReplay?
    var lastPixels: [UInt8]?
    var lastSeed: UInt64?
    var lastRequest: GenerationRequest?
    func saveWithReceipt(image: CGImage, request: GenerationRequest, seed: UInt64,
                         duration: Double, modelRuntime: ModelRuntimeSnapshot?, replay: GenerationReplay) async throws -> Saved {
        calls += 1
        if fail { throw CocoaError(.fileWriteUnknown) }
        lastReplay = replay
        lastSeed = seed
        lastRequest = request
        lastPixels = try ImageEditRaster(image).pixels
        return Saved(generation: Generation(id: UUID(), imageFileName: "synthetic.png"), receipt: .init())
    }
}

final class NamingGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    private var callCount = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return callCount }
    var hasStarted: Bool { lock.lock(); defer { lock.unlock() }; return started }
    func identify() -> String {
        lock.lock(); started = true; callCount += 1; lock.unlock()
        semaphore.wait()
        return "cat"
    }
    func finish() { semaphore.signal() }
}

final class ImageLoadGate: @unchecked Sendable {
    let image: CGImage
    let fail: Bool
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    var hasStarted: Bool { lock.withLock { started } }
    init(image: CGImage, fail: Bool = false) { self.image = image; self.fail = fail }
    func load() throws -> CGImage {
        lock.withLock { started = true }
        semaphore.wait()
        if fail { throw CocoaError(.fileReadUnknown) }
        return image
    }
    func finish() { semaphore.signal() }
}
final class CancellableNamingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var stopped = false
    var hasStarted: Bool { lock.withLock { started } }
    var hasStopped: Bool { lock.withLock { stopped } }
    func identify() throws -> String? {
        lock.withLock { started = true }
        while !Task.isCancelled { Thread.sleep(forTimeInterval: 0.001) }
        lock.withLock { stopped = true }
        try Task.checkCancellation()
        return "cat"
    }
}

/// A store lock a real second thread holds until `release()`. If the code under test waits for it
/// on the main thread, the holder still lets go after `limit` seconds, so the check fails with its
/// message instead of hanging.
final class ThreadHeldLock: @unchecked Sendable {
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0), taken = DispatchSemaphore(value: 0)
    private let counter = NSLock()
    private var passes = 0
    var passCount: Int { counter.lock(); defer { counter.unlock() }; return passes }
    func hold(limit: TimeInterval = 3) {
        Thread.detachNewThread { [self] in
            lock.lock(); taken.signal()
            _ = released.wait(timeout: .now() + limit)
            lock.unlock()
        }
        taken.wait()
    }
    func release() { released.signal() }
    func pass() {
        counter.lock(); passes += 1; counter.unlock()
        lock.lock(); lock.unlock()
    }
}


@MainActor final class ViewModelDouble {
    // PRODUCTION_EDITOR_PROPERTIES
    var armedQueueRestarts = 0
    func restartArmedQueueIfReady() { if !isBusy { armedQueueRestarts += 1 } }
    var isBusy = false, queueRunning = false, isDescribing = false
    var isModelLoaded = false
    var residentTier: ModelTier?
    var errorMessage: String?
    var ramGB = 32
    var maxGenArea = 1024 * 1024
    /// The model chosen in the app (Generate chip, Models).
    var tier = ModelTier.klein4B
    var renderPhase: String?
    var currentStep = 0, renderSteps = 0, generationEpoch = 0
    var privacyRevision = 0
    var progress = 0.0
    var idleUnloadTask: Task<Void, Never>?
    let engine = EngineDouble()
    let store = StoreDouble()
    var savedImageCount = 0, forgetCount = 0, notificationCount = 0, idleUnloadSchedules = 0
    var onGenerationsDeleted: (([UUID], StoreDouble.Receipt) -> Void)?
    var resultImage: CGImage?
    var resultModelTier: ModelTier?
    var lastSavedURL: URL?
    var resultDetails = ""
    var lastSavedGenID: UUID?
    var lastSavedGeneration: Generation?
    var lastSeed: UInt64?
    var lastGenSeconds: Double?
    var lastResultWasCancelled = true
    func scheduleIdleUnload() { idleUnloadSchedules += 1 }
    func syncModelState() async {}
    var imageEditModelSelection: @Sendable (ModelTier, QualityPreset) throws -> ModelBundleSelection? = { _, _ in .init() }
    var imageEditToken: @Sendable (ModelTier) -> String? = { _ in nil }
    var imageEditObjectName: @Sendable (ImageEditRaster, ImageEditMask) throws -> String? = { _, _ in nil }
    var genStart: Date? = Date().addingTimeInterval(-3600)
    var etaSeconds: Double? = 300
    var lastTickAt: Date?, lastStepSeconds: Double?
    var peakFootprintGB = 0.0
    var cancelledGen = false
    var statusMessage = ""
    func exerciseProgress(current: Int, total: Int) { updateProgress(current: current, total: total) }
    func forgetGenerations(_ ids: [UUID], receipt: StoreDouble.Receipt) { forgetCount += 1 }
    func setLocalizedStatus(_ text: String) { statusMessage = text }
    func setLocalizedError(_ text: String) { errorMessage = text }
    func loadSyntheticEditor(_ loader: @escaping @Sendable () throws -> CGImage) {
        loadImageEditor(id: nil, name: nil, sourceTier: nil, loader: loader)
    }
    var pendingSyntheticLoad: Task<Void, Never>? { editorOpenTask }
    var pendingAvailability: Task<Void, Never>? { imageEditAvailability.task }
    var pendingStart: Task<Void, Never>? { imageEditStartTask }
    var holdsCheckedSelection: Bool { imageEditCheckedSelection != nil }
    func beginSyntheticEditorOperation() -> UUID { beginEditorOperation() }
    func finishSyntheticEditorOperation(_ owner: UUID) { finishEditorOperation(owner) }
    // PRODUCTION_EDIT_METHODS
}

@MainActor final class SystemUnloadDouble {
    let engine = EngineDouble()
    var lastAction: ActionMessage?
    var onModelStateChange: (() -> Void)?
    func beginDataOperation() -> AppOperationGate.Lease? { try? AppOperationGate.shared.beginOperation() }
    func refreshLogs() {}
    // PRODUCTION_SYSTEM_FREE_MEMORY
}

@main struct IntegrationChecks {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }
    static func image(_ bytes: [UInt8], _ width: Int, _ height: Int) -> CGImage {
        CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
    }
    /// The editor opens on the app's model when its edit parts resolve; otherwise on the source's
    /// model as before. A choice in the picker survives later checks and main-window tier changes.
    @MainActor static func checkEditorDefaultsToAppModel() async throws {
        final class Parts: @unchecked Sendable {
            private let lock = NSLock()
            private var tiers: [ModelTier] = []
            private var missingTiers: Set<ModelTier> = []
            func setMissing(_ tiers: Set<ModelTier>) { lock.withLock { missingTiers = tiers } }
            var asked: [ModelTier] { lock.withLock { tiers } }
            func select(_ tier: ModelTier) throws -> ModelBundleSelection? {
                let missing = lock.withLock { tiers.append(tier); return missingTiers.contains(tier) }
                if missing { throw CocoaError(.fileNoSuchFile) }
                return .init()
            }
        }
        let (source, _) = try await fixture(tier: .klein9B)
        let image = source.imageEditor!.current.image
        func open(app: ModelTier, missing: Set<ModelTier>) async throws -> (ViewModelDouble, ImageEditSession, Parts) {
            let vm = ViewModelDouble(), parts = Parts()
            parts.setMissing(missing)
            vm.tier = app
            vm.imageEditModelSelection = { tier, _ in try parts.select(tier) }
            vm.openImageEditor(image: image, id: nil, name: nil, sourceTier: .klein9B)
            let session = vm.imageEditor!
            await vm.pendingAvailability?.value
            try check(session.modelAvailabilityChecked, "the opening check never answered")
            return (vm, session, parts)
        }
        // App on 4B, source made with 9B: the editor uses 4B, and "Source" still names 9B.
        let (onApp, appSession, _) = try await open(app: .klein4B, missing: [])
        try check(appSession.replacementTier == .klein4B && appSession.sourceTier == .klein9B
                  && appSession.modelAvailabilityIssue == nil && onApp.holdsCheckedSelection && !appSession.tierChosenByUser,
                  "the editor ignored the app's model for a 9B source")
        // App on 4B whose edit parts are missing: 9B as before, without a warning, and 9B renders.
        let (fallback, fallbackSession, fallbackParts) = try await open(app: .klein4B, missing: [.klein4B])
        try check(fallbackSession.replacementTier == .klein9B && fallbackSession.modelAvailabilityIssue == nil
                  && fallback.holdsCheckedSelection && Array(fallbackParts.asked.prefix(2)) == [.klein4B, .klein9B],
                  "missing 4B edit parts did not fall back to the source's 9B (asked \(fallbackParts.asked))")
        // Once the opening answer is on screen, later checks never move the picker.
        fallbackParts.setMissing([])
        fallback.refreshImageEditAvailability()
        await fallback.pendingAvailability?.value
        try check(fallbackSession.replacementTier == .klein9B && fallbackSession.modelAvailabilityIssue == nil,
                  "a later check moved the picker after the opening answer")
        var mask = ImageEditMask(width: image.width, height: image.height)
        for y in 40..<88 { for x in 40..<112 { mask.values[y * image.width + x] = 255 } }
        fallbackSession.changeSelection(mask)
        fallbackSession.mode = .replace; fallbackSession.prompt = "a neutral object"
        await fallbackSession.waitForMaskRefresh()
        fallback.engine.outputImage = image
        // While the edit holds the engine, Generate knows it is the editor's render (compact status only).
        var editorOwnedSteps: [Bool] = []
        fallback.engine.observeProgress = { editorOwnedSteps.append(fallback.editorRendering && fallback.isBusy) }
        await preview(fallback); try await settle(fallback)
        try check(fallback.engine.calls.last?.request.tier == .klein9B && fallback.engine.calls.last?.request.quality == "compact",
                  "the fallback tier was not the one rendered")
        try check(!editorOwnedSteps.isEmpty && editorOwnedSteps.allSatisfy { $0 } && !fallback.editorRendering,
                  "Generate could not tell the editor's render from its own")
        // Neither resolves: the app's model stays and names its missing part.
        let (_, neither, _) = try await open(app: .klein4B, missing: [.klein4B, .klein9B])
        try check(neither.replacementTier == .klein4B && neither.modelAvailabilityIssue != nil,
                  "with no usable model the editor left the app's model")
        // An explicit pick survives probe refreshes, main-window tier changes and a failing check.
        let (picked, pickedSession, pickedParts) = try await open(app: .klein4B, missing: [])
        pickedSession.chooseTier(.klein9B)
        for app in [ModelTier.klein9B, .klein4B] {
            picked.tier = app
            picked.refreshImageEditAvailability()
            await picked.pendingAvailability?.value
            try check(pickedSession.replacementTier == .klein9B && pickedSession.tierChosenByUser,
                      "a refresh after a main-window change to \(app) overrode the user's pick")
        }
        pickedParts.setMissing([.klein9B])
        picked.refreshImageEditAvailability()
        await picked.pendingAvailability?.value
        try check(pickedSession.replacementTier == .klein9B && pickedSession.modelAvailabilityIssue != nil,
                  "a failing check moved the user's pick to another model")
        // Memory decides first: no 9B default or fallback where this Mac cannot edit with 9B.
        let small = ImageEditModelPolicy.openingTiers(appTier: .klein9B, sourceTier: nil, installedLimit: 1024 * 1024, installedGB: 24)
        let smallSource = ImageEditModelPolicy.openingTiers(appTier: .klein4B, sourceTier: .klein9B, installedLimit: 1024 * 1024, installedGB: 24)
        let large = ImageEditModelPolicy.openingTiers(appTier: .klein9B, sourceTier: nil, installedLimit: 1024 * 1024, installedGB: 32)
        try check(small == (.klein4B, nil) && smallSource == (.klein4B, nil) && large == (.klein9B, .klein4B),
                  "opening models ignore this Mac's memory")
        print("PASS editor model: the app's model by default, the source's model when its parts are missing, an explicit pick kept")
    }
    /// The opening check may still be running when the user picks a model or clicks Preview:
    /// the pick is kept and still gets its own answer, and a waiting Preview never starts on a
    /// model other than the one on screen.
    @MainActor static func checkEditorModelRaces() async throws {
        let (source, _) = try await fixture(tier: .klein9B)
        let image = source.imageEditor!.current.image
        func open(_ store: ThreadHeldLock) -> ViewModelDouble {
            let vm = ViewModelDouble()
            vm.tier = .klein4B
            vm.imageEditModelSelection = { tier, _ in
                store.pass()
                if tier == .klein4B { throw CocoaError(.fileNoSuchFile) }
                return .init()
            }
            store.hold()
            vm.openImageEditor(image: image, id: nil, name: nil, sourceTier: .klein9B)
            return vm
        }
        let picking = ThreadHeldLock()
        let picked = open(picking), pickedSession = picked.imageEditor!
        try await waitUntil({ picking.passCount >= 1 }, "the opening check never reached the model store")
        pickedSession.chooseTier(.klein4B)
        picking.release()
        try await waitUntil({ picked.pendingAvailability == nil && pickedSession.modelAvailabilityChecked },
                            "the pick made during the opening check never got an answer")
        try check(pickedSession.replacementTier == .klein4B && pickedSession.tierChosenByUser
                  && pickedSession.modelAvailabilityIssue != nil && !picked.holdsCheckedSelection && picking.passCount == 3,
                  "the opening answer moved a pick made while it ran (asked \(picking.passCount) times)")

        let previewing = ThreadHeldLock()
        let waiting = open(previewing), waitingSession = waiting.imageEditor!
        try await waitUntil({ previewing.passCount >= 1 }, "the opening check never reached the model store")
        waiting.generateImageEdit()
        try check(waitingSession.startWaitsForModelCheck, "Preview did not wait for the model check")
        previewing.release()
        await waiting.pendingStart?.value
        try await waitUntil({ waiting.pendingAvailability == nil && !waitingSession.startWaitsForModelCheck },
                            "the Preview waiting for the opening check never ended")
        try check(waitingSession.replacementTier == .klein4B && waiting.engine.calls.isEmpty
                  && waitingSession.modelAvailabilityIssue != nil,
                  "a Preview waiting for the opening check moved to or started on another model")
        print("PASS editor model races: a pick during the opening check is kept and answered; a waiting Preview keeps the model on screen")
    }
    /// The step choice reaches the engine and the saved record the way Generate's steps do, and
    /// changes neither the measured canvas nor the progress accounting.
    @MainActor static func checkEditSteps() async throws {
        func render(steps: Int?) async throws -> (ViewModelDouble, ImageEditSession, [Double]) {
            let (vm, _) = try await fixture()
            let session = vm.imageEditor!
            try check(session.editSteps == 4 && session.stepChoices == [4, 8], "the editor's default steps changed")
            session.mode = .recolor; session.recolorTarget = .white
            await session.waitForMaskRefresh()
            if let steps { session.editSteps = steps }
            vm.engine.outputImage = session.current.image
            var samples: [Double] = []
            vm.engine.observeProgress = { samples.append(vm.progress) }
            await preview(vm); try await settle(vm)
            try check(session.candidate != nil, "the edit with \(steps ?? 4) steps did not finish")
            return (vm, session, samples)
        }
        let (plain, _, _) = try await render(steps: nil)
        let (more, session, samples) = try await render(steps: 8)
        let plainCall = plain.engine.calls.last!.request, moreCall = more.engine.calls.last!.request
        try check(plainCall.steps == 4 && moreCall.steps == 8 && session.candidate?.request.steps == 8,
                  "the chosen steps did not reach the engine and the preview's request")
        try check(plainCall.width == moreCall.width && plainCall.height == moreCall.height
                  && plainCall.quality == moreCall.quality && plainCall.seed == moreCall.seed,
                  "the step count changed the canvas, the quality or the seed")
        try check(samples.count == 8 && samples.first == 1.0 / 8 && zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 },
                  "progress over 8 steps is not counted step by step")
        // Saving waits for the queue; Save & continue is disabled on the same condition.
        more.queueRunning = true
        more.acceptImageEdit(); try await settle(more)
        try check(more.imageEditSaveBlocked && more.store.calls == 0 && session.candidate != nil,
                  "Save & continue stays enabled while a save would be ignored, or the edit was saved during the queue")
        more.queueRunning = false
        try check(!more.imageEditSaveBlocked, "Save & continue stays disabled after the queue ended")
        more.acceptImageEdit(); try await settle(more)
        try check(more.store.calls == 1 && more.store.lastRequest?.steps == 8 && session.current.savedToGallery,
                  "the saved record lost the chosen steps")
        session.chooseTier(.klein9B)
        try check(session.editSteps == 8 && session.stepChoices == [4, 8], "a tier change dropped a step choice both tiers offer")
        print("PASS editor steps: 4 by default, 8 on request; recorded like Generate; canvas, quality and seed unchanged")
    }
    /// Connecting the missing part's folder and refreshing Models clears the editor's warning
    /// in place; the selection, the request text and the edit history stay as they were.
    @MainActor static func checkEditorFolderRepair() async throws {
        let (vm, _) = try await fixture(tier: .klein9B, admitted: true)
        let session = vm.imageEditor!
        session.mode = .replace
        await session.waitForMaskRefresh()
        session.prompt = "a red wooden door"
        let store = try TemporaryModelStore()
        try store.connect(.transformer)
        try store.connect(.vae)
        vm.ramGB = 32
        vm.imageEditModelSelection = { _, _ in try store.selection() }
        vm.refreshImageEditAvailability()
        await vm.pendingAvailability?.value
        try check(session.modelAvailabilityIssue != nil && session.canFindModelFolder && vm.imageEditMissingModelPart == .encoder,
                  "the editor did not name the part its store is missing")
        let mask = session.mask.values, mode = session.mode, prompt = session.prompt
        let history = (session.versions.count, session.index, session.maskUndo.count)
        let models = ModelsRefreshDouble()
        models.onChange = { [weak vm] in vm?.refreshImageEditAvailability() }
        try store.connect(.encoder)
        models.refresh()
        await vm.pendingAvailability?.value
        try check(vm.imageEditor === session && session.modelAvailabilityIssue == nil && !session.canFindModelFolder
                  && vm.imageEditMissingModelPart == nil && session.modelAvailabilityChecked,
                  "connecting the folder did not clear the editor's warning in place")
        try check(session.mask.values == mask && session.mode == mode && session.prompt == prompt
                  && session.versions.count == history.0 && session.index == history.1 && session.maskUndo.count == history.2,
                  "the repair changed the selection, the request or the history")
        print("PASS: connecting a folder and refreshing Models clears the editor's warning without touching the edit")
    }

    /// Repairing the model in Models clears Region's warning through its own off-main probe.
    @MainActor static func checkRegionFolderRepair() async throws {
        let region = RegionModelProbeDouble()
        let selection = region.selectedRegion
        ModelsLibrary.regionParts.setMissing(true)
        defer { ModelsLibrary.regionParts.setMissing(false) }
        region.regionEnabled = true
        await region.regionAvailability.settled()
        try check(region.regionModelAvailabilityChecked && region.regionModelAvailabilityIssue != nil &&
                  region.regionMissingModelPart == .encoder, "Region did not name the part it could download")
        ModelsLibrary.regionParts.setMissing(false)
        region.refreshRegionAvailability()
        await region.regionAvailability.settled()
        try check(region.regionEnabled && region.regionModelAvailabilityChecked &&
                  region.regionModelAvailabilityIssue == nil && region.regionMissingModelPart == nil &&
                  region.prompt == "Synthetic prompt" && region.selectedRegion == selection && region.quality == .best,
                  "repair did not clear Region's warning in place")
        print("PASS: Region model repair refreshes its exact off-main probe without replacing the draft")
    }

    /// The model store can be locked for minutes by Verify or Locate in Models: focusing the
    /// editor must return at once, keep the previous answer, and publish only to the session
    /// that asked once the store is free.
    @MainActor static func checkAvailabilityOffMain() async throws {
        let (vm, _) = try await fixture()
        let session = vm.imageEditor!
        try check(!session.modelAvailabilityChecked, "a new session starts unchecked, Preview disabled")
        vm.refreshImageEditAvailability()
        await vm.pendingAvailability?.value
        try check(session.modelAvailabilityChecked && session.modelAvailabilityIssue == nil, "first answer published")
        let store = ThreadHeldLock()
        vm.imageEditModelSelection = { _, _ in
            store.pass()
            throw CocoaError(.fileNoSuchFile)
        }
        store.hold()   // Models holds the store on another thread
        let started = Date()
        vm.refreshImageEditAvailability()   // open
        vm.refreshImageEditAvailability()   // first key, same burst
        try check(Date().timeIntervalSince(started) < 0.5, "the main-actor entry waited for the store")
        try await waitUntil({ store.passCount >= 1 }, "the check never reached the model store")
        try check(session.modelAvailabilityIssue == nil && vm.pendingAvailability != nil && store.passCount == 1,
                  "a pending check replaced the previous answer, or a burst ran \(store.passCount) checks")
        try check(vm.imageEditCheckPending && !vm.imageEditCheckingVisible, "a quick check already showed Checking")
        try await waitUntil({ vm.imageEditCheckingVisible }, "a slow pending check never showed Checking")
        // Triggers while that check runs lead to exactly one more check after it.
        vm.refreshImageEditAvailability(); vm.refreshImageEditAvailability(); vm.refreshImageEditAvailability()
        store.release()
        await vm.pendingAvailability?.value
        try check(session.modelAvailabilityIssue != nil, "the answer did not arrive after the store was released")
        try check(store.passCount == 2, "triggers during a running check led to \(store.passCount - 1) more checks, not one")
        try check(!vm.imageEditCheckPending && !vm.imageEditCheckingVisible, "Checking stayed on screen after the answer")

        let closing = ThreadHeldLock()
        vm.imageEditModelSelection = { _, _ in
            closing.pass()
            return .init()
        }
        closing.hold()
        vm.refreshImageEditAvailability()
        try await waitUntil({ closing.passCount == 1 }, "the closing session's check never started")
        vm.imageEditor = nil   // closed while its check waits
        closing.release()
        await vm.pendingAvailability?.value
        try check(session.modelAvailabilityIssue != nil, "a closed session received a late answer")

        let (fresh, _) = try await fixture()
        let newSession = fresh.imageEditor!
        fresh.imageEditModelSelection = { _, _ in throw CocoaError(.fileNoSuchFile) }
        fresh.refreshImageEditAvailability()
        fresh.ramGB = 16
        fresh.refreshImageEditAvailability()   // a memory answer decided on the main actor
        await fresh.pendingAvailability?.value
        try check(newSession.modelAvailabilityIssue != nil && newSession.modelAvailabilityChecked,
                  "the memory answer was not published")
        fresh.ramGB = 32
        fresh.imageEditModelSelection = { _, _ in .init() }
        fresh.refreshImageEditAvailability()
        await fresh.pendingAvailability?.value
        try check(newSession.modelAvailabilityIssue == nil, "a later disk answer did not replace the memory answer")
        print("PASS editor model check: off the main actor, one check per burst, previous answer kept, no late answers")
    }
    /// Preview takes its answer from the off-main check: the click returns at once while Models
    /// holds the store, shows that it waits, starts once with the parts the check found, and
    /// starts nothing after Stop or Close.
    @MainActor static func checkPreviewWaitsOffMain() async throws {
        let (vm, _) = try await fixture()
        let session = vm.imageEditor!
        session.mode = .modify; session.prompt = "Make the selected surface blue"
        await session.waitForMaskRefresh()
        vm.refreshImageEditAvailability()
        await vm.pendingAvailability?.value
        try check(session.modelAvailabilityChecked && session.modelAvailabilityIssue == nil, "the editor was not ready")
        let store = ThreadHeldLock()
        vm.imageEditModelSelection = { _, _ in store.pass(); return .init() }
        store.hold()
        let clicked = Date()
        vm.generateImageEdit()
        vm.generateImageEdit()   // a second click while waiting adds nothing
        try check(Date().timeIntervalSince(clicked) < 0.5, "Preview waited on the main thread for the model store")
        try check(session.startWaitsForModelCheck && vm.engine.calls.isEmpty && !vm.isBusy,
                  "Preview started before the model check answered")
        try check(session.locked && !session.canUndo, "the editor stayed editable while Preview waited")
        store.release()
        let deadline = Date().addingTimeInterval(10)
        while session.startWaitsForModelCheck && Date() < deadline { await Task.yield() }
        try await settle(vm)
        try check(!vm.engine.calls.isEmpty && store.passCount == 1, "Preview did not start once after its model check")
        try check(vm.holdsCheckedSelection, "the checked parts were not kept for the session")
        vm.imageEditor = nil
        try check(!vm.holdsCheckedSelection, "the checked parts outlived their editor")

        // Work that started while Preview waited refuses the start with its reason.
        let (refused, _) = try await fixture()
        let refusedSession = refused.imageEditor!
        refusedSession.mode = .modify; refusedSession.prompt = "Make the selected surface blue"
        await refusedSession.waitForMaskRefresh()
        let busyStore = ThreadHeldLock()
        refused.imageEditModelSelection = { _, _ in busyStore.pass(); return .init() }
        busyStore.hold()
        refused.generateImageEdit()
        refused.queueRunning = true
        busyStore.release()
        await refused.pendingStart?.value
        try check(refused.engine.calls.isEmpty && refusedSession.error != nil && !refusedSession.startWaitsForModelCheck,
                  "a Preview refused after its check gave no reason")
        refused.queueRunning = false

        // A memory limit is shown at the click, without waiting for a check still in flight.
        let memoryStore = ThreadHeldLock()
        refused.imageEditModelSelection = { _, _ in memoryStore.pass(); return .init() }
        memoryStore.hold()
        refused.refreshImageEditAvailability()
        refused.ramGB = 16
        refused.generateImageEdit()
        try check(refusedSession.error != nil && refusedSession.modelAvailabilityIssue != nil
                  && !refusedSession.startWaitsForModelCheck, "a memory limit waited for an unrelated check")
        memoryStore.release()
        await refused.pendingAvailability?.value
        for closes in [false, true] {
            let (waiting, _) = try await fixture()
            let waitingSession = waiting.imageEditor!
            waitingSession.mode = .modify; waitingSession.prompt = "Make the selected surface blue"
            await waitingSession.waitForMaskRefresh()
            let held = ThreadHeldLock()
            waiting.imageEditModelSelection = { _, _ in held.pass(); return .init() }
            held.hold()
            waiting.generateImageEdit()
            let start = waiting.pendingStart
            let cancelled = Date()
            if closes { waiting.imageEditor = nil } else { waiting.cancelImageEdit() }
            await start?.value
            try check(Date().timeIntervalSince(cancelled) < 0.5, "the waiting Preview outlived Stop or Close")
            held.release()
            // After Stop the check still runs and answers; after Close it finds no editor and ends.
            // Only once it has finished is "nothing started" meaningful.
            try await waitUntil({ waiting.pendingAvailability == nil
                                  && (closes || (held.passCount == 1 && waitingSession.modelAvailabilityChecked)) },
                                "the check behind a stopped or closed Preview never finished")
            try check(waiting.engine.calls.isEmpty && !waiting.isBusy && !waitingSession.startWaitsForModelCheck,
                      closes ? "a Preview whose editor closed meanwhile started an edit" : "a stopped Preview started an edit")
        }
        print("PASS editor Preview: waits off the main actor for its model check, starts once, nothing after Stop or Close")
    }
    /// Polls without a fixed sleep: fails with `message` if `condition` is not met within 5 seconds.
    @MainActor static func waitUntil(_ condition: () -> Bool, _ message: String) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline { await Task.yield() }
        try check(condition(), message)
    }
    /// Preview waits off the main actor for a fresh model check before the edit starts.
    @MainActor static func preview(_ vm: ViewModelDouble) async {
        vm.generateImageEdit()
        let deadline = Date().addingTimeInterval(15)
        while vm.imageEditor?.startWaitsForModelCheck == true && Date() < deadline { await Task.yield() }
    }
    @MainActor static func settle(_ vm: ViewModelDouble) async throws {
        let deadline = Date().addingTimeInterval(15)
        while vm.isBusy && Date() < deadline { await Task.yield() }
        try check(!vm.isBusy, "asynchronous edit did not finish")
    }
    @MainActor static func fixture(tier: ModelTier = .klein4B, admitted: Bool = true, texturedColor: Bool = false) async throws -> (ViewModelDouble, [UInt8]) {
        // A small off-centre selection must not turn a full-image instruction
        // result into a padded crop during request or final compositing.
        let w = 400, h = 320
        let background: [UInt8] = [40, 65, 35, 255]
        var bytes = Array(repeating: background, count: w * h).flatMap { $0 }
        var mask = ImageEditMask(width: w, height: h)
        for y in 40..<88 { for x in 40..<112 {
            let p = y * w + x; mask.values[p] = 255
            if texturedColor {
                let shade = (x + y) % 35
                bytes[p * 4] = UInt8(110 + shade); bytes[p * 4 + 1] = UInt8(90 + shade); bytes[p * 4 + 2] = UInt8(70 + shade)
            } else {
                bytes[p * 4] = 8; bytes[p * 4 + 1] = 12; bytes[p * 4 + 2] = 15
            }
        } }
        bytes[(64 * w + 80) * 4 + 3] = 177
        bytes[(220 * w + 320) * 4 + 3] = 92
        let session = try ImageEditSession(image: image(bytes, w, h), generationID: nil,
            sourceName: nil, sourceTier: tier, canUse9BEdits: admitted, editSeed: 31)
        session.changeSelection(mask)
        await session.waitForMaskRefresh()
        let vm = ViewModelDouble(); vm.imageEditor = session
        vm.onGenerationsDeleted = { _, _ in vm.notificationCount += 1 }
        return (vm, bytes)
    }
    @MainActor static func bottomRightFixture(selectionOrigin: Int = 860) async throws -> ViewModelDouble {
        let w = 1024, h = 1024
        var bytes = Array(repeating: [UInt8](arrayLiteral: 40, 65, 35, 255), count: w * h).flatMap { $0 }
        var mask = ImageEditMask(width: w, height: h)
        for y in selectionOrigin..<(selectionOrigin + 40) { for x in selectionOrigin..<(selectionOrigin + 40) {
            let p = y * w + x; mask.values[p] = 255
            bytes[p * 4] = 8; bytes[p * 4 + 1] = 12; bytes[p * 4 + 2] = 15
        } }
        let session = try ImageEditSession(image: image(bytes, w, h), generationID: nil,
            sourceName: nil, sourceTier: .klein4B, canUse9BEdits: true, editSeed: 31)
        session.changeSelection(mask)
        await session.waitForMaskRefresh()
        let vm = ViewModelDouble(); vm.imageEditor = session
        return vm
    }
    @MainActor static func objectSelectionChecks() async throws {
        let (vm, _) = try await fixture()
        let session = vm.imageEditor!
        session.tool = .object
        let part = session.mask, whole = part.expanded(by: 8)
        let point = CGPoint(x: 0.19, y: 0.2)
        let responses = ImageObjectSelection.responses
        responses.configure(part: part, whole: whole)
        func settleSelection() async throws {
            let deadline = Date().addingTimeInterval(5)
            while session.selecting && Date() < deadline { await Task.yield() }
            try check(!session.selecting, "asynchronous object click did not finish")
        }
        func awaitSelectionStart() async throws {
            let deadline = Date().addingTimeInterval(5)
            while responses.calls.isEmpty && Date() < deadline { await Task.yield() }
            try check(!responses.calls.isEmpty, "object selection did not start")
        }
        vm.selectEditObject(at: point)
        vm.selectEditObject(at: point) // A second event during inference is locked.
        try await settleSelection()
        try check(responses.calls == [false] && session.mask.values == part.values,
                  "initial click failed to route to part or allowed overlapping selection tasks")
        session.removalNamingRevision = session.revision; session.removalObjectName = "cat"
        vm.selectEditObject(at: point)
        try await settleSelection()
        try check(responses.calls == [false, true] && session.mask.values == whole.values
                  && session.suggestedRemovalObject == nil,
                  "repeat click did not grow to whole or preserved a stale removal name")
        vm.selectEditObject(at: point, shift: true)
        try await settleSelection()
        try check(responses.calls == [false, true, false] && session.mask.values == part.values,
                  "Shift-repeat did not shrink a whole-object selection")
        session.clearSelection()
        await session.waitForMaskRefresh()
        vm.selectEditObject(at: point, shift: true)
        try await settleSelection()
        try check(responses.calls.last == true && session.mask.values == whole.values,
                  "Shift-click at a fresh spot did not start with the whole object")
        session.tool = .protect
        vm.selectEditObject(at: point)
        try await settleSelection()
        try check(responses.calls.last == true && whole.values.indices.allSatisfy {
            whole.values[$0] <= 2 || session.protection.values[$0] == 255
        }, "Protect stopped at a local part instead of protecting the whole object")
        session.clearSelection(); session.tool = .object
        await session.waitForMaskRefresh()

        // Manual hair selection must not invoke the automatic Object service.
        session.mode = .recolor; session.recolorSubject = .hair; session.tool = .brush
        responses.configure(part: part, whole: whole)
        session.stroke([CGPoint(x: 0.6, y: 0.6), CGPoint(x: 0.7, y: 0.65)])
        await session.waitForMaskRefresh()
        try check(!session.mask.isEmpty && responses.calls.isEmpty && vm.engine.calls.isEmpty,
                  "manual Hair brush failed or invoked selection/generation")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.mask.isEmpty, "manual hair stroke undo did not restore the empty selection")
        session.tool = .rectangle
        session.stroke([CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.3, y: 0.35)])
        await session.waitForMaskRefresh()
        let manualArea = session.mask.values
        try check(manualArea[64 * 400 + 80] == 255 && manualArea[300 * 400 + 350] == 0
                  && responses.calls.isEmpty && vm.engine.calls.isEmpty,
                  "manual Hair Area did not preserve its explicit bounds or invoked automatic selection")
        session.tool = .erase
        session.stroke([CGPoint(x: 0.2, y: 0.2)])
        await session.waitForMaskRefresh()
        try check(session.mask.values[64 * 400 + 80] == 0 && responses.calls.isEmpty,
                  "manual Hair subtraction was replaced by automatic selection")
        session.undoSelection()
        await session.waitForMaskRefresh()
        try check(session.mask.values == manualArea, "manual Hair Area correction could not be undone")
        session.mode = .modify; session.tool = .object; session.clearSelection()
        await session.waitForMaskRefresh()

        for staleError in [false, true] {
            responses.configure(part: part, whole: whole, wait: true, fails: staleError)
            defer { responses.finish() }
            vm.selectEditObject(at: point)
            try await awaitSelectionStart()
            var maintenanceBlocked = false
            do { let lease = try AppOperationGate.shared.beginMaintenance(); lease.finish() }
            catch AppOperationGate.AdmissionError.busy { maintenanceBlocked = true }
            session.changeSelection(whole)
            await session.waitForMaskRefresh()
            responses.finish()
            try await settleSelection()
            try check(maintenanceBlocked && session.mask.values == whole.values && session.error == nil,
                      "selection lost operation admission or stale success/error changed the new selection")
        }
        responses.configure(part: part, whole: whole, wait: true)
        defer { responses.finish() }
        vm.selectEditObject(at: point)
        try await awaitSelectionStart()
        vm.privacyRevision += 1
        responses.finish()
        try await settleSelection()
        try check(session.mask.isEmpty && session.error == nil,
                  "object selection was published after the privacy revision changed")
        try check(vm.engine.calls.isEmpty && vm.store.calls == 0,
                  "selection unexpectedly invoked generation or persistence")
    }

    @MainActor static func selectionModelUnloadChecks() async throws {
        let model = ImagePromptedSegmentation.shared
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline { await Task.yield() }
            try check(condition(), "model unload did not complete")
        }
        let (vm, _) = try await fixture()
        model.setAvailable(true)
        vm.prepareImageObjectSelection()
        try await waitFor { model.isResident }
        try check(vm.engine.calls.isEmpty && vm.store.calls == 0,
                  "post-install selection preparation invoked image generation or persisted user data")
        model.setAvailable(false)
        vm.isModelLoaded = true; vm.residentTier = .klein4B
        model.setResident(true)
        vm.freeMemory()
        try await waitFor { vm.statusMessage == "Memory freed" }
        try check(!model.isResident && !vm.isModelLoaded && vm.residentTier == nil,
                  "Generate free-memory kept the optional segmentation model resident")
        model.setResident(true); vm.engine.canFreeMemory = false
        vm.freeMemory()
        try await waitFor { vm.statusMessage == "Generation in progress — unload deferred." }
        try check(model.isResident, "Generate unloaded optional model despite engine refusal")

        let system = SystemUnloadDouble()
        var refreshed = false
        system.onModelStateChange = { refreshed = true }
        system.freeMemory()
        try await waitFor { refreshed }
        try check(!model.isResident && system.lastAction?.isError == false,
                  "System free-memory kept the optional segmentation model resident")
        refreshed = false; model.setResident(true); system.engine.canFreeMemory = false
        system.freeMemory()
        try await waitFor { refreshed }
        try check(model.isResident && system.lastAction?.isError == true,
                  "System unloaded optional model despite engine refusal")

        // Any unload released the helper while an editor stays open: the next click prepares it again.
        let (reopened, _) = try await fixture()
        let clicked = reopened.imageEditor!
        clicked.tool = .object
        ImageObjectSelection.responses.configure(part: clicked.mask, whole: clicked.mask.expanded(by: 8))
        model.setAvailable(true); model.setResident(false)
        reopened.selectEditObject(at: CGPoint(x: 0.19, y: 0.2))
        try await waitFor { !clicked.selecting && model.isResident }
        try check(model.isResident, "a click on a released selection model did not prepare it again")
        // A package that resolves but never prepares is not recompiled on every click.
        model.setFailsPreparation(true)
        reopened.freeMemory()   // a release the next click may answer once
        try await waitFor { reopened.statusMessage == "Memory freed" && !model.isResident }
        let before = model.preparationCount
        for _ in 0..<3 {
            reopened.selectEditObject(at: CGPoint(x: 0.19, y: 0.2))
            try await waitFor { !clicked.selecting }
            for _ in 0..<50 { await Task.yield() }
        }
        try check(model.preparationCount - before == 1, "every click started another preparation of a broken selection model")
        model.setFailsPreparation(false)
        model.setAvailable(false)
        model.unload()
        print("PASS: post-install selection warmup without editor reopen; exact Generate/System free-memory methods release optional selection models only after successful engine unload")
    }

    @MainActor static func editorOrderingAndNamingChecks() async throws {
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !condition() && Date() < deadline { await Task.yield() }
            try check(condition(), "editor race fixture did not reach its checkpoint")
        }
        let (vm, _) = try await fixture()
        let original = vm.imageEditor!.current.image
        let delayed = ImageLoadGate(image: original)
        vm.loadSyntheticEditor { try delayed.load() }
        let oldRequest = vm.pendingSyntheticLoad!
        try await waitUntil { delayed.hasStarted }
        vm.openImageEditor(image: original, id: nil, name: nil)
        let newer = vm.imageEditor!
        newer.prompt = "newer editor text"
        delayed.finish(); await oldRequest.value
        try check(vm.imageEditor?.id == newer.id && newer.prompt == "newer editor text",
            "late file load replaced a newer direct editor")

        let earlier = ImageLoadGate(image: original)
        vm.loadSyntheticEditor { try earlier.load() }
        let earlierRequest = vm.pendingSyntheticLoad!
        try await waitUntil { earlier.hasStarted }
        vm.loadSyntheticEditor { original }
        await vm.pendingSyntheticLoad?.value
        let fastID = vm.imageEditor!.id
        earlier.finish(); await earlierRequest.value
        try check(vm.imageEditor?.id == fastID, "slower photo replaced the newer photo request")

        let failed = ImageLoadGate(image: original, fail: true)
        vm.loadSyntheticEditor { try failed.load() }
        let dismissedRequest = vm.pendingSyntheticLoad!
        try await waitUntil { failed.hasStarted }
        vm.imageEditor = nil
        vm.errorMessage = nil
        failed.finish(); await dismissedRequest.value
        try check(vm.imageEditor == nil && vm.errorMessage == nil,
            "dismissed editor reopened or published a retired file-read error")

        let firstOwner = vm.beginSyntheticEditorOperation()
        let secondOwner = vm.beginSyntheticEditorOperation()
        vm.progress = 0.5
        vm.finishSyntheticEditorOperation(firstOwner)
        try check(vm.isBusy && vm.progress == 0.5 && vm.armedQueueRestarts == 0,
            "old editor cleanup cleared another operation's busy/progress state")
        vm.finishSyntheticEditorOperation(secondOwner)
        try check(!vm.isBusy && vm.armedQueueRestarts == 1,
            "current editor completion failed to retry the armed handoff")

        let (names, _) = try await fixture()
        names.imageEditor!.mode = .remove
        await names.imageEditor!.waitForMaskRefresh()
        let shared = NamingGate()
        names.imageEditObjectName = { _, _ in shared.identify() }
        let hint = Task { @MainActor in await names.refreshImageEditRemovalName() }
        try await waitUntil { shared.hasStarted }
        let preview = Task { @MainActor in await names.refreshImageEditRemovalName() }
        await Task.yield(); await Task.yield()
        let calls = shared.calls
        // Signal twice so an incorrect duplicate implementation cannot hang.
        shared.finish(); shared.finish()
        await hint.value; await preview.value
        try check(calls == 1 && shared.calls == 1 && names.imageEditor!.suggestedRemovalObject == "cat",
            "hint and Preview launched duplicate classifiers for one revision")

        names.imageEditor!.changeSelection(names.imageEditor!.mask)
        await names.imageEditor!.waitForMaskRefresh()
        let cancelled = CancellableNamingGate()
        names.imageEditObjectName = { _, _ in try cancelled.identify() }
        let task = Task { @MainActor in await names.refreshImageEditRemovalName() }
        try await waitUntil { cancelled.hasStarted }
        task.cancel()
        try await waitUntil { cancelled.hasStopped }
        await task.value
        let maintenance = try AppOperationGate.shared.beginMaintenance()
        maintenance.finish()
        try check(names.imageEditor!.suggestedRemovalObject == nil,
            "cancelled classifier published a name or retained its operation lease")
        print("PASS: editor load ordering/dismissal/error ownership, busy-owner cleanup, naming deduplication and actual worker cancellation")
    }

    @MainActor static func residencyChecks() async throws {
        func waitFor(_ condition: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while await !condition() && Date() < deadline { await Task.yield() }
            try check(await condition(), "model-state sync did not reach its probe")
        }
        // A 4B→9B→4B switch: the 9B sync resumes after the newer 4B one finished.
        let overlapping = ResidencySyncDouble()
        await overlapping.engine.load(.klein4B)
        overlapping.tier = .klein9B
        await overlapping.engine.holdNextProbe()
        let older = Task { await overlapping.syncModelState() }
        try await waitFor { await overlapping.engine.isHolding }
        overlapping.tier = .klein4B
        await overlapping.syncModelState()
        try check(overlapping.isModelLoaded && overlapping.residentTier == .klein4B, "current sync did not report the resident model")
        await overlapping.engine.releaseProbe()
        await older.value
        try check(overlapping.isModelLoaded && overlapping.residentTier == .klein4B,
                  "an older model-state sync overwrote the newer residency")
        // After a 9B render the engine keeps its ~18 GB transformer: the pill must say so.
        let nine = ResidencySyncDouble()
        await nine.engine.load(.klein9B)
        nine.tier = .klein9B
        await nine.syncModelState()
        try check(nine.isModelLoaded && nine.residentTier == .klein9B, "the status pill reported a resident 9B model as not loaded")
        await nine.engine.load(nil)
        await nine.syncModelState()
        try check(!nine.isModelLoaded && nine.residentTier == nil, "the status pill reported an unloaded model as resident")
        print("PASS: exact model-state sync publishes only its newest snapshot and reports a retained 9B transformer")

        // A connected part that moved or whose disk is unplugged is named with its reason, not as a download.
        let moved = ResidencySyncDouble()
        moved.restoredModelSelection = .init()   // its parts resolve only through the explained check
        for problem in [ModelConnectionProblem.disk("Models SSD"), .folder] {
            ModelsLibrary.regionParts.setUnavailable(problem)
            await moved.syncModelState()
            try check(moved.generationPartUnavailable && moved.generationPartIssue != nil
                      && moved.generationPartDiskMissing == (problem == .disk("Models SSD")),
                      "the Generate canvas lost why a connected part is unavailable (\(problem))")
        }
        // Without a pinned recipe each part is checked on its own: a moved part is named even when
        // the transformer before it in the bundle was never connected.
        let segmentationAvailable = ImagePromptedSegmentation.shared.isAvailable
        ImagePromptedSegmentation.shared.setAvailable(false)   // every part fails to resolve
        moved.restoredModelSelection = nil
        ModelsLibrary.regionParts.setUnavailable(.folder)
        await moved.syncModelState()
        try check(moved.generationPartUnavailable && moved.generationPartIssue != nil && !moved.generationPartDiskMissing,
                  "a moved part beside a missing one was not named")
        ImagePromptedSegmentation.shared.setAvailable(segmentationAvailable)
        moved.restoredModelSelection = .init()
        ModelsLibrary.regionParts.setUnavailable(nil)
        ModelsLibrary.regionParts.setMissing(true)
        await moved.syncModelState()
        try check(moved.generationPartIssue == nil && !moved.generationPartDiskMissing,
                  "a never-connected part was reported as an unavailable connection")
        ModelsLibrary.regionParts.setMissing(false)
        print("PASS: the Generate canvas names an unavailable connected part and its reason; a missing one stays a download")

        let selectionModel = ImagePromptedSegmentation.shared
        selectionModel.setResident(true)
        let idle = IdleUnloadDouble()
        await idle.engine.load(.klein4B)
        idle.arm()
        await idle.idleUnloadTask?.value
        try check(await !idle.engine.isLoaded && !idle.isModelLoaded && idle.residentTier == nil,
                  "idle unload did not free the engine")
        try check(!selectionModel.isResident, "idle unload kept the object-selection model resident")

        // An open editor keeps its object-selection model: its clicks don't reset the timer.
        selectionModel.setResident(true)
        let editing = IdleUnloadDouble()
        editing.imageEditor = NSObject()
        await editing.engine.load(.klein4B)
        editing.arm()
        await editing.idleUnloadTask?.value
        try check(await !editing.engine.isLoaded && !editing.isModelLoaded, "idle unload with an open editor kept the engine")
        try check(selectionModel.isResident, "idle unload took the object-selection model from an open editor")

        // A render and an editor that start while the helper is being released own the state.
        let raced = IdleUnloadDouble()
        await raced.engine.load(.klein4B)
        selectionModel.holdNextUnload()
        raced.arm()
        let deadline = Date().addingTimeInterval(5)
        while !selectionModel.isUnloading && Date() < deadline { await Task.yield() }
        try check(selectionModel.isUnloading, "idle unload did not reach the helper release")
        raced.idleUnloadTask?.cancel()                   // generate() cancels the timer,
        raced.generationEpoch += 1; raced.isBusy = true  // then runOne starts the render
        raced.imageEditor = NSObject()                   // and an editor opens meanwhile
        selectionModel.releaseUnload()
        await raced.idleUnloadTask?.value
        try check(raced.statusMessage.isEmpty && raced.isModelLoaded && raced.residentTier == .klein4B,
                  "a render started during the idle release was reported as auto-unloaded")
        try check(raced.preparations == 0, "work that started during the idle release did not own the selection model")

        // Closing the editor that kept the model after the idle unload releases it.
        func waitFor(_ failure: String, _ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !ready() && Date() < deadline { await Task.yield() }
            try check(ready(), failure)
        }
        selectionModel.setResident(true)   // the shared helper; the race above released it
        editing.imageEditor = nil
        try await waitFor("closing the editor after the idle unload left the selection model loaded") { !selectionModel.isResident }

        // An editor opened during the release (no render): prepared at once, released when closed.
        selectionModel.setResident(true)
        let opened = IdleUnloadDouble()
        await opened.engine.load(.klein4B)
        selectionModel.holdNextUnload()
        opened.arm()
        let openDeadline = Date().addingTimeInterval(5)
        while !selectionModel.isUnloading && Date() < openDeadline { await Task.yield() }
        opened.imageEditor = NSObject()
        selectionModel.releaseUnload()
        await opened.idleUnloadTask?.value
        try check(opened.preparations == 1 && !opened.isModelLoaded, "an editor opened during the idle release was left without its selection model")
        selectionModel.setResident(true)   // its preparation finished
        opened.imageEditor = nil
        try await waitFor("closing an editor opened during the idle release left the selection model loaded") { !selectionModel.isResident }

        // With the engine loaded again when the editor closes, its own idle timer decides later.
        selectionModel.setResident(true)
        let rendered = IdleUnloadDouble()
        rendered.imageEditor = NSObject()
        await rendered.engine.load(.klein4B)
        rendered.arm()
        await rendered.idleUnloadTask?.value
        await rendered.engine.load(.klein4B)
        rendered.imageEditor = nil
        for _ in 0..<50 { await Task.yield() }
        try check(selectionModel.isResident, "closing the editor unloaded the selection model under a resident engine")
        selectionModel.setResident(false)
        print("PASS: exact idle unload releases the engine and the optional object-selection model")
        print("PASS: idle unload leaves an open editor its selection model and yields to work started during the release")
    }

    @MainActor static func run() async throws {
        try await residencyChecks()
        try await editorOrderingAndNamingChecks()
        try await selectionModelUnloadChecks()
        try await objectSelectionChecks()
        // The background UI hint must hold data admission while it reads pixels,
        // and a late result must not name a changed selection.
        let (namingRace, _) = try await fixture()
        namingRace.imageEditor!.mode = .remove
        await namingRace.imageEditor!.waitForMaskRefresh()
        let namingGate = NamingGate()
        namingRace.imageEditObjectName = { _, _ in namingGate.identify() }
        let namingTask = Task { @MainActor in await namingRace.refreshImageEditRemovalName() }
        let namingDeadline = Date().addingTimeInterval(5)
        while !namingGate.hasStarted && Date() < namingDeadline { await Task.yield() }
        try check(namingGate.hasStarted, "background local naming did not start")
        var namingBlockedMaintenance = false
        do { let lease = try AppOperationGate.shared.beginMaintenance(); lease.finish() }
        catch AppOperationGate.AdmissionError.busy { namingBlockedMaintenance = true }
        let oldNamingSelection = namingRace.imageEditor!.mask
        namingRace.imageEditor!.changeSelection(oldNamingSelection)
        await namingRace.imageEditor!.waitForMaskRefresh()
        namingGate.finish(); await namingTask.value
        try check(namingBlockedMaintenance && namingRace.imageEditor!.suggestedRemovalObject == nil,
                  "local naming does not hold data admission or publishes a stale object name")
        let namingMaintenance = try AppOperationGate.shared.beginMaintenance()
        await namingRace.imageEditor?.waitForMaskRefresh(); await preview(namingRace); try await settle(namingRace)
        try check(namingRace.imageEditor!.error != nil && namingRace.engine.calls.isEmpty,
                  "naming admission failure recurses into generation during maintenance")
        namingMaintenance.finish()

        let (lateNaming, _) = try await fixture()
        lateNaming.imageEditor!.mode = .remove
        await lateNaming.imageEditor!.waitForMaskRefresh()
        let lateGate = NamingGate()
        lateNaming.imageEditObjectName = { _, _ in lateGate.identify() }
        await lateNaming.imageEditor?.waitForMaskRefresh(); await preview(lateNaming)
        let lateDeadline = Date().addingTimeInterval(5)
        while !lateGate.hasStarted && Date() < lateDeadline { await Task.yield() }
        try check(lateGate.hasStarted, "Preview local naming did not start")
        lateNaming.generationEpoch += 1 // a newer operation owns the VM busy state
        lateGate.finish()
        while lateNaming.imageEditor!.busy && Date() < lateDeadline { await Task.yield() }
        try check(!lateNaming.imageEditor!.busy && lateNaming.isBusy && lateNaming.engine.calls.isEmpty,
                  "late naming callback clears a newer operation's busy state")
        lateNaming.isBusy = false

        let (namedRemoval, _) = try await fixture()
        namedRemoval.imageEditor!.mode = .remove
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        namedRemoval.imageEditObjectName = { _, _ in "cat" }
        await namedRemoval.imageEditor?.waitForMaskRefresh(); await preview(namedRemoval); try await settle(namedRemoval)
        try check(namedRemoval.engine.calls.first?.request.prompt.contains("Remove the cat") == true,
                  "empty Remove description ignores the locally identified object")
        namedRemoval.imageEditor!.reject()
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        namedRemoval.imageEditor!.prompt = "the cushion"
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        await namedRemoval.imageEditor?.waitForMaskRefresh(); await preview(namedRemoval); try await settle(namedRemoval)
        try check(namedRemoval.engine.calls.last?.request.prompt.contains("Remove the cushion") == true,
                  "local object naming overrides the user's description")
        namedRemoval.imageEditor!.reject()
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        namedRemoval.imageEditor!.prompt = ""
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        namedRemoval.imageEditObjectName = { _, _ in "egg" }
        let namedSelection = namedRemoval.imageEditor!.mask
        namedRemoval.imageEditor!.changeSelection(namedSelection)
        await namedRemoval.imageEditor!.waitForMaskRefresh()
        try check(namedRemoval.imageEditor!.suggestedRemovalObject == nil,
                  "a changed selection retains the previous object's name")
        namedRemoval.imageEditor!.automaticRetries = true
        namedRemoval.engine.outputImage = namedRemoval.imageEditor!.current.image
        let priorNamedCalls = namedRemoval.engine.calls.count
        await namedRemoval.imageEditor?.waitForMaskRefresh(); await preview(namedRemoval); try await settle(namedRemoval)
        let namedAttempts = namedRemoval.engine.calls.dropFirst(priorNamedCalls)
        try check(namedAttempts.count == 3 && namedAttempts.allSatisfy { $0.request.prompt.contains("Remove the egg") }
                  && namedRemoval.imageEditor!.suggestedRemovalObject == "egg",
                  "Remove retry/fallback or editor hint loses the current locally identified name")

        let (wording, _) = try await fixture()
        wording.imageEditor!.mode = .remove
        await wording.imageEditor!.waitForMaskRefresh()
        wording.imageEditor!.verificationIssue = .retainedObjectStructure
        try check(wording.imageEditor!.resultMessage == nil, "a message was shown without a preview")

        let (lowMemory, _) = try await fixture()
        lowMemory.ramGB = 16
        lowMemory.imageEditor!.mode = .remove
        await lowMemory.imageEditor!.waitForMaskRefresh()
        await lowMemory.imageEditor?.waitForMaskRefresh(); await preview(lowMemory); try await settle(lowMemory)
        try check(lowMemory.engine.calls.isEmpty && lowMemory.imageEditor!.candidate == nil
                  && lowMemory.imageEditor!.error != nil,
                  "4B editing below measured RAM floor is blocked before rendering")

        for tier in [ModelTier.klein4B, .klein9B] {
            let (availability, _) = try await fixture(tier: tier, admitted: true)
            let session = availability.imageEditor!
            session.mode = .remove
            await session.waitForMaskRefresh()
            session.changeSelection(ImageEditMask(width: session.mask.width, height: session.mask.height))
            await session.waitForMaskRefresh()
            let sessionID = session.id
            let originalPrompt = session.prompt
            availability.imageEditModelSelection = { _, _ in throw ModelPartUnavailableError(download: .encoder) }
            availability.refreshImageEditAvailability()
            await availability.pendingAvailability?.value
            try check(session.modelAvailabilityIssue != nil && session.canFindModelFolder
                      && availability.imageEditMissingModelPart == .encoder && availability.engine.calls.isEmpty,
                "missing edit components are exposed before selection or Preview")
            availability.imageEditModelSelection = { selectedTier, quality in
                guard quality == (selectedTier == .klein9B ? .compact : .better) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return .init()
            }
            for memory in [16, 23, 24, 31, 32] {
                availability.ramGB = memory
                availability.refreshImageEditAvailability()
                await availability.pendingAvailability?.value
                try check((session.modelAvailabilityIssue == nil) == (memory >= (tier == .klein9B ? 32 : 24)),
                    "edit admission follows measured RAM floor and required quality")
            }
            availability.ramGB = 32
            availability.refreshImageEditAvailability()
            await availability.pendingAvailability?.value
            try check(availability.imageEditor?.id == sessionID && session.prompt == originalPrompt
                      && session.modelAvailabilityIssue == nil && availability.imageEditMissingModelPart == nil,
                      "repair did not clear the warning in the original editor")
        }
        try await checkEditorDefaultsToAppModel()
        try await checkEditorModelRaces()
        try await checkEditSteps()
        try await checkAvailabilityOffMain()
        try await checkEditorFolderRepair()
        try await checkRegionFolderRepair()
        try await checkPreviewWaitsOffMain()
        for mode in [ImageEditSession.Mode.remove, .replace, .add, .modify] {
            let (vm, bytes) = try await fixture()
            let session = vm.imageEditor!
            session.mode = mode
            await session.waitForMaskRefresh()
            session.prompt = mode == .remove ? "" : "a neutral surface"
            await session.waitForMaskRefresh()
            let mask = session.effectiveMask
            let generationMask = session.generationMask
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
            try check(session.error == nil && session.candidate != nil && vm.engine.calls.count == 1,
                      "production VM failed to create a generated candidate")
            let call = vm.engine.calls[0]
            try check(call.request.width * call.request.height >= Int(Double(1024 * 1024) * 0.94),
                      "production VM discarded the near1MP working canvas")
            try check(call.isLocalEdit && call.request.steps == 4 && !call.request.upsamplePrompt,
                      "instruction editing bypasses local admission or four-step policy")
            let prepared = try ImageEditPreparedContext(source: session.current.raster,
                generationMask: generationMask, operation: ImageEditOperation(rawValue: mode.rawValue)!,
                maximumArea: vm.maxGenArea, maskedFallback: false)
            try check(call.mask == nil && call.options == nil
                      && call.request.width == prepared.renderWidth && call.request.height == prepared.renderHeight,
                      "instruction edit must use untouched focused context without a model mask")
            try check(try ImageEditRaster(call.reference).pixels == prepared.reference.pixels,
                      "production VM does not pass prepared source conditioning")
            let receipt = session.candidate!.replay.localEdit!
            let displayedHash = SHA256.hash(data: Data(session.effectiveMask.values))
                .map { String(format: "%02x", $0) }.joined()
            try check(receipt.maskSHA256 == displayedHash,
                      "preview support differs from the final composite receipt")
            let displayedAlpha = session.maskImage!.dataProvider!.data! as Data
            try check(session.maskImage!.width == session.current.raster.width
                      && session.maskImage!.height == session.current.raster.height
                      && session.effectiveMask.values.indices.allSatisfy {
                          displayedAlpha[$0 * 4 + 3] == session.effectiveMask.values[$0]
                      }, "preview overlay does not display the final full-resolution alpha")
            try check(receipt.generationMaskSHA256 == nil && receipt.editStrength == 1,
                      "instruction edit receipt must have full strength and no denoising mask")
            try check(receipt.renderWidth == call.request.width && receipt.renderHeight == call.request.height,
                      "receipt loses the actual working resolution")
            try check(receipt.method == "instruction-generation-alpha-v6",
                      "edit receipt misidentifies the applied composite")
            for i in mask.values.indices {
                try check(session.candidate!.raster.pixels[i * 4 + 3] == bytes[i * 4 + 3],
                          "production composite changed source alpha")
            }
            for i in mask.values.indices where mask.values[i] == 0 {
                try check(Array(session.candidate!.raster.pixels[i * 4..<i * 4 + 4]) == Array(bytes[i * 4..<i * 4 + 4]),
                          "production compositing changes exterior pixels")
            }
            if mode == .remove {
                try check(receipt.referenceConditioning == (prepared.crop.width == session.current.raster.width
                    && prepared.crop.height == session.current.raster.height ? "original-full-image" : "original-selection-context") && call.mask == nil
                          && prepared.instructionContentBounds != nil,
                          "native removal instruction lost the original reference or acquired a model mask")
                let expectedReference = try session.current.raster.cropped(to: prepared.crop).letterboxedInstructionReference(
                    canvasWidth: call.request.width, canvasHeight: call.request.height)
                try check(prepared.reference.pixels == expectedReference.raster.pixels,
                          "full instruction reference was erased or stretched")
            }
            session.reject()
            await session.waitForMaskRefresh()
            try check(session.candidate == nil && session.effectiveMask.values == mask.values,
                      "rejecting preview retains candidate-dependent support")
        }
        // A generated object that crosses the growth bound must reach the UI
        // as a warning, and the preview overlay must show the support actually
        // used for this candidate. Reject restores the editable selection.
        do {
            let (vm, _) = try await fixture(), session = vm.imageEditor!
            session.mode = .add; session.prompt = "a long yellow ribbon"
            await session.waitForMaskRefresh()
            let initialSupport = session.effectiveMask
            let source = session.current.raster
            var extended = source
            for y in 52..<78 { for x in 40..<300 {
                let p = (y * source.width + x) * 4
                extended.pixels[p] = 224; extended.pixels[p + 1] = 168; extended.pixels[p + 2] = 32
            } }
            let prepared = try ImageEditPreparedContext(source: source, generationMask: session.generationMask,
                operation: .modify, maximumArea: vm.maxGenArea, maskedFallback: false)
            vm.engine.outputImage = try extended.cropped(to: prepared.crop).letterboxedInstructionReference(
                canvasWidth: prepared.renderWidth, canvasHeight: prepared.renderHeight).raster.image()
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
            try check(session.error == nil && session.candidate?.boundaryRisk == true,
                      "instruction continuation warning does not reach the preview")
            try check(initialSupport.values.indices.contains {
                initialSupport.values[$0] == 0 && session.effectiveMask.values[$0] > 0
            }, "preview does not expose the bounded candidate continuation")
            let displayedHash = SHA256.hash(data: Data(session.effectiveMask.values))
                .map { String(format: "%02x", $0) }.joined()
            try check(displayedHash == session.candidate?.replay.localEdit?.maskSHA256,
                      "grown preview support differs from final composite")
            session.reject()
            await session.waitForMaskRefresh()
            try check(session.effectiveMask.values == initialSupport.values,
                      "rejecting an extended object keeps its grown preview support")
        }
        // The near-native canvas expands to the full frame. Its bottom-right
        // selection must be described as lower right, not as centre of a local crop.
        for mode in [ImageEditSession.Mode.remove, .replace, .add, .modify, .recolor] {
            let vm = try await bottomRightFixture(), session = vm.imageEditor!
            session.mode = mode
            await session.waitForMaskRefresh()
            session.prompt = mode == .remove || mode == .recolor ? "" : mode == .add ? "a small bowl" : "a neutral surface"
            await session.waitForMaskRefresh()
            let selection = session.mask, generation = session.generationMask, source = session.current.raster
            let area = ImageEditModelPolicy.maximumArea(for: session.replacementTier,
                installedLimit: vm.maxGenArea)
            let prepared = try ImageEditPreparedContext(source: source, generationMask: generation,
                operation: ImageEditOperation(rawValue: mode.rawValue) ?? .modify, maximumArea: area, maskedFallback: false)
            // Negative control: a fixed local crop with the obsolete 1024px context
            // extent (31 + 26 + 64), hard-coded so the continuation bound cannot move it.
            var obsoleteSupport = ImageEditMask(width: 1024, height: 1024)
            for y in 739..<1021 { for x in 739..<1021 { obsoleteSupport.values[y * 1024 + x] = 255 } }
            let obsolete = try ImageEditCrop(mask: obsoleteSupport)
            let fullMask = try selection.cropped(to: prepared.crop)
            let obsoleteMask = try selection.cropped(to: obsolete)
            try check(prepared.crop.x == 0 && prepared.crop.y == 0 && prepared.crop.width == 1024 && prepared.crop.height == 1024,
                      "near-native instruction fixture did not select full-frame preparation")
            try check(ImageEditVariantPolicy.materialInstruction(request: "surface", mask: obsoleteMask).contains("middle centre")
                      && ImageEditVariantPolicy.materialInstruction(request: "surface", mask: fullMask).contains("lower right"),
                      "instruction location regression fixture does not distinguish obsolete and actual crop")
            let expected: String
            switch mode {
            case .remove: expected = ImageEditVariantPolicy.removalInstruction(request: session.prompt, mask: fullMask)
            case .replace: expected = ImageEditVariantPolicy.replacementInstruction(request: session.prompt, mask: fullMask)
            case .add: expected = ImageEditAddition.instruction(session.prompt, mask: generation, crop: prepared.crop)
            case .recolor: expected = ImageEditVariantPolicy.recolorInstruction(target: session.recolorTarget, request: session.prompt, mask: fullMask)
            default: expected = ImageEditVariantPolicy.materialInstruction(request: session.prompt, mask: fullMask)
            }
            var changed = source
            for p in selection.values.indices where selection.values[p] > 0 {
                let rgb: [UInt8] = mode == .remove ? [40, 65, 35] : [170, 130, 90]
                for c in 0..<3 { changed.pixels[p * 4 + c] = rgb[c] }
            }
            vm.engine.outputImage = try changed.cropped(to: prepared.crop).letterboxedInstructionReference(
                canvasWidth: prepared.renderWidth, canvasHeight: prepared.renderHeight).raster.image()
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
            try check(session.error == nil && session.candidate != nil && vm.engine.calls.count == 1,
                      "near-native instruction-location case did not produce one accepted initial result")
            try check(vm.engine.calls[0].request.prompt == expected && expected.contains("lower right"),
                      "initial instruction location differs from actual prepared full-frame context")
        }
        // Fallback uses a focused crop, so rebuilding its base is observable.
        // Leave room for the complete bounded Replace support at the frame
        // edges: this subject is lower right in the full image and genuinely
        // centred in the focused fallback, even with the larger shape bound.
        for mode in [ImageEditSession.Mode.remove, .replace] {
            let vm = try await bottomRightFixture(selectionOrigin: 720), session = vm.imageEditor!
            session.automaticRetries = true
            session.mode = mode; session.prompt = mode == .remove ? "" : "a different neutral object"
            await session.waitForMaskRefresh()
            let selection = session.mask, protection = session.selectionProtection, source = session.current.raster
            let area = ImageEditModelPolicy.maximumArea(for: session.replacementTier, installedLimit: vm.maxGenArea)
            let initial = try ImageEditPreparedContext(source: source, generationMask: selection,
                operation: ImageEditOperation(rawValue: mode.rawValue) ?? .modify, maximumArea: area, maskedFallback: false)
            let generation = mode == .remove ? selection.removalRegion(softness: 12, protection: protection)
                : selection.replacementInstructionRegion(softness: 12, protection: protection)
            let fallback = try ImageEditPreparedContext(source: source, generationMask: generation,
                operation: ImageEditOperation(rawValue: mode.rawValue)!,
                maximumArea: ImageEditModelPolicy.maximumArea(for: session.replacementTier, installedLimit: vm.maxGenArea, maskedGeneration: true),
                maskedFallback: true)
            var changed = source
            for p in selection.values.indices where selection.values[p] > 0 {
                let rgb: [UInt8] = mode == .remove ? [40, 65, 35] : [170, 130, 90]
                for c in 0..<3 { changed.pixels[p * 4 + c] = rgb[c] }
            }
            let bad = try source.cropped(to: initial.crop).letterboxedInstructionReference(
                canvasWidth: initial.renderWidth, canvasHeight: initial.renderHeight).raster.image()
            vm.engine.outputImages = [bad, bad, try changed.cropped(to: fallback.crop).image()]
            let initialMask = try selection.cropped(to: initial.crop), fallbackMask = try selection.cropped(to: fallback.crop)
            let initialBase = mode == .remove ? ImageEditVariantPolicy.removalInstruction(request: session.prompt, mask: initialMask)
                : ImageEditVariantPolicy.replacementInstruction(request: session.prompt, mask: initialMask)
            let fallbackBase = mode == .remove ? ImageEditVariantPolicy.removalInstruction(request: session.prompt, mask: fallbackMask)
                : ImageEditVariantPolicy.replacementInstruction(request: session.prompt, mask: fallbackMask)
            let operation = ImageEditOperation(rawValue: mode.rawValue)!
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
            let calls = vm.engine.calls
            try check(calls.count == 3 && session.candidate != nil && !session.candidate!.instructionFailure,
                      "near-native location case did not recover after two rejected instruction attempts")
            try check(initialBase.contains("lower right") && fallbackBase.contains("middle centre") && initialBase != fallbackBase,
                      "fallback-location fixture does not distinguish actual local and initial full-frame contexts")
            try check(calls[0].request.prompt == initialBase
                      && calls[1].request.prompt == ImageEditInstructionVerificationPolicy.strongerInstruction(operation: operation, request: initialBase)
                      && calls[2].request.prompt == ImageEditInstructionVerificationPolicy.strongerInstruction(operation: operation, request: fallbackBase),
                      "initial/retry/fallback base instructions do not match their actual prepared crop")
            try check(calls[0].request.seed == 31 && calls[1].request.seed == 32 && calls[2].request.seed == 33
                      && calls[0].mask == nil && calls[1].mask == nil && calls[2].mask != nil && calls[2].options?.strength == 1,
                      "instruction-location fix changed recovery seed, denoising mask or strength")
        }
        // A rejected edit must stop after one expensive call by default and
        // reveal the actual reason. A stale previous-generation ETA must vanish.
        for mode in [ImageEditSession.Mode.replace, .remove] {
            let (vm, _) = try await fixture(), session = vm.imageEditor!
            session.mode = mode; session.prompt = "a different neutral object"
            await session.waitForMaskRefresh()
            vm.engine.outputImage = session.current.image
            try check(!session.automaticRetries, "expensive retries enabled without user choice")
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm)
            try check(vm.genStart == nil && vm.etaSeconds == nil, "edit inherited ordinary generation timer")
            vm.exerciseProgress(current: 3, total: 4)
            try check(vm.progress == 0.75 && vm.etaSeconds == nil, "edit shows stale completion estimate")
            try await settle(vm)
            try check(vm.engine.calls.count == 1 && session.candidate?.instructionFailure == true,
                      "rejected edit silently starts another render")
            try check(session.verificationIssue == .unchangedObject && session.verificationNearlyUnchanged == true
                      && session.resultMessage == .nothingChanged, "an unchanged edit was not reported as unchanged")
            vm.acceptImageEdit(); try await settle(vm)
            try check(vm.store.calls == 0, "unverified raw preview can be saved")
            vm.acceptImageEdit(allowUnverified: true); try await settle(vm)
            try check(vm.store.calls == 1 && vm.store.lastReplay?.localEdit?.savedUnverified == true
                      && vm.store.lastReplay?.localEdit?.verificationIssue == "unchangedObject"
                      && session.index == 1 && session.candidate == nil, "explicit unverified save lost receipt/history")
            let encoded = try JSONEncoder().encode(vm.store.lastReplay!)
            let decoded = try JSONDecoder().decode(GenerationReplay.self, from: encoded)
            try check(decoded.localEdit?.savedUnverified == true, "unverified receipt did not round trip")
            session.moveVersion(-1); try check(session.index == 0, "unverified undo failed")
            await session.waitForMaskRefresh()
            session.moveVersion(1); try check(session.index == 1, "unverified redo failed")
            await session.waitForMaskRefresh()
            try check(session.verificationIssue == nil, "stale verification reason survives acceptance")
        }
        do {
            let (vm, _) = try await fixture(), session = vm.imageEditor!
            session.mode = .replace; session.prompt = "a different neutral object"; session.automaticRetries = true
            await session.waitForMaskRefresh()
            var tiny = ImageEditMask(width: session.current.raster.width, height: session.current.raster.height)
            tiny.values[40 * tiny.width + 40] = 255
            session.changeSelection(tiny)
            await session.waitForMaskRefresh()
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
            try check(vm.engine.calls.count == 1 && session.verificationIssue == .insufficientEvidence,
                      "insufficient evidence triggers another expensive render")
        }
        // Ordinary generation must retain its own estimate after an edit.
        do {
            let vm = ViewModelDouble()
            vm.genStart = Date().addingTimeInterval(-40)
            vm.exerciseProgress(current: 2, total: 4)
            try check((vm.etaSeconds ?? 0) >= 40 && (vm.etaSeconds ?? 100) < 42,
                      "edit correction breaks ordinary generation estimate")
        }
        // Real CPU verification drives retry/fallback, including independently
        // assembled render geometry, attempted seeds, raw failure and save guard.
        for mode in [ImageEditSession.Mode.remove, .replace] {
            for scenario in ["retry", "fallback", "failure"] {
                let (vm, before) = try await fixture()
                let session = vm.imageEditor!
                session.automaticRetries = true
                var progressSamples: [Double] = []
                vm.engine.observeProgress = { progressSamples.append(vm.progress) }
                session.mode = mode; session.prompt = mode == .remove ? "" : "a different neutral object"
                var protected = session.protection
                protected.values[60 * 400 + 64] = 255
                session.changeSelection(session.mask, protection: protected)
                let selection = session.mask, protection = session.selectionProtection
                let source = session.current.raster
                var changed = source
                for p in selection.values.indices where selection.values[p] > 0 {
                    changed.pixels[p*4]=170;changed.pixels[p*4+1]=130;changed.pixels[p*4+2]=90
                }
                let initial = try ImageEditPreparedContext(source: source, generationMask: selection,
                    operation: ImageEditOperation(rawValue: mode.rawValue)!, maximumArea: vm.maxGenArea, maskedFallback: false)
                let bad = try source.cropped(to: initial.crop).letterboxedInstructionReference(canvasWidth: initial.renderWidth,
                    canvasHeight: initial.renderHeight).raster.image()
                let good = try changed.cropped(to: initial.crop).letterboxedInstructionReference(canvasWidth: initial.renderWidth,
                    canvasHeight: initial.renderHeight).raster.image()
                let generation = mode == .remove ? selection.removalRegion(softness: 12, protection: protection)
                    : selection.replacementInstructionRegion(softness: 12, protection: protection)
                let fallback = try ImageEditPreparedContext(source: source, generationMask: generation,
                    operation: ImageEditOperation(rawValue: mode.rawValue)!, maximumArea: vm.maxGenArea, maskedFallback: true)
                let badCrop = try source.cropped(to: fallback.crop).image()
                let goodCrop = try changed.cropped(to: fallback.crop).image()
                vm.engine.outputImages = scenario == "retry" ? [bad, good]
                    : [bad, bad, scenario == "fallback" ? goodCrop : badCrop]
                await vm.imageEditor?.waitForMaskRefresh(); await preview(vm); try await settle(vm)
                let count = scenario == "retry" ? 2 : 3
                try check(vm.engine.calls.count == count && session.candidate != nil && session.error == nil,
                          "instruction attempts do not stop at retry/fallback completion")
                let calls = vm.engine.calls
                try check(calls[0].request.seed == 31 && calls[1].request.seed == 32
                          && calls[0].mask == nil && calls[1].mask == nil
                          && calls[1].request.prompt == ImageEditInstructionVerificationPolicy.strongerInstruction(
                            operation: ImageEditOperation(rawValue: mode.rawValue)!, request: calls[0].request.prompt),
                          "retry lost stronger instruction/new seed/original reference")
                if count == 3 {
                    let fallbackMask = try selection.cropped(to: fallback.crop)
                    let fallbackBase = mode == .remove
                        ? ImageEditVariantPolicy.removalInstruction(request: session.prompt, mask: fallbackMask)
                        : ImageEditVariantPolicy.replacementInstruction(request: session.prompt, mask: fallbackMask)
                    let expectedFallback = ImageEditInstructionVerificationPolicy.strongerInstruction(
                        operation: ImageEditOperation(rawValue: mode.rawValue)!, request: fallbackBase)
                    try check(calls[2].request.seed == 33 && calls[2].mask != nil && calls[2].options?.strength == 1
                              && calls[2].request.prompt == expectedFallback
                              && calls[2].request.width == fallback.renderWidth && calls[2].request.height == fallback.renderHeight,
                              "masked fallback lost actual seed, instruction, render geometry or strength")
                    try check(try ImageEditRaster(calls[2].reference).pixels == fallback.reference.pixels,
                              "fallback does not use its masked-fallback preparation")
                }
                // Deliver stale callbacks after completion. They cannot update
                // progress or the finalized preview from an earlier attempt.
                for callback in vm.engine.stepCallbacks { callback(1, 99) }
                for _ in 0..<20 { await Task.yield() }
                try check(vm.renderSteps != 99 && vm.currentStep != 1 && session.progress == nil,
                          "stale attempt callback overwrites final preview")
                try check(zip(progressSamples, progressSamples.dropFirst()).allSatisfy { $0 <= $1 },
                          "overall retry progress moved backwards")
                try check(progressSamples.first == 1.0 / 12 && progressSamples.count == vm.engine.calls.count * 4,
                          "retry progress is not spread over three planned attempts")
                let candidate = session.candidate!
                if scenario == "failure" {
                    try check(candidate.instructionFailure && candidate.replay.localEdit != nil,
                              "unresolved edit loses its local receipt")
                    for pixel in selection.values.indices where selection.values[pixel] == 0 || protection.values[pixel] > 0 {
                        try check(candidate.raster.pixels[(pixel*4)..<(pixel*4+4)] == source.pixels[(pixel*4)..<(pixel*4+4)],
                                  "unverified preview changes pixels outside the selection")
                    }
                    vm.acceptImageEdit(); try await settle(vm)
                    session.accept(.init(id: UUID(), imageFileName: "blocked.png"))
                    try check(vm.store.calls == 0 && session.index == 0 && session.candidate != nil
                              && session.current.raster.pixels == before,
                              "raw failed preview can enter persistence or version history")
                    session.reject()
                    await session.waitForMaskRefresh()
                    try check(session.candidate == nil && session.mask.values == selection.values,
                              "rejecting failed preview loses selection")
                } else {
                    let receipt = candidate.replay.localEdit!
                    try check(!candidate.instructionFailure && candidate.seed == UInt64(30 + count)
                              && receipt.editSeed == candidate.seed && candidate.request.seed == candidate.seed
                              && receipt.renderWidth == calls.last!.request.width && receipt.renderHeight == calls.last!.request.height
                              && receipt.method == (scenario == "fallback" ? "masked-fallback-instruction-alpha-v6" : "instruction-generation-alpha-v6"),
                              "successful attempted edit has initial-route provenance")
                    if scenario == "fallback" {
                        try check(receipt.crop == [fallback.crop.x,fallback.crop.y,fallback.crop.width,fallback.crop.height]
                                  && receipt.generationMaskSHA256 != nil
                                  && receipt.referenceConditioning == (mode == .remove ? "smooth-prefill" : "source"),
                                  "fallback receipt loses actual crop/mask/reference")
                    }
                    for p in protection.values.indices where protection.values[p] > 0 {
                        try check(Array(candidate.raster.pixels[p*4..<p*4+4]) == Array(before[p*4..<p*4+4]),
                                  "successful fallback changed protected pixels")
                    }
                    for p in session.effectiveMask.values.indices where session.effectiveMask.values[p] == 0 {
                        try check(Array(candidate.raster.pixels[p*4..<p*4+4]) == Array(before[p*4..<p*4+4]),
                                  "successful fallback changed exterior pixels")
                    }
                    vm.store.fail = true;vm.acceptImageEdit();try await settle(vm)
                    try check(session.index == 0 && session.candidate != nil,"retry/fallback failed save loses preview/history")
                    vm.store.fail = false;vm.acceptImageEdit();try await settle(vm)
                    try check(session.index == 1 && vm.store.lastSeed == candidate.seed && session.current.savedToGallery,
                              "retry/fallback acceptance loses actual seed/history")
                    try check(vm.resultImage == nil && vm.lastSavedGenID == nil && vm.lastSeed == nil && vm.statusMessage.isEmpty,
                              "a saved edit was placed on the Generate canvas")
                    session.moveVersion(-1);try check(session.current.raster.pixels == before,"retry/fallback undo changes original")
                    await session.waitForMaskRefresh()
                    session.moveVersion(1);try check(session.current.raster.pixels == candidate.raster.pixels,"retry/fallback redo loses saved result")
                    await session.waitForMaskRefresh()
                }
            }
        }
        // A candidate can pass after nuisance-tone normalization while its
        // source-preserving composite fails. With "Retry automatically" on, the FINAL guard
        // drives retry/fallback (all three queued renders are used) rather than publishing the
        // weak interior change; with it off, that change is shown once with the calm line.
        do {
            let w=320,h=240
            var selection=ImageEditMask(width:w,height:h)
            var bytes=Array(repeating:[UInt8](arrayLiteral:180,180,180,255),count:w*h).flatMap{$0}
            for y in 0..<h {for x in 0..<w {
                let p=y*w+x
                for c in 0..<3 {bytes[p*4+c]=UInt8(180+(x+y)%5)}
            }}
            for y in 80..<144 {for x in 100..<180 {
                let p=y*w+x;selection.values[p]=255
                for c in 0..<3 {bytes[p*4+c]=40}
            }}
            let source=try ImageEditRaster(image(bytes,w,h))
            let session=try ImageEditSession(image:source.image(),generationID:nil,sourceName:nil,editSeed:31)
            session.changeSelection(selection);session.mode = .replace;session.prompt="a different neutral object"
            await session.waitForMaskRefresh()
            session.automaticRetries = true
            let vm=ViewModelDouble();vm.imageEditor=session
            let protection=session.selectionProtection
            var weak=source,good=source
            for p in selection.values.indices {for c in 0..<3 {
                weak.pixels[p*4+c]=selection.values[p]>0 ? 55 : source.pixels[p*4+c]-16
                good.pixels[p*4+c]=selection.values[p]>0 ? 220 : source.pixels[p*4+c]
            }}
            let native=try ImageEditPreparedContext(source:source,generationMask:selection,operation:.modify,maximumArea:vm.maxGenArea, maskedFallback: false)
            let weakImage=try weak.cropped(to: native.crop).letterboxedInstructionReference(canvasWidth:native.renderWidth,canvasHeight:native.renderHeight).raster.image()
            let mapped=try native.fullFrameCandidate(weakImage,source:source)
            let candidateCheck=try source.instructionVerification(candidate:mapped,selection:selection,protection:protection,operation:.replace)
            let weakComposite=try source.instructionComposite(mapped,selection:selection,protection:protection,operation:.replace,softness:12)
            let finalCheck=try source.instructionVerification(candidate:weakComposite.raster.image(),selection:selection,protection:protection,operation:.replace)
            try check(candidateCheck.accepted && !finalCheck.accepted,"final-guard fixture no longer isolates composite failure")
            // This composite averages under the unchanged floor, but about 5.5 % of its samples (the
            // blended selection edge) crossed the change threshold, so "nothing changed" is not
            // certain: the calm line, never a false "nothing changed" warning.
            try check(finalCheck.metrics.isBelowUnchangedFloor
                      && finalCheck.metrics.changedFraction >= ImageEditInstructionVerificationMetrics.nothingChangedSampleShare
                      && ImageEditResultMessage.classify(boundaryRisk: false, issue: finalCheck.issue,
                             nearlyUnchanged: finalCheck.metrics.isNearlyUnchanged) == .unconfirmed,
                      "the weak edit (changedFraction \(finalCheck.metrics.changedFraction)) was not shown with the calm line")
            let generation=selection.replacementInstructionRegion(softness:12,protection:protection)
            let fallback=try ImageEditPreparedContext(source:source,generationMask:generation,operation:.replace,maximumArea:vm.maxGenArea, maskedFallback: true)
            vm.engine.outputImages=[weakImage,weakImage,try good.cropped(to:fallback.crop).image()]
            await vm.imageEditor?.waitForMaskRefresh(); await preview(vm);try await settle(vm)
            try check(vm.engine.calls.count==3 && session.candidate?.instructionFailure==false
                      && session.candidate?.replay.localEdit?.method=="masked-fallback-instruction-alpha-v6",
                      "final composite failure does not drive automatic retry/fallback")

            let single=try ImageEditSession(image:source.image(),generationID:nil,sourceName:nil,editSeed:31)
            single.changeSelection(selection);single.mode = .replace;single.prompt="a different neutral object"
            await single.waitForMaskRefresh()
            let once=ViewModelDouble();once.imageEditor=single
            once.engine.outputImages=[weakImage]
            await preview(once);try await settle(once)
            try check(!single.automaticRetries && once.engine.calls.count==1 && single.candidate?.instructionFailure==true
                      && single.resultMessage == .unconfirmed && single.resultMessage?.isWarning == false,
                      "a weak edit without automatic retry was not shown once with the calm line")
        }
        let (nine, _) = try await fixture(tier: .klein9B)
        nine.imageEditor!.mode = .remove; await nine.imageEditor?.waitForMaskRefresh(); await preview(nine); try await settle(nine)
        await nine.imageEditor!.waitForMaskRefresh()
        try check(nine.engine.calls[0].request.width * nine.engine.calls[0].request.height <= 1_032_192,
                  "production VM expands 9B beyond its explicit edit cap")

        let (bright, brightOriginal) = try await fixture()
        let brightSession = bright.imageEditor!
        brightSession.mode = .recolor; brightSession.recolorTarget = .white
        await brightSession.waitForMaskRefresh()
        var protection = ImageEditMask(width: 400, height: 320)
        var exclusion = protection
        protection.values[60 * 400 + 64] = 255
        exclusion.values[60 * 400 + 68] = 255
        brightSession.changeSelection(brightSession.mask, protection: protection, manualExclusion: exclusion)
        await brightSession.waitForMaskRefresh()
        let brightMask = brightSession.effectiveMask
        var rendered = brightSession.current.raster
        for y in 32..<96 { for x in 32..<120 {
            let p = (y * 400 + x) * 4
            let fold = UInt8(y % 24)
            rendered.pixels[p] = 218 + fold; rendered.pixels[p + 1] = 218 + fold; rendered.pixels[p + 2] = 220 + fold
        } }
        let brightPrepared = try ImageEditPreparedContext(source: brightSession.current.raster,
            generationMask: brightSession.generationMask, operation: .modify,
            maximumArea: bright.maxGenArea, maskedFallback: false)
        bright.engine.outputImage = try rendered.cropped(to: brightPrepared.crop).letterboxedInstructionReference(
            canvasWidth: brightPrepared.renderWidth, canvasHeight: brightPrepared.renderHeight).raster.image()
        await bright.imageEditor?.waitForMaskRefresh(); await preview(bright); try await settle(bright)
        try check(bright.engine.calls.count == 1 && bright.engine.calls[0].mask == nil
                  && bright.engine.calls[0].options == nil && bright.engine.calls[0].isLocalEdit
                  && brightSession.candidate?.replay.localEdit?.referenceConditioning == (brightPrepared.crop.width == 400
                    && brightPrepared.crop.height == 320 ? "original-full-image" : "original-selection-context")
                  && brightSession.candidate?.replay.localEdit?.colorRGB == [1, 1, 1],
                  "white recolor does not retain native instruction/color provenance")
        let whitePixels = brightSession.candidate!.raster.pixels
        let foldDark = (48 * 400 + 88) * 4, foldLight = (68 * 400 + 88) * 4
        try check(whitePixels[foldDark] >= 215 && whitePixels[foldLight] > whitePixels[foldDark] + 12,
                  "white recolor composite darkens the generated white garment or flattens its folds")
        for p in [60 * 400 + 64, 60 * 400 + 68] {
            try check(Array(whitePixels[p * 4..<p * 4 + 4]) == Array(brightOriginal[p * 4..<p * 4 + 4]),
                      "instruction alpha dilation crosses protection or manual subtraction")
        }
        let actualWhiteComposite = try brightSession.current.raster.instructionComposite(
            brightPrepared.fullFrameCandidate(bright.engine.outputImage!, source: brightSession.current.raster),
            selection: brightSession.mask, protection: brightSession.selectionProtection, operation: .modify, softness: 12,
            restrictToSourceObject: true)
        try check(brightSession.candidate!.replay.localEdit!.maskSHA256
                  == SHA256.hash(data: Data(actualWhiteComposite.mask.values)).map { String(format: "%02x", $0) }.joined(),
                  "instruction receipt no longer identifies actual visible composite support")
        for i in brightMask.values.indices where brightMask.values[i] == 0 {
            try check(Array(brightSession.candidate!.raster.pixels[i * 4..<i * 4 + 4]) == Array(brightOriginal[i * 4..<i * 4 + 4]),
                      "white recolor changes zero-mask RGBA")
        }
        let acceptedWhite = brightSession.candidate!.raster.pixels
        bright.store.fail = true; bright.acceptImageEdit(); try await settle(bright)
        try check(brightSession.index == 0 && brightSession.candidate != nil
                  && brightSession.current.raster.pixels == brightOriginal && bright.savedImageCount == 0
                  && !brightSession.current.savedToGallery,
                  "failed generated edit save mutates the source or loses the candidate")
        bright.store.fail = false; bright.acceptImageEdit(); try await settle(bright)
        try check(brightSession.index == 1 && brightSession.candidate == nil
                  && bright.store.lastPixels == acceptedWhite && bright.savedImageCount == 1 && bright.store.calls == 2
                  && bright.store.lastReplay?.localEdit?.method == "instruction-generation-alpha-v6"
                  && bright.store.lastSeed == 31 && brightSession.current.savedToGallery,
                  "instruction alpha edit loses actual saved pixels, provenance or seed")
        // One Gallery record per Save, written by the editor; the Generate canvas and its status stay as they were.
        try check(bright.resultImage == nil && bright.lastSavedGenID == nil && bright.lastSeed == nil
                  && bright.statusMessage.isEmpty,
                  "a saved edit was placed on the Generate canvas or announced there")
        brightSession.moveVersion(-1)
        await brightSession.waitForMaskRefresh()
        try check(brightSession.current.raster.pixels == brightOriginal, "instruction edit undo loses source pixels")
        brightSession.moveVersion(1)
        await brightSession.waitForMaskRefresh()
        try check(brightSession.current.raster.pixels == acceptedWhite, "instruction edit redo loses accepted pixels")
        let (blockedColor, _) = try await fixture(tier: .klein9B, admitted: false)
        blockedColor.imageEditor!.mode = .recolor
        await blockedColor.imageEditor!.waitForMaskRefresh()
        await blockedColor.imageEditor?.waitForMaskRefresh(); await preview(blockedColor); try await settle(blockedColor)
        try check(blockedColor.engine.calls.isEmpty && blockedColor.imageEditor!.candidate == nil
                  && blockedColor.imageEditor!.error != nil,
                  "generative recolor bypasses unavailable 9B admission")

        // The engine double supplies a known candidate; this checks production
        // routing/compositing/provenance, not real FLUX visual quality.
        for target in [ImageEditRecolorTarget(red: 0, green: 0, blue: 0),
                       .init(red: 0.75, green: 0.08, blue: 0.04),
                       .init(red: 0.20, green: 0.10, blue: 0.045)] {
            let (hair, original) = try await fixture(texturedColor: true)
            let session = hair.imageEditor!
            session.mode = .recolor; session.recolorSubject = .hair; session.recolorTarget = target
            session.prompt = "  warm hair colour, preserve the hairstyle  "
            session.clearSelection(); session.tool = .rectangle
            session.stroke([CGPoint(x: 0.1, y: 0.125), CGPoint(x: 0.28, y: 0.275)])
            var protect = session.protection, exclusion = session.manualExclusion
            protect.values[60 * 400 + 64] = 255
            exclusion.values[60 * 400 + 68] = 255
            session.changeSelection(session.mask, protection: protect, manualExclusion: exclusion)
            await session.waitForMaskRefresh()
            let selected = session.effectiveMask
            var generated = session.current.raster
            let generatedColor = [target.red, target.green, target.blue].map { Int(($0 * 200).rounded()) + 10 }
            for p in session.mask.values.indices where session.mask.values[p] > 0 {
                for channel in 0..<3 { generated.pixels[p * 4 + channel] = UInt8(generatedColor[channel] + p % 19) }
            }
            let prepared = try ImageEditPreparedContext(source: session.current.raster,
                generationMask: session.generationMask, operation: .modify,
                maximumArea: hair.maxGenArea, maskedFallback: false)
            hair.engine.outputImage = try generated.cropped(to: prepared.crop).letterboxedInstructionReference(
                canvasWidth: prepared.renderWidth, canvasHeight: prepared.renderHeight).raster.image()
            await preview(hair); try await settle(hair)
            guard let candidate = session.candidate, let receipt = candidate.replay.localEdit,
                  let call = hair.engine.calls.first else {
                throw NSError(domain: "manual hair generation did not publish its candidate", code: 1)
            }
            let referenceHash = try FileDigest.pixels(prepared.reference.image())
            let actualReferenceHash = try FileDigest.pixels(call.reference)
            let sourceHash = try FileDigest.pixels(session.current.image)
            try check(hair.engine.calls.count == 1 && call.mask == nil && call.options == nil
                      && call.isLocalEdit && call.request.steps == 4 && call.request.modelSelection != nil
                      && actualReferenceHash == referenceHash,
                      "manual hair edit omitted the native reference or used a CPU/masked route")
            try check(call.request.prompt.contains("hair")
                      && call.request.prompt.contains(ImageEditVariantPolicy.targetDescription(target))
                      && call.request.prompt.contains("Keep the hairstyle")
                      && call.request.prompt.contains("eyebrows, eyelashes"),
                      "manual hair edit lost the requested colour or preservation instruction")
            try check(receipt.method == "instruction-generation-alpha-v6" && !receipt.isDeterministicRecolor
                      && receipt.colorRGB == [target.red, target.green, target.blue]
                      && receipt.editSeed == 31 && receipt.editModelTier == ModelTier.klein4B.rawValue
                      && receipt.sourcePixelSHA256 == sourceHash
                      && candidate.replay.referencePixelHashes == [referenceHash]
                      && candidate.replay.rawPrompt == session.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                      "generated manual hair edit lost exact colour/reference/seed/model provenance")
            var changed = 0
            for p in selected.values.indices {
                if selected.values[p] == 0 || protect.values[p] > 0 || exclusion.values[p] > 0 {
                    try check(Array(candidate.raster.pixels[p * 4..<p * 4 + 4]) == Array(original[p * 4..<p * 4 + 4]),
                              "generated hair edit changed manual exterior, Protect or subtraction")
                } else if candidate.raster.pixels[p * 4] != original[p * 4] { changed += 1 }
                try check(candidate.raster.pixels[p * 4 + 3] == original[p * 4 + 3],
                          "generated hair edit changed source alpha")
            }
            try check(changed > 100 && session.error == nil, "generated hair candidate has no visible selected change")
        }
        for lowMemory in [true, false] {
            let (blocked, _) = try await fixture(texturedColor: true)
            let session = blocked.imageEditor!
            session.mode = .recolor; session.recolorSubject = .hair
            session.recolorTarget = .init(red: 0.25, green: 0.5, blue: 0.6)
            if lowMemory { blocked.ramGB = 16 }
            else { blocked.imageEditModelSelection = { _, _ in throw CocoaError(.fileNoSuchFile) } }
            await session.waitForMaskRefresh()
            blocked.refreshImageEditAvailability()
            await preview(blocked); try await settle(blocked)
            try check(session.modelAvailabilityIssue != nil && session.error != nil
                      && blocked.engine.calls.isEmpty && session.candidate == nil,
                      "manual recolor bypassed missing-model or RAM admission")
        }

        let (cancelled, before) = try await fixture()
        cancelled.imageEditor!.mode = .remove
        await cancelled.imageEditor!.waitForMaskRefresh()
        cancelled.engine.cancel = { cancelled.imageEditor!.stopRequested = true }
        await cancelled.imageEditor?.waitForMaskRefresh(); await preview(cancelled); try await settle(cancelled)
        try check(cancelled.imageEditor!.candidate == nil && cancelled.imageEditor!.current.raster.pixels == before,
                  "cancelled edit becomes a candidate or changes source")
        let (stopped, stoppedBefore) = try await fixture()
        let stoppedSession = stopped.imageEditor!
        stoppedSession.mode = .modify
        stoppedSession.prompt = "Make the selected surface blue"
        await stoppedSession.waitForMaskRefresh()
        let selectionBefore = stoppedSession.mask.values
        let effectiveBefore = stoppedSession.effectiveMask.values
        let protectionBefore = stoppedSession.protection.values
        let versionsBefore = stoppedSession.versions.count, indexBefore = stoppedSession.index
        stopped.engine.holdAtSafeBoundary = true
        await preview(stopped)
        let stopDeadline = Date().addingTimeInterval(5)
        while stopped.engine.safeBoundary == nil && Date() < stopDeadline { await Task.yield() }
        try check(stopped.engine.safeBoundary != nil, "edit did not reach a cancellable safe boundary")
        try check(stopped.canCancelImageEdit, "render does not expose a cancellable task")
        stopped.cancelImageEdit(); stopped.cancelImageEdit()
        try check(stoppedSession.stopRequested && stoppedSession.busy && stopped.isBusy && stopped.engine.active,
                  "Stop must wait for the engine's safe boundary before releasing editor ownership")
        do {
            let unexpected = try AppOperationGate.shared.beginMaintenance(); unexpected.finish()
            throw NSError(domain: "Stop released the operation lease before the engine settled", code: 1)
        } catch is AppOperationGate.AdmissionError {}
        stopped.engine.safeBoundary?.resume()
        try await settle(stopped)
        try check(stopped.engine.cancellationObserved && !stopped.engine.active && !stopped.canCancelImageEdit,
                  "Stop only discarded the output instead of cancelling its running task")
        try check(stoppedSession.candidate == nil && stoppedSession.error == nil && stopped.store.calls == 0
                  && stoppedSession.current.raster.pixels == stoppedBefore
                  && stoppedSession.mask.values == selectionBefore && stoppedSession.effectiveMask.values == effectiveBefore
                  && stoppedSession.protection.values == protectionBefore
                  && stoppedSession.versions.count == versionsBefore && stoppedSession.index == indexBefore,
                  "Stop altered selection, protection, history, pixels or persistence")
        let stoppedLease = try AppOperationGate.shared.beginMaintenance(); stoppedLease.finish()
        stopped.engine.holdAtSafeBoundary = false
        await preview(stopped); try await settle(stopped)
        try check(stoppedSession.candidate != nil && !stoppedSession.stopRequested && !stopped.isBusy,
                  "a stopped edit cannot be retried with its preserved selection")
        let (failed, failedBefore) = try await fixture()
        failed.imageEditor!.mode = .remove; failed.engine.fail = true
        await failed.imageEditor!.waitForMaskRefresh()
        await failed.imageEditor?.waitForMaskRefresh(); await preview(failed); try await settle(failed)
        try check(failed.imageEditor!.candidate == nil && failed.imageEditor!.error != nil
                  && failed.imageEditor!.current.raster.pixels == failedBefore,
                  "failed engine mutates source or hides its failure")
        let (maintenance, _) = try await fixture()
        maintenance.imageEditor!.mode = .recolor
        await maintenance.imageEditor!.waitForMaskRefresh()
        let lease = try AppOperationGate.shared.beginMaintenance()
        await maintenance.imageEditor?.waitForMaskRefresh(); await preview(maintenance); try await settle(maintenance)
        try check(maintenance.imageEditor!.candidate == nil && maintenance.imageEditor!.error != nil,
                  "generated recolor bypasses maintenance admission")
        lease.finish()
        let cleanLease = try AppOperationGate.shared.beginMaintenance(); cleanLease.finish()
        print("PASS: production asynchronous per-operation routing, mask/reference/receipts, exact exterior, safe9B, manual recolor reference generation, cancellation/failure/maintenance, save rollback and undo/redo")
    }
    @MainActor static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error)"); exit(1) }
    }
}
