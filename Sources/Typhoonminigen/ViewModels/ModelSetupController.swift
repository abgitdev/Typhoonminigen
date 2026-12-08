import AppKit
import Observation

struct ModelArtifactStatus: Identifiable, Sendable {
    let record: ExternalModelStore.Record
    let available: Bool
    let problem: String?
    var connectionProblem: ModelConnectionProblem? = nil
    var id: String { record.id }
    var pickerDescription: String? {
        guard !available else { return nil }
        return connectionProblem.map { L10n.tr($0.message) } ?? problem
    }
}

@MainActor @Observable
final class ModelSetupController {
    enum SearchLocation { case models, editor, region }

    var useCount = 0
    var tier: ModelTier = .klein4B
    var qualities: [String: String] = [:]
    var profiles: [ModelGenerationProfile] = []
    var verifyingSourceID: String?
    var includeDescribe = false
    var includeObjectSelection = false
    var includeTraining = false
    var visionComponent: ImportableComponent = .qwenVLM35
    var activeVisionComponent: ImportableComponent = .qwenVLM35
    var artifacts: [ModelArtifactStatus] = []
    var destination: ModelStorageLocation?
    var jobs: [ModelDownloadJob] = []
    var activeJobID: UUID?
    var preparing = false
    var scanning = false
    var importing = false
    var removingFiles = false
    var scanResults: [FoundComponent] = []
    var scanNotes: [String] = []
    var selectedImports: Set<String> = []
    var showsImport = false
    var copyImported = false
    var importTarget: ImportableComponent?
    var searchLocation: SearchLocation = .models
    var connectionResult: [String]?
    var connectionProblems: [String] = []
    var cancellingConnection = false
    /// True while the connect step runs; after it, Cancel stops the refresh that follows instead.
    var connectionCancellable = false
    /// Cancel came after the connect step: it stops the refresh that follows.
    @ObservationIgnored private var refreshCancelRequested = false
    var absentConnectionIDs: [String] = []
    /// Set while Advanced is open, the only place the removal of absent connections is offered:
    /// only then is each unavailable connection proved absent, which reads its disk.
    var countsAbsentConnections = false {
        didSet {
            if countsAbsentConnections && !oldValue { countAbsentConnections() }
            // Advanced closed or Models went away: stop the disk reads.
            if !countsAbsentConnections { absentWorker?.cancel(); absentWorker = nil; absentEpoch += 1 }
        }
    }
    @ObservationIgnored private var absentWorker: Task<[String], Never>?
    @ObservationIgnored private var absentEpoch = 0
    /// Locate's refusal, shown in the row of the source Locate was for. Any new message replaces it.
    struct LocateRefusal {
        let sourceID: String
        let replacement: (component: ImportableComponent, folder: URL)?
    }
    var locateRefusal: LocateRefusal?
    @ObservationIgnored var queuePins = ModelConnectionPins()
    @ObservationIgnored private var terminating = false
    @ObservationIgnored private var afterRefresh: [(Bool) -> Void] = []
    @ObservationIgnored private var connectionWorker: Task<[String], Never>?
    @ObservationIgnored private var refreshWorker: Task<[ModelArtifactStatus], any Error>?
    var message: String? { didSet { locateRefusal = nil } }
    var isError = false
    var needsDownloadFolder = false
    var loaded = false
    var checking = false
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onUse: ((ModelTier, QualityPreset) -> Void)?
    /// A folder search gave a model card the precision its files make ready.
    @ObservationIgnored var onPrecisionTaken: ((ModelTier, QualityPreset) -> Void)?
    @ObservationIgnored var sourceInUse: ((ModelArtifactStatus) async -> Bool)?
    @ObservationIgnored var tokenProvider: () -> String? = { nil }
    private let sources: ExternalModelStore
    private let preferences: ModelSetupStateStore
    private let installer: ModelInstallService
    private var worker: Task<Void, Never>?
    private var enqueueWorker: Task<Void, Never>?
    private var importWorker: Task<([ImportableComponent], [String]), Never>?
    /// Cancels the detached Verify/Locate hashing, which holds a registry operation lease.
    @ObservationIgnored private var cancelSourceWork: (@Sendable () -> Void)?
    private var scanEpoch = 0
    private var scanWorker: Task<(found: [FoundComponent], notes: [String]), Never>?
    private var scanRoot: URL?
    private var refreshEpoch = 0
    private var lastJournalWrite = Date.distantPast
    private var persistedQualities: [String: String] = [:]
    private var persistedDestination: ModelStorageLocation?
    private var persistedVisionModel: String?
    private var persistedHandPicked: Set<String> = []
    private var persistedJobs: [ModelDownloadJob] = []
    /// The never-saved cards the last completed refresh gave a precision (and saved); a folder
    /// search tells Generate and the sheet about these, not about cards it merely loaded.
    private var migratedTiers: Set<ModelTier> = []
    private var locatingDiscardID: UUID?
    var discardConfirmation: DiscardConfirmation?
    /// Kept download folders are hidden in Finder; the message offers to reveal them.
    struct KeptDownloads: Equatable {
        let message: String
        let folders: [URL]
    }
    var keptDownloads: KeptDownloads?
    private var refusedModelDeletions = Set<String>()

    init(sources: ExternalModelStore = .shared, preferences: ModelSetupStateStore = ModelsLibrary.preferences) {
        self.sources = sources; self.preferences = preferences
        installer = ModelInstallService(stateStore: preferences, sources: sources)
        visionComponent = DescribeService.variant.component
        activeVisionComponent = visionComponent
    }
    var busy: Bool { removingFiles || checking || preparing || scanning || importing || verifyingSourceID != nil || activeJobID != nil }

    /// Quit: cancel every transfer, copy and hash this controller started, so their
    /// operation leases end promptly. Partial downloads stay on disk; the next launch
    /// lists an interrupted job as paused.
    func cancelForTermination() {
        terminating = true
        scanEpoch += 1
        refreshEpoch += 1
        connectionWorker?.cancel()
        refreshWorker?.cancel()
        absentWorker?.cancel()
        enqueueWorker?.cancel()
        worker?.cancel()
        scanWorker?.cancel()
        importWorker?.cancel()
        cancelSourceWork?()
    }
    var quality: QualityPreset {
        get { qualities[tier.rawValue].flatMap(QualityPreset.init(rawValue:)) ?? (tier == .klein4B ? .low : .standard) }
        set { qualities[tier.rawValue] = newValue.rawValue; persistChoices() }
    }
    /// Model cards whose precision was picked with the Precision control.
    private(set) var handPickedTiers: Set<String> = []
    /// The Precision control: a pick by hand, which a folder search never changes.
    func pickQuality(_ newValue: QualityPreset) {
        handPickedTiers.insert(tier.rawValue)
        quality = newValue
    }
    var generationComponents: [ImportableComponent] { ModelSetupCatalog.generation(tier, quality) }
    var components: [ImportableComponent] {
        var result = generationComponents
        if includeDescribe { result.append(visionComponent) }
        if includeObjectSelection { result.append(.sam21Tiny) }
        if includeTraining {
            for component in ModelSetupCatalog.training(tier) where !result.contains(component) { result.append(component) }
        }
        return result
    }
    func selected(_ component: ImportableComponent) -> ModelArtifactStatus? {
        artifacts.first { $0.record.component == component && $0.record.isPreferred }
    }
    func alternatives(for component: ImportableComponent) -> [ModelArtifactStatus] {
        let compatible = ModelSetupCatalog.alternatives(for: component)
        let current = selected(component)?.id
        return artifacts.filter { compatible.contains($0.record.component) && ($0.available || $0.id == current) }
    }

