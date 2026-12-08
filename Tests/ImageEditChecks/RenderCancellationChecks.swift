import Foundation
import AppKit

enum L10n {
    static func tr(_ text: String) -> String { text }
    static func message(_ text: String) -> String { text }
    static func errorMessage(_ error: Error) -> String { error.localizedDescription }
}
enum GenerationPrivacy { static let isDeleting = false }
enum AppLog { static func info(_ message: String) {}; static func error(_ message: String) {} }
@MainActor enum QueueNotifier {
    static var finished: [Int] = []
    static func notifyFinished(count: Int) { finished.append(count) }
}
enum ExternalModelError: Error { case unavailable, changed }
enum ModelSetupError: Error { case missing }
enum FluxEngineError: Error { case notLoaded, busy }
/// A model folder on a removable disk: the production pre-flight and failure probe ask it.
final class ModelSource: @unchecked Sendable {
    static let shared = ModelSource()
    private let lock = NSLock()
    private var connected = true
    var online: Bool {
        get { lock.withLock { connected } }
        set { lock.withLock { connected = newValue } }
    }
}
/// The task's own source: the shared one, or a pinned recipe source that can fail alone.
enum ExternalModels {
    static func requireGenerationSources(_ request: QueueCancellationFixture.Request) throws {
        guard ModelSource.shared.online else { throw ExternalModelError.unavailable }
        if let fault = request.pinnedFault { throw fault }
    }
}
/// The shared model source every task of this model uses.
enum ModelsLibrary {
    static func selection(components: [String]) throws -> [String] {
        guard ModelSource.shared.online else { throw ExternalModelError.unavailable }
        return components
    }
    static func resolve(_ selection: [String]) throws -> Int { selection.count }
}
struct LoRAUse { let path: String }
typealias GenerationRequest = QueueCancellationFixture.Request

@MainActor final class QueueCancellationFixture {
    struct Request {
        var regionComposition: String?
        var modelComponents = ["transformer", "encoder", "vae"]
        var loras: [LoRAUse] = []
        var pinnedFault: ExternalModelError?
    }
    struct Item {
        let id = UUID()
        var request: Request
        var failure: (any Error)?
        init(region: Bool, failure: (any Error)? = nil, loras: [String] = [], pinnedFault: ExternalModelError? = nil) {
            request = Request(regionComposition: region ? "region" : nil, loras: loras.map(LoRAUse.init),
                              pinnedFault: pinnedFault)
            self.failure = failure
        }
    }
    var queue: [Item] = []
    var queueRunning = false, isBusy = false, queueArmedAfterTraining = false
    var cancelledGen = false, stopKeepsCurrentItem = false, savingResult = false
    var editorOperationID: UUID?, currentItemID: UUID?, unsavedGenerationItemID: UUID?
    var isTrainingBusy: (() -> Bool)?
    var onGenerationIdle: (() -> Void)?
    var genTask: Task<Void, Never>?
    var queueDone = 0, queueTotal = 0
    var errorMessage: String?, statusMessage = "", renderPhase: String?
    var lastGenSeconds: Double?
    var previewImage: Int?, progress = 0.0
    var boundary: CheckedContinuation<Void, Never>?
    var completed: [UUID] = []
    var idleSchedules = 0
    var holdDuringSave = false
    var returnsAfterCancellation = false
    func setLocalizedStatus(_ value: String) { statusMessage = value }
    func setLocalizedError(_ value: String) { errorMessage = value }
    func scheduleIdleUnload() { idleSchedules += 1 }
    func syncModelState() async {}
    func start() { startQueue() }
    func releaseBoundary() { let next = boundary; boundary = nil; next?.resume() }

