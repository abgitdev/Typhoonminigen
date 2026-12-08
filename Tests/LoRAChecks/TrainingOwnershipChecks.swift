// Real production ownership/control bodies; tiny synthetic backends, no model or GPU.
import Foundation
struct MLXArray: Sendable { let shape = [1, 1, 1]; init(_ values: [Int]) {} }
enum MLX { enum Memory { static func clearCache() {} } }
func eval(_ values: [Int]) {}
final class AutoencoderKLFlux2: @unchecked Sendable { func parameters() -> [Int] { [] } }
struct TrainingImage: Sendable { let filename = "synthetic"; let caption = "synthetic"; let image = 0 }
struct CachedLatentEntry: Sendable { let filename: String; let latent: MLXArray; let width: Int; let height: Int }
struct CachedEmbeddingEntry: Sendable { let caption: String; let embedding: MLXArray }
protocol TrainingTextEncoder: AnyObject, Sendable {
    var isLoaded: Bool { get }
    func encodeForTraining(_ text: String) throws -> MLXArray
    func load() async throws
    func unload() async
}
enum ProbeError: Error { case stopped, loader, encoding, training, assertion(String) }
final class Sentinel {}
enum Backend {
    nonisolated(unsafe) static var resident: Sentinel?
    nonisolated(unsafe) static weak var wrapper: KleinTextEncoder?
    nonisolated(unsafe) static weak var transformer: Flux2Transformer2DModel?
    nonisolated(unsafe) static var failLoading = false
    nonisolated(unsafe) static var failEncoding = false
}
enum KleinVariant { case klein4B }
enum Quantization { case mlx4bit }
final class KleinTextEncoder: TrainingTextEncoder, @unchecked Sendable {
    init(variant: KleinVariant, quantization: Quantization) { Backend.wrapper = self }
    var isLoaded: Bool { Backend.resident != nil }
    func encodeForTraining(_ text: String) throws -> MLXArray {
        if Backend.failEncoding { throw ProbeError.encoding }
        return MLXArray([1])
    }
    func load() async throws {
        Backend.resident = Sentinel()
        if Backend.failLoading { throw ProbeError.loader }
    }
    @MainActor func load(from path: URL) async throws { try await load() }
    @MainActor func unload() { Backend.resident = nil }
}
final class FluxTextEncoders: @unchecked Sendable {
    static let shared = FluxTextEncoders()
    @MainActor func unloadKleinModel() { Backend.resident = nil }
}
final class TrainingController: @unchecked Sendable {
    var count = 0; let stopAt: Int
    init(stopAt: Int = -1) { self.stopAt = stopAt }
    func preparationBarrier() async throws { count += 1; if count == stopAt { throw ProbeError.stopped } }
}
enum Flux2Debug { static func log(_ text: String) {} }
struct Helper: Sendable {
    func resizeToValidDimensions(_ value: Int, maxResolution: Int?) -> Int { value }
    func cgImageToMLXArray(_ value: Int) -> MLXArray { MLXArray([1]) }
    func encodeImageToLatent(_ value: MLXArray, vae: AutoencoderKLFlux2) throws -> MLXArray { value }
    // PRODUCTION_PREPARATION
    // PRODUCTION_LAZY_FACTORY
}
// PRODUCTION_LAZY_CACHE

enum AppLoader {
    // PRODUCTION_APP_LOADER
}
enum Flux2Model { case dev, klein4BBase }
struct TrainingState: Sendable {}
struct SimpleLoRAConfig: Sendable { var throwsAfterEncoder = false; var reason = "completed" }
final class Flux2Transformer2DModel: @unchecked Sendable {}
final class SimpleLoRATrainer: @unchecked Sendable {
    struct LossPoint: Sendable {}
    struct SegmentOutcome: Sendable { let reason: String }
    let config: SimpleLoRAConfig
    init(config: SimpleLoRAConfig, modelType: Flux2Model, controller: TrainingController) { self.config = config }
    func trainSegment(transformer: Flux2Transformer2DModel, cachedLatents: [CachedLatentEntry],
                      cachedEmbeddings: [String: CachedEmbeddingEntry], textEncoder: (@Sendable (String) async throws -> MLXArray)?,
                      startStep: Int, optimizerState: URL?, resumedState: TrainingState?, restoreAccumulatedGradients: Bool,
                      yieldForValidation: Bool, skipBaseline: Bool, initialLossHistory: [LossPoint]) async throws -> SegmentOutcome {
        _ = try await textEncoder?("synthetic")
        if config.throwsAfterEncoder { throw ProbeError.training }
        return SegmentOutcome(reason: config.reason)
    }
}
final class Session: @unchecked Sendable {
    typealias TransformerLoader = @Sendable () async throws -> Flux2Transformer2DModel
    typealias TextEncoderFactory = @Sendable () -> (@Sendable (String) async throws -> MLXArray)
    let controller = TrainingController()
    var trainer: SimpleLoRATrainer?
    weak var lastSegmentTrainerForTesting: SimpleLoRATrainer?
    // PRODUCTION_RUN_SEGMENT
}
@main enum TrainingOwnershipChecks {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw ProbeError.assertion(message) }
    }
    @MainActor static func main() async throws {
        let loader: @Sendable () async throws -> any TrainingTextEncoder = {
            try await AppLoader.loadTextEncoder(path: URL(fileURLWithPath: "/synthetic-model"))
        }
        for mode in ["success", "stop", "encode-error", "partial-load-error"] {
            Backend.failLoading = mode == "partial-load-error"
            Backend.failEncoding = mode == "encode-error"
            var succeeded = false
            do {
                _ = try await Helper().prepareTrainingDataMemoryOptimized(images: [TrainingImage()],
                    vaeLoader: { AutoencoderKLFlux2() }, textEncoderLoader: loader,
                    control: TrainingController(stopAt: mode == "stop" ? 4 : -1))
                succeeded = true
            } catch { }
            try require(succeeded == (mode == "success"), "preparation result")
            try require(Backend.resident == nil && Backend.wrapper == nil, "preparation retained encoder")
            print("PASS preparation owner release: " + mode)
        }
        Backend.failLoading = false; Backend.failEncoding = false
        for mode in ["completed", "stopped", "validation", "training-error", "encode-error"] {
            Backend.failEncoding = mode == "encode-error"
            let session = Session()
            var succeeded = false
            do {
                let outcome = try await session.runSegment(config: SimpleLoRAConfig(throwsAfterEncoder: mode == "training-error", reason: mode),
                    modelType: .klein4BBase, transformerLoader: {
                        let transformer = Flux2Transformer2DModel(); Backend.transformer = transformer; return transformer
                    }, textEncoderFactory: { Helper().createLazyTextEncoderClosure(loader: loader) },
                    cachedLatents: [], cachedEmbeddings: [:], continuation: (0, nil, nil),
                    weightsOnlyResume: false, lossHistory: [])
                try require(outcome.reason == mode, "segment outcome")
                succeeded = true
            } catch { }
            try require(succeeded == !["training-error", "encode-error"].contains(mode), "segment result")
            try require(Backend.resident == nil && Backend.wrapper == nil && Backend.transformer == nil &&
                session.trainer == nil && session.lastSegmentTrainerForTesting == nil, "segment retained model owners")
            print("PASS segment owner release: " + mode)
        }
    }
}
