import Foundation
import ImageIO

/// FLUX.2 metadata uses the ordinary model/seed/steps and a single replay composition.
/// It never infers an ordinary generation from a malformed present Region recipe.
enum RegionPersistencePolicy {
    static func validateGeneration(_ generation: Generation) throws {
        guard let replay = generation.replay, let composition = replay.regionComposition else { return }
        try replay.validatePortableRecipe()
        guard [ModelTier.klein4B.rawValue, ModelTier.klein9B.rawValue].contains(generation.modelTier),
              generation.width == composition.canvasWidth, generation.height == composition.canvasHeight,
              (1...20).contains(generation.steps), generation.guidance == 1,
              generation.modelTier != ModelTier.klein9B.rawValue || generation.quality == QualityPreset.compact.rawValue,
              generation.enhancedPrompt == nil, generation.characterSheet == nil,
              generation.characterSheetSubject == nil, (generation.loras ?? []).isEmpty,
              generation.loraName == nil, generation.referenceImagePath == nil,
              (generation.referenceImagePaths ?? []).isEmpty,
              Data(generation.prompt.utf8) == Data(replay.rawPrompt.utf8) else { throw RegionValidationError.invalidRecipe }
    }

    static func recipeJSON(request: GenerationRequest, replay: GenerationReplay?,
                           imageWidth: Int, imageHeight: Int, enhancedPrompt: String?) throws -> String? {
        guard request.regionComposition != nil || replay?.regionComposition != nil else { return replay?.portableJSON }
        guard let composition = request.regionComposition, let replay,
              replay.regionComposition == composition, enhancedPrompt == nil,
              Data(replay.rawPrompt.utf8) == Data(request.prompt.utf8),
              imageWidth == composition.canvasWidth, imageHeight == composition.canvasHeight else {
            throw RegionValidationError.invalidRecipe
        }
        try RegionGenerationPolicy.validateOriginalRequest(request, referenceCount: 0, hasEdit: false,
            previewEachStep: false, previewEveryStep: false, hasCheckpoint: false)
        try replay.validatePortableRecipe()
        guard let text = replay.portableJSON,
              let decoded = try GenerationReplay.decodeRecipe(text, recipePresent: true), decoded == replay else {
            throw RegionValidationError.invalidRecipe
        }
        return text
    }

    static func validatePNGEnvelope(_ recipe: PNGMetadata.Recipe, replay: GenerationReplay?) throws {
        guard !recipe.replayMalformed else { throw RegionValidationError.invalidRecipe }
        guard let replay, let composition = replay.regionComposition else { return }
        try replay.validatePortableRecipe()
        let tier: ModelTier
        switch recipe.modelName {
        case "FLUX.2 \(ModelTier.klein4B.shortName)": tier = .klein4B
        case "FLUX.2 \(ModelTier.klein9B.shortName)": tier = .klein9B
        default: throw RegionValidationError.invalidRecipe
        }
        guard recipe.width == composition.canvasWidth, recipe.height == composition.canvasHeight,
              let steps = recipe.steps, (1...20).contains(steps), recipe.guidance == 1, recipe.seed != nil,
              tier != .klein9B || recipe.quality == QualityPreset.compact.rawValue,
              recipe.loras.isEmpty, recipe.characterSheetLayout == nil, recipe.characterSheetSubject == nil,
              !recipe.hadNegativePrompt, Data(recipe.prompt.utf8) == Data(replay.rawPrompt.utf8) else {
            throw RegionValidationError.invalidRecipe
        }
    }

    static func validatePNGHeader(_ url: URL, replay: GenerationReplay?) throws {
        guard let composition = replay?.regionComposition else { return }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == "public.png", CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue == composition.canvasWidth,
              (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue == composition.canvasHeight else {
            throw RegionValidationError.invalidRecipe
        }
    }

}
