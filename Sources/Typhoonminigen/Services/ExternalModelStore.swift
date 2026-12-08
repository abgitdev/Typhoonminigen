import Foundation
import Darwin
import CryptoKit

// Source records are private runtime data, stored beside the local Models directory.
enum ExternalModelError: LocalizedError, Equatable {
    case unavailable, incomplete, changed, unsafeSource, registry, deletionProof, deletionPending, linkedLibrary, cannotLock
    case linkedPath
    /// A deletion was refused because of this entry (relative path). User-facing only, never logged.
    case unknownFile(String)
    var errorDescription: String? {
        switch self {
        case .unknownFile(let name): return L10n.tr("The model folder contains “\(name)”, which is not one of the model's files. The model connection was kept.")
        case .unavailable: return L10n.tr("External model unavailable. Reconnect the disk or network share, then Retry or Locate it in Models. The saved connection is retained.")
        case .incomplete: return L10n.tr("Model files are incomplete or unreadable. Restore the complete source files, then Retry in Models.")
        case .changed: return L10n.tr("The source files differ from the saved model. Locate the original model, or remove the connection and import the new model.")
        case .unsafeSource: return L10n.tr("Choose a source outside the app's data and temporary folders, so cleanup cannot delete the original model.")
        case .deletionProof: return L10n.tr("These files could not be confirmed as app-owned and unshared. The model connection was kept.")
        case .deletionPending: return L10n.tr("Model file deletion is incomplete. In Models, choose Delete files to retry.")
        case .registry: return L10n.tr("The saved model connections could not be read or saved. No model files were changed.")
        case .linkedPath: return L10n.tr("A folder on the way to the model's files is a link to another location. The app does not delete files through a link.")
        case .cannotLock: return L10n.tr("This disk cannot lock folders, so the app cannot safely delete model files on it.")
        case .linkedLibrary: return L10n.tr("The app's data folder is a link to another location. While it is a link, the app does not delete model files. No files were deleted.")
        }
    }
}

/// Serializes manifest transactions, deletion and security-scope ownership.
/// Explicit roots and resolver injection allow tests without AppPaths, defaults or Keychain.
final class ExternalModelStore: @unchecked Sendable {
    struct Record: Codable, Sendable {
        let component: ImportableComponent
        var source: URL
        var bookmark: Data?
        var volumeID: String?
        var volumeRelativePath: String?
        var manifest: [ExternalModelValidation.FileStamp]?
        var protectedPaths: [URL]
        var artifactID: String? = nil
        var preferred: Bool? = nil
        var owned: Bool? = nil
        var retired: Bool? = nil
        var origin: String? = nil
        var revision: String? = nil
        var verifiedSHA256: [String: String]? = nil
        var details: ModelArtifactDetails? = nil
        var provenance: ModelSourceProvenance? = nil
        var verifiedFiles: [ModelSourceCatalog.FileVersion]? = nil
        var ownedContents: DeletionPlan? = nil
        var pendingDeletion: DeletionPlan? = nil
        var id: String { artifactID ?? "legacy-" + component.rawValue }
        var isPreferred: Bool { retired != true && preferred != false }
    }
    private struct Catalog: Codable { var version = 2; var records: [Record] }
    private let lock = NSRecursiveLock()
    private var accessDepth = 0
    private var catalogLease: StorageFileLock?
    private var operationLease: AppOperationGate.Lease?

