import Foundation
import CoreGraphics
import Observation

@MainActor @Observable final class ImageEditSession: Identifiable {
    let id = UUID()
    var replacementTier: ModelTier {
        didSet {
            if !stepChoices.contains(editSteps) { editSteps = replacementTier.defaultSteps }
            if !locked { resetRenderDiagnostics() }
        }
    }
    /// Denoising steps of the next preview: the tier's distilled default, or twice that for more
    /// detail at twice the time. Memory caps, the verifier and retries do not depend on it.
    var editSteps: Int { didSet { if !locked { resetRenderDiagnostics() } } }
    var stepChoices: [Int] { [replacementTier.defaultSteps, replacementTier.defaultSteps * 2] }
    var replacementQuality: QualityPreset { Self.editQuality(for: replacementTier) }
    static func editQuality(for tier: ModelTier) -> QualityPreset { tier == .klein9B ? .compact : .better }
    /// The tier used until the user picks one: the app's model when this Mac can edit with it.
    let defaultTier: ModelTier
    /// Used instead when the default tier's parts do not resolve: the source's tier, or 4B for a photo.
    let fallbackTier: ModelTier?
    /// Set by a choice in the picker; the automatic default never overrides it.
    private(set) var tierChosenByUser = false
    /// Whether a model check may still move the tier to the default or the fallback: only until the
    /// first answer, so the picker never moves under the user later; never after a choice in the
    /// picker, and not while an edit runs, waits to start, or shows its preview.
    var followsDefaultTier: Bool {
        !modelAvailabilityChecked && !tierChosenByUser && !busy && candidate == nil && !startWaitsForModelCheck
    }
    func chooseTier(_ tier: ModelTier) {
        guard !locked else { return }
        tierChosenByUser = true
        replacementTier = tier
    }
    let canUse9BEdits: Bool
    var modelAvailabilityIssue: L10n.Message?
    var canFindModelFolder = false
    /// False until the first answer about this session's model parts arrives.
    var modelAvailabilityChecked = false
    /// Preview was pressed and waits for a fresh answer about the model parts.
    var startWaitsForModelCheck = false
    var editSeed: UInt64
    enum Tool: String, CaseIterable { case object, brush, erase, rectangle, protect }
    enum Mode: String, CaseIterable, Sendable {
        case modify, replace, add, remove, recolor

        var requiresPrompt: Bool { self != .remove && self != .recolor }
    }
    struct Version {
        var raster: ImageEditRaster
        var image: CGImage
        var generationID: UUID?
        var modelTier: ModelTier? = nil
        /// Written to the Gallery by this editor's Save.
        var savedToGallery = false
    }
    struct Candidate {
        let raster: ImageEditRaster
        let image: CGImage
        let request: GenerationRequest
        let seed: UInt64
        let runtime: ModelRuntimeSnapshot?
        let replay: GenerationReplay
        let duration: Double
        var boundaryRisk = false
        /// Rejected verification requires explicit Save anyway consent.
        /// The preview still uses the normal protected-source composite.
        var instructionFailure = false
    }
    /// Display-only execution facts, independent of the save receipt. Failed
    /// verification still has an actual rendered canvas and route to inspect.
    /// No prompt, seed or source identifier belongs in these diagnostics.
    enum RenderRoute: Equatable, Sendable { case instruction, maskedFallback }
    struct RenderDiagnostics: Sendable {
        let width: Int?
        let height: Int?
        let route: RenderRoute
        let attempt: Int
        let measuredMaximumArea: Int

        var renderedArea: Int? {
            guard let width, let height else { return nil }
            let area = width.multipliedReportingOverflow(by: height)
            return area.overflow ? nil : area.partialValue
        }
        var isBelowMeasuredCap: Bool {
            guard let area = renderedArea, measuredMaximumArea > 0 else { return false }
            return area < measuredMaximumArea
        }
    }
    struct Selection {
        let mask: ImageEditMask
        let point: CGPoint?
        let protection: ImageEditMask
        let automaticProtection: ImageEditMask
        let manualExclusion: ImageEditMask
        let objectClick: ObjectClick?
    }
    struct ObjectClick {
        let point: CGPoint
        let wholeObject: Bool
    }

