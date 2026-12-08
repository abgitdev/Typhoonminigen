/// A named setup pins all three artifacts. A later source or precision change
/// does not rewrite the profile or an already queued generation.
struct ModelGenerationProfile: Codable, Hashable, Identifiable, Sendable {
    let id: String
    var name: String
    let tierRawValue: String
    let qualityRawValue: String
    let bundle: ModelBundleSelection
}
