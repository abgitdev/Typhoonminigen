import Flux2Core

/// The inference models the app ships: **FLUX.2 Klein 4B** (light tier for 16–24 GB Macs,
/// Apache 2.0, tokenless) and **FLUX.2 Klein 9B** (quality ceiling, 32 GB+, gated).
/// Thin bridge over `Flux2Model`.
///
/// Kept as an enum so the model identity keeps flowing unchanged through the gallery
/// records, model setup and LoRA matching. The engine supports other variants (Dev),
/// but the app deliberately exposes only the two Klein tiers — Dev would make Mistral 24B
/// the text encoder, which cannot fit alongside generation on consumer RAM.
enum ModelTier: String, CaseIterable, Identifiable, Sendable, Codable {
    case klein4B
    case klein9B

    var id: String { rawValue }

    var flux2Model: Flux2Model {
        switch self {
        case .klein4B: return .klein4B
        case .klein9B: return .klein9B
        }
    }

    var displayName: String { flux2Model.displayName }

    /// Short label for chips / pickers / status bar ("Klein 4B").
    var shortName: String {
        switch self {
        case .klein4B: return "Klein 4B"
        case .klein9B: return "Klein 9B"
        }
    }

    var license: String { flux2Model.license }

    /// Klein defaults: 4 steps, guidance 1.0 (NOT the engine's Dev-oriented 50/4.0 init defaults).
    var defaultSteps: Int { flux2Model.defaultSteps }
    var defaultGuidance: Float { flux2Model.defaultGuidance }

    /// The downloadable transformer variant. 4B uses the pre-quantized 8-bit repo
    /// (aydin99/FLUX.2-klein-4B-int8, ~4 GB, tokenless); 9B downloads bf16 (~17 GB, gated)
    /// and quantizes to qint8 on load.
    var transformerVariant: ModelRegistry.TransformerVariant {
        switch self {
        case .klein4B: return .klein4B_8bit
        case .klein9B: return .klein9B_bf16
        }
    }

    /// Whether downloading needs an HF token (9B is gated; 4B is Apache, tokenless).
    var isGated: Bool { transformerVariant.isGated }
}
