import Foundation

/// A model component the import flow can recognize and place. Target paths are the EXACT
/// directory names the engine resolves at load time — anything else is invisible to it.
enum ImportableComponent: String, Codable, CaseIterable, Sendable, Hashable {
    case transformer4B, transformer4BBF16, transformer9B, transformer4BBase, transformer9BBase, vae
    case qwen4B, qwen4B4bit, qwen8B, qwen8B4bit, qwenVLM35, qwenVLM358bit
    case qwenVLM3508B4bit, qwenVLM352B4bit, qwenVLM359B4bit, qwenVLM3827B4bit
    case sam21Tiny

    /// Canonical location under the app's Models root.
    var relPath: String {
        switch self {
        case .sam21Tiny: return ModelSegmentationCatalog.repo
        case .transformer4B: return "black-forest-labs/FLUX.2-klein-4B-klein4b-8bit"
        case .transformer4BBF16: return "black-forest-labs/FLUX.2-klein-4B-klein4b-bf16"
        case .transformer9B: return "black-forest-labs/FLUX.2-klein-9B-klein9b-bf16"
        case .transformer4BBase: return "black-forest-labs/FLUX.2-klein-base-4B-klein4b-base-bf16"
        case .transformer9BBase: return "black-forest-labs/FLUX.2-klein-base-9B-klein9b-base-bf16"
        case .vae:           return "black-forest-labs/FLUX.2-klein-4B-vae"
        case .qwen4B:        return "lmstudio-community/Qwen3-4B-MLX-8bit"
        case .qwen4B4bit:    return "lmstudio-community/Qwen3-4B-MLX-4bit"
        case .qwen8B:        return "lmstudio-community/Qwen3-8B-MLX-8bit"
        case .qwen8B4bit:    return "lmstudio-community/Qwen3-8B-MLX-4bit"
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            return VisionModelCatalog.option(for: self)!.repoID
        }
    }

    var displayName: String {
        switch self {
        case .sam21Tiny: return "SAM 2.1 Tiny · Core ML"
        case .transformer4B: return L10n.tr("Klein 4B transformer")
        case .transformer4BBF16: return L10n.tr("Klein 4B transformer (BF16)")
        case .transformer9B: return L10n.tr("Klein 9B transformer")
        case .transformer4BBase: return L10n.tr("Klein 4B Base transformer (LoRA training)")
        case .transformer9BBase: return L10n.tr("Klein 9B Base transformer (LoRA training)")
        case .vae:           return L10n.tr("Shared VAE")
        case .qwen4B:        return L10n.tr("Qwen3-4B text encoder")
        case .qwen4B4bit:    return L10n.tr("Qwen3 4B encoder (4-bit)")
        case .qwen8B:        return L10n.tr("Qwen3-8B text encoder")
        case .qwen8B4bit:    return L10n.tr("Qwen3 8B encoder (4-bit)")
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            return VisionModelCatalog.option(for: self)!.name
        }
    }
}

struct FoundComponent: Identifiable, Sendable {
    let component: ImportableComponent
    let sourceURL: URL
    let sizeBytes: Int64
    var manifest: [ExternalModelValidation.FileStamp]? = nil
    var id: String { component.rawValue + "|" + sourceURL.standardizedFileURL.path }
}

enum ModelImportError: LocalizedError {
    case insufficientDisk(needed: Int64, free: Int64)
    case brokenSourceLink(String)
    case directoryCycle
    case copyLimit

    var errorDescription: String? {
        switch self {
        case .insufficientDisk(let needed, let free):
            return L10n.tr("Not enough disk space to copy: needs \(ByteFormat.string(needed)), only \(ByteFormat.string(free)) available. Use Link instead, or free up space.")
        case .directoryCycle:
            return L10n.tr("The model folder contains a directory link cycle. Remove the cyclic link and try again.")
        case .copyLimit:
            return L10n.tr("The model folder exceeds safe copy limits. Choose a single model component folder and try again.")
        case .brokenSourceLink(let name):
            return L10n.tr("The source folder contains a broken link (\(name)) — its destination is missing. Fix or remove it and try again.")
        }
    }
}

