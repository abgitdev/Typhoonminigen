import Foundation
import Flux2Core

extension ImportableComponent {
    var roleTitle: String {
        switch role {
        case "transformer": return L10n.tr("Image model")
        case "encoder": return L10n.tr("Text encoder")
        case "vae": return L10n.tr("Image decoder (VAE)")
        case "segmentation": return L10n.tr("Object selection model")
        default: return L10n.tr("Image description model")
        }
    }
    var role: String {
        switch self {
        case .sam21Tiny: return "segmentation"
        case .transformer4B, .transformer4BBF16, .transformer9B, .transformer4BBase, .transformer9BBase: return "transformer"
        case .vae: return "vae"
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit: return "vision"
        default: return "encoder"
        }
    }
    var repo: String {
        switch self {
        case .transformer4B: return "aydin99/FLUX.2-klein-4B-int8"
        case .transformer4BBF16, .vae: return "black-forest-labs/FLUX.2-klein-4B"
        case .transformer9B: return "black-forest-labs/FLUX.2-klein-9B"
        case .transformer4BBase: return "black-forest-labs/FLUX.2-klein-base-4B"
        case .transformer9BBase: return "black-forest-labs/FLUX.2-klein-base-9B"
        default: return relPath
        }
    }
    var downloadSubfolder: String? { self == .vae ? "vae" : nil }
    var isGated: Bool { self == .transformer9B || self == .transformer9BBase || self == .qwenVLM3827B4bit }
    var estimatedBytes: Int64 {
        switch self {
        case .sam21Tiny: return ModelSegmentationCatalog.downloadBytes
        case .transformer4B: return 3_877_662_496
        case .transformer4BBF16, .transformer4BBase: return 7_751_125_802
        case .transformer9B, .transformer9BBase: return 18_157_214_176
        case .vae: return 168_121_699
        case .qwen4B: return 4_290_107_621
        case .qwen4B4bit: return 2_278_971_049
        case .qwen8B: return 8_719_011_118
        case .qwen8B4bit: return 4_623_783_939
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            return VisionModelCatalog.option(for: self)!.downloadBytes
        }
    }
    var precision: String {
        switch self {
        case .sam21Tiny: return "Float16 / Core ML"
        case .qwen4B4bit, .qwen8B4bit, .qwenVLM35, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit: return "MLX 4-bit"
        case .qwen4B, .qwen8B, .qwenVLM358bit: return "MLX 8-bit"
        case .transformer4B: return "int8"
        case .vae: return "BF16"
        default: return "BF16"
        }
    }
}

enum ModelSetupCatalog {
    /// Alternatives for one explicit component picker; never mix model families
    /// or replace the distilled image model with training weights.
    static func alternatives(for component: ImportableComponent) -> [ImportableComponent] {
        switch component {
        case .transformer4B, .transformer4BBF16: return [.transformer4B, .transformer4BBF16]
        case .qwen4B, .qwen4B4bit: return [.qwen4B4bit, .qwen4B]
        case .qwen8B, .qwen8B4bit: return [.qwen8B4bit, .qwen8B]
        case .qwenVLM35, .qwenVLM358bit: return [.qwenVLM35, .qwenVLM358bit]
        default: return [component]
        }
    }
    static func generation(_ tier: ModelTier, _ quality: QualityPreset) -> [ImportableComponent] {
        let spec = tier.qualitySpec(for: quality)
        let transformer: ImportableComponent = tier == .klein9B ? .transformer9B : spec.transformer == .bf16 ? .transformer4BBF16 : .transformer4B
        let encoder: ImportableComponent = tier == .klein9B
            ? (spec.encoder == .mlx4bit ? .qwen8B4bit : .qwen8B)
            : (spec.encoder == .mlx4bit ? .qwen4B4bit : .qwen4B)
        return [transformer, encoder, .vae]
    }
    static func editingQuality(_ tier: ModelTier) -> QualityPreset { tier == .klein9B ? .compact : .better }

    static func regionQuality(_ tier: ModelTier, _ quality: QualityPreset) -> QualityPreset {
        tier == .klein9B ? .compact : quality
    }

    static func editing(_ tier: ModelTier, _ quality: QualityPreset) -> [ImportableComponent] {
        let edit = generation(tier, editingQuality(tier))
        return edit + generation(tier, regionQuality(tier, quality)).filter { !edit.contains($0) }
    }

    static func editingNeedsText(_ parts: [ImportableComponent]) -> String {
        let formatter = ListFormatter()
        formatter.locale = L10n.locale
        let names = parts.map(\.displayName)
        return L10n.tr("Edit image needs \(formatter.string(from: names) ?? names.joined(separator: ", ")).")
    }

    static func downloadTitle(_ part: ImportableComponent) -> String {
        let size = part.estimatedBytes.formatted(.byteCount(style: .file).locale(L10n.locale))
        return L10n.tr("Download · \(size)")
    }

    static func training(_ tier: ModelTier) -> [ImportableComponent] {
        [tier == .klein4B ? .transformer4BBase : .transformer9BBase,
         tier == .klein4B ? .qwen4B4bit : .qwen8B4bit, .vae]
    }
}

/// Models can hold several sources for each part, and a feature may need a precision that Models
/// is not showing, so a bare "unavailable" leaves the user guessing which part to reconnect.
struct ModelPartUnavailableError: LocalizedError {
    let component: ImportableComponent
    let underlying: any Error
    var problem: ModelConnectionProblem? = nil
    var download: ImportableComponent? {
        if case ModelSetupError.missing = underlying { return component }
        return nil
    }
    var errorDescription: String? {
        if download != nil { return L10n.tr("Missing model part: \(component.displayName).") }
        let reason = problem?.errorDescription ?? underlying.localizedDescription
        return L10n.tr("Unavailable part: \(component.roleTitle) · \(component.displayName). \(reason)")
    }
}

