import Foundation

enum FixtureFailure: Error { case injected }
@MainActor enum Fault {
    static var phase = ""
    static var encoderCount = 0, transformerCount = 0, vaeCount = 0
    static var sharedEncoderAllocations = 0, encoderUnloads = 0
    static func check(_ value: String) throws { if phase == value { throw FixtureFailure.injected } }
}
enum Kind { case dev, klein4B, klein4BBase, klein9B, klein9BBase, klein9BKV
    var displayName: String { "fixture" }; var transformerConfig: Int { 0 }
}
enum Quant: String { case bf16, mlx8bit, mlx6bit, mlx4bit
    var bits: Int { 8 }; var groupSize: Int { 64 }
}
struct Quantization { var transformer = Quant.bf16; var textEncoder = Quant.mlx4bit }
typealias MistralQuantization = Quant
struct Paths { var transformer: URL? = URL(fileURLWithPath:"/synthetic/model"); var textEncoder: URL?; var vae: URL? = URL(fileURLWithPath:"/synthetic/vae") }
@MainActor class Flux2TextEncoder {
    init(quantization: Quant) { Fault.encoderCount += 1 }
    func load() async throws { Fault.sharedEncoderAllocations += 1; try Fault.check("encoder") }
    func unload() { Fault.sharedEncoderAllocations = 0; Fault.encoderUnloads += 1 }
}
@MainActor class KleinTextEncoder {
    init(variant: Kind, quantization: Quant) { Fault.encoderCount += 1 }
    func load(from: URL?) async throws { Fault.sharedEncoderAllocations += 1; try Fault.check("encoder") }
    func unload() { Fault.sharedEncoderAllocations = 0; Fault.encoderUnloads += 1 }
}
@MainActor class Flux2Transformer2DModel {
    init(config: Int,memoryOptimization: Int) { Fault.transformerCount += 1 }
    func parameters() -> [Int] { [] }
}
@MainActor class AutoencoderKLFlux2 {
    init() { Fault.vaeCount += 1 }
    func parameters() -> [Int] { [] }
}
@MainActor enum MLX { @MainActor enum Memory { static var peakMemory = 0 } }
@MainActor func eval(_ values: [Int]) {}
@MainActor func quantize(model: Flux2Transformer2DModel,groupSize: Int,bits: Int) {}
class MemoryManager { func logMemoryState() {}; func fullCleanup() {} }
enum Flux2Debug { static func log(_ value: String) {} }
enum Flux2Error: Error { case modelNotLoaded(String) }
enum ModelRegistry { struct TransformerVariant { static func variant(for: Kind,quantization: Quant) -> Self { .init() } } }
enum Component { case transformer(ModelRegistry.TransformerVariant), vae(VAE); enum VAE { case standard } }
enum Flux2ModelDownloader { static func findModelPath(for: Component) -> URL? { nil } }
@MainActor final class LoRAManager { var count=1; func reloadClearedWeights() throws { try Fault.check("lora-reload") }; func clearWeightsAfterFusion() {} }
@MainActor enum Flux2WeightLoader {
    static func loadWeights(from: URL) throws -> [String:Int] { try Fault.check("read"); return [:] }
    static func loadWeights(from: String, regionalLazyLocal: Bool = false) throws -> [String:Int] { try Fault.check("read"); return [:] }
    static func applyTransformerWeights(_ weights: inout [String:Int],to: Flux2Transformer2DModel, regionalLazyLocal: Bool = false) throws { try Fault.check("transformer-apply") }
    static func applyVAEWeights(_ weights: [String:Int],to: AutoencoderKLFlux2) throws { try Fault.check("vae-apply") }
    static func mergeLoRAWeights(from: LoRAManager,into: Flux2Transformer2DModel) throws -> Int { try Fault.check("lora-merge"); return 1 }
}
@MainActor final class PipelineFixture {
    var model = Kind.klein4B
    var quantization = Quantization()
    var modelPaths: Paths? = Paths()
    var textEncoder: Flux2TextEncoder?
    var kleinEncoder: KleinTextEncoder?
    var transformer: Flux2Transformer2DModel?
    var vae: AutoencoderKLFlux2?
    var memoryOptimization = 0
    let memoryManager = MemoryManager()
    var loraManager: LoRAManager? = LoRAManager()
    // PRODUCTION_LOADERS
}
final class CheckpointFault: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let stopAt: Int
    init(stopAt: Int) { self.stopAt = stopAt }
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        if calls == stopAt { throw FixtureFailure.injected }
    }
}
@main struct LoaderLifecycleChecks {
    @MainActor static func main() async throws {
        for model in [Kind.dev,.klein4B,.klein9B] {
            let pipeline=PipelineFixture(); pipeline.model=model
            Fault.sharedEncoderAllocations = 0
            let unloads=Fault.encoderUnloads
            let count=Fault.encoderCount; Fault.phase="encoder"
            do { try await pipeline.loadTextEncoder(); preconditionFailure("Expected encoder error") } catch FixtureFailure.injected {}
            precondition(pipeline.textEncoder == nil && pipeline.kleinEncoder == nil)
            precondition(Fault.sharedEncoderAllocations == 0 && Fault.encoderUnloads == unloads+1,
                "Failed unpublished candidate left weights in global shared encoder storage")
            Fault.phase=""; try await pipeline.loadTextEncoder(); try await pipeline.loadTextEncoder()
            precondition(Fault.encoderCount == count+2,"Retry reused an incomplete encoder or reloaded a ready one")
            precondition(Fault.sharedEncoderAllocations == 1 && Fault.encoderUnloads == unloads+1,
                "Successful encoder was cleared or loaded twice")
        }
        for phase in ["read","transformer-apply","lora-reload","lora-merge"] {
            let pipeline=PipelineFixture(); let count=Fault.transformerCount; Fault.phase=phase
            do { try await pipeline.loadTransformer(); preconditionFailure("Expected transformer error") } catch FixtureFailure.injected {}
            precondition(pipeline.transformer == nil)
            Fault.phase=""; try await pipeline.loadTransformer(); try await pipeline.loadTransformer()
            precondition(pipeline.transformer != nil && Fault.transformerCount == count+2)
        }
        // Region may stop before loading, after raw read/application, or before publication.
        // At each boundary a failed candidate must remain unpublished and a retry must work.
        for boundary in 1...4 {
            let pipeline = PipelineFixture(); Fault.phase = ""
            let fault = CheckpointFault(stopAt: boundary)
            do {
                try await pipeline.loadTransformer(regionalLazyLocal: true, executionCheckpoint: { try fault.check() })
                preconditionFailure("Expected checkpoint error")
            } catch FixtureFailure.injected {}
            precondition(pipeline.transformer == nil, "Cancelled loader published a partial transformer")
            try await pipeline.loadTransformer()
            precondition(pipeline.transformer != nil)
        }
        for phase in ["read","vae-apply"] {
            let pipeline=PipelineFixture(); let count=Fault.vaeCount; Fault.phase=phase
            do { try await pipeline.loadVAE(); preconditionFailure("Expected VAE error") } catch FixtureFailure.injected {}
            precondition(pipeline.vae == nil)
            Fault.phase=""; try await pipeline.loadVAE(); try await pipeline.loadVAE()
            precondition(pipeline.vae != nil && Fault.vaeCount == count+2)
        }
        print("PASS actual private pipeline loaders: partial encoder/transformer/VAE/LoRA failure leaves nil and zero shared encoder allocations; retry constructs fresh; success reused")
    }
}
