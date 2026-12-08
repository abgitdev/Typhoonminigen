import AppKit
import SwiftUI
import Observation
import CryptoKit
import ImageIO

@MainActor enum Fixtures {
    static let suite = "org.typhoon.preset-checks.\(UUID().uuidString)"
    static let defaults: UserDefaults = {
        if Bundle.main.bundleIdentifier == suite { return .standard }
        guard let store = UserDefaults(suiteName: suite) else {
            preconditionFailure("Could not open fixture preferences.")
        }
        return store
    }()
    static let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static let scratch = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
}
extension AppAppearance { static let shared = AppAppearance(defaults: Fixtures.defaults) }
@MainActor enum AppRuntime { static var defaults: UserDefaults { Fixtures.defaults } }
extension Bundle { static let module = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[2]))! }
enum AppLog { static func info(_ value: String) {} }
struct Generation: Hashable, Sendable, Codable {
    var imageURL: URL { URL(fileURLWithPath: "/synthetic-archive-result.png") }
}
enum ManagedReferenceStore {
    static func url(for id: String) throws -> URL {
        preconditionFailure("No reference asset access expected in the catalog fixture")
    }
}
enum ModelTier: String, Codable, Sendable { case klein4B, klein9B }
enum QualityPreset: String, Codable, Sendable { case low, medium, better, best, standard, compact }

@MainActor enum AppPaths {
    static var appSupport: URL { Fixtures.scratch.appendingPathComponent("app-support") }
    static func customRecipePreview(for id: String) -> URL { Fixtures.scratch.appendingPathComponent(id + ".jpg") }
}
@MainActor @Observable final class GenerateViewModel {
    var queue: [String] = []
    var queueRunning = false
    var errorMessage: String?
    @discardableResult func loadScene(_ recipe: SceneRecipe) -> Bool { true }
    func enqueueScene(_ recipe: SceneRecipe) -> Int { queue.append(recipe.id); return queue.count }
    func runAll() { queueRunning = true }
    func forgetDeletedReferenceAssets() {}
    func describeForArchive(imageURL: URL) async throws -> String {
        preconditionFailure("No vision inference expected in the catalog fixture")
    }
}
@MainActor @Observable final class CustomRecipeStore {
    static let shared = CustomRecipeStore()
    var items: [SceneRecipe] = []
    var previewStamp = 0
    var lastError: String?
    static func isCustom(_ id: String) -> Bool { id.hasPrefix("custom.") }
    static func newID() -> String { "custom." + UUID().uuidString }
    func recipes(in studio: String) -> [SceneRecipe] { items.filter { $0.studio == studio } }
    @discardableResult func remove(_ id: String) -> Bool { items.removeAll { $0.id == id }; return true }
    @discardableResult func removeMany(_ ids: [String]) -> Bool { items.removeAll { ids.contains($0.id) }; return true }
    func add(_ item: SceneRecipe) { items.append(item) }
}
@MainActor @Observable final class CustomStudioStore {
    static let shared = CustomStudioStore()
    var asStudios: [LibraryStudio] = []
    var lastError: String?
    static func isCustom(_ id: String) -> Bool { id.hasPrefix("custom.") }
    @discardableResult func remove(_ id: String) -> Bool { asStudios.removeAll { $0.id == id }; return true }
}
struct CardEditorView: View {
    let draft: SceneRecipe
    let describeFrom: URL?
    let onDescribe: (@MainActor (URL) async throws -> String)?
    let onSave: (SceneRecipe) -> Void
    let onCancel: () -> Void
    var body: some View { Text("Synthetic editor boundary") }
}

