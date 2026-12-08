import Foundation
import CoreGraphics
import FluxTextEncoders

/// Uses the explicitly selected local Qwen vision model for all image-understanding tools.
/// Callers hold the engine's exclusive vision claim through loading, inference and unloading.
/// Models are installed in the Models section; these operations never download weights implicitly.
enum DescribeService {
    private static let preferenceKey = "preferredVLMVariant"

    /// Existing 4B preference IDs remain valid; installing another model never changes this choice.
    static var variant: VisionModelCatalog.Option {
        if let key = AppRuntime.defaults.string(forKey: preferenceKey),
           let option = VisionModelCatalog.option(preferenceID: key) { return option }
        let component: ImportableComponent = (try? ModelsLibrary.componentURL(.qwenVLM358bit)) != nil
            ? .qwenVLM358bit : .qwenVLM35
        let option = VisionModelCatalog.option(for: component)!
        if let operation = try? AppOperationGate.shared.beginOperation() {
            AppRuntime.defaults.set(option.preferenceID, forKey: preferenceKey)
            operation.finish()
        }
        return option
    }

    static func setPreferred(_ component: ImportableComponent) {
        guard let operation = try? AppOperationGate.shared.beginOperation() else { return }
        defer { operation.finish() }
        guard let option = VisionModelCatalog.option(for: component) else { return }
        AppRuntime.defaults.set(option.preferenceID, forKey: preferenceKey)
    }

    /// Snapshot the selected source before suspension and clear partial loads on failure.
    static func loadSelectedModel(onStatus: @escaping @Sendable (String) -> Void) async throws {
        try AppRuntime.requireExternalExecution()
        let selected = variant
        // Neither an old stored choice nor a connected folder may bypass the Models gate.
        guard selected.fits(installedGB: SystemRAM.installedGB) else {
            throw VisionModelCatalog.MemoryError(estimatedGB: selected.estimatedMemoryGB, installedGB: SystemRAM.installedGB)
        }
        let path = try ModelsLibrary.componentURL(selected.component)
        try Task.checkCancellation()
        onStatus(L10n.tr("Loading \(selected.name)…"))
        do {
            try await FluxTextEncoders.shared.loadQwen35VLM(from: path.path)
            try Task.checkCancellation()
        } catch {
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            throw error
        }
    }

    // MARK: - Workshop caption instructions (concept-type presets)

    /// Default auto-caption instruction per concept type, sent as the VLM SYSTEM prompt.
    /// Adapted from ai-toolkit's captioner prompt. Subject presets (object/pet/person) use the
    /// standard subject-LoRA trick — describe the scene/pose/lighting/context and name the subject
    /// only by its class word, so the LoRA (not the caption) owns the identity; the Style preset is
    /// the inverse. None of them mention the trigger word: captions are stored bare and the engine
    /// prepends the trigger at train time.
    static func captionInstruction(for conceptType: ConceptType) -> String {
        let voice = "Be decisive and concrete. Write one flowing paragraph of plain prose — "
            + "no preamble like \"This image shows\", no lists, no quotes. Output only the caption."
        switch conceptType {
        case .object:
            return "Caption this image as if the caption were used to generate it with an image model. "
                + "Describe the scene, the subject's pose and placement, the camera angle and framing, "
                + "the lighting and the background. Refer to the main subject only briefly by a simple "
                + "class word (for example \"a lamp\" or \"a mug\") — do not describe its brand, exact "
                + "colors or distinctive details; the model learns those from the pixels. " + voice
        case .pet:
            return "Caption this image as if the caption were used to generate it with an image model. "
                + "Describe the scene, the animal's pose and placement, the camera angle and framing, "
                + "the lighting and the background. Refer to the animal only briefly by a simple class "
                + "word (for example \"a dog\" or \"a cat\") — do not describe its breed, coloring or "
                + "distinctive markings; the model learns those from the pixels. " + voice
        case .person:
            return "Caption this image as if the caption were used to generate it with an image model. "
                + "Describe the scene, the person's pose and placement, the camera angle and framing, "
                + "the clothing, the lighting and the background. Refer to the person only briefly by a "
                + "simple class word (\"a person\", \"a woman\", \"a man\") — do not describe their face, "
                + "hair or distinctive features; the model learns those from the pixels. " + voice
        case .style:
            return "Caption this image as if the caption were used to generate it with an image model. "
                + "Describe only what is depicted — the subjects, objects, setting, composition and "
                + "camera angle. Do not describe the artistic style, medium, color palette or rendering "
                + "technique — the style itself must stay out of the caption. " + voice
        }
    }

    /// Load the selected local model, describe every image, then unload. Status strings are
    /// streamed to `onStatus`. The blocking inference runs OFF the main thread.
    ///
    /// - Parameter onResult: fired after EACH image with (index into `images`, caption) so callers
    ///   can persist captions as they land instead of all-at-once at the end.
    static func describe(
        images: [CGImage],
        context: String?,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: (@Sendable (Int, String) -> Void)? = nil
    ) async throws -> [String] {
        try await loadSelectedModel(onStatus: onStatus)
        do {
            var out: [String] = []
            for (i, img) in images.enumerated() {
                // Honor a user Cancel between images (one image's inference itself is
                // uninterruptible; completed captions remain saved).
                try Task.checkCancellation()
                let noun = L10n.tr("reference")
                onStatus(images.count > 1 ? L10n.tr("Describing \(noun) \(i + 1) of \(images.count)…")
                                          : L10n.tr("Describing \(noun)…"))
                // The inference is synchronous and heavy (~10–30 s) — keep it off-main
                // even if the caller awaited us from the MainActor.
                let result = try await Task.detached(priority: .userInitiated) { () throws -> GenerationResult in
                    try FluxTextEncoders.shared.describeImageForFlux(image: img, context: context)
                }.value
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(text)
                onResult?(i, text)
            }
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            return out
        } catch {
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            throw error
        }
    }

    /// Parsed reference-vs-generated fidelity scores (app-side type so view models don't import the engine).
    struct ComparisonResult: Sendable {
        let sceneScore: Int
        let styleScore: Int
        let sceneReason: String
        let styleReason: String
    }

    /// Free-form question about ONE image (the VLM "ask anything" path): load → ask → unload.
    static func ask(
        about image: CGImage,
        question: String,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try await loadSelectedModel(onStatus: onStatus)
        do {
            try Task.checkCancellation()
            onStatus(L10n.tr("Thinking…"))
            let result = try await Task.detached(priority: .userInitiated) {
                try FluxTextEncoders.shared.analyzeImageWithQwen35(image: image, prompt: question)
            }.value
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            throw error
        }
    }

    /// Score a generated image against its reference (FLUX.2 scene+style): load → compare → unload.
    static func compare(
        reference: CGImage,
        generated: CGImage,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> ComparisonResult {
        try await loadSelectedModel(onStatus: onStatus)
        do {
            try Task.checkCancellation()
            onStatus(L10n.tr("Comparing to reference…"))
            let c = try await Task.detached(priority: .userInitiated) {
                try FluxTextEncoders.shared.compareImagesForFlux(reference: reference, generated: generated)
            }.value
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            return ComparisonResult(sceneScore: c.sceneScore, styleScore: c.styleScore,
                                    sceneReason: c.sceneReason, styleReason: c.styleReason)
        } catch {
            await MainActor.run { FluxTextEncoders.shared.unloadQwen35VLM() }
            throw error
        }
    }
}
