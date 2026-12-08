import Foundation
import MLX
import Flux2Core

/// Result of reading a LoRA's safetensors header (no tensor data loaded).
struct LoRAInspection: Sendable {
    let tier: ModelTier?
    let note: String
    let trigger: String?   // auto-detected from metadata, if the file stored one
}

/// Readable failures from the bake / merge weight editing below.
enum LoRAEditError: LocalizedError {
    case notALoRA(String)
    case keyLayoutMismatch
    case shapeMismatch(String)
    case nothingToMerge

    var errorDescription: String? {
        switch self {
        case .notALoRA(let f):
            return L10n.tr("\(f) has no lora_B weight tensors — not a standard LoRA.")
        case .keyLayoutMismatch:
            return L10n.tr("These adapters use incompatible target layouts. Merge adapters for the same model and projection layout.")
        case .shapeMismatch(let layer):
            return L10n.tr("Tensor shapes differ at \(layer) — the adapters don't target the same architecture.")
        case .nothingToMerge:
            return L10n.tr("No LoRA weight pairs were found to merge.")
        }
    }
}

/// Reads a `.safetensors` JSON header (8-byte little-endian length + JSON) WITHOUT loading
/// tensor data, classifies the Klein tier, and tries to read a trigger keyword.
enum SafetensorsInspector {
    static func inspect(at url: URL) -> LoRAInspection {
        guard let handle = try? RegularFileReader.open(url).handle else {
            return LoRAInspection(tier: nil, note: L10n.tr("couldn't open file"), trigger: nil)
        }
        defer { try? handle.close() }

        guard let lenData = try? handle.read(upToCount: 8), lenData.count == 8 else {
            return LoRAInspection(tier: nil, note: L10n.tr("corrupt header"), trigger: nil)
        }
        let headerLen = lenData.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard headerLen > 0, headerLen < 50_000_000 else {
            return LoRAInspection(tier: nil, note: L10n.tr("invalid header"), trigger: nil)
        }
        guard let headerData = try? handle.read(upToCount: Int(headerLen)),
              headerData.count == Int(headerLen) else {
            return LoRAInspection(tier: nil, note: L10n.tr("couldn't parse header"), trigger: nil)
        }
        let length = (try? handle.seekToEnd()) ?? 0
        guard length >= 8 + headerLen else { return LoRAInspection(tier: nil, note: L10n.tr("truncated tensor payload"), trigger: nil) }
        return inspect(headerData: headerData, dataLength: length - 8 - headerLen)
    }

    /// Classify from raw safetensors header JSON bytes — same gate as `inspect(at:)`, but the
    /// header can come from anywhere (the URL importer range-fetches just the header so a
    /// wrong-architecture file is rejected BEFORE the multi-hundred-MB download).
    static func inspect(headerData: Data, dataLength: UInt64? = nil) -> LoRAInspection {
        guard let json = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else {
            return LoRAInspection(tier: nil, note: L10n.tr("couldn't parse header"), trigger: nil)
        }
        do {
            let pairs = try LoRAValidation.headerPairs(json, dataLength: dataLength)
            let tier: ModelTier
            if LoRAValidation.matchesKlein(pairs, is9B: false) { tier = .klein4B }
            else if LoRAValidation.matchesKlein(pairs, is9B: true) { tier = .klein9B }
            else { throw LoRAValidation.Failure("tensor shapes or target layers do not match a supported Klein model") }
            if let version = (json["__metadata__"] as? [String:String])?["ss_base_model_version"]?.lowercased(),
               (version.contains("klein_9b") || version.contains("klein-9b")) && tier != .klein9B
                || (version.contains("klein_4b") || version.contains("klein-4b")) && tier != .klein4B {
                throw LoRAValidation.Failure("metadata target conflicts with tensor shapes")
            }
            return LoRAInspection(tier: tier, note: L10n.tr("\(tier.shortName): \(pairs.count) validated LoRA pairs"), trigger: readTrigger(json))
        } catch {
            return LoRAInspection(tier: nil, note: error.localizedDescription, trigger: readTrigger(json))
        }
    }

