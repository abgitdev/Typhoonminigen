import Foundation
import CoreGraphics

enum L10n {
    typealias Message = String
    static func tr(_ value: String) -> String { value }
    static func errorMessage(_ error: any Error) -> String { "synthetic read failure" }
}
enum ModelTier: String { case klein4B, klein9B }
enum ImageEditModelPolicy {
    static func canEditNineB(installedGB: Int) -> Bool { true }
    static func openingTiers(appTier: ModelTier, sourceTier: ModelTier?, installedLimit: Int,
                             installedGB: Int) -> (preferred: ModelTier, fallback: ModelTier?) { (appTier, sourceTier) }
}
enum GenerationPrivacy { static let isDeleting = false }
struct ImageEditMask: Sendable { var isEmpty = false }
struct ImageEditRaster: Sendable {}
@MainActor final class ImageEditSession {
    enum Mode { case remove, modify }
    struct Version { let image: CGImage; let raster = ImageEditRaster() }
    let id = UUID()
    var revision = UUID()
    var mode = Mode.remove
    var prompt = ""
    var mask = ImageEditMask()
    var removalNamingRevision: UUID?
    var removalObjectName: String?
    var error: String?
    let current: Version
    init(image: CGImage, generationID: UUID?, sourceName: String?, sourceTier: ModelTier?, canUse9BEdits: Bool,
         defaultTier: ModelTier? = nil, fallbackTier: ModelTier? = nil) throws {
        current = Version(image: image)
    }
    func setLocalizedError(_ error: String) { self.error = error }
    func cancelMaskRefresh() {}
    var startWaitsForModelCheck = false
}
/// The editor's model check carries the parts it found; their content is irrelevant here.
struct ModelBundleSelection: Sendable {}
enum ImportableComponent: Sendable { case encoder }
final class ReadGate: @unchecked Sendable {
    let image: CGImage
    let fail: Bool
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    private var completed = false
    var hasStarted: Bool { lock.withLock { started } }
    var hasCompleted: Bool { lock.withLock { completed } }
    init(image: CGImage, fail: Bool = false) { self.image = image; self.fail = fail }
    func load() throws -> CGImage {
        lock.withLock { started = true }
        semaphore.wait()
        defer { lock.withLock { completed = true } }
        if fail { throw CocoaError(.fileReadUnknown) }
        return image
    }
    func finish() { semaphore.signal() }
}
final class LoadRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var gates: [String: ReadGate] = [:]
    func add(_ key: String, _ gate: ReadGate) { lock.withLock { gates[key] = gate } }
    func load(_ key: String) throws -> CGImage {
        guard let gate = lock.withLock({ gates[key] }) else { throw CocoaError(.fileNoSuchFile) }
        return try gate.load()
    }
}
enum ImageEditPhotoLoader {
    static let registry = LoadRegistry()
    static func load(from url: URL) throws -> CGImage { try registry.load(url.lastPathComponent) }
}
final class NamingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var callsValue = 0
    private var stoppedValue = 0
    private var released = false
    var calls: Int { lock.withLock { callsValue } }
    var stopped: Int { lock.withLock { stoppedValue } }
    func identify() throws -> String? {
        lock.withLock { callsValue += 1 }
        defer { lock.withLock { stoppedValue += 1 } }
        while !Task.isCancelled && !lock.withLock({ released }) { Thread.sleep(forTimeInterval: 0.001) }
        try Task.checkCancellation()
        return "cat"
    }
    func finish() { lock.withLock { released = true } }
}
@MainActor final class VM {
    // EXACT_EDITOR_PROPERTIES
    var isBusy = false, queueRunning = false, isDescribing = false
    var queueArmedAfterTraining = false
    var isTrainingBusy: (() -> Bool)?
    var queueStarts = 0
    var ramGB = 32
    var maxGenArea = 1024 * 1024
    var tier = ModelTier.klein4B
    var privacyRevision = 0
    var errorMessage: String?
    var imageEditObjectName: @Sendable (ImageEditRaster, ImageEditMask) throws -> String? = { _, _ in nil }
    func runAll() { queueStarts += 1; queueRunning = true }
    func trainingDidBecomeIdle() { restartArmedQueueIfReady() }
    func setLocalizedError(_ error: String) { errorMessage = error }
    func refreshImageEditAvailability() {}
    func prepareImageObjectSelection() {}
    func releaseSelectionModelKeptForEditor() {}
    // EXACT_EDITOR_METHODS
}