    var versions: [Version]
    var index = 0
    var sourceIDs: Set<UUID>
    var sourceNames: Set<String>
    var mask: ImageEditMask
    var generationMask: ImageEditMask
    var effectiveMask: ImageEditMask
    private(set) var personMatte: ImageEditMask?
    var protection: ImageEditMask
    var automaticProtection: ImageEditMask
    var manualExclusion: ImageEditMask
    var maskImage: CGImage?
    var maskUndo: [Selection] = []
    var candidate: Candidate?
    private(set) var renderDiagnostics: RenderDiagnostics?
    func beginRenderAttempt(route: RenderRoute, attempt: Int, measuredMaximumArea: Int) {
        guard (1...3).contains(attempt) else { resetRenderDiagnostics(); return }
        renderDiagnostics = RenderDiagnostics(width: nil, height: nil, route: route,
            attempt: attempt, measuredMaximumArea: measuredMaximumArea)
    }
    func recordRenderDiagnostics(width: Int, height: Int, route: RenderRoute,
                                 attempt: Int, measuredMaximumArea: Int) {
        guard width > 0, height > 0, (1...3).contains(attempt),
              !width.multipliedReportingOverflow(by: height).overflow else {
            resetRenderDiagnostics(); return
        }
        renderDiagnostics = RenderDiagnostics(width: width, height: height, route: route,
            attempt: attempt, measuredMaximumArea: measuredMaximumArea)
    }
    func resetRenderDiagnostics() { renderDiagnostics = nil; verificationIssue = nil; verificationNearlyUnchanged = nil }
    var recolorTarget = ImageEditRecolorTarget.white { didSet { if !locked { resetRenderDiagnostics() } } }
    var prompt = "" {
        didSet {
            if !locked { resetRenderDiagnostics() }
            if mode == .recolor { refreshMask(reuseSupport: true) }
        }
    }
    var recolorSubject: ImageEditRecolorSurface = .surface { didSet { refreshMask() } }
    var recolorSurface: ImageEditRecolorSurface {
        recolorSubject == .hair ? .hair : ImageEditVariantPolicy.recolorSurface(request: prompt)
    }
    /// Offer an explicit, reversible mode switch. A material request containing
    /// a color adjective alone must not silently become a color-only edit.
    var suggestedRecolorTarget: ImageEditRecolorTarget? {
        guard mode == .modify else { return nil }
        return Self.colorChangeTarget(in: prompt)
    }

    func useSuggestedRecolor() {
        guard !locked, let target = suggestedRecolorTarget else { return }
        let subject = ImageEditVariantPolicy.recolorSurface(request: prompt)
        mode = .recolor
        recolorSubject = subject
        recolorTarget = target
    }