    private func beginAccess(gated: Bool = true) throws {
        // A UI caller must be refused by maintenance before it can wait on a
        // registry lock held by a large detached removal.
        if lock.try() {
            if accessDepth > 0 { accessDepth += 1; return }
            lock.unlock()
        }
        let admission = gated ? try AppOperationGate.shared.beginOperation() : nil
        lock.lock()
        do {
            if accessDepth == 0 {
                operationLease = admission
                // Cleanup after removal must not recreate Application Support just to lock it.
                if gated || FileManager.default.fileExists(atPath: index.deletingLastPathComponent().path) {
                    _ = try StoredPath.child(index.lastPathComponent, in: index.deletingLastPathComponent())
                    catalogLease = try StorageFileLock.acquire(at: index.appendingPathExtension("lock"), wait: false)
                }
            }
            accessDepth += 1
        } catch { operationLease?.finish(); operationLease = nil; lock.unlock(); throw error }
    }
    /// Whether this thread already holds the store's access, as a nested call does.
    private func holdsAccess() -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        return accessDepth > 0
    }

    private func endAccess() {
        accessDepth -= 1
        if accessDepth == 0 {
            catalogLease?.unlock(); catalogLease = nil
            operationLease?.finish(); operationLease = nil
        }
        lock.unlock()
    }
    let modelsRoot: URL
    private let index: URL
    private let forbiddenRoots: [URL]
    private let writeCheckpoint: @Sendable (String) throws -> Void
    private let resolveBookmark: @Sendable (Data) throws -> URL
    private let lockFolder: @Sendable (ModelFileTree.Directory) throws -> Void
    typealias SourceHash = (hashes: [String: String], provenance: ModelSourceProvenance?,
                            versions: [ModelSourceCatalog.FileVersion])
    private let hashSource: @Sendable (URL, ImportableComponent, [ModelSourceDefinition]) throws -> SourceHash
    private var scopes: [String: URL] = [:]
    // Artifacts whose payload is being hashed, guarded by its own lock, never by the store lock.
    private let hashingLock = NSLock()
    private var hashing: Set<String> = []

    init(modelsRoot: URL, index: URL, forbiddenRoots: [URL],
         writeCheckpoint: @escaping @Sendable (String) throws -> Void = { _ in },
         lockFolder: @escaping @Sendable (ModelFileTree.Directory) throws -> Void = { try $0.lockForDownload() },
         hashSource: @escaping @Sendable (URL, ImportableComponent, [ModelSourceDefinition]) throws -> SourceHash = {
             try ModelSourceCatalog.verify(at: $0, component: $1, catalog: $2)
         },
         resolveBookmark: @escaping @Sendable (Data) throws -> URL = { data in
             var stale = false
             return try URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting, .withSecurityScope],
                            relativeTo: nil, bookmarkDataIsStale: &stale)
         }) {
        self.modelsRoot = modelsRoot
        self.index = index
        self.forbiddenRoots = forbiddenRoots
        self.resolveBookmark = resolveBookmark
        self.writeCheckpoint = writeCheckpoint
        self.lockFolder = lockFolder
        self.hashSource = hashSource
    }

    deinit { for url in scopes.values { url.stopAccessingSecurityScopedResource() } }

    /// Schema/path validation only; migration must not resolve bookmarks, mount disks,
    /// adopt legacy links or inspect external model bytes.
    static func validateCatalog(at index: URL) throws {
        let store = Self(modelsRoot: index.deletingLastPathComponent().appendingPathComponent("Models"), index: index, forbiddenRoots: [])
        _ = try store.read()
    }

    private func read() throws -> [Record] {
        let data: Data
        do { data = try Data(contentsOf: index) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        catch { throw ExternalModelError.registry }
        return try decode(data)
    }

    private func readForDeletion() throws -> [Record] {
        let libraryURL = index.deletingLastPathComponent()
        do {
            guard catalogLease != nil else { throw ExternalModelError.registry }
            let parent = try ModelFileTree.Directory(path: libraryURL)
            return try decode(parent.readAuthorityFile(index.lastPathComponent))
        } catch let error as POSIXError where (error.code == .ELOOP || error.code == .ENOTDIR)
                    && libraryURL.resolvingSymlinksInPath().path != libraryURL.standardizedFileURL.path {
            // Deletion never walks through a link; say so instead of a registry failure.
            throw ExternalModelError.linkedLibrary
        } catch { throw ExternalModelError.registry }
    }

    private func decode(_ data: Data) throws -> [Record] {
        do {
            let catalog = try JSONDecoder().decode(Catalog.self, from: data)
            guard (1...2).contains(catalog.version), Set(catalog.records.map { $0.id }).count == catalog.records.count else {
                throw ExternalModelError.registry
            }
            for record in catalog.records {
                guard StoredPath.isComponent(record.id), record.source.isFileURL,
                      record.volumeRelativePath.map({ $0.isEmpty || StoredPath.isRelative($0) }) ?? true,
                      record.manifest?.allSatisfy({ StoredPath.isRelative($0.name) }) ?? true,
                      record.verifiedFiles?.allSatisfy({ StoredPath.isRelative($0.name) }) ?? true,
                      record.verifiedSHA256?.keys.allSatisfy(StoredPath.isRelative) ?? true,
                      record.ownedContents.map({ $0.tree.isValid }) ?? true,
                      record.pendingDeletion.map({ $0.tree.isValid }) ?? true,
                      record.protectedPaths.allSatisfy(\.isFileURL) else { throw ExternalModelError.registry }
            }
            for component in ImportableComponent.allCases {
                guard catalog.records.filter({ $0.component == component && $0.isPreferred }).count <= 1 else {
                    throw ExternalModelError.registry
                }
            }
            return catalog.records
        } catch { throw ExternalModelError.registry }
    }

    private func write(_ records: [Record], durable: Bool = false) throws {
        do {
            try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? Data(contentsOf: index),
               let old = try? JSONDecoder().decode(Catalog.self, from: data), old.version == 1 {
                let backup = index.appendingPathExtension("v1-backup")
                if !FileManager.default.fileExists(atPath: backup.path) { try data.write(to: backup, options: .atomic) }
            }
            try writeCheckpoint("before-registry-write")
            try PreservedJSON.encode(Catalog(records: records), at: index).write(to: index, options: .atomic)
            if durable { try ModelFileTree.synchronize(index) }
            try writeCheckpoint("after-registry-write")
        } catch { throw ExternalModelError.registry }
    }

    static func contains(_ parent: URL, _ child: URL) -> Bool {
        let p = parent.standardizedFileURL.path
        let c = child.standardizedFileURL.path
        return c == p || c.hasPrefix(p.hasSuffix("/") ? p : p + "/")
    }

    static func volumeRelativePath(of item: URL, in volume: URL) -> String? {
        let root = volume.standardizedFileURL.path
        let path = item.standardizedFileURL.path
        if path == root { return "" }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    private func checkSource(_ source: URL, dependencies: [URL], owned: Bool) throws {
        for url in [source] + dependencies {
            if owned && Self.contains(modelsRoot.resolvingSymlinksInPath(), url.resolvingSymlinksInPath()) { continue }
            guard url.isFileURL, !forbiddenRoots.contains(where: { Self.contains($0.resolvingSymlinksInPath(), url.resolvingSymlinksInPath()) }) else {
                throw ExternalModelError.unsafeSource
            }
        }
    }

    private func makeRecord(_ component: ImportableComponent, source: URL, owned: Bool = false) throws -> Record {
        let source = source.resolvingSymlinksInPath()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let inspection = try ExternalModelValidation.inspect(at: source, component: component)
        let manifest = inspection.manifest
        let dependencies = manifest.map { source.appendingPathComponent($0.name).resolvingSymlinksInPath() }
        try checkSource(source, dependencies: dependencies, owned: owned)
        let values = try source.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey])
        let relative = values.volume.flatMap { Self.volumeRelativePath(of: source, in: $0) }
        let bookmark = (try? source.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess], includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? source.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        var record = Record(component: component, source: source, bookmark: bookmark, volumeID: values.volumeUUIDString,
                            volumeRelativePath: relative, manifest: manifest, protectedPaths: dependencies, owned: owned)
        let report = inspection.compatibility
        record.details = ModelArtifactDetails(architecture: report.architecture, format: report.format,
            storedPrecision: report.storedPrecision, tensorCount: report.tensorCount, tensorSchemaVerified: report.isFullyChecked)
        return record
    }

    /// Adopt legacy links, including offline links. Never sweep them or silently overwrite a slot.
    func adoptLegacyLinks() throws {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        let before = records.count
        for component in ImportableComponent.allCases where !records.contains(where: { $0.component == component }) {
            let target = modelsRoot.appendingPathComponent(component.relPath)
            guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: target.path) else { continue }
            let source = URL(fileURLWithPath: path, relativeTo: target.deletingLastPathComponent()).standardizedFileURL
            let record = (try? makeRecord(component, source: source)) ?? Record(component: component, source: source,
                bookmark: nil, volumeID: nil, volumeRelativePath: nil, manifest: nil, protectedPaths: [source])
            records.append(record)
        }
        if records.count != before { try write(records) }
    }

    private func candidate(_ record: Record) -> URL {
        if let data = record.bookmark, let url = try? resolveBookmark(data), FileManager.default.fileExists(atPath: url.path) { return url.resolvingSymlinksInPath() }
        if let id = record.volumeID, let relative = record.volumeRelativePath {
            for volume in FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? [] {
                if (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == id {
                    if relative.isEmpty { return volume }
                    if let resolved = try? StoredPath.relative(relative, in: volume) { return resolved.resolvingSymlinksInPath() }
                }
            }
        }
        return record.source
    }

    private func checked(_ record: Record) throws -> (URL, Record?) {
        let url = try available(record)
        return (url, try refreshed(record, at: url))
    }

    /// The record's folder now, its security scope and its volume: no model file is read.
    private func available(_ record: Record) throws -> URL {
        guard record.pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        let url = candidate(record)
        if scopes[record.id] != url {
            scopes.removeValue(forKey: record.id)?.stopAccessingSecurityScopedResource()
            if url.startAccessingSecurityScopedResource() { scopes[record.id] = url }
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw ExternalModelError.unavailable }
        if let savedVolume = record.volumeID,
           let volume = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
           volume != savedVolume { throw ExternalModelError.unavailable }
        return url
    }

    /// The record checked against its folder's model files and refreshed to it when the
    /// folder, its files or details moved on. Reads model files; uses no mutable store state.
    private func refreshed(_ record: Record, at url: URL) throws -> Record? {
        let manifest = try validateManifest(record, at: url)
        let dependencies = manifest.map { url.appendingPathComponent($0.name).resolvingSymlinksInPath() }
        try checkSource(url, dependencies: dependencies, owned: record.owned == true)
        if url != record.source || dependencies != record.protectedPaths || record.details == nil {
            var updated = record
            let fresh = try makeRecord(record.component, source: url, owned: record.owned == true)
            if record.owned == true, record.ownedContents == nil, url.path != record.source.path,
               (fresh.volumeID != record.volumeID || fresh.volumeRelativePath != record.volumeRelativePath) {
                // A legacy bookmark re-resolving to another folder establishes
                // a readable connection, never evidence that we wrote the new folder.
                updated.owned = false
            }
            updated.source = fresh.source; updated.bookmark = fresh.bookmark
            updated.volumeID = fresh.volumeID; updated.volumeRelativePath = fresh.volumeRelativePath
            updated.protectedPaths = fresh.protectedPaths
            updated.details = fresh.details
            return updated
        }
        return nil
    }

    @discardableResult
    private func validateManifest(_ record: Record, at url: URL,
                                  ignoringFinderMetadata: Set<String> = []) throws -> [ExternalModelValidation.FileStamp] {
        if let verified = record.verifiedFiles {
            guard try ModelSourceCatalog.versions(at: url, names: verified.map(\.name)) == verified else {
                throw ExternalModelError.changed
            }
        }
        let manifest: [ExternalModelValidation.FileStamp]
        do {
            if ignoringFinderMetadata.isEmpty {
                manifest = try ExternalModelValidation.cachedManifest(at: url, component: record.component)
            } else {
                // The no-follow inventory already proved these sidecars. Some
                // volume listings expose them as additional JSON or weight files.
                manifest = try ExternalModelValidation.inspect(at: url, component: record.component,
                                                               ignoringFinderMetadata: ignoringFinderMetadata).manifest
            }
        } catch { throw ExternalModelError.incomplete }
        guard let saved = record.manifest, ExternalModelValidation.sameModel(manifest, saved) else {
            throw ExternalModelError.changed
        }
        return manifest
    }

    /// nil means app-owned; a saved but unavailable source THROWS, preventing download fallback.
    func resolve(canonical: URL) throws -> URL? {
        try beginAccess(); defer { endAccess() }
        try adoptLegacyLinks()
        var records = try read()
        guard let i = records.firstIndex(where: {  $0.isPreferred && modelsRoot.appendingPathComponent($0.component.relPath).standardizedFileURL.path == canonical.standardizedFileURL.path }) else { return nil }
        let (url, updated) = try checked(records[i])
        if let updated { records[i] = updated; try write(records) }
        return url
    }

    /// Artifact records allow several sources of the same architecture to coexist.
    /// Legacy slot connections retain their IDs and ownership; no model files are moved.
    func artifacts() throws -> [Record] {
        try beginAccess(); defer { endAccess() }
        try adoptLegacyLinks()
        return try read().filter { $0.retired != true }
    }

    @discardableResult
    func registerArtifact(_ component: ImportableComponent, source: URL, owned: Bool = false,
                          origin: String? = nil, revision: String? = nil,
                          verifiedSHA256: [String: String]? = nil, captureOwnedContents: Bool = false,
                          ownedDirectory: ModelFileTree.Directory? = nil) throws -> Record {
        // The inspection runs without the store lock; this lease keeps cleanup from starting
        // between the check and the registry write, whoever calls. A caller that already holds
        // the store's access (an import finishing its move) is admitted already: a second
        // admission could be refused once Quit begins and the moved copy would be removed.
        let operation = holdsAccess() ? nil : try AppOperationGate.shared.beginOperation()
        defer { operation?.finish() }
        let suppliedSource = source
        let source = source.resolvingSymlinksInPath()
        // An existing connection of this folder is refreshed and returned, under the store lock.
        // Saved paths find it without touching other disks; every record's bookmark is resolved
        // only once, just before a new record would be written.
        func existing(in records: inout [Record], resolvingBookmarks: Bool) throws -> Record? {
            try connection(of: source, component: component, in: &records, resolvingBookmarks: resolvingBookmarks)
        }
        do {
            try beginAccess(); defer { endAccess() }
            var records = try read()
            if let found = try existing(in: &records, resolvingBookmarks: false) { return found }
        }
        // Inspecting a newly connected folder reads its model files; that needs no store lock.
        var record: Record
        do {
            guard ModelImportService.identify(source) == component else { throw ExternalModelError.changed }
            record = try makeRecord(component, source: source, owned: owned)
        } catch {
            // A connection found only through its bookmark answers as it always did.
            try beginAccess(); defer { endAccess() }
            var records = try read()
            if let found = try existing(in: &records, resolvingBookmarks: true) { return found }
            throw error
        }
        try beginAccess(); defer { endAccess() }
        var records = try read()
        // A connection found through its bookmark, or made by another caller meanwhile.
        if let found = try existing(in: &records, resolvingBookmarks: true) { return found }
        record.artifactID = UUID().uuidString
        record.preferred = !records.contains { $0.component == component && $0.isPreferred }
        record.origin = origin; record.revision = revision; record.verifiedSHA256 = verifiedSHA256
        if owned, captureOwnedContents, source.path == suppliedSource.standardizedFileURL.path,
           let volume = record.volumeID {
            record.ownedContents = try? ownershipPlan(at: source, volume: volume, directory: ownedDirectory)
        }
        records.append(record)
        try write(records)
        return record
    }

    /// Finalize only the newly staged copy while holding the registry transaction lock.
    /// A refused registry write removes that copy; an acknowledged-on-disk commit wins.
    func registerCopiedArtifact(_ component: ImportableComponent, staging: URL, destination: URL) throws -> Record {
        try beginAccess(); defer { endAccess() }
        _ = try read() // A damaged/unavailable registry must fail before the final rename.
        let fm = FileManager.default
        try fm.moveItem(at: staging, to: destination)
        try writeCheckpoint("after-copy-move")
        do {
            return try registerArtifact(component, source: destination, owned: true, captureOwnedContents: true)
        } catch {
            // Re-read under the same lock: never delete bytes that a committed record owns.
            // If this read fails, retain the copy rather than guess about committed state.
            let records = try read()
            if let committed = records.first(where: {
                $0.source.standardizedFileURL == destination.standardizedFileURL
            }) { return committed }
            try fm.removeItem(at: destination)
            throw error
        }
    }

    /// A connection of `source` for `component`, refreshed and returned; the caller holds the
    /// store lock. Saved paths find it without touching other disks; `resolvingBookmarks`
    /// also asks each record's bookmark (a saved path alone is not enough: the record's folder
    /// may have moved and another copy may now sit at that path). A record whose folder there
    /// no longer matches it is passed over, so a valid connection of the same folder is still
    /// found; when only such records match, `changed` is thrown.
    private func connection(of source: URL, component: ImportableComponent, in records: inout [Record],
                            resolvingBookmarks: Bool) throws -> Record? {
        let chosen = source.standardizedFileURL.path
        var stale = false
        for existing in records where existing.retired != true && existing.component == component {
            if !resolvingBookmarks, existing.source.standardizedFileURL.path != chosen { continue }
            guard candidate(existing).standardizedFileURL.path == chosen else { continue }
            let updated: Record?
            do { (_, updated) = try checked(existing) }
            catch ExternalModelError.changed { stale = true; continue }
            if let updated, let i = records.firstIndex(where: { $0.id == existing.id }) {
                records[i] = updated; try write(records)
            }
            return updated ?? existing
        }
        if stale { throw ExternalModelError.changed }
        return nil
    }

    func preferredArtifact(_ component: ImportableComponent) throws -> Record? {
        try artifacts().first { $0.component == component && $0.isPreferred }
    }

    func selectArtifact(_ id: String) throws {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let record = records.first(where: { $0.id == id }) else { throw ExternalModelError.registry }
        guard record.pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        for i in records.indices where records[i].component == record.component { records[i].preferred = records[i].id == id }
        try write(records)
    }

    /// Make `id` its part's source only while `previous` still is and still cannot be used, under
    /// the store lock: a source chosen meanwhile wins, and so does `previous` reconnected under
    /// the same id (Locate, a folder search) or found again at its old place. Returns whether
    /// the choice changed.
    @discardableResult
    func selectArtifact(_ id: String, replacing previous: String) throws -> Bool {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let record = records.first(where: { $0.id == id }) else { throw ExternalModelError.registry }
        guard record.pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        guard let old = records.first(where: { $0.id == previous && $0.component == record.component && $0.isPreferred }) else { return false }
        // The same check a refresh makes (stat and the cached manifest, no payload hash), so a
        // folder that is back but changed still counts as gone, as Models shows it.
        guard (try? checked(old)) == nil else { return false }
        for i in records.indices where records[i].component == record.component { records[i].preferred = records[i].id == id }
        try write(records)
        return true
    }

    /// Validate every member before changing any preferred source. A failed profile
    /// selection leaves the entire prior bundle intact.
    func selectArtifacts(_ ids: [String]) throws {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        let chosen = try ids.map { id -> Record in
            guard let record = records.first(where: { $0.id == id && $0.retired != true }) else { throw ExternalModelError.unavailable }
            _ = try checked(record)
            return record
        }
        guard Set(chosen.map(\.component)).count == ids.count else { throw ExternalModelError.registry }
        for record in chosen {
            for i in records.indices where records[i].component == record.component {
                records[i].preferred = records[i].id == record.id
            }
        }
        try write(records)
    }

    /// Full payload hashing is explicit and never runs on every refresh/generation.
    /// Only a catalog fingerprint can establish a named source; folder/report names cannot.
    @discardableResult
    func verifyArtifact(_ id: String, catalog: [ModelSourceDefinition] = ModelSourceCatalog.known) throws -> Record {
        try beginHashing(id); defer { endHashing(id) }
        // Quit, maintenance and Remove all data see the work in flight in every phase.
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        // Under the store lock: the record and where its folder is now; no model file is read.
        let (url, original): (URL, Record) = try {
            try beginAccess(); defer { endAccess() }
            guard let record = try read().first(where: { $0.id == id && $0.retired != true }) else {
                throw ExternalModelError.unavailable
            }
            return (try available(record), record)
        }()
        // Without the store lock: a stat fingerprint first, then the manifest check, the
        // refresh and the streamed hash, so every other store call proceeds meanwhile.
        let names = (original.manifest ?? []).map(\.name)
        guard let before = Self.statFingerprint(url, files: names) else { throw ExternalModelError.unavailable }
        let snapshot = try refreshed(original, at: url) ?? original
        let result = try hashSource(url, snapshot.component, catalog)
        // Under the store lock again: commit only onto the record that was hashed.
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let i = records.firstIndex(where: { $0.id == id }), records[i].retired != true else {
            throw ExternalModelError.unavailable
        }
        guard records[i].pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        // A refresh of the same folder saved meanwhile (by a lookup during the hash) is the
        // record that was hashed too.
        guard Self.sameHashedIdentity(original, records[i]) || Self.sameHashedIdentity(snapshot, records[i]) else {
            throw ExternalModelError.changed
        }
        // The folder is still on the volume that was hashed (not a same-named disk mounted
        // in its place), and nothing in it changed since before the hash: stat only.
        guard Self.onVolume(url, snapshot.volumeID) else { throw ExternalModelError.unavailable }
        // Inode and status-change time also catch a same-size copy with its time kept.
        guard Self.statFingerprint(url, files: names) == before,
              try ModelSourceCatalog.versions(at: url, names: result.versions.map(\.name)) == result.versions else {
            throw ExternalModelError.changed
        }
        // Only what Verify proves is written onto the record as it is now; the refresh made
        // before the hash applies only while nobody else changed those fields meanwhile.
        var record = records[i]
        if Self.sameRefreshFields(record, original) {
            record.source = snapshot.source; record.bookmark = snapshot.bookmark
            record.volumeID = snapshot.volumeID; record.volumeRelativePath = snapshot.volumeRelativePath
            record.protectedPaths = snapshot.protectedPaths; record.details = snapshot.details
            record.owned = snapshot.owned
        }
        record.verifiedSHA256 = result.hashes
        record.provenance = result.provenance
        record.verifiedFiles = result.versions
        if let provenance = result.provenance { record.origin = provenance.repo; record.revision = provenance.revision }
        records[i] = record
        try write(records)
        return record
    }

    /// Stat fingerprint of what the model consists of: the top-level entries model inspection
    /// reads (weights, JSON, chat templates, the tokenizer model, model folders) and every hashed
    /// file, packages included. Finder metadata and unrelated files are left out, so Finder looking
    /// at the folder during a long hash changes nothing, while an added or removed shard does.
    /// From stat alone (device, inode, size, modification and status-change time); nil when the
    /// folder is unreadable.
    private static func statFingerprint(_ folder: URL, files: [String]) -> String? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        let entries = names.filter { name in
            guard !name.hasPrefix("."), name != "Icon\r" else { return false }
            if [".safetensors", ".json", ".jinja"].contains(where: { name.hasSuffix($0) }) || name == "tokenizer.model" {
                return true
            }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        // A folder is stamped by its name only: Finder writing `.DS_Store` into it moves its
        // modification time, and the files it holds that the model uses are stamped themselves.
        // Inode and status-change time are compared only on a volume that reports persistent
        // file IDs; elsewhere (some exFAT drivers and shares) they may move when a file is only
        // read, so device, size and modification time are compared, as before.
        let persistent = (try? URL(fileURLWithPath: folder.path)
            .resourceValues(forKeys: [.volumeSupportsPersistentIDsKey]))?.volumeSupportsPersistentIDs == true
        return Set(entries + files).sorted().map { name -> String in
            var info = stat()
            guard stat(folder.appendingPathComponent(name).path, &info) == 0 else { return name + "|missing" }
            if info.st_mode & S_IFMT == S_IFDIR { return name + "|folder" }
            let stamp = [name, "\(info.st_dev)", "\(info.st_size)", "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"]
            let identity = persistent
                ? ["\(info.st_ino)", "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"] : []
            return (stamp + identity).joined(separator: "|")
        }.joined(separator: "\n")
    }

    /// Whether a folder is on the volume recorded for it now, read through a fresh URL so no
    /// cached value is reused. A source recorded without a volume identity (some shares) has none to compare.
    private static func onVolume(_ folder: URL, _ volume: String?) -> Bool {
        guard let volume else { return true }
        return (try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volume
    }

    /// The fields a refresh rewrites when a source's folder or files moved on.
    private static func sameRefreshFields(_ a: Record, _ b: Record) -> Bool {
        a.source == b.source && a.bookmark == b.bookmark && a.volumeID == b.volumeID
            && a.volumeRelativePath == b.volumeRelativePath && a.protectedPaths == b.protectedPaths
            && a.details == b.details && a.owned == b.owned
    }

    /// One long hash per artifact at a time: a second request is refused at once.
    private func beginHashing(_ id: String) throws {
        hashingLock.lock(); defer { hashingLock.unlock() }
        guard hashing.insert(id).inserted else { throw StoredPath.Failure.busy }
    }

    private func endHashing(_ id: String) {
        hashingLock.lock(); defer { hashingLock.unlock() }
        hashing.remove(id)
    }

    /// What a hash outside the store lock depends on. A selection change may happen
    /// meanwhile, and a refresh may rewrite the same folder's URL (a trailing slash after
    /// bookmark resolution); a new folder, volume, manifest or evidence means other files.
    private static func sameHashedIdentity(_ hashed: Record, _ current: Record) -> Bool {
        hashed.id == current.id && hashed.component == current.component
            && hashed.source.standardizedFileURL.path == current.source.standardizedFileURL.path
            && hashed.volumeID == current.volumeID && hashed.volumeRelativePath == current.volumeRelativePath
            && hashed.manifest == current.manifest && hashed.verifiedFiles == current.verifiedFiles
            && hashed.verifiedSHA256 == current.verifiedSHA256 && hashed.owned == current.owned
    }

    func resolveArtifact(_ id: String) throws -> URL {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let i = records.firstIndex(where: { $0.id == id }) else { throw ExternalModelError.unavailable }
        let (url, updated) = try checked(records[i])
        if let updated { records[i] = updated; try write(records) }
        return url
    }

    func relocateArtifact(_ id: String, to source: URL) throws {
        _ = try relocate(id, to: source, commitIf: nil)
    }

    /// Locate's three phases. `commitIf` re-checks a caller's precondition under the store
    /// lock in the commit step; false means nothing is written.
    private func relocate(_ id: String, to source: URL,
                          commitIf: ((Record, [Record]) throws -> Bool)?) throws -> Bool {
        try beginHashing(id); defer { endHashing(id) }
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        // Under the store lock: only the saved record.
        let original: Record = try {
            try beginAccess(); defer { endAccess() }
            guard let record = try read().first(where: { $0.id == id }) else { throw ExternalModelError.registry }
            return record
        }()
        // Inspecting and hashing the chosen folder hold no store lock; the folder is not
        // part of the registry until the commit below.
        guard ModelImportService.identify(source) == original.component else { throw ExternalModelError.changed }
        guard original.pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        // The same stat fingerprint as Verify, taken before the new folder is read.
        let names = (original.manifest ?? []).map(\.name)
        guard let before = Self.statFingerprint(source, files: names) else { throw ExternalModelError.unavailable }
        // Locate is also used to connect a different copy of the same model.
        // Matching model content cannot transfer the authority to erase it.
        let sameFolder = source.resolvingSymlinksInPath().path == original.source.standardizedFileURL.path
        var fresh = try makeRecord(original.component, source: source, owned: sameFolder && original.owned == true)
        if sameFolder { fresh.ownedContents = original.ownedContents }
        if let saved = original.manifest {
            guard ExternalModelValidation.sameModel(saved, fresh.manifest ?? []) else { throw ExternalModelError.changed }
            fresh.manifest = saved
        }
        fresh.artifactID = original.artifactID
        fresh.origin = original.origin; fresh.revision = original.revision
        fresh.verifiedSHA256 = original.verifiedSHA256
        fresh.provenance = original.provenance
        if original.verifiedFiles != nil {
            // Locate is an explicit, infrequent operation. Always rehash: copied
            // files can preserve size and timestamps while changing the payload.
            let verification = try hashSource(source, fresh.component, [])
            guard verification.hashes == original.verifiedSHA256 else { throw ExternalModelError.changed }
            fresh.verifiedFiles = verification.versions
        }
        // Under the store lock again: commit only onto the record that was read, and only
        // while the hashed files are still the ones that were hashed.
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let i = records.firstIndex(where: { $0.id == id }) else { throw ExternalModelError.registry }
        guard records[i].pendingDeletion == nil else { throw ExternalModelError.deletionPending }
        guard Self.onVolume(source, fresh.volumeID) else { throw ExternalModelError.unavailable }
        guard Self.sameHashedIdentity(original, records[i]), records[i].retired == original.retired,
              Self.statFingerprint(source, files: names) == before,
              try fresh.verifiedFiles.map({ try ModelSourceCatalog.versions(at: source, names: $0.map(\.name)) == $0 }) ?? true else {
            throw ExternalModelError.changed
        }
        if let commitIf, try !commitIf(records[i], records) { return false }
        // Bookkeeping another writer stored during the hash is kept.
        fresh.preferred = records[i].preferred
        fresh.origin = records[i].origin; fresh.revision = records[i].revision
        fresh.provenance = records[i].provenance
        if sameFolder { fresh.ownedContents = records[i].ownedContents }
        ExternalModelValidation.evictCachedManifests(at: [records[i].source, source] + (scopes[id].map { [$0] } ?? []))
        records[i] = fresh
        try write(records)
        return true
    }

    /// Disconnect without erasing an external original or a shared dependency.
    func forgetArtifact(_ id: String) throws {
        try beginAccess(); defer { endAccess() }
        var records = try read()
        guard let record = records.first(where: { $0.id == id }) else { return }
        // Legacy symbolic links must not be re-adopted on the next refresh.
        if record.owned != true, record.artifactID == nil {
            let link = modelsRoot.appendingPathComponent(record.component.relPath)
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil {
                try FileManager.default.removeItem(at: link)
            }
        }
        let canonical = modelsRoot.resolvingSymlinksInPath().appendingPathComponent(record.component.relPath)
        if record.owned == true, canonical.standardizedFileURL.path == record.source.standardizedFileURL.path,
           let index = records.firstIndex(where: { $0.id == id }) {
            // Remember an explicit disconnect so migration never re-adopts this folder.
            records[index].retired = true; records[index].preferred = false
            records[index].pendingDeletion = nil
        } else { records.removeAll { $0.id == id } }
        // Never silently select an alternative after the chosen source disappears.
        try write(records)
        releaseSource(record)
    }

    private func ownershipPlan(at source: URL, volume: String, directory: ModelFileTree.Directory?) throws -> DeletionPlan {
        let libraryURL = index.deletingLastPathComponent()
        let library = ModelFileTree.Identity(try ModelFileTree.Directory(path: libraryURL).info)
        let libraryVolume = try Self.deletionVolume(at: libraryURL)
        let tree = try (directory ?? ModelFileTree.Directory(path: source)).snapshot()
        return DeletionPlan(library: library, libraryVolume: libraryVolume, volume: volume, tree: tree)
    }

    struct DeletionPlan: Codable, Sendable {
        let library: ModelFileTree.Identity
        let libraryVolume: String
        let volume: String
        let tree: ModelFileTree.Snapshot
    }

    enum DeletionOutcome { case deleted, alreadyGone }

    @discardableResult
    func deleteOwnedArtifact(_ id: String, lease: AppOperationGate.Lease,
                             completedJob: ModelDownloadJob? = nil) throws -> DeletionOutcome {
        guard AppOperationGate.shared.ownsMaintenance(lease) else { throw AppOperationGate.AdmissionError.busy }
        try beginAccess(gated: false); defer { endAccess() }
        var records = try readForDeletion()
        guard let position = records.firstIndex(where: { $0.id == id }), records[position].owned == true,
              records[position].retired != true else { throw ExternalModelError.deletionProof }
        return try deleteOwnedArtifact(at: position, in: &records, completedJob: completedJob)
    }

    /// The folder a deletion of this record checks: the saved path, or the same
    /// volume-relative path after a remount. Nil when it cannot be resolved now.
    func deletionFolder(_ id: String, lease: AppOperationGate.Lease) -> URL? {
        guard AppOperationGate.shared.ownsMaintenance(lease), (try? beginAccess(gated: false)) != nil else { return nil }
        defer { endAccess() }
        guard let record = (try? readForDeletion())?.first(where: { $0.id == id }),
              let volume = record.volumeID else { return nil }
        return try? deletionSource(record, volume: volume)
    }

    enum PendingDeletionState { case pending, notPending, unknown }

    /// Whether a deletion plan is saved for this record. Unknown when the registry
    /// cannot be read: then nothing may be claimed either way.
    func pendingDeletionState(_ id: String, lease: AppOperationGate.Lease) -> PendingDeletionState {
        guard AppOperationGate.shared.ownsMaintenance(lease), (try? beginAccess(gated: false)) != nil else { return .unknown }
        defer { endAccess() }
        guard let records = try? readForDeletion() else { return .unknown }
        return records.first { $0.id == id }?.pendingDeletion != nil ? .pending : .notPending
    }

    /// Only recorded, explicitly confirmed deletions can be resumed at startup.
    func recoverPendingDeletions() {
        guard let lease = try? AppOperationGate.shared.beginMaintenance() else { return }
        defer { lease.finish() }
        guard (try? beginAccess(gated: false)) != nil else { return }
        defer { endAccess() }
        guard var records = try? readForDeletion(), records.contains(where: { $0.pendingDeletion != nil }),
              let mounts = Self.startupLocalMounts() else { return }
        for record in records.filter({ $0.pendingDeletion != nil }) {
            guard record.owned == true, record.retired != true,
                  let volume = record.volumeID,
                  let candidates = mounts.local[volume], candidates.count == 1, let mount = candidates.first,
                  let relative = record.volumeRelativePath, StoredPath.isRelative(relative),
                  let position = records.firstIndex(where: { $0.id == record.id }) else { continue }
            // Other bookmarks may lead to mounted shares. Unavailable sources
            // also leave overlap uncertain until the user retries in Models.
            guard records.allSatisfy({ other in
                other.id == record.id || (!mounts.hasShare && other.volumeID.map { mounts.local[$0] != nil } == true)
            }) else { continue }
            // A refused recovery leaves the pending source listed and available to retry.
            let saved = record.source.standardizedFileURL
            let parent = saved.deletingLastPathComponent()
            let atSavedPath = !mounts.nonlocal.contains(where: { Self.contains($0, parent) })
                && (try? ModelFileTree.Directory(path: parent)) != nil
                && (try? Self.deletionVolume(at: parent, expected: volume)) == volume
            let source = atSavedPath ? saved : mount.appendingPathComponent(relative).standardizedFileURL
            guard !mounts.nonlocal.contains(where: { Self.contains($0, source) }) else { continue }
            _ = try? deleteOwnedArtifact(at: position, in: &records, completedJob: nil, startupSource: source)
            // A write or flush may have failed after changing the in-memory records.
            guard let refreshed = try? readForDeletion() else { return }
            records = refreshed
        }
    }

    private static func startupLocalMounts() -> (local: [String: [URL]], nonlocal: [URL], hasShare: Bool)? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard (1..<4096).contains(count) else { return nil }
        var mounts = Array(repeating: statfs(), count: Int(count) + 1)
        let actual = mounts.withUnsafeMutableBufferPointer {
            getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        }
        guard actual > 0, actual <= count else { return nil }
        var local: [String: [URL]] = [:]
        var nonlocal: [URL] = []
        var hasShare = false
        for var mount in mounts.prefix(Int(actual)) {
            let path = withUnsafeBytes(of: &mount.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if mount.f_flags & UInt32(MNT_LOCAL) == 0 {
                nonlocal.append(url)
                let kind = withUnsafeBytes(of: &mount.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                if kind != "autofs" { hasShare = true }
                continue
            }
            if let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]),
               values.volume?.standardizedFileURL.path == url.standardizedFileURL.path,
               let id = values.volumeUUIDString {
                local[id, default: []].append(url)
            }
        }
        // Foundation gives the startup system and data mounts the volume
        // group's UUID. Its saved relative paths are relative to "/".
        for id in Array(local.keys) where local[id]?.contains(where: { $0.path == "/" }) == true {
            local[id]?.removeAll { $0.path == "/System/Volumes/Data" }
        }
        return (local, nonlocal, hasShare)
    }

    private func deleteOwnedArtifact(at position: Int, in records: inout [Record],
                                     completedJob: ModelDownloadJob?, startupSource: URL? = nil) throws -> DeletionOutcome {
        let record = records[position]
        guard let savedVolume = record.volumeID else { throw ExternalModelError.unavailable }
        // A link at the model folder or above it is refused plainly before the volume check,
        // which would follow it to another disk and call the model unavailable.
        if startupSource == nil { try Self.refuseLinkedPath(record.source.standardizedFileURL) }
        let bookmark = startupSource == nil ? record.bookmark.flatMap { try? resolveBookmark($0) } : nil
        // A bookmark grants access. Only the saved path or the same volume-relative
        // path after remounting can direct an unlink.
        let scoped = bookmark?.startAccessingSecurityScopedResource() == true
        defer { if scoped { bookmark?.stopAccessingSecurityScopedResource() } }
        let source = try startupSource ?? deletionSource(record, volume: savedVolume)
        let parentURL = source.deletingLastPathComponent()
        let canonical = modelsRoot.appendingPathComponent(record.component.relPath).standardizedFileURL
        let name = source.lastPathComponent
        let namePrefix = record.component.rawValue + "-"
        let canonicalSlot = source.path == canonical.path
        guard source.path != modelsRoot.standardizedFileURL.path,
              canonicalSlot || (parentURL.lastPathComponent == "Typhoon Models" && name.hasPrefix(namePrefix)
                  && UUID(uuidString: String(name.dropFirst(namePrefix.count))) != nil) else {
            throw ExternalModelError.deletionProof
        }
        // The no-follow walk below makes this path test a real location test.
        let insidePrivateRoot = Self.contains(modelsRoot, source)
        let volume = try Self.deletionVolume(at: parentURL, expected: savedVolume)
        let parent: ModelFileTree.Directory
        do {
            parent = try ModelFileTree.Directory(path: parentURL)
            if !canonicalSlot {
                let rootURL = parentURL.deletingLastPathComponent()
                let root = try ModelFileTree.Directory(path: rootURL)
                guard root.info.st_dev == parent.info.st_dev else { throw ExternalModelError.deletionProof }
            }
        } catch let error as POSIXError where error.code == .ELOOP
                    || (error.code == .ENOTDIR && Self.hasLinkedComponent(parentURL)) {
            // A link at the Models folder or at any folder above the model: never walked through.
            // A folder replaced by a file is not a link and keeps its own refusal.
            throw ExternalModelError.linkedPath
        }
        guard let directory = try parent.child(name) else {
            let linkedParent = try ModelFileTree.Directory(path: parentURL)
            guard linkedParent.info.st_dev == parent.info.st_dev,
                  ModelFileTree.Identity(linkedParent.info) == ModelFileTree.Identity(parent.info),
                  try Self.deletionVolume(at: parentURL, expected: volume) == volume,
                  try linkedParent.statEntry(name) == nil else { throw ExternalModelError.deletionProof }
            records.remove(at: position)
            try write(records)
            releaseSource(record)
            return .alreadyGone
        }
        try requireUnshared(source, records: records, excluding: record.id, startup: startupSource != nil)
        let libraryURL = index.deletingLastPathComponent()
        let library = ModelFileTree.Identity(try ModelFileTree.Directory(path: libraryURL).info)
        let libraryVolume = try Self.deletionVolume(at: libraryURL)
        if let authority = record.ownedContents {
            guard authority.library == library, authority.libraryVolume == libraryVolume,
                  authority.volume == volume else { throw ExternalModelError.deletionProof }
        }

        do { try lockFolder(directory) }
        catch let error as POSIXError where ModelFileTree.unsupportedLockErrors.contains(error.code.rawValue) {
            // Without the lock another library's install or discard could act here at the same time.
            throw ExternalModelError.cannotLock
        }
        // Older owned folders have a model manifest but no full inventory.
        // A completed download can also prove ancillary files by pinned checksum.
        let current = try directory.snapshot()
        var plan: DeletionPlan
        // Finder may write its metadata into a proven folder while a confirmed
        // deletion waits or runs. Such entries join the durable plan before any unlink.
        func absorbFinderMetadata(_ tree: ModelFileTree.Snapshot, into plan: inout DeletionPlan) throws {
            guard let extended = tree.absorbingFinderMetadata(into: plan.tree) else {
                if tree.root == plan.tree.root, let unknown = tree.firstUnknownEntry(comparedTo: plan.tree) {
                    throw ExternalModelError.unknownFile(unknown)
                }
                throw ExternalModelError.deletionProof
            }
            guard extended != plan.tree else { return }
            try directory.requireFinderSignatures(extended.entries.keys.filter { plan.tree.entries[$0] != extended.entries[$0] },
                                             in: tree)
            plan = DeletionPlan(library: plan.library, libraryVolume: plan.libraryVolume, volume: plan.volume, tree: extended)
            records[position].pendingDeletion = plan
            try write(records, durable: true)
        }
        if let pending = record.pendingDeletion {
            // A plan an older build saved for a legacy record outside the private
            // root is never resumed; the remainder stays for Remove connection.
            guard pending.library == library, pending.libraryVolume == libraryVolume, pending.volume == volume,
                  record.ownedContents != nil || insidePrivateRoot else {
                throw ExternalModelError.deletionProof
            }
            plan = pending
            try absorbFinderMetadata(current, into: &plan)
        } else {
            guard !current.entries.values.contains(where: { $0.kind == S_IFLNK }),
                  let saved = record.manifest, !saved.isEmpty else { throw ExternalModelError.deletionProof }
            let metadata: Set<String>
            if let authority = record.ownedContents {
                let approved = Set(authority.tree.entries.keys)
                metadata = current.finderMetadata(alongside: approved)
                guard current.root == authority.tree.root,
                      authority.tree.entries.allSatisfy({ path, entry in
                          current.entries[path] == entry
                              || (metadata.contains(path) && entry.isFinderMetadata(at: path, alongside: approved))
                      }) else { throw ExternalModelError.deletionProof }
                if let unknown = current.entries.keys.sorted().first(where: { path in
                    !approved.contains(path) && !metadata.contains(path)
                }) { throw ExternalModelError.unknownFile(unknown) }
                try directory.requireFinderSignatures(metadata, in: current)
            } else {
                // Without a recorded inventory nothing binds a folder outside the app's data
                // to this library: a copied library holds the same record, job and marker.
                guard insidePrivateRoot else { throw ExternalModelError.deletionProof }
                metadata = try validateLegacyContents(current, directory: directory, source: source,
                                                      record: record, job: completedJob)
            }
            try validateManifest(record, at: source, ignoringFinderMetadata: metadata.subtracting(saved.map(\.name)))
            try parent.requireWritable()
            try directory.requireWritable()
            plan = DeletionPlan(library: library, libraryVolume: libraryVolume, volume: volume, tree: current)
            records[position].pendingDeletion = plan
            try write(records, durable: true)
        }
        func linkedDirectory() throws -> ModelFileTree.Directory {
            let linkedParent = try ModelFileTree.Directory(path: parentURL)
            guard linkedParent.info.st_dev == parent.info.st_dev,
                  ModelFileTree.Identity(linkedParent.info) == ModelFileTree.Identity(parent.info),
                  try Self.deletionVolume(at: parentURL, expected: volume) == volume,
                  let linked = try linkedParent.child(name),
                  ModelFileTree.Identity(linked.info) == ModelFileTree.Identity(directory.info) else {
                throw ExternalModelError.deletionProof
            }
            return linked
        }
        do {
            try absorbFinderMetadata(linkedDirectory().snapshot(), into: &plan)
            try directory.removeContents(plan.tree) { try writeCheckpoint("after-delete-entry") }
            try parent.remove(name, matching: plan.tree.root)
            try writeCheckpoint("after-delete-directory")
            try parent.synchronize()
        } catch {
            // An intact, still-linked tree can be used again. Retain the plan
            // whenever that cannot be proved, including after a partial unlink.
            // Finder metadata added since the plan is not a removal.
            if let now = try? linkedDirectory().snapshot(),
               plan.tree.entries.keys.allSatisfy({ now.entries[$0] != nil }),
               now.absorbingFinderMetadata(into: plan.tree) != nil {
                records[position].pendingDeletion = nil
                try? write(records, durable: true)
            }
            throw error
        }
        defer {
            if source.path != record.source.path { ExternalModelValidation.evictCachedManifests(at: [source]) }
            releaseSource(record)
        }
        records.remove(at: position)
        try write(records)
        return .deleted
    }

    /// Throws `linkedPath` when the saved model folder or a folder above it is a link,
    /// checked without following links. A missing or unreadable path, or a folder replaced
    /// by a file (ENOTDIR), is left to the volume check and the ownership proof.
    private static func refuseLinkedPath(_ folder: URL) throws {
        do {
            let parent = try ModelFileTree.Directory(path: folder.deletingLastPathComponent())
            if let info = try parent.statEntry(folder.lastPathComponent), info.st_mode & S_IFMT == S_IFLNK {
                throw ExternalModelError.linkedPath
            }
        } catch let error as POSIXError where error.code == .ELOOP
                    || (error.code == .ENOTDIR && hasLinkedComponent(folder.deletingLastPathComponent())) {
            throw ExternalModelError.linkedPath
        } catch ExternalModelError.linkedPath {
            throw ExternalModelError.linkedPath
        } catch { }
    }

    /// Whether a folder on this path is a link, read with lstat. The no-follow walk reports a
    /// link as ENOTDIR, the same error as a folder replaced by a file; only this tells them apart.
    /// The system's own /var and /tmp aliases at the root are not counted, as in the walk.
    private static func hasLinkedComponent(_ url: URL) -> Bool {
        var path = ""
        for (index, component) in url.standardizedFileURL.path.split(separator: "/").enumerated() {
            path += "/" + component
            if index == 0, ["var", "tmp"].contains(component) { continue }
            var info = stat()
            if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK { return true }
        }
        return false
    }

    private func deletionSource(_ record: Record, volume: String) throws -> URL {
        let saved = record.source.standardizedFileURL
        if (try? Self.deletionVolume(at: saved.deletingLastPathComponent(), expected: volume)) != nil {
            return saved
        }
        guard let relative = record.volumeRelativePath, StoredPath.isRelative(relative) else {
            throw ExternalModelError.unavailable
        }
        let mounts = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? []
        let matches = mounts.filter { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volume }
        guard matches.count == 1, let mount = matches.first else { throw ExternalModelError.unavailable }
        return mount.appendingPathComponent(relative).standardizedFileURL
    }

    private func validateLegacyContents(_ tree: ModelFileTree.Snapshot, directory: ModelFileTree.Directory,
                                        source: URL, record: Record, job: ModelDownloadJob?) throws -> Set<String> {
        let manifestNames = Set(record.manifest?.map(\.name).filter { $0 != "conversion.json" } ?? [])
        // In addition to the model files, a legacy download can contain its owner
        // marker and the exact ancillary files pinned in a completed journal entry.
        var extras: [String: ModelDownloadFile] = [:]
        let marker = ".typhoon-owner"
        if let job, job.state == .complete, job.artifactID == record.id, job.component == record.component,
           job.revision == record.revision, job.folderName == record.source.lastPathComponent,
           job.destination.volumeID == record.volumeID,
           (try? job.destination.resolve().path) == source.deletingLastPathComponent().deletingLastPathComponent().path,
           tree.entries[marker]?.kind == S_IFREG {
            guard try directory.readFile(marker, limit: 36, matching: tree.entries[marker]) == Data(job.id.uuidString.utf8) else {
                throw ExternalModelError.deletionProof
            }
            for file in job.files where !file.name.contains("/") {
                guard extras.updateValue(file, forKey: file.name) == nil else { throw ExternalModelError.deletionProof }
            }
        }
        var recognized = manifestNames
        for (path, entry) in tree.entries where entry.kind == S_IFREG && !manifestNames.contains(path) {
            if path == marker, !extras.isEmpty { recognized.insert(path); continue }
            guard let file = extras[path] else { continue }
            guard file.size == entry.size, entry.size <= 64 * 1024 * 1024 else {
                throw ExternalModelError.deletionProof
            }
            let data = try directory.readFile(path, limit: Int(entry.size))
            if let sha256 = file.sha256 {
                guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256 else {
                    throw ExternalModelError.deletionProof
                }
            } else {
                var git = Insecure.SHA1()
                git.update(data: Data("blob \(entry.size)\0".utf8))
                git.update(data: data)
                guard git.finalize().map({ String(format: "%02x", $0) }).joined() == file.gitSHA1 else {
                    throw ExternalModelError.deletionProof
                }
            }
            recognized.insert(path)
        }
        let recognizedDirectories = Set(recognized.flatMap { path -> [String] in
            let parts = path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        })
        let approved = recognized.union(recognizedDirectories).intersection(tree.entries.keys)
        let metadata = tree.finderMetadata(alongside: approved)
        try directory.requireFinderSignatures(metadata, in: tree)
        if let unknown = tree.entries.sorted(by: { $0.key < $1.key }).first(where: { path, entry in
            !(entry.kind == S_IFDIR ? recognizedDirectories.contains(path) : recognized.contains(path))
                && !metadata.contains(path)
        }) {
            throw ExternalModelError.unknownFile(unknown.key)
        }
        return metadata
    }

    static func deletionVolume(at url: URL, expected: String? = nil) throws -> String {
        // A fresh URL avoids cached resource values surviving a volume replacement.
        let fresh = URL(fileURLWithPath: url.path)
        guard let values = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey]),
              let id = values.volumeUUIDString, !id.isEmpty, let volumeURL = values.volume,
              expected == nil || id == expected,
              FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [])?.contains(where: {
                  $0.standardizedFileURL.path == volumeURL.standardizedFileURL.path
              }) == true else { throw ExternalModelError.unavailable }
        return id
    }

    /// Keep the registry lock across the caller's checks and unlink operations.
    func withUnregisteredModelFolders<T>(_ urls: [URL], lease: AppOperationGate.Lease,
                                          _ body: () throws -> T) throws -> T {
        guard AppOperationGate.shared.ownsMaintenance(lease) else { throw AppOperationGate.AdmissionError.busy }
        try beginAccess(gated: false); defer { endAccess() }
        let records = try readForDeletion()
        for url in urls { try requireUnshared(url, records: records) }
        return try body()
    }

    func initializeDownloadRegistry() throws {
        try beginAccess(); defer { endAccess() }
        // A library moved to another disk and linked back keeps downloading, as it
        // always could; deletion still walks the saved path without following links.
        let parent = try ModelFileTree.Directory(path: index.deletingLastPathComponent().resolvingSymlinksInPath())
        if try parent.statEntry(index.lastPathComponent) == nil { try write([]) }
        else { _ = try decode(parent.readAuthorityFile(index.lastPathComponent)) }
    }

    private func requireUnshared(_ target: URL, records: [Record], excluding id: String? = nil,
                                 startup: Bool = false) throws {
        func overlaps(_ other: URL) -> Bool {
            func paths(_ url: URL) -> [String] {
                [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path].map {
                    $0.precomposedStringWithCanonicalMapping.lowercased()
                }
            }
            return paths(target).contains { a in
                paths(other).contains { b in
                    a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") || b.hasPrefix(a + "/")
                }
            }
        }
        for record in records where record.id != id {
            guard !([record.source, candidate(record)] + record.protectedPaths).contains(where: overlaps) else {
                throw ExternalModelError.deletionProof
            }
        }
        // A legacy link may still exist even when its component already has a new record.
        for component in ImportableComponent.allCases {
            let link = modelsRoot.appendingPathComponent(component.relPath)
            if startup {
                // A legacy link can point to a share and has no saved volume.
                // Inspect the entry without resolving its target during launch.
                do {
                    let parent = try ModelFileTree.Directory(path: link.deletingLastPathComponent())
                    if let info = try parent.statEntry(link.lastPathComponent), info.st_mode & S_IFMT == S_IFLNK {
                        throw ExternalModelError.deletionProof
                    }
                } catch let error as POSIXError where error.code == .ENOENT { }
                continue
            }
            guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { continue }
            let source = URL(fileURLWithPath: path, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
            guard !overlaps(source) else { throw ExternalModelError.deletionProof }
            if let legacy = try? makeRecord(component, source: source),
               legacy.protectedPaths.contains(where: overlaps) { throw ExternalModelError.deletionProof }
        }
    }

    private func releaseSource(_ record: Record) {
        ExternalModelValidation.evictCachedManifests(at: [record.source] + (scopes[record.id].map { [$0] } ?? []))
        scopes.removeValue(forKey: record.id)?.stopAccessingSecurityScopedResource()
    }

    /// Idempotent adoption of complete app-owned canonical folders. No copy/delete/download.
    func adoptManagedFolders() throws {
        try beginAccess(); defer { endAccess() }
        try adoptLegacyLinks()
        let registered = try read()
        for component in ImportableComponent.allCases {
            let canonical = modelsRoot.appendingPathComponent(component.relPath)
            guard !registered.contains(where: { $0.component == component && $0.source.standardizedFileURL.path == canonical.standardizedFileURL.path }), (try? FileManager.default.destinationOfSymbolicLink(atPath: canonical.path)) == nil,
                  FileManager.default.fileExists(atPath: canonical.path),
                  ModelImportService.identify(canonical) == component,
                  (try? ExternalModelValidation.manifest(at: canonical, component: component)) != nil else { continue }
            _ = try registerArtifact(component, source: canonical, owned: true)
        }
    }

    /// Serialize the final ownership check and deletion with connection mutations.
    /// A newly connected source cannot slip between a cleanup check and removeItem.
    func removeManagedItem(at url: URL, includingOwnedModels: Bool = false) throws {
        // Maintenance owns its admission lease; this call must remain usable while that lease is held.
        try beginAccess(gated: false); defer { endAccess() }
        guard !protects(url, includingOwnedModels: includingOwnedModels) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: url)
    }

    /// Fail closed if the registry is damaged. Protect sources AND HF snapshot blob targets.
    func protects(_ deletion: URL, includingOwnedModels: Bool = false) -> Bool {
        do {
            try beginAccess(gated: false); defer { endAccess() }
            var records = try read()
            // Legacy links also protect their originals, without mutating the index during cleanup.
            for component in ImportableComponent.allCases where !records.contains(where: { $0.component == component }) {
                let link = modelsRoot.appendingPathComponent(component.relPath)
                guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) else { continue }
                let source = URL(fileURLWithPath: path, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
                records.append((try? makeRecord(component, source: source)) ?? Record(component: component, source: source,
                    bookmark: nil, volumeID: nil, volumeRelativePath: nil, manifest: nil, protectedPaths: [source]))
            }
            return records.contains { record in
                // Explicit Remove all data may erase app-owned internal weights. External
                // originals and dependencies remain protected, including mixed-link folders.
                let paths = [record.source, candidate(record)] + record.protectedPaths
                if includingOwnedModels, record.owned == true,
                   paths.allSatisfy({ Self.contains(modelsRoot.resolvingSymlinksInPath(), $0.resolvingSymlinksInPath()) }) { return false }
                return paths.contains {
                    Self.contains(deletion.resolvingSymlinksInPath(), $0.resolvingSymlinksInPath())
                }
            }
        } catch { return true }
    }
}