@main struct PresetImportChecks {
    @MainActor static func main() throws {
        defer { Fixtures.defaults.removePersistentDomain(forName: Fixtures.suite) }
        try FileManager.default.createDirectory(at: Fixtures.output, withIntermediateDirectories: true)
        precondition(ImportedPresetCatalog.isAvailable)
        let url = Bundle.module.resourceURL!.appendingPathComponent("ImportedPresets/catalog.json")
        let data = try Data(contentsOf: url)
        let document = try ImportedPresetCatalog.decode(data)
        // Expected size of the bundled Library inventory.
        precondition(document.cards.count == 350)
        precondition(PromptPresetLibrary.nativeRecipes.count == 303)
        precondition(!document.cards.isEmpty && !PromptPresetLibrary.nativeRecipes.isEmpty)
        let totalRecipes = document.cards.count + PromptPresetLibrary.nativeRecipes.count
        precondition(PromptPresetLibrary.recipes.count == totalRecipes)
        precondition(Set(PromptPresetLibrary.recipes.map(\.id)).count == totalRecipes)
        // Identical prompts are duplicate recipes even when their seed, colour or cover differs.
        let normalizedRecipePrompts = PromptPresetLibrary.recipes.map {
            $0.subjectExample.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        precondition(Set(normalizedRecipePrompts).count == totalRecipes)
        precondition(!PromptPresetLibrary.recipes.contains { $0.id == "rcp.myth.dust-gold-supercell" })
        precondition(!PromptPresetLibrary.recipes.contains { $0.id == "rcp.myth.the-turning-sky" })
        precondition(PromptPresetLibrary.recipes.contains { $0.id == "rcp.myth.storm-disc-prairie" })
        let totalStudios = PromptPresetLibrary.nativeStudios.count + document.sections.count
        precondition(PromptPresetLibrary.studios.count == totalStudios)
        let nativeIDs = Set(PromptPresetLibrary.nativeRecipes.map(\.id))
        precondition(nativeIDs.allSatisfy { ImportedPresetCatalog.card(id: $0) == nil })

        let originals = PromptPresetLibrary.originalRecipes
        precondition(!originals.isEmpty && Set(originals.map(\.id)).count == originals.count)
        let studioIDs = Set(PromptPresetLibrary.studios.map(\.id))
        for recipe in originals {
            precondition(nativeIDs.contains(recipe.id) && studioIDs.contains(recipe.studio))
            precondition(recipe.tier == .klein9B && recipe.steps == 4 && recipe.seed != nil)
            precondition(recipe.chipIDs.isEmpty && recipe.badge == .yellow && !recipe.featured)
            precondition(recipe.characterSheet == nil && recipe.regionComposition == nil)
        }
        precondition(LibraryCatalog.studios().contains { $0.id == "import.science" })
        precondition(LibraryCatalog.recipes(in: "import.science").count == PromptPresetLibrary.recipes.filter { $0.studio == "import.science" }.count)
        for (id, studio) in [
            "library.science.colossal-tornado": "myth",
            "library.showcase.glassblower": "portrait",
            "library.showcase.dragonfly": "macro"
        ] {
            if let card = ImportedPresetCatalog.card(id: id) {
                precondition(card.studio == studio)
                precondition(LibraryCatalog.recipes(in: studio).contains { $0.id == id })
            }
        }

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let sheetCards = PromptPresetLibrary.characterSheetRecipes
        precondition(sheetCards.allSatisfy { $0.characterSheet != nil })
        precondition(LibraryCatalog.recipes(in: "import.character-sheet").count == PromptPresetLibrary.recipes.filter { $0.studio == "import.character-sheet" }.count)
        for id in [
            "library.character-sheet.male-identity-sheet",
            "library.character-sheet.stylized-field-agent",
            "library.character-sheet.olive-shirt-avatar"
        ] {
            guard let card = ImportedPresetCatalog.card(id: id) else { fatalError("Missing character-sheet fixture card") }
            precondition(card.characterSheet == .identityThree)
            precondition(card.recipe.characterSheet?.layout == .identityThree)
        }
        precondition(ImportedPresetCatalog.card(id: "library.character-sheet.modular-habitat-study")?.characterSheet == nil)
        for recipe in sheetCards {
            precondition(recipe.studio == "import.character-sheet" && recipe.steps == 4 && recipe.chipIDs.isEmpty)
            let roundtrip = try decoder.decode(SceneRecipe.self, from: encoder.encode(recipe))
            precondition(roundtrip == recipe)
        }
        for card in document.cards {
            let recipe = card.recipe
            precondition(recipe.steps == 4 && recipe.tier == nil && recipe.quality == nil && recipe.chipIDs.isEmpty)
            let roundtrip = try decoder.decode(SceneRecipe.self, from: encoder.encode(recipe))
            precondition(roundtrip == recipe)
            if recipe.characterSheet != nil {
                precondition(!recipe.subjectExample.contains("Panel 1:"))
                precondition(!recipe.subjectExample.contains("LEFT PANEL"))
                precondition(!recipe.subjectExample.contains("high_level_description"))
            }
        }
        let old = PromptPresetLibrary.nativeRecipes[0]
        var oldJSON = try JSONSerialization.jsonObject(with: encoder.encode(old)) as! [String: Any]
        oldJSON.removeValue(forKey: "characterSheet")
        let oldDecoded = try decoder.decode(SceneRecipe.self, from: JSONSerialization.data(withJSONObject: oldJSON))
        precondition(oldDecoded.characterSheet == nil)

        // Reject malformed bundled data before an unsafe preview or studio
        // can enter the UI. These edits are in-memory synthetic JSON only.
        let raw = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        func rejects(_ edit: (inout [String: Any]) -> Void) throws {
            var changed = raw; edit(&changed)
            let corrupt = try JSONSerialization.data(withJSONObject: changed)
            do { _ = try ImportedPresetCatalog.decode(corrupt); fatalError("Accepted invalid document") }
            catch { }
        }
        try rejects { $0["version"] = 99 }
        try rejects { d in var cards=d["cards"] as! [[String:Any]];cards.append(cards[0]);d["cards"]=cards }
        for (key, value): (String, Any) in [("id", "../escape"), ("studio", "missing"), ("prompt", "  "), ("seed", "-1"), ("aspectW", 0), ("aspectH", Int.max), ("preview", "../bad.jpg"), ("preview", "library.unrelated.jpg")] {
            try rejects { d in var cards=d["cards"] as! [[String:Any]];cards[0][key]=value;d["cards"]=cards }
        }
        try rejects { d in var sections=d["sections"] as! [[String:Any]];sections.append(sections[0]);d["sections"]=sections }
        try rejects { d in var sections=d["sections"] as! [[String:Any]];sections[0]["id"]="cinema";d["sections"]=sections }
        let previousID = "import.synthetic.previous-card"
        precondition(ImportedPresetCatalog.canonicalID(previousID) == previousID)
        precondition(ImportedPresetCatalog.card(id: previousID) == nil)
        precondition(ImportedPresetCatalog.previewURL(id: previousID) == nil)
        var historicalRecipeJSON = try JSONSerialization.jsonObject(with: encoder.encode(document.cards[0].recipe)) as! [String: Any]
        historicalRecipeJSON["id"] = previousID
        let historicalRecipe = try decoder.decode(SceneRecipe.self, from: JSONSerialization.data(withJSONObject: historicalRecipeJSON))
        precondition(historicalRecipe.id == previousID && historicalRecipe.subjectExample == document.cards[0].prompt)
        let historicalRoundtrip = try decoder.decode(SceneRecipe.self, from: encoder.encode(historicalRecipe))
        precondition(historicalRoundtrip == historicalRecipe)

        // Every preview belongs directly to its card. Historical references
        // remain safe unknown recipes without retaining an ID compatibility table.
        let importedRoot = Bundle.module.resourceURL!.appendingPathComponent("ImportedPresets")
        let previewRoot = importedRoot.appendingPathComponent("Previews")
        let previewNames = document.cards.compactMap(\.preview)
        precondition(previewNames.count == document.cards.count && document.cards.filter { $0.preview == nil }.isEmpty)
        precondition(!previewNames.isEmpty && Set(previewNames).count == previewNames.count,
                     "Missing or duplicate imported preview references")
        let bundledNames = Set(try FileManager.default.contentsOfDirectory(atPath: previewRoot.path))
        precondition(bundledNames == Set(previewNames), "Bundled previews and catalog references differ")
        for card in document.cards {
            guard let name = card.preview else {
                precondition(ImportedPresetCatalog.previewURL(id: card.id) == nil)
                continue
            }
            precondition(name == card.id + ".jpg", "Preview must belong to its card")
            let previewURL = previewRoot.appendingPathComponent(name)
            precondition(ImportedPresetCatalog.previewURL(id: card.id) == previewURL)
            guard let imageSource = CGImageSourceCreateWithURL(previewURL as CFURL, nil),
                  CGImageSourceGetType(imageSource) as String? == "public.jpeg",
                  CGImageSourceGetCount(imageSource) == 1,
                  let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                fatalError("Missing or invalid bundled JPEG: \(name)")
            }
            precondition(max(image.width, image.height) == 320, "Imported preview long side must be 320")
        }
        print("PASS: \(previewNames.count) bundled Library JPEG previews, long side 320; empty cards and unknown references")

        let nativeRoot = Bundle.module.resourceURL!.appendingPathComponent("ScenePreviews")
        let nativeNames = Set(try FileManager.default.contentsOfDirectory(atPath: nativeRoot.path).filter { $0.hasSuffix(".jpg") })
        precondition(nativeNames.count == PromptPresetLibrary.nativeRecipes.count, "Native recipes and previews differ")
        // Every native preview must belong to a native recipe.
        precondition(nativeNames.isSubset(of: Set(PromptPresetLibrary.nativeRecipes.map { $0.id + ".jpg" })))
        // A caller can supply its private before-change baseline explicitly. The
        // portable suite never searches for a baseline file itself.
        if CommandLine.arguments.count > 4, !CommandLine.arguments[4].isEmpty {
            let baselineURL = URL(fileURLWithPath: CommandLine.arguments[4])
            let baseline = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: baselineURL))
            let prefix = "Sources/Typhoonminigen/Resources/ScenePreviews/"
            let nativeHashes = Dictionary(uniqueKeysWithValues: baseline.filter { $0.key.hasPrefix(prefix) }
                .map { (String($0.key.dropFirst(prefix.count)), $0.value) })
            precondition(Set(nativeHashes.keys) == nativeNames, "Native preview names differ from the explicit baseline")
            for (name, expectedHash) in nativeHashes {
                let bytes = try Data(contentsOf: nativeRoot.appendingPathComponent(name))
                let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                precondition(actualHash == expectedHash, "Native preview bytes changed")
            }
            print("PASS: native FLUX preview files match the explicit SHA256 baseline")
        }
        print("PASS: \(document.cards.count) Library catalog cards, \(nativeNames.count) native previews, \(sheetCards.count) native character cards; malformed data and recipe roundtrips")

        let visibility = LibraryVisibilityStore.shared
        // Retired catalog IDs remain harmless visibility records until restored;
        // they cannot strand custom cards or reintroduce a removed built-in.
        let retiredID = "import.synthetic.removed"
        precondition(ImportedPresetCatalog.card(id: retiredID) == nil)
        let retiredURL = Fixtures.scratch.appendingPathComponent("retired-visibility.json")
        try encoder.encode(LibraryVisibilityStore.State(recipes: [retiredID], studios: []))
            .write(to: retiredURL)
        let retiredVisibility = LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: retiredURL)
        precondition(retiredVisibility.hiddenRecipeIDs == [retiredID] && retiredVisibility.totalHiddenCount == 1)
        precondition(retiredVisibility.hideRecipe("custom.keep"))
        precondition(LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: retiredURL).hiddenRecipeIDs == [retiredID, "custom.keep"])
        precondition(retiredVisibility.restoreAll() && retiredVisibility.totalHiddenCount == 0)
        // An explicit private corpus can cover every historical reference without
        // embedding retired identifiers in source or discovering any user data.
        if CommandLine.arguments.count > 6, !CommandLine.arguments[6].isEmpty {
            struct PreviousReference: Decodable { let previousID: String; let canonicalID: String }
            let references = try decoder.decode([PreviousReference].self,
                from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[6])))
            precondition(!references.isEmpty)
            for reference in references {
                precondition(ImportedPresetCatalog.canonicalID(reference.previousID) == reference.previousID)
                precondition(ImportedPresetCatalog.card(id: reference.previousID) == nil)
                precondition(ImportedPresetCatalog.previewURL(id: reference.previousID) == nil)
            }
            let canonical = Set(references.map(\.canonicalID))
            let previous = Set(references.map(\.previousID))
            let untouched: Set<String> = ["custom.keep", "import.unknown.keep", "rcp.unknown.keep"]
            let retained = canonical.union(previous).union(untouched)
            let historicalURL = Fixtures.scratch.appendingPathComponent("historical-visibility.json")
            let historical = try JSONSerialization.data(withJSONObject: [
                "recipes": Array(previous.union(canonical).union(untouched)),
                "studios": ["custom.studio.keep"], "futureField": ["retain": true]
            ])
            try historical.write(to: historicalURL)
            let historicalStore = LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: historicalURL)
            precondition(historicalStore.hiddenRecipeIDs == retained)
            let afterRead = try Data(contentsOf: historicalURL)
            precondition(afterRead == historical, "Catalog read changed existing records")
            precondition(historicalStore.hideRecipe(references[0].previousID))
            let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: historicalURL)) as! [String: Any]
            precondition(Set(saved["recipes"] as! [String]) == retained)
            precondition(saved["futureField"] as? [String: Bool] == ["retain": true])
            precondition(historicalStore.hiddenStudioIDs == ["custom.studio.keep"])
            let reloaded = LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: historicalURL)
            precondition(reloaded.hiddenRecipeIDs == retained)
            precondition(reloaded.hideRecipe("custom.concurrent.keep"))
            precondition(historicalStore.hideRecipe("custom.stale-writer.keep"))
            let merged = LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: historicalURL)
            precondition(merged.hiddenRecipeIDs == retained.union(["custom.concurrent.keep", "custom.stale-writer.keep"]))
            let beforeFailure = try Data(contentsOf: historicalURL)
            enum SyntheticFailure: Error { case beforeWrite }
            let failing = LibraryVisibilityStore(defaults: Fixtures.defaults, fileURL: historicalURL, checkpoint: { stage in
                if stage == "before-index-write" { throw SyntheticFailure.beforeWrite }
            })
            precondition(!failing.hideRecipe("custom.rejected"))
            let afterFailure = try Data(contentsOf: historicalURL)
            precondition(afterFailure == beforeFailure)
            precondition(failing.hiddenRecipeIDs == merged.hiddenRecipeIDs)
            print("PASS: \(references.count) historical unknown lookups, simultaneous old/current hidden references, read preservation, restart, unrelated records, stale writer merge and failed transaction")
        }
        let first = document.cards[0].recipe
        visibility.hideRecipe(first.id)
        precondition(!LibraryCatalog.recipes(in: first.studio).contains { $0.id == first.id })
        precondition(LibraryVisibilityStore(defaults: Fixtures.defaults).hiddenRecipeIDs.contains(first.id))
        let custom = SceneRecipe(id: "custom.fixture", studio: first.studio, title: "Synthetic custom", subjectExample: "A blue cube", chipIDs: [], note: "Fixture", badge: .green, featured: false)
        CustomRecipeStore.shared.add(custom)
        visibility.hideEverything()
        precondition(visibility.hiddenRecipeIDs.count == totalRecipes)
        precondition(LibraryCatalog.studios().map(\.id) == [first.studio])
        precondition(LibraryCatalog.recipes(in: first.studio) == [custom])
        visibility.restoreAll()
        precondition(LibraryCatalog.studios().count == totalStudios)
        precondition(LibraryCatalog.recipes(in: first.studio).contains { $0.id == first.id })
        CustomRecipeStore.shared.remove(custom.id)
        let start = ContinuousClock.now
        for _ in 0..<100 { precondition(LibraryCatalog.studios().flatMap { LibraryCatalog.recipes(in: $0.id) }.count == totalRecipes) }
        print("PASS: isolated hide/restore/restart/custom preservation and 100 whole-library traversals: \(start.duration(to: .now))")

        // Export the actual production character builder's final prompts for the
        // exact native Qwen tokenizer check, which runs separately without weights.
        let prompts = document.cards.map { card in
            ["id": card.id, "prompt": card.characterSheet.map { CharacterSheetPrompt.build(subject: card.prompt, settings: CharacterSheetSettings(layout: $0)) } ?? card.prompt]
        }
        try JSONSerialization.data(withJSONObject: prompts, options: [.prettyPrinted,.sortedKeys]).write(to: Fixtures.output.appendingPathComponent("final-prompts.json"))

        if CommandLine.arguments.contains("--cpu-only") {
            print("PASS: CPU catalog, unknown references and persistence controls; UI snapshots not requested")
            return
        }

        NSApplication.shared.setActivationPolicy(.accessory)
        let vm = GenerateViewModel()
        for theme in [AppTheme.amber, .porcelain] {
            AppAppearance.shared.theme = theme
            for width in [680.0, 1100.0] {
                Fixtures.defaults.set("import.character-sheet", forKey: "librarySelectedStudio")
                try snapshot(LibraryView(vm: vm, goToGenerate: {}, preferences: Fixtures.defaults), name: "\(theme.rawValue)-sheets-\(Int(width))", size: CGSize(width: width,height:800))
                try snapshot(LibraryView(vm: vm, goToGenerate: {}, preferences: Fixtures.defaults, initialSearch:"cosmetics"), name: "\(theme.rawValue)-search-\(Int(width))", size: CGSize(width:width,height:650))
                try snapshot(LibraryView(vm: vm, goToGenerate: {}, preferences: Fixtures.defaults, initialAllSections:true), name:"\(theme.rawValue)-all-sections-\(Int(width))", size:CGSize(width:width,height:800))
            }
            try snapshot(LibraryView(vm: vm, goToGenerate: {}, preferences: Fixtures.defaults, initialSearch:"perfume"),
                         name:"\(theme.rawValue)-mixed-native-imported", size:CGSize(width:1100,height:800))
        }
        print("PASS: 14 production Library UI fixtures including mixed catalog cards; no app startup or model engine linked")
    }

    @MainActor static func snapshot<V: View>(_ view: V, name: String, size: CGSize) throws {
        let host = NSHostingView(rootView: view.frame(width:size.width,height:size.height).fxPageBackground().preferredColorScheme(AppAppearance.shared.theme.colorScheme))
        host.frame = CGRect(origin:.zero,size:size)
        let window = NSWindow(contentRect:host.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until:Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds) else { fatalError("No bitmap") }
        host.cacheDisplay(in:host.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:Fixtures.output.appendingPathComponent(name+".png"))
        window.contentView=nil
    }
}