    static func colorChangeTarget(in request: String) -> ImageEditRecolorTarget? {
        let normalized = request.lowercased().replacingOccurrences(of: "’", with: "'")
        let action = normalized.components(separatedBy: CharacterSet(charactersIn: ".;\n")).first ?? normalized
        guard !["do not", "don't", "without", "not change", "не меня", "не измен"].contains(where: action.contains) else { return nil }
        let words = action.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        guard !Set(words).isDisjoint(with: ["color", "colour", "recolor", "recolour", "dye", "tint",
            "цвет", "перекрась", "покрась", "couleur", "recolorer", "farbe", "färben",
            "colore", "cor", "kleur", "kolor", "färg", "farve", "renk"])
            || ["颜色", "顏色", "色を", "색상", "색깔"].contains(where: action.contains) else { return nil }
        // Preserve clauses describe things that must stay unchanged, not the
        // requested target. Last color in the action handles “white to pink”.
        let targetText = action.components(separatedBy: "keep ").first?
            .components(separatedBy: "preserve ").first ?? action
        // An unrecognised destination must not reuse the source color in
        // “change white to turquoise”. The picker remains the explicit fallback.
        let destination = [" to ", " into ", "→"].compactMap { separator -> String? in
            guard let range = targetText.range(of: separator, options: .backwards) else { return nil }
            return String(targetText[range.upperBound...])
        }.min(by: { $0.count < $1.count }) ?? targetText
        let tokens = destination.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let colors: [String: (Double, Double, Double)] = [
            "pink": (1, 0.55, 0.72), "розовый": (1, 0.55, 0.72), "rose": (1, 0.55, 0.72), "rosa": (1, 0.55, 0.72),
            "brown": (0.30, 0.16, 0.08), "коричневый": (0.30, 0.16, 0.08), "brun": (0.30, 0.16, 0.08), "braun": (0.30, 0.16, 0.08),
            "black": (0.02, 0.02, 0.02), "чёрный": (0.02, 0.02, 0.02), "черный": (0.02, 0.02, 0.02), "noir": (0.02, 0.02, 0.02),
            "white": (1, 1, 1), "белый": (1, 1, 1), "blanc": (1, 1, 1), "weiss": (1, 1, 1),
            "red": (0.85, 0.08, 0.08), "красный": (0.85, 0.08, 0.08), "rouge": (0.85, 0.08, 0.08), "rot": (0.85, 0.08, 0.08),
            "blue": (0.10, 0.25, 0.85), "синий": (0.10, 0.25, 0.85), "bleu": (0.10, 0.25, 0.85), "blau": (0.10, 0.25, 0.85),
            "green": (0.12, 0.55, 0.20), "зелёный": (0.12, 0.55, 0.20), "vert": (0.12, 0.55, 0.20), "grün": (0.12, 0.55, 0.20),
            "yellow": (0.95, 0.80, 0.12), "orange": (0.95, 0.40, 0.08), "purple": (0.50, 0.18, 0.65),
            "grey": (0.5, 0.5, 0.5), "gray": (0.5, 0.5, 0.5), "platinum": (0.90, 0.89, 0.85), "blonde": (0.78, 0.65, 0.40)
        ]
        for word in tokens.reversed() {
            if let rgb = colors[word] { return .init(red: rgb.0, green: rgb.1, blue: rgb.2) }
        }
        return nil
    }
    var tool = Tool.brush {
        didSet { if oldValue != tool { objectClick = nil } }
    }
    var mode = Mode.modify {
        didSet {
            // Recolor can optionally name the selected surface for generation.
            // A hidden instruction from another operation must not carry over.
            if mode == .recolor && oldValue != mode { prompt = ""; recolorSubject = .surface }
            error = nil; refreshMask()
        }
    }
    var edgeSoftness = 12.0 { didSet { refreshMask() } }
    var radius = 0.035
    var point: CGPoint?
    private var objectClick: ObjectClick?
    var selecting = false
    var busy = false
    var stopRequested = false
    /// Retries can each require a full render; never spend that time implicitly.
    var automaticRetries = false
    var verificationIssue: ImageEditInstructionVerificationIssue?
    /// Whether the selected area is unchanged beyond doubt; tells "nothing changed" from
    /// "changed, but too little to confirm".
    var verificationNearlyUnchanged: Bool?
    /// The one message shown with the current preview.
    var resultMessage: ImageEditResultMessage? {
        guard let candidate else { return nil }
        return .classify(boundaryRisk: candidate.boundaryRisk, issue: verificationIssue,
                         nearlyUnchanged: verificationNearlyUnchanged)
    }
    private var rawPhase = ""
    private var localizedPhase: L10n.Message?
    var phase: String {
        get { localizedPhase.map(L10n.tr) ?? rawPhase }
        set { rawPhase = newValue; localizedPhase = nil }
    }
    func setLocalizedPhase(_ message: L10n.Message) { rawPhase = ""; localizedPhase = message }
    var progress: Double?
    private var rawError: String?
    private var localizedError: L10n.Message?
    var error: String? {
        get { localizedError.map(L10n.tr) ?? rawError }
        set { rawError = newValue; localizedError = nil }
    }
    func setLocalizedError(_ message: L10n.Message) { rawError = nil; localizedError = message }
    var compare = false
    var revision = UUID()
    /// Naming is scoped to the exact source/selection revision. A failed local
    /// classification is cached too, so Preview can use the generic fallback.
    var removalNamingRevision: UUID?
    var removalObjectName: String?
    var suggestedRemovalObject: String? {
        removalNamingRevision == revision ? removalObjectName : nil
    }