    private static func readTrigger(_ json: [String: Any]) -> String? {
        guard let meta = json["__metadata__"] as? [String: Any] else { return nil }
        for k in ["modelspec.trigger_phrase", "activation_text", "trigger_words",
                  "ss_trigger_words", "trigger", "instance_prompt"] {
            if let v = meta[k] as? String {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                // Cap untrusted metadata: this string is auto-appended to the generation prompt.
                if !t.isEmpty, t.lowercased() != "none", t != "[]" { return String(t.prefix(200)) }
            }
        }
        // ai-toolkit / kohya store it inside ss_tag_frequency — a JSON STRING (safetensors
        // metadata values must be strings) of {"1_<trigger>": {"<trigger>": count, …}} where
        // the outer key carries a kohya-style "N_" repeat prefix. Strip the prefix.
        if let raw = meta["ss_tag_frequency"] as? String,
           let data = raw.data(using: .utf8),
           let freq = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let outer = freq.keys.sorted().first {
            var name = outer
            if let r = name.range(of: "^\\d+_", options: .regularExpression) {
                name = String(name[r.upperBound...])
            }
            let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, t.lowercased() != "none" { return String(t.prefix(200)) }
        }
        return nil
    }

    // MARK: - Metadata write (publish round-trip)

    /// Copy a `.safetensors` file while MERGING extra string keys into its `__metadata__`, so a
    /// LoRA published from the in-app trainer carries its trigger + tier in the same ecosystem
    /// keys ai-toolkit/kohya use — outside this app too (ComfyUI, auto1111, another Mac).
    /// Existing keys (incl. the engine-consumed lora_alpha/lora_rank) are preserved; `extra` wins
    /// on collision. Tensor data is streamed through untouched — offsets stay valid because they
    /// are relative to the data section, not the file start.
    static func copyAddingMetadata(from src: URL, to dest: URL, extra: [String: String]) throws {
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        guard let lenData = try input.read(upToCount: 8), lenData.count == 8 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let headerLen = lenData.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard headerLen > 0, headerLen < 50_000_000,
              let headerData = try input.read(upToCount: Int(headerLen)), headerData.count == Int(headerLen),
              var json = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Coerce PER KEY, not the whole dict: `as? [String: String]` returns nil the moment a
        // single value is non-string (tools do write numbers/bools/objects into __metadata__
        // despite the spec saying strings-only), which would silently drop EVERY existing key —
        // including the engine-consumed lora_alpha/lora_rank — from the published copy.
        // Keeping whatever IS a string preserves them; non-string oddballs are the only loss.
        var meta = ((json["__metadata__"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? String }
        for (k, v) in extra { meta[k] = v }
        json["__metadata__"] = meta
        let newHeader = try JSONSerialization.data(withJSONObject: json)

        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        var newLen = UInt64(newHeader.count).littleEndian
        try output.write(contentsOf: Data(bytes: &newLen, count: 8))
        try output.write(contentsOf: newHeader)
        while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {   // 8 MB chunks
            try output.write(contentsOf: chunk)
        }
    }

    // MARK: - Weight editing (bake / merge)

    // Pure tensor math on MB-scale adapter files via MLX (CPU stream — the GPU and any loaded
    // model stay untouched). Both operations write a NEW file and never modify the source.
    //
    // Math: the engine's LoRALoader applies deltaW = strength × (lora_alpha/lora_rank) × B·A,
    // reading alpha/rank from the file's __metadata__ (ratio defaults to 1 when absent). Every
    // edit here FOLDS the user strength AND the source's alpha/rank ratio into the lora_B
    // tensors, then declares a neutral ratio (lora_alpha == lora_rank) — so the output is exact
    // at strength 1.0 in this app and in any other alpha-honoring loader (ComfyUI etc.).

    /// alpha/rank multiplier stored in a file's metadata (1.0 when absent — engine default).
    private static func alphaOverRank(_ meta: [String: String]) throws -> Float {
        try LoRAValidation.metadataScale(meta)
    }
    static func validStrength(_ scale: Float) -> Bool { LoRAValidation.validStrength(scale) }
    private static func requireCompatible(_ url: URL) throws -> ModelTier {
        let inspection = inspect(at: url)
        guard let tier = inspection.tier else { throw LoRAValidation.Failure(inspection.note) }
        return tier
    }
    private static func requireFinite(_ arrays: [String: MLXArray]) throws {
        for (name, value) in arrays {
            guard all(isFinite(value, stream: .cpu), stream: .cpu).item(Bool.self) else {
                throw LoRAValidation.Failure("non-finite tensor values at \(name)")
            }
        }
    }

    /// Write a copy of `src` whose effect at strength 1.0 equals `src` at `scale` — the
    /// sweet-spot strength becomes the new neutral. Metadata is carried over, plus a bake tag.
    /// `async` so the (fast, but file-IO) tensor pass runs off the MainActor.
    static func bakeStrength(_ scale: Float, from src: URL, to dest: URL) async throws {
        guard validStrength(scale) else { throw LoRAValidation.Failure("strength must be finite and between 0 and 1.5") }
        _ = try requireCompatible(src)
        let (arrays, meta) = try loadArraysAndMetadata(url: src, stream: .cpu)
        let factor = try scale * alphaOverRank(meta)
        guard factor.isFinite else { throw LoRAValidation.Failure("effective strength overflow") }
        try requireFinite(arrays)
        var out: [String: MLXArray] = [:]
        var ranks: [Int: Int] = [:]           // rank histogram from lora_A shapes
        var scaledB = 0
        for (key, arr) in arrays {
            if key.hasSuffix(".lora_B.weight") {
                // Compute in float32, store back in the source dtype (bf16 for trained adapters).
                let f32 = arr.asType(.float32, stream: .cpu)
                out[key] = multiply(f32, MLXArray(factor), stream: .cpu).asType(arr.dtype, stream: .cpu)
                scaledB += 1
            } else {
                if key.hasSuffix(".lora_A.weight"), let r = arr.shape.first { ranks[r, default: 0] += 1 }
                out[key] = arr
            }
        }
        guard scaledB > 0 else { throw LoRAEditError.notALoRA(src.lastPathComponent) }
        var newMeta = meta
        if let rank = ranks.max(by: { $0.value < $1.value })?.key {
            newMeta["lora_alpha"] = String(rank)      // neutral ratio — factor already folded into B
            newMeta["lora_rank"] = String(rank)
        }
        newMeta["tm_baked_from"] = src.lastPathComponent
        newMeta["tm_baked_scale"] = String(format: "%.2f", scale)
        try saveViaTemp(arrays: out, metadata: newMeta, dest: dest)
    }

    /// Save to a dot-prefixed temp in the destination folder (invisible to LoRAStore.discover),
    /// then move into place — a crash/force-quit mid-write must not leave a truncated
    /// .safetensors registered in the library (its intact leading header would even pass
    /// inspection and only fail at engine load time).
    private static func saveViaTemp(arrays: [String: MLXArray], metadata: [String: String], dest: URL) throws {
        let tmp = dest.deletingLastPathComponent()
            .appendingPathComponent(".tmp-\(UUID().uuidString)-\(dest.lastPathComponent)")
        do {
            try requireFinite(arrays)
            try save(arrays: arrays, metadata: metadata, url: tmp, stream: .cpu)
            // moveItem fails if another operation claimed the name; never replace its adapter.
            try FileManager.default.moveItem(at: tmp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// Merge 2+ same-tier adapters into one file at the given per-file strengths — exact
    /// rank concatenation (deltaW = Σ sᵢ·Bᵢ·Aᵢ = [sᵢ-folded Bᵢ | …]·[Aᵢ / …] stacked along the
    /// rank axis), so the output rank is the SUM of the source ranks. Layer keys are aligned
    /// after stripping the loader's known prefixes; caller supplies ecosystem metadata
    /// (tier tag, trigger). Returns the dominant output rank for the provenance note.
    static func mergeAdapters(_ sources: [(url: URL, scale: Float)], to dest: URL,
                              extraMetadata: [String: String]) async throws -> Int {
        guard sources.count >= 2 else { throw LoRAEditError.nothingToMerge }
        guard sources.allSatisfy({ validStrength($0.scale) }) else {
            throw LoRAValidation.Failure("every strength must be finite and between 0 and 1.5")
        }
        let tiers = try sources.map { try requireCompatible($0.url) }
        guard Set(tiers).count == 1 else { throw LoRAEditError.keyLayoutMismatch }
        struct Loaded {
            let name: String
            let factor: Float                          // user strength × its own alpha/rank
            var pairs: [String: (a: MLXArray?, b: MLXArray?)] = [:]   // canon path → halves
            var isBFL = false
        }
        var loaded: [Loaded] = []
        var emitBase: [String: String] = [:]           // canon path → original base path to emit
        for s in sources {
            let (arrays, meta) = try loadArraysAndMetadata(url: s.url, stream: .cpu)
            let factor = try s.scale * alphaOverRank(meta)
            guard factor.isFinite else { throw LoRAValidation.Failure("effective strength overflow") }
            try requireFinite(arrays)
            var l = Loaded(name: s.url.lastPathComponent, factor: factor)
            for (key, arr) in arrays {
                let isA = key.hasSuffix(".lora_A.weight")
                let isB = key.hasSuffix(".lora_B.weight")
                guard isA || isB else { continue }     // engine skips non-pair keys; so do we
                let base = String(key.dropLast(".lora_A.weight".count))   // same length for _B
                let canon = try LoRAValidation.canonicalPath(base)
                if l.pairs[canon] == nil { l.pairs[canon] = (nil, nil) }
                if isA { l.pairs[canon]?.a = arr } else { l.pairs[canon]?.b = arr }
                if emitBase[canon] == nil { emitBase[canon] = base }
                if canon.hasSuffix("QKV") { l.isBFL = true }
            }
            guard !l.pairs.isEmpty else { throw LoRAEditError.notALoRA(l.name) }
            loaded.append(l)
        }
        // BFL and diffusers name the SAME layers differently — a mixed merge can't align them
        // (the engine would remap both onto one module and drop a contribution). Refuse readably.
        guard Set(loaded.map(\.isBFL)).count == 1 else { throw LoRAEditError.keyLayoutMismatch }

        var out: [String: MLXArray] = [:]
        var ranks: [Int: Int] = [:]
        for canon in emitBase.keys.sorted() {
            var aParts: [MLXArray] = []
            var bParts: [MLXArray] = []
            for l in loaded {
                guard let pair = l.pairs[canon], let a = pair.a, let b = pair.b else { continue }
                if let first = aParts.first,
                   first.shape.last != a.shape.last || bParts.first?.shape.first != b.shape.first {
                    throw LoRAEditError.shapeMismatch(canon)
                }
                aParts.append(a.asType(.float32, stream: .cpu))
                bParts.append(multiply(b.asType(.float32, stream: .cpu), MLXArray(l.factor), stream: .cpu))
            }
            guard !aParts.isEmpty, let base = emitBase[canon] else { continue }
            // A: [rank, in] stacks along axis 0; B: [out, rank] along axis 1. bf16 output
            // (what trained Klein adapters ship as; ai-toolkit's merge saves bf16 too).
            let a = concatenated(aParts, axis: 0, stream: .cpu).asType(.bfloat16, stream: .cpu)
            let b = concatenated(bParts, axis: 1, stream: .cpu).asType(.bfloat16, stream: .cpu)
            out[base + ".lora_A.weight"] = a
            out[base + ".lora_B.weight"] = b
            if let r = a.shape.first { ranks[r, default: 0] += 1 }
        }
        guard !out.isEmpty, let rank = ranks.max(by: { $0.value < $1.value })?.key else {
            throw LoRAEditError.nothingToMerge
        }
        var meta = extraMetadata
        meta["lora_alpha"] = String(rank)              // neutral ratio — strengths folded into B
        meta["lora_rank"] = String(rank)
        try saveViaTemp(arrays: out, metadata: meta, dest: dest)
        return rank
    }

    /// The ecosystem metadata a published adapter should carry.
    static func publishMetadata(trigger: String, tier: ModelTier, outputName: String) -> [String: String] {
        var m: [String: String] = [
            "ss_base_model_version": tier == .klein9B ? "flux2_klein_9b" : "flux2_klein_4b",
            "ss_output_name": outputName,
        ]
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            m["modelspec.trigger_phrase"] = t
            // Byte-shape ai-toolkit's own ss_tag_frequency ({"1_<trigger>": {"<trigger>": 1}}),
            // JSON-encoded to a string as safetensors metadata requires.
            if let data = try? JSONSerialization.data(withJSONObject: ["1_\(t)": [t: 1]]) {
                m["ss_tag_frequency"] = String(data: data, encoding: .utf8) ?? ""
            }
        }
        return m
    }
}
