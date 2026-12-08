import Foundation
import MLX
import Flux2Core

enum ModelTier: String, Sendable, Codable { case klein4B, klein9B; var shortName: String { rawValue } }
enum L10n { static func tr(_ value: String) -> String { value } }
struct AppLog {
    static let shared = AppLog()
    static func error(_ value: String) {}
    func removeLines(containing: [String], additionalLogFiles: [URL], exactIdentities: Bool) throws {}
}
enum AppPaths {
    static var loras: URL { fatalError("Production path forbidden") }
    static var legacyLogFile: URL { URL(fileURLWithPath: "/dev/null") }
}

@main struct LoRAArchitectureChecks {
    static func require(_ value: Bool, _ message: String) throws { if !value { throw NSError(domain: message, code: 1) } }
    static func file(_ directory: URL, name: String, layer: String, output: Int = 3072, b: Float) throws -> URL {
        let url = directory.appendingPathComponent(name + ".safetensors")
        let arrays = [layer + ".lora_A.weight": MLXArray.ones([1, 3072]),
                      layer + ".lora_B.weight": MLXArray.full([output, 1], values: MLXArray(b))]
        try save(arrays: arrays, metadata: ["lora_rank": "1", "lora_alpha": "1"], url: url, stream: .cpu)
        return url
    }
    static func main() async throws {
        Device.setDefault(device: Device(.cpu))
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (index, pair) in [
            ("transformer_blocks.0.attn.to_out", "transformer_blocks.0.attn.to_out.0", 3072),
            ("single_transformer_blocks.0.attn.to_qkv_mlp", "single_transformer_blocks.0.attn.to_qkv_mlp_proj", 27648)
        ].enumerated() {
            let a = try file(root, name: "a\(index)", layer: pair.0, output: pair.2, b: 0.5)
            let b = try file(root, name: "b\(index)", layer: pair.1, output: pair.2, b: 0.25)
            let merged = root.appendingPathComponent("merged\(index).safetensors")
            _ = try await SafetensorsInspector.mergeAdapters([(a, 0.5), (b, 1)], to: merged, extraMetadata: [:])
            let loader = LoRALoader(config: LoRAConfig(filePath: merged.path))
            try loader.load()
            let key = try LoRAValidation.canonicalPath(pair.0)
            try require(loader.layerPaths == [key], "aliases must produce one canonical pair")
            let weights = loader.getWeights(for: key)!
            // One output element proves rank concatenation/scaling without a full dense model.
            let result = matmul(weights.loraB.array[0..<1], weights.loraA.array[0..., 0..<1]).item(Float.self)
            try require(abs(result - 0.5) < 1e-6, "alias contributions must add, not overwrite")
        }
        // Simulate an interrupted publication after replacement, then recover twice.
        let library = root.appendingPathComponent("library")
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("a0.safetensors")
        let store = LoRAStore(root: library)
        let imported = try await store.importLoRA(from: original)
        let old = try Data(contentsOf: imported.url)
        let backup = library.appendingPathComponent(".publication-" + UUID().uuidString)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        try old.write(to: backup.appendingPathComponent("0"))
        let journal: [String: Any] = ["version": 1, "committed": false,
            "targets": [["area": "root", "name": imported.fileName, "backup": "0"]]]
        try JSONSerialization.data(withJSONObject: journal).write(to: backup.appendingPathComponent("publication.json"))
        try Data("interrupted replacement".utf8).write(to: imported.url)
        _ = await LoRAStore(root: library).discover()
        _ = await LoRAStore(root: library).discover()
        try require(try Data(contentsOf: imported.url) == old, "publication restores original bytes on restart")
        try require(!fm.fileExists(atPath: backup.path), "publication recovery finishes cleanup")
        print("PASS: two alias families through actual adapter merge/load and numerical sum; repeatable publication recovery")
    }
}