enum ModelConnectionProblem: LocalizedError, Equatable, Sendable {
    var errorDescription: String? { L10n.tr(message) }

    case disk(String?), folder, unreadable, pendingDeletion

    var message: L10n.Message {
        switch self {
        case .disk(let name?):
            L10n.message("The disk “\(name)” is not connected.")
        case .disk(nil):
            L10n.message("The model's disk is not connected.")
        case .folder:
            L10n.message("The model folder could not be found or has been replaced.")
        case .unreadable:
            L10n.message("The model folder could not be read.")
        case .pendingDeletion:
            L10n.message("Model file deletion is incomplete. In Models, choose Delete files to retry.")
        }
    }
}

extension ExternalModelStore {
    /// The mount list can explain a failed read, but only the no-follow proof
    /// below can authorize forgetting a connection.
    private func diskIsDisconnected(_ record: Record) -> Bool {
        guard let mounts = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) else {
            return false
        }
        if let uuid = record.volumeID {
            return !mounts.contains { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == uuid }
        }
        guard let name = Self.savedDiskName(record.source) else { return false }
        return !mounts.contains { $0.standardizedFileURL.path == "/Volumes/" + name }
    }

    private static func savedDiskName(_ source: URL) -> String? {
        let parts = source.standardizedFileURL.pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : nil
    }

    func connectionProblem(_ record: Record, error: any Error) -> ModelConnectionProblem {
        if record.pendingDeletion != nil { return .pendingDeletion }
        if diskIsDisconnected(record) { return .disk(Self.savedDiskName(record.source)) }
        switch error {
        case ExternalModelError.changed: return .folder
        case ExternalModelError.unavailable:
            // A failed FileManager existence check also covers permission and privacy denial.
            let path = candidate(record).path
            var info = stat()
            if lstat(path, &info) != 0, errno == ENOENT { return .folder }
            return .unreadable
        default: return .unreadable
        }
    }

    private func hasPendingDeletion(_ id: String, in records: [Record]) -> PendingDeletionState {
        guard let record = records.first(where: { $0.id == id && $0.retired != true }) else { return .unknown }
        return record.pendingDeletion != nil ? .pending : .notPending
    }

    private func connectionIsProvablyAbsent(_ record: Record) -> Bool {
        guard let volume = record.volumeID else { return false }
        let bookmark = record.bookmark.flatMap { try? resolveBookmark($0) }
        let scoped = bookmark?.startAccessingSecurityScopedResource() == true
        defer { if scoped { bookmark?.stopAccessingSecurityScopedResource() } }
        // The bookmark still finds the folder somewhere: whatever the saved path says, it exists.
        if let bookmark, FileManager.default.fileExists(atPath: bookmark.path) { return false }
        do {
            try Self.refuseLinkedPath(record.source.standardizedFileURL)
            let source = try deletionSource(record, volume: volume)
            let parentURL = source.deletingLastPathComponent()
            let name = source.lastPathComponent
            let parent = try ModelFileTree.Directory(path: parentURL)
            guard try parent.statEntry(name) == nil else { return false }
            let linkedParent = try ModelFileTree.Directory(path: parentURL)
            return try linkedParent.info.st_dev == parent.info.st_dev
                && ModelFileTree.Identity(linkedParent.info) == ModelFileTree.Identity(parent.info)
                && Self.deletionVolume(at: parentURL, expected: volume) == volume
                && linkedParent.statEntry(name) == nil
        } catch { return false }
    }

    /// One folder, one record: another connection already reads this folder (by its saved
    /// path or where its bookmark finds it), so relocating a second record there is refused.
    private func folderIsConnected(_ folder: URL, except id: String, in records: [Record]) -> Bool {
        let target = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return records.contains { record in
            record.id != id && record.retired != true
                && (record.source.resolvingSymlinksInPath().standardizedFileURL.path == target
                    || candidate(record).standardizedFileURL.path == target)
        }
    }

    /// Locate for a record whose folder is gone, in Locate's phases: the precondition is read
    /// under the store lock, the hash runs without it, and the commit re-checks the precondition
    /// under the lock. A candidate with a different manifest never gets a new identity.
    func reconnectMovedArtifact(_ id: String, component: ImportableComponent, to folder: URL,
                                manifest: [ExternalModelValidation.FileStamp]) throws -> Record? {
        try Task.checkCancellation()
        // Under the store lock: the record, its deletion state, and where its folder is now.
        guard let (original, oldFolder) = try { () throws -> (Record, URL?)? in
            try beginAccess(); defer { endAccess() }
            let records = try readForDeletion()
            guard let original = records.first(where: { $0.id == id && $0.component == component }),
                  hasPendingDeletion(id, in: records) == .notPending,
                  let saved = original.manifest, ExternalModelValidation.sameModel(saved, manifest),
                  !diskIsDisconnected(original), !folderIsConnected(folder, except: id, in: records) else { return nil }
            return (original, try? available(original))
        }() else { return nil }
        // Without the lock: a folder still at the record's place must fail its own check
        // (changed or incomplete); a usable one is never replaced.
        let names = (original.manifest ?? []).map(\.name)
        var oldPrint: String?
        if let oldFolder {
            oldPrint = Self.statFingerprint(oldFolder, files: names)
            // `refreshed` returns nil for a folder that is fine and up to date: only a throw
            // means the folder at the record's place is not usable.
            do { _ = try refreshed(original, at: oldFolder); return nil } catch {}
        }
        let committed = try relocate(id, to: folder) { current, records in
            // The precondition again, at the commit: still not usable, same state as checked.
            guard current.component == component, self.hasPendingDeletion(id, in: records) == .notPending,
                  !self.diskIsDisconnected(current), !self.folderIsConnected(folder, except: id, in: records) else {
                return false
            }
            let now = try? self.available(current)
            guard let oldFolder else { return now == nil }
            return now == oldFolder && Self.statFingerprint(oldFolder, files: names) == oldPrint
        }
        guard committed else { return nil }
        try beginAccess(); defer { endAccess() }
        return try read().first { $0.id == id }
    }

    /// "Connect it as a new source", in registerArtifact's phases: a usable connection of the
    /// folder is reused; a record whose folder no longer matches it keeps its identity (renders
    /// and profiles name it) and the folder gets a new record beside it. Nothing becomes
    /// preferred unless `prefer` is set. An unreadable existing catalog never authorizes a
    /// mutation of its records.
    func connectFoundArtifact(_ component: ImportableComponent, at folder: URL, prefer: Bool = false) throws -> Record {
        try Task.checkCancellation()
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        let source = folder.resolvingSymlinksInPath()
        func records() throws -> [Record] {
            let records = try read()
            return records.isEmpty ? records : try readForDeletion()
        }
        // Under the store lock: the folder's usable connection, preferred when asked.
        func reused(resolvingBookmarks: Bool) throws -> Record? {
            var current = try records()
            let found: Record?
            do { found = try connection(of: source, component: component, in: &current, resolvingBookmarks: resolvingBookmarks) }
            catch ExternalModelError.changed { found = nil }
            guard let found else { return nil }
            return prefer ? try preferring(found.id, in: &current) : found
        }
        do {
            try beginAccess(); defer { endAccess() }
            if let found = try reused(resolvingBookmarks: false) { return found }
        }
        // Inspecting the folder reads its model files; that needs no store lock.
        guard ModelImportService.identify(source) == component else { throw ExternalModelError.changed }
        var record = try makeRecord(component, source: source)
        try beginAccess(); defer { endAccess() }
        // A connection found through its bookmark, or made by another caller meanwhile.
        if let found = try reused(resolvingBookmarks: true) { return found }
        var current = try records()
        record.artifactID = UUID().uuidString
        record.preferred = false
        current.append(record)
        if prefer { return try preferring(record.id, in: &current) }
        try write(current)
        return record
    }

    /// Make one record its component's preferred source; the caller holds the store lock.
    /// Neither it nor the source it replaces may have a pending or unknown file deletion.
    private func preferring(_ id: String, in records: inout [Record]) throws -> Record {
        guard let i = records.firstIndex(where: { $0.id == id }) else { throw ExternalModelError.registry }
        let component = records[i].component
        guard hasPendingDeletion(id, in: records) == .notPending, !records.contains(where: {
            $0.component == component && $0.isPreferred && $0.id != id && hasPendingDeletion($0.id, in: records) != .notPending
        }) else { throw ExternalModelError.deletionPending }
        for j in records.indices where records[j].component == component { records[j].preferred = records[j].id == id }
        try write(records)
        return records[i]
    }

    /// Make `id` its slot's preferred source. A provably absent source it replaces that the app
    /// does not own is forgotten, unless the caller keeps it (`keeping`).
    func repairModelPreference(_ id: String, keeping: Set<String>, preferences: ModelSetupStateStore,
                               queue: ModelConnectionPins) throws -> Bool {
        try beginAccess(); defer { endAccess() }
        try Task.checkCancellation()
        var records = try readForDeletion()
        guard let chosen = records.first(where: { $0.id == id }),
              hasPendingDeletion(id, in: records) == .notPending else { return false }
        let old = records.first { $0.component == chosen.component && $0.isPreferred }
        if let old {
            if old.id == id || hasPendingDeletion(old.id, in: records) != .notPending || (try? checked(old)) != nil {
                return false
            }
        }
        _ = try checked(chosen)
        for i in records.indices where records[i].component == chosen.component {
            records[i].preferred = records[i].id == id
        }
        if let old, old.owned != true, !keeping.contains(old.id), connectionIsProvablyAbsent(old),
           try commitForgottenConnection(old, in: records, preferences: preferences, queue: queue) {
            return true
        }
        try write(records)
        return true
    }

    /// A probe for the Models screen's count: only the registry read holds the store lock; the
    /// absence proof (which also finds a folder through its bookmark or on its volume) runs
    /// without it. Forgetting proves it again under the lock.
    func canForgetAbsentConnection(_ id: String, pinned: Set<String>) -> Bool {
        guard !Task.isCancelled, !pinned.contains(id) else { return false }
        let record = { () -> Record? in
            guard (try? beginAccess()) != nil else { return nil }
            defer { endAccess() }
            guard let records = try? readForDeletion(), hasPendingDeletion(id, in: records) == .notPending else { return nil }
            return records.first { $0.id == id && $0.owned != true }
        }()
        guard let record, !Task.isCancelled else { return false }
        return connectionIsProvablyAbsent(record)
    }

    func forgetAbsentConnection(_ id: String, preferences: ModelSetupStateStore, queue: ModelConnectionPins) throws -> Bool {
        try beginAccess(); defer { endAccess() }
        try Task.checkCancellation()
        let records = try readForDeletion()
        guard hasPendingDeletion(id, in: records) == .notPending,
              let record = records.first(where: { $0.id == id }), record.owned != true,
              (try? checked(record)) == nil, connectionIsProvablyAbsent(record) else { return false }
        return try commitForgottenConnection(record, in: records, preferences: preferences, queue: queue)
    }

    private func commitForgottenConnection(_ old: Record, in records: [Record],
                                           preferences: ModelSetupStateStore, queue: ModelConnectionPins) throws -> Bool {
        var updated = records
        guard let i = updated.firstIndex(where: { $0.id == old.id }) else { return false }
        if old.artifactID == nil {
            // Retire a legacy record so its untouched symbolic link is never re-adopted.
            updated[i].retired = true; updated[i].preferred = false
        } else {
            updated.remove(at: i)
        }
        let forgotten = try preferences.withUnpinnedConnection(old.id) {
            try queue.withUnpinnedConnection(old.id) { try write(updated) }
        }
        if forgotten { releaseSource(old) }
        return forgotten
    }
}