    var current: Version { versions[index] }
    var sourceTier: ModelTier? { current.modelTier }
    var effectiveProtection: ImageEditMask {
        var combined = protection
        for i in combined.values.indices where automaticProtection.values[i] > 0 {
            combined.values[i] = 255
        }
        return combined
    }
    var locked: Bool { busy || selecting || candidate != nil || startWaitsForModelCheck }
    var canUndo: Bool { index > 0 && !locked }
    var canRedo: Bool { index + 1 < versions.count && !locked }

    var editModelBlocked: Bool { replacementTier == .klein9B && !canUse9BEdits }
    var selectionProtection: ImageEditMask {
        var combined = effectiveProtection
        for i in combined.values.indices where manualExclusion.values[i] > 0 { combined.values[i] = 255 }
        return combined
    }

    init(image: CGImage, generationID: UUID?, sourceName: String?, sourceTier: ModelTier? = nil,
         canUse9BEdits: Bool = false, defaultTier: ModelTier? = nil, fallbackTier: ModelTier? = nil,
         editSeed: UInt64 = UInt64.random(in: 0...UInt64.max)) throws {
        // Without a default the source's tier opens: a 9B source stays blocked until that
        // edit path is admitted, and changing to 4B requires an explicit user choice.
        let tier = defaultTier ?? sourceTier ?? .klein4B
        replacementTier = tier
        self.defaultTier = tier
        self.fallbackTier = fallbackTier == tier ? nil : fallbackTier
        editSteps = tier.defaultSteps
        self.canUse9BEdits = canUse9BEdits
        self.editSeed = editSeed
        let raster = try ImageEditRaster(image)
        versions = [Version(raster: raster, image: try raster.image(), generationID: generationID, modelTier: sourceTier)]
        sourceIDs = Set(generationID.map { [$0] } ?? [])
        sourceNames = Set(sourceName.map { [$0] } ?? [])
        let empty = ImageEditMask(width: raster.width, height: raster.height)
        mask = empty
        generationMask = empty
        effectiveMask = empty
        protection = empty
        automaticProtection = empty
        manualExclusion = empty
    }

    func changeSelection(_ next: ImageEditMask, point nextPoint: CGPoint? = nil, recordUndo: Bool = true,
                         protection nextProtection: ImageEditMask? = nil,
                         manualExclusion nextManualExclusion: ImageEditMask? = nil,
                         automaticProtection nextAutomaticProtection: ImageEditMask? = nil) {
        guard !busy, candidate == nil else { return }
        if recordUndo { maskUndo.append(selectionSnapshot()) }
        let limit = max(1, min(8, 32_000_000 / (mask.values.count * 4)))
        if maskUndo.count > limit { maskUndo.removeFirst(maskUndo.count - limit) }
        objectClick = nil
        mask = next
        if let nextProtection { protection = nextProtection }
        if let nextAutomaticProtection { automaticProtection = nextAutomaticProtection }
        if let nextManualExclusion { manualExclusion = nextManualExclusion }
        for i in mask.values.indices where protection.values[i] > 0
            || automaticProtection.values[i] > 0 || manualExclusion.values[i] > 0 {
            mask.values[i] = 0
        }
        point = nextPoint
        refreshMask()
        revision = UUID()
        error = nil
    }

    /// A new object replaces inferred neighbours, while explicit protection and
    /// subtraction remain attached to the current source until Undo or Clear.
    func applyObjectProposal(mask: ImageEditMask, automaticProtection: ImageEditMask, point: CGPoint,
                             wholeObject: Bool = false) {
        guard !busy, candidate == nil else { return }
        changeSelection(mask, point: point, recordUndo: false, automaticProtection: automaticProtection)
        objectClick = ObjectClick(point: point, wholeObject: wholeObject)
    }

