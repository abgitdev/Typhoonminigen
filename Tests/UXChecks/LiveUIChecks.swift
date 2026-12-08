import Foundation

extension UXChecks {
    @MainActor static func checkLiveUI(vm: GenerateViewModel, engine: FluxEngine) async throws {
        for region in [false, true] {
            vm.regionEnabled = region
            for malformed in ["-1", "abc42", "-7", "+7", "seed 7", "7x", "1.5", "12,34", "1, 234", "18446744073709551616"] {
                vm.seedText = malformed
                try check(vm.seedIsInvalid && vm.seedValue == nil && !vm.canGenerate,
                    "malformed ordinary or Region seed is rejected without coercion")
            }
            for (text, expected) in [("42", UInt64(42)), (" 42\n", 42), ("1,234", 1234), ("1 234", 1234), ("18446744073709551615", UInt64.max)] {
                vm.seedText = text
                try check(!vm.seedIsInvalid && vm.seedValue == expected, "valid or grouped seed preserves its exact value")
            }
            vm.seedText = " \n"
            try check(!vm.seedIsInvalid && vm.seedValue == nil, "empty seed remains random")
            vm.seedText = ""
        }
        vm.regionEnabled = false

        vm.tier = .klein9B
        vm.prompt = "Synthetic global scene"
        vm.setRegionEnabled(true)
        vm.regionDrafts[0].prompt = "Synthetic red cube"
        try check(!vm.canGenerate, "Region keeps Generate disabled until its first model check answers")
        await vm.regionAvailability.task?.value
        try check(vm.regionScopeIssue != nil && !vm.canGenerate,
            "Region exposes missing Compact components before Generate")
        vm.setRegionEnabled(false)
        vm.prompt = ""

        // A tier switch picks its rung without the model store; the model-state check confirms it.
        func settleRung() async {
            for _ in 0..<20 where vm.qualityNeedsPreparedCheck { await vm.syncModelState() }
        }
        // Real ModelsLibrary with sparse synthetic tensors, confined to the fixture root.
        for component in [ImportableComponent.transformer4B, .qwen4B4bit, .vae] {
            let folder = AppRuntime.context.root!.appendingPathComponent("quality-switch-fixtures/" + component.rawValue)
            try ModelTensorFixtures.write(at: folder, component: component)
            _ = try ExternalModelStore.shared.registerArtifact(component, source: folder)
        }
        vm.tier = .klein9B; vm.quality = .best
        vm.tier = .klein4B
        await settleRung()
        try check(vm.quality == .low,
            "tier switch chooses the only prepared rung instead of an unprepared shared or default rung")

        let bf16 = AppRuntime.context.root!.appendingPathComponent("quality-switch-fixtures/bf16")
        try ModelTensorFixtures.write(at: bf16, component: .transformer4BBF16)
        _ = try ExternalModelStore.shared.registerArtifact(.transformer4BBF16, source: bf16)
        try ModelsLibrary.preferences.update { $0.qualities[ModelTier.klein4B.rawValue] = QualityPreset.better.rawValue }
        vm.tier = .klein9B; vm.quality = .best; vm.tier = .klein4B
        await settleRung()
        try check(vm.quality == .better, "tier switch prefers the prepared Models setup")
        try ModelsLibrary.preferences.update { $0.qualities[ModelTier.klein4B.rawValue] = QualityPreset.best.rawValue }
        vm.tier = .klein9B; vm.quality = .best; vm.tier = .klein4B
        await settleRung()
        try check(vm.quality == .low, "unprepared Models preference falls back to first prepared rung")
        let q8 = AppRuntime.context.root!.appendingPathComponent("quality-switch-fixtures/q8")
        try ModelTensorFixtures.write(at: q8, component: .qwen4B)
        _ = try ExternalModelStore.shared.registerArtifact(.qwen4B, source: q8)
        try ModelsLibrary.preferences.update { $0.qualities[ModelTier.klein4B.rawValue] = QualityPreset.low.rawValue }
        vm.tier = .klein9B; vm.quality = .best; vm.tier = .klein4B
        await settleRung()
        try check(vm.quality == .best, "prepared current rung wins over Models preference")
        vm.setRegionEnabled(true); vm.tier = .klein9B
        try check(vm.quality == .compact, "Region tier switch still forces Compact")
        vm.setRegionEnabled(false)
        try check(vm.quality == ModelTier.klein9B.defaultQuality, "unprepared tier falls back to default")

        try check(HFToken.save(""), "synthetic credential starts empty")
        let models = ModelsViewModel()
        try check(!models.tokenSaved, "empty input has no Keychain badge")
        models.hfToken = "synthetic-badge-token"
        try check(!models.tokenSaved, "unsaved input has no Keychain badge")
        models.persistToken()
        try check(models.tokenSaved, "confirmed stored input shows Keychain badge")
        models.hfToken = "synthetic-edited-token"
        try check(!models.tokenSaved, "editing stored input hides Keychain badge")
        models.hfToken = "  synthetic-badge-token  "
        try check(models.tokenSaved, "restored normalized input shows confirmed badge")
        models.hfToken = ""
        models.persistToken()
        try check(!models.tokenSaved && !HFToken.isStored("synthetic-badge-token"), "deletion clears stored badge")

        let language = L10n.preferences.selection
        defer { L10n.preferences.selection = language }
        L10n.preferences.selection = .en
        let english = [AppSection.sidebarGroups.map(\.title), TutorialView.fixturePageTitles,
                       WhatsNewView.fixtureReleaseTerms, LibraryView.fixtureChipLabels.sorted { $0.key < $1.key }.map(\.value)]
        L10n.preferences.selection = .ru
        let russian = [AppSection.sidebarGroups.map(\.title), TutorialView.fixturePageTitles,
                       WhatsNewView.fixtureReleaseTerms, LibraryView.fixtureChipLabels.sorted { $0.key < $1.key }.map(\.value)]
        for index in english.indices {
            try check(english[index].count == russian[index].count && english[index] != russian[index],
                "already-used UI labels update immediately after live language switch")
        }
        L10n.preferences.selection = .en
        try check(AppSection.sidebarGroups.map(\.title) == english[0] && TutorialView.fixturePageTitles == english[1],
            "live UI labels switch back without restarting")
        let sheets = PromptPresetLibrary.recipes.filter { $0.characterSheet != nil || $0.studio == "import.character-sheet" }
        try check(!sheets.isEmpty && sheets.allSatisfy(LibraryView.fixtureFitsSheetCover),
            "native and imported sheet covers show every panel")
        let nativeSheet = sheets.first { $0.characterSheet != nil }!
        let custom = SceneRecipe(id: "custom.rcp.synthetic-cover", studio: "custom",
            title: "Synthetic sheet", subjectExample: "Synthetic subject", chipIDs: [],
            note: "Synthetic cover check", badge: nativeSheet.badge, featured: false,
            characterSheet: nativeSheet.characterSheet)
        try check(LibraryView.fixtureFitsSheetCover(custom), "custom sheet cover shows every panel")
        let ordinary = PromptPresetLibrary.recipes.first { $0.characterSheet == nil && $0.studio != "import.character-sheet" }!
        try check(!LibraryView.fixtureFitsSheetCover(ordinary), "ordinary covers retain their grid crop")
    }
}
