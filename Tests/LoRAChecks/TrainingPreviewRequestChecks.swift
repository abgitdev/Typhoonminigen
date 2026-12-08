import Foundation
import CryptoKit

// Minimal stand-ins for the engine types the preview request reads. The engine's own
// TrainingPreviewRequest.swift and the app's TrainingService functions are compiled verbatim.
enum Flux2Model: String { case klein4B = "klein-4b" }
struct Flux2ModelPaths { let transformer: URL; let textEncoder: URL; let vae: URL }
struct Flux2QuantizationConfig: Codable {
    var transformer: String
    var textEncoder: String
    static let balanced = Flux2QuantizationConfig(transformer: "qint8", textEncoder: "8bit")
}
struct SimpleLoRAConfig {
    struct ValidationPromptConfig {
        var prompt: String
        var is512 = true
        var is1024 = false
        var applyTrigger = true
        var seed: UInt64? = nil
        var referenceImage: URL? = nil
    }
    var validationPrompts: [ValidationPromptConfig] = []
    var validationSeed: UInt64 = 42
    var validationQuantization: Flux2QuantizationConfig? = nil
    var validationModelPaths: Flux2ModelPaths? = nil
    var triggerWord: String? = nil
    var validationSteps = 4
}
enum TrainingSession { enum SessionError: Error { case invalidState(String) } }

enum TrainingService {
// PRODUCTION_PREVIEW_REQUEST
}

@main struct TrainingPreviewRequestChecks {
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: "FAIL " + message, code: 1) }
        print("PASS " + message)
    }
    static func main() {
        do { try run() } catch { print("FAIL \(error)"); exit(1) }
    }
    static func config(models: String?, quality: String = "qint8", prompts: [String] = ["a photo", "a portrait"]) -> SimpleLoRAConfig {
        var config = SimpleLoRAConfig()
        config.triggerWord = "fixture"
        config.validationPrompts = prompts.enumerated().map { .init(prompt: $1, applyTrigger: $0 == 0, seed: $0 == 1 ? 7 : nil) }
        config.validationQuantization = Flux2QuantizationConfig(transformer: quality, textEncoder: "8bit")
        config.validationModelPaths = models.map { root in
            let base = URL(fileURLWithPath: root)
            return Flux2ModelPaths(transformer: base.appendingPathComponent("transformer"),
                                   textEncoder: base.appendingPathComponent("encoder"), vae: base.appendingPathComponent("vae"))
        }
        return config
    }
    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("preview-request-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let original = config(models: "/Volumes/Models/klein")
        let variants = [original, config(models: "/Volumes/Moved/klein"), config(models: "/Volumes/Models/klein", quality: "qint4"),
                        config(models: nil, prompts: []), config(models: "/Volumes/Models/klein", prompts: ["a photo"])]
        for variant in variants {
            let engine = try TrainingPreviewRequest(step: 100, config: variant, modelType: .klein4B)
            try require(engine.configurationDigest == (try TrainingService.previewRequestDigest(config: variant, modelType: .klein4B)),
                        "app digest equals the engine preview-request digest")
        }
        func checkpoint(_ name: String, rendered: [String]) throws -> URL {
            let dir = root.appendingPathComponent(name)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in ["lora.safetensors", "optimizer_state.safetensors", "training_state.json"] {
                try Data(file.utf8).write(to: dir.appendingPathComponent(file))
            }
            try TrainingPreviewRequest(step: 100, config: original, modelType: .klein4B).persist(in: dir)
            try JSONEncoder().encode(rendered).write(to: dir.appendingPathComponent("validation_images.json"))
            return dir
        }
        func weightsIntact(_ dir: URL) -> Bool {
            ["lora.safetensors", "optimizer_state.safetensors", "training_state.json"].allSatisfy {
                (try? Data(contentsOf: dir.appendingPathComponent($0))) == Data($0.utf8)
            }
        }
        // Unchanged preview setup: the engine keeps and finishes its own request.
        let same = try checkpoint("same", rendered: [])
        try require(!(try TrainingService.supersedeStalePreviewRequest(in: same, step: 100, config: original, modelType: .klein4B)),
                    "unchanged setup reports no skipped preview")
        try require(try TrainingPreviewRequest.load(in: same, step: 100, config: original, modelType: .klein4B) != nil,
                    "unchanged setup keeps the committed request for the engine")
        // Changed setup (moved model, other quality, preview model unavailable).
        for (index, current) in variants.dropFirst().enumerated() {
            let dir = try checkpoint("changed-\(index)", rendered: [])
            var refused = false
            do { _ = try TrainingPreviewRequest.load(in: dir, step: 100, config: current, modelType: .klein4B) } catch { refused = true }
            try require(refused, "engine refuses to resume over a request from another preview setup")
            try require(try TrainingService.supersedeStalePreviewRequest(in: dir, step: 100, config: current, modelType: .klein4B),
                        "unfinished preview of the old setup is reported as skipped")
            try require(try TrainingPreviewRequest.load(in: dir, step: 100, config: current, modelType: .klein4B) == nil,
                        "resume no longer fails after the preview setup changed")
            try require(weightsIntact(dir), "checkpoint weights, optimizer and state are untouched")
        }
        let complete = try checkpoint("complete", rendered: ["prompt_0_trigger_512x512.png", "prompt_1_notrigger_512x512.png"])
        try require(!(try TrainingService.supersedeStalePreviewRequest(in: complete, step: 100, config: variants[1], modelType: .klein4B)),
                    "a finished preview is not reported as skipped")
        try require(try TrainingPreviewRequest.load(in: complete, step: 100, config: variants[1], modelType: .klein4B) == nil
                    && fm.fileExists(atPath: complete.appendingPathComponent("validation_images.json").path) && weightsIntact(complete),
                    "finished preview images stay listed after the stale request is removed")
    }
}
