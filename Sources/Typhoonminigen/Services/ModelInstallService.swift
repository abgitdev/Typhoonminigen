import Foundation
import Darwin
import CryptoKit

/// Pins a complete install manifest before any weight is written. Payload and partial
/// files stay on the chosen volume; only the small job journal lives in app support.
actor ModelInstallService {
    private static let ownerMarker = ".typhoon-owner"
    static let libraryMarker = ".typhoon-library"

    let stateStore: ModelSetupStateStore
    let sources: ExternalModelStore
    private let lockFolder: @Sendable (ModelFileTree.Directory) throws -> Void
    init(stateStore: ModelSetupStateStore, sources: ExternalModelStore,
         lockFolder: @escaping @Sendable (ModelFileTree.Directory) throws -> Void = { try $0.lockForDownload() }) {
        self.stateStore = stateStore; self.sources = sources; self.lockFolder = lockFolder
    }

    /// Small optional helpers belong to app-managed storage, independently of
    /// the external destination selected for multi-gigabyte generation weights.
    func destination(for component: ImportableComponent, chosen: ModelStorageLocation?) throws -> ModelStorageLocation {
        if component == .sam21Tiny {
            try FileManager.default.createDirectory(at: sources.modelsRoot, withIntermediateDirectories: true)
            return try ModelStorageLocation(url: sources.modelsRoot)
        }
        guard let chosen else { throw ModelSetupError.destination }
        return try stateStore.resolveDestination(chosen)
    }

    func prepare(_ component: ImportableComponent, destination: ModelStorageLocation, token: String?) async throws -> ModelDownloadJob {
        try AppRuntime.requireExternalExecution()
        let destination = try stateStore.resolveDestination(destination)
        if component == .sam21Tiny {
            return ModelDownloadJob(id: UUID(), component: component, destination: destination,
                revision: ModelSegmentationCatalog.revision, files: ModelSegmentationCatalog.downloadFiles,
                state: .queued, progress: 0)
        }
        let info = try await json(url: URL(string: "https://huggingface.co/api/models/\(component.repo)")!, token: token)
        guard let object = info.0 as? [String: Any], let revision = object["sha"] as? String,
              revision.count == 40, revision.allSatisfy(\.isHexDigit) else { throw ModelSetupError.manifest }
        var files: [ModelDownloadFile] = []
        var next: URL? = URL(string: "https://huggingface.co/api/models/\(component.repo)/tree/\(revision)" + (component.downloadSubfolder.map { "/" + $0 } ?? ""))
        var visited = Set<URL>()
        while let url = next {
            guard visited.insert(url).inserted, visited.count <= 20 else { throw ModelSetupError.manifest }
            let (data, response) = try await json(url: url, token: token)
            guard let items = data as? [[String: Any]] else { throw ModelSetupError.manifest }
            for item in items {
                guard item["type"] as? String == "file", let path = item["path"] as? String else { continue }
                let name = (path as NSString).lastPathComponent
                guard Self.wanted(name) else { continue }
                guard !path.split(separator: "/").contains(".."), ExternalModelValidation.safeName(name),
                      let size = (item["size"] as? NSNumber)?.int64Value, size > 0, size < 1_000_000_000_000 else { throw ModelSetupError.manifest }
                let lfs = item["lfs"] as? [String: Any]
                let sha = lfs?["oid"] as? String
                let git = lfs == nil ? item["oid"] as? String : nil
                guard Self.validHash(sha, count: 64) || Self.validHash(git, count: 40) else {
                    // Gated API listings mask hashes without access. Do not install unverified bytes.
                    throw ResumableDownloadError.http(403, component.repo)
                }
                if component == .transformer4B, name == "diffusion_pytorch_model.safetensors",
                   sha != "fb6e95fd62f2af89151cef9f22a99da842a0968ecec35bdeaf8d58403ad14f8d" { throw ModelSetupError.manifest }
                files.append(ModelDownloadFile(path: path, size: size, sha256: sha, gitSHA1: git))
            }
            next = nil
            if let link = response.value(forHTTPHeaderField: "Link") {
                for entry in link.split(separator: ",") where entry.contains("rel=\"next\"") {
                    if let start = entry.firstIndex(of: "<"), let end = entry.firstIndex(of: ">"), start < end,
                       let candidate = URL(string: String(entry[entry.index(after: start)..<end])),
                       candidate.scheme == "https", candidate.host == "huggingface.co",
                       candidate.path.hasPrefix("/api/models/\(component.repo)/tree/\(revision)") { next = candidate }
                }
            }
        }
        guard files.count < 10_000, files.contains(where: { $0.name.hasSuffix(".safetensors") }),
              Set(files.map(\.name)).count == files.count else { throw ModelSetupError.manifest }
        return ModelDownloadJob(id: UUID(), component: component, destination: destination, revision: revision,
                                files: files.sorted { $0.path < $1.path }, state: .queued, progress: 0)
    }

    func install(_ job: ModelDownloadJob, token: String?,
                 progress: @escaping @Sendable (Double, String) -> Void) async throws -> ExternalModelStore.Record {
        try AppRuntime.requireExternalExecution()
        guard job.pendingDiscard == nil else { throw ModelSetupError.occupied }
        var job = job
        job.destination = try stateStore.resolveDestination(job.destination)
        if job.component == .sam21Tiny {
            guard job.revision == ModelSegmentationCatalog.revision,
                  (job.files == ModelSegmentationCatalog.downloadFiles || job.files == ModelSegmentationCatalog.files) else { throw ModelSetupError.manifest }
        } else {
            guard job.files.allSatisfy({ $0.relativeDestination == nil }) else { throw ModelSetupError.manifest }
        }
        guard let revision = job.revision, Self.validHash(revision, count: 40), !job.files.isEmpty, job.files.count < 10_000,
              Set(job.files.map(\.name)).count == job.files.count,
              job.files.allSatisfy({ file in
                  file.size > 0 && file.size < 1_000_000_000_000
                  && (ExternalModelValidation.safeName(file.name)
                      || (job.component == .sam21Tiny && ModelSegmentationCatalog.paths.contains(file.name)))
                  && !file.path.split(separator: "/").contains("..") && !file.path.hasPrefix("/")
                  && (Self.validHash(file.sha256, count: 64) || Self.validHash(file.gitSHA1, count: 40))
              }), job.files.count < 10_000 else { throw ModelSetupError.manifest }
        let root = try job.destination.resolve()
        let scope = root.startAccessingSecurityScopedResource()
        defer { if scope { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let staging = root.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
        let final = root.appendingPathComponent("Typhoon Models").appendingPathComponent(job.folderName)
        guard ExternalModelStore.contains(root, staging.resolvingSymlinksInPath()),
              ExternalModelStore.contains(root, final.resolvingSymlinksInPath()) else { throw ModelSetupError.occupied }
        let destination = try ModelFileTree.Directory(opening: root)
        func openFolder(_ url: URL) throws -> ModelFileTree.Directory? {
            try destination.child(url.deletingLastPathComponent().lastPathComponent)?.child(url.lastPathComponent)
        }
        // The job marker travels with a copied library. Only this library's own
        // marker, or the app's private Models folder, lets the result be deleted
        // by the app later; anything else is registered as a connected source.
        // Claiming ownership is not destructive: a library linked from another disk
        // still recognizes its own Models folder. Discard keeps the no-follow test.
        let privateDestination = Self.isPrivate(destination, modelsRoot: sources.modelsRoot.resolvingSymlinksInPath())
        var owned = privateDestination
        // Retain the inode lock through a final/staging rename too, so a second
        // library using the same destination cannot discard this active transfer.
        var lockedDirectory: ModelFileTree.Directory?
        defer { withExtendedLifetime(lockedDirectory) {} }
        // Recovery after the final rename but before the journal/registry commit.
        if let directory = try openFolder(final) {
            try Self.lockInstallDirectory(directory)
            lockedDirectory = directory
            owned = try checkInstallOwner(directory, job: job) || privateDestination
            do {
                try Self.verify(job.files, at: final)
                if job.component == .sam21Tiny { try ModelSegmentationCatalog.installNotices(at: final) }
                return try register(job, at: final, directory: directory, owned: owned)
            } catch ModelSetupError.checksum {
                // Moving a finished folder back is limited to one this library made;
                // another library may already use it.
                guard owned else { throw ModelSetupError.occupied }
                // Final rename preceded a crash or a corrupt owned file. Return it to this
                // job's staging area so the normal per-file check can repair it on resume.
                guard !fm.fileExists(atPath: staging.path) else { throw ModelSetupError.occupied }
                try Self.createChildFolder(staging.deletingLastPathComponent())
                try fm.moveItem(at: final, to: staging)
            }
        }
        if !fm.fileExists(atPath: staging.path) {
            let binding = try JSONEncoder().encode(stateStore.libraryBinding())
            try Self.createChildFolder(staging.deletingLastPathComponent())
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            guard let directory = try openFolder(staging) else { throw ModelSetupError.occupied }
            try Self.lockInstallDirectory(directory)
            try directory.writeNewFile(Self.ownerMarker, data: Data(job.id.uuidString.utf8))
            // Never retroactively claim an older job folder or another library's files.
            try directory.writeNewFile(Self.libraryMarker, data: binding)
            lockedDirectory = directory
            owned = true
        }
        if lockedDirectory == nil {
            guard let directory = try openFolder(staging) else { throw ModelSetupError.occupied }
            try Self.lockInstallDirectory(directory)
            owned = try checkInstallOwner(directory, job: job) || privateDestination
            lockedDirectory = directory
        }
        let probe = staging.appendingPathComponent(".write-probe")
        try Data([0]).write(to: probe, options: .atomic)
        try fm.removeItem(at: probe)
        let total = job.files.reduce(Int64(0)) { $0 + $1.size }
        // Allocated partial blocks already consume volume capacity, so subtract only those,
        // never a sparse preallocation's logical multi-GB size.
        let present = Self.allocatedBytes(at: staging)
        let needed = max(0, total - present) + 512 * 1024 * 1024
        let values = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
        if let free, free < needed { throw ModelImportError.insufficientDisk(needed: needed, free: free) }
        var done: Int64 = 0
        for file in job.files {
            try Task.checkCancellation()
            guard try job.destination.resolve() == root else { throw ModelSetupError.destination }
            let prior = done
            let target = try StoredPath.relative(file.name, in: staging)
            let targetDirectory = target.deletingLastPathComponent()
            if job.component == .sam21Tiny {
                try fm.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
                _ = try StoredPath.relative(file.name, in: staging)
            }
            let alreadyVerified = (file.sha256 != nil || file.gitSHA1 != nil) && ((try? Self.verify([file], at: staging)) != nil)
            if !alreadyVerified {
                // verify() below hashes the file against the pinned manifest, so no receipt
                // (a second full hash) and no transfer bookkeeping is kept inside the model.
                _ = try await ResumableDownloader.downloadSingleFile(repoId: job.component.repo, revision: revision,
                filePath: file.path, expectedSize: file.size, destDir: targetDirectory, token: token,
                requireExistingDirectory: true, retainTransferState: false) { fraction, message in
                    progress((Double(prior) + fraction * Double(file.size)) / Double(max(1, total)), message)
                }
            }
            progress(Double(prior + file.size) / Double(max(1, total)), L10n.tr("Verifying file integrity…"))
            do { try Self.verify([file], at: staging) }
            catch ModelSetupError.checksum {
                // Only a file in a job directory this library made is removed, never an
                // imported source or another library's staging that shares the job marker.
                guard let directory = try openFolder(staging),
                      try checkInstallOwner(directory, job: job) || privateDestination else { throw ModelSetupError.occupied }
                try? fm.removeItem(at: target)
                throw ModelSetupError.checksum(file.name)
            }
            done += file.size
        }
        try Task.checkCancellation()
        guard try job.destination.resolve() == root else { throw ModelSetupError.destination }
        _ = try ExternalModelValidation.manifest(at: staging, component: job.component)
        guard ModelImportService.identify(staging) == job.component else { throw ExternalModelError.changed }
        if job.component == .sam21Tiny { try ModelSegmentationCatalog.installNotices(at: staging) }
        try Self.createChildFolder(final.deletingLastPathComponent())
        try fm.moveItem(at: staging, to: final)
        guard let directory = try openFolder(final), let lockedDirectory,
              ModelFileTree.Identity(directory.info) == ModelFileTree.Identity(lockedDirectory.info) else {
            throw ModelSetupError.occupied
        }
        let result = try register(job, at: final, directory: directory, owned: owned)
        progress(1, L10n.tr("Ready"))
        return result
    }

    /// The app's own Models folder, opened without following links in the given path.
    private static func isPrivate(_ destination: ModelFileTree.Directory, modelsRoot: URL) -> Bool {
        guard let root = try? ModelFileTree.Directory(path: modelsRoot) else { return false }
        return root.info.st_dev == destination.info.st_dev
            && ModelFileTree.Identity(root.info) == ModelFileTree.Identity(destination.info)
    }

    private static func lockInstallDirectory(_ directory: ModelFileTree.Directory) throws {
        do { try directory.lockForDownload() }
        catch let error as POSIXError where ModelFileTree.unsupportedLockErrors.contains(error.code.rawValue) {
            // Some shares cannot lock a directory. Preserve install support;
            // destructive operations on those shares still require the lock.
        }
    }

    /// True when this library's marker proves that it created the folder.
    private func checkInstallOwner(_ directory: ModelFileTree.Directory, job: ModelDownloadJob) throws -> Bool {
        try Self.checkOwner(directory, job: job)
        guard let marker = try directory.statEntry(Self.libraryMarker) else { return false }
        guard try Self.readLibraryBinding(directory, entry: ModelFileTree.Entry(marker)) == stateStore.libraryBinding() else {
            throw ModelSetupError.occupied
        }
        return true
    }

    /// Read-only run of the same proof, before the confirmation: no plan is saved and
    /// nothing is removed. Folders listed here would be kept; none means deletion.
    /// `checkIncomplete`: the check stopped on a file system error, so files may remain
    /// even where none could be listed.
    func discardPreview(_ id: UUID, lease: AppOperationGate.Lease)
        throws -> (keptFolders: [URL], keptBytes: Int64, checkIncomplete: Bool) {
        let result = try runDiscard(id, lease: lease, allowDeletion: true, dryRun: true)
        return (result.keptFolders, result.keptBytes, result.checkIncomplete)
    }

    /// `allowDeletion` is false after the user confirmed the keep-files wording;
    /// the job then leaves the list even if the proof would now allow deletion.
    func discard(_ id: UUID, lease: AppOperationGate.Lease, allowDeletion: Bool = true)
        throws -> (state: ModelSetupStateStore.State, keptFolders: [URL], checkIncomplete: Bool) {
        let result = try runDiscard(id, lease: lease, allowDeletion: allowDeletion, dryRun: false)
        return (result.state, result.keptFolders, result.checkIncomplete)
    }

    private func runDiscard(_ id: UUID, lease: AppOperationGate.Lease, allowDeletion: Bool, dryRun: Bool)
        throws -> (state: ModelSetupStateStore.State, keptFolders: [URL], keptBytes: Int64, checkIncomplete: Bool) {
        var checkIncomplete = false
        let (state, keptFolders) = try stateStore.discardJob(id, lease: lease, dryRun: dryRun) { job, binding, save in
            let root = try job.destination.resolve()
            let scope = root.startAccessingSecurityScopedResource()
            defer { if scope { root.stopAccessingSecurityScopedResource() } }
            let candidates = [(".typhoon-downloads", job.id.uuidString), ("Typhoon Models", job.folderName)]
            let urls = candidates.map { root.appendingPathComponent($0.0).appendingPathComponent($0.1) }
            // Keeping touches no file: the job only leaves the journal. A folder is listed
            // unless lstat proves it absent, so an unreadable one is still reported.
            func keep() -> [URL] {
                urls.filter { url in
                    var info = stat()
                    return lstat(url.path, &info) == 0 || errno != ENOENT
                }
            }
            let volume: String
            do {
                guard let expected = job.destination.volumeID else { throw ModelSetupError.destination }
                volume = try ExternalModelStore.deletionVolume(at: root, expected: expected)
            } catch { throw ModelSetupError.destination }
            // A library reached through a link cannot prove which library made these folders.
            guard let binding else { return keep() }
            var unlinking = false
            do {
                let destination = try ModelFileTree.Directory(path: root)
                // A bookmark can follow a move on the same volume. A substituted
                // symlink at the old path must never redirect a discard.
                if root.path != job.destination.url.path {
                    do { _ = try ModelFileTree.Directory(path: job.destination.url) }
                    catch let error as POSIXError where error.code == .ENOENT { }
                }
                let old = job.pendingDiscard
                if let old, old.volume != volume { throw ModelSetupError.occupied }
                let sameLibrary = old.map { $0.library == binding.identity && $0.libraryVolume == binding.volume } ?? true
                let isPrivate = binding.volume == volume && Self.isPrivate(destination, modelsRoot: sources.modelsRoot)
                return try sources.withUnregisteredModelFolders(urls, lease: lease) {
                    var canDelete = sameLibrary
                    let folders = try candidates.map { parentName, name in
                        let parent = try destination.child(parentName)
                        let directory = try parent?.child(name)
                        if let directory {
                            do { try lockFolder(directory) }
                            catch let error as POSIXError where ModelFileTree.unsupportedLockErrors.contains(error.code.rawValue) {
                                // Without a lock, another library's install could be writing here.
                                canDelete = false
                            }
                        }
                        return (parent, directory, name)
                    }
                    let snapshots = try folders.enumerated().map { offset, item -> ModelFileTree.Snapshot? in
                        guard let directory = item.1 else { return nil }
                        let tree = try directory.snapshot()
                        // An older build may have resumed the job after this plan was
                        // saved. A plan that no longer matches proves nothing.
                        if let old, sameLibrary {
                            guard let approved = old.trees[offset], tree.isRemainder(of: approved) else {
                                throw ModelSetupError.occupied
                            }
                        }
                        if old == nil || !tree.entries.isEmpty {
                            try Self.checkOwner(directory, job: job, matching: tree.entries[Self.ownerMarker])
                        }
                        let markerBinding = tree.entries[Self.libraryMarker].flatMap { Self.readLibraryBinding(directory, entry: $0) }
                        // Both markers trail the payload. The saved inventory can
                        // prove a retry after either marker has already been unlinked.
                        let removedLibraryMarker = old?.trees[offset]?.entries[Self.libraryMarker]?.kind == S_IFREG
                            && tree.entries.keys.allSatisfy { $0 == Self.ownerMarker }
                        if !isPrivate, markerBinding != binding, !removedLibraryMarker {
                            canDelete = false
                        } else if old == nil, canDelete {
                            try Self.checkDownloadContents(tree, in: directory, job: job, hasLibraryMarker: markerBinding != nil)
                        }
                        return tree
                    }
                    if !canDelete || !allowDeletion { return keep() }
                    if dryRun { return [] }
                    if old == nil, snapshots.contains(where: { $0 != nil }) {
                        try save(.init(library: binding.identity, libraryVolume: binding.volume, volume: volume, trees: snapshots))
                    }
                    let linkedRoot = try ModelFileTree.Directory(path: root)
                    guard linkedRoot.info.st_dev == destination.info.st_dev,
                          ModelFileTree.Identity(linkedRoot.info) == ModelFileTree.Identity(destination.info),
                          (try? ExternalModelStore.deletionVolume(at: root, expected: volume)) == volume else {
                        throw ModelSetupError.destination
                    }
                    unlinking = true
                    for (offset, folder) in folders.enumerated() {
                        let (parent, directory, name) = folder
                        if let parent, let directory, let approved = snapshots[offset] {
                            guard try directory.snapshot().isRemainder(of: approved),
                                  let linkedParent = try destination.child(candidates[offset].0),
                                  ModelFileTree.Identity(linkedParent.info) == ModelFileTree.Identity(parent.info) else {
                                throw ModelSetupError.occupied
                            }
                            try directory.removeContents(approved, markersLast: [Self.libraryMarker, Self.ownerMarker])
                            try parent.remove(name, matching: approved.root)
                        }
                        // Also flush a root removal that may have preceded a crash.
                        try parent?.synchronize()
                    }
                    return []
                }
            } catch where !unlinking && Self.provesNothing(error) {
                // An incomplete proof never leaves the job stuck in the list.
                // A disk error, or a refused proof that then finds no folder at all (a disk
                // that vanished mid-check), never reads as "Download discarded.".
                let kept = keep()
                if error is POSIXError || kept.isEmpty { checkIncomplete = true }
                return kept
            }
        }
        // Sizes are only for the message, read without following links.
        let keptBytes = keptFolders.reduce(Int64(0)) { total, url in
            let sum = total.addingReportingOverflow((try? ModelFileTree.Directory(path: url).snapshot().bytes) ?? 0)
            return sum.overflow ? Int64.max : sum.partialValue
        }
        return (state, keptFolders, keptBytes, checkIncomplete)
    }

    /// Failures that only mean the folders cannot be proven to be this download's.
    /// Busy locks, an unreadable registry or journal and an unavailable disk stay errors.
    private static func provesNothing(_ error: Error) -> Bool {
        switch error {
        case ModelSetupError.occupied, ExternalModelError.deletionProof, ExternalModelError.unknownFile: return true
        case is POSIXError: return true
        default: return false
        }
    }

    /// The job marker owns its transfer directory. Foreign additions still
    /// require preservation, including names the downloader would never write.
    private static func checkDownloadContents(_ tree: ModelFileTree.Snapshot, in directory: ModelFileTree.Directory,
                                              job: ModelDownloadJob, hasLibraryMarker: Bool) throws {
        let payloads = Set(job.files.map(\.name))
        var files: Set<String> = [Self.ownerMarker, ".write-probe"]
        if hasLibraryMarker { files.insert(Self.libraryMarker) }
        var transfers = Set<String>()
        for file in job.files {
            files.insert(file.name)
            guard let revision = job.revision else { continue }
            let parts = file.name.split(separator: "/")
            let prefix = parts.dropLast().joined(separator: "/") + (parts.count == 1 ? "" : "/")
            let base = String(parts.last ?? "")
            let identity = ResumableDownloader.DownloadIdentity(repo: job.component.repo, revision: revision,
                                                                path: file.path, size: file.size)
            let transfer = prefix + ".transfers/" + identity.key
            transfers.insert(transfer)
            files.insert(prefix + ".download-" + base + ".lock")
            for name in ["source.json", base, base + ".part", base + ".part.chunks", base + ".part.meta"] {
                files.insert(transfer + "/" + name)
            }
        }
        if job.component == .sam21Tiny, payloads.isSubset(of: ModelSegmentationCatalog.paths) {
            files.formUnion(["README.md", "LICENSE", "SAM-NOTICE.txt"])
        }
        let directories = Set(files.flatMap { path -> [String] in
            let parts = path.split(separator: "/")
            return (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
        })
        let approved = Set(tree.entries.compactMap { path, entry -> String? in
            if entry.kind == S_IFDIR, directories.contains(path) { return path }
            if entry.kind == S_IFREG, files.contains(path) { return path }
            let prefix = "previous-"
            if entry.kind == S_IFREG, let slash = path.lastIndex(of: "/"), transfers.contains(String(path[..<slash])) {
                let name = path[path.index(after: slash)...]
                if name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil { return path }
            }
            return nil
        })
        guard tree.entries.allSatisfy({ path, entry in
            approved.contains(path) || entry.isFinderMetadata(at: path, alongside: approved)
        }) else {
            throw ModelSetupError.occupied
        }
        try directory.requireFinderSignatures(tree.entries.keys.filter { !approved.contains($0) }, in: tree)
    }

    private func register(_ job: ModelDownloadJob, at url: URL, directory: ModelFileTree.Directory,
                          owned: Bool) throws -> ExternalModelStore.Record {
        try sources.registerArtifact(job.component, source: url, owned: owned, origin: job.component.repo,
                                     revision: job.revision, verifiedSHA256: Dictionary(uniqueKeysWithValues:
                                        job.files.compactMap { file in file.sha256.map { (file.name, $0) } }),
                                     captureOwnedContents: owned, ownedDirectory: directory)
    }

    static func createChildFolder(_ url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
    }

    static func checkOwner(_ folder: URL, under root: URL, job: ModelDownloadJob) throws {
        let destination = try ModelFileTree.Directory(opening: root)
        guard let directory = try destination.child(folder.deletingLastPathComponent().lastPathComponent)?.child(folder.lastPathComponent) else {
            throw ModelSetupError.occupied
        }
        try checkOwner(directory, job: job)
    }

    private static func checkOwner(_ directory: ModelFileTree.Directory, job: ModelDownloadJob,
                                   matching expected: ModelFileTree.Entry? = nil) throws {
        guard (try? directory.readFile(Self.ownerMarker, limit: 36, matching: expected)) == Data(job.id.uuidString.utf8) else {
            throw ModelSetupError.occupied
        }
    }

    private static func readLibraryBinding(_ directory: ModelFileTree.Directory, entry: ModelFileTree.Entry)
        -> ModelSetupStateStore.LibraryBinding? {
        (try? directory.readFile(Self.libraryMarker, limit: 4096, matching: entry))
            .flatMap { try? JSONDecoder().decode(ModelSetupStateStore.LibraryBinding.self, from: $0) }
    }

    static func verify(_ files: [ModelDownloadFile], at directory: URL) throws {
        for file in files {
            try Task.checkCancellation()
            do {
                let url = try StoredPath.relative(file.name, in: directory)
                guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == file.size else {
                    throw ModelSetupError.checksum(file.name)
                }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var sha256 = SHA256()
                var git = Insecure.SHA1()
                git.update(data: Data("blob \(file.size)\0".utf8))
                while let data = try autoreleasepool(invoking: { try handle.read(upToCount: 8 * 1024 * 1024) }), !data.isEmpty {
                    try Task.checkCancellation()
                    if file.sha256 != nil { sha256.update(data: data) } else { git.update(data: data) }
                }
                let actual = file.sha256 != nil ? sha256.finalize().map { String(format: "%02x", $0) }.joined()
                                                : git.finalize().map { String(format: "%02x", $0) }.joined()
                guard actual == (file.sha256 ?? file.gitSHA1) else { throw ModelSetupError.checksum(file.name) }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                // An ordinary missing file in our marked install is repairable on Resume.
                // Permission, volume and cancellation failures retain their own errors.
                throw ModelSetupError.checksum(file.name)
            }
        }
    }

    private static func allocatedBytes(at url: URL) -> Int64 {
        guard let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileAllocatedSizeKey]) else { return 0 }
        return entries.compactMap { $0 as? URL }.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize) ?? 0) }
    }
    private static func validHash(_ hash: String?, count: Int) -> Bool { hash?.count == count && hash?.allSatisfy(\.isHexDigit) == true }
    private static func wanted(_ name: String) -> Bool {
        name.hasSuffix(".safetensors") || name.hasSuffix(".json") || name.hasSuffix(".jinja")
            || ["tokenizer.model", "merges.txt", "vocab.txt", "LICENSE", "LICENSE.md", "README.md"].contains(name)
    }
    private func json(url: URL, token: String?) async throws -> (Any, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let token, !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let session = URLSession(configuration: .ephemeral, delegate: AuthRedirectStripper(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw ResumableDownloadError.http((response as? HTTPURLResponse)?.statusCode ?? 0, url.path)
        }
        return (try JSONSerialization.jsonObject(with: data), response)
    }
}