/// Scans a user-picked folder of MLX weights and copies recognized components into the
/// chosen models folder. Identification is by file SIGNATURE (gate file + config keys +
/// weight layout), never by directory name, and mirrors the engine's verifyModel
/// completeness rules so an imported directory passes the engine's own check.
/// Pure FileManager work; safe off the main actor.
enum ModelImportService {

    /// Keeps every compatible source, including alternatives for the
    /// same architecture. Unsupported/incomplete model folders get an explanation.
    static func scanSources(folder: URL, externalStore: ExternalModelStore, adoptLegacy: Bool = true) -> (found: [FoundComponent], notes: [String]) {
        var found: [FoundComponent] = []
        var notes: [String] = []
        // Adopt legacy connections before scanning, including dangling links. Without
        // `adoptLegacy` the scan writes nothing: connecting what it found adopts them then
        // (the store's list does), so a search the user cancels leaves the registry as it was.
        if adoptLegacy { try? externalStore.adoptLegacyLinks() }
        var seen = Set<URL>()
        for dir in candidateDirs(in: folder).sorted(by: { $0.path < $1.path }) {
            if Task.isCancelled { break }
            let real = dir.resolvingSymlinksInPath()
            guard seen.insert(real).inserted else { continue }
            let names = (try? FileManager.default.contentsOfDirectory(atPath: real.path)) ?? []
            guard ModelSegmentationCatalog.isCandidate(real) || names.contains(where: { $0.hasSuffix(".safetensors") || $0.hasSuffix(".gguf") || $0 == "config.json" || $0 == "model_index.json" }) else { continue }
            guard let component = identify(real) else {
                let config = loadJSON(real.appendingPathComponent("config.json"))
                if config?["model_type"] as? String == "qwen3", config?["quantization"] == nil {
                    notes.append(L10n.tr("\(dir.lastPathComponent): full-precision Qwen source. Choose its converted MLX 4-bit or 8-bit folder for the text encoder."))
                } else {
                    notes.append(L10n.tr("\(dir.lastPathComponent): unsupported architecture, format or incomplete configuration. Klein needs its matching Qwen3 encoder; an arbitrary LLM or GGUF cannot replace it."))
                }
                continue
            }
            let manifest: [ExternalModelValidation.FileStamp]
            do { manifest = try ExternalModelValidation.manifest(at: real, component: component) }
            catch let error as ModelTensorCompatibility.Failure {
                notes.append(L10n.tr("\(dir.lastPathComponent): \(L10n.error(error))"))
                continue
            } catch {
                notes.append(L10n.tr("\(dir.lastPathComponent): incomplete or unreadable model files."))
                continue
            }
            found.append(FoundComponent(component: component, sourceURL: dir, sizeBytes: directorySize(dir), manifest: manifest))
        }
        if found.isEmpty && notes.isEmpty { notes.append(L10n.tr("No supported model files found. Choose the model folder or its parent folder.")) }
        return (found, notes)
    }