// Hold real directory descriptors from the filesystem root down. Neither inspection
// nor unlinking crosses a symlink or, inside the owned tree, a mounted subtree.
struct ModelFileTree: Sendable {
    struct Identity: Codable, Equatable, Sendable {
        let inode: UInt64
        let birthSeconds: Int64
        let birthNanoseconds: Int64

        init(_ info: stat) {
            inode = info.st_ino
            birthSeconds = Int64(info.st_birthtimespec.tv_sec)
            birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        let identity: Identity
        let kind: mode_t
        let size: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init(_ info: stat) throws {
            identity = Identity(info)
            kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || ((kind == S_IFREG || kind == S_IFLNK) && info.st_nlink == 1) else {
                throw ExternalModelError.deletionProof
            }
            // Removing children legitimately changes a directory's size and timestamps.
            size = kind == S_IFREG ? info.st_size : 0
            changedSeconds = kind == S_IFDIR ? 0 : Int64(info.st_ctimespec.tv_sec)
            changedNanoseconds = kind == S_IFDIR ? 0 : Int64(info.st_ctimespec.tv_nsec)
        }

        // Inventory already checks the device and rejects multiply linked files. The file's
        // signature is checked separately (Directory.requireFinderSignatures).
        func isFinderMetadata(at path: String, alongside approved: Set<String>) -> Bool {
            guard kind == S_IFREG else { return false }
            let nameStart = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
            let name = path[nameStart...]
            if name == ".DS_Store" { return true }
            return name.hasPrefix("._") && name.count > 2
                && approved.contains(String(path[..<nameStart]) + String(name.dropFirst(2)))
        }
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var root: Entry
        var entries: [String: Entry]
        var bytes: Int64 {
            entries.values.reduce(0) { total, entry in
                let sum = total.addingReportingOverflow(entry.size)
                return sum.overflow ? Int64.max : sum.partialValue
            }
        }
        func isRemainder(of plan: Self) -> Bool {
            root == plan.root && entries.allSatisfy { plan.entries[$0.key] == $0.value }
        }

        func finderMetadata(alongside approved: Set<String>) -> Set<String> {
            Set(entries.compactMap { path, entry in entry.isFinderMetadata(at: path, alongside: approved) ? path : nil })
        }

        /// The plan extended by Finder metadata that appeared or was rewritten since
        /// it was saved, beside planned content; nil when anything else is new or changed.
        func absorbingFinderMetadata(into plan: Self) -> Self? {
            guard root == plan.root else { return nil }
            let content = plan.contentPaths
            var extended = plan
            for (path, entry) in entries where plan.entries[path] != entry {
                guard entry.isFinderMetadata(at: path, alongside: content),
                      plan.entries[path].map({ $0.isFinderMetadata(at: path, alongside: content) }) ?? true else { return nil }
                extended.entries[path] = entry
            }
            return extended
        }

        /// The first entry new to `plan` that is not Finder metadata, for the user's message.
        func firstUnknownEntry(comparedTo plan: Self) -> String? {
            let content = plan.contentPaths
            return entries.keys.sorted().first { path in
                plan.entries[path] == nil && entries[path]?.isFinderMetadata(at: path, alongside: content) != true
            }
        }

        // Sidecars of sidecars are not accepted, as on the first attempt.
        private var contentPaths: Set<String> {
            Set(entries.keys).subtracting(finderMetadata(alongside: Set(entries.keys)))
        }

        var isValid: Bool {
            root.kind == S_IFDIR && entries.count <= 100_000 && entries.allSatisfy { path, entry in
                guard StoredPath.isRelative(path), entry.size >= 0,
                      [S_IFREG, S_IFDIR, S_IFLNK].contains(entry.kind) else { return false }
                guard let slash = path.lastIndex(of: "/") else { return true }
                return entries[String(path[..<slash])]?.kind == S_IFDIR
            }
        }
    }