    /// Repeating a successful click alternates the local part and its complete
    /// foreground instance. Shift starts with the whole instance at a new spot.
    /// Manual selection changes end this cycle; Undo restores it with the mask.
    func wantsWholeObject(at point: CGPoint, shift: Bool = false) -> Bool {
        guard let objectClick else { return shift }
        let dx = (point.x - objectClick.point.x) * Double(mask.width)
        let dy = (point.y - objectClick.point.y) * Double(mask.height)
        let tolerance = max(6, Double(min(mask.width, mask.height)) * 0.008)
        return hypot(dx, dy) <= tolerance ? !objectClick.wholeObject : shift
    }

    func stroke(_ points: [CGPoint]) {
        guard !locked, let first = points.first else { return }
        guard tool != .erase || !mask.isEmpty else { return }
        var next = mask
        var excluded = manualExclusion
        if tool == .rectangle, let last = points.last {
            let x0 = max(0, min(mask.width - 1, Int(min(first.x, last.x) * Double(mask.width))))
            let x1 = max(0, min(mask.width - 1, Int(max(first.x, last.x) * Double(mask.width))))
            let y0 = max(0, min(mask.height - 1, Int(min(first.y, last.y) * Double(mask.height))))
            let y1 = max(0, min(mask.height - 1, Int(max(first.y, last.y) * Double(mask.height))))
            // Soften only inside the selection, avoiding a pasted rectangular edge.
            let feather = max(1, min(4, min(x1 - x0 + 1, y1 - y0 + 1) / 4))
            for y in y0...y1 { for x in x0...x1 {
                let edge = min(min(x - x0, x1 - x), min(y - y0, y1 - y))
                let value = UInt8(min(255, (edge * 2 + 1) * 255 / (feather * 2)))
                next.values[y * mask.width + x] = max(next.values[y * mask.width + x], value)
                excluded.values[y * mask.width + x] = 0
            } }
        } else {
            var footprint = ImageEditMask(width: mask.width, height: mask.height)
            footprint.paint(points: points, radius: radius)
            for i in footprint.values.indices where footprint.values[i] > 0 {
                if tool == .erase {
                    // Remember the full stroke, including the automatic removal
                    // margin outside the original mask, so expansion cannot refill it.
                    excluded.values[i] = 255
                    next.values[i] = 0
                } else {
                    excluded.values[i] = 0
                    next.values[i] = max(next.values[i], footprint.values[i])
                }
            }
        }
        changeSelection(next, point: first, manualExclusion: excluded)
    }

    func undoSelection() {
        guard !locked, let last = maskUndo.popLast() else { return }
        mask = last.mask; point = last.point; protection = last.protection
        automaticProtection = last.automaticProtection
        manualExclusion = last.manualExclusion
        objectClick = last.objectClick
        refreshMask(); revision = UUID(); error = nil
    }
    /// Expansion is explicit, undoable, and visible before it can affect a render.
    func expandSelection() {
        guard !locked, !mask.isEmpty else { return }
        changeSelection(mask.expanded(by: 12), point: point)
    }

    func protectSelection(_ selected: ImageEditMask, at point: CGPoint) {
        var excluded = protection
        for i in excluded.values.indices where selected.values[i] > 2 { excluded.values[i] = 255 }
        changeSelection(mask, point: point, protection: excluded)
    }