    /// Each item commits independently so a slow or refused source does not keep
    /// the registry locked across the rest of the folder.
    static func connectFound(_ found: [FoundComponent], store: ExternalModelStore,
                             preferences: ModelSetupStateStore, queue: ModelConnectionPins,
                             copyTo destination: ModelStorageLocation? = nil,
                             catalog: [ModelSourceDefinition] = ModelSourceCatalog.known) -> [String] {
        var problems: [String] = []
        func note(_ component: ImportableComponent, folder: URL, error: any Error) {
            if !Task.isCancelled {
                let title = component.displayName + " · " + folder.lastPathComponent
                problems.append(L10n.tr("Could not connect \(title). \(L10n.error(error))"))
            }
        }

        let original: [ExternalModelStore.Record]
        do { original = try store.artifacts() }
        catch { return [L10n.tr(L10n.errorMessage(error))] }

        var connected: [String: ExternalModelStore.Record] = [:]
        // A record whose model was found but that was not relocated in this run, for any reason
        // (a look-alike refused, its copy taken by a twin, copy mode), is not forgotten in it.
        var kept = Set<String>()
        for record in original where record.manifest != nil && record.pendingDeletion == nil {
            if Task.isCancelled { return problems }
            let sameModel = found.filter { item in
                item.component == record.component && item.manifest.map {
                    ExternalModelValidation.sameModel($0, record.manifest ?? [])
                } == true
            }
            if !sameModel.isEmpty { kept.insert(record.id) }
            // Copy mode copies; a found folder relocated for one record is never offered to another.
            let matches = destination == nil ? sameModel.filter { connected[$0.id] == nil } : []
            // Names can help order structurally identical copies. Only Locate can confirm a
            // match for a previously verified source; a look-alike it refuses passes to the next.
            let named = matches.filter { $0.sourceURL.lastPathComponent == record.source.lastPathComponent }
            var lastRefusal: FoundComponent?
            for item in named + matches.filter({ item in !named.contains { $0.id == item.id } }) {
                guard !Task.isCancelled, let manifest = item.manifest else { break }
                do {
                    if let moved = try store.reconnectMovedArtifact(record.id, component: item.component, to: item.sourceURL,
                                                                   manifest: manifest) {
                        connected[item.id] = moved
                        kept.remove(record.id)
                        lastRefusal = nil
                        break
                    }
                } catch ExternalModelError.changed {
                    lastRefusal = item
                } catch {
                    note(item.component, folder: item.sourceURL, error: error)
                    lastRefusal = nil
                    break
                }
            }
            if let lastRefusal { note(lastRefusal.component, folder: lastRefusal.sourceURL, error: ExternalModelError.changed) }
        }

        // A copy into a slot without a preferred source becomes preferred when it is
        // registered, so sources the catalog describes are copied first.
        let known = found.filter { matchesCatalog($0.manifest, component: $0.component, catalog: catalog) }
        for item in destination == nil ? found : known + found.filter({ item in !known.contains { $0.id == item.id } }) {
            if Task.isCancelled { return problems }
            if connected[item.id] != nil { continue }
            do {
                if let destination {
                    connected[item.id] = try copyArtifact(item, destination: destination, store: store)
                } else {
                    connected[item.id] = try store.connectFoundArtifact(item.component, at: item.sourceURL)
                }
            } catch { note(item.component, folder: item.sourceURL, error: error) }
        }

        let all: [ExternalModelStore.Record]
        do { all = try store.artifacts() }
        catch { return problems + [L10n.tr(L10n.errorMessage(error))] }
        for component in ImportableComponent.allCases {
            if Task.isCancelled { break }
            let records = all.filter { $0.component == component && $0.pendingDeletion == nil }
            guard !all.contains(where: { $0.component == component && $0.isPreferred && $0.pendingDeletion != nil }) else { continue }
            let preferred = records.first(where: \.isPreferred)
            var failure: (any Error)?
            if let preferred {
                do { _ = try store.resolveArtifact(preferred.id); continue } catch { failure = error }
            }
            // Only the folder the user just showed fills a slot: sources relocated or connected
            // in this run, including connections it already had inside that folder.
            var seen = Set<String>()
            let available = found.compactMap { connected[$0.id] }.filter {
                $0.component == component && seen.insert($0.id).inserted && !Task.isCancelled
                    && (try? store.resolveArtifact($0.id)) != nil
            }
            guard let first = available.first else {
                // A broken slot that a connection elsewhere could fill is left to the user, and named.
                if let preferred, let failure, !Task.isCancelled, records.contains(where: {
                    $0.id != preferred.id && (try? store.resolveArtifact($0.id)) != nil
                }) {
                    note(component, folder: preferred.source, error: store.connectionProblem(preferred, error: failure))
                }
                continue
            }
            // Ranking reads no model file: a recorded catalog match first, then a source the
            // catalog describes by what its manifest already holds, then the first in order.
            let best = available.first { $0.provenance != nil }
                ?? available.first { $0.verifiedFiles == nil && matchesCatalog($0.manifest, component: component, catalog: catalog) }
                ?? first
            do { _ = try store.repairModelPreference(best.id, keeping: kept, preferences: preferences, queue: queue) }
            catch { note(component, folder: best.source, error: error) }
        }
        return problems
    }