    static func posix() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// Lock errors of disks and shares that cannot lock a directory at all.
    static let unsupportedLockErrors = [ENOTSUP, EBADF, EINVAL, ENOLCK, EOPNOTSUPP]

    static func synchronize(_ url: URL) throws {
        let descriptor = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw posix() }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw posix() }
        try Directory(path: url.deletingLastPathComponent()).synchronize()
    }

    final class Directory {
        let fd: Int32
        let info: stat

        init(path: URL) throws {
            guard path.isFileURL else { throw ExternalModelError.deletionProof }
            var descriptor = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw ModelFileTree.posix() }
            do {
                var components = path.standardizedFileURL.path.split(separator: "/")
                // Foundation preserves these macOS system aliases for temporary
                // locations. Accept only their fixed targets on the sealed root.
                if let first = components.first, ["var", "tmp"].contains(first),
                   let link = try? FileManager.default.destinationOfSymbolicLink(atPath: "/" + first),
                   link == "private/" + first || link == "/private/" + first {
                    components.insert("private", at: 0)
                }
                for component in components {
                    guard StoredPath.isComponent(String(component)) else { throw ExternalModelError.deletionProof }
                    let next = openat(descriptor, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard next >= 0 else { throw ModelFileTree.posix() }
                    close(descriptor)
                    descriptor = next
                }
                var info = stat()
                guard fstat(descriptor, &info) == 0 else { throw ModelFileTree.posix() }
                self.info = info
                fd = descriptor
            } catch {
                close(descriptor)
                throw error
            }
        }

        private init(_ fd: Int32) throws {
            guard fd >= 0 else { throw ModelFileTree.posix() }
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                let failure = ModelFileTree.posix()
                close(fd)
                throw failure
            }
            self.fd = fd
            self.info = info
        }

        // Install gets access to the chosen folder and checks its children
        // relative to that descriptor without opening protected ancestors.
        convenience init(opening location: URL) throws {
            try self.init(open(location.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        }

        deinit { close(fd) }

        // An install or discard in another app library may share this volume
        // but can only operate on this job's inode while it holds the lock.
        func lockForDownload() throws {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw StoredPath.Failure.busy }
                throw ModelFileTree.posix()
            }
        }

        func synchronize() throws {
            guard fsync(fd) == 0 else { throw ModelFileTree.posix() }
        }

        func requireWritable() throws {
            var volume = statfs()
            guard fstatfs(fd, &volume) == 0 else { throw ModelFileTree.posix() }
            guard volume.f_flags & UInt32(MNT_RDONLY) == 0 else { throw POSIXError(.EROFS) }
            guard faccessat(fd, ".", W_OK | X_OK, AT_EACCESS) == 0 else { throw ModelFileTree.posix() }
        }

        func child(_ name: String) throws -> Directory? {
            guard let info = try statEntry(name) else { return nil }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == self.info.st_dev else {
                throw ExternalModelError.deletionProof
            }
            let result = try Directory(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            guard Identity(result.info) == Identity(info), result.info.st_dev == info.st_dev else {
                throw ExternalModelError.deletionProof
            }
            return result
        }

        func statEntry(_ name: String) throws -> stat? {
            guard StoredPath.isComponent(name) else { throw ExternalModelError.deletionProof }
            var info = stat()
            if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
            if errno == ENOENT { return nil }
            throw ModelFileTree.posix()
        }

        func names() throws -> [String] {
            // An independent open description keeps each enumeration at offset zero.
            let cursor = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard cursor >= 0 else { throw ModelFileTree.posix() }
            guard let stream = fdopendir(cursor) else {
                let failure = ModelFileTree.posix()
                close(cursor)
                throw failure
            }
            defer { closedir(stream) }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw ModelFileTree.posix() }
                    return names.sorted()
                }
                let capacity = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                        String(validatingCString: $0)
                    }
                }
                guard let name else { throw ExternalModelError.deletionProof }
                if name == "." || name == ".." { continue }
                guard StoredPath.isComponent(name), names.count < 100_000 else { throw ExternalModelError.deletionProof }
                names.append(name)
            }
        }

        func snapshot() throws -> Snapshot {
            var entries: [String: Entry] = [:]
            try inventory(prefix: "", depth: 0, into: &entries)
            return Snapshot(root: try Entry(info), entries: entries)
        }

        private func inventory(prefix: String, depth: Int, into entries: inout [String: Entry]) throws {
            guard depth <= 64 else { throw ExternalModelError.deletionProof }
            for name in try names() {
                guard entries.count < 100_000, let info = try statEntry(name), info.st_dev == self.info.st_dev else {
                    throw ExternalModelError.deletionProof
                }
                let path = prefix + name, entry = try Entry(info)
                guard entries.updateValue(entry, forKey: path) == nil else { throw ExternalModelError.deletionProof }
                if entry.kind == S_IFDIR {
                    guard let child = try child(name), Identity(child.info) == entry.identity else {
                        throw ExternalModelError.deletionProof
                    }
                    try child.inventory(prefix: path + "/", depth: depth + 1, into: &entries)
                }
            }
        }

        func remove(_ name: String, matching expected: Entry) throws {
            guard let info = try statEntry(name), info.st_dev == self.info.st_dev,
                  try Entry(info) == expected else { throw ExternalModelError.deletionProof }
            guard unlinkat(fd, name, expected.kind == S_IFDIR ? AT_REMOVEDIR : 0) == 0 else {
                throw ModelFileTree.posix()
            }
        }

        func removeContents(_ snapshot: Snapshot, prefix: String = "", markersLast: [String] = [],
                            checkpoint: () throws -> Void = {}) throws {
            let names = try names()
            // Finder metadata follows the payload, so a refused first unlink leaves
            // the planned tree whole; ownership markers go last of all.
            let isMetadata = { (name: String) in name == ".DS_Store" || name.hasPrefix("._") }
            let unmarked = names.filter { !markersLast.contains($0) }
            let ordered = unmarked.filter { !isMetadata($0) } + unmarked.filter(isMetadata)
                + markersLast.filter { names.contains($0) }
            for name in ordered {
                let path = prefix + name
                guard let entry = snapshot.entries[path] else { throw ExternalModelError.deletionProof }
                if entry.kind == S_IFDIR {
                    guard let child = try child(name), Identity(child.info) == entry.identity else {
                        throw ExternalModelError.deletionProof
                    }
                    try child.removeContents(snapshot, prefix: path + "/", checkpoint: checkpoint)
                }
                try remove(name, matching: entry)
                try checkpoint()
            }
        }

        /// Read small ownership evidence through the checked directory, never a symlink or FIFO.
        func readFile(_ name: String, limit: Int, matching expected: Entry? = nil) throws -> Data {
            guard StoredPath.isComponent(name) else { throw ExternalModelError.deletionProof }
            let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw ModelFileTree.posix() }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_dev == self.info.st_dev, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_size >= 0, info.st_size <= limit else {
                throw ExternalModelError.deletionProof
            }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count == info.st_size,
                  expected == nil || (fstat(descriptor, &info) == 0 && (try? Entry(info)) == expected) else {
                throw ExternalModelError.deletionProof
            }
            return data
        }

        func writeNewFile(_ name: String, data: Data) throws {
            guard StoredPath.isComponent(name) else { throw ExternalModelError.deletionProof }
            let descriptor = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw ModelFileTree.posix() }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: data)
        }

        /// Finder metadata is recognized by its signature, read through the checked folder
        /// without following links: a "._" file starts with the AppleDouble magic 00 05 16 07,
        /// a ".DS_Store" with 00 00 00 01 followed by "Bud1". Anything else is a foreign file.
        func requireFinderSignatures(_ paths: some Sequence<String>, in tree: Snapshot) throws {
            for path in paths {
                var parts = path.split(separator: "/").map(String.init)
                guard let name = parts.popLast() else { continue }
                let signature: Data
                if name == ".DS_Store" { signature = Data([0x00, 0x00, 0x00, 0x01, 0x42, 0x75, 0x64, 0x31]) }
                else if name.hasPrefix("._") { signature = Data([0x00, 0x05, 0x16, 0x07]) }
                else { continue }
                var folder = self
                for part in parts {
                    guard let next = try folder.child(part) else { throw ExternalModelError.unknownFile(path) }
                    folder = next
                }
                guard (try? folder.readHeader(name, count: signature.count, matching: tree.entries[path])) == signature else {
                    throw ExternalModelError.unknownFile(path)
                }
            }
        }

        /// The first bytes of a regular, singly linked file on this device, read without following links.
        func readHeader(_ name: String, count: Int, matching expected: Entry?) throws -> Data {
            guard StoredPath.isComponent(name) else { throw ExternalModelError.deletionProof }
            let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw ModelFileTree.posix() }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_dev == self.info.st_dev, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, expected == nil || (try? Entry(info)) == expected else {
                throw ExternalModelError.deletionProof
            }
            return try handle.read(upToCount: count) ?? Data()
        }

        func readAuthorityFile(_ name: String) throws -> Data {
            let data = try readFile(name, limit: 64 * 1024 * 1024)
            guard !data.contains(0) else { throw ExternalModelError.registry }
            try ExternalModelValidation.rejectDuplicateJSONKeys(data)
            return data
        }
    }
}
