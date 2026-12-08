import Foundation
import CryptoKit

/// A generation keeps these identities, never a mutable "first installed" model slot.
struct ModelArtifactReference: Codable, Hashable, Sendable {
    let id: String
    let component: ImportableComponent
    let manifestDigest: String
    let origin: String?
    let revision: String?
    var details: ModelArtifactDetails? = nil
    var provenance: ModelSourceProvenance? = nil

    init(_ record: ExternalModelStore.Record) {
        id = record.id; component = record.component
        origin = record.origin; revision = record.revision
        details = record.details; provenance = record.provenance
        let text = (record.manifest ?? []).map { "\($0.name)|\($0.size)|\($0.digest)" }.joined(separator: "\n")
        manifestDigest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Enriching source descriptions must not invalidate a previously queued artifact.
    func matchesIdentity(_ other: Self) -> Bool {
        id == other.id && component == other.component && manifestDigest == other.manifestDigest
    }
}

struct ModelBundleSelection: Codable, Hashable, Sendable {
    let transformer: ModelArtifactReference
    let encoder: ModelArtifactReference
    let vae: ModelArtifactReference
    var references: [ModelArtifactReference] { [transformer, encoder, vae] }

    func matchesIdentity(_ other: Self) -> Bool {
        zip(references, other.references).allSatisfy { $0.matchesIdentity($1) }
    }
}

/// The connection IDs the render queue uses. Forgetting a connection checks them and writes
/// the registry under this lock, so no ID can be pinned between that check and that write.
/// The queue is published just before the pins are updated, so a render queued in that
/// moment is not yet covered; only a provably absent connection is ever forgotten. Folder
/// checks and hashing finish before this lock is taken.
final class ModelConnectionPins: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    func update(_ ids: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        self.ids = ids
    }

    func snapshot() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return ids
    }

    func withUnpinnedConnection(_ id: String, _ write: () throws -> Void) rethrows -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !ids.contains(id) else { return false }
        try write()
        return true
    }
}

/// A folder explicitly chosen for new downloads. Its bookmark grants write access;
/// imported originals keep the separate read-only bookmarks in ExternalModelStore.
struct ModelStorageLocation: Codable, Equatable, Sendable {
    var url: URL
    var bookmark: Data?
    var volumeID: String?
    var relativePath: String?

    init(url: URL) throws {
        self.url = url.resolvingSymlinksInPath()
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey, .isDirectoryKey]),
              values.isDirectory == true else { throw ModelSetupError.destination }
        volumeID = values.volumeUUIDString
        relativePath = values.volume.flatMap { ExternalModelStore.volumeRelativePath(of: self.url, in: $0) }
        bookmark = (try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    /// Does not create directories: an unplugged /Volumes target must never become a
    /// new directory on the system volume. The caller holds security scope while writing.
    func resolve() throws -> URL { try resolvedLocation().url }

    /// The volume can disappear after preflight but before a filesystem write.
    /// Normalize that race only when the chosen folder is actually unavailable;
    /// missing files within an available folder retain their original diagnosis.
    func normalizedDownloadError(_ error: Error) -> Error {
        guard let cocoa = error as? CocoaError,
              cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile,
              (try? resolve()) == nil else { return error }
        return ModelSetupError.destination
    }

    /// A bookmark follows a renamed folder, but the path and volume-relative
    /// fallback in the journal must follow it too. Refresh stale bookmark data
    /// while the resolved security scope is available.
    func resolvedLocation() throws -> Self {
        guard url.isFileURL, relativePath.map({ $0.isEmpty || StoredPath.isRelative($0) }) ?? true else { throw ModelSetupError.destination }
        var candidate = url
        var stale = false
        if let bookmark {
            if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting, .withSecurityScope],
                                       relativeTo: nil, bookmarkDataIsStale: &stale) {
                candidate = resolved
            } else if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                              relativeTo: nil, bookmarkDataIsStale: &stale) {
                // Unsandboxed installations may have stored the ordinary-bookmark
                // fallback from init; those bookmarks also track folder renames.
                candidate = resolved
            }
        }
        let candidateScope = candidate.startAccessingSecurityScopedResource()
        let candidateVolumeID = try? candidate.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        if candidateScope { candidate.stopAccessingSecurityScopedResource() }
        if let volumeID, candidateVolumeID != volumeID,
           let relativePath {
            for volume in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? [] {
                if (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volumeID {
                    candidate = relativePath.isEmpty ? volume : try StoredPath.relative(relativePath, in: volume); break
                }
            }
        }
        let scope = candidate.startAccessingSecurityScopedResource()
        defer { if scope { candidate.stopAccessingSecurityScopedResource() } }
        guard let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .volumeUUIDStringKey]),
              values.isDirectory == true, volumeID == nil || values.volumeUUIDString == volumeID else {
            throw ModelSetupError.destination
        }
        candidate = candidate.resolvingSymlinksInPath()
        guard stale || candidate != url else { return self }
        var refreshed = try Self(url: candidate)
        refreshed.bookmark = refreshed.bookmark ?? bookmark
        return refreshed
    }
}

