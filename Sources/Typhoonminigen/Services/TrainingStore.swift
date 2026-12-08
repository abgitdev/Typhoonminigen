import Foundation

/// Owns the LoRA-training data on disk: two JSON indexes (workshops + runs) plus
/// the per-workshop image folders and per-run output folders under AppPaths.training.
/// An actor so saves/deletes are serialized and safe to call from anywhere — same
/// shape as `GenerationStore`.
actor TrainingStore {
    private(set) var workshops: [Workshop] = []
    private(set) var runs: [TrainingRun] = []
    private var rawLastError: String?
    private(set) var lastErrorMessage: L10n.Message?
    var lastError: String? {
        get { lastErrorMessage.map(L10n.tr) ?? rawLastError }
        set { rawLastError = newValue; lastErrorMessage = nil }
    }
    private func setLastError(_ message: L10n.Message) { rawLastError = nil; lastErrorMessage = message }

    private let root: URL
    private let beforeWrite: (@Sendable (URL) throws -> Void)?
    private let beforeRead: (@Sendable (URL) throws -> Void)?
    private var workshopsIndex: URL { root.appendingPathComponent("workshops.json") }
    private var runsIndex: URL { root.appendingPathComponent("runs.json") }
    private var workshopsDir: URL { root.appendingPathComponent("Workshops", isDirectory: true) }
    private var runsDir: URL { root.appendingPathComponent("Runs", isDirectory: true) }

    init(root: URL = AppPaths.training, beforeWrite: (@Sendable (URL) throws -> Void)? = nil,
         beforeRead: (@Sendable (URL) throws -> Void)? = nil) {
        self.root = root
        self.beforeWrite = beforeWrite
        self.beforeRead = beforeRead
        // Read/recovery is lazy: initialization cannot bypass maintenance or a failed lock.
    }

    private static func validWorkshop(_ w: Workshop) -> Bool {
        w.images.allSatisfy { StoredPath.isComponent($0.fileName) }
            && (w.coverImageFileName.map(StoredPath.isComponent) ?? true)
    }
    private static func validRun(_ r: TrainingRun) -> Bool {
        r.runtime.checkpoints.allSatisfy { cp in
            cp.step >= 0 && cp.dirName == "checkpoint_\(String(format: "%06d", cp.step))"
                && cp.validationImageNames.allSatisfy { rel in
                    let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
                    return parts.count == 2 && parts[0] == cp.dirName && StoredPath.isComponent(String(parts[1]))
                }
        }
    }
    private func reloadIndexes() throws {
        let loadedWorkshops = try loadIndex(Workshop.self, from: workshopsIndex)
        let loadedRuns = try loadIndex(TrainingRun.self, from: runsIndex)
        guard loadedWorkshops.allSatisfy(Self.validWorkshop), loadedRuns.allSatisfy(Self.validRun) else {
            throw StoredPath.Failure.invalidName
        }
        // Publish both snapshots only after both reads have succeeded.
        workshops = loadedWorkshops
        runs = loadedRuns.map { value in
            var run = value
            guard let output = try? StoredPath.child(run.id.uuidString, in: runsDir) else { return run }
            for i in run.runtime.checkpoints.indices {
                let names = TrainingValidationArtifacts.names(for: run.runtime.checkpoints[i], in: output)
                if !names.isEmpty { run.runtime.checkpoints[i].validationImageNames = names }
            }
            return run
        }
    }
    private func transaction<T>(continuing parent: AppOperationGate.Lease? = nil,
                                _ action: () throws -> T) throws -> T {
        do {
            let operation = try AppOperationGate.shared.beginOperation(continuing: parent); defer { operation.finish() }
            let lock = try StorageFileLock.acquire(at: root.appendingPathComponent(".training-index.lock")); defer { lock.unlock() }
            try StorageTransaction.recover(in: root)
            try reloadIndexes()
            if TrainingRecoveryRegistry.claim(root) {
                let previous = runs
                runs = runs.map(Self.recoverInterrupted).map(recoverCheckpoints)
                do { if runs != previous { try persistRuns() } }
                catch {
                    runs = previous
                    TrainingRecoveryRegistry.release(root)
                    throw error
                }
            }
            let result = try action()
            lastError = nil
            return result
        } catch {
            setLastError(L10n.errorMessage(error))
            throw error
        }
    }

    /// A run persisted as actively preparing/loading/training means the app quit mid-run — nothing is
    /// running now, so present it as Paused (its saved checkpoints let it resume via the engine's
    /// autoResume; with no checkpoint yet it simply restarts fresh).
    private static func recoverInterrupted(_ run: TrainingRun) -> TrainingRun {
        guard run.status == .preparing || run.status == .loadingModel || run.status == .training else { return run }
        var r = run
        r.status = .paused
        r.runtime.message = L10n.tr("Interrupted — open it to resume.")
        return r
    }

    /// Checkpoints the engine committed whose event never reached the index (crash, or the quit
    /// deadline during a stop checkpoint or preview). Without them a resumable, publishable
    /// checkpoint stays invisible in the review. Same completeness test as the engine's resume:
    /// weights present and a training state for exactly that step.
    private func recoverCheckpoints(_ run: TrainingRun) -> TrainingRun {
        struct StateProbe: Decodable { let currentStep: Int }
        let fm = FileManager.default
        guard run.status != .draft, let output = try? StoredPath.child(run.id.uuidString, in: runsDir),
              let entries = try? fm.contentsOfDirectory(atPath: output.path) else { return run }
        let known = Set(run.runtime.checkpoints.map(\.step))
        var recovered = run
        for name in entries where name.hasPrefix("checkpoint_") {
            guard let step = Int(name.dropFirst("checkpoint_".count)), step >= 0, !known.contains(step),
                  name == "checkpoint_\(String(format: "%06d", step))",
                  let directory = try? StoredPath.child(name, in: output),
                  fm.fileExists(atPath: directory.appendingPathComponent("lora.safetensors").path),
                  let data = try? Data(contentsOf: directory.appendingPathComponent("training_state.json")),
                  (try? JSONDecoder().decode(StateProbe.self, from: data))?.currentStep == step else { continue }
            var checkpoint = TrainingCheckpoint(step: step, dirName: name)
            checkpoint.validationImageNames = TrainingValidationArtifacts.names(for: checkpoint, in: output)
            recovered.runtime.checkpoints.append(checkpoint)
        }
        if recovered.runtime.checkpoints.count != run.runtime.checkpoints.count {
            recovered.runtime.checkpoints.sort { $0.step < $1.step }
        }
        return recovered
    }

    // MARK: Persistence

    /// Missing is empty; unreadable or malformed is an error. Keep the original intact
    /// so a later mutation cannot replace an unreadable index with a nearly empty one.
    private func loadIndex<T: Decodable>(_ type: T.Type, from url: URL) throws -> [T] {
        _ = try StoredPath.child(url.lastPathComponent, in: root)
        try beforeRead?(url)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try JSONDecoder().decode([T].self, from: data)
    }

    private func persistWorkshops() throws {
        try beforeWrite?(workshopsIndex)
        let data = try PreservedJSON.encode(workshops, at: workshopsIndex)
        try data.write(to: workshopsIndex, options: .atomic)
    }

    private func persistRuns() throws {
        try beforeWrite?(runsIndex)
        let data = try PreservedJSON.encode(runs, at: runsIndex)
        try data.write(to: runsIndex, options: .atomic)
    }

    // MARK: Reads

    func allWorkshops() -> [Workshop] { refresh(); return workshops.sorted { $0.updatedAt > $1.updatedAt } }
    func allRuns() -> [TrainingRun] { refresh(); return runs.sorted { $0.createdAt > $1.createdAt } }
    func run(_ id: UUID) -> TrainingRun? { refresh(); return runs.first { $0.id == id } }
    private func refresh() {
        do { try transaction {} } catch { AppLog.error("Training index read failed") }
    }

    @discardableResult
    func upsert(_ workshop: Workshop) throws -> Workshop {
        try transaction { try saveWorkshop(workshop) }
    }
    private func saveWorkshop(_ workshop: Workshop) throws -> Workshop {
        guard Self.validWorkshop(workshop) else { throw StoredPath.Failure.invalidName }
        var w = workshop
        let revision = workshops.first { $0.id == w.id }?.storageRevision ?? 0
        guard (w.storageRevision ?? 0) == revision, revision < UInt64.max else { throw DataMigration.Failure.conflict }
        w.storageRevision = revision + 1
        w.updatedAt = Date()
        let snapshot = workshops
        if let idx = workshops.firstIndex(where: { $0.id == w.id }) { workshops[idx] = w }
        else { workshops.insert(w, at: 0) }
        do { try persistWorkshops() } catch { workshops = snapshot; throw error }
        return w
    }
    @discardableResult
    func mutateWorkshop(_ id: UUID, _ mutation: @Sendable (inout Workshop) -> Void) throws -> Workshop? {
        try transaction {
            guard var w = workshops.first(where: { $0.id == id }) else { return nil }
            mutation(&w)
            return try saveWorkshop(w)
        }
    }

    func removeImage(_ refID: UUID, from id: UUID) throws {
        try transaction {
            guard var workshop = workshops.first(where: { $0.id == id }),
                  let ref = workshop.images.first(where: { $0.id == refID }) else { return }
            let images = try StoredPath.relative("\(id.uuidString)/images", in: workshopsDir)
            let file = try StoredPath.child(ref.fileName, in: images)
            workshop.images.removeAll { $0.id == refID }
            guard (workshop.storageRevision ?? 0) < UInt64.max else { throw DataMigration.Failure.conflict }
            workshop.storageRevision = (workshop.storageRevision ?? 0) + 1
            workshop.updatedAt = Date()
            if workshop.coverImageFileName == ref.fileName { workshop.coverImageFileName = nil }
            let next = workshops.map { $0.id == id ? workshop : $0 }
            try beforeWrite?(workshopsIndex)
            try StorageTransaction.delete([file], updates: [.init(url: workshopsIndex, data: try PreservedJSON.encode(next, at: workshopsIndex))], in: root)
            workshops = next
        }
    }

    /// `forgedFrom`: a forged run's folder, frozen under `Training/.forge-<id>`, becomes
    /// `Runs/<id>` together with its new record under the index lock. Until then nothing under
    /// `Runs/` exists for it, so an interrupted forge can only ever leave a `.forge-` folder.
    @discardableResult
    func upsert(_ run: TrainingRun, forgedFrom staging: URL? = nil) throws -> TrainingRun {
        try transaction {
            guard let staging else { return try saveRun(run) }
            let fm = FileManager.default
            guard !runs.contains(where: { $0.id == run.id }) else { throw DataMigration.Failure.conflict }
            let source = try StoredPath.child(staging.lastPathComponent, in: root)
            guard source.standardizedFileURL.path == staging.standardizedFileURL.path else { throw StoredPath.Failure.outsideRoot }
            let destination = try StoredPath.child(run.id.uuidString, in: runsDir)
            guard !fm.fileExists(atPath: destination.path) else { throw DataMigration.Failure.conflict }
            try fm.createDirectory(at: runsDir, withIntermediateDirectories: true)
            try fm.moveItem(at: source, to: destination)
            do { return try saveRun(run) } catch {
                if (try? fm.moveItem(at: destination, to: source)) == nil {
                    AppLog.error("Forged run folder could not be returned to staging")
                }
                throw error
            }
        }
    }
    private func saveRun(_ input: TrainingRun) throws -> TrainingRun {
        var run = input
        let revision = runs.first { $0.id == run.id }?.storageRevision ?? 0
        guard (run.storageRevision ?? 0) == revision, revision < UInt64.max else { throw DataMigration.Failure.conflict }
        run.storageRevision = revision + 1
        // JSON has no NaN/Inf: one such loss would make this and every later index write fail.
        run.runtime.lossHistory.removeAll { !$0.isFinite }
        guard Self.validRun(run) else { throw StoredPath.Failure.invalidName }
        let snapshot = runs
        if let idx = runs.firstIndex(where: { $0.id == run.id }) { runs[idx] = run }
        else { runs.insert(run, at: 0) }
        do { try persistRuns() } catch { runs = snapshot; throw error }
        return run
    }
    @discardableResult
    func mutateRun(_ id: UUID, continuing parent: AppOperationGate.Lease? = nil,
                   _ mutation: @Sendable (inout TrainingRun) -> Void) throws -> TrainingRun? {
        try transaction(continuing: parent) {
            guard var r = runs.first(where: { $0.id == id }) else { return nil }
            mutation(&r)
            return try saveRun(r)
        }
    }
    /// Runtime writers own telemetry/status only. Publication, recipe and identity are merged
    /// in the same transaction, so queued events cannot erase Publish or Extend.
    @discardableResult
    func beginRuntimeSession(_ run: TrainingRun) throws -> TrainingRun? {
        try mutateRun(run.id) { latest in
            latest.runtime = run.runtime
            latest.status = run.status
        }
    }
    @discardableResult
    func updateRuntime(_ run: TrainingRun, continuing parent: AppOperationGate.Lease? = nil) throws -> TrainingRun? {
        try mutateRun(run.id, continuing: parent) { latest in
            guard latest.runtime.sessionID == run.runtime.sessionID,
                  (run.runtime.eventRevision ?? 0) >= (latest.runtime.eventRevision ?? 0) else { return }
            let reclaimed = max(latest.runtime.reclaimedBytes ?? 0, run.runtime.reclaimedBytes ?? 0)
            latest.runtime = run.runtime
            latest.runtime.reclaimedBytes = reclaimed
            latest.runtime.totalSteps = latest.params.maxSteps
            latest.status = run.status
            if latest.publishedCheckpointStep != nil && run.status == .completed { latest.status = .published }
        }
    }
    @discardableResult
    func markPublished(_ id: UUID, step: Int) throws -> TrainingRun? {
        try mutateRun(id) { run in
            run.publishedCheckpointStep = step
            if !run.status.isActive { run.status = .published }
        }
    }

    /// Serialize retention with publication/index writers, so protected steps are read
    /// when pruning actually starts rather than from a stale event-time snapshot.
    func pruneCheckpoints(_ id: UUID, keepLast: Int) throws -> TrainingRun? {
        try transaction {
            guard var run = runs.first(where: { $0.id == id }) else { return nil }
            let output = try StoredPath.child(id.uuidString, in: runsDir)
            let exempt = Set(run.publishedCheckpointStep.map { [$0] } ?? [])
            let freed = TrainingService.pruneCheckpoints(in: output, keepLast: keepLast, exempt: exempt)
            run.runtime.reclaimedBytes = (run.runtime.reclaimedBytes ?? 0) + freed
            return try saveRun(run)
        }
    }

    func deleteCheckpoint(_ step: Int, in id: UUID) throws {
        try transaction {
            guard step >= 0, var run = runs.first(where: { $0.id == id }) else { return }
            guard ![TrainingRunStatus.preparing, .loadingModel, .training].contains(run.status) else {
                throw StoredPath.Failure.busy
            }
            let output = try StoredPath.child(id.uuidString, in: runsDir)
            let source = try StoredPath.child("checkpoint_\(String(format: "%06d", step))", in: output)
            run.runtime.checkpoints.removeAll { $0.step == step }
            guard (run.storageRevision ?? 0) < UInt64.max else { throw DataMigration.Failure.conflict }
            run.storageRevision = (run.storageRevision ?? 0) + 1
            if run.publishedCheckpointStep == step {
                run.publishedCheckpointStep = nil
                if run.status == .published { run.status = .completed }
            }
            let next = runs.map { $0.id == id ? run : $0 }
            try beforeWrite?(runsIndex)
            try StorageTransaction.delete([source], updates: [.init(url: runsIndex, data: try PreservedJSON.encode(next, at: runsIndex))], in: root)
            runs = next
        }
    }

    func deleteRun(_ id: UUID) throws {
        try transaction {
            guard runs.contains(where: { $0.id == id }) else { return }
            try deleteRecords(workshopID: nil, runIDs: [id])
            removeStagingResidue()
        }
    }
    func deleteWorkshop(_ id: UUID) throws {
        try transaction {
            guard workshops.contains(where: { $0.id == id }) else { return }
            try deleteRecords(workshopID: id, runIDs: runs.filter { $0.workshopId == id }.map(\.id))
            removeStagingResidue()
        }
    }
    /// Launch-time sweep of the residue described at `removeStagingResidue`.
    func sweepResidue() throws { try transaction { removeStagingResidue() } }

    /// Staging an interrupted forge or publish left behind (crash, or Quit Anyway during a
    /// long freeze): `.forge-<UUID>` holds copies of private photos and captions, and
    /// `.publish-<UUID>` an adapter copy; no delete would ever reach them. Only these exact
    /// staging names directly under the training root are considered — run folders under
    /// `Runs/` are never looked at — and only when their content is exactly what forge or
    /// publish writes there: a `.forge-` folder holding nothing but `dataset/`, a `.publish-`
    /// folder holding only regular files. Symlinks are never followed or removed through.
    /// Runs inside a transaction (both indexes decoded) and only once an index file exists:
    /// no forge or publish can have happened before a workshop was saved. Folders of a forge
    /// or publish in progress in this process are left alone.
    private func removeStagingResidue() {
        let fm = FileManager.default
        func type(_ url: URL) -> FileAttributeType? {
            (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType   // does not follow links
        }
        guard type(root) == .typeDirectory,
              fm.fileExists(atPath: workshopsIndex.path) || fm.fileExists(atPath: runsIndex.path) else { return }
        for entry in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let name = entry.lastPathComponent
            let forge = name.hasPrefix(".forge-") && UUID(uuidString: String(name.dropFirst(".forge-".count))) != nil
            let publish = name.hasPrefix(".publish-") && UUID(uuidString: String(name.dropFirst(".publish-".count))) != nil
            guard forge || publish, type(entry) == .typeDirectory, !TrainingStaging.isLive(entry),
                  let contents = try? fm.contentsOfDirectory(atPath: entry.path) else { continue }
            let onlyStaging = forge
                ? contents.allSatisfy { $0 == "dataset" && type(entry.appendingPathComponent($0)) == .typeDirectory }
                : contents.allSatisfy { type(entry.appendingPathComponent($0)) == .typeRegular }
            guard onlyStaging else { continue }
            if (try? fm.removeItem(at: entry)) == nil { AppLog.error("Training staging residue could not be removed") }
        }
    }
    /// Stage owned folders, write indexes, then remove staged files. If persistence fails,
    /// restore folders and in-memory indexes before surfacing the error.
    private func deleteRecords(workshopID: UUID?, runIDs: [UUID]) throws {
        var sources = try runIDs.map { try StoredPath.child($0.uuidString, in: runsDir) }
        if let workshopID { sources.append(try StoredPath.child(workshopID.uuidString, in: workshopsDir)) }
        let nextRuns = runs.filter { !runIDs.contains($0.id) }
        let nextWorkshops = workshops.filter { $0.id != workshopID }
        try beforeWrite?(runsIndex)
        var updates = [StorageTransaction.Update(url: runsIndex, data: try PreservedJSON.encode(nextRuns, at: runsIndex))]
        if workshopID != nil {
            try beforeWrite?(workshopsIndex)
            updates.append(.init(url: workshopsIndex, data: try PreservedJSON.encode(nextWorkshops, at: workshopsIndex)))
        }
        try StorageTransaction.delete(sources, updates: updates, in: root)
        runs = nextRuns; workshops = nextWorkshops
    }
}