    /// A catalog source with the same file names and sizes, whose SHA-256 digests equal the
    /// manifest's for every file the manifest digests in full (all but the safetensors,
    /// whose manifest digest covers only the header). No weight is read; Verify confirms.
    private static func matchesCatalog(_ manifest: [ExternalModelValidation.FileStamp]?, component: ImportableComponent,
                                       catalog: [ModelSourceDefinition]) -> Bool {
        guard let manifest else { return false }
        return catalog.contains { entry in
            entry.component == component && entry.files.count == manifest.count && entry.files.allSatisfy { file in
                manifest.contains { stamp in
                    stamp.name == file.name && stamp.size == file.size
                        && (file.name.hasSuffix(".safetensors") || file.algorithm != "sha256" || stamp.digest == file.digest)
                }
            }
        }
    }

    /// Copy to a new, unique owned directory, materializing HF blob links. Never replace
    /// an existing source or canonical slot. Registration happens only after validation.
    static func copyArtifact(_ found: FoundComponent, destination: ModelStorageLocation, store: ExternalModelStore) throws -> ExternalModelStore.Record {
        let root = try destination.resolve()
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let name = found.component.rawValue + "-" + UUID().uuidString
        let target = root.appendingPathComponent("Typhoon Models").appendingPathComponent(name)
        let stage = root.appendingPathComponent(".typhoon-imports").appendingPathComponent(name)
        let original = found.sourceURL.resolvingSymlinksInPath()
        guard !ExternalModelStore.contains(original, stage.resolvingSymlinksInPath()),
              !ExternalModelStore.contains(original, target.resolvingSymlinksInPath()),
              ExternalModelStore.contains(root, target.resolvingSymlinksInPath()),
              ExternalModelStore.contains(root, stage.resolvingSymlinksInPath()) else { throw ExternalModelError.unsafeSource }
        let free = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        if let free, free < found.sizeBytes { throw ModelImportError.insufficientDisk(needed: found.sizeBytes, free: free) }
        do {
            let stageParent = stage.deletingLastPathComponent()
            if !fm.fileExists(atPath: stageParent.path) { try fm.createDirectory(at: stageParent, withIntermediateDirectories: false) }
            try deepCopy(from: found.sourceURL.resolvingSymlinksInPath(), to: stage)
            _ = try ExternalModelValidation.manifest(at: stage, component: found.component)
            guard try destination.resolve() == root else { throw ExternalModelError.unavailable }
            let parent = target.deletingLastPathComponent()
            if !fm.fileExists(atPath: parent.path) { try fm.createDirectory(at: parent, withIntermediateDirectories: false) }
            return try store.registerCopiedArtifact(found.component, staging: stage, destination: target)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    /// copyItem replicates symlinks verbatim — an HF-cache source full of blob links would
    /// land as links into the user's cache. Walk the tree and materialize real contents.
    private struct CopyTraversal {
        var visitedDirectories: Set<URL> = []
        var entries = 0
        var bytes: Int64 = 0
    }
    private static func deepCopy(from source: URL, to target: URL) throws {
        var traversal = CopyTraversal()
        try deepCopy(from: source, to: target, depth: 0, traversal: &traversal)
    }
    private static func deepCopy(from source: URL, to target: URL, depth: Int,
                                 traversal: inout CopyTraversal) throws {
        try Task.checkCancellation()
        guard depth <= 64 else { throw ModelImportError.copyLimit }
        let canonical = source.resolvingSymlinksInPath().standardizedFileURL
        guard traversal.visitedDirectories.insert(canonical).inserted else {
            throw ModelImportError.directoryCycle
        }
        // Only ancestors indicate a cycle. Independent aliases are safe to materialize
        // again, but still consume the shared entry/byte budget.
        defer { traversal.visitedDirectories.remove(canonical) }
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: false)
        let entries = try fm.contentsOfDirectory(at: canonical,
            includingPropertiesForKeys: [.isSymbolicLinkKey])
        for entry in entries {
            try Task.checkCancellation()
            traversal.entries += 1
            guard traversal.entries <= 100_000 else { throw ModelImportError.copyLimit }
            let src = entry.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: src.path) else {
                throw ModelImportError.brokenSourceLink(entry.lastPathComponent)
            }
            let dst = target.appendingPathComponent(entry.lastPathComponent)
            let values = try src.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            if values.isDirectory == true {
                try deepCopy(from: src, to: dst, depth: depth + 1, traversal: &traversal)
            } else {
                guard values.isRegularFile == true, let size = values.fileSize, size >= 0 else {
                    throw ExternalModelError.unsafeSource
                }
                let sum = traversal.bytes.addingReportingOverflow(Int64(size))
                guard !sum.overflow, sum.partialValue <= 128 * 1024 * 1024 * 1024 else {
                    throw ModelImportError.copyLimit
                }
                traversal.bytes = sum.partialValue
                // Materialize file symlinks used by Hugging Face snapshot/blob layouts.
                try fm.copyItem(at: src, to: dst)
            }
        }
    }