@main struct EditorLifecycleRegressionChecks {
    @MainActor static var failures = 0
    @MainActor static func check(_ ok: Bool, _ area: String, _ behavior: String) {
        print("\(ok ? "PASS" : "FAIL"): \(area): \(behavior)")
        if !ok { failures += 1 }
    }
    @MainActor static func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline { await Task.yield() }
        return condition()
    }
    @MainActor static func settleRead(_ gate: ReadGate) async {
        _ = await waitUntil { gate.hasCompleted }
        // Both the --source-ref and the current editor code expose
        // fire-and-forget entry points. Allow the ready
        // actor callback to run after the synchronous fake read returns.
        try? await Task.sleep(for: .milliseconds(30))
    }
    static func image() -> CGImage {
        let bytes = [UInt8](repeating: 120, count: 16 * 16 * 4)
        return CGImage(width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 64, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
    }
    @MainActor static func main() async {
        let source = image()
        let queue = VM()
        queue.queueArmedAfterTraining = true
        queue.isBusy = true
        queue.trainingDidBecomeIdle()
        check(queue.queueStarts == 0 && queue.queueArmedAfterTraining,
            "armed queue", "training idle preserves armed queue while editor owns busy state")
        queue.isBusy = false
        queue.trainingDidBecomeIdle()
        check(queue.queueStarts == 1 && !queue.queueArmedAfterTraining,
            "armed queue", "editor release allows armed queue to start exactly once")

        let open = VM()
        open.openImageEditor(image: source, id: nil, name: nil)
        let slow = ReadGate(image: source)
        ImageEditPhotoLoader.registry.add("slow.png", slow)
        open.openImageEditor(from: URL(fileURLWithPath: "/synthetic/slow.png"))
        _ = await waitUntil { slow.hasStarted }
        open.openImageEditor(image: source, id: nil, name: nil)
        let directID = open.imageEditor!.id
        open.imageEditor!.prompt = "preserve newer prompt"
        slow.finish(); await settleRead(slow)
        check(open.imageEditor?.id == directID && open.imageEditor?.prompt == "preserve newer prompt",
            "photo load", "late photo load preserves newer direct editor and prompt")

        let close = VM()
        close.openImageEditor(image: source, id: nil, name: nil)
        let late = ReadGate(image: source)
        ImageEditPhotoLoader.registry.add("late.png", late)
        close.openImageEditor(from: URL(fileURLWithPath: "/synthetic/late.png"))
        _ = await waitUntil { late.hasStarted }
        close.imageEditor = nil
        late.finish(); await settleRead(late)
        check(close.imageEditor == nil, "photo load", "closing editor prevents pending photo from reopening it")

        let error = VM()
        error.openImageEditor(image: source, id: nil, name: nil)
        let broken = ReadGate(image: source, fail: true)
        ImageEditPhotoLoader.registry.add("broken.png", broken)
        error.openImageEditor(from: URL(fileURLWithPath: "/synthetic/broken.png"))
        _ = await waitUntil { broken.hasStarted }
        error.imageEditor = nil
        broken.finish(); await settleRead(broken)
        check(error.errorMessage == nil, "photo load", "retired load error does not overwrite current UI")

        let naming = VM()
        naming.openImageEditor(image: source, id: nil, name: nil)
        let duplicate = NamingProbe()
        naming.imageEditObjectName = { _, _ in try duplicate.identify() }
        let hint = Task { @MainActor in await naming.refreshImageEditRemovalName() }
        _ = await waitUntil { duplicate.calls > 0 }
        let preview = Task { @MainActor in await naming.refreshImageEditRemovalName() }
        try? await Task.sleep(for: .milliseconds(30))
        let calls = duplicate.calls
        duplicate.finish(); await hint.value; await preview.value
        check(calls == 1, "object naming", "simultaneous hint and Preview share one classifier")
        naming.imageEditor!.revision = UUID()
        let cancellation = NamingProbe()
        naming.imageEditObjectName = { _, _ in try cancellation.identify() }
        let cancelled = Task { @MainActor in await naming.refreshImageEditRemovalName() }
        _ = await waitUntil { cancellation.calls > 0 }
        cancelled.cancel()
        try? await Task.sleep(for: .milliseconds(50))
        let stopped = cancellation.stopped == 1
        // A failing --source-ref version must exit cleanly rather than hang its worker.
        cancellation.finish(); await cancelled.value
        check(stopped, "object naming", "cancelling the hint actually stops the detached classifier")
        do {
            let lease = try AppOperationGate.shared.beginMaintenance()
            lease.finish()
            check(true, "object naming", "settled classifier releases data-operation lease")
        } catch { check(false, "object naming", "settled classifier releases data-operation lease") }
        print("\(failures) behavioral regression failures")
        exit(failures == 0 ? 0 : 1)
    }
}