struct ModelDownloadFile: Codable, Hashable, Sendable {
    let path: String
    let size: Int64
    let sha256: String?
    let gitSHA1: String?
    var relativeDestination: String? = nil
    /// Core ML packages keep their pinned relative layout; ordinary checkpoint
    /// downloads retain the existing flat component layout (including VAE).
    var name: String { relativeDestination ?? (path as NSString).lastPathComponent }
}

struct ModelDownloadJob: Codable, Identifiable, Sendable, Equatable {
    enum State: String, Codable, Sendable { case queued, downloading, verifying, paused, failed, complete }
    struct DiscardPlan: Codable, Equatable, Sendable {
        let library: ModelFileTree.Identity
        let libraryVolume: String
        let volume: String
        let trees: [ModelFileTree.Snapshot?]
    }
    let id: UUID
    let component: ImportableComponent
    var destination: ModelStorageLocation
    var revision: String?
    var files: [ModelDownloadFile]
    var state: State
    var message: String?
    var progress: Double
    var artifactID: String?
    var pendingDiscard: DiscardPlan? = nil
    /// Downloaded in place of this connection, whose folder was gone: the finished download becomes
    /// the part's source if that connection still is. Older journals have no value and keep the old rule.
    var replacesArtifactID: String? = nil
    var canDiscard: Bool { state == .paused || state == .failed }
    var totalBytes: Int64 {
        files.reduce(0) { total, file in
            let sum = total.addingReportingOverflow(file.size)
            return sum.overflow ? Int64.max : sum.partialValue
        }
    }
    var folderName: String { component.rawValue + "-" + id.uuidString }
}

/// Explicit file dependency for tests: no UserDefaults, Keychain, engine or user paths.
final class ModelSetupStateStore: @unchecked Sendable {
    struct LibraryBinding: Codable, Equatable, Sendable {
        let identity: ModelFileTree.Identity
        let volume: String
    }

    struct State: Codable, Sendable {
        var version = 1
        var qualities: [String: String] = [:]
        var destination: ModelStorageLocation?
        var jobs: [ModelDownloadJob] = []
        var profiles: [ModelGenerationProfile]? = nil
        var visionModel: String? = nil
        /// Model cards whose precision the user picked with the Precision control; a folder search
        /// never changes those. Absent in older files: no pick is known.
        var handPickedQualities: [String]? = nil

        mutating func refreshDestinations() {
            if let destination, let refreshed = try? destination.resolvedLocation() { self.destination = refreshed }
            for i in jobs.indices {
                if let refreshed = try? jobs[i].destination.resolvedLocation() { jobs[i].destination = refreshed }
            }
        }
    }
    private let url: URL
    private let lock = NSLock()
    init(url: URL) { self.url = url }
    /// Set once at app launch to the app log; the window-free checks build this file without it.
    nonisolated(unsafe) static var reportFlushFailure: (@Sendable () -> Void)?

    /// Identity of the real library folder, also when the library is linked from another disk.
    /// Discard computes it through a no-follow walk instead, so a linked library cannot discard.
    func libraryBinding() throws -> LibraryBinding {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        return try libraryBinding(in: ModelFileTree.Directory(path: parent))
    }

