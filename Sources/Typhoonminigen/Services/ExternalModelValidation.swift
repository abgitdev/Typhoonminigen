import Foundation
import CryptoKit

/// Small manifest: reads JSON and safetensors headers, never maps multi-GB tensor payloads.
/// Sizes and header hashes detect truncation/layout changes; this is not a full weight checksum.
enum ExternalModelValidation {
    struct FileStamp: Codable, Equatable, Sendable {
        let name: String
        let size: UInt64
        let digest: String
    }

    // The converter's report is not consumed by the model or tokenizer. Older
    // registries included it; compare without it but retain the saved manifest
    // so queued artifact references keep their original identity.
    static func sameModel(_ lhs: [FileStamp], _ rhs: [FileStamp]) -> Bool {
        lhs.filter { $0.name != "conversion.json" } == rhs.filter { $0.name != "conversion.json" }
    }

    struct Inspection {
        let manifest: [FileStamp]
        let compatibility: ModelTensorCompatibility.Report
    }

    static func manifest(at directory: URL, component: ImportableComponent) throws -> [FileStamp] {
        try inspect(at: directory, component: component).manifest
    }

    /// The source check behind every tier/quality change, model selection and queued render.
    /// Re-reading every safetensors header and hashing every JSON (an 11 MB tokenizer, over a
    /// network share) each time froze the UI, so a manifest is reused while every entry of the
    /// folder keeps its device, inode, size, modification and status-change time. A write,
    /// replacement, rename or relink changes one of those (the status-change time cannot be
    /// set back), so a reused manifest equals what a fresh read would return.
    /// Memory holds only digests of the folder path and of the entries' stat identity, plus
    /// the manifest itself; Clear cache, disconnecting and relocating a source evict it.
    static func cachedManifest(at directory: URL, component: ImportableComponent) throws -> [FileStamp] {
        guard component != .sam21Tiny, let before = fingerprint(of: directory) else {
            return try manifest(at: directory, component: component)
        }
        let key = folderKey(directory), part = "\(component)"
        cacheLock.lock()
        let hit = cache[key]?[part]
        cacheLock.unlock()
        if let hit, hit.fingerprint == before { return hit.manifest }
        let fresh = try manifest(at: directory, component: component)
        if fingerprint(of: directory) == before {   // unchanged while it was read
            cacheLock.lock()
            cache[key, default: [:]][part] = (before, fresh)
            cacheLock.unlock()
        }
        return fresh
    }

