import Foundation
import CoreGraphics

// All dependencies below are in-memory CPU fakes. The runner compiles the actual
// DescribeService, catalog and selected FluxEngine lifecycle methods against them.
enum ImportableComponent: String, CaseIterable, Hashable, Sendable {
    case qwenVLM3508B4bit, qwenVLM352B4bit, qwenVLM35, qwenVLM358bit, qwenVLM359B4bit, qwenVLM3827B4bit, vae
}
enum Qwen35Variant { case qwen35_4B_4bit, qwen35_4B_8bit }
enum ConceptType { case object, pet, person, style }
enum L10n { static func tr(_ text: String) -> String { text } }
enum CheckError: Error { case missing, load, inference, failed(String) }

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read<T>(_ body: (Value) -> T) -> T { lock.withLock { body(value) } }
    func change<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

// Intentionally shadows Foundation.UserDefaults: no real preferences are touched.
enum AppRuntime {
    static let defaults = UserDefaults.standard
    static func requireExternalExecution() throws {}
}
enum UserDefaults {
    static let standard = DefaultsStub()
}
final class DefaultsStub: Sendable {
    private let values = Locked([String: String]())
    func string(forKey key: String) -> String? { values.read { $0[key] } }
    func set(_ value: String, forKey key: String) { values.change { $0[key] = value } }
    func clear() { values.change { $0.removeAll() } }
}

enum SystemRAM { static let installed = Locked(64); static var installedGB: Int { installed.read { $0 } } }

enum ModelsLibrary {
    static let available = Locked(Set<ImportableComponent>())
    static func componentURL(_ component: ImportableComponent) throws -> URL {
        guard available.read({ $0.contains(component) }) else { throw CheckError.missing }
        return URL(fileURLWithPath: "/virtual/vision/\(component.rawValue)")
    }
}

actor AsyncGate {
    private var entered = false
    private var opened = false
    private var paused: CheckedContinuation<Void, Never>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        entered = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        if !opened { await withCheckedContinuation { paused = $0 } }
    }
    func waitForArrival() async {
        if !entered { await withCheckedContinuation { arrivals.append($0) } }
    }
    func open() {
        opened = true
        paused?.resume()
        paused = nil
    }
}

struct GenerationResult: Sendable { let text: String }
struct ComparisonStub: Sendable {
    let sceneScore = 6, styleScore = 7
    let sceneReason = "scene", styleReason = "style"
}
final class FluxTextEncoders: Sendable {
    static let shared = FluxTextEncoders()
    struct State: Sendable {
        var loaded = false
        var paths: [String] = []
        var unloads = 0
        var calls: [String] = []
        var loadError = false
        var inferenceError = false
        var gate: AsyncGate?
    }
    let state = Locked(State())
    func reset(loadError: Bool = false, inferenceError: Bool = false, gate: AsyncGate? = nil) {
        state.change { $0 = State(loadError: loadError, inferenceError: inferenceError, gate: gate) }
    }
    func loadQwen35VLM(from path: String) async throws {
        let gate = state.change { s in s.loaded = true; s.paths.append(path); return s.gate }
        if let gate { await gate.wait() }
        if state.read({ $0.loadError }) { throw CheckError.load }
    }
    func unloadQwen35VLM() { state.change { $0.loaded = false; $0.unloads += 1 } }
    private func record(_ call: String) throws {
        state.change { $0.calls.append(call) }
        if state.read({ $0.inferenceError }) { throw CheckError.inference }
    }
    func describeImageForFlux(image: CGImage, context: String?) throws -> GenerationResult {
        try record("describe:\(context ?? "nil")")
        return GenerationResult(text: "  description \n")
    }
    func analyzeImageWithQwen35(image: CGImage, prompt: String, systemPrompt: String? = nil,
                               maxTokens: Int = 512, temperature: Float = 0.7) throws -> GenerationResult {
        try record("ask:\(prompt):\(systemPrompt ?? "nil"):\(maxTokens):\(temperature)")
        return GenerationResult(text: "  answer \n")
    }
    func compareImagesForFlux(reference: CGImage, generated: CGImage) throws -> ComparisonStub {
        try record("compare")
        return ComparisonStub()
    }
}

final class PipelineStub: Sendable {
    let gate: AsyncGate
    let clears = Locked(0)
    init(gate: AsyncGate) { self.gate = gate }
    func clearAll() async {
        CleanupTrace.events.change { $0.append("models") }
        clears.change { $0 += 1 }
        await gate.wait()
    }
}
enum CleanupTrace { static let events = Locked([String]()) }
enum MLX {
    struct Stream: Sendable {
        let name: String
        static let gpu = Stream(name: "gpu")
        static let cpu = Stream(name: "cpu")
        func synchronize() { CleanupTrace.events.change { $0.append(name) } }
    }
}
enum Memory {
    static let clears = Locked(0)
    static func clearCache() {
        CleanupTrace.events.change { $0.append("cache") }
        clears.change { $0 += 1 }
    }
}

