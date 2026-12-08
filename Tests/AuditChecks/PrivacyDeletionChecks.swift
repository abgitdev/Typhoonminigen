import Foundation
import AppKit
import CoreGraphics
import Flux2Core
import Darwin


/// Deterministic scheduling only: production thumbnail decoding/publication is unchanged.
actor ThumbnailReloadFixture {
    static let shared = ThumbnailReloadFixture()
    private var reached = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        reached = true
        await withCheckedContinuation { continuation = $0 }
    }
    func hasReached() -> Bool { reached }
    func resume() { continuation?.resume(); continuation = nil }
}

/// Production store/VM checks. Every payload is synthetic; no model is loaded or executed.
@main struct PrivacyDeletionChecks {
    static var fm: FileManager { .default }
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "PrivacyDeletionChecks", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func image(_ red: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: 40, height: 32, bitsPerComponent: 8, bytesPerRow: 160,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: red, green: 0.2, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 32))
        return context.makeImage()!
    }
    static func request(_ prompt: String, seed: UInt64) -> GenerationRequest {
        GenerationRequest(prompt: prompt, tier: .klein4B, quant: ModelTier.klein4B.quantConfig(for: .medium),
                          width: 40, height: 32, steps: 4, guidance: 1, seed: seed)
    }
    static func write(_ data: Data, to url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
    static func backupExcluded(_ url: URL) -> Bool {
        // URLResourceValues can report nil under a hidden fixture parent. Verify the
        // actual system metadata written by URL.setResourceValues instead.
        let key = "com.apple.metadata:com_apple_backup_excludeItem"
        let count = getxattr(url.path, key, nil, 0, 0, 0)
        guard count > 0 else { return false }
        var bytes = [UInt8](repeating: 0, count: count)
        guard getxattr(url.path, key, &bytes, count, 0, 0) == count else { return false }
        return Data(bytes).range(of: Data("com.apple.backupd".utf8)) != nil
    }
    static func artifactURLs(_ gen: Generation) -> [URL] {
        let stem = (gen.imageFileName as NSString).deletingPathExtension
        return [gen.imageURL, AppPaths.images.appendingPathComponent(stem + "_x2.png"),
                AppPaths.images.appendingPathComponent(stem + "_x4.png"),
                AppPaths.thumbnails.appendingPathComponent(gen.imageFileName)]
    }
    enum FixtureStop: Error { case interrupted }
    final class FixtureFault: @unchecked Sendable {
        private let lock = NSLock()
        private var enabled = true
        func disable() { lock.lock(); enabled = false; lock.unlock() }
        func check(_ point: String) throws {
            lock.lock(); defer { lock.unlock() }
            if enabled && point == "retained-journal" { throw FixtureStop.interrupted }
        }
    }

    static func migrate(_ source: URL, to destination: URL, stopAt phase: String? = nil) throws {
        let total = try DataMigration.inventory(source).count
        var copied = 0
        try DataMigration.prepare(source: source, destination: destination,
            validate: { try MigrationValidation.prepare($0, source: source, destination: destination) },
            checkpoint: { checkpoint in
                if checkpoint == "copied" { copied += 1 }
                if checkpoint == phase && (phase != "copied" || copied == total) { throw FixtureStop.interrupted }
            })
    }

    /// Exercise actual migration cloning, rollback archives and interrupted staging.
    /// Setup-only intermediate journals are removed before the deletion boundary.
    static func migratedFixture(_ action: String) async throws -> (Generation, Generation, [URL]) {
        let legacy = AppPaths.legacySupport
        let oldImages = legacy.appendingPathComponent("Images")
        try fm.createDirectory(at: oldImages, withIntermediateDirectories: true)
        let oldStore = GenerationStore(locations: .init(index: legacy.appendingPathComponent("generations.json"),
            images: oldImages, thumbnails: AppPaths.legacyCaches.appendingPathComponent("thumbnails")))
        let first = try await oldStore.save(image: image(0.9), request: request("SyntheticDeletionCanaryA", seed: 7_813_497_156_208_613),
                                           seed: 7_813_497_156_208_613, enhancedPrompt: "SyntheticEnhancedCanaryA")
        let second = try await oldStore.save(image: image(0.3), request: request("SyntheticSurvivorCanaryB", seed: 6_204_831_975_603_147),
                                            seed: 6_204_831_975_603_147, enhancedPrompt: "SyntheticEnhancedCanaryB")
        var rows = try JSONSerialization.jsonObject(with: Data(contentsOf: legacy.appendingPathComponent("generations.json"))) as! [[String: Any]]
        for index in rows.indices where rows[index]["id"] as? String == second.id.uuidString {
            rows[index]["referenceImagePaths"] = [oldImages.appendingPathComponent(first.imageFileName).path]
            rows[index]["referenceImagePath"] = oldImages.appendingPathComponent(first.imageFileName).path
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: legacy.appendingPathComponent("generations.json"))
        try JSONSerialization.data(withJSONObject: rows + [["invalid": "synthetic rejected record"]])
            .write(to: legacy.appendingPathComponent("generations.rejected.\(UUID().uuidString).json"))
        for gen in [first, second] {
            let original = try Data(contentsOf: oldImages.appendingPathComponent(gen.imageFileName))
            let stem = (gen.imageFileName as NSString).deletingPathExtension
            for scale in [2, 4] { try write(original, to: oldImages.appendingPathComponent(stem + "_x\(scale).png")) }
            try write(original, to: oldImages.appendingPathComponent("Quarantine/12345678-1234-1234-1234-123456789012-" + gen.imageFileName))
        }
        try write(Data((first.imageFileName + second.imageFileName).utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }),
                  to: oldImages.appendingPathComponent(".DS_Store"))
        if ["deleteAll", "removeAllData", "removeAllDataCold"].contains(action) {
            try write(Data(first.prompt.utf8), to: oldImages.appendingPathComponent("Quarantine/old-unrecognized.png"))
        }
        if action == "migrationRecoveryCopied" || action == "migrationRecoveryPrepared" {
            try write(Data(first.prompt.utf8), to: legacy.appendingPathComponent("CustomRecipePreviews/abandoned-legacy-draft.jpg"))
            do {
                try migrate(legacy, to: AppPaths.appSupport, stopAt: action == "migrationRecoveryCopied" ? "copied" : "prepared")
                throw NSError(domain: "Migration interruption did not happen", code: 1)
            } catch FixtureStop.interrupted {}
            try require(!fm.fileExists(atPath: AppPaths.appSupport.path), "Interrupted migration committed its root")
        }
        if ["delete", "deleteSelected", "deleteAll", "canvasDelete", "derivedCaptionDelete", "pendingRecipeDrop", "aliasReceiptDelete", "migrationRecoveryCopied", "migrationRecoveryPrepared", "cleanupFailure", "thumbnailPostWriteRace"].contains(action) {
            try write(Data(first.prompt.utf8), to: legacy.appendingPathComponent("CustomRecipePreviews/abandoned-legacy-draft.jpg"))
        }
        try migrate(legacy, to: AppPaths.appSupport)

        let preparation = AppRuntime.context.root!.appendingPathComponent("FixturePreparation")
        let archiveTarget = preparation.appendingPathComponent("archive-source")
        try migrate(legacy, to: archiveTarget)
        let actualArchive = try DataMigration.rollback(destination: archiveTarget)
        let archivedID = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(actualArchive))).migrationID
        let retainedArchive = AppPaths.appSupport.appendingPathExtension("archive-" + archivedID.uuidString)
        try fm.moveItem(at: actualArchive, to: retainedArchive)
        let stageTarget = preparation.appendingPathComponent("stage-source")
        do { try migrate(legacy, to: stageTarget, stopAt: "prepared") }
        catch FixtureStop.interrupted {}
        let stageJournal = try JSONDecoder().decode(DataMigration.Journal.self, from: Data(contentsOf: stageTarget.appendingPathExtension("migration.json")))
        let actualStage = stageTarget.appendingPathExtension("staging-" + stageJournal.id.uuidString)
        let retainedStage = AppPaths.appSupport.appendingPathExtension("staging-" + stageJournal.id.uuidString)
        try fm.moveItem(at: actualStage, to: retainedStage)
        try fm.removeItem(at: preparation)
        return (first, second, [legacy, retainedArchive, retainedStage])
    }

    static func copyImageURLs(_ gen: Generation, in support: URL) -> [URL] {
        let images = support.appendingPathComponent("Images")
        let stem = (gen.imageFileName as NSString).deletingPathExtension
        return [images.appendingPathComponent(gen.imageFileName), images.appendingPathComponent(stem + "_x2.png"),
                images.appendingPathComponent(stem + "_x4.png"),
                images.appendingPathComponent("Quarantine/12345678-1234-1234-1234-123456789012-" + gen.imageFileName)]
    }
    static func needles(_ gen: Generation) -> [Data] {
        // Independent oracle, deliberately not GenerationPrivacy.tokens(for:).
        let parts = gen.imageFileName.split(separator: "_")
        let texts = [gen.prompt, gen.enhancedPrompt ?? gen.prompt, String(gen.seed), gen.id.uuidString,
                     gen.id.uuidString.lowercased(), String(parts[1]), String(parts[1]).lowercased(), gen.imageFileName]
        var result = texts.flatMap { text in
            [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian].compactMap { text.data(using: $0) }
        }
        var big = gen.seed.bigEndian, little = gen.seed.littleEndian
        result.append(withUnsafeBytes(of: &big) { Data($0) })
        result.append(withUnsafeBytes(of: &little) { Data($0) })
        return result
    }
    static func scan(_ root: URL, absent generations: [Generation], extraText: [String] = []) throws {
        let forbidden = generations.flatMap(needles) + extraText.flatMap { text in
            [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian].compactMap { text.data(using: $0) }
        }
        var enumerationFailed = false
        guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                          errorHandler: { _, _ in enumerationFailed = true; return false }) else {
            throw NSError(domain: "Cannot scan fixture", code: 1)
        }
        for case let url as URL in entries {
            let name = Data(url.path.dropFirst(root.path.count).utf8)
            try require(!forbidden.contains { name.range(of: $0) != nil }, "Deleted identity survives in fixture filename: " + String(url.path.dropFirst(root.path.count)))
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let data = try Data(contentsOf: url)
                try require(!forbidden.contains { data.range(of: $0) != nil }, "Deleted data survives in fixture file bytes: " + String(url.path.dropFirst(root.path.count)))
            }
        }
        try require(!enumerationFailed, "The entire fixture tree could not be scanned")
        let memory = Data(AppLog.shared.recent().joined(separator: "\n").utf8)
        try require(!forbidden.contains { memory.range(of: $0) != nil }, "Deleted data survives in AppLog memory")
    }
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "Privacy integration action timeout", code: 1)
    }
    @MainActor static func checkDeletionAdmission(_ generate: GenerateViewModel) throws {
        try require(GenerationPrivacy.isDeleting && !generate.canGenerate, "Deletion did not synchronously block generation admission")
        generate.runAll()
        try require(!generate.queueRunning, "Run queue entered while deletion was admitted")
        try require(generate.reserveReferenceImport() == nil, "Reference import entered during deletion")
    }
    @MainActor static func galleryDisplay(_ action: String, root: URL) async throws {
        AppPaths.bootstrap()
        let store = GenerationStore()
        let gallery = GalleryViewModel(store: store)
        let processMarker = root.appendingPathComponent("gallery-display-process")
        let generation: Generation
        if action == "galleryDisplayRestart" {
            let previousPID = try String(contentsOf: processMarker, encoding: .utf8)
            try require(previousPID != String(ProcessInfo.processInfo.processIdentifier), "Restart did not launch a fresh process")
            try require(try fm.contentsOfDirectory(atPath: AppPaths.thumbnails.path).isEmpty, "Restart cache was not empty")
            let saved = await store.all()
            try require(saved.count == 1, "Restart lost the saved gallery record")
            generation = saved[0]
        } else {
            generation = try await store.save(image: image(0.8), request: request("SyntheticGalleryDisplay", seed: 82375619), seed: 82375619)
        }
        gallery.reload(); await gallery.fixtureWaitForReload()
        try require(gallery.generations.count == 1 && gallery.errorMessage == nil, "Gallery did not load the saved record")
        let originalBytes = try Data(contentsOf: generation.imageURL)
        let thumbnail: NSImage?
        if action == "galleryThumbnailReloadRace" {
            setenv("TYPHOON_TEST_THUMBNAIL_RELOAD_RACE", "1", 1)
            let task = Task { await gallery.thumbnail(for: generation) }
            var reached = false
            for _ in 0..<500 {
                if await ThumbnailReloadFixture.shared.hasReached() { reached = true; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            try require(reached, "Thumbnail did not reach the controlled reload boundary")
            gallery.reload(); await gallery.fixtureWaitForReload()
            await ThumbnailReloadFixture.shared.resume()
            thumbnail = await task.value
            unsetenv("TYPHOON_TEST_THUMBNAIL_RELOAD_RACE")
        } else {
            thumbnail = await gallery.thumbnail(for: generation)
        }
        try require(thumbnail != nil, "An existing saved PNG was displayed as missing after gallery reload")
        let thumbnailURL = AppPaths.thumbnails.appendingPathComponent(generation.imageFileName)
        try require(fm.fileExists(atPath: thumbnailURL.path) && NSImage(contentsOf: thumbnailURL) != nil, "A decodable gallery thumbnail was not written")
        try require(await gallery.image(for: generation) != nil, "Detail view could not load the saved original")
        try require(try Data(contentsOf: generation.imageURL) == originalBytes, "Gallery display changed the original PNG")
        try require(gallery.errorMessage == nil, "Gallery display reported a cleanup error")
        if action == "galleryDisplaySave" {
            try String(ProcessInfo.processInfo.processIdentifier).write(to: processMarker, atomically: true, encoding: .utf8)
            try fm.removeItem(at: thumbnailURL)
            try require(try fm.contentsOfDirectory(atPath: AppPaths.thumbnails.path).isEmpty, "Could not prepare empty cache for fresh-process restart")
        }
        print("PASS: \(action) — thumbnail and detail original decode; original bytes unchanged")
    }

    @MainActor static func main() async throws {
        guard AppRuntime.isIsolated, let root = AppRuntime.context.root else {
            fatalError("Privacy checks require explicit isolated paths")
        }
        try AppRuntime.prepare()
        let action = CommandLine.arguments[1]
        if action.hasPrefix("managedReference") {
            try await referenceRecipePrivacy(action, root: root)
            return
        }
        if action.hasPrefix("private") {
            try await privateAssetDeletion(action, root: root)
            return
        }
        if action.hasPrefix("parentEdit") {
            try await parentEditDeletion(action, root: root)
            return
        }
        if action.hasPrefix("library") {
            try await libraryStorage(action, root: root)
            return
        }
        if action.hasPrefix("galleryDisplay") || action == "galleryThumbnailReloadRace" {
            try await galleryDisplay(action, root: root)
            return
        }
        if action.hasPrefix("precision") {
            AppPaths.bootstrap()
            try await precision(action, root: root)
            print("PASS: \(action) — exact matching and production provenance")
            return
        }
        let (first, second, retainedRoots) = try await migratedFixture(action)
        AppPaths.bootstrap()
        try require(backupExcluded(AppPaths.appSupport),
                    "Application support is not excluded from backup")
        try require(backupExcluded(AppPaths.caches),
                    "Caches are not excluded from backup")
        let recoveryFault = FixtureFault()
        let store = GenerationStore(checkpoint: { point in
            if action.hasPrefix("recoveryAlias") { try recoveryFault.check(point) }
        })
        let gallery = GalleryViewModel(store: store)
        let engine = FluxEngine()
        let generate = GenerateViewModel(engine: engine, store: store, loraStore: LoRAStore(), sessionStats: SessionStats())
        let system = SystemViewModel(engine: engine, telemetry: TelemetryService(), store: store)
        gallery.onGenerationsDeleted = { generate.forgetGenerations($0, receipt: $1) }
        generate.onGenerationsDeleted = { gallery.forgetGenerations($0, receipt: $1) }
        // Persist a historical I2I reference in a survivor; deleting its source must scrub
        // that path without deleting the survivor's own image or other recipe fields.
        var rows = try JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.generationsIndex)) as! [[String: Any]]
        for index in rows.indices where rows[index]["id"] as? String == second.id.uuidString {
            rows[index]["referenceImagePaths"] = [first.imageURL.path]
            rows[index]["referenceImagePath"] = first.imageURL.path
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: AppPaths.generationsIndex)
        let rejected = AppPaths.appSupport.appendingPathComponent("generations.rejected.\(UUID().uuidString).json")
        var alias = rows.first { $0["id"] as? String == first.id.uuidString }!
        alias["imageFileName"] = "historical-" + first.imageFileName
        alias["prompt"] = "SyntheticOlderAliasPromptCanary"
        alias["enhancedPrompt"] = "SyntheticOlderAliasEnhancedCanary"
        alias["seed"] = NSNumber(value: UInt64(9_195_724_380_261_953))
        try write(Data(contentsOf: first.imageURL), to: AppPaths.images.appendingPathComponent(alias["imageFileName"] as! String))
        let aliasTokens = ["SyntheticOlderAliasPromptCanary", "SyntheticOlderAliasEnhancedCanary", "9195724380261953"]
        try JSONSerialization.data(withJSONObject: rows + [alias, ["invalid": "synthetic rejected record"]]).write(to: rejected)
        let manifest = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(AppPaths.appSupport)))
        let migrationID = manifest.migrationID
        let survivorCopies = try ([AppPaths.appSupport] + retainedRoots).flatMap { copyImageURLs(second, in: $0) }.map { ($0, try Data(contentsOf: $0)) }
        for gen in [first, second] {
            let original = try Data(contentsOf: gen.imageURL)
            for url in artifactURLs(gen).dropFirst().dropLast() { try write(original, to: url) }
            try require(await gallery.thumbnail(for: gen) != nil, "Real thumbnail decode failed")
            try require(fm.fileExists(atPath: artifactURLs(gen).last!.path), "Thumbnail was not published")
        }
        let survivorBytes = try artifactURLs(second).map { try Data(contentsOf: $0) }
        var survivorCacheCopies: [(URL, Data)] = []
        for cache in AppPaths.maintenanceCacheRoots where cache != AppPaths.caches {
            for gen in [first, second] {
                let bytes = try Data(contentsOf: artifactURLs(gen).last!)
                let file = cache.appendingPathComponent("thumbnails/" + gen.imageFileName)
                try write(bytes, to: file)
                if gen.id == second.id { survivorCacheCopies.append((file, bytes)) }
            }
        }
        try write(Data((first.imageFileName + second.imageFileName).utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] }),
                  to: AppPaths.images.appendingPathComponent(".DS_Store"))
        for cache in AppPaths.maintenanceCacheRoots {
            try write(Data(first.imageFileName.utf8), to: cache.appendingPathComponent("thumbnails/.DS_Store"))
        }
        // Deliberately simulate legacy log lines: separate lines ensure each matching key works,
        // rather than succeeding because every line happens to contain the same seed.
        let legacyLines = [first, second].flatMap { gen in
            ["old seed \(gen.seed)", "old id \(gen.id.uuidString.lowercased())", "old image \(gen.imageFileName)",
             "old image UUID \(gen.imageFileName.split(separator: "_")[1])", "old prompt \(gen.prompt)",
             "old enhanced \(gen.enhancedPrompt!)"]
        }
        for line in legacyLines + aliasTokens { AppLog.fixtureLegacyInfo(line) }
        let logCanary = "SyntheticLogCleanupCanary-" + UUID().uuidString
        AppLog.fixtureLegacyInfo(logCanary)
        for file in [AppPaths.logFile.appendingPathExtension("1"), AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")] {
            try write(Data(((legacyLines + aliasTokens).joined(separator: "\n") + "\n" + logCanary + "\n").utf8), to: file)
        }
        system.refreshLogs()
        gallery.reload(); await gallery.fixtureWaitForReload()
        gallery.selected = first
        gallery.selectedIDs = [first.id]
        gallery.searchText = "SyntheticDeletion"
        generate.resultImage = image(0.9); generate.previewImage = image(0.9)
        generate.lastSavedGenID = first.id; generate.lastSavedURL = first.imageURL; generate.lastSeed = first.seed
        generate.prompt = "SyntheticDeletion"; generate.seedText = "7,813,497,156,208,613"
        try require(generate.seedValue == first.seed, "Grouped seed fixture must represent the deleted generation")
        generate.vlmAnswer = first.prompt
        generate.references = [.init(image: image(0.9), url: first.imageURL), .init(image: image(0.9), url: nil),
                               .init(image: image(0.3), url: second.imageURL)]
        generate.queue = [.init(request: request(first.prompt, seed: first.seed), referenceImages: [image(0.9)], label: first.prompt, sourceGenerationIDs: [first.id]),
                          .init(request: request(second.prompt, seed: second.seed), referenceImages: [image(0.3)], label: second.prompt, sourceGenerationIDs: [second.id]),
                          .init(request: request(first.prompt, seed: first.seed), referenceImages: [], label: first.prompt,
                                kind: .upscale(source: first.imageURL, factor: 2))]
        let board = GenerationPrivacy.pasteboard
        board.clearContents(); board.setString(first.prompt + " " + String(first.seed), forType: .string)
        let drag = GenerationPrivacy.dragPasteboard
        drag.clearContents(); drag.setString(first.imageURL.absoluteString, forType: .string)
        if action == "aliasReceiptDelete" || action == "deleteSelected" {
            board.clearContents(); board.setString(aliasTokens[0] + " " + aliasTokens[2], forType: .string)
            let aliasURL = AppPaths.images.appendingPathComponent(alias["imageFileName"] as! String)
            drag.clearContents(); drag.setString(aliasURL.absoluteString, forType: .string)
            if action == "aliasReceiptDelete" {
                generate.prompt = "SyntheticCaptionFromHistoricalAlias"
                generate.seedText = aliasTokens[2]
                generate.references = [.init(image: image(0.9), url: aliasURL), .init(image: image(0.3), url: second.imageURL)]
                generate.queue.append(.init(request: request("SyntheticHistoricalAliasQueue", seed: 7), referenceImages: [image(0.9)],
                    label: "Synthetic historical task", sourceImagePaths: [aliasURL.path]))
            }
        }
        defer { board.clearContents(); drag.clearContents() }
        let oldThumbnailEpoch = GenerationThumbnailCache.epoch()

        switch action {
        case "delete", "deleteSelected", "deleteAll", "canvasDelete", "derivedCaptionDelete", "pendingRecipeDrop", "aliasReceiptDelete", "migrationRecoveryCopied", "migrationRecoveryPrepared":
            try write(Data(first.prompt.utf8), to: AppPaths.thumbnails.appendingPathComponent("unindexed-old-thumbnail.png"))
            let abandonedCardPreview = AppPaths.customRecipePreviews.appendingPathComponent("abandoned-draft.jpg")
            try write(Data(first.prompt.utf8), to: abandonedCardPreview)
            if action == "derivedCaptionDelete" {
                generate.prompt = "SyntheticCaptionDerivedFromRemovedReference"
                generate.fixtureRecordDescriptionSource(first.imageURL)
                generate.references.removeAll { $0.url == first.imageURL }
            }
            try require(generate.canGenerate, "Admission fixture must start with a valid generation form")
            if action == "pendingRecipeDrop" { generate.applyDroppedRecipe(from: first.imageURL) }
            if action == "deleteAll" {
                try write(Data(first.prompt.utf8), to: AppPaths.images.appendingPathComponent("Quarantine/unrecognized.png"))
                gallery.deleteAll()
                try checkDeletionAdmission(generate)
            } else if action == "deleteSelected" { gallery.deleteSelected(); try checkDeletionAdmission(generate) }
            else if action == "canvasDelete" {
                generate.deleteLastResult()
                try checkDeletionAdmission(generate)
                try await wait { generate.lastSavedGenID == nil }
            }
            else { gallery.delete(first); try checkDeletionAdmission(generate) }
            await gallery.fixtureWaitForReload()
            try require(!GenerationPrivacy.isDeleting, "Deletion admission remained locked after completion")
            try require(gallery.errorMessage == nil, "Gallery deletion reported incomplete cleanup")
            let removed = action == "deleteAll" ? [first, second] : [first]
            try scan(root, absent: removed, extraText: aliasTokens)
            for gen in removed {
                for url in artifactURLs(gen) { try require(!fm.fileExists(atPath: url.path), "Deleted image derivative remains") }
            }
            try require(gallery.selected == nil && !gallery.selectedIDs.contains(first.id), "Gallery retains deleted selection")
            try require(gallery.searchText.isEmpty, "Gallery retains deleted search text")
            try require(generate.resultImage == nil && generate.previewImage == nil && generate.lastSeed == nil &&
                        generate.lastSavedURL == nil && generate.lastSavedGenID == nil, "Generate retains deleted canvas state")
            try require(generate.prompt.isEmpty && generate.seedText.isEmpty && generate.vlmAnswer == nil,
                        "Generate draft or queue retains deleted content")
            try require(generate.queue.count == (action == "deleteAll" ? 0 : 1)
                        && !generate.queue.contains { $0.request.prompt == first.prompt }, "Queue retains deleted input pixels or upscale")
            try require(generate.references.count == (action == "deleteAll" ? 0 : 1)
                        && !generate.references.contains { $0.url == first.imageURL || $0.url == nil }, "References retain deleted image")
            let galleryMemory = try JSONEncoder().encode(gallery.generations)
            let panelMemory = Data(system.logLines.joined(separator: "\n").utf8)
            let statusMemory = Data((generate.statusMessage + (generate.errorMessage ?? "")).utf8)
            try require(!removed.flatMap(needles).contains { galleryMemory.range(of: $0) != nil || panelMemory.range(of: $0) != nil },
                        "Gallery or System panel retains deleted metadata in memory")
            try require(!removed.flatMap(needles).contains { statusMemory.range(of: $0) != nil }, "A delayed callback restored deleted content in Generate status")
            try require(board.string(forType: .string) == nil && drag.string(forType: .string) == nil,
                        "Deleted content remains on isolated pasteboards")
            try require(!fm.fileExists(atPath: AppPaths.images.appendingPathComponent(".DS_Store").path), "Finder metadata remains")
            try require(!fm.fileExists(atPath: AppPaths.thumbnails.appendingPathComponent("unindexed-old-thumbnail.png").path), "Orphan thumbnail remains")
            try require(!fm.fileExists(atPath: abandonedCardPreview.path), "Abandoned card preview remains")
            try require(!GenerationThumbnailCache.publish(image(0.9), for: first, epoch: oldThumbnailEpoch),
                        "Late thumbnail publication resurrected a deleted image")
            try require(await gallery.thumbnail(for: first) == nil, "Deleted source returned a thumbnail")
            if action == "deleteAll" {
                try require(await store.all().isEmpty, "Delete all left records")
                try require(!fm.fileExists(atPath: rejected.path), "Delete all left rejected index")
                try require(!fm.fileExists(atPath: AppPaths.images.appendingPathComponent("Quarantine").path), "Delete all left quarantine")
            } else {
                let live = await store.all()
                try require(live.count == 1 && live[0].id == second.id && live[0].prompt == second.prompt && live[0].seed == second.seed,
                            "Survivor record changed")
                try require(live[0].referenceImagePath == nil && (live[0].referenceImagePaths ?? []).isEmpty,
                            "Survivor retains a reference to deleted image")
                for (url, bytes) in zip(artifactURLs(second), survivorBytes) {
                    try require(try Data(contentsOf: url) == bytes, "Survivor image or derivative changed")
                }
                for (url, bytes) in survivorCopies + survivorCacheCopies {
                    try require(try Data(contentsOf: url) == bytes, "Survivor migrated/archived/staged/cache image changed")
                }
                for copy in retainedRoots {
                    let records = try JSONDecoder().decode([Generation].self, from: Data(contentsOf: copy.appendingPathComponent("generations.json")))
                    try require(records.count == 1 && records[0].id == second.id && records[0].prompt == second.prompt && records[0].seed == second.seed,
                                "Retained library survivor record was lost or changed")
                    try require(records[0].referenceImagePath == nil && (records[0].referenceImagePaths ?? []).isEmpty,
                                "Retained library still references the deleted original")
                }
                try require(AppLog.shared.recent().contains { $0.contains(second.prompt) }, "Survivor logs were removed")
                try require(try String(contentsOf: rejected, encoding: .utf8).contains(second.prompt), "Survivor rejected record removed")
                let currentManifest = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(AppPaths.appSupport)))
                let currentReceipt = try JSONDecoder().decode(DataMigration.Journal.self, from: Data(contentsOf: AppPaths.appSupport.appendingPathExtension("migration.json")))
                try require(currentManifest.migrationID == migrationID && currentReceipt.id == migrationID && currentReceipt.phase == "committed",
                            "Privacy cleanup damaged migration identity/schema")
                try require(currentManifest.entries.contains { $0.path == "Images/" + second.imageFileName }
                            && currentReceipt.entries.contains { $0.path == "Images/" + second.imageFileName },
                            "Privacy cleanup removed survivor migration metadata")
            }
            try migrate(AppPaths.legacySupport, to: AppPaths.appSupport)
            try require(await GenerationStore().all().count == (action == "deleteAll" ? 0 : 1), "Migration retry resurrected a deleted generation")
            try scan(root, absent: removed, extraText: aliasTokens)
        case "recoveryAliasReload", "recoveryAliasRepair":
            let archive = retainedRoots[1]
            let archiveIndex = archive.appendingPathComponent("generations.json")
            var oldRows = try JSONSerialization.jsonObject(with: Data(contentsOf: archiveIndex)) as! [[String: Any]]
            let oldName = "historical-" + UUID().uuidString + ".png"
            let oldURL = archive.appendingPathComponent("Images/" + oldName)
            let oldTokens = ["SyntheticRecoveryAliasPrompt", "SyntheticRecoveryAliasEnhanced", "8328471905623107"]
            for index in oldRows.indices where oldRows[index]["id"] as? String == first.id.uuidString {
                oldRows[index]["imageFileName"] = oldName
                oldRows[index]["prompt"] = oldTokens[0]
                oldRows[index]["enhancedPrompt"] = oldTokens[1]
                oldRows[index]["seed"] = NSNumber(value: UInt64(oldTokens[2])!)
            }
            try JSONSerialization.data(withJSONObject: oldRows).write(to: archiveIndex)
            try write(Data(contentsOf: first.imageURL), to: oldURL)
            for token in oldTokens { AppLog.fixtureLegacyInfo(token) }
            for file in [AppPaths.logFile.appendingPathExtension("1"), AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")] {
                var bytes = try Data(contentsOf: file)
                bytes.append(Data((oldTokens.joined(separator: "\n") + "\n").utf8))
                try bytes.write(to: file)
            }
            generate.prompt = "Synthetic caption from a historical recovery alias"
            generate.seedText = oldTokens[2]
            generate.references = [.init(image: image(0.9), url: oldURL), .init(image: image(0.3), url: second.imageURL)]
            generate.queue.append(.init(request: request("Synthetic recovery queue", seed: 7), referenceImages: [image(0.9)],
                label: "Synthetic recovery queue", sourceImagePaths: [oldURL.path]))
            let oldClipboard = oldTokens[0] + " " + oldTokens[2]
            board.clearContents(); board.setString(oldClipboard, forType: .string)
            drag.clearContents(); drag.setString(oldURL.absoluteString, forType: .string)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage != nil, "Recovery fixture did not stop at the durable retained journal")
            try require(board.string(forType: .string) == oldClipboard && generate.queue.contains { $0.sourceImagePaths.contains(oldURL.path) },
                        "Recovery fixture discovered the later archive alias before the intended fault")
            recoveryFault.disable()
            if action == "recoveryAliasRepair" {
                system.onDeletionRecovered = { receipt in
                    generate.forgetGenerations([], receipt: receipt)
                    gallery.forgetGenerations([], receipt: receipt)
                }
                system.onDataRemoved = { gallery.reload() }
                system.repairLibrary()
                try await wait { system.lastAction?.text != "Repairing library…" }
                try require(system.lastAction?.isError == false, "System repair did not recover pending deletion")
            } else { gallery.reload() }
            await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage == nil, "Gallery reload did not recover pending deletion")
            try require(generate.prompt.isEmpty && generate.seedText.isEmpty && generate.queue.count == 1,
                        "Recovered alias receipt did not clear form/queue state")
            try require(generate.references.count == 1 && generate.references[0].url == second.imageURL,
                        "Recovered alias receipt did not remove reference pixels")
            try require(board.string(forType: .string) == nil && drag.string(forType: .string) == nil,
                        "Recovered alias receipt did not clear the historical clipboard")
            for (url, bytes) in survivorCopies + survivorCacheCopies {
                try require(try Data(contentsOf: url) == bytes, "Recovery changed a survivor copy")
            }
            try migrate(AppPaths.legacySupport, to: AppPaths.appSupport)
            try require(await GenerationStore().all().count == 1, "Recovery retry resurrected deleted data")
            try scan(root, absent: [first], extraText: aliasTokens + oldTokens + [oldName])
        case "clearLogs":
            system.clearLogs()
            try require(system.lastAction?.isError == false, "Clear logs reported failure")
            try require(AppLog.shared.recent().isEmpty && system.logLines.isEmpty, "Clear logs left memory/panel lines")
            for file in [AppPaths.logFile, AppPaths.logFile.appendingPathExtension("1"), AppPaths.legacyLogFile, AppPaths.legacyLogFile.appendingPathExtension("1")] {
                try require(!fm.fileExists(atPath: file.path) || (try Data(contentsOf: file)).isEmpty, "Clear logs left file bytes")
            }
            try scan(root, absent: [], extraText: [logCanary])
            for (url, bytes) in zip(artifactURLs(second), survivorBytes) {
                try require(try Data(contentsOf: url) == bytes, "Clear logs changed images")
            }
        case "clearCaches":
            let cacheCanary = "SyntheticCacheCleanupCanary-" + UUID().uuidString
            for cache in AppPaths.maintenanceCacheRoots {
                try write(Data(cacheCanary.utf8), to: cache.appendingPathComponent("derived/nested.bin"))
            }
            let abandonedCardPreview = AppPaths.customRecipePreviews.appendingPathComponent("abandoned-draft.jpg")
            try write(Data(first.prompt.utf8), to: abandonedCardPreview)
            system.clearCaches()
            try await wait { system.lastAction?.text != "Clearing cache…" }
            try require(system.lastAction?.isError == false, "Clear cache reported failure")
            for cache in AppPaths.maintenanceCacheRoots {
                try require(OwnedCacheCleanup.size(cache) == 0, "Clear cache left current/legacy derivative bytes")
                try require(!fm.fileExists(atPath: cache.path) || (try fm.contentsOfDirectory(atPath: cache.path)).isEmpty,
                            "Clear cache left current/legacy derivative filenames")
            }
            try scan(root, absent: [], extraText: [cacheCanary])
            try require(!fm.fileExists(atPath: abandonedCardPreview.path), "Clear cache left abandoned card preview")
            try require(!GenerationThumbnailCache.publish(image(0.9), for: first, epoch: oldThumbnailEpoch),
                        "Pre-clear thumbnail task repopulated cache")
            try require(OwnedCacheCleanup.size(AppPaths.caches) == 0, "Late thumbnail recreated cleared cache")
            try require(await store.all().count == 2, "Clear cache removed gallery records")
            try require(try Data(contentsOf: second.imageURL) == survivorBytes[0], "Clear cache changed original")
        case "removeAllDataLinkedRoot":
            // The app's data folder linked to another location: the link is never followed
            // to delete, nothing there changes, and the result names that location.
            let target = root.appendingPathComponent("LinkedLibraryTarget")
            try fm.moveItem(at: AppPaths.appSupport, to: target)
            try fm.createSymbolicLink(at: AppPaths.appSupport, withDestinationURL: target)
            let before = try fm.subpathsOfDirectory(atPath: target.path).sorted()
            var finished = false
            system.onModelStateChange = { finished = true }
            system.onAllDataRemoved = { generate.forgetAllGenerationData(); gallery.forgetAllGenerationData() }
            system.removeAllData()
            try await wait { finished }
            let text = system.lastAction?.text ?? ""
            try require(system.lastAction?.isError == true && text.contains(target.standardizedFileURL.path)
                        && text.contains(L10n.tr("The app will use the files there again while the link exists.")),
                        "Remove all data claimed success or did not name the linked location: \(text)")
            try require(try fm.subpathsOfDirectory(atPath: target.path).sorted() == before
                        && fm.fileExists(atPath: first.imageURL.path) && fm.fileExists(atPath: second.imageURL.path),
                        "Remove all data deleted files through the linked data folder")
            try require((try? fm.destinationOfSymbolicLink(atPath: AppPaths.appSupport.path)) == target.path,
                        "Remove all data changed the link it did not follow")
            try require(AppRuntime.defaults.dictionaryRepresentation().isEmpty, "Remove all data retained preferences")
        case "removeAllDataUnreadable":
            // A folder the walk cannot read: the result says it could not be checked for links
            // and never claims that nothing is left behind.
            let locked = AppPaths.appSupport.appendingPathComponent("Training/Locked")
            try write(Data("synthetic".utf8), to: locked.appendingPathComponent("inner/file.bin"))
            guard chmod(locked.path, 0o000) == 0 else { throw NSError(domain: "chmod failed", code: 1) }
            defer { _ = chmod(locked.path, 0o755) }
            var finished = false
            system.onModelStateChange = { finished = true }
            system.onAllDataRemoved = { generate.forgetAllGenerationData(); gallery.forgetAllGenerationData() }
            system.removeAllData()
            try await wait { finished }
            let text = system.lastAction?.text ?? ""
            try require(system.lastAction?.isError == true && !text.contains("nothing is left behind")
                        && text.contains("could not be checked for links"),
                        "an unreadable folder did not prevent the success wording: \(text)")
        case "removeAllDataLinkDeep", "removeAllDataLinkInside", "removeAllDataLinkFirstLevel",
             "removeAllDataLinkDangling", "removeAllDataLinkMany":
            // Links at any depth whose target leaves the tree are named; links inside it are not.
            var named: [URL] = [], unnamed: [URL] = []
            func link(_ entry: URL, to target: URL, files: Bool = true) throws {
                if files { try write(Data("synthetic linked file".utf8), to: target.appendingPathComponent("kept.bin")) }
                try fm.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fm.attributesOfItem(atPath: entry.path)) != nil { try fm.removeItem(at: entry) }
                try fm.createSymbolicLink(at: entry, withDestinationURL: target)
            }
            switch action {
            case "removeAllDataLinkDeep":
                let two = root.appendingPathComponent("LinkedWorkshops"), three = root.appendingPathComponent("LinkedCards")
                try link(AppPaths.appSupport.appendingPathComponent("Training/Workshops"), to: two)
                try link(AppPaths.appSupport.appendingPathComponent("LoRAs/.cards/imported"), to: three)
                named = [two, three]
            case "removeAllDataLinkInside":
                let cache = AppPaths.appSupport.appendingPathComponent("Models/engine-cache")
                try write(Data("synthetic blob".utf8), to: cache.appendingPathComponent("blobs/b1"))
                try fm.createDirectory(at: cache.appendingPathComponent("snapshots"), withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: cache.appendingPathComponent("snapshots/b1").path, withDestinationPath: "../blobs/b1")
            case "removeAllDataLinkFirstLevel":
                let images = root.appendingPathComponent("LinkedImagesOnly")
                try fm.moveItem(at: AppPaths.images, to: images)
                try fm.createSymbolicLink(at: AppPaths.images, withDestinationURL: images)
                named = [images]
            case "removeAllDataLinkDangling":
                let missing = root.appendingPathComponent("NotAttached/References")
                try link(AppPaths.appSupport.appendingPathComponent("References"), to: missing, files: false)
                named = [missing]
            default:
                let targets = (1...6).map { root.appendingPathComponent("LinkedMany\($0)") }
                for (index, target) in targets.enumerated() {
                    try link(AppPaths.appSupport.appendingPathComponent("linked-\(index + 1)"), to: target)
                }
                named = Array(targets.prefix(5)); unnamed = [targets[5]]
            }
            var finished = false
            system.onModelStateChange = { finished = true }
            system.onAllDataRemoved = { generate.forgetAllGenerationData(); gallery.forgetAllGenerationData() }
            system.removeAllData()
            try await wait { finished }
            let text = system.lastAction?.text ?? ""
            let success = text.contains("nothing is left behind")
            try require(named.allSatisfy { text.contains($0.standardizedFileURL.path) }
                        && unnamed.allSatisfy { !text.contains($0.standardizedFileURL.path) },
                        "\(action): linked locations were not named as expected: \(text)")
            try require(success == named.isEmpty && (system.lastAction?.isError == true) == !named.isEmpty,
                        "\(action): success wording did not match the links found: \(text)")
            try require(!text.contains(L10n.tr("The app will use the files there again while the link exists.")),
                        "\(action): links removed with the library were said to be used again")
            if !named.isEmpty {
                try require(text.contains("Everything else was removed"), "\(action): the rest of the removal was not reported")
            }
            if action == "removeAllDataLinkMany" {
                try require(text.contains("…and 1 more."), "\(action): the remaining location was not counted: \(text)")
            }
            for target in named + unnamed where action != "removeAllDataLinkDangling" {
                try require(fm.fileExists(atPath: target.appendingPathComponent("kept.bin").path)
                            || fm.fileExists(atPath: target.appendingPathComponent(first.imageFileName).path),
                            "\(action): a file behind a link was deleted")
            }
            try require(!fm.fileExists(atPath: AppPaths.appSupport.path), "\(action): the library was not removed")
        case "removeAllDataLinkedFolders":
            // Linked Images and Models inside the library, and a top-level link whose disk is
            // not attached: none is followed, each target is named, and success is never claimed.
            let images = root.appendingPathComponent("LinkedImagesTarget")
            try fm.moveItem(at: AppPaths.images, to: images)
            try fm.createSymbolicLink(at: AppPaths.images, withDestinationURL: images)
            let models = root.appendingPathComponent("LinkedModelsTarget")
            try write(Data("synthetic weights".utf8), to: models.appendingPathComponent("weights.bin"))
            try? fm.removeItem(at: AppPaths.models)
            try fm.createSymbolicLink(at: AppPaths.models, withDestinationURL: models)
            let logs = root.appendingPathComponent("LinkedLogsTarget")
            try write(Data("synthetic log line".utf8), to: logs.appendingPathComponent(AppPaths.logFile.lastPathComponent))
            try? fm.removeItem(at: AppPaths.logs)
            try fm.createSymbolicLink(at: AppPaths.logs, withDestinationURL: logs)
            let detached = root.appendingPathComponent("DetachedDisk/Typhoonminigen")
            try? fm.removeItem(at: AppPaths.legacyCaches)
            try fm.createSymbolicLink(at: AppPaths.legacyCaches, withDestinationURL: detached)
            let before = try [images, models].map { try fm.subpathsOfDirectory(atPath: $0.path).sorted() }
            var finished = false
            system.onModelStateChange = { finished = true }
            system.onAllDataRemoved = { generate.forgetAllGenerationData(); gallery.forgetAllGenerationData() }
            system.removeAllData()
            try await wait { finished }
            let text = system.lastAction?.text ?? ""
            try require(system.lastAction?.isError == true && !text.contains("nothing is left behind")
                        && [images, models, logs, detached].allSatisfy { text.contains($0.standardizedFileURL.path) }
                        && text.contains(L10n.tr("The app will use the files there again while the link exists.")),
                        "Remove all data claimed success or did not name every linked location: \(text)")
            try require(try [images, models].map { try fm.subpathsOfDirectory(atPath: $0.path).sorted() } == before
                        && fm.fileExists(atPath: images.appendingPathComponent(first.imageFileName).path)
                        && fm.fileExists(atPath: logs.appendingPathComponent(AppPaths.logFile.lastPathComponent).path),
                        "Remove all data deleted files through a link inside the library")
            try require(!fm.fileExists(atPath: AppPaths.appSupport.path), "Remove all data kept the library beside its links")
        case "removeAllData", "removeAllDataCold", "removeAllDataLegacyOnly":
            for gen in [first, second] {
                for preferences in [AppRuntime.defaults, AppRuntime.legacyDefaults] {
                    preferences.set(gen.prompt, forKey: "synthetic-prompt-" + gen.id.uuidString)
                    preferences.set(String(gen.seed), forKey: "synthetic-seed-" + gen.id.uuidString)
                    preferences.set(gen.imageFileName, forKey: "synthetic-image-" + gen.id.uuidString)
                    preferences.set(NSNumber(value: gen.seed), forKey: "synthetic-numeric-seed-" + gen.id.uuidString)
                }
            }
            try write(Data(first.prompt.utf8), to: AppPaths.images.appendingPathComponent("Quarantine/unrecognized.png"))
            let removingSystem: SystemViewModel
            let removingGallery: GalleryViewModel
            let removingGenerate: GenerateViewModel
            if action == "removeAllDataLegacyOnly" {
                for folder in [AppPaths.appSupport] + retainedRoots.dropFirst() { try fm.removeItem(at: folder) }
                try fm.removeItem(at: AppPaths.appSupport.appendingPathExtension("migration.json"))
                try require(!fm.fileExists(atPath: AppPaths.appSupport.path), "Legacy-only wipe fixture retained current support")
            }
            if action == "removeAllDataCold" || action == "removeAllDataLegacyOnly" {
                let coldStore = GenerationStore()
                removingSystem = SystemViewModel(engine: engine, telemetry: TelemetryService(), store: coldStore)
                removingGallery = GalleryViewModel(store: coldStore)
                removingGenerate = GenerateViewModel(engine: engine, store: coldStore, loraStore: LoRAStore(), sessionStats: SessionStats())
                try require(await coldStore.generations.isEmpty && removingGallery.generations.isEmpty && removingGenerate.seedText.isEmpty,
                            "Cold wipe fixture unexpectedly loaded prior generations")
                board.clearContents(); board.setString(first.prompt, forType: .string)
            } else {
                removingSystem = system; removingGallery = gallery; removingGenerate = generate
            }
            var finished = false
            removingSystem.onModelStateChange = { finished = true }
            removingSystem.onAllDataRemoved = { removingGenerate.forgetAllGenerationData(); removingGallery.forgetAllGenerationData() }
            removingSystem.removeAllData()
            try await wait { finished }
            try require(removingSystem.lastAction?.isError == false
                        && removingSystem.lastAction?.text.contains("nothing is left behind") == true,
                        "Remove all data without links did not report full success: \(removingSystem.lastAction?.text ?? "")")
            try require(AppRuntime.defaults.dictionaryRepresentation().isEmpty, "Remove all data retained preferences")
            try require(AppRuntime.legacyDefaults.dictionaryRepresentation().isEmpty, "Remove all data retained legacy preferences")
            try require(AppLog.shared.recent().isEmpty && removingSystem.logLines.isEmpty, "Remove all data retained log memory")
            try require(board.string(forType: .string) == nil, "Remove all data retained a prior process's copied prompt")
            try scan(root, absent: [first, second], extraText: aliasTokens)
            try require(!fm.fileExists(atPath: AppPaths.appSupport.path) && !fm.fileExists(atPath: AppPaths.caches.path),
                        "Remove all data retained application trees")
            try require(retainedRoots.allSatisfy { !fm.fileExists(atPath: $0.path) }, "Remove all data retained legacy/archive/staging libraries")
            try require(!DataMigration.shouldImportLegacy(into: AppPaths.appSupport), "Remove all data did not prevent legacy resurrection")
            try require(removingGenerate.previewImage == nil && removingGenerate.lastSavedGenID == nil && removingGallery.generations.isEmpty,
                        "Remove all data did not notify memory owners")
        case "startupOrphans":
            let orphan = AppPaths.thumbnails.appendingPathComponent("startup-unindexed.png")
            try write(Data(first.prompt.utf8), to: orphan)
            let restarted = GenerationStore()
            _ = await restarted.all()
            try require(!fm.fileExists(atPath: orphan.path), "Store startup retained orphan thumbnail")
            try require(fm.fileExists(atPath: artifactURLs(second).last!.path), "Startup removed valid thumbnail")
        case "cleanupFailure":
            // A real permission refusal proves failure is surfaced, not swallowed by try?.
            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: AppPaths.thumbnails.path)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage != nil, "Thumbnail cleanup failure was silently accepted")
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: AppPaths.thumbnails.path)
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage == nil, "Cleanup retry did not recover")
            try scan(root, absent: [first], extraText: aliasTokens)
            let failures = OwnedCacheCleanup.clear(in: AppPaths.thumbnails, remove: { _ in
                throw NSError(domain: "Synthetic", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: first.imageFileName])
            })
            try require(!failures.failures.isEmpty, "Cache injected removal failure was not reported")
            try require(!failures.failures.contains { $0.contains(first.imageFileName) || $0.contains(second.imageFileName) },
                        "Cache failure report leaked image filename")
        case "thumbnailPostWriteRace":
            try fm.removeItem(at: artifactURLs(first).last!)
            setenv("TYPHOON_TEST_THUMBNAIL_RACE", "1", 1)
            let lateThumbnail = await gallery.thumbnail(for: first)
            unsetenv("TYPHOON_TEST_THUMBNAIL_RACE")
            try require(lateThumbnail == nil && !fm.fileExists(atPath: first.imageURL.path), "Controlled post-write source deletion did not run")
            try require(!fm.fileExists(atPath: artifactURLs(first).last!.path), "Post-write race retained the just-saved thumbnail")
            gallery.delete(first); await gallery.fixtureWaitForReload()
            try require(gallery.errorMessage == nil, "Deletion after the thumbnail race failed")
            try scan(root, absent: [first], extraText: aliasTokens)
        default: fatalError("Unknown fixture case")
        }
        print("PASS: \(action) — production methods, isolated filesystem and memory assertions")
    }
}