    var pickerSources: [ModelArtifactStatus] { artifacts.filter { $0.available || $0.record.isPreferred } }

    var currentBundle: ModelBundleSelection? {
        let records = generationComponents.compactMap { selected($0)?.record }
        guard records.count == 3 else { return nil }
        return ModelBundleSelection(transformer: ModelArtifactReference(records[0]),
                                    encoder: ModelArtifactReference(records[1]), vae: ModelArtifactReference(records[2]))
    }
    var builtInProfiles: [ModelGenerationProfile] {
        guard let transformer = selected(generationComponents[0])?.record,
              let vae = selected(.vae)?.record else { return [] }
        return ModelGenerationProfile.builtIns(tier: tier, quality: quality, transformer: transformer,
                                              vae: vae, encoders: artifacts.filter(\.available).map(\.record))
    }
    var availableProfiles: [ModelGenerationProfile] {
        profiles.filter { $0.tier == tier } + builtInProfiles
    }
    var selectedProfileID: String {
        guard let bundle = currentBundle else { return "" }
        return availableProfiles.first { $0.matches(tier: tier, quality: quality, bundle: bundle) }?.id ?? ""
    }

    func saveProfile(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80, let bundle = currentBundle else { return }
        guard !profiles.contains(where: { $0.tier == tier && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            message = L10n.tr("A profile with this name already exists. Choose another name."); isError = true; return
        }
        let profile = ModelGenerationProfile(id: UUID().uuidString, name: name, tier: tier, quality: quality, bundle: bundle)
        do {
            let updated = try preferences.update { state in
                var saved = state.profiles ?? []
                saved.append(profile); state.profiles = saved
            }
            profiles = updated.profiles ?? []
            message = L10n.tr("Model profile saved with its exact image model, text encoder and VAE."); isError = false
        } catch { fail(error) }
    }

    func selectProfile(_ id: String) {
        guard let profile = availableProfiles.first(where: { $0.id == id }),
              let profileTier = profile.tier, let profileQuality = profile.quality else { return }
        do {
            let records = try sources.artifacts()
            for reference in profile.bundle.references {
                guard let record = records.first(where: { $0.id == reference.id }),
                      reference.matchesIdentity(ModelArtifactReference(record)) else { throw ExternalModelError.changed }
            }
            guard profile.bundle.references.map(\.component) == ModelSetupCatalog.generation(profileTier, profileQuality) else {
                throw ExternalModelError.changed
            }
            // Persist the quality before changing preferred artifacts. A failed
            // journal write must leave the previous active bundle untouched.
            var previousQuality: String?
            let updated = try preferences.update { state in
                previousQuality = state.qualities[profileTier.rawValue]
                state.qualities[profileTier.rawValue] = profileQuality.rawValue
            }
            do {
                try sources.selectArtifacts(profile.bundle.references.map(\.id))
            } catch {
                let selectionError = error
                do {
                    try preferences.update { state in state.qualities[profileTier.rawValue] = previousQuality }
                } catch {
                    message = L10n.tr("The profile could not be selected: \(selectionError.localizedDescription) The previous precision could not be restored: \(L10n.error(error))")
                    isError = true
                    refresh(clearMessage: false)
                    return
                }
                throw selectionError
            }
            tier = profileTier; qualities = updated.qualities; persistedQualities = updated.qualities
            // A chosen profile pins its precision like a pick in the Precision control.
            handPickedTiers.insert(profileTier.rawValue); persistChoices()
            refresh()
        } catch { fail(error) }
    }

    func removeProfile(_ id: String) {
        do {
            let updated = try preferences.update { state in state.profiles?.removeAll { $0.id == id } }
            profiles = updated.profiles ?? []
        } catch { fail(error) }
    }

    func verifySource(_ artifact: ModelArtifactStatus) {
        guard !busy else { return }
        verifyingSourceID = artifact.id; message = nil; isError = false
        let sources = self.sources
        Task {
            defer { verifyingSourceID = nil; refresh(clearMessage: false) }
            do {
                let work = Task.detached(priority: .utility) { try sources.verifyArtifact(artifact.id) }
                cancelSourceWork = { work.cancel() }
                defer { cancelSourceWork = nil }
                let verified = try await work.value
                message = verified.provenance == nil
                    ? L10n.tr("File checksums recorded. This source is not in the verified profile catalog; it remains a local model.")
                    : L10n.tr("Source verified. Its named model profile is now available.")
                isError = false
            } catch { fail(error) }
        }
    }

    /// A direct source choice also selects its actual precision. Choosing an
    /// encoder must not silently change the transformer's precision (or vice versa).
    private func usePrecision(of component: ImportableComponent) {
        if VisionModelCatalog.option(for: component) != nil { chooseVision(component); return }
        let current = tier.qualitySpec(for: quality)
        var full = current.transformer == .bf16
        var eight = current.encoder == .mlx8bit
        switch component {
        case .transformer4B: full = false
        case .transformer4BBF16: full = true
        case .qwen4B, .qwen8B: eight = true
        case .qwen4B4bit, .qwen8B4bit: eight = false
        default: return
        }
        quality = tier == .klein9B ? (eight ? .best : .standard)
            : full ? (eight ? .best : .better) : (eight ? .medium : .low)
    }
    var missing: [ImportableComponent] { components.filter { selected($0) == nil } }
    var unavailable: [ModelArtifactStatus] { components.compactMap { selected($0) }.filter { !$0.available } }
    var missingBytes: Int64 { missing.reduce(0) { $0 + $1.estimatedBytes } }
    var ready: Bool { loaded && !checking && generationMissing(for: tier).isEmpty }
    /// Gated parts a download may fetch: never connected, or replacing a connection whose folder is gone.
    var gatedDownloads: [ImportableComponent] { components.filter { $0.isGated && (selected($0) == nil || canReplacePart($0)) } }
    var needsToken: Bool { !gatedDownloads.isEmpty }
    var visibleJobs: [ModelDownloadJob] { jobs.filter { $0.state != .complete } }

    private func quality(for tier: ModelTier) -> QualityPreset {
        qualities[tier.rawValue].flatMap(QualityPreset.init(rawValue:)) ?? (tier == .klein4B ? .low : .standard)
    }

    func generationMissing(for tier: ModelTier) -> [ImportableComponent] {
        ModelSetupCatalog.generation(tier, quality(for: tier)).filter { selected($0)?.available != true }
    }

    func editingMissing(for tier: ModelTier) -> [ImportableComponent] {
        ModelSetupCatalog.editing(tier, quality(for: tier)).filter { selected($0)?.available != true }
    }

    func status(for tier: ModelTier) -> String {
        if checking || !loaded { return L10n.tr("Checking…") }
        let missing = generationMissing(for: tier)
        if missing.contains(where: { selected($0) != nil }) { return L10n.tr("Reconnect source") }
        if missing.isEmpty { return editingMissing(for: tier).isEmpty ? L10n.tr("Ready") : L10n.tr("Ready to generate") }
        if visibleJobs.contains(where: { missing.contains($0.component) }) { return L10n.tr("Preparing") }
        return L10n.tr("Not prepared")
    }

    func canDownloadPart(_ component: ImportableComponent) -> Bool {
        selected(component) == nil && !visibleJobs.contains { $0.component == component }
    }

    /// A part whose connected folder is gone can be downloaded again from its recovery line. The
    /// dead connection stays listed (no file is touched); the download becomes the part's source.
    func canReplacePart(_ component: ImportableComponent) -> Bool {
        guard let current = selected(component), !current.available, current.connectionProblem == .folder else { return false }
        return !visibleJobs.contains { $0.component == component }
    }

    /// A button outside Models may be clicked before Models has read its connections: the part
    /// is checked again after the refresh, and a refusal says why in Models' message line.
    /// A failed refresh reports its own error; closing the folder panel is the user's choice.
    func downloadPart(_ component: ImportableComponent) {
        guard !terminating else { return }
        if !loaded || checking {
            refresh(clearMessage: false, migrateQuality: false, then: { [weak self] success in
                if success { self?.downloadPart(component) }
            })
            return
        }
        if visibleJobs.contains(where: { $0.component == component }) {
            message = L10n.tr("\(component.displayName) is already downloading."); isError = false; needsDownloadFolder = false
            return
        }
        let replacing = canReplacePart(component)
        if selected(component) != nil && !replacing {
            message = L10n.tr("\(component.displayName) is already connected; reconnect its folder instead of downloading it again.")
            isError = true; needsDownloadFolder = false
            return
        }
        if preparing || importing || scanning || removingFiles { fail(AppOperationGate.AdmissionError.busy); return }
        if destination == nil { chooseDestination() }
        guard destination != nil else { return }
        enqueueDownloads([component], replacing: replacing ? selected(component).map { [component: $0.id] } ?? [:] : [:])
    }

    private var downloadableEditing: [ImportableComponent] {
        editingMissing(for: tier).filter { !generationComponents.contains($0) }
    }

    var extraEditingParts: [ImportableComponent] { loaded && !checking ? downloadableEditing : [] }

    private func finishRefresh(success: Bool) {
        checking = false
        let completions = afterRefresh
        afterRefresh.removeAll()
        for complete in completions { complete(success) }
    }

    func refresh(clearMessage: Bool = true, migrateQuality: Bool = true, then: ((Bool) -> Void)? = nil) {
        guard !removingFiles, !terminating else { return }
        if clearMessage { message = nil; isError = false; needsDownloadFolder = false }
        if let then { afterRefresh.append(then) }
        refreshWorker?.cancel()
        checking = true
        refreshEpoch += 1
        let epoch = refreshEpoch
        Task {
            defer { if epoch == refreshEpoch { checking = false } }
            do {
                if !loaded {
                    let preferences = self.preferences
                    let state = try await Task.detached(priority: .utility) {
                        try preferences.update { state in
                            state.refreshDestinations()
                            for i in state.jobs.indices where [.downloading, .verifying].contains(state.jobs[i].state) {
                                state.jobs[i].state = .paused
                                state.jobs[i].message = L10n.tr("Interrupted. Resume to continue from saved files.")
                            }
                        }
                    }.value
                    guard epoch == refreshEpoch else { return }
                    qualities = state.qualities; profiles = state.profiles ?? []; destination = state.destination; jobs = state.jobs
                    if let key = state.visionModel, let option = VisionModelCatalog.option(preferenceID: key) { visionComponent = option.component }
                    persistedQualities = state.qualities; persistedDestination = state.destination
                    persistedVisionModel = VisionModelCatalog.option(for: visionComponent)?.preferenceID
                    handPickedTiers = Set(state.handPickedQualities ?? []); persistedHandPicked = handPickedTiers
                    persistedJobs = state.jobs
                    loaded = true
                }
                let sources = self.sources
                let work = Task.detached(priority: .utility) {
                    try sources.adoptManagedFolders()
                    let statuses = try sources.artifacts().map { record in
                        try Task.checkCancellation()
                        do {
                            _ = try sources.resolveArtifact(record.id)
                            return ModelArtifactStatus(record: record, available: true, problem: nil)
                        } catch {
                            let reason = sources.connectionProblem(record, error: error)
                            return ModelArtifactStatus(record: record, available: false,
                                                       problem: error.localizedDescription, connectionProblem: reason)
                        }
                    }
                    // Bookmark resolution can update a moved source. Show its current path.
                    let refreshed = try sources.artifacts()
                    return statuses.map { status in
                        ModelArtifactStatus(record: refreshed.first { $0.id == status.id } ?? status.record,
                                            available: status.available, problem: status.problem,
                                            connectionProblem: status.connectionProblem)
                    }
                }
                refreshWorker = work
                // Cancel pressed after the connect step may come before this worker's start. A Cancel
                // of the connect step itself lets this refresh run, so every screen shows what was kept.
                if importing && refreshCancelRequested { work.cancel() }
                let result = try await work.value
                guard epoch == refreshEpoch else { return }
                artifacts = result
                if countsAbsentConnections { countAbsentConnections() }
                // A model card whose precision was never saved takes the one its connected files
                // allow, on the first Models visit or the first folder search. A saved one stays.
                let unset = ModelTier.allCases.filter { qualities[$0.rawValue] == nil }
                for tier in unset where migrateQuality {
                    // A download listed for a missing part of the card's default precision was asked
                    // for at that precision: the card stays as it is until it ends.
                    guard !generationMissing(for: tier).contains(where: { part in visibleJobs.contains { $0.component == part } })
                    else { continue }
                    let full = selected(.transformer4BBF16)?.available == true && selected(.transformer4B)?.available != true
                    let eight = selected(tier == .klein4B ? .qwen4B : .qwen8B)?.available == true
                    let quality: QualityPreset = tier == .klein9B ? (eight ? .best : .standard)
                        : full ? (eight ? .best : .better) : (eight ? .medium : .low)
                    qualities[tier.rawValue] = quality.rawValue
                }
                if migrateQuality { persistChoices() }
                migratedTiers = migrateQuality ? Set(unset.filter { qualities[$0.rawValue] != nil }) : []
                onChange?()
                finishRefresh(success: true)
                startNext()
            } catch {
                guard epoch == refreshEpoch else { return }
                fail(error)
                finishRefresh(success: false)
            }
        }
    }

    @discardableResult
    private func persistChoices() -> Bool {
        let keys = Set(qualities.keys).union(persistedQualities.keys)
            .filter { qualities[$0] != persistedQualities[$0] }
        let destinationChanged = destination != persistedDestination
        let vision = VisionModelCatalog.option(for: visionComponent)?.preferenceID
        let visionChanged = vision != persistedVisionModel
        let picked = handPickedTiers.subtracting(persistedHandPicked)
        do {
            let state = try preferences.update { state in
                for key in keys { state.qualities[key] = qualities[key] }
                if destinationChanged { state.destination = destination }
                if visionChanged { state.visionModel = vision }
                if !picked.isEmpty { state.handPickedQualities = Set(state.handPickedQualities ?? []).union(picked).sorted() }
            }
            qualities = state.qualities; destination = state.destination
            persistedQualities = state.qualities; persistedDestination = state.destination
            persistedVisionModel = state.visionModel ?? vision
            handPickedTiers = Set(state.handPickedQualities ?? []); persistedHandPicked = handPickedTiers
            if let key = state.visionModel, let option = VisionModelCatalog.option(preferenceID: key) { visionComponent = option.component }
            return true
        } catch {
            qualities = persistedQualities; destination = persistedDestination; handPickedTiers = persistedHandPicked
            if let key = persistedVisionModel, let option = VisionModelCatalog.option(preferenceID: key) { visionComponent = option.component }
            fail(error); return false
        }
    }
    private func saveJobs() throws {
        let previous = Dictionary(uniqueKeysWithValues: persistedJobs.map { ($0.id, $0) })
        let currentIDs = Set(jobs.map(\.id))
        let removedIDs = Set(previous.keys).subtracting(currentIDs)
        let changed = jobs.filter { previous[$0.id] != $0 }
        do {
            let state = try preferences.update { state in
                state.jobs.removeAll { removedIDs.contains($0.id) }
                for job in changed {
                    if let index = state.jobs.firstIndex(where: { $0.id == job.id }) { state.jobs[index] = job }
                    else { state.jobs.append(job) }
                }
            }
            jobs = state.jobs; persistedJobs = state.jobs
        } catch { jobs = persistedJobs; throw error }
    }
    private func fail(_ error: Error) {
        message = error.localizedDescription; isError = true
        if case ModelSetupError.destination = error { needsDownloadFolder = true }
        else { needsDownloadFolder = false }
    }

    func chooseDestination(systemDisk: Bool = false) {
        do {
            let url: URL
            if systemDisk {
                url = sources.modelsRoot
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
                panel.prompt = L10n.tr("Use this folder")
                panel.message = L10n.tr("Choose a folder on this Mac, an external disk, or a network share mounted in Finder. Downloads are saved directly there.")
                guard panel.runModal() == .OK, let choice = panel.url else { return }
                url = choice
            }
            destination = try ModelStorageLocation(url: url)
            if persistChoices() { message = nil; isError = false; needsDownloadFolder = false }
        } catch { fail(error) }
    }

    func downloadMissing() {
        guard unavailable.isEmpty else { return }
        enqueueDownloads(missing)
    }

    func downloadVisionModel() {
        guard selected(visionComponent) == nil, visionFits(visionOption) else { return }
        enqueueDownloads([visionComponent])
    }

    func downloadObjectSelectionModel() {
        guard selected(.sam21Tiny) == nil else { return }
        enqueueDownloads([.sam21Tiny])
    }

    var objectSelectionModelAvailable: Bool { selected(.sam21Tiny)?.available == true }
    var objectSelectionDownload: ModelDownloadJob? {
        jobs.last { $0.component == .sam21Tiny && $0.state != .complete }
    }

    /// The editor's explicit opt-in uses the same journal, queue, validation and
    /// installer as Models. A first-time user need not configure a destination.
    func downloadObjectSelectionModelFromEditor() {
        guard loaded, !checking, !preparing, !importing, !scanning,
              !objectSelectionModelAvailable else { return }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }
        defer { operation.finish() }
        if let job = objectSelectionDownload {
            if job.state == .failed || job.state == .paused { resume(job) }
            return
        }
        enqueueDownloads([.sam21Tiny])
    }