@main struct VisionServiceChecks {
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckError.failed(message) }
    }
    static func image() -> CGImage {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }

    static func main() async throws {
        let fake = FluxTextEncoders.shared
        let img = image()
        let components = VisionModelCatalog.all.map(\.component)
        ModelsLibrary.available.change { $0 = Set(components) }
        UserDefaults.standard.clear()
        try require(DescribeService.variant.component == .qwenVLM358bit, "legacy initial 8-bit choice")
        UserDefaults.standard.clear()
        _ = ModelsLibrary.available.change { $0.remove(.qwenVLM358bit) }
        try require(DescribeService.variant.component == .qwenVLM35, "legacy initial 4-bit choice")
        ModelsLibrary.available.change { $0 = Set(components) }

        // The actual service must send every selected checkpoint through describe, ask and
        // compare, and always release the loaded model.
        for option in VisionModelCatalog.all {
            DescribeService.setPreferred(option.component)
            fake.reset()
            let results = try await DescribeService.describe(images: [img], context: "context", onStatus: { _ in })
            try require(results == ["description"], "description trimming")
            let answer = try await DescribeService.ask(about: img, question: "question", onStatus: { _ in })
            try require(answer == "answer", "ask trimming")
            let comparison = try await DescribeService.compare(reference: img, generated: img, onStatus: { _ in })
            try require(comparison.sceneScore == 6 && comparison.styleScore == 7, "comparison forwarding")
            let state = fake.state.read { $0 }
            try require(state.paths == Array(repeating: "/virtual/vision/\(option.component.rawValue)", count: 3),
                        "all tools load the exact selected source: \(option.preferenceID)")
            try require(state.calls == ["describe:context", "ask:question:nil:512:0.7", "compare"], "tool argument forwarding")
            try require(state.unloads == 3 && !state.loaded, "success cleanup")
        }

        // Memory admission by installed RAM, also for an old stored choice.
        let fit = { (gb: Int) in Set(VisionModelCatalog.all.filter { $0.fits(installedGB: gb) }.map(\.component)) }
        try require(fit(8) == [.qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM35], "8 GB admission")
        try require(fit(16) == Set(components).subtracting([.qwenVLM3827B4bit]) && fit(24) == fit(16), "16/24 GB refuse only 27B")
        try require(fit(32) == Set(components), "32 GB admits every size")
        DescribeService.setPreferred(.qwenVLM3827B4bit)
        SystemRAM.installed.change { $0 = 24 }
        fake.reset()
        do {
            try await DescribeService.loadSelectedModel(onStatus: { _ in })
            throw CheckError.failed("27B loaded on a 24 GB Mac")
        } catch let error as VisionModelCatalog.MemoryError {
            try require(error.installedGB == 24 && error.estimatedGB > 24, "memory refusal values")
        }
        try require(fake.state.read { $0.paths.isEmpty }, "refused model was loaded")
        SystemRAM.installed.change { $0 = 32 }
        try await DescribeService.loadSelectedModel(onStatus: { _ in })
        try require(fake.state.read { $0.paths == ["/virtual/vision/qwenVLM3827B4bit"] }, "27B admitted on 32 GB")
        fake.unloadQwen35VLM()
        SystemRAM.installed.change { $0 = 64 }
        print("PASS: vision memory admission (8/16/24/32 GB) and stored-choice refusal before load")

        // Missing explicit selection fails instead of silently selecting a different model.
        DescribeService.setPreferred(.qwenVLM359B4bit)
        _ = ModelsLibrary.available.change { $0.remove(.qwenVLM359B4bit) }
        fake.reset()
        do {
            try await DescribeService.loadSelectedModel(onStatus: { _ in })
            throw CheckError.failed("missing model accepted")
        } catch CheckError.missing {}
        try require(fake.state.read { $0.paths.isEmpty }, "no implicit load/download fallback")
        ModelsLibrary.available.change { $0 = Set(components) }

        // A preference change during an awaited load must not change its source or status.
        let gate = AsyncGate()
        fake.reset(gate: gate)
        DescribeService.setPreferred(.qwenVLM3508B4bit)
        let statuses = Locked([String]())
        let loading = Task { try await DescribeService.loadSelectedModel { message in statuses.change { $0.append(message) } } }
        await gate.waitForArrival()
        DescribeService.setPreferred(.qwenVLM359B4bit)
        await gate.open()
        try await loading.value
        try require(fake.state.read { $0.paths == ["/virtual/vision/qwenVLM3508B4bit"] }, "selection snapshot")
        try require(statuses.read { $0.first?.contains("0.8B") == true }, "status matches snapshot")
        fake.unloadQwen35VLM()

        // Failure after partial load and cancellation after a suspended load both clean up.
        fake.reset(loadError: true)
        do {
            try await DescribeService.loadSelectedModel(onStatus: { _ in })
            throw CheckError.failed("load error swallowed")
        } catch CheckError.load {}
        try require(fake.state.read { !$0.loaded && $0.unloads == 1 }, "partial load cleanup")
        let cancelGate = AsyncGate()
        fake.reset(gate: cancelGate)
        let cancellation = Task { try await DescribeService.loadSelectedModel(onStatus: { _ in }) }
        await cancelGate.waitForArrival()
        cancellation.cancel()
        await cancelGate.open()
        do { try await cancellation.value; throw CheckError.failed("cancelled load succeeded") }
        catch is CancellationError {}
        try require(fake.state.read { !$0.loaded && $0.unloads == 1 }, "cancelled load cleanup")

        fake.reset(inferenceError: true)
        do {
            _ = try await DescribeService.ask(about: img, question: "failure", onStatus: { _ in })
            throw CheckError.failed("inference error swallowed")
        } catch CheckError.inference {}
        try require(fake.state.read { !$0.loaded && $0.unloads == 1 }, "inference failure cleanup")

        fake.reset()
        let partial = Locked([Int]())
        let batch = Task {
            try await DescribeService.describe(images: [img, img], context: nil, onStatus: { _ in },
                onResult: { index, _ in
                    partial.change { $0.append(index) }
                    if index == 0 { withUnsafeCurrentTask { $0?.cancel() } }
                })
        }
        do { _ = try await batch.value; throw CheckError.failed("cancelled batch succeeded") }
        catch is CancellationError {}
        try require(partial.read { $0 == [0] }, "completed result survives cancellation")
        try require(fake.state.read { !$0.loaded && $0.unloads == 1 && $0.calls.count == 1 }, "cancel between images")

        // Hold teardown at its suspension point: competing vision claims and free-memory
        // must refuse while the actual beginVisionOperation owns the pool.
        let teardownGate = AsyncGate()
        let pipeline = PipelineStub(gate: teardownGate)
        let engine = EngineHarness(pipeline: pipeline)
        CleanupTrace.events.change { $0 = [] }
        let claim = Task { await engine.beginVisionOperation() }
        await teardownGate.waitForArrival()
        try require(CleanupTrace.events.read { $0 == ["gpu", "cpu", "models"] },
                    "submitted GPU/CPU work drains before models are released")
        try require(await engine.snapshot().1, "claim precedes asynchronous teardown")
        try require(await engine.beginVisionOperation() == nil, "second vision claim refused")
        try require(!(await engine.freeMemory()), "free-memory refused during teardown")
        await teardownGate.open()
        guard let owner = await claim.value else { throw CheckError.failed("first vision claim completes") }
        try require(CleanupTrace.events.read { $0 == ["gpu", "cpu", "models", "gpu", "cpu", "cache"] },
                    "teardown drains streams before clearing the buffer cache")
        try require(await engine.cleared(), "all resident image-model state cleared before VLM load")
        CleanupTrace.events.change { $0 = [] }
        await engine.endExternalOperation(owner)
        try require(CleanupTrace.events.read { $0 == ["gpu", "cpu", "cache"] },
                    "external owner drains streams before releasing the pool")
        await engine.setBusy(true)
        try require(await engine.beginVisionOperation() == nil, "generation already busy refuses vision")
        await engine.setBusy(false)
        guard let nextOwner = await engine.beginVisionOperation() else { throw CheckError.failed("vision can restart after release") }
        await engine.endExternalOperation(owner)
        try require(await engine.snapshot().1, "stale release cannot release the new owner")
        await engine.endExternalOperation(UUID())
        try require(await engine.snapshot().1, "foreign release cannot release the owner")
        await engine.endExternalOperation(nextOwner)
        try require(await engine.freeMemory(), "free-memory works after release")
        print("PASS: \(VisionModelCatalog.all.count) selections × Describe/Ask/Compare; missing-source, snapshot, error/cancel cleanup; exclusive teardown ownership. CPU-only fakes; no ML/RAM measurement.")
    }
}
