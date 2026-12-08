import Foundation

/// A persisted record of one generated image. Pure Foundation (no engine import) so the
/// gallery/persistence layer stays decoupled from engine types.
struct Generation: Codable, Identifiable, Sendable, Hashable {
    let id: UUID
    let prompt: String
    let enhancedPrompt: String?  // rewritten prompt the engine actually used when "Enhance" was on; nil otherwise / old records
    /// Old edit records may store the engine instruction in prompt/enhancedPrompt.
    /// Present user intent without rewriting historical replay provenance.
    var displayPrompt: String { replay?.localEdit != nil ? replay!.rawPrompt : prompt }
    var displayEnhancedPrompt: String? { replay?.localEdit != nil ? nil : enhancedPrompt }
    let seed: UInt64
    let modelTier: String        // ModelTier.rawValue
    let steps: Int
    let guidance: Float
    var modelSelection: ModelBundleSelection? = nil
    var modelRuntime: ModelRuntimeSnapshot? = nil
    var characterSheet: CharacterSheetSettings? = nil
    var characterSheetSubject: String? = nil
    var replay: GenerationReplay? = nil
    /// Region settings live in the replay so metadata has one authoritative copy.
    var regionComposition: RegionComposition? { replay?.regionComposition }
    let quality: String?         // QualityPreset.rawValue (Low/Medium/…); nil for old records
    let width: Int
    let height: Int
    let loraName: String?        // legacy single-LoRA fields; saves still fill them
    let loraScale: Float?        // with the FIRST applied adapter
    let loras: [LoRAUse]?        // full applied set, nil for old records / no LoRA
    let createdAt: Date
    let imageFileName: String    // relative to AppPaths.images
    var referenceImagePath: String?      // legacy single reference (older records)
    var referenceImagePaths: [String]?   // I2I reference file paths (up to 4, informational)
    /// Hashes aligned to the surviving ordinary I2I paths after reference deletion.
    /// Historical replay hashes/count remain unchanged for provenance and missing-ref notices.
    var referenceImagePixelHashes: [String]? = nil
    /// Ordered SHA-256 identities of private lossless copies of the actual inference inputs.
    var managedReferenceIDs: [String]? = nil
    let durationSeconds: Double?     // wall-clock seconds the generation took (nil for old records)
    let secondsPerStep: Double?      // smoothed denoise pace (nil for old records)
    let peakRAMGB: Double?           // sampled app phys_footprint maximum in GiB (legacy key preserved)

    init(
        id: UUID = UUID(),
        prompt: String,
        enhancedPrompt: String? = nil,
        seed: UInt64,
        modelTier: String,
        steps: Int,
        guidance: Float,
        quality: String? = nil,
        width: Int,
        height: Int,
        loraName: String? = nil,
        loraScale: Float? = nil,
        loras: [LoRAUse]? = nil,
        createdAt: Date = Date(),
        imageFileName: String,
        referenceImagePath: String? = nil,
        referenceImagePaths: [String]? = nil,
        durationSeconds: Double? = nil,
        secondsPerStep: Double? = nil,
        peakRAMGB: Double? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.enhancedPrompt = enhancedPrompt
        self.seed = seed
        self.modelTier = modelTier
        self.steps = steps
        self.guidance = guidance
        self.quality = quality
        self.width = width
        self.height = height
        self.loraName = loraName
        self.loraScale = loraScale
        self.loras = loras
        self.createdAt = createdAt
        self.imageFileName = imageFileName
        self.referenceImagePath = referenceImagePath
        self.referenceImagePaths = referenceImagePaths
        self.durationSeconds = durationSeconds
        self.secondsPerStep = secondsPerStep
        self.peakRAMGB = peakRAMGB
    }

    /// Absolute URL of the image on disk.
    var imageURL: URL { StoredPath.displayURL(for: imageFileName, in: AppPaths.images) }

    /// Applied-LoRA display lines ("name @ 0.50"), falling back to the legacy single-LoRA fields.
    var loraSummary: [String] {
        if let loras, !loras.isEmpty {
            return loras.map { "\($0.name) @ \(String(format: "%.2f", $0.scale))" }
        }
        if let loraName {
            if let loraScale { return ["\(loraName) @ \(String(format: "%.2f", loraScale))"] }
            return [loraName]
        }
        return []
    }

    /// Reference file names for display, falling back to the legacy single reference.
    var referenceNames: [String] {
        if let paths = referenceImagePaths, !paths.isEmpty {
            return paths.map { ($0 as NSString).lastPathComponent }
        }
        if let single = referenceImagePath { return [(single as NSString).lastPathComponent] }
        return []
    }
}
