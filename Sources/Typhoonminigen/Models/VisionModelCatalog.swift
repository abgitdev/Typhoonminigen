import Foundation

/// Vision-language checkpoints supported by the existing path-based Qwen3.5 loader.
/// These are separate models from the Qwen3 encoders used for FLUX generation.
enum VisionModelCatalog {
    struct Option: Identifiable, Hashable, Sendable {
        let component: ImportableComponent
        /// Preserve the original engine preference IDs for the existing 4B choices.
        let preferenceID: String
        let name: String
        let repoID: String
        let downloadBytes: Int64
        let recommendedMemoryGB: Int
        let quantizationBits: Int
        var id: String { preferenceID }

        /// Admission estimate, not a measured peak: the weights may take at most ~55 % of
        /// installed memory; the vision tower, context and macOS need the rest.
        var estimatedMemoryGB: Int { Int((Double(downloadBytes) / 0.55 / 1_073_741_824).rounded(.up)) }
        func fits(installedGB: Int) -> Bool { estimatedMemoryGB <= installedGB }
    }

    /// Refusal for a selected model that does not fit this Mac (also an older saved choice).
    struct MemoryError: LocalizedError {
        let estimatedGB: Int
        let installedGB: Int
        var errorDescription: String? { L10n.tr("Estimated ~\(estimatedGB) GiB exceeds \(installedGB) GiB installed RAM") }
    }

    /// RAM values are conservative device recommendations, not measured peaks.
    /// They assume FLUX is unloaded; images, context and other apps affect usage.
    static let all: [Option] = [
        Option(component: .qwenVLM3508B4bit, preferenceID: "qwen35-0.8b-4bit",
               name: "Qwen3.5 0.8B · 4-bit", repoID: "mlx-community/Qwen3.5-0.8B-MLX-4bit",
               downloadBytes: 652_029_450, recommendedMemoryGB: 8, quantizationBits: 4),
        Option(component: .qwenVLM352B4bit, preferenceID: "qwen35-2b-4bit",
               name: "Qwen3.5 2B · 4-bit", repoID: "mlx-community/Qwen3.5-2B-MLX-4bit",
               downloadBytes: 1_749_081_964, recommendedMemoryGB: 16, quantizationBits: 4),
        Option(component: .qwenVLM35, preferenceID: "qwen35-4b-4bit",
               name: "Qwen3.5 4B · 4-bit", repoID: "mlx-community/Qwen3.5-4B-MLX-4bit",
               downloadBytes: 3_061_131_350, recommendedMemoryGB: 16, quantizationBits: 4),
        Option(component: .qwenVLM358bit, preferenceID: "qwen35-4b-8bit",
               name: "Qwen3.5 4B · 8-bit", repoID: "mlx-community/Qwen3.5-4B-MLX-8bit",
               downloadBytes: 5_163_526_730, recommendedMemoryGB: 24, quantizationBits: 8),
        Option(component: .qwenVLM359B4bit, preferenceID: "qwen35-9b-4bit",
               name: "Qwen3.5 9B · 4-bit", repoID: "mlx-community/Qwen3.5-9B-MLX-4bit",
               downloadBytes: 5_977_073_021, recommendedMemoryGB: 32, quantizationBits: 4),
        // Qwen3.8 retains the dense qwen3_5 language/vision architecture.
        // This option is independent of the Qwen3 encoders used by FLUX.
        Option(component: .qwenVLM3827B4bit, preferenceID: "qwen38-27b-4bit",
               name: "Qwen3.8 27B Uncensored · 4-bit", repoID: "orcarouter/Qwen3.8-27B-Uncensored-MLX",
               downloadBytes: 16_081_512_137, recommendedMemoryGB: 32, quantizationBits: 4)
    ]

    static func option(for component: ImportableComponent) -> Option? {
        all.first { $0.component == component }
    }

    static func option(preferenceID: String) -> Option? {
        all.first { $0.preferenceID == preferenceID }
    }
}
