import Foundation
import AppKit

extension PrivacyDeletionChecks {
    /// The short-token cases use exact assertions: a raw substring oracle would itself
    /// mistake seed 1420 for 42 or category for cat and delete unrelated user work.
    @MainActor static func precision(_ action: String, root: URL) async throws {
        let store = GenerationStore()
        let gallery = GalleryViewModel(store: store)
        let engine = FluxEngine()
        let generate = GenerateViewModel(engine: engine, store: store, loraStore: LoRAStore(), sessionStats: SessionStats())
        gallery.onGenerationsDeleted = { generate.forgetGenerations($0, receipt: $1) }
        if action == "precisionTypedReceipt" {
            let historical = "Synthetic historical prompt"
            generate.prompt = historical + " at night"
            generate.queue = [.init(request: request(historical, seed: 7), referenceImages: [], label: "Historical prompt"),
                              .init(request: request(historical + " at night", seed: 8), referenceImages: [], label: "Historical prompt extension")]
            generate.forgetGenerations([], receipt: .init(tokens: [historical], prompts: [historical]))
            try require(generate.prompt.isEmpty && generate.queue.isEmpty, "Typed historical prompt receipt did not clear complete prompt text")
            generate.prompt = "Independent number 42 description"
            generate.seedText = "42"
            generate.queue = [.init(request: request(generate.prompt, seed: 8), referenceImages: [], label: "Independent number")]
            generate.forgetGenerations([], receipt: .init(tokens: ["42"]))
            try require(generate.prompt == "Independent number 42 description" && generate.queue.count == 1, "An untyped seed receipt was incorrectly treated as a prompt")
            try require(generate.seedText.isEmpty, "Exact seed in receipt did not clear the seed input")
            return
        }
        let prompt: String
        switch action {
        case "precisionWoman": prompt = "woman in a red coat, looking at the sea"
        case "precisionGeneratedForm": prompt = "Synthetic subject, additional style presets"
        case "precisionUnrelated", "precisionCoincidentSeed", "precisionExact", "precisionContains", "precisionEnhanced", "precisionEffective": prompt = "black cat on a sofa"
        default: prompt = "cat"
        }
        let hasPromptVariants = ["precisionExact", "precisionContains", "precisionEnhanced", "precisionEffective"].contains(action)
        let enhanced = "Synthetic enhanced full description"
        let effective = "Synthetic effective full description"
        let replay = GenerationReplay(rawPrompt: prompt, effectivePrompt: effective, enhanceRequested: true,
                                      modelSelection: nil, loras: [], referenceCount: 0, referencePixelHashes: [])
        let first = try await store.save(image: image(0.9), request: request(prompt, seed: 42), seed: 42,
                                        enhancedPrompt: hasPromptVariants ? enhanced : nil, replay: hasPromptVariants ? replay : nil)
        let secondSeed: UInt64 = action == "precisionCoincidentSeed" ? 42 : 1420
        let second = try await store.save(image: image(0.3), request: request("category", seed: secondSeed), seed: secondSeed)
        let secondBytes = try Data(contentsOf: second.imageURL)
        gallery.reload(); await gallery.fixtureWaitForReload()
        let board = GenerationPrivacy.pasteboard
        let drag = GenerationPrivacy.dragPasteboard
        board.clearContents(); drag.clearContents()
        defer { board.clearContents(); drag.clearContents() }
        let unrelated = GenerateViewModel.QueueItem(request: request("Unrelated queue", seed: 42), referenceImages: [], label: "Unrelated queue")
        var keptIDs: Set<UUID> = [unrelated.id]
        generate.queue = [unrelated]

        switch action {
        case "precisionLogs":
            let deletedLines = ["OLD_DELETED_SEED 42", "OLD_DELETED_PROMPT cat"]
            let keptLines = ["OLD_SURVIVOR_SEED 1420", "OLD_SURVIVOR_PROMPT category", "Partial SyntheticMultilineStart only"]
            let multiline = "SyntheticMultilineStart\nSyntheticMultilineEnd"
            for line in deletedLines + keptLines + [multiline] { AppLog.fixtureLegacyInfo(line) }
            for file in [AppPaths.logFile.appendingPathExtension("1"), AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")] {
                try write(Data((deletedLines + keptLines + [multiline]).joined(separator: "\n").utf8), to: file)
            }
            try AppLog.shared.removeLines(containing: [multiline], additionalLogFiles: [AppPaths.legacyLogFile])
            board.setString("category 1420", forType: .string)
            drag.setString("category 1420", forType: .string)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage == nil, "Bounded deletion failed")
            for text in [AppLog.shared.recent().joined(separator: "\n")] + (try [AppPaths.logFile, AppPaths.logFile.appendingPathExtension("1"), AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")].map { try String(contentsOf: $0, encoding: .utf8) }) {
                try require(deletedLines.allSatisfy { !text.contains($0) }, "Exact deleted seed or prompt log survived")
                try require(keptLines.allSatisfy { text.contains($0) }, "Substring matching removed unrelated log content")
                try require(!text.contains(multiline) && !text.contains("SyntheticMultilineEnd"), "Whole multiline prompt survived log cleanup")
            }
            try require(board.string(forType: .string) == "category 1420" && drag.string(forType: .string) == "category 1420", "Substring matching cleared an unrelated clipboard")
        case "precisionUnrelated", "precisionWoman", "precisionCoincidentSeed":
            generate.prompt = action == "precisionWoman" ? "woman" : "cat"
            generate.seedText = "42"
            generate.addTaskToQueue()
            keptIDs = Set(generate.queue.map(\.id))
            generate.lastSavedGenID = second.id
            generate.lastSavedURL = second.imageURL
            generate.lastSeed = second.seed
            generate.resultImage = image(0.3); generate.previewImage = image(0.3)
            let survivorLog = "OLD_SURVIVOR seed 1420 category"
            AppLog.fixtureLegacyInfo(survivorLog)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(AppLog.shared.recent().contains { $0.contains(survivorLog) }, "Deleting seed 42 removed survivor seed 1420 / category log")
            try require(try String(contentsOf: AppPaths.logFile, encoding: .utf8).contains(survivorLog), "Deleting seed 42 removed survivor log from disk")
            try require(generate.prompt == (action == "precisionWoman" ? "woman" : "cat"), "Deleting a generation erased a draft that is only a prompt fragment")
            try require(Set(generate.queue.map(\.id)) == keptIDs, "Deleting an unrelated generation erased coincident prompt/seed queue tasks")
            try require(generate.lastSavedGenID == second.id && generate.lastSeed == second.seed && generate.previewImage != nil, "Coincident seed cleared a surviving canvas")
            try require(generate.seedText.isEmpty, "Exact deleted seed remained in the form seed field")
        case "precisionExact", "precisionContains", "precisionEnhanced", "precisionEffective":
            switch action {
            case "precisionExact": generate.prompt = prompt
            case "precisionEnhanced": generate.prompt = enhanced + " at night"
            case "precisionEffective": generate.prompt = effective + " at night"
            default: generate.prompt = prompt + " at night"
            }
            for fullPrompt in [prompt, enhanced, effective] {
                for text in [fullPrompt, fullPrompt + " at night"] {
                    generate.queue.append(.init(request: request(text, seed: 991), referenceImages: [], label: text))
                }
            }
            let fragment = GenerateViewModel.QueueItem(request: request("cat", seed: 42), referenceImages: [], label: "cat")
            generate.queue.append(fragment)
            keptIDs.insert(fragment.id)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty, "Form retained the full deleted prompt or an extension containing it")
        case "precisionHistoricalPrompt":
            var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as! [String: Any]
            let historical = "Synthetic historical record prompt"
            let historicalEnhanced = "Synthetic historical enhanced wording"
            let historicalEffective = "Synthetic historical effective wording"
            row["prompt"] = historical
            row["enhancedPrompt"] = historicalEnhanced
            row["replay"] = ["rawPrompt": historical, "effectivePrompt": historicalEffective]
            try JSONSerialization.data(withJSONObject: [row])
                .write(to: AppPaths.appSupport.appendingPathComponent("generations.rejected.\(UUID().uuidString).json"))
            generate.prompt = historical + " at night"
            for text in [historical, historicalEnhanced, historicalEffective] {
                generate.queue.append(.init(request: request(text + " at night", seed: 991), referenceImages: [], label: text))
            }
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty, "A historical full prompt survived receipt-driven form cleanup")
        case "precisionRemix":
            await generate.applyRecipe(first)
            generate.prompt = "Edited Remix subject"
            generate.seedText = ""
            generate.addTaskToQueue()
            try require(generate.queue.count == 2, "Remix queue setup failed")
            let related = generate.queue.last!
            try require(related.sourceGenerationIDs.contains(first.id), "Edited Remix lost source identity before queueing")
            generate.duplicateTask(related.id, count: 2, seedMode: .newRandom)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty, "Edited Remix retained its associated prompt")
        case "precisionReuseSeed":
            generate.prompt = "Seed-linked new subject"
            generate.lastSavedGenID = first.id; generate.lastSavedURL = first.imageURL; generate.lastSeed = first.seed
            generate.pinLastSeed()
            generate.addTaskToQueue()
            try require(generate.queue.last?.sourceGenerationIDs.contains(first.id) == true, "Reuse seed did not establish generation provenance")
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty && generate.seedText.isEmpty, "Seed-linked form survived deletion")
        case "precisionGeneratedForm":
            generate.prompt = "Synthetic subject"
            generate.addTaskToQueue()
            let related = generate.queue.last!
            generate.duplicateTask(related.id, count: 2, seedMode: .newRandom)
            generate.fixtureSavedGeneration(first.id, item: related)
            try require(generate.queue.filter { $0.sourceGenerationIDs.contains(first.id) }.count == 3, "Completed generation did not associate queued siblings")
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty, "Completed composed generation retained its originating form")
        case "precisionCaptionQueue":
            generate.prompt = "Caption describing the deleted pixels"
            generate.fixtureRecordDescriptionSource(first.imageURL)
            generate.clearReferences()
            generate.addTaskToQueue()
            try require(generate.queue.last?.sourceImagePaths.contains(first.imageURL.path) == true, "Queued caption lost its source after reference clearing")
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(generate.prompt.isEmpty, "Caption form survived source deletion")
        default: fatalError("Unknown precision case")
        }
        try require(gallery.errorMessage == nil, "Precision deletion reported failure")
        try require(Set(generate.queue.map(\.id)) == keptIDs, "Associated task survived or independent queue task was removed")
        let survivors = await store.all()
        try require(survivors.count == 1 && survivors[0].id == second.id, "Precision deletion damaged survivor index")
        try require(try Data(contentsOf: second.imageURL) == secondBytes, "Precision deletion damaged survivor image")
        // Independent identity oracle remains appropriate even when prompt/seed bytes
        // legitimately occur inside unrelated values that must remain untouched.
        try scan(root, absent: [], extraText: [first.id.uuidString, first.id.uuidString.lowercased(), first.imageFileName,
                                             String(first.imageFileName.split(separator: "_")[1])])
    }
}