    // MARK: Identification

    private static func candidateDirs(in root: URL) -> [URL] {
        var dirs = [root]
        let children = subdirectories(of: root)
        dirs += children
        for child in children {
            if Task.isCancelled { break }
            dirs += subdirectories(of: child)
        }
        return dirs
    }

    private static func subdirectories(of url: URL) -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        // fileExists(isDirectory:) traverses symlinks — a linked model dir still qualifies.
        return items.filter {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: $0.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    static func identify(_ dir: URL) -> ImportableComponent? {
        if ModelSegmentationCatalog.isCandidate(dir) { return .sam21Tiny }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.resolvingSymlinksInPath().path) else { return nil }
        let files = Set(names)

        if files.contains("model.safetensors.index.json"),
           loadJSON(dir.appendingPathComponent("model.safetensors.index.json")) == nil { return nil }
        if files.contains("model_index.json") {
            guard loadJSON(dir.appendingPathComponent("model_index.json")) != nil else { return nil }
            // BFL single-file releases: keep 4B BF16 in its own slot, not the int8 slot.
            let weights = names.filter { $0.hasPrefix("flux-2-klein") && $0.hasSuffix(".safetensors") }
            guard weights.count == 1 else { return nil }
            switch weights[0].lowercased() {
            case "flux-2-klein-4b.safetensors": return .transformer4BBF16
            case "flux-2-klein-9b.safetensors": return .transformer9B
            case "flux-2-klein-base-4b.safetensors": return .transformer4BBase
            case "flux-2-klein-base-9b.safetensors": return .transformer9BBase
            default: return nil
            }
        }
        guard files.contains("config.json") else { return nil }
        guard let config = loadJSON(dir.appendingPathComponent("config.json")) else { return nil }

        if files.contains("diffusion_pytorch_model.safetensors") {
            switch config["_class_name"] as? String {
            case "AutoencoderKLFlux2": return .vae
            case "Flux2Transformer2DModel":
                // Reject known wrong architectures; source support is the existing Klein 4B slot.
                guard config["num_layers"] as? Int == 5,
                      config["num_single_layers"] as? Int == 20,
                      config["num_attention_heads"] as? Int == 24,
                      config["attention_head_dim"] as? Int == 128 else { return nil }
                return .transformer4B
            default:
                // No class key — split by weight size (VAE ≈ 168 MB, 4B transformer ≈ 3.9 GB).
                let size = fileSize(dir.appendingPathComponent("diffusion_pytorch_model.safetensors"))
                // Size alone cannot identify a transformer architecture.
                if size > 0 && size < 500_000_000 { return .vae }
                return nil
            }
        }

        // Qwen family — the engine needs the tokenizer set at encode time, so an
        // incomplete dir must not be importable.
        guard files.contains("tokenizer.json"), files.contains("tokenizer_config.json"),
              hasCompleteWeights(names: names, files: files) else { return nil }
        let modelType = (config["model_type"] as? String) ?? ""
        let arch = ((config["architectures"] as? [String]) ?? []).joined()
        // The engine dirs are all quantized MLX builds — a config without a quantization
        // dict is a full-precision export and would not match any slot.
        let bits = (config["quantization"] as? [String: Any])?["bits"] as? Int
        if modelType == "qwen3_5" || arch.contains("Qwen3_5") {
            // A VLM is never an interchangeable FLUX text encoder. Identify only
            // the exact dense text + vision architectures the current loader supports.
            return VisionModelCatalog.all.first {
                (try? ModelTensorCompatibility.validateVisionConfiguration(config, component: $0.component)) != nil
            }?.component
        }
        guard modelType == "qwen3", config["num_hidden_layers"] as? Int == 36,
              config["num_attention_heads"] as? Int == 32,
              config["num_key_value_heads"] as? Int == 8,
              config["head_dim"] as? Int == 128,
              config["vocab_size"] as? Int == 151936 else { return nil }
        let is8B: Bool
        switch config["hidden_size"] as? Int {
        case 2560: is8B = false
        case 4096: is8B = true
        default: return nil
        }
        guard config["intermediate_size"] as? Int == (is8B ? 12288 : 9728) else { return nil }
        if is8B {
            switch bits {
            case 8: return .qwen8B
            case 4: return .qwen8B4bit
            default: return nil
            }
        }
        switch bits {
        case 8: return .qwen4B
        case 4: return .qwen4B4bit
        default: return nil
        }
    }