enum ModelsLibrary {
    static let preferences = ModelSetupStateStore(url: AppPaths.appSupport.appendingPathComponent("model-setup.json"))

    /// Tier changes should land on a resolvable setup already on this Mac.
    /// Preserve explicit replay quality elsewhere; this policy is only for tier switches.
    static func preparedQuality(tier: ModelTier, current: QualityPreset) -> QualityPreset {
        let store = ExternalModelStore.shared
        let preferences = Self.preferences
        let supported = tier.qualityPresets
        func ready(_ quality: QualityPreset) -> Bool {
            supported.contains(quality) && (try? selection(tier: tier, quality: quality, store: store)) != nil
        }
        if ready(current) { return current }
        let selected = (try? storedQuality(tier: tier)) ?? (tier == .klein4B ? .low : .standard)
        if ready(selected) { return selected }
        return supported.first(where: ready) ?? tier.defaultQuality
    }

    /// The rung Models keeps for `tier`, read from its preferences only. The main actor may use it
    /// while Models holds the model store; `preparedQuality` confirms it off the main actor.
    /// Models' own default when none is kept, the tier default when the kept one is not offered
    /// for the tier; throws when the preferences cannot be read right now.
    static func storedQuality(tier: ModelTier) throws -> QualityPreset {
        guard let raw = try preferences.read().qualities[tier.rawValue] else { return tier == .klein4B ? .low : .standard }
        guard let stored = QualityPreset(rawValue: raw), tier.qualityPresets.contains(stored) else { return tier.defaultQuality }
        return stored
    }

    static func selection(tier: ModelTier, quality: QualityPreset,
                          store: ExternalModelStore = .shared, namingFailedPart: Bool = false,
                          explainsConnection: Bool = false) throws -> ModelBundleSelection {
        try selection(components: ModelSetupCatalog.generation(tier, quality), store: store,
                      namingFailedPart: namingFailedPart, explainsConnection: explainsConnection)
    }

    /// `namingFailedPart` is for warnings shown to the user; queue and engine callers keep the
    /// plain store error, which their offline/retry decisions match on.
    static func selection(components: [ImportableComponent], store: ExternalModelStore = .shared,
                          namingFailedPart: Bool = false, explainsConnection: Bool = false) throws -> ModelBundleSelection {
        try store.adoptManagedFolders()
        let refs = try components.map { component -> ModelArtifactReference in
            guard let record = try store.preferredArtifact(component) else {
                let error = ModelSetupError.missing(component.displayName)
                if explainsConnection { throw ModelPartUnavailableError(component: component, underlying: error) }
                throw error
            }
            do { _ = try store.resolveArtifact(record.id) } catch {
                guard namingFailedPart else { throw error }
                let problem = explainsConnection ? store.connectionProblem(record, error: error) : nil
                throw ModelPartUnavailableError(component: component, underlying: error, problem: problem)
            }
            return ModelArtifactReference(record)
        }
        guard refs.count == 3 else { throw ExternalModelError.registry }
        return ModelBundleSelection(transformer: refs[0], encoder: refs[1], vae: refs[2])
    }

    /// The part's connection when it exists but cannot be used now, with the reason Models shows
    /// for it; nil when the part resolves or was never connected.
    static func unavailablePart(_ component: ImportableComponent, store: ExternalModelStore = .shared) -> ModelPartUnavailableError? {
        guard let record = try? store.preferredArtifact(component) else { return nil }
        do { _ = try store.resolveArtifact(record.id); return nil } catch {
            return ModelPartUnavailableError(component: component, underlying: error,
                                             problem: store.connectionProblem(record, error: error))
        }
    }

    /// `namingFailedPart` as for `selection`: only user-facing warnings name the part.
    static func resolve(_ selection: ModelBundleSelection, store: ExternalModelStore = .shared,
                        namingFailedPart: Bool = false, explainsConnection: Bool = false) throws -> Flux2ModelPaths {
        let paths = try selection.references.map { ref in
            do { return try resolveReference(ref, store: store) } catch {
                guard namingFailedPart else { throw error }
                let saved = explainsConnection ? (try? store.artifacts().first { $0.id == ref.id }) : nil
                throw ModelPartUnavailableError(component: ref.component, underlying: error,
                                                problem: saved.map { store.connectionProblem($0, error: error) })
            }
        }
        return Flux2ModelPaths(transformer: paths[0], textEncoder: paths[1], vae: paths[2])
    }

    static func resolveReference(_ ref: ModelArtifactReference, store: ExternalModelStore = .shared) throws -> URL {
        guard let record = try store.artifacts().first(where: { $0.id == ref.id }), ModelArtifactReference(record).matchesIdentity(ref) else {
            throw ExternalModelError.changed
        }
        return try store.resolveArtifact(ref.id)
    }

    /// Retain the exact identity while refreshing descriptive evidence for a new render.
    static func described(_ selection: ModelBundleSelection) throws -> ModelBundleSelection {
        let store = ExternalModelStore.shared
        let refs = try selection.references.map { ref -> ModelArtifactReference in
            _ = try resolveReference(ref, store: store)
            guard let record = try store.artifacts().first(where: { $0.id == ref.id }) else { throw ExternalModelError.changed }
            return ModelArtifactReference(record)
        }
        return ModelBundleSelection(transformer: refs[0], encoder: refs[1], vae: refs[2])
    }

    static func componentURL(_ component: ImportableComponent, store: ExternalModelStore = .shared) throws -> URL {
        try store.adoptManagedFolders()
        guard let record = try store.preferredArtifact(component) else { throw ModelSetupError.missing(component.displayName) }
        return try store.resolveArtifact(record.id)
    }
}
