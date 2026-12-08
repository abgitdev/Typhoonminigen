import Foundation
import CoreGraphics
import ImageIO
import Darwin

extension PrivacyDeletionChecks {
    static func pngChunk(_ type: String, _ payload: Data) -> Data {
        func word(_ value: UInt32) -> Data { var big = value.bigEndian; return withUnsafeBytes(of: &big) { Data($0) } }
        let body = Data(type.utf8) + payload
        var crc: UInt32 = 0xffff_ffff
        for byte in body {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb8_8320) }
        }
        return word(UInt32(payload.count)) + body + word(crc ^ 0xffff_ffff)
    }

    static func parentPNGChecks() throws {
        let parent = UUID()
        let raw: [String: Any] = ["version": 1, "rawPrompt": "unchanged", "effectivePrompt": "unchanged",
            "localEdit": ["parentGenerationID": parent.uuidString.lowercased(), "sourcePixelSHA256": "kept", "future": ["x": 4]],
            "future": ["preserved": true]]
        let json = String(data: try JSONSerialization.data(withJSONObject: raw), encoding: .utf8)!
        let bare = try ImageSaver.pngData(image(0.6))
        let unknown = pngChunk("vpAg", Data([1, 2, 3, 4, 5]))
        let otherText = pngChunk("tEXt", Data("Unrelated\0keep this metadata".utf8))
        let withUnknown = Data(bare.dropLast(12)) + unknown + otherText + bare.suffix(12)
        for prompt in ["café £ÿ", "Русский 雨 🌀\nsecond line"] {
            let parameters = PNGMetadata.parameters(prompt: prompt, steps: 4, guidance: 1, seed: 83,
                width: 40, height: 32, model: "fixture", loras: [], appVersion: "fixture", replayJSON: json)
            let original = PNGMetadata.embed(parameters: parameters, into: PNGMetadata.embed(parameters: parameters, into: withUnknown))
            let cleaned = try PNGMetadata.rewritingParameters(in: original) {
                try GenerationReplay.removingParentGenerations([parent], fromParameters: $0)
            }!
            try require(try nonParametersChunks(original) == nonParametersChunks(cleaned), "PNG rewrite changed IDAT/profile/unknown/text chunks")
            var count = 0
            _ = try PNGMetadata.rewritingParameters(in: cleaned) { text in
                let recipe = PNGMetadata.recipe(from: text)
                let value = try JSONSerialization.jsonObject(with: Data(recipe.replayJSON!.utf8)) as! [String: Any]
                let edit = value["localEdit"] as! [String: Any]
                try require(recipe.prompt == prompt && edit["parentGenerationID"] == nil, "PNG text encoding or parent cleanup failed")
                try require(edit["sourcePixelSHA256"] as? String == "kept" && (edit["future"] as? [String: Int])?["x"] == 4,
                            "PNG rewrite lost unknown recipe data")
                count += 1; return nil
            }
            try require(count == 2, "PNG rewrite did not preserve and clean duplicate parameter chunks")
            try require(try PNGMetadata.rewritingParameters(in: cleaned) {
                try GenerationReplay.removingParentGenerations([parent], fromParameters: $0)
            } == nil, "PNG cleanup is not idempotent")
            do {
                _ = try PNGMetadata.rewritingParameters(in: Data(original.dropLast(12))) {
                    try GenerationReplay.removingParentGenerations([parent], fromParameters: $0)
                }
                throw NSError(domain: "Corrupt PNG was rewritten", code: 1)
            } catch PNGMetadata.RewriteFailure.malformedPNG { }
        }
    }

    struct ParentEditOracle: Codable {
        let parent: Generation
        let alias: UUID
        let child: Generation
        let unrelated: Generation
        let roots: [String]
        let pngs: [String]
        let unrelatedPNG: Data
        let originalPNG: Data
        let childPixels: String
    }

    /// Independent chunk oracle: recipes may change, compressed pixels and all
    /// other PNG payloads must not. No production rewrite helper is reused here.
    static func nonParametersChunks(_ data: Data) throws -> [Data] {
        var chunks: [Data] = [], position = 8
        while position + 12 <= data.count {
            let length = data[position..<position + 4].reduce(0) { $0 * 256 + Int($1) }
            try require(length <= data.count - position - 12, "Malformed fixture PNG")
            let end = position + length + 12
            let type = String(decoding: data[position + 4..<position + 8], as: UTF8.self)
            let payload = data[position + 8..<position + 8 + length]
            let isParameters = ["tEXt", "iTXt"].contains(type) && payload.starts(with: Data("parameters\0".utf8))
            if !isParameters { chunks.append(data.subdata(in: position..<end)) }
            position = end
            if type == "IEND" { break }
        }
        return chunks
    }

    static func parentFixture(_ root: URL, alias: Bool) async throws -> ParentEditOracle {
        AppPaths.bootstrap()
        let store = GenerationStore()
        let parent = try await store.save(image: image(0.2), request: request("Synthetic parent deletion", seed: 845692378561), seed: 845692378561)
        var replay = GenerationReplay(rawPrompt: "Синтетическое изменение", effectivePrompt: "Synthetic child effective prompt", enhanceRequested: false,
            loras: [], referenceCount: 1, referencePixelHashes: [String(repeating: "a", count: 64)])
        replay.localEdit = LocalImageEditReceipt(method: "masked-generation", sourcePixelSHA256: String(repeating: "b", count: 64),
            maskSHA256: String(repeating: "c", count: 64), parentGenerationID: parent.id)
        let childImage = image(0.7)
        let child = try await store.save(image: childImage, request: request(replay.rawPrompt, seed: 719634528193), seed: 719634528193, replay: replay)
        replay.localEdit?.parentGenerationID = UUID()
        let unrelated = try await store.save(image: image(0.5), request: request("Independent saved image", seed: 389761523941), seed: 389761523941, replay: replay)
        let unrelatedPNG = try Data(contentsOf: unrelated.imageURL)
        let original = try Data(contentsOf: child.imageURL)
        // Duplicate supported chunks must both be cleaned; first-chunk-only parsing
        // or a raw UUID byte scan would miss a stale base64 field.
        let parameters = PNGMetadata.parameters(from: original)!
        let portable = PNGMetadata.recipe(from: parameters).replayJSON!
        var portableObject = try JSONSerialization.jsonObject(with: Data(portable.utf8)) as! [String: Any]
        portableObject["future-png-extension"] = ["kept": 23]
        let extended = try JSONSerialization.data(withJSONObject: portableObject, options: .sortedKeys)
        let extendedParameters = parameters.replacingOccurrences(of: Data(portable.utf8).base64EncodedString(), with: extended.base64EncodedString())
        // Start from pixels without metadata so both duplicates have the same
        // deliberately unknown JSON extension.
        let bare = try ImageSaver.pngData(childImage)
        let doubled = PNGMetadata.embed(parameters: extendedParameters, into: PNGMetadata.embed(parameters: extendedParameters, into: bare))
        try doubled.write(to: child.imageURL)
        var rows = try JSONSerialization.jsonObject(with: Data(contentsOf: AppPaths.generationsIndex)) as! [[String: Any]]
        let childIndex = rows.firstIndex { $0["id"] as? String == child.id.uuidString }!
        rows[childIndex]["future-extension"] = ["kept": true]
        var rawReplay = rows[childIndex]["replay"] as! [String: Any]
        rawReplay["future-replay-extension"] = ["kept": 17]
        var rawEdit = rawReplay["localEdit"] as! [String: Any]
        rawEdit["future-edit-extension"] = "preserved"
        rawReplay["localEdit"] = rawEdit; rows[childIndex]["replay"] = rawReplay
        try JSONSerialization.data(withJSONObject: rows).write(to: AppPaths.generationsIndex)
        let rejectedName = "generations.rejected.parent-edit.json"
        try Data(contentsOf: AppPaths.generationsIndex).write(to: AppPaths.appSupport.appendingPathComponent(rejectedName))
        let archive = AppPaths.appSupport.appendingPathExtension("archive-" + UUID().uuidString)
        try fm.copyItem(at: AppPaths.appSupport, to: AppPaths.legacySupport)
        try fm.copyItem(at: AppPaths.appSupport, to: archive)
        let aliasID = alias ? UUID() : parent.id
        if alias {
            for file in ["generations.json", rejectedName] {
                let path = AppPaths.legacySupport.appendingPathComponent(file)
                var oldRows = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [[String: Any]]
                for i in oldRows.indices where oldRows[i]["id"] as? String == parent.id.uuidString { oldRows[i]["id"] = aliasID.uuidString }
                for i in oldRows.indices where oldRows[i]["id"] as? String == child.id.uuidString {
                    var r = oldRows[i]["replay"] as! [String: Any], e = r["localEdit"] as! [String: Any]
                    e["parentGenerationID"] = aliasID.uuidString; r["localEdit"] = e; oldRows[i]["replay"] = r
                }
                try JSONSerialization.data(withJSONObject: oldRows).write(to: path)
            }
        }
        let roots = [AppPaths.appSupport, AppPaths.legacySupport, archive]
        var pngs: [URL] = []
        for support in roots {
            let images = support.appendingPathComponent("Images")
            var copyBytes = doubled
            if alias && support == AppPaths.legacySupport {
                var aliasObject = portableObject, aliasEdit = aliasObject["localEdit"] as! [String: Any]
                aliasEdit["parentGenerationID"] = aliasID.uuidString
                aliasObject["localEdit"] = aliasEdit
                let aliasData = try JSONSerialization.data(withJSONObject: aliasObject, options: .sortedKeys)
                let aliasParameters = parameters.replacingOccurrences(of: Data(portable.utf8).base64EncodedString(), with: aliasData.base64EncodedString())
                copyBytes = PNGMetadata.embed(parameters: aliasParameters, into: PNGMetadata.embed(parameters: aliasParameters, into: bare))
            }
            let stem = (child.imageFileName as NSString).deletingPathExtension
            let names = [child.imageFileName, stem + "_x2.png", stem + "_x4.png", "unindexed-child.png",
                         "Quarantine/12345678-1234-1234-1234-123456789012-" + child.imageFileName]
            for name in names {
                let file = images.appendingPathComponent(name)
                try write(copyBytes, to: file); pngs.append(file)
            }
        }
        for cache in AppPaths.maintenanceCacheRoots {
            let file = cache.appendingPathComponent("thumbnails/" + child.imageFileName)
            try write(doubled, to: file); pngs.append(file)
        }
        // Independent export remains a separate user copy, even with identical bytes.
        try doubled.write(to: root.appendingPathComponent("independent-export.png"))
        let oracle = ParentEditOracle(parent: parent, alias: aliasID, child: child, unrelated: unrelated,
            roots: roots.map(\.path), pngs: pngs.map(\.path), unrelatedPNG: unrelatedPNG,
            originalPNG: doubled, childPixels: try FileDigest.pixels(childImage))
        // Test-only expected inputs are outside all app-owned storage roots.
        try JSONEncoder().encode(oracle).write(to: root.appendingPathComponent("parent-edit-oracle.json"))
        return oracle
    }

    @MainActor static func verifyParentEdit(_ oracle: ParentEditOracle, root: URL, store: GenerationStore) async throws {
        let snapshot = await store.allWithReceipt()
        try require(await store.lastError == nil, "Parent edit recovery reported incomplete cleanup")
        let live = snapshot.generations
        try require(live.count == 2 && !live.contains { $0.id == oracle.parent.id }, "Deleted parent returned or child was deleted")
        try require(live.first { $0.id == oracle.child.id }?.replay?.localEdit?.parentGenerationID == nil, "Store retains deleted parent link")
        for directory in oracle.roots {
            for name in ["generations.json", "generations.rejected.parent-edit.json"] {
                let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name))) as! [[String: Any]]
                let row = rows.first { $0["id"] as? String == oracle.child.id.uuidString }!
                let replay = row["replay"] as! [String: Any], edit = replay["localEdit"] as! [String: Any]
                try require(edit["parentGenerationID"] == nil, "Current/retained/rejected child retains parent link")
                try require(row["prompt"] as? String == oracle.child.prompt && row["seed"] as? UInt64 == oracle.child.seed,
                            "Privacy cleanup changed the child's inputs")
                try require((row["future-extension"] as? [String: Bool])?["kept"] == true
                    && (replay["future-replay-extension"] as? [String: Int])?["kept"] == 17
                    && edit["future-edit-extension"] as? String == "preserved", "Cleanup lost unknown JSON fields")
                try require(edit["sourcePixelSHA256"] as? String == oracle.child.replay?.localEdit?.sourcePixelSHA256,
                            "Cleanup erased the retained source pixel hash")
            }
        }
        for path in oracle.pngs {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            try require(try nonParametersChunks(bytes) == nonParametersChunks(oracle.originalPNG), "Cleanup changed non-parameters PNG chunks")
            let image = CGImageSourceCreateWithData(bytes as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }!
            try require(try FileDigest.pixels(image) == oracle.childPixels, "Cleanup changed survivor pixels")
            // Inspect every matching chunk, including duplicate base64 receipts.
            var seen = 0
            _ = try PNGMetadata.rewritingParameters(in: bytes) { parameters in
                let recipe = PNGMetadata.recipe(from: parameters)
                let replay = (try? GenerationReplay.decodeRecipe(recipe.replayJSON))!
                let raw = try JSONSerialization.jsonObject(with: Data(recipe.replayJSON!.utf8)) as! [String: Any]
                try require((raw["future-png-extension"] as? [String: Int])?["kept"] == 23, "Cleanup lost unknown PNG recipe fields")
                try require(replay.localEdit?.parentGenerationID == nil, "PNG decoded recipe retains deleted parent")
                try require(replay.rawPrompt == oracle.child.replay?.rawPrompt && replay.referencePixelHashes == oracle.child.replay?.referencePixelHashes,
                            "PNG cleanup changed unrelated effective inputs")
                seen += 1; return nil
            }
            try require(seen == 2, "Cleanup lost duplicate recipe chunks")
        }
        try require(try Data(contentsOf: oracle.unrelated.imageURL) == oracle.unrelatedPNG, "Cleanup changed unrelated PNG")
        try require(try Data(contentsOf: root.appendingPathComponent("independent-export.png")) == oracle.originalPNG, "Cleanup changed independent export")
        let journals = AppPaths.images.appendingPathComponent(".gallery-transactions")
        try require(!fm.fileExists(atPath: journals.path) || (try fm.contentsOfDirectory(atPath: journals.path)).isEmpty,
                    "Completed parent cleanup left a recovery journal")
    }

    @MainActor static func parentEditDeletion(_ action: String, root: URL) async throws {
        try parentPNGChecks()
        if action == "parentEditRecover" {
            let oracle = try JSONDecoder().decode(ParentEditOracle.self, from: Data(contentsOf: root.appendingPathComponent("parent-edit-oracle.json")))
            try await verifyParentEdit(oracle, root: root, store: GenerationStore())
            print("PASS: parentEditRecover — fresh process recovery, decoded recipes, survivor pixels")
            return
        }
        let oracle = try await parentFixture(root, alias: action == "parentEditAlias")
        let blocksWrites = action == "parentEditWriteFailure"
        let crashBefore = action == "parentEditCrashBeforeWrite", crashAfter = action == "parentEditCrashAfterWrite"
        let directory = AppPaths.images
        let store = GenerationStore(checkpoint: { point in
            if blocksWrites, point == "before-parent-recipe-write" { try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path) }
            if (crashBefore && point == "before-parent-recipe-write") || (crashAfter && point == "after-parent-recipe-write") { _exit(73) }
        })
        var memoryGallery: GalleryViewModel?
        var expectedMemoryChild: Generation?
        var expectedMemoryUnrelated: Generation?
        if action == "parentEditDelete" {
            let gallery = GalleryViewModel(store: store)
            gallery.reload(); await gallery.fixtureWaitForReload()
            gallery.selected = gallery.generations.first { $0.id == oracle.child.id }
            try require(gallery.selected?.replay?.localEdit?.parentGenerationID == oracle.parent.id,
                        "Gallery fixture did not retain the parent's link before deletion")
            expectedMemoryChild = gallery.selected
            expectedMemoryChild?.replay?.localEdit?.parentGenerationID = nil
            expectedMemoryUnrelated = gallery.generations.first { $0.id == oracle.unrelated.id }
            memoryGallery = gallery
        }
        do {
            let receipt = try await store.deleteManyWithReceipt([oracle.parent.id])
            try require(!blocksWrites, "Actual write refusal did not fail deletion")
            try require(receipt.ids.contains(oracle.parent.id) && receipt.ids.contains(oracle.alias), "Deletion lost alias identities")
            if let gallery = memoryGallery {
                // Canvas/recovery notifications can reach a Gallery holding its
                // older snapshot. Do not replace it with the already-clean store
                // result: exercise the actual in-memory cleanup and selected item.
                gallery.forgetGenerations([oracle.parent], receipt: receipt)
                try require(gallery.generations.count == 2
                    && !gallery.generations.contains { $0.id == oracle.parent.id }
                    && gallery.generations.first { $0.id == oracle.child.id } == expectedMemoryChild
                    && gallery.selected == expectedMemoryChild
                    && gallery.generations.first { $0.id == oracle.unrelated.id } == expectedMemoryUnrelated,
                    "Gallery memory/selection retained the parent link or changed an independent child")
            }
        } catch let failure as GenerationStore.DeletionFailure {
            guard blocksWrites else { throw failure }
            try require(failure.receipt.ids.contains(oracle.parent.id), "Write failure lost recovery identity")
            try require(!(try fm.contentsOfDirectory(atPath: AppPaths.images.appendingPathComponent(".gallery-transactions").path)).isEmpty,
                        "Write failure discarded durable recovery journal")
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try await verifyParentEdit(oracle, root: root, store: GenerationStore())
        print("PASS: \(action) — parent identity scrub, current/retained/rejected/PNG, survivor inputs and pixels")
    }
}