    /// Mirrors the engine's verifyModel: single model.safetensors, or a COMPLETE
    /// model-NNNNN-of-MMMMM shard series plus its index.
    private static func hasCompleteWeights(names: [String], files: Set<String>) -> Bool {
        if files.contains("model.safetensors") { return true }
        guard files.contains("model.safetensors.index.json") else { return false }
        var total = 0
        var found = Set<Int>()
        for n in names {
            guard n.hasPrefix("model-"), n.hasSuffix(".safetensors") else { continue }
            let stem = n.dropFirst("model-".count).dropLast(".safetensors".count)
            let parts = stem.split(separator: "-")
            guard parts.count == 3, parts[1] == "of",
                  let idx = Int(parts[0]), let tot = Int(parts[2]) else { continue }
            if total == 0 { total = tot }
            guard tot == total else { return false }
            found.insert(idx)
        }
        return total > 0 && (1...total).allSatisfy(found.contains)
    }

    static let maximumJSONBytes = 4 * 1024 * 1024
    private static func loadJSON(_ url: URL) -> [String: Any]? {
        let canonical = url.resolvingSymlinksInPath()
        guard (try? canonical.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: canonical) else { return nil }
        defer { try? handle.close() }
        // Bound the read itself, not merely a pre-read stat (the file can grow).
        guard let size = try? handle.seekToEnd(), size > 0, size <= maximumJSONBytes,
              (try? handle.seek(toOffset: 0)) != nil,
              let data = try? handle.read(upToCount: maximumJSONBytes + 1),
              data.count == size else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        // Resolve first — an enumerator rooted at a symlink yields zero items.
        if let en = fm.enumerator(at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in en {
                if Task.isCancelled { break }
                total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return total
    }
}