    // Run only a CPU suspension representing the pipeline's settled checkpoint.
    // Cancellation handling and queue advancement are copied from production below.
    func runOne(_ item: Item) async -> Bool {
        do { try ExternalModels.requireGenerationSources(item.request) }
        catch {
            // PRODUCTION_SOURCE_CATCH
        }
        isBusy = true
        savingResult = holdDuringSave
        defer { savingResult = false }
        do {
            await withCheckedContinuation { boundary = $0 }
            if let failure = item.failure { throw failure }
            if !returnsAfterCancellation { try Task.checkCancellation() }
            let request = item.request
            if !holdDuringSave {
                // PRODUCTION_COMPLETION_GUARD
            }
            completed.append(item.id)
            return true
        } catch is CancellationError {
            // PRODUCTION_CANCEL_CATCH
        } catch {
            // PRODUCTION_ERROR_CATCH
        }
    }
    // PRODUCTION_QUEUE_METHODS
}

@main struct RenderCancellationChecks {
    @MainActor static func require(_ okay: Bool, _ message: String) throws {
        if !okay { throw NSError(domain: message, code: 1) }
    }
    @MainActor static func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { await Task.yield() }
        try require(ready(), "queue transition timed out")
    }
    @MainActor static func run() async throws {
        let region = QueueCancellationFixture()
        region.queue = [.init(region: true), .init(region: false)]
        let original = region.queue.map(\.id)
        var idleCallbacks = 0
        region.onGenerationIdle = { idleCallbacks += 1 }
        region.start()
        try await waitUntil { region.boundary != nil }
        try require(region.isRenderingRegion && region.runStopLabel == "Stop", "active request does not own Region Stop")
        region.cancel(); region.cancel()
        try require(region.genTask?.isCancelled == true && region.isStopRequested
                    && region.runStopLabel == "Stopping…" && region.queueRunning && region.isBusy,
                    "Region Stop must cancel once and remain busy until its boundary settles")
        do {
            let unexpected = try AppOperationGate.shared.beginMaintenance(); unexpected.finish()
            throw NSError(domain: "Region released its operation before safe settlement", code: 1)
        } catch is AppOperationGate.AdmissionError {}
        region.releaseBoundary()
        try await waitUntil { !region.queueRunning }
        try require(region.queue.map(\.id) == original && region.completed.isEmpty
                    && !region.isBusy && region.genTask == nil && !region.isStopRequested
                    && region.currentItemID == nil && region.queueDone == 0 && region.queueTotal == 0
                    && region.previewImage == nil && region.progress == 0 && idleCallbacks == 1,
                    "Region cancellation lost tasks, saved output or left stale busy/preview state")
        let lease = try AppOperationGate.shared.beginMaintenance(); lease.finish()
        region.start()
        try await waitUntil { region.boundary != nil }
        try require(region.genTask?.isCancelled == false, "resume reused a cancelled task")
        region.releaseBoundary()
        try await waitUntil { region.boundary != nil && region.currentItemID == original[1] }
        region.releaseBoundary()
        try await waitUntil { !region.queueRunning }
        try require(region.queue.isEmpty && region.completed == original && idleCallbacks == 2,
                    "Run all did not resume retained Region and pending tasks in order")

        let completionRace = QueueCancellationFixture()
        completionRace.queue = [.init(region: true), .init(region: false)]
        completionRace.returnsAfterCancellation = true
        let completionIDs = completionRace.queue.map(\.id)
        completionRace.start()
        try await waitUntil { completionRace.boundary != nil }
        completionRace.cancel()
        completionRace.releaseBoundary()
        try await waitUntil { !completionRace.queueRunning }
        try require(completionRace.completed.isEmpty && completionRace.queue.map(\.id) == completionIDs,
                    "Stop during the engine-to-VM return hop published or saved a completed Region")

        let ordinary = QueueCancellationFixture()
        ordinary.queue = [.init(region: false), .init(region: true)]
        let ordinaryIDs = ordinary.queue.map(\.id)
        ordinary.start()
        try await waitUntil { ordinary.boundary != nil }
        ordinary.cancel()
        try require(ordinary.genTask?.isCancelled == false, "ordinary finish-frame behavior changed")
        ordinary.releaseBoundary()
        try await waitUntil { !ordinary.queueRunning }
        try require(ordinary.completed == [ordinaryIDs[0]] && ordinary.queue.map(\.id) == [ordinaryIDs[1]],
                    "ordinary Stop did not keep its completed image and pending task")

        let saving = QueueCancellationFixture()
        saving.queue = [.init(region: true), .init(region: false)]
        saving.holdDuringSave = true
        let savingIDs = saving.queue.map(\.id)
        saving.start()
        try await waitUntil { saving.boundary != nil }
        saving.cancel()
        try require(saving.genTask?.isCancelled == false, "Stop interrupted an already completed frame's atomic save")
        saving.releaseBoundary()
        try await waitUntil { !saving.queueRunning }
        try require(saving.completed == [savingIDs[0]] && saving.queue.map(\.id) == [savingIDs[1]],
                    "Stop during save lost the completed frame or started another queued task")

        // The model disk is unplugged before the run: no task may be consumed.
        let offline = QueueCancellationFixture()
        offline.queue = [.init(region: false), .init(region: false), .init(region: false)]
        let offlineIDs = offline.queue.map(\.id)
        ModelSource.shared.online = false
        offline.start()
        try await waitUntil { !offline.queueRunning }
        try require(offline.queue.map(\.id) == offlineIDs && offline.completed.isEmpty && offline.errorMessage != nil
                    && offline.statusMessage == "Stopped — 3 task(s) kept. Run all to resume." && !offline.isBusy,
                    "an unavailable model source consumed queued tasks")
        ModelSource.shared.online = true
        offline.start()
        for _ in offlineIDs {
            try await waitUntil { offline.boundary != nil }
            offline.releaseBoundary()
        }
        try await waitUntil { !offline.queueRunning }
        try require(offline.completed == offlineIDs && offline.queue.isEmpty,
                    "Run all did not retry every kept task after the source returned")

        // The disk leaves mid-render: the engine reports a plain read error.
        let dropped = QueueCancellationFixture()
        dropped.queue = [.init(region: false, failure: CocoaError(.fileReadUnknown)), .init(region: false)]
        let droppedIDs = dropped.queue.map(\.id)
        dropped.start()
        try await waitUntil { dropped.boundary != nil }
        ModelSource.shared.online = false
        dropped.releaseBoundary()
        try await waitUntil { !dropped.queueRunning }
        ModelSource.shared.online = true
        try require(dropped.queue.map(\.id) == droppedIDs && dropped.completed.isEmpty && dropped.errorMessage != nil
                    && !dropped.isBusy && dropped.statusMessage == "Stopped — 2 task(s) kept. Run all to resume.",
                    "a source lost during a render consumed the failed task or the pending one")

        // An engine or admission refusal is about availability, not the task.
        for refusal in [FluxEngineError.busy as any Error, AppOperationGate.AdmissionError.maintenance,
                        ExternalModelError.unavailable] {
            let refused = QueueCancellationFixture()
            refused.queue = [.init(region: false, failure: refusal), .init(region: false)]
            let refusedIDs = refused.queue.map(\.id)
            refused.start()
            try await waitUntil { refused.boundary != nil }
            refused.releaseBoundary()
            try await waitUntil { !refused.queueRunning }
            try require(refused.queue.map(\.id) == refusedIDs && refused.completed.isEmpty,
                        "an availability refusal (\(refusal)) consumed queued tasks")
        }

        // A failure of the task itself still skips only that task and the run continues.
        let invalid = QueueCancellationFixture()
        invalid.queue = [.init(region: false, failure: CocoaError(.fileReadCorruptFile)), .init(region: false)]
        let invalidIDs = invalid.queue.map(\.id)
        invalid.start()
        try await waitUntil { invalid.boundary != nil }
        invalid.releaseBoundary()
        try await waitUntil { invalid.boundary != nil && invalid.currentItemID == invalidIDs[1] }
        invalid.releaseBoundary()
        try await waitUntil { !invalid.queueRunning }
        try require(invalid.completed == [invalidIDs[1]] && invalid.queue.isEmpty,
                    "a task-specific failure stopped the run or kept the failed task")

        // A run in which every task failed must not announce finished images.
        QueueNotifier.finished = []
        let failedRun = QueueCancellationFixture()
        failedRun.queue = [.init(region: false, failure: CocoaError(.fileReadCorruptFile)),
                           .init(region: false, failure: CocoaError(.fileReadCorruptFile))]
        failedRun.start()
        for _ in 0..<2 {
            try await waitUntil { failedRun.boundary != nil }
            failedRun.releaseBoundary()
        }
        try await waitUntil { !failedRun.queueRunning }
        try require(QueueNotifier.finished.isEmpty && failedRun.queue.isEmpty
                    && failedRun.statusMessage.hasPrefix("Queue finished: 0 made, 2 skipped/failed."),
                    "a queue run with no finished image announced success")
        let mixed = QueueCancellationFixture()
        mixed.queue = [.init(region: false, failure: CocoaError(.fileReadCorruptFile)), .init(region: false)]
        mixed.start()
        for _ in 0..<2 {
            try await waitUntil { mixed.boundary != nil }
            mixed.releaseBoundary()
        }
        try await waitUntil { !mixed.queueRunning }
        try require(QueueNotifier.finished == [1], "a partly successful queue run was not announced with its real count")
        print("PASS: production Region Stop/queue state machine, deferred lease release, idempotent Stop, resume, ordinary compatibility and save boundary")
        print("PASS: unavailable model sources and engine refusals stop the run and keep every task; task errors skip only that task")

        // What belongs to one task skips that task; what is temporarily away keeps the queue.
        func outcome(_ first: QueueCancellationFixture.Item) async throws -> (kept: Bool, completed: Int) {
            let run = QueueCancellationFixture()
            run.queue = [first, .init(region: false)]
            let ids = run.queue.map(\.id)
            run.start()
            while run.queueRunning {
                try await waitUntil { run.boundary != nil || !run.queueRunning }
                run.releaseBoundary()
            }
            try await waitUntil { !run.queueRunning }
            if run.queue.map(\.id) == ids && run.completed.isEmpty && run.errorMessage != nil { return (true, 0) }
            try require(run.queue.isEmpty && run.completed == [ids[1]] && run.errorMessage == nil,
                        "a skipped task did not let the rest of the run continue")
            return (false, run.completed.count)
        }
        let absentVolume = "/Volumes/typhoon-fixture-absent-\(UUID().uuidString)/adapter.safetensors"
        let absentFile = NSTemporaryDirectory() + "typhoon-fixture-absent-\(UUID().uuidString)/adapter.safetensors"
        try require(try await outcome(.init(region: false, failure: ExternalModelError.changed, loras: [absentFile])).kept == false,
                    "a task whose own LoRA changed stopped the run for every task behind it")
        try require(try await outcome(.init(region: false, failure: CocoaError(.fileReadNoSuchFile), loras: [absentVolume])).kept,
                    "a task whose LoRA volume is unplugged was consumed")
        try require(try await outcome(.init(region: false, failure: CocoaError(.fileReadNoSuchFile), loras: [absentFile])).kept == false,
                    "a task whose LoRA file is gone from a reachable volume stopped the run")
        try require(try await outcome(.init(region: false, pinnedFault: .changed)).kept == false,
                    "a task whose own recipe source differs stopped the run for every task behind it")
        try require(try await outcome(.init(region: false, pinnedFault: .unavailable)).kept,
                    "a task whose pinned source is on an offline volume was consumed")
        let present: (String) -> Bool = { $0 == "/Volumes/Present" }
        try require(QueueCancellationFixture.volumeIsAway("/Volumes/Away/a.safetensors", exists: present)
                    && !QueueCancellationFixture.volumeIsAway("/Volumes/Present/a.safetensors", exists: present)
                    && !QueueCancellationFixture.volumeIsAway("/Users/fixture/a.safetensors", exists: present)
                    && !QueueCancellationFixture.volumeIsAway("/Volumes", exists: present),
                    "volume reachability misjudged a path")
        print("PASS: own LoRA/recipe faults skip one task; offline volumes for sources, pinned sources and LoRAs keep the queue")
        print("PASS: the finished-queue notification is sent only when the run made at least one image")
    }
    @MainActor static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error)"); exit(1) }
    }
}