/// Folders of a forge or publish in progress in this process: they exist before (or without)
/// a run record, so the residue sweep must not take them for crash leftovers.
final class TrainingStaging: @unchecked Sendable {
    private static let shared = TrainingStaging()
    private let lock = NSLock()
    private var live: Set<String> = []
    static func begin(_ url: URL) {
        shared.lock.lock(); defer { shared.lock.unlock() }
        shared.live.insert(url.standardizedFileURL.path)
    }
    static func end(_ url: URL) {
        shared.lock.lock(); defer { shared.lock.unlock() }
        shared.live.remove(url.standardizedFileURL.path)
    }
    static func isLive(_ url: URL) -> Bool {
        shared.lock.lock(); defer { shared.lock.unlock() }
        return shared.live.contains(url.standardizedFileURL.path)
    }
}

/// Recover interrupted telemetry once per process/root, never when a second store attaches
/// to an active run in the same process. No account preferences or singleton file paths.
private final class TrainingRecoveryRegistry: @unchecked Sendable {
    static let shared = TrainingRecoveryRegistry()
    private let lock = NSLock()
    private var roots: Set<String> = []
    static func release(_ root: URL) {
        shared.lock.lock(); defer { shared.lock.unlock() }
        shared.roots.remove(root.standardizedFileURL.path)
    }
    static func claim(_ root: URL) -> Bool {
        shared.lock.lock(); defer { shared.lock.unlock() }
        return shared.roots.insert(root.standardizedFileURL.path).inserted
    }
}
