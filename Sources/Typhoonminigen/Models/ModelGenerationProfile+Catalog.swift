/// Catalog interpretation is separate from the Foundation-only persisted data.
/// Unknown future family/precision values cannot silently become a 4B setup.
extension ModelGenerationProfile {
    var tier: ModelTier? { ModelTier(rawValue: tierRawValue) }
    var quality: QualityPreset? { QualityPreset(rawValue: qualityRawValue) }

    init(id: String, name: String, tier: ModelTier, quality: QualityPreset, bundle: ModelBundleSelection) {
        self.init(id: id, name: name, tierRawValue: tier.rawValue, qualityRawValue: quality.rawValue, bundle: bundle)
    }

    func matches(tier: ModelTier, quality: QualityPreset, bundle: ModelBundleSelection) -> Bool {
        self.tier == tier && self.quality == quality
            && zip(self.bundle.references, bundle.references).allSatisfy { $0.0.matchesIdentity($0.1) }
    }

    /// Built-in choices reuse the selected image model and VAE. Only a source
    /// with independently verified provenance receives a named encoder profile.
    static func builtIns(tier: ModelTier, quality: QualityPreset, transformer: ExternalModelStore.Record,
                         vae: ExternalModelStore.Record, encoders: [ExternalModelStore.Record]) -> [Self] {
        let compatible = ModelSetupCatalog.alternatives(for: ModelSetupCatalog.generation(tier, quality)[1])
        return encoders.filter { compatible.contains($0.component) && $0.provenance != nil }
            .sorted { $0.id < $1.id }
            .map { encoder in
                let eightBit = encoder.component == .qwen4B || encoder.component == .qwen8B
                let fullTransformer = transformer.component == .transformer4BBF16
                let selectedQuality: QualityPreset = tier == .klein9B ? (eightBit ? .best : .standard)
                    : fullTransformer ? (eightBit ? .best : .better) : (eightBit ? .medium : .low)
                return Self(id: "builtin-\(tier.rawValue)-\(encoder.id)",
                            name: (encoder.provenance!.kind == .standard ? L10n.tr("Standard") : "ponpoke uncensored")
                                + " · " + encoder.component.precision,
                            tier: tier, quality: selectedQuality,
                            bundle: ModelBundleSelection(transformer: ModelArtifactReference(transformer),
                                                         encoder: ModelArtifactReference(encoder),
                                                         vae: ModelArtifactReference(vae)))
            }
    }
}
