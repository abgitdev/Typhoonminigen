import Foundation

/// Runs the actual catalog, Generate form and queue request builder without inference.
@main struct OwnerRenderedCardChecks {
    struct Expected: Decodable {
        let id, studio, title, note, prompt, tier, quality, seed: String
        let steps, width, height: Int
        let guidance: Float
    }

    @MainActor static func main() throws {
        precondition(AppRuntime.isIsolated)
        try AppRuntime.prepare()
        AppPaths.bootstrap()
        let expected = try JSONDecoder().decode([Expected].self,
            from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        precondition(expected.count == 7 && Set(expected.map(\.id)).count == 7)
        let vm = GenerateViewModel(engine: FluxEngine(), store: GenerationStore(),
            loraStore: LoRAStore(), sessionStats: SessionStats())
        precondition(vm.maxGenArea >= 1312 * 736, "Run on a Mac that supports a 1312×736 output")
        for previousTier in [ModelTier.klein4B, .klein9B] {
            for card in expected {
                let recipe = PromptPresetLibrary.nativeRecipes.first { $0.id == card.id }!
                precondition(recipe.studio == card.studio && recipe.title == card.title && recipe.note == card.note)
                precondition(Array(recipe.subjectExample.utf8) == Array(card.prompt.utf8))
                precondition(recipe.chipIDs.isEmpty && recipe.badge == .green && !recipe.featured)
                precondition(recipe.aspectW == 16 && recipe.aspectH == 9)
                precondition(recipe.characterSheet == nil && recipe.regionComposition == nil)
                precondition(LibraryCatalog.recipes(in: card.studio).contains { $0.id == card.id })
                // Deliberately dirty the prior form, including an appended style.
                vm.tier = previousTier
                vm.quality = previousTier.defaultQuality
                vm.steps = 4
                vm.width = 1024; vm.height = 1024
                vm.seedText = "999"
                vm.prompt = "Previous form subject"
                vm.selectedPresetIDs = ["style.oilpaint", "light.golden"]
                precondition(vm.loadScene(recipe))
                precondition(vm.tier.rawValue == card.tier && vm.quality.rawValue == card.quality)
                precondition(vm.width == card.width && vm.height == card.height)
                precondition(vm.steps == card.steps && vm.seedText == card.seed && vm.guidance == card.guidance)
                precondition(Array(vm.prompt.utf8) == Array(card.prompt.utf8) && vm.selectedPresetIDs.isEmpty)
                precondition(vm.presetSuffix.isEmpty)
                vm.queue.removeAll()
                // Generate and Add to queue share enqueueFromForm -> buildRequest.
                vm.addTaskToQueue()
                precondition(vm.queue.count == 1)
                let request = vm.queue[0].request
                precondition(Array(request.prompt.utf8) == Array(card.prompt.utf8))
                precondition(request.width == card.width && request.height == card.height)
                precondition(request.seed == UInt64(card.seed)! && request.steps == card.steps)
                precondition(request.tier.rawValue == card.tier && request.quality == card.quality)
                precondition(request.guidance == card.guidance)
                let quant = ModelTier.klein9B.quantConfig(for: vm.quality)
                precondition(request.quant.transformer == quant.transformer && request.quant.textEncoder == quant.textEncoder)
                precondition(request.loras.isEmpty && (request.referenceImagePaths ?? []).isEmpty)
                precondition(!request.upsamplePrompt && request.characterSheet == nil && request.regionComposition == nil)
                print("PASS: \(card.id) from \(previousTier.rawValue) — exact UTF-8 prompt, 1312×736, seed \(card.seed), \(card.steps) steps, \(card.quality), Klein 9B, guidance 1.0; no modifiers")
            }
        }
    }
}
