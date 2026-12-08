import Foundation
import ImageIO

enum MigrationValidation {
    /// Rebind only path-valued schema fields. Prompts, captions, unknown text and all binary
    /// artifacts remain intact. External model bookmarks keep pointing to their originals.
    static func prepare(_ stage: URL, source: URL, destination: URL) throws -> [String] {
        let fm = FileManager.default
        var warnings: [String] = []
        var unavailableDatasets = Set<String>()
        func materialize(_ relative: String) throws {
            let original = source.appendingPathComponent(relative)
            let target = stage.appendingPathComponent(relative)
            guard (try? fm.attributesOfItem(atPath: original.path)) != nil else { return }
            var visited = Set<String>()
            var files = 0
            func copyTree(_ from: URL, _ to: URL) throws {
                files += 1
                guard files <= 100_000 else { throw DataMigration.Failure.invalidTree }
                let resolved = from.resolvingSymlinksInPath()
                guard fm.fileExists(atPath: resolved.path) else {
                    warnings.append("Unavailable legacy dataset link: " + relative + "/" + from.lastPathComponent)
                    unavailableDatasets.insert(relative)
                    return
                }
                let attrs = try fm.attributesOfItem(atPath: resolved.path)
                if attrs[.type] as? FileAttributeType == .typeDirectory {
                    guard visited.insert(resolved.path).inserted, visited.count <= 64 else { throw DataMigration.Failure.invalidTree }
                    defer { visited.remove(resolved.path) }
                    if (try? fm.attributesOfItem(atPath: to.path)[.type]) as? FileAttributeType == .typeSymbolicLink { try fm.removeItem(at: to) }
                    try fm.createDirectory(at: to, withIntermediateDirectories: true)
                    for child in try fm.contentsOfDirectory(at: resolved, includingPropertiesForKeys: nil) {
                        guard StoredPath.isComponent(child.lastPathComponent) else { throw DataMigration.Failure.invalidTree }
                        try copyTree(child, to.appendingPathComponent(child.lastPathComponent))
                    }
                } else {
                    guard attrs[.type] as? FileAttributeType == .typeRegular else { throw DataMigration.Failure.invalidTree }
                    let kind = (try? fm.attributesOfItem(atPath: to.path)[.type]) as? FileAttributeType
                    if kind != .typeSymbolicLink, kind == .typeRegular { return }
                    let digest = try FileDigest.sha256(resolved)
                    if kind != nil { try fm.removeItem(at: to) }
                    try fm.copyItem(at: resolved, to: to)
                    guard try FileDigest.sha256(to) == digest, try FileDigest.sha256(resolved) == digest else { throw DataMigration.Failure.changedSource }
                }
            }
            try copyTree(original, target)
        }
        // An older binary must settle its own pending transactions before its snapshot is
        // upgraded. Their journals can describe paths/semantics from an earlier schema.
        if let iterator = fm.enumerator(at: stage, includingPropertiesForKeys: nil) {
            for case let url as URL in iterator {
                let name = url.lastPathComponent
                if name == ".storage-transaction.json" || name.hasSuffix(".transaction") || name.hasPrefix(".publication-") {
                    throw DataMigration.Failure.conflict
                }
                if name == ".gallery-transactions", !(try fm.contentsOfDirectory(atPath: url.path)).isEmpty {
                    throw DataMigration.Failure.conflict
                }
            }
        }
        let pathKeys: Set<String> = ["path", "source", "url", "protectedPaths", "referenceImagePath", "referenceImagePaths", "transformerPath", "textEncoderPath", "vaePath", "datasetPath", "outputPath"]
        func translate(_ value: Any, key: String, changed: inout Bool) -> Any {
            if let dict = value as? [String: Any] {
                var output = dict
                for (field, value) in dict { output[field] = translate(value, key: field, changed: &changed) }
                if let old = dict["source"] as? String, let new = output["source"] as? String, old != new {
                    output.removeValue(forKey: "bookmark"); output.removeValue(forKey: "volumeID"); output.removeValue(forKey: "volumeRelativePath")
                }
                if let old = dict["url"] as? String, let new = output["url"] as? String, old != new {
                    output.removeValue(forKey: "bookmark"); output.removeValue(forKey: "volumeID"); output.removeValue(forKey: "relativePath")
                }
                return output
            }
            if let values = value as? [Any] { return values.map { translate($0, key: key, changed: &changed) } }
            if pathKeys.contains(key), let text = value as? String {
                if text.hasPrefix(source.path + "/") { changed = true; return destination.path + text.dropFirst(source.path.count) }
                if let url = URL(string: text), url.isFileURL, url.path.hasPrefix(source.path + "/") {
                    changed = true
                    return destination.appendingPathComponent(String(url.path.dropFirst(source.path.count + 1))).absoluteString
                }
            }
            return value
        }
        if let iterator = fm.enumerator(at: stage, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]) {
            for case let url as URL in iterator {
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true, url.pathExtension == "json",
                      (values.fileSize ?? 0) <= 64 * 1024 * 1024,
                      let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: url), options: .fragmentsAllowed) else { continue }
                var changed = false
                let result = translate(object, key: "", changed: &changed)
                if changed { try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .fragmentsAllowed]).write(to: url, options: .atomic) }
            }
        }
        func read<T: Decodable>(_ name: String, as: T.Type) throws -> T? {
            let url = try StoredPath.relative(name, in: stage)
            return fm.fileExists(atPath: url.path) ? try JSONDecoder().decode(T.self, from: Data(contentsOf: url)) : nil
        }
        func unique(_ ids: [String]) throws { guard Set(ids).count == ids.count else { throw DataMigration.Failure.invalidTree } }
        if let gallery = try read("generations.json", as: [Generation].self) {
            try unique(gallery.map { $0.id.uuidString }); try unique(gallery.map(\.imageFileName))
            for record in gallery {
                let url = try StoredPath.child(record.imageFileName, in: stage.appendingPathComponent("Images"))
                if !fm.fileExists(atPath: url.path) { warnings.append("Missing gallery image: " + record.imageFileName) }
                else if let image = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(image) > 0,
                        CGImageSourceCreateImageAtIndex(image, 0, nil) != nil {} else { throw DataMigration.Failure.invalidTree }
            }
        }
        if let workshops = try read("Training/workshops.json", as: [Workshop].self) {
            try unique(workshops.map { $0.id.uuidString })
            for workshop in workshops {
                let imageDirectory = "Training/Workshops/" + workshop.id.uuidString + "/images"
                try materialize(imageDirectory)
                try unique(workshop.images.map { $0.id.uuidString })
                for image in workshop.images {
                    guard StoredPath.isComponent(image.fileName) else { throw DataMigration.Failure.invalidTree }
                    if unavailableDatasets.contains(imageDirectory) { continue }
                    let path = imageDirectory + "/" + image.fileName
                    let url = try StoredPath.relative(path, in: stage)
                    if !fm.fileExists(atPath: url.path) { warnings.append("Missing workshop image: " + path) }
                }
            }
        }
        if let runs = try read("Training/runs.json", as: [TrainingRun].self) {
            try unique(runs.map { $0.id.uuidString })
            for run in runs {
                try materialize("Training/Runs/" + run.id.uuidString + "/dataset")
                if run.imageCount > 0, !fm.fileExists(atPath: stage.appendingPathComponent("Training/Runs/" + run.id.uuidString + "/dataset").path) {
                    warnings.append("Missing frozen dataset: " + run.id.uuidString)
                }
                let directory = try StoredPath.relative("Training/Runs/" + run.id.uuidString, in: stage)
                if !fm.fileExists(atPath: directory.path) { warnings.append("Missing run output: " + run.id.uuidString) }
                for checkpoint in run.runtime.checkpoints {
                    guard checkpoint.step >= 0, checkpoint.dirName == "checkpoint_" + String(format: "%06d", checkpoint.step) else { throw DataMigration.Failure.invalidTree }
                    for image in checkpoint.validationImageNames { _ = try StoredPath.relative(image, in: directory) }
                }
            }
        }
        if let recipes = try read("custom-recipes.json", as: [SceneRecipe].self) { try unique(recipes.map(\.id)); guard recipes.allSatisfy({ StoredPath.isComponent($0.id) }) else { throw DataMigration.Failure.invalidTree } }
        if let studios = try read("custom-studios.json", as: [CustomStudio].self) { try unique(studios.map(\.id)) }
        if let presets = try read("custom-presets.json", as: [CustomPreset].self) { try unique(presets.map(\.id)) }
        try ExternalModelStore.validateCatalog(at: stage.appendingPathComponent("external-models.json"))
        let setup = stage.appendingPathComponent("model-setup.json")
        if fm.fileExists(atPath: setup.path) { _ = try ModelSetupStateStore(url: setup).read() }
        let cards = stage.appendingPathComponent("LoRAs/.cards")
        if fm.fileExists(atPath: cards.path) {
            for folder in try fm.contentsOfDirectory(at: cards, includingPropertiesForKeys: nil) {
                let file = folder.appendingPathComponent("card.json")
                guard !fm.fileExists(atPath: file.path) || ModelCardStore.load(forLibraryFile: folder.lastPathComponent, root: cards) != nil else { throw DataMigration.Failure.invalidTree }
            }
        }
        return warnings
    }
}