    private struct MaskInput: Sendable {
        let revision: UUID
        let geometry: UUID
        let sourceIdentity: UUID
        let source: ImageEditRaster
        let mask: ImageEditMask
        let protection: ImageEditMask
        let automaticProtection: ImageEditMask
        let manualExclusion: ImageEditMask
        let mode: Mode
        let surface: ImageEditRecolorSurface
        let softness: Int
    }
    private struct MaskOutput: Sendable {
        let geometry: UUID
        let sourceIdentity: UUID
        let person: ImageEditMask?
        let personAttempted: Bool
        let mode: Mode
        let surface: ImageEditRecolorSurface
        let generation: ImageEditMask
        let effective: ImageEditMask
        let image: CGImage?
    }
    private var maskRevision = UUID()
    private var maskGeometry = UUID()
    private var maskSourceIdentity = UUID()
    private var pendingMaskInput: MaskInput?
    private var maskWorker: Task<Void, Never>?
    private var maskWorkerID = UUID()
    private var activeMaskTask: Task<MaskOutput, Error>?
    private var activePersonCancellation: ImageEditPersonMatte.Cancellation?
    private var maskCache: MaskOutput?
    private(set) var masksPending = false
    /// Useful to callers that must snapshot an exact mask, rather than an old
    /// displayed overlay while the user's latest change is being derived.
    func waitForMaskRefresh() async {
        while let worker = maskWorker { await worker.value }
    }
    func cancelMaskRefresh() {
        maskRevision = UUID()
        pendingMaskInput = nil
        // Let the serial coordinator settle its current child. A reset followed
        // by another selection queues behind it instead of overlapping rasters.
        activeMaskTask?.cancel()
        activePersonCancellation?.cancel()
        masksPending = false
        maskCache = nil
        maskSourceIdentity = UUID()
        personMatte = nil
    }
    private func refreshMask(reuseSupport: Bool = false) {
        if !locked { resetRenderDiagnostics() }
        maskRevision = UUID()
        if !reuseSupport { maskGeometry = UUID() }
        pendingMaskInput = MaskInput(revision: maskRevision, geometry: maskGeometry,
            sourceIdentity: maskSourceIdentity,
            source: current.raster, mask: mask, protection: protection,
            automaticProtection: automaticProtection, manualExclusion: manualExclusion,
            mode: mode, surface: recolorSurface,
            softness: edgeSoftness.isFinite ? Int(min(32, max(0, edgeSoftness))) : 12)
        masksPending = true
        activeMaskTask?.cancel()
        activePersonCancellation?.cancel()
        // One worker per session: new edits replace the pending snapshot while
        // an old computation settles. No concurrent full-resolution copies.
        guard maskWorker == nil else { return }
        let workerID = UUID()
        maskWorkerID = workerID
        maskWorker = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.maskWorkerID == workerID { self.maskWorker = nil; self.masksPending = false }
            }
            while !Task.isCancelled {
                // Coalesce a burst of typing/picker/brush changes before work.
                try? await Task.sleep(for: .milliseconds(25))
                guard !Task.isCancelled, let input = self.pendingMaskInput else { break }
                self.pendingMaskInput = nil
                let cached = self.maskCache
                let cancellation = ImageEditPersonMatte.Cancellation()
                let worker = Task.detached(priority: .userInitiated) {
                    try ImageEditPersonMatte.cancellationContext.withValue(cancellation) {
                        try Self.deriveMask(input, cached: cached)
                    }
                }
                self.activeMaskTask = worker
                self.activePersonCancellation = cancellation
                let result = await withTaskCancellationHandler {
                    try? await worker.value
                } onCancel: { worker.cancel(); cancellation.cancel() }
                if self.maskWorkerID == workerID { self.activeMaskTask = nil; self.activePersonCancellation = nil }
                guard !Task.isCancelled else { break }
                guard input.revision == self.maskRevision, let result else { continue }
                self.maskCache = result
                self.personMatte = result.person
                self.generationMask = result.generation
                self.effectiveMask = result.effective
                self.maskImage = result.image
                if self.pendingMaskInput == nil { break }
            }
        }
    }
    nonisolated private static func deriveMask(_ input: MaskInput, cached: MaskOutput?) throws -> MaskOutput {
        try Task.checkCancellation()
        let mask = input.mask, mode = input.mode
        if let cached, cached.sourceIdentity == input.sourceIdentity,
           cached.geometry == input.geometry, cached.mode == mode,
           cached.surface == input.surface {
            return cached
        }
        var protected = input.protection
        for i in protected.values.indices where input.automaticProtection.values[i] > 0 || input.manualExclusion.values[i] > 0 {
            protected.values[i] = 255
        }
        try Task.checkCancellation()
        var person = cached?.sourceIdentity == input.sourceIdentity ? cached?.person : nil
        var personAttempted = cached?.sourceIdentity == input.sourceIdentity && cached?.personAttempted == true
        if !personAttempted, !mask.isEmpty, mode == .recolor || mode == .modify || mode == .replace {
            person = try? ImageEditPersonMatte.generate(source: input.source)
            try Task.checkCancellation()
            personAttempted = true
        }
        var generation = mask, effective: ImageEditMask
        if mode == .recolor && input.surface == .hair {
            effective = mask
            for i in effective.values.indices where protected.values[i] > 0 { effective.values[i] = 0 }
        } else if mode == .modify || mode == .recolor {
            effective = try mask.instructionSourceObjectBlend(source: input.source, protection: protected)
        } else {
            effective = mask.instructionBlend(protection: protected,
                operation: ImageEditOperation(rawValue: mode.rawValue) ?? .modify, softness: input.softness)
        }
        // Transparent and protected pixels never grant render permission.
        for i in effective.values.indices where protected.values[i] > 0 || input.source.pixels[i * 4 + 3] == 0 {
            generation.values[i] = 0
            effective.values[i] = 0
        }
        try Task.checkCancellation()
        if let person, mode == .recolor || mode == .modify || mode == .replace {
            effective = try mask.personRefinedSupport(source: input.source, protection: protected,
                support: effective, person: person, hair: mode == .recolor && input.surface == .hair)
        }
        return MaskOutput(geometry: input.geometry, sourceIdentity: input.sourceIdentity,
            person: person, personAttempted: personAttempted, mode: mode, surface: input.surface,
            generation: generation, effective: effective,
            image: try? effective.displayImage())
    }

    /// Manual previews and selection adjustments keep the requested seed.
    /// Automatic verification retries derive distinct seeds from it; this
    /// explicit action chooses a new requested variant for the next preview.
    func newVariant() {
        guard !locked else { return }
        var next = UInt64.random(in: 0...UInt64.max)
        if next == editSeed { next = editSeed &+ 1 }
        editSeed = next
        resetRenderDiagnostics()
        error = nil
    }

    private func selectionSnapshot() -> Selection {
        Selection(mask: mask, point: point, protection: protection,
                  automaticProtection: automaticProtection, manualExclusion: manualExclusion,
                  objectClick: objectClick)
    }
    func clearSelection() {
        guard !locked else { return }
        if tool == .erase || tool == .protect { tool = .brush }
        if mask.isEmpty && protection.isEmpty && automaticProtection.isEmpty && manualExclusion.isEmpty {
            objectClick = nil
            point = nil; error = nil; resetRenderDiagnostics(); return
        }
        let empty = ImageEditMask(width: mask.width, height: mask.height)
        changeSelection(empty, protection: empty, manualExclusion: empty, automaticProtection: empty)
        point = nil
    }
    func moveVersion(_ offset: Int) {
        guard !locked, versions.indices.contains(index + offset) else { return }
        index += offset
        resetSelection()
    }
    func accept(_ generation: Generation, allowUnverified: Bool = false) {
        guard let candidate, !candidate.instructionFailure || allowUnverified else { return }
        versions = Array(versions.prefix(index + 1))
        versions.append(Version(raster: candidate.raster, image: candidate.image, generationID: generation.id,
                                modelTier: candidate.request.tier, savedToGallery: true))
        let limit = max(2, min(8, 128_000_000 / candidate.raster.pixels.count))
        if versions.count > limit { versions.removeFirst(versions.count - limit) }
        index = versions.count - 1
        sourceIDs.insert(generation.id); sourceNames.insert(generation.imageFileName)
        self.candidate = nil
        prompt = ""
        resetSelection()
    }
    func reject() {
        candidate = nil; compare = false; error = nil
        // Candidate-dependent growth belongs to that preview. Recompute the
        // selection support before the user adjusts or renders another edit.
        refreshMask()
    }

    private func resetSelection() {
        cancelMaskRefresh()
        resetRenderDiagnostics()
        if tool == .erase || tool == .protect { tool = .brush }
        mask = ImageEditMask(width: current.raster.width, height: current.raster.height)
        generationMask = mask
        effectiveMask = mask
        protection = mask
        automaticProtection = mask
        manualExclusion = mask
        objectClick = nil
        maskImage = nil; maskUndo = []; point = nil; compare = false; revision = UUID()
    }
}
