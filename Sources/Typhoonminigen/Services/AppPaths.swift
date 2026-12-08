import Foundation

/// Single source of truth for every on-disk location the app uses.
///
/// Storage layout:
/// ```
/// ~/Library/Application Support/Typhoonminigen3/
///   ├─ Models/           ← engine model cache (shared with the flux2 CLI)
///   ├─ Images/           ← generated PNGs
///   ├─ LoRAs/            ← *.safetensors adapters
///   ├─ Training/         ← LoRA-training data
///   │    ├─ Workshops/<id>/images/   ← imported dataset images
///   │    ├─ Runs/<id>/                ← per-run output (checkpoints, validation, adapter)
///   │    ├─ workshops.json            ← workshops index
///   │    └─ runs.json                 ← runs index
///   └─ generations.json  ← gallery index
/// ~/Library/Caches/Typhoonminigen3/
///   └─ thumbnails/       ← gallery thumbnails (safe to clear; never touches Models)
/// ~/Library/Logs/Typhoonminigen3/
///   └─ typhoonminigen.log   ← rotating app log
/// ```
enum AppPaths {
    static let appName = "Typhoonminigen3"
    static var legacySupport: URL { library.appendingPathComponent("Application Support/Typhoonminigen", isDirectory: true) }
    static let preferencesDomains = ["com.personal.typhoonminigen.storage3", "com.personal.typhoonminigen"]

    private static var library: URL {
        return AppRuntime.library
    }

    // MARK: Application Support

    static var appSupport: URL {
        library.appendingPathComponent("Application Support/\(appName)", isDirectory: true)
    }

    /// Engine model cache. MUST match what we pass to the engine's
    /// `ModelRegistry.customModelsDirectory` so the app reuses downloaded weights.
    static var models: URL { appSupport.appendingPathComponent("Models", isDirectory: true) }

    static var images: URL { appSupport.appendingPathComponent("Images", isDirectory: true) }
    /// Lossless, content-addressed inputs owned by saved Gallery recipes and Library cards.
    static var managedReferences: URL { appSupport.appendingPathComponent("References", isDirectory: true) }
    static var loras: URL { appSupport.appendingPathComponent("LoRAs", isDirectory: true) }
    /// Per-adapter model cards (`LoRAs/.cards/<fileName>/` — card.json + validation snapshots),
    /// written at publish time. Dot-prefixed so `LoRAStore.discover()` never sees it.
    static var loraCards: URL { loras.appendingPathComponent(".cards", isDirectory: true) }

    static var generationsIndex: URL { appSupport.appendingPathComponent("generations.json") }

    /// The user's own Library cards (Codable `SceneRecipe`s). Built-in cards stay in code.
    static var customRecipesIndex: URL { appSupport.appendingPathComponent("custom-recipes.json") }
    /// The user's own Library sections/studios.
    static var customStudiosIndex: URL { appSupport.appendingPathComponent("custom-studios.json") }
    /// Writable preview thumbnails for the user's own cards. Built-in previews ship read-only in
    /// `Bundle.module/ScenePreviews`, so custom cards keep their sidecar jpgs here instead.
    static var customRecipePreviews: URL { appSupport.appendingPathComponent("CustomRecipePreviews", isDirectory: true) }
    static func customRecipePreview(for id: String) -> URL { StoredPath.displayURL(for: "\(id).jpg", in: customRecipePreviews) }

    // MARK: LoRA Training

    static var training: URL { appSupport.appendingPathComponent("Training", isDirectory: true) }
    /// Per-workshop imported image sets (`Training/Workshops/<id>/images/`).
    static var trainingWorkshopsDir: URL { training.appendingPathComponent("Workshops", isDirectory: true) }
    /// Per-run engine output (`Training/Runs/<id>/` — checkpoints, validation images, adapter).
    static var trainingRunsDir: URL { training.appendingPathComponent("Runs", isDirectory: true) }

    // MARK: Caches

    static var caches: URL {
        library.appendingPathComponent("Caches/\(appName)", isDirectory: true)
    }
    static var legacyCaches: URL { library.appendingPathComponent("Caches/Typhoonminigen", isDirectory: true) }
    static var maintenanceCacheRoots: [URL] {
        [caches, legacyCaches] + preferencesDomains.map {
            library.appendingPathComponent("Caches/\($0)", isDirectory: true)
        }
    }
    static var maintenanceHTTPRoots: [URL] {
        preferencesDomains.map { library.appendingPathComponent("HTTPStorages/\($0)", isDirectory: true) }
    }
    static var thumbnails: URL { caches.appendingPathComponent("thumbnails", isDirectory: true) }

    // MARK: Logs

    static var logs: URL {
        library.appendingPathComponent("Logs/\(appName)", isDirectory: true)
    }
    static var logFile: URL { logs.appendingPathComponent("typhoonminigen.log") }
    static var legacyLogs: URL { library.appendingPathComponent("Logs/Typhoonminigen", isDirectory: true) }
    static var legacyLogFile: URL { legacyLogs.appendingPathComponent("typhoonminigen.log") }

    // MARK: Bootstrap

    /// Creates all directories. Call once at launch before any storage use.
    static func bootstrap() {
        let folders = [appSupport, models, managedReferences, loras, loraCards, customRecipePreviews,
                       training, trainingWorkshopsDir, trainingRunsDir, caches, thumbnails, logs]
        for dir in folders + (DataMigration.hasLinkedImages(in: appSupport) ? [] : [images]) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var failures = 0
        for var dir in [appSupport, caches] {
            do {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try dir.setResourceValues(values)
            } catch { failures += 1 }
        }
        if failures > 0 { AppLog.warn("App data backup exclusion failed") }
    }
}