    private func libraryBinding(in directory: ModelFileTree.Directory) throws -> LibraryBinding {
        let volume = try ExternalModelStore.deletionVolume(at: url.deletingLastPathComponent())
        return LibraryBinding(identity: ModelFileTree.Identity(directory.info), volume: volume)
    }

    /// Persist a moved destination before preparing or resuming a transfer. Keep
    /// unrelated choices made by another controller and every job's identity.
    func resolveDestination(_ location: ModelStorageLocation) throws -> ModelStorageLocation {
        let refreshed = try location.resolvedLocation()
        if refreshed != location {
            try update { state in
                if state.destination == location { state.destination = refreshed }
                for i in state.jobs.indices where state.jobs[i].destination == location {
                    state.jobs[i].destination = refreshed
                }
            }
        }
        return refreshed
    }
    func read() throws -> State {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        lock.lock(); defer { lock.unlock() }
        let fileLock = try StorageFileLock.acquire(at: url.appendingPathExtension("lock"), wait: false)
        defer { fileLock.unlock() }
        return try readUnlocked()
    }
    func withUnpinnedConnection(_ id: String, _ commit: () throws -> Bool) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let fileLock = try? StorageFileLock.acquire(at: url.appendingPathExtension("lock"), wait: false) else { return false }
        defer { fileLock.unlock() }
        let state: State
        do {
            let parent = try ModelFileTree.Directory(path: url.deletingLastPathComponent())
            if try parent.statEntry(url.lastPathComponent) == nil { state = State() }
            else { state = try readExisting(in: parent) }
        } catch { return false }
        guard !(state.profiles ?? []).contains(where: { profile in
            profile.bundle.references.contains { $0.id == id }
        }) else { return false }
        return try commit()
    }

    func readForMaintenance(_ lease: AppOperationGate.Lease) throws -> State {
        guard AppOperationGate.shared.ownsMaintenance(lease) else { throw AppOperationGate.AdmissionError.busy }
        lock.lock(); defer { lock.unlock() }
        let fileLock = try StorageFileLock.acquire(at: url.appendingPathExtension("lock"), wait: false)
        defer { fileLock.unlock() }
        return try readExisting(in: ModelFileTree.Directory(path: url.deletingLastPathComponent()))
    }

    /// The journal entry is authority for the exact candidate names. Keep it
    /// locked and durable until the registry-locked removal succeeds.
    /// A dry run reports what Discard would do and leaves the journal untouched.
    /// The binding is nil when the library folder is reached through a link: no
    /// deletion is proven then, and removing the job needs only the journal write.
    func discardJob(_ id: UUID, lease: AppOperationGate.Lease, dryRun: Bool = false,
                    _ remove: (ModelDownloadJob, LibraryBinding?, (ModelDownloadJob.DiscardPlan) throws -> Void) throws -> [URL])
        throws -> (state: State, keptFolders: [URL]) {
        guard AppOperationGate.shared.ownsMaintenance(lease) else { throw AppOperationGate.AdmissionError.busy }
        lock.lock(); defer { lock.unlock() }
        let fileLock = try StorageFileLock.acquire(at: url.appendingPathExtension("lock"), wait: false)
        defer { fileLock.unlock() }
        let parentURL = url.deletingLastPathComponent()
        let directory: ModelFileTree.Directory?
        do { directory = try ModelFileTree.Directory(path: parentURL) }
        catch let error as POSIXError where error.code == .ELOOP || error.code == .ENOTDIR { directory = nil }
        var state: State
        if let directory { state = try readExisting(in: directory) }
        else {
            do { state = try decode(Data(contentsOf: url)) } catch { throw ExternalModelError.registry }
        }
        guard let index = state.jobs.firstIndex(where: { $0.id == id && $0.canDiscard }) else {
            throw AppOperationGate.AdmissionError.busy
        }
        let job = state.jobs[index]
        let keptFolders = try remove(job, directory.map { try libraryBinding(in: $0) }) { plan in
            guard directory != nil else { throw ExternalModelError.registry }
            state.jobs[index].pendingDiscard = plan
            try PreservedJSON.encode(state, at: url).write(to: url, options: .atomic)
            try ModelFileTree.synchronize(url)
        }
        if dryRun { return (state, keptFolders) }
        state.jobs.remove(at: index)
        try PreservedJSON.encode(state, at: url).write(to: url, options: .atomic)
        // As durable as the plan: a crash must not bring a discarded job back. A linked
        // library is flushed at its real location. The write itself succeeded, so a failed
        // flush is not reported as a failed Discard: the result and the list must agree.
        do { try ModelFileTree.synchronize(directory == nil ? url.resolvingSymlinksInPath() : url) }
        catch { Self.reportFlushFailure?() }
        return (state, keptFolders)
    }

    private func readExisting(in directory: ModelFileTree.Directory) throws -> State {
        do { return try decode(directory.readAuthorityFile(url.lastPathComponent)) }
        catch { throw ExternalModelError.registry }
    }

    private func readUnlocked() throws -> State {
        guard FileManager.default.fileExists(atPath: url.path) else { return State() }
        _ = try StoredPath.child(url.lastPathComponent, in: url.deletingLastPathComponent())
        return try decode(Data(contentsOf: url))
    }
    private func decode(_ data: Data) throws -> State {
        var state = try JSONDecoder().decode(State.self, from: data)
        clearStaleDiscards(in: &state)
        try validate(state)
        return state
    }
    private func clearStaleDiscards(in state: inout State) {
        // An older reader can resume a job while preserving the unknown plan.
        for i in state.jobs.indices where !state.jobs[i].canDiscard {
            state.jobs[i].pendingDiscard = nil
        }
    }
    private func validate(_ state: State) throws {
        guard state.version == 1, Set(state.jobs.map(\.id)).count == state.jobs.count,
              Set((state.profiles ?? []).map(\.id)).count == (state.profiles ?? []).count else { throw ExternalModelError.registry }
        for job in state.jobs {
            guard job.destination.url.isFileURL,
                  job.destination.relativePath.map({ $0.isEmpty || StoredPath.isRelative($0) }) ?? true,
                  job.progress.isFinite, (0...1).contains(job.progress),
                  job.artifactID.map(StoredPath.isComponent) ?? true,
                  job.pendingDiscard.map({ plan in
                      job.canDiscard && plan.trees.count == 2 && plan.trees.allSatisfy { $0?.isValid ?? true }
                  }) ?? true,
                  job.files.allSatisfy({ StoredPath.isRelative($0.path) && StoredPath.isRelative($0.name)
                      && $0.size > 0 && $0.size < 1_000_000_000_000 }) else {
                throw ExternalModelError.registry
            }
        }
        guard state.destination.map({ $0.url.isFileURL && ($0.relativePath.map({ $0.isEmpty || StoredPath.isRelative($0) }) ?? true) }) ?? true,
              (state.profiles ?? []).allSatisfy({ StoredPath.isComponent($0.id) }) else { throw ExternalModelError.registry }
    }
    @discardableResult
    func update(_ edit: (inout State) throws -> Void) throws -> State {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        lock.lock(); defer { lock.unlock() }
        let fileLock = try StorageFileLock.acquire(at: url.appendingPathExtension("lock"), wait: false)
        defer { fileLock.unlock() }
        var state = try readUnlocked()
        try edit(&state)
        clearStaleDiscards(in: &state)
        try validate(state)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PreservedJSON.encode(state, at: url).write(to: url, options: .atomic)
        return state
    }
}

enum ModelSetupError: LocalizedError, Equatable {
    case missing(String), destination, manifest, checksum(String), occupied
    var errorDescription: String? {
        switch self {
        case .missing(let name): return L10n.tr("Prepare \(name) in Models before continuing: connect its folder or download it.")
        case .destination: return L10n.tr("The download folder is unavailable or is on a different disk. Reconnect it or choose its new location.")
        case .manifest: return L10n.tr("The model's file list could not be verified. No model was installed.")
        case .checksum(let name): return L10n.tr("Integrity check failed for \(name). Resume to download this file again.")
        case .occupied: return L10n.tr("This destination already contains files that do not belong to this download. Choose another folder.")
        }
    }
}