    /// Drop cached manifests of these folders, or of every folder when nil.
    static func evictCachedManifests(at directories: [URL]? = nil) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        guard let directories else { cache.removeAll(); return }
        for directory in directories { cache[folderKey(directory)] = nil }
    }
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: [String: (fingerprint: String, manifest: [FileStamp])]] = [:]

    private static func folderKey(_ directory: URL) -> String { digest(Data(directory.standardizedFileURL.path.utf8)) }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Digest of the stat (following HF snapshot links) of every directory entry; nil when unreadable.
    private static func fingerprint(of directory: URL) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        let entries = names.sorted().map { name -> String in
            var info = stat()
            guard stat(directory.appendingPathComponent(name).path, &info) == 0 else { return name + "|missing" }
            return [name, "\(info.st_dev)", "\(info.st_ino)", "\(info.st_size)",
                    "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)",
                    "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"].joined(separator: "|")
        }
        return digest(Data(entries.joined(separator: "\n").utf8))
    }

    static func inspect(at directory: URL, component: ImportableComponent,
                        ignoringFinderMetadata: Set<String> = []) throws -> Inspection {
        if component == .sam21Tiny { return try ModelSegmentationCatalog.inspect(at: directory) }
        let fm = FileManager.default
        // The pinned VAE loader prefers any existing child named "vae" over
        // the selected directory. Refuse that ambiguous root so validated and
        // loaded tensors are always the same files; scanning can offer the child.
        if component == .vae, fm.fileExists(atPath: directory.appendingPathComponent("vae").path) {
            throw ModelTensorCompatibility.Failure(detail: "nested vae source; choose its exact weights folder")
        }
        let names = try fm.contentsOfDirectory(atPath: directory.path).filter { !ignoringFinderMetadata.contains($0) }
        var required: Set<String>
        var weightMap: [String: String]?
        var tensors: [String: ModelTensorCompatibility.Tensor] = [:]
        var tensorFiles: [String: String] = [:]
        switch component {
        case .sam21Tiny: throw ExternalModelError.incomplete // handled above
        case .transformer4B, .vae:
            required = ["config.json", "diffusion_pytorch_model.safetensors"]
        case .transformer9B, .transformer4BBF16, .transformer4BBase, .transformer9BBase:
            let weights = names.filter { $0.hasPrefix("flux-2-klein") && $0.hasSuffix(".safetensors") }
            guard weights.count == 1 else { throw ExternalModelError.incomplete }
            required = ["model_index.json", weights[0]]
        case .qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit, .qwenVLM35, .qwenVLM358bit,
             .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            required = ["config.json", "tokenizer.json", "tokenizer_config.json"]
            if names.contains("model.safetensors.index.json") {
                let index = try json(directory.appendingPathComponent("model.safetensors.index.json"))
                guard let map = index["weight_map"] as? [String: String], !map.isEmpty,
                      map.values.allSatisfy({ safeName($0) && $0.hasSuffix(".safetensors") }) else {
                    throw ExternalModelError.incomplete
                }
                weightMap = map
                required.formUnion(map.values)
                required.insert("model.safetensors.index.json")
            } else {
                required.insert("model.safetensors")
            }
        }
        // Every current loader reads all safetensors in its directory. An unindexed
        // extra shard must not override a validated tensor after preflight.
        guard Set(names.filter { $0.hasSuffix(".safetensors") }) == required.filter({ $0.hasSuffix(".safetensors") }) else {
            throw ModelTensorCompatibility.Failure(detail: "unexpected weight files")
        }
        // Include ancillary tokenizer/config files too, so a relink cannot quietly change them.
        required.formUnion(names.filter { $0 != "conversion.json" && ($0.hasSuffix(".json") || $0.hasSuffix(".jinja") || $0 == "tokenizer.model") })
        let stamps = try required.sorted().map { name in
            guard safeName(name) else { throw ExternalModelError.incomplete }
            let url = directory.appendingPathComponent(name)
            let handle = try RegularFileReader.open(url).handle
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size > 0 else { throw ExternalModelError.incomplete }
            try handle.seek(toOffset: 0)
            let data: Data
            if name.hasSuffix(".safetensors") {
                guard let prefix = try handle.read(upToCount: 8), prefix.count == 8 else { throw ExternalModelError.incomplete }
                let count = prefix.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
                guard count > 0, count <= 64 * 1024 * 1024, size >= 8 + count,
                      let header = try handle.read(upToCount: Int(count)), header.count == count,
                      let dict = try JSONSerialization.jsonObject(with: header) as? [String: Any] else {
                    throw ExternalModelError.incomplete
                }
                try rejectDuplicateJSONKeys(header)
                // Cmlx converts safetensors metadata values to std::string;
                // non-string values throw even when all weight tensors match.
                if let metadata = dict["__metadata__"], !(metadata is [String: String]) {
                    throw ModelTensorCompatibility.Failure(detail: "safetensors metadata must contain strings")
                }
                let payload = size - 8 - count
                var ranges: [(UInt64, UInt64)] = []
                let widths: [String: UInt64] = ["BOOL": 1, "U8": 1, "I8": 1, "F8_E4M3": 1, "F8_E5M2": 1,
                    "I16": 2, "U16": 2, "F16": 2, "BF16": 2, "I32": 4, "U32": 4, "F32": 4, "I64": 8, "U64": 8, "F64": 8]
                for (key, value) in dict where key != "__metadata__" {
                    guard let tensor = value as? [String: Any], let offsets = tensor["data_offsets"] as? [UInt64],
                          offsets.count == 2, offsets[0] <= offsets[1], offsets[1] <= payload,
                          let shape = tensor["shape"] as? [UInt64], let dtype = tensor["dtype"] as? String,
                          var bytes = widths[dtype] else { throw ExternalModelError.incomplete }
                    for dim in shape {
                        let product = bytes.multipliedReportingOverflow(by: dim)
                        guard !product.overflow else { throw ExternalModelError.incomplete }
                        bytes = product.partialValue
                    }
                    guard bytes == offsets[1] - offsets[0], shape.allSatisfy({ $0 <= UInt64(Int.max) }) else { throw ExternalModelError.incomplete }
                    guard tensors[key] == nil else { throw ModelTensorCompatibility.Failure(detail: "duplicate tensor \(key)") }
                    tensors[key] = ModelTensorCompatibility.Tensor(shape: shape.map(Int.init), dtype: dtype)
                    tensorFiles[key] = name
                    ranges.append((offsets[0], offsets[1]))
                }
                guard !ranges.isEmpty else { throw ExternalModelError.incomplete }
                var end: UInt64 = 0
                for range in ranges.sorted(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
                    guard range.0 == end else { throw ExternalModelError.incomplete }
                    end = range.1
                }
                guard end == payload else { throw ExternalModelError.incomplete }
                data = header
            } else {
                let isConfiguration = ["config.json", "model_index.json", "model.safetensors.index.json"].contains(name)
                let limit = isConfiguration ? ModelImportService.maximumJSONBytes : 64 * 1024 * 1024
                guard size <= limit, let contents = try handle.read(upToCount: Int(size) + 1), contents.count == size else {
                    throw ExternalModelError.incomplete
                }
                if name.hasSuffix(".json") {
                    _ = try JSONSerialization.jsonObject(with: contents)
                    if ["config.json", "model_index.json", "model.safetensors.index.json"].contains(name) {
                        try rejectDuplicateJSONKeys(contents)
                    }
                }
                data = contents
            }
            return FileStamp(name: name, size: size, digest: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        if let weightMap, weightMap != tensorFiles { throw ModelTensorCompatibility.Failure(detail: "shard index does not match tensors") }
        let configName: String
        switch component {
        case .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase: configName = "model_index.json"
        default: configName = "config.json"
        }
        let config = try json(directory.appendingPathComponent(configName))
        let report = try ModelTensorCompatibility.validate(tensors, config: config, component: component)
        return Inspection(manifest: stamps, compatibility: report)
    }

    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
    }

    /// Foundation's JSON decoder accepts duplicate object keys. Safetensors/index
    /// identity must be unambiguous to both this preflight and the engine decoder.
    static func rejectDuplicateJSONKeys(_ data: Data) throws {
        let bytes = [UInt8](data)
        var objects: [Set<String>?] = []
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case 123: objects.append([]) // {
            case 91: objects.append(nil) // [
            case 125, 93: if !objects.isEmpty { objects.removeLast() }
            case 34:
                let start = index
                index += 1
                while index < bytes.count {
                    if bytes[index] == 92 { index += 2; continue }
                    if bytes[index] == 34 { break }
                    index += 1
                }
                guard index < bytes.count else { throw ExternalModelError.incomplete }
                var next = index + 1
                while next < bytes.count && [9, 10, 13, 32].contains(bytes[next]) { next += 1 }
                if next < bytes.count, bytes[next] == 58, !objects.isEmpty, objects[objects.count - 1] != nil {
                    let fragment = Data(bytes[start...index])
                    guard let key = try JSONSerialization.jsonObject(with: fragment, options: .fragmentsAllowed) as? String else { throw ExternalModelError.incomplete }
                    guard objects[objects.count - 1]!.insert(key).inserted else { throw ModelTensorCompatibility.Failure(detail: "duplicate JSON key") }
                }
            default: break
            }
            index += 1
        }
    }

    private static func json(_ url: URL) throws -> [String: Any] {
        let handle = try RegularFileReader.open(url).handle
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0, size <= ModelImportService.maximumJSONBytes else { throw ExternalModelError.incomplete }
        try handle.seek(toOffset: 0)
        guard let data = try handle.read(upToCount: ModelImportService.maximumJSONBytes + 1), data.count == size,
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ExternalModelError.incomplete }
        try rejectDuplicateJSONKeys(data)
        return value
    }
}