    private func enqueueDownloads(_ components: [ImportableComponent], replacing: [ImportableComponent: String] = [:]) {
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }

        guard loaded, !checking, !preparing, !importing, !scanning else { return }
        let destination = destination
        guard destination != nil || components.allSatisfy({ $0 == .sam21Tiny }) else {
            message = L10n.tr("Choose where to save the models first."); isError = true; needsDownloadFolder = true; return
        }
        let wanted = components.filter { component in !visibleJobs.contains { $0.component == component } }
        guard !wanted.isEmpty else { return }
        preparing = true; message = nil; needsDownloadFolder = false
        let token = tokenProvider()
        enqueueWorker = Task {
            defer { operation.finish() }
            defer { preparing = false }
            do {
                var prepared: [ModelDownloadJob] = []
                for component in wanted {
                    let target = try await installer.destination(for: component, chosen: destination)
                    // Only gated repositories need the token; an expired one makes public repos answer 401.
                    var job = try await installer.prepare(component, destination: target, token: component.isGated ? token : nil)
                    job.replacesArtifactID = replacing[component]
                    prepared.append(job)
                }
                let byDestination = Dictionary(grouping: prepared, by: { $0.destination.url })
                for group in byDestination.values {
                    guard let first = group.first else { continue }
                    let root = try first.destination.resolve()
                    let scope = root.startAccessingSecurityScopedResource()
                    defer { if scope { root.stopAccessingSecurityScopedResource() } }
                    let required = group.flatMap(\.files).reduce(Int64(512 * 1024 * 1024)) { $0 + $1.size }
                    let values: URLResourceValues
                    do {
                        values = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
                    } catch { throw first.destination.normalizedDownloadError(error) }
                    if let free = values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init), free < required {
                        throw ModelImportError.insufficientDisk(needed: required, free: free)
                    }
                }
                guard persistChoices() else { return }
                if persistedJobs.isEmpty {
                    let sources = self.sources
                    try await Task.detached(priority: .utility) { try sources.initializeDownloadRegistry() }.value
                }
                try Task.checkCancellation()
                jobs.append(contentsOf: prepared)
                try saveJobs()
                message = L10n.tr("Missing files queued. You can keep using the app."); isError = false
                startNext()
            } catch { fail(error) }
        }
    }

    private func startNext() {
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }

        guard worker == nil, !importing, var pending = jobs.first(where: { $0.state == .queued }) else { return }
        activeJobID = pending.id
        guard let index = jobs.firstIndex(where: { $0.id == pending.id }) else { return }
        do {
            pending.destination = try preferences.resolveDestination(pending.destination)
            jobs[index].destination = pending.destination
        } catch {
            jobs[index].state = .failed; jobs[index].message = error.localizedDescription
            activeJobID = nil
            do { try saveJobs() } catch { fail(error) }
            fail(error)
            startNext()
            return
        }
        jobs[index].state = .downloading
        do { try saveJobs() } catch { activeJobID = nil; fail(error); return }
        let token = pending.component.isGated ? tokenProvider() : nil
        let job = pending
        worker = Task { [self] in
            defer { operation.finish() }
            do {
                let artifact = try await installer.install(job, token: token) { [weak self] value, status in
                    Task { @MainActor in
                        guard let self, self.activeJobID == job.id, let i = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                        self.jobs[i].progress = value; self.jobs[i].message = status
                        self.jobs[i].state = status == L10n.tr("Verifying file integrity…") ? .verifying : .downloading
                        if Date().timeIntervalSince(self.lastJournalWrite) > 2 {
                            self.lastJournalWrite = Date()
                            do { try self.saveJobs() } catch { self.worker?.cancel(); self.fail(error) }
                        }
                    }
                }
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    jobs[i].state = .complete; jobs[i].progress = 1; jobs[i].artifactID = artifact.id; jobs[i].message = nil
                }
                // Asked for in place of a connection whose folder is gone: the download becomes the
                // part's source while that connection still is. Only the registry's choice changes;
                // the old connection stays listed, and a source chosen meanwhile is kept.
                if let previous = job.replacesArtifactID {
                    let sources = self.sources, id = artifact.id
                    do { try await Task.detached(priority: .utility) { try sources.selectArtifact(id, replacing: previous) }.value }
                    catch { fail(error) }
                }
            } catch {
                if let i = jobs.firstIndex(where: { $0.id == job.id }) {
                    let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                    jobs[i].state = cancelled ? .paused : .failed
                    jobs[i].message = cancelled ? L10n.tr("Paused. Downloaded bytes are kept.")
                        : job.destination.normalizedDownloadError(error).localizedDescription
                }
            }
            do { try saveJobs() } catch { fail(error) }
            activeJobID = nil; worker = nil
            refresh(clearMessage: false)
        }
    }

    func pause(_ job: ModelDownloadJob) {
        guard !removingFiles else { return }
        if activeJobID == job.id { worker?.cancel() }
        else if let i = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[i].state = .paused
            do { try saveJobs() } catch { fail(error) }
        }
    }
    func resume(_ job: ModelDownloadJob) {
        guard !removingFiles, activeJobID != job.id,
              let i = jobs.firstIndex(where: { $0.id == job.id && $0.pendingDiscard == nil }) else { return }
        jobs[i].state = .queued; jobs[i].message = nil
        do { try saveJobs(); startNext() } catch { fail(error) }
    }
    func locateDownload(_ job: ModelDownloadJob) {
        guard !removingFiles, activeJobID != job.id else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.message = L10n.tr("Locate the original download folder after reconnecting its disk or network share.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let replacement = try ModelStorageLocation(url: url)
            let root = try replacement.resolve()
            let scope = root.startAccessingSecurityScopedResource(); defer { if scope { root.stopAccessingSecurityScopedResource() } }
            let stage = root.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
            let final = root.appendingPathComponent("Typhoon Models").appendingPathComponent(job.folderName)
            try ModelInstallService.checkOwner(FileManager.default.fileExists(atPath: stage.path) ? stage : final, under: root, job: job)
            guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
            jobs[i].destination = replacement
            try saveJobs()
            if locatingDiscardID == job.id || job.pendingDiscard != nil {
                locatingDiscardID = nil; message = nil; isError = false; needsDownloadFolder = false
            } else if let revised = jobs.first(where: { $0.id == job.id }) { resume(revised) }
        } catch { fail(error) }
    }

    /// What the confirmation promises; decided by a read-only run of the same proof.
    struct DiscardConfirmation: Equatable {
        let job: ModelDownloadJob
        let keepsFiles: Bool
        let keptBytes: Int64
        /// The check stopped on an error: no size is known, files may remain.
        var checkIncomplete = false
    }

    /// Opens the Discard confirmation with the wording of the outcome that will happen.
    func requestDiscard(_ job: ModelDownloadJob) {
        guard !busy,
              jobs.contains(where: { $0.id == job.id && $0.canDiscard }),
              let lease = try? AppOperationGate.shared.beginMaintenance() else {
            fail(AppOperationGate.AdmissionError.busy); return
        }
        removingFiles = true
        Task {
            defer {
                removingFiles = false
                lease.finish()
                startNext()
            }
            do {
                let preview = try await installer.discardPreview(job.id, lease: lease)
                discardConfirmation = DiscardConfirmation(job: job,
                    keepsFiles: !preview.keptFolders.isEmpty || preview.checkIncomplete, keptBytes: preview.keptBytes,
                    checkIncomplete: preview.checkIncomplete)
            } catch {
                fail(error)
                if needsDownloadFolder { locatingDiscardID = job.id }
            }
        }
    }

    func discard(_ confirmation: DiscardConfirmation) {
        let job = confirmation.job
        guard !busy,
              jobs.contains(where: { $0.id == job.id && $0.canDiscard }),
              let lease = try? AppOperationGate.shared.beginMaintenance() else {
            fail(AppOperationGate.AdmissionError.busy); return
        }
        removingFiles = true
        Task {
            defer {
                removingFiles = false
                lease.finish()
                startNext()
            }
            do {
                // A keep confirmation never turns into a deletion.
                let (state, keptFolders, checkIncomplete) = try await installer.discard(job.id, lease: lease,
                                                                                          allowDeletion: !confirmation.keepsFiles)
                jobs = state.jobs; persistedJobs = state.jobs
                if checkIncomplete {
                    // A disk error stopped the check: never claim the files are gone.
                    let text = ([L10n.tr("The download was removed from the list, but the check of its files could not be completed. Its files may still be in \(job.destination.url.path).")]
                        // The first sentence already says the download left the list.
                        + keptFolders.map { L10n.tr("Files of this download are in \($0.path).") })
                        .joined(separator: "\n")
                    message = text
                    keptDownloads = keptFolders.isEmpty ? nil : KeptDownloads(message: text, folders: keptFolders)
                } else if keptFolders.isEmpty {
                    message = L10n.tr("Download discarded.")
                } else {
                    // The proof failed after the deletion wording was shown: say why the files stayed.
                    let surprise = confirmation.keepsFiles ? nil
                        : L10n.tr("The app could not confirm that these files belong to this download, so it kept them.")
                    let text = ([surprise] + keptFolders.map {
                        L10n.tr("The download was removed from the list. Its files were kept in \($0.path).")
                    }).compactMap { $0 }.joined(separator: "\n")
                    message = text
                    keptDownloads = KeptDownloads(message: text, folders: keptFolders)
                }
                isError = false; needsDownloadFolder = false
            } catch {
                // Reload even on failure: a durable discard may have started.
                let preferences = self.preferences
                if let state = await Task.detached(priority: .utility, operation: {
                    try? preferences.readForMaintenance(lease)
                }).value {
                    jobs = state.jobs; persistedJobs = state.jobs
                }
                fail(error)
                if needsDownloadFolder { locatingDiscardID = job.id }
            }
        }
    }

    func showKeptDownloads() {
        guard let folders = keptDownloads?.folders, !folders.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(folders)
    }

    func chooseSource(for component: ImportableComponent? = nil, location: SearchLocation = .models) {
        guard !scanning, !showsImport, !importing, !removingFiles, !terminating else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.prompt = L10n.tr("Find models")
        panel.message = component.map { L10n.tr("Choose a folder for \($0.displayName). Other components can stay in different folders.") }
            ?? L10n.tr("Choose a model folder or the folder containing your models.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scanSource(url, for: component, location: location)
    }

    func scanSource(_ url: URL, for component: ImportableComponent?, location: SearchLocation = .models) {
        guard !scanning, !importing, !removingFiles, !terminating else { return }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }
        importTarget = component
        searchLocation = location
        connectionResult = nil; connectionProblems = []
        scanResults = []; scanNotes = []; selectedImports = []
        if component == nil { showsImport = true }
        scanRoot = url
        scanning = true; message = nil; isError = false
        scanEpoch += 1
        let epoch = scanEpoch
        let sources = self.sources
        let worker = Task.detached(priority: .utility) {
            defer { operation.finish() }
            let scope = url.startAccessingSecurityScopedResource(); defer { if scope { url.stopAccessingSecurityScopedResource() } }
            return ModelImportService.scanSources(folder: url, externalStore: sources, adoptLegacy: component != nil)
        }
        scanWorker = worker
        Task {
            let result = await worker.value
            guard epoch == scanEpoch else { return }
            scanning = false; scanWorker = nil
            scanResults = result.found; scanNotes = result.notes
            if let component {
                let allowed = ModelSetupCatalog.alternatives(for: component)
                scanResults = result.found.filter { allowed.contains($0.component) }
                if scanResults.isEmpty {
                    scanNotes.insert(L10n.tr("No compatible \(component.displayName) found here. Choose its own folder; the other connected components will be kept."), at: 0)
                }
                let chosen = suggestedImports(for: [component]).first ?? scanResults.first?.id
                selectedImports = Set(chosen.map { [$0] } ?? [])
            } else {
                selectedImports = Set(scanResults.map(\.id))
            }
            copyImported = false; showsImport = true
        }
    }

    func suggestedImports(for components: [ImportableComponent]) -> Set<String> {
        Set(components.compactMap { component in
            let matches = scanResults.filter { $0.component == component }
            let current = selected(component)?.record.source.standardizedFileURL.path
            return (matches.first { $0.sourceURL.standardizedFileURL.path == current } ?? matches.first)?.id
        })
    }

    func cancelScan() {
        scanEpoch += 1; scanWorker?.cancel(); scanWorker = nil; scanning = false; showsImport = false
    }

    /// The view hosting the search sheet went away (editor window closed, editor replaced,
    /// section changed): close the sheet and stop a scan that would reopen it, so no Find
    /// button stays disabled. A connection already running finishes and refreshes on its own.
    func closeFolderSearch(at location: SearchLocation) {
        guard searchLocation == location else { return }
        if scanning { cancelScan() } else { showsImport = false }
    }

    func confirmImport() {
        guard !terminating, !importing else { return }
        if importTarget == nil {
            connectFolder()
            return
        }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }

        guard !importing else { return }
        let found = scanResults.filter { selectedImports.contains($0.id) }
        guard !found.isEmpty else { return }
        if copyImported, destination == nil { message = L10n.tr("Choose a destination before copying."); isError = true; return }
        showsImport = false; importing = true
        let sources = self.sources; let copy = copyImported; let destination = self.destination; let scanRoot = self.scanRoot
        let requested = generationComponents + (includeDescribe ? [visionComponent] : [])
        Task {
            defer { operation.finish() }
            defer { importing = false; refresh(clearMessage: false) }
            let work = Task.detached(priority: .userInitiated) {
                let scope = scanRoot?.startAccessingSecurityScopedResource() ?? false
                defer { if scope { scanRoot?.stopAccessingSecurityScopedResource() } }
                var connected: [ImportableComponent] = []
                var problems: [String] = []
                for item in found {
                    do {
                        let record: ExternalModelStore.Record
                        if copy, let destination {
                            record = try ModelImportService.copyArtifact(item, destination: destination, store: sources)
                        } else { record = try sources.registerArtifact(item.component, source: item.sourceURL) }
                        try sources.selectArtifact(record.id)
                        connected.append(item.component)
                    } catch {
                        problems.append("\(item.component.displayName) — \(item.sourceURL.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                return (connected, problems)
            }
            importWorker = work
            let result = await work.value
            for component in requested {
                let allowed = ModelSetupCatalog.alternatives(for: component)
                if let chosen = result.0.first(where: { $0 == component }) ?? result.0.first(where: { allowed.contains($0) }) {
                    usePrecision(of: chosen)
                }
            }
            isError = !result.1.isEmpty
            message = result.1.isEmpty ? L10n.tr("Selected weights connected. Missing files can be downloaded separately.")
                : L10n.tr("Connected \(result.0.count) components. These sources need attention:") + "\n" + result.1.joined(separator: "\n")
        }
    }

    private func connectFolder() {
        let found = scanResults.filter { selectedImports.contains($0.id) }
        guard !found.isEmpty, !scanning, !removingFiles else { return }
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }

        importing = true
        cancellingConnection = false
        refreshCancelRequested = false
        connectionCancellable = true
        let sources = self.sources, preferences = self.preferences, queue = queuePins, root = scanRoot
        let copy = copyImported
        let work = Task.detached(priority: .userInitiated) {
            defer { operation.finish() }
            let scoped = root?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { root?.stopAccessingSecurityScopedResource() } }
            do {
                let destination: ModelStorageLocation?
                if copy {
                    try Task.checkCancellation()
                    let parent = try ModelFileTree.Directory(path: sources.modelsRoot.deletingLastPathComponent())
                    let name = sources.modelsRoot.lastPathComponent
                    if try parent.statEntry(name) == nil {
                        try FileManager.default.createDirectory(at: sources.modelsRoot, withIntermediateDirectories: false)
                    }
                    guard try parent.child(name) != nil else { throw ExternalModelError.unsafeSource }
                    let location = try ModelStorageLocation(url: sources.modelsRoot)
                    guard location.url.path == sources.modelsRoot.standardizedFileURL.path else {
                        throw ExternalModelError.unsafeSource
                    }
                    destination = location
                } else {
                    destination = nil
                }
                return ModelImportService.connectFound(found, store: sources, preferences: preferences, queue: queue, copyTo: destination)
            } catch { return [L10n.tr(L10n.errorMessage(error))] }
        }
        connectionWorker = work
        Task {
            let problems = await work.value
            connectionCancellable = false
            guard !terminating else { return }
            // A card whose precision was never saved takes one from the found files only after a
            // complete, uncancelled connection; a saved one is reconsidered after any search that
            // was not stopped (takePrecisionTheFilesAllow).
            refresh(clearMessage: false, migrateQuality: !cancellingConnection && problems.isEmpty) { [weak setup = self] success in
                guard let setup else { return }
                let stopped = setup.cancellingConnection
                let refreshStopped = stopped && !success
                setup.importing = false
                setup.cancellingConnection = false
                setup.refreshCancelRequested = false
                setup.connectionWorker = nil
                if refreshStopped { setup.message = nil; setup.isError = false }
                setup.connectionProblems = problems + (success || stopped ? [] : [setup.message].compactMap { $0 })
                // Only the cards this search gave a precision count, and only once that precision is
                // ready: comparing with the state before the search would also count saved cards
                // loaded by its refresh, and an unset card's default.
                var taken = success ? setup.migratedTiers : []
                if success && !stopped { taken.formUnion(setup.takePrecisionTheFilesAllow()) }
                let changed = taken.filter { setup.generationMissing(for: $0).isEmpty }
                // Every card the sheet says "now uses …" for, saved before or never saved, so
                // Generate can follow it.
                for tier in ModelTier.allCases where changed.contains(tier) {
                    setup.onPrecisionTaken?(tier, setup.quality(for: tier))
                }
                let summaries = success ? setup.connectionSummaries(precisionChanged: changed) : []
                setup.connectionResult = stopped ? [L10n.tr("Stopped. The folders connected so far are kept.")] + summaries : summaries
                // A stopped refresh left every screen as it was before the search: show what was connected.
                if refreshStopped { setup.refresh(clearMessage: false, migrateQuality: false) }
            }
        }
    }

    /// During the connect step Cancel stops it; during the refresh after it, Cancel stops the
    /// refresh between records and the sheet says what was kept.
    func cancelConnectingModels() {
        guard importing, !cancellingConnection else { return }
        cancellingConnection = true
        if connectionCancellable { connectionWorker?.cancel() }
        else { refreshCancelRequested = true; refreshWorker?.cancel() }
    }

    /// The folder search's result in plain sentences, one per model card: what is ready, what is
    /// still needed and where to get it. A card with nothing of its own connected is left out
    /// (a 9B-only user reads nothing about 4B), unless no card has anything: then the selected one.
    private func connectionSummaries(precisionChanged: Set<ModelTier>) -> [String] {
        let cards = ModelTier.allCases.filter { tier in
            (ModelSetupCatalog.generation(tier, quality(for: tier)) + ModelSetupCatalog.editing(tier, quality(for: tier)))
                .contains { $0 != .vae && selected($0) != nil }
        }
        return (cards.isEmpty ? [tier] : cards).map { tier in
            let summary = connectionSummary(for: tier)
            guard precisionChanged.contains(tier) else { return summary }
            return L10n.tr("\(tier.shortName) now uses the \(quality(for: tier).label) precision.") + " " + summary
        }
    }

    /// After a folder search, a model card whose precision needs parts that were never connected
    /// takes the best one the connected files make ready to generate. A card that resolves, one
    /// waiting for a moved folder, an unplugged disk or a download, or one whose precision the
    /// user picked (Precision control, a profile, a source of another precision) is never changed;
    /// neither are the selected model and the profiles.
    private func takePrecisionTheFilesAllow() -> Set<ModelTier> {
        for tier in ModelTier.allCases where !handPickedTiers.contains(tier.rawValue) {
            let missing = generationMissing(for: tier)
            guard !missing.isEmpty, missing.allSatisfy({ selected($0) == nil }) else { continue }
            // A missing part with a download listed in Models was asked for at this precision:
            // switching would leave that download finishing for a precision no longer used.
            guard !missing.contains(where: { part in visibleJobs.contains { $0.component == part } }) else { continue }
            let ready = tier.qualityPresets.reversed().first { candidate in
                ModelSetupCatalog.generation(tier, candidate).allSatisfy { selected($0)?.available == true }
            }
            if let ready { qualities[tier.rawValue] = ready.rawValue }
        }
        let taken = ModelTier.allCases.filter { qualities[$0.rawValue] != persistedQualities[$0.rawValue] }
        guard !taken.isEmpty, persistChoices() else { return [] }
        onChange?()
        return Set(taken)
    }

    private func connectionSummary(for tier: ModelTier) -> String {
        let generate = generationMissing(for: tier)
        let edit = ModelSetupCatalog.generation(tier, ModelSetupCatalog.editingQuality(tier))
            .filter { selected($0)?.available != true }
        let name = tier.shortName
        if generate.isEmpty && edit.isEmpty { return L10n.tr("\(name) is ready to generate and edit.") }
        let needed = generate + edit.filter { !generate.contains($0) }
        var sentences = [generate.isEmpty ? L10n.tr("\(name) is ready to generate. Edit image needs \(names(edit)).")
            : edit.isEmpty ? L10n.tr("\(name) is ready to edit. Generate needs \(names(generate)).")
            : L10n.tr("\(name) still needs \(names(needed)).")]
        let reconnect = needed.filter { selected($0) != nil }
        if !reconnect.isEmpty { sentences.append(L10n.tr("Reconnect \(names(reconnect)) in Models.")) }
        let downloads = needed.filter { part in selected(part) == nil && !visibleJobs.contains { $0.component == part } }
        if !downloads.isEmpty {
            let size = downloads.reduce(Int64(0)) { $0 + $1.estimatedBytes }
                .formatted(.byteCount(style: .file).locale(L10n.locale))
            sentences.append(L10n.tr("\(names(downloads)) can be downloaded in Models (\(size))."))
        }
        return sentences.joined(separator: " ")
    }

    private func names(_ parts: [ImportableComponent]) -> String {
        let formatter = ListFormatter()
        formatter.locale = L10n.locale
        let names = parts.map(\.displayName)
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    /// Off the main actor, one connection at a time, for the unavailable ones only. The removal
    /// proves each connection again under the store lock, so a count that went stale cannot
    /// remove a connection that came back.
    private func countAbsentConnections() {
        guard loaded, !terminating else { return }
        absentWorker?.cancel()
        absentEpoch += 1
        let epoch = absentEpoch
        let ids = artifacts.filter { !$0.available }.map(\.id)
        let sources = self.sources
        let pinned = queuePins.snapshot().union(profiles.flatMap { $0.bundle.references.map(\.id) })
        let work = Task.detached(priority: .utility) {
            ids.filter { sources.canForgetAbsentConnection($0, pinned: pinned) }
        }
        absentWorker = work
        Task {
            let absent = await work.value
            guard epoch == absentEpoch, !terminating else { return }
            absentWorker = nil
            absentConnectionIDs = absent
        }
    }

    func forgetAbsentConnections() {
        guard !busy, !terminating, !absentConnectionIDs.isEmpty else { return }
        let ids = absentConnectionIDs, sources = self.sources, preferences = self.preferences, queue = queuePins
        let operation: AppOperationGate.Lease
        do { operation = try AppOperationGate.shared.beginOperation() }
        catch { fail(error); return }
        importing = true
        let work = Task.detached(priority: .utility) {
            defer { operation.finish() }
            var problems: [String] = []
            for id in ids {
                if Task.isCancelled { break }
                do { _ = try sources.forgetAbsentConnection(id, preferences: preferences, queue: queue) }
                catch { problems.append(L10n.tr(L10n.errorMessage(error))) }
            }
            return problems
        }
        connectionWorker = work
        Task {
            let problems = await work.value
            guard !terminating else { return }
            importing = false; connectionWorker = nil
            message = problems.isEmpty ? nil : problems.joined(separator: "\n")
            isError = !problems.isEmpty
            refresh(clearMessage: false, migrateQuality: false)
        }
    }

    func connectReplacementSource() {
        guard let replacementSource = locateRefusal?.replacement, !busy, !terminating else { return }
        verifyingSourceID = replacementSource.component.rawValue
        locateRefusal = nil
        let sources = self.sources
        let work = Task.detached(priority: .utility) {
            let scoped = replacementSource.folder.startAccessingSecurityScopedResource()
            defer { if scoped { replacementSource.folder.stopAccessingSecurityScopedResource() } }
            _ = try sources.connectFoundArtifact(replacementSource.component, at: replacementSource.folder, prefer: true)
        }
        cancelSourceWork = { work.cancel() }
        Task {
            defer { verifyingSourceID = nil; cancelSourceWork = nil }
            do {
                try await work.value
                message = L10n.tr("The folder is connected as a new source."); isError = false
                refresh(clearMessage: false)
            } catch { fail(error) }
        }
    }

    func selectSource(_ id: String) {
        do {
            try sources.selectArtifact(id)
            if let source = artifacts.first(where: { $0.id == id }) {
                let before = quality
                usePrecision(of: source.record.component)
                // A source of another precision is that precision picked by hand.
                if quality != before { handPickedTiers.insert(tier.rawValue); persistChoices() }
            }
            refresh()
        } catch { fail(error) }
    }
    /// Locate may run beside a download, scan, import or refresh, as it always could: every
    /// registry change is serialized by ExternalModelStore. Only a running Verify/Locate,
    /// which owns the single progress slot, excludes it (the buttons are disabled then).
    func locate(_ artifact: ModelArtifactStatus) {
        guard verifyingSourceID == nil, !removingFiles else { return }
        let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.message = artifact.record.component.displayName
        guard panel.runModal() == .OK, let url = panel.url else { return }
        relocate(artifact, to: url)
    }

    /// Locate re-inspects the folder and rehashes every weight of a verified source
    /// (minutes over a network share), so it runs detached like Verify source.
    func relocate(_ artifact: ModelArtifactStatus, to url: URL) {
        guard verifyingSourceID == nil, !removingFiles else { return }
        verifyingSourceID = artifact.id; message = nil; isError = false
        let sources = self.sources
        let component = artifact.record.component
        Task {
            defer { verifyingSourceID = nil }
            do {
                let work = Task.detached(priority: .utility) { () throws -> (located: Bool, canConnect: Bool) in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do { try sources.relocateArtifact(artifact.id, to: url); return (true, false) }
                    catch ExternalModelError.changed {
                        let compatible = ModelImportService.identify(url) == component &&
                            (try? ExternalModelValidation.manifest(at: url, component: component)) != nil
                        return (false, compatible)
                    }
                }
                cancelSourceWork = { work.cancel() }
                defer { cancelSourceWork = nil }
                let result = try await work.value
                if result.located { refresh() }
                else { locateRefusal = LocateRefusal(sourceID: artifact.id, replacement: result.canConnect ? (component, url) : nil) }
            } catch { fail(error) }
        }
    }
    func canRemoveConnection(_ artifact: ModelArtifactStatus) -> Bool {
        artifact.record.owned != true || !artifact.available || artifact.record.pendingDeletion != nil
            || refusedModelDeletions.contains(artifact.id)
    }

    func forget(_ artifact: ModelArtifactStatus) {
        guard canRemoveConnection(artifact) else { return }
        do {
            try sources.forgetArtifact(artifact.id)
            refusedModelDeletions.remove(artifact.id)
            refresh()
        } catch { fail(error) }
    }

    func ownedBytes(for artifact: ModelArtifactStatus) -> Int64 {
        if let size = (artifact.record.pendingDeletion ?? artifact.record.ownedContents)?.tree.bytes { return size }
        if let job = jobs.first(where: { $0.artifactID == artifact.id && $0.state == .complete }) {
            return job.totalBytes
        }
        return Int64(clamping: (artifact.record.manifest ?? []).reduce(UInt64(0)) { total, file in
            let sum = total.addingReportingOverflow(file.size)
            return sum.overflow ? UInt64.max : sum.partialValue
        })
    }

    func deleteFiles(_ artifact: ModelArtifactStatus) {
        guard !busy, let lease = try? AppOperationGate.shared.beginMaintenance() else {
            fail(AppOperationGate.AdmissionError.busy); return
        }
        removingFiles = true
        Task {
            defer { removingFiles = false; lease.finish() }
            if await sourceInUse?(artifact) == true {
                message = L10n.tr("This model is in use. Wait for current work to finish or free model memory, then try again.")
                isError = true; needsDownloadFolder = false
                return
            }
            defer {
                removingFiles = false
                lease.finish()
                refresh(clearMessage: false)
            }
            let sources = self.sources, preferences = self.preferences
            do {
                let outcome = try await Task.detached(priority: .utility) {
                    let state = try? preferences.readForMaintenance(lease)
                    let job = state?.jobs.first { $0.state == .complete && $0.artifactID == artifact.id }
                    return try sources.deleteOwnedArtifact(artifact.id, lease: lease, completedJob: job)
                }.value
                refusedModelDeletions.remove(artifact.id)
                message = outcome == .deleted ? L10n.tr("Model files deleted.")
                    : L10n.tr("The model was removed from the list. Its files were already gone.")
                isError = false; needsDownloadFolder = false
            } catch {
                let (pending, folder) = await Task.detached(priority: .utility) {
                    (sources.pendingDeletionState(artifact.id, lease: lease), sources.deletionFolder(artifact.id, lease: lease))
                }.value
                fail(error)
                let offerDisconnect: Bool
                switch error {
                case ExternalModelError.deletionProof, ExternalModelError.unknownFile, ExternalModelError.unavailable,
                     ExternalModelError.linkedLibrary, ExternalModelError.linkedPath, ExternalModelError.cannotLock:
                    offerDisconnect = true
                case let failure as POSIXError:
                    // A read-only disk or missing permission will not change on a retry.
                    offerDisconnect = [.EROFS, .EACCES, .EPERM].contains(failure.code)
                default:
                    // Busy, registry and other passing failures: a retry can succeed.
                    offerDisconnect = false
                }
                // Disconnecting keeps whatever is left of a partly deleted model. An unreadable
                // registry proves neither a partial deletion nor an intact model.
                let advise = pending == .pending || offerDisconnect
                if advise { refusedModelDeletions.insert(artifact.id) }
                message = [
                    message,
                    pending == .notPending ? L10n.tr("No files were deleted.") : nil,
                    // Name the folder that was checked, which after a remount is not the saved path.
                    folder.map { L10n.tr("The model's files stay in \($0.path).") }
                        ?? L10n.tr("The model's files were last known to be in \(artifact.record.source.path)."),
                    advise ? L10n.tr("Choose Remove connection to keep any remaining files and download the model again.") : nil,
                ].compactMap { $0 }.joined(separator: "\n")
            }
        }
    }
    var visionOption: VisionModelCatalog.Option { VisionModelCatalog.option(for: visionComponent)! }
    var visionReady: Bool { loaded && !checking && selected(visionComponent)?.available == true }
    @ObservationIgnored var installedMemoryGB = SystemRAM.installedGB
    /// A vision model whose estimate exceeds installed memory cannot be chosen, downloaded
    /// or activated (DescribeService refuses to load it as well).
    func visionFits(_ option: VisionModelCatalog.Option) -> Bool { option.fits(installedGB: installedMemoryGB) }

    func chooseVision(_ component: ImportableComponent) {
        guard let option = VisionModelCatalog.option(for: component), visionFits(option) else { return }
        do {
            try preferences.update { $0.visionModel = VisionModelCatalog.option(for: component)?.preferenceID }
            visionComponent = component
            persistedVisionModel = VisionModelCatalog.option(for: component)?.preferenceID
        } catch { fail(error) }
    }

    private func activateVisionModel() throws {
        guard visionFits(visionOption) else {
            throw VisionModelCatalog.MemoryError(estimatedGB: visionOption.estimatedMemoryGB, installedGB: installedMemoryGB)
        }
        _ = try ModelsLibrary.componentURL(visionComponent, store: sources)
        DescribeService.setPreferred(visionComponent)
        activeVisionComponent = visionComponent
    }

    func useVisionModel() {
        guard visionReady else { return }
        do {
            try activateVisionModel()
            message = L10n.tr("\(visionOption.name) selected for Describe, Ask, Compare and auto-caption.")
            isError = false
        } catch { fail(error) }
    }

    func useModel() {
        do {
            _ = try ModelsLibrary.selection(tier: tier, quality: quality, store: sources)
            guard persistChoices() else { return }
            if includeDescribe, visionReady, visionFits(visionOption) { try activateVisionModel() }
            onUse?(tier, quality)
            useCount += 1
            message = L10n.tr("Model selected for image generation."); isError = false
        } catch { fail(error) }
    }
}
