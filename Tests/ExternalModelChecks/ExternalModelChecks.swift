import Foundation
import Darwin
import CryptoKit
#if ENGINE_CHECKS
import Flux2Core
import FluxTextEncoders
#endif

// Explicit test roots: no production AppPaths/UserDefaults/Keychain/App startup is linked.
enum AppPaths {
    static var models: URL { URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath().appendingPathComponent("models") }
}
extension Bundle { static var module: Bundle { .main } }
extension ExternalModelStore {
    static let shared = ExternalModelStore(modelsRoot: AppPaths.models,
        index: AppPaths.models.deletingLastPathComponent().appendingPathComponent("connections.json"),
        forbiddenRoots: [AppPaths.models])
}

@main struct ExternalModelChecks {
    static func require(_ test: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !test() { throw NSError(domain: "ExternalModelChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func fails<E: Error & Equatable>(_ action: () throws -> Void, with expected: E, _ message: String) throws {
        do { try action() }
        catch let error as E where error == expected { return }
        catch { throw NSError(domain: "ExternalModelChecks", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "\(message): \(error)"]) }
        try require(false, message)
    }
    static func weights(_ url: URL, elements: Int = 4) throws {
        let header = try JSONSerialization.data(withJSONObject: ["weight": ["dtype": "F32", "shape": [elements], "data_offsets": [0, elements * 4]]], options: .sortedKeys)
        var count = UInt64(header.count).littleEndian
        var data = withUnsafeBytes(of: &count) { Data($0) }
        data.append(header)
        data.append(Data(repeating: 0, count: elements * 4))
        try data.write(to: url)
    }
    /// The start of an AppleDouble file as Finder writes it: magic, version 2, filler.
    static let appleDouble = Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]) + Data(repeating: 0, count: 18)
    /// The start of a .DS_Store as Finder writes it: 00 00 00 01 "Bud1".
    static let dsStore = Data([0x00, 0x00, 0x00, 0x01, 0x42, 0x75, 0x64, 0x31]) + Data(repeating: 0, count: 24)
    static func fixture(_ url: URL) throws {
        try ModelTensorFixtures.write(at: url, component: .vae)
    }

    static func ownedDeletionChecks(_ root: URL) throws {
        let fm = FileManager.default
        let library = root.appendingPathComponent("owned-deletion")
        let models = library.appendingPathComponent("Models")
        let index = library.appendingPathComponent("external-models.json")
        let destination = root.appendingPathComponent("owned-destination")
        let original = root.appendingPathComponent("owned-original")
        try fm.createDirectory(at: models, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try fixture(original)
        let payload = original.appendingPathComponent("config.json")
        let originalBytes = try Data(contentsOf: payload)
        let found = FoundComponent(component: .vae, sourceURL: original, sizeBytes: 0)
        let location = try ModelStorageLocation(url: destination)
        let store = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [])
        let copied = try ModelImportService.copyArtifact(found, destination: location, store: store)
        let libraryDirectory = try ModelFileTree.Directory(path: library)
        try require(try libraryDirectory.readFile(index.lastPathComponent, limit: 64 * 1024 * 1024) == Data(contentsOf: index),
                    "no-follow registry read differs from regular read")
        try require(copied.ownedContents != nil, "copied artifact did not capture owned contents")

        func delete(_ id: String, from registry: ExternalModelStore = store, job: ModelDownloadJob? = nil) throws {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            try registry.deleteOwnedArtifact(id, lease: lease, completedJob: job)
        }
        func expectPreserved<E: Error & Equatable>(_ record: ExternalModelStore.Record, _ expected: E, _ description: String) throws {
            try fails({ try delete(record.id) }, with: expected, description)
            try require(fm.fileExists(atPath: record.source.path), description + " removed source")
        }
        let active = try AppOperationGate.shared.beginOperation()
        try fails({ try delete(copied.id) }, with: AppOperationGate.AdmissionError.busy, "exclusive deletion admitted while an operation was active")
        try fails({ try store.deleteOwnedArtifact(copied.id, lease: active) }, with: AppOperationGate.AdmissionError.busy, "shared lease authorized deletion")
        active.finish()
        let shutdown = AppOperationGate()
        shutdown.beginShutdown()
        try fails({ _ = try shutdown.beginMaintenance() }, with: AppOperationGate.AdmissionError.busy, "shutdown admitted a deletion")

        let connected = try store.registerArtifact(.vae, source: original)
        try expectPreserved(connected, ExternalModelError.deletionProof, "connection-only source deleted")
        try store.forgetArtifact(connected.id)
        let ownedFile = copied.source.appendingPathComponent("config.json")
        let unexpected = copied.source.appendingPathComponent("personal.txt")
        try Data("personal".utf8).write(to: unexpected)
        try expectPreserved(copied, ExternalModelError.unknownFile("personal.txt"), "new file inside owned folder was removed")
        try require(try Data(contentsOf: unexpected) == Data("personal".utf8), "unknown payload changed")
        try fm.removeItem(at: unexpected)

        let legacy = models.appendingPathComponent(ImportableComponent.qwen4B.relPath)
        try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: legacy, withDestinationURL: copied.source)
        try expectPreserved(copied, ExternalModelError.deletionProof, "legacy link shared the owned folder")
        try fm.removeItem(at: legacy)

        let other = library.appendingPathComponent("other-model")
        try fixture(other)
        let blob = other.appendingPathComponent("config.json")
        try fm.removeItem(at: blob)
        try fm.createSymbolicLink(at: blob, withDestinationURL: ownedFile)
        let borrower = try store.registerArtifact(.vae, source: other)
        try expectPreserved(copied, ExternalModelError.deletionProof, "protected path of a different source was deleted")
        try store.forgetArtifact(borrower.id)

        let raw = try Data(contentsOf: index)
        let duplicate = Data(("{\"version\":2," + String(decoding: raw, as: UTF8.self).dropFirst()).utf8)
        for broken in [Data(), Data("{".utf8), Data("{\"version\":99,\"records\":[]}".utf8), duplicate] {
            try broken.write(to: index)
            try expectPreserved(copied, ExternalModelError.registry, "damaged or future registry authorized deletion")
        }
        try fm.removeItem(at: index)
        try expectPreserved(copied, ExternalModelError.registry, "missing registry authorized deletion")
        try raw.write(to: index)
        struct CatalogFixture: Codable { var version = 2; var records: [ExternalModelStore.Record] }
        var altered = try JSONDecoder().decode(CatalogFixture.self, from: raw)
        let position = altered.records.firstIndex { $0.id == copied.id }!
        altered.records[position].volumeID = UUID().uuidString
        try JSONEncoder().encode(altered).write(to: index)
        try expectPreserved(copied, ExternalModelError.unavailable, "wrong volume authorized deletion")
        try raw.write(to: index)

        let contents = copied.source.deletingLastPathComponent()
        let displaced = destination.appendingPathComponent("displaced")
        try fm.moveItem(at: contents, to: displaced)
        try fm.createSymbolicLink(at: contents, withDestinationURL: displaced)
        try expectPreserved(copied, ExternalModelError.linkedPath, "symlinked parent authorized deletion")
        try fm.removeItem(at: contents)
        // A folder replaced by a file is refused, and not called a link.
        try Data("not a folder".utf8).write(to: contents)
        try fails({ try delete(copied.id) }, with: POSIXError(.ENOTDIR), "a parent replaced by a file authorized deletion")
        try require(fm.fileExists(atPath: displaced.appendingPathComponent(copied.source.lastPathComponent).path),
                    "a refused deletion changed the moved model")
        try fm.removeItem(at: contents)
        try fm.moveItem(at: displaced, to: contents)
        try fm.moveItem(at: copied.source, to: displaced)
        try fm.createSymbolicLink(at: copied.source, withDestinationURL: displaced)
        try expectPreserved(copied, ExternalModelError.linkedPath, "symlinked item authorized deletion")
        try fm.removeItem(at: copied.source)
        try fm.moveItem(at: displaced, to: copied.source)
        try fm.createSymbolicLink(at: unexpected, withDestinationURL: payload)
        try expectPreserved(copied, ExternalModelError.deletionProof, "symlink inside owned folder authorized deletion")
        try fm.removeItem(at: unexpected)

        let finder = copied.source.appendingPathComponent(".DS_Store")
        let unrelated = copied.source.appendingPathComponent("._unrelated")
        try Data([1]).write(to: unrelated)
        try fails({ try delete(copied.id) }, with: ExternalModelError.unknownFile("._unrelated"), "unrelated AppleDouble sidecar authorized deletion")
        try fm.removeItem(at: unrelated)
        try fm.createSymbolicLink(at: finder, withDestinationURL: payload)
        try fails({ try delete(copied.id) }, with: ExternalModelError.deletionProof, "symlinked Finder metadata authorized deletion")
        try fm.removeItem(at: finder)
        try fm.linkItem(at: payload, to: finder)
        try fails({ try delete(copied.id) }, with: ExternalModelError.deletionProof, "hard-linked Finder metadata authorized deletion")
        try fm.removeItem(at: finder)
        try fm.createDirectory(at: finder, withIntermediateDirectories: false)
        try fails({ try delete(copied.id) }, with: ExternalModelError.unknownFile(".DS_Store"), "directory named like Finder metadata authorized deletion")
        try fm.removeItem(at: finder)
        // Finder metadata is recognized by its signature, not by its name or size.
        let sidecar = copied.source.appendingPathComponent("._config.json")
        try Data("my notes".utf8).write(to: sidecar)
        try fails({ try delete(copied.id) }, with: ExternalModelError.unknownFile("._config.json"), "a non-AppleDouble \"._\" file authorized deletion")
        try require(fm.fileExists(atPath: sidecar.path), "a refused sidecar was removed")
        try fm.removeItem(at: sidecar)
        try Data("my notes".utf8).write(to: finder)
        try fails({ try delete(copied.id) }, with: ExternalModelError.unknownFile(".DS_Store"), "a .DS_Store without the Bud1 signature authorized deletion")
        try require(fm.fileExists(atPath: finder.path), "a refused .DS_Store was removed")
        try dsStore.write(to: finder)
        // A large genuine AppleDouble file (big extended attributes) is still Finder metadata.
        try (appleDouble + Data(repeating: 1, count: 2 * 1024 * 1024)).write(to: sidecar)
        try appleDouble.write(to: copied.source.appendingPathComponent("._diffusion_pytorch_model.safetensors"))

        // The first unlink happens only after a durable pending record. Inject a
        // failure there and reopen the registry using the startup recovery entry point.
        let interrupted = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
            writeCheckpoint: { point in if point == "after-delete-entry" { throw CancellationError() } })
        do {
            try delete(copied.id, from: interrupted)
            try require(false, "deletion checkpoint did not interrupt")
        } catch is CancellationError { }
        try require(try store.artifacts().first(where: { $0.id == copied.id })?.pendingDeletion != nil,
                    "partly deleted model lost its record")
        try fails({ _ = try store.resolveArtifact(copied.id) }, with: ExternalModelError.deletionPending, "partly deleted artifact resolved")
        try Data("new".utf8).write(to: unexpected)
        store.recoverPendingDeletions()
        try require(try Data(contentsOf: unexpected) == Data("new".utf8), "recovery deleted an added file")
        try fm.removeItem(at: unexpected)
        let mirror = library.appendingPathComponent("duplicate-library")
        try fm.createDirectory(at: mirror, withIntermediateDirectories: true)
        let copiedIndex = mirror.appendingPathComponent(index.lastPathComponent)
        try fm.copyItem(at: index, to: copiedIndex)
        ExternalModelStore(modelsRoot: models, index: copiedIndex, forbiddenRoots: []).recoverPendingDeletions()
        try require(fm.fileExists(atPath: copied.source.path), "copied registry authorized pending deletion")
        store.recoverPendingDeletions()
        try require(!fm.fileExists(atPath: copied.source.path), "confirmed deletion did not finish at launch")
        try require(try !store.artifacts().contains(where: { $0.id == copied.id }), "removed copy still listed")
        try require(try Data(contentsOf: payload) == originalBytes, "app copy deletion changed original")

        let canonical = models.appendingPathComponent(ImportableComponent.vae.relPath)
        try fixture(canonical)
        try store.adoptManagedFolders()
        let adopted = try store.artifacts().first(where: { $0.source.path == canonical.path }).unwrap("canonical model not adopted")
        let canonicalParent = canonical.deletingLastPathComponent()
        if geteuid() != 0 {
            guard chmod(canonicalParent.path, 0o500) == 0 else { throw ModelFileTree.posix() }
            defer { _ = chmod(canonicalParent.path, 0o700) }
            do {
                try delete(adopted.id)
                try require(false, "nonwritable parent did not stop removal")
            } catch let error as POSIXError where error.code == .EACCES { }
            try require(try store.artifacts().first?.pendingDeletion == nil, "preflight persisted a deletion plan")
        }
        let firstName = try ModelFileTree.Directory(path: canonical).names().first.unwrap("fixture has no first entry")
        let firstEntry = canonical.appendingPathComponent(firstName)
        do {
            guard chflags(firstEntry.path, UInt32(UF_IMMUTABLE)) == 0 else { throw ModelFileTree.posix() }
            defer { _ = chflags(firstEntry.path, 0) }
            let intact = try ModelFileTree.Directory(path: canonical).snapshot()
            do {
                try delete(adopted.id)
                try require(false, "the first unlink should have failed")
            } catch let error as POSIXError where error.code == .EPERM { }
            try require(try store.artifacts().first?.pendingDeletion == nil, "first unlink failure left the model pending")
            try require(try ModelFileTree.Directory(path: canonical).snapshot() == intact, "first unlink failure changed files")
            try require(try store.resolveArtifact(adopted.id).path == canonical.path, "intact model became unusable")
        }
        var modified = ModelTensorFixtures.config(for: .vae)
        modified["changed"] = true
        try JSONSerialization.data(withJSONObject: modified).write(to: canonical.appendingPathComponent("config.json"))
        try expectPreserved(adopted, ExternalModelError.changed, "changed model manifest authorized deletion")
        try originalBytes.write(to: canonical.appendingPathComponent("config.json"))
        let afterUnlink = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
            writeCheckpoint: { point in if point == "after-delete-directory" { throw CancellationError() } })
        do {
            try delete(adopted.id, from: afterUnlink)
            try require(false, "directory-removal checkpoint did not interrupt")
        } catch is CancellationError { }
        try require(!fm.fileExists(atPath: canonical.path), "canonical path survived deletion")
        store.recoverPendingDeletions()
        try require(try store.artifacts().isEmpty, "record survived recovery after final directory unlink")

        let relocated = try ModelImportService.copyArtifact(found, destination: location, store: store)
        let userCopy = destination.appendingPathComponent("Typhoon Models/vae-" + UUID().uuidString)
        try fm.copyItem(at: relocated.source, to: userCopy)
        try store.relocateArtifact(relocated.id, to: userCopy)
        try require(try store.artifacts().first?.owned != true, "Locate transferred deletion ownership to a different folder")
        let located = try store.artifacts().first.unwrap("Locate removed the connection")
        try expectPreserved(located, ExternalModelError.deletionProof, "Locate copy was deleted")
        try store.forgetArtifact(located.id)

        let revision = String(repeating: "a", count: 40)
        let extra = Data("fixture license".utf8)
        let hash = SHA256.hash(data: extra).map { String(format: "%02x", $0) }.joined()
        let download = ModelDownloadFile(path: "LICENSE", size: Int64(extra.count), sha256: hash, gitSHA1: nil)
        // Pinned extras of a completed download remain provable inside the private Models folder.
        var job = ModelDownloadJob(id: UUID(), component: .vae, destination: try ModelStorageLocation(url: models),
                                   revision: revision, files: [download], state: .complete, progress: 1)
        let completed = models.appendingPathComponent("Typhoon Models/" + job.folderName)
        try fixture(completed)
        try Data(job.id.uuidString.utf8).write(to: completed.appendingPathComponent(".typhoon-owner"))
        let license = completed.appendingPathComponent(download.name)
        try extra.write(to: license)
        let registered = try store.registerArtifact(.vae, source: completed, owned: true, revision: revision)
        job.artifactID = registered.id
        try fails({ try delete(registered.id) }, with: ExternalModelError.unknownFile(".typhoon-owner"), "legacy extras were allowed without the completed job")
        try Data(repeating: 1, count: extra.count).write(to: license)
        try fails({ try delete(registered.id, job: job) }, with: ExternalModelError.deletionProof, "unverified completed-job extras were deleted")
        try extra.write(to: license)
        // Only the job for exactly this artifact and volume, with its own marker, proves the extras.
        var otherVolume = job
        otherVolume.destination.volumeID = UUID().uuidString
        try fails({ try delete(registered.id, job: otherVolume) }, with: ExternalModelError.unknownFile(".typhoon-owner"),
                  "a job for another volume proved the extras")
        var otherArtifact = job
        otherArtifact.artifactID = UUID().uuidString
        try fails({ try delete(registered.id, job: otherArtifact) }, with: ExternalModelError.unknownFile(".typhoon-owner"),
                  "another artifact's job proved the extras")
        let ownerMarker = completed.appendingPathComponent(".typhoon-owner")
        try Data(UUID().uuidString.utf8).write(to: ownerMarker)
        try fails({ try delete(registered.id, job: job) }, with: ExternalModelError.deletionProof, "another job's marker proved the extras")
        try Data(job.id.uuidString.utf8).write(to: ownerMarker)
        try require(fm.fileExists(atPath: license.path), "a refused job proof removed an extra")
        try appleDouble.write(to: completed.appendingPathComponent("._LICENSE"))
        try delete(registered.id, job: job)
        try require(!fm.fileExists(atPath: completed.path), "completed job did not prove its pinned extra")

        let boundary = root.appendingPathComponent("foreign-root")
        try fixture(boundary)
        let foreign = try store.registerArtifact(.vae, source: boundary, owned: true)
        try expectPreserved(foreign, ExternalModelError.deletionProof, "owned flag authorized an arbitrary destination root")
        try legacyOwnershipChecks(root, store: store, models: models, location: location, download: download, extra: extra,
                                  delete: { id, job in try delete(id, job: job) })

        print("PASS: owned deletion lock, manifest, volume, dependencies, no-follow paths, durable partial recovery, copied index refusal and originals")
    }

    /// A Verify or Locate hashes without the store lock. A fixture-controlled hash parks in
    /// that phase while other threads use the store; each must finish in bounded time.
    final class HashGate: @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
    }
    final class Outcome: @unchecked Sendable {
        var result: Result<Void, Error>?
        let done = DispatchSemaphore(value: 0)
    }
    static func background(_ body: @escaping @Sendable () throws -> Void) -> Outcome {
        let outcome = Outcome()
        Thread.detachNewThread { outcome.result = Result { try body() }; outcome.done.signal() }
        return outcome
    }
    static func finish(_ outcome: Outcome, within seconds: Double, _ what: String) throws -> Result<Void, Error> {
        guard outcome.done.wait(timeout: .now() + seconds) == .success, let result = outcome.result else {
            throw NSError(domain: "ExternalModelChecks", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "\(what) waited for the hash instead of finishing at once"])
        }
        return result
    }
    static func waitFor(_ semaphore: DispatchSemaphore, seconds: Double) -> Bool {
        semaphore.wait(timeout: .now() + seconds) == .success
    }
    static func bounded(_ what: String, _ body: @escaping @Sendable () throws -> Void) throws -> Result<Void, Error> {
        try finish(background(body), within: 5, what)
    }
    static func failure<E: Error & Equatable>(_ result: Result<Void, Error>, is expected: E) -> Bool {
        if case .failure(let error) = result, let typed = error as? E { return typed == expected }
        return false
    }

    static func storeLockChecks(_ root: URL) async throws {
        let fm = FileManager.default
        let library = root.appendingPathComponent("store-lock")
        let models = library.appendingPathComponent("Models")
        let index = library.appendingPathComponent("external-models.json")
        let destination = root.appendingPathComponent("store-lock-destination")
        try fm.createDirectory(at: models, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let gate = HashGate()
        let store = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [], hashSource: { url, component, catalog in
            gate.entered.signal()
            gate.release.wait()
            return try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
        })
        func source(_ name: String) throws -> URL {
            let url = root.appendingPathComponent("store-lock-sources/" + name)
            try fixture(url)
            return url
        }
        func record(_ id: String) throws -> ExternalModelStore.Record? { try store.artifacts().first { $0.id == id } }
        // Starts a Verify and waits until it is in the hashing phase.
        func startVerify(_ id: String) throws -> Outcome {
            let outcome = background { _ = try store.verifyArtifact(id, catalog: []) }
            guard gate.entered.wait(timeout: .now() + 10) == .success else {
                throw NSError(domain: "ExternalModelChecks", code: 3, userInfo: [NSLocalizedDescriptionKey: "Verify did not reach hashing"])
            }
            return outcome
        }
        func endVerify(_ outcome: Outcome) throws -> Result<Void, Error> {
            gate.release.signal()
            return try finish(outcome, within: 30, "Verify")
        }

        let first = try store.registerArtifact(.vae, source: try source("first"))
        let second = try store.registerArtifact(.vae, source: try source("second"))
        let owned = try ModelImportService.copyArtifact(FoundComponent(component: .vae, sourceURL: try source("copied"), sizeBytes: 0),
                                                       destination: try ModelStorageLocation(url: destination), store: store)

        // Other store calls, a different artifact's deletion and a download into the same slot
        // finish while the hash runs; selection may change and the result still commits.
        var verifying = try startVerify(first.id)
        try require(try bounded("resolve") { _ = try store.resolveArtifact(second.id) }.get() == (), "resolve failed")
        try bounded("select") { try store.selectArtifact(second.id) }.get()
        let newcomer = try source("newcomer")
        try bounded("register") { _ = try store.registerArtifact(.vae, source: newcomer) }.get()
        try bounded("same-slot registration") {
            let again = try store.registerArtifact(.vae, source: first.source)
            guard again.id == first.id else { throw ExternalModelError.registry }
        }.get()
        let deletion = try bounded("delete another artifact") {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            try store.deleteOwnedArtifact(owned.id, lease: lease)
        }
        // Deletion, Discard and Remove all data need maintenance: refused at once while a hash is in flight.
        try require(failure(deletion, is: AppOperationGate.AdmissionError.busy) && fm.fileExists(atPath: owned.source.path),
                    "maintenance did not see the hash in flight: \(deletion)")
        // A second Verify or Locate of the same artifact is refused at once.
        try require(failure(try bounded("second verify") { _ = try store.verifyArtifact(first.id, catalog: []) }, is: StoredPath.Failure.busy),
                    "a second Verify of the same artifact was not refused")
        try require(failure(try bounded("locate") { try store.relocateArtifact(first.id, to: first.source) }, is: StoredPath.Failure.busy),
                    "a Locate during Verify of the same artifact was not refused")
        try endVerify(verifying).get()
        let verified = try record(first.id).unwrap("verified record missing")
        try require(verified.verifiedFiles != nil && verified.preferred == false,
                    "a Verify did not commit, or overwrote the selection made during the hash")

        // The connection removed during the hash: nothing is written back.
        let removed = try store.registerArtifact(.vae, source: try source("removed"))
        verifying = try startVerify(removed.id)
        try bounded("forget") { try store.forgetArtifact(removed.id) }.get()
        try require(failure(try endVerify(verifying), is: ExternalModelError.unavailable) && record(removed.id) == nil,
                    "a removed connection was written back by Verify")

        // A deletion plan or a different source saved meanwhile: the result is refused.
        struct CatalogFixture: Codable { var version = 2; var records: [ExternalModelStore.Record] }
        func edit(_ id: String, _ change: (inout ExternalModelStore.Record) -> Void) throws {
            var catalog = try JSONDecoder().decode(CatalogFixture.self, from: Data(contentsOf: index))
            let position = try catalog.records.firstIndex { $0.id == id }.unwrap("record missing")
            change(&catalog.records[position])
            try JSONEncoder().encode(catalog).write(to: index, options: .atomic)
        }
        // The folder moved; its bookmark finds it. A lookup during the hash saves the same
        // refresh, and the commit still succeeds onto the refreshed record.
        let wandering = try store.registerArtifact(.vae, source: try source("wandering"))
        let wandered = root.appendingPathComponent("store-lock-sources/wandered")
        try fm.moveItem(at: wandering.source, to: wandered)
        verifying = try startVerify(wandering.id)
        try bounded("refresh during the hash") { _ = try store.resolveArtifact(wandering.id) }.get()
        try endVerify(verifying).get()
        try require(try record(wandering.id)?.source.resolvingSymlinksInPath().path == wandered.resolvingSymlinksInPath().path
                    && record(wandering.id)?.verifiedFiles != nil, "a refresh saved during the hash made Verify fail")

        // Finder writing its metadata during the hash leaves a good model verified;
        // a shard added during the hash is refused.
        let browsed = try store.registerArtifact(.vae, source: try source("browsed"))
        verifying = try startVerify(browsed.id)
        let finderFile = browsed.source.appendingPathComponent(".DS_Store")
        try Data([1]).write(to: finderFile)
        try Data([1, 2]).write(to: finderFile)
        try Data([3]).write(to: browsed.source.appendingPathComponent("._config.json"))
        try endVerify(verifying).get()
        try require(try record(browsed.id)?.verifiedFiles != nil, "Finder metadata written during the hash failed Verify")
        let sharded = try store.registerArtifact(.vae, source: try source("sharded"))
        let shardingStore = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [], hashSource: { url, component, catalog in
            let result = try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
            // A shard appears after the files were hashed, before the commit.
            try Data([4]).write(to: url.appendingPathComponent("extra.safetensors"))
            return result
        })
        try require(failure(Result { _ = try shardingStore.verifyArtifact(sharded.id, catalog: []) }, is: ExternalModelError.changed)
                    && record(sharded.id)?.verifiedFiles == nil, "a shard added during the hash was not refused")

        // A field another writer stores during the hash survives the commit.
        let kept = try store.registerArtifact(.vae, source: try source("kept-field"))
        verifying = try startVerify(kept.id)
        try edit(kept.id) { $0.origin = "stored-during-hash" }
        try endVerify(verifying).get()
        try require(try record(kept.id)?.origin == "stored-during-hash" && record(kept.id)?.verifiedFiles != nil,
                    "Verify's commit overwrote a field stored during the hash")
        let pending = try store.registerArtifact(.vae, source: try source("pending"))
        verifying = try startVerify(pending.id)
        let plan = ExternalModelStore.DeletionPlan(library: ModelFileTree.Identity(try ModelFileTree.Directory(path: library).info),
            libraryVolume: try ExternalModelStore.deletionVolume(at: library), volume: try pending.volumeID.unwrap("no volume"),
            tree: try ModelFileTree.Directory(path: pending.source).snapshot())
        try edit(pending.id) { $0.pendingDeletion = plan }
        try require(failure(try endVerify(verifying), is: ExternalModelError.deletionPending)
                    && record(pending.id)?.verifiedFiles == nil, "Verify wrote onto a record with a pending deletion")
        try edit(pending.id) { $0.pendingDeletion = nil }
        let moved = try source("moved-elsewhere")
        verifying = try startVerify(pending.id)
        try edit(pending.id) { $0.source = moved }
        try require(failure(try endVerify(verifying), is: ExternalModelError.changed)
                    && record(pending.id)?.verifiedFiles == nil, "Verify wrote onto a record with another source")

        // Files changed or the disk unplugged during the hash: nothing is recorded.
        let unplugged = try store.registerArtifact(.vae, source: try source("unplugged"))
        verifying = try startVerify(unplugged.id)
        let away = root.appendingPathComponent("store-lock-unplugged")
        try fm.moveItem(at: unplugged.source, to: away)
        let lost = try endVerify(verifying)
        try fm.moveItem(at: away, to: unplugged.source)
        try require((try? lost.get()) == nil && record(unplugged.id)?.verifiedFiles == nil, "a Verify of an unplugged folder recorded evidence")
        let rewritten = try store.registerArtifact(.vae, source: try source("rewritten"))
        let staleStore = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [], hashSource: { url, component, catalog in
            let result = try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
            // The payload changes after it was hashed but before the result is committed.
            let config = url.appendingPathComponent("config.json")
            try (try Data(contentsOf: config) + Data(" ".utf8)).write(to: config)
            return result
        })
        try require(failure(Result { _ = try staleStore.verifyArtifact(rewritten.id, catalog: []) }, is: ExternalModelError.changed)
                    && record(rewritten.id)?.verifiedFiles == nil, "a Verify result was written onto files that changed after hashing")

        // Same size, header and modification time, different bytes (cp -p, rsync -a): refused by stat alone.
        let copiedOver = try store.registerArtifact(.vae, source: try source("copied-over"))
        let sameSizeStore = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [], hashSource: { url, component, catalog in
            let result = try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
            let weights = url.appendingPathComponent("diffusion_pytorch_model.safetensors")
            // Flip the last payload byte in place, then set the exact modification time back.
            let descriptor = open(weights.path, O_RDWR)
            guard descriptor >= 0 else { throw ModelFileTree.posix() }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw ModelFileTree.posix() }
            var byte: UInt8 = 0
            guard pread(descriptor, &byte, 1, off_t(info.st_size - 1)) == 1 else { throw ModelFileTree.posix() }
            byte ^= 0xFF
            guard pwrite(descriptor, &byte, 1, off_t(info.st_size - 1)) == 1 else { throw ModelFileTree.posix() }
            var times = [info.st_atimespec, info.st_mtimespec]
            guard futimens(descriptor, &times) == 0 else { throw ModelFileTree.posix() }
            return result
        })
        try require(failure(Result { _ = try sameSizeStore.verifyArtifact(copiedOver.id, catalog: []) }, is: ExternalModelError.changed)
                    && record(copiedOver.id)?.verifiedFiles == nil,
                    "a same-size replacement with its modification time kept was recorded as verified")

        // A second process holding the catalog lease when the result is committed.
        let contended = try store.registerArtifact(.vae, source: try source("contended"))
        verifying = try startVerify(contended.id)
        let lease = try StorageFileLock.acquire(at: index.appendingPathExtension("lock"), wait: false)
        let blocked = try endVerify(verifying)
        lease.unlock()
        try require(failure(blocked, is: StoredPath.Failure.busy) && record(contended.id)?.verifiedFiles == nil,
                    "a held catalog lease did not stop the commit: \(blocked)")

        // Quit cancels the hash at the next file chunk; nothing is written and the gate drains.
        let task = Task.detached { try store.verifyArtifact(contended.id, catalog: []) }
        guard waitFor(gate.entered, seconds: 10) else { throw ExternalModelError.registry }
        task.cancel()
        gate.release.signal()
        let cancelled = await task.result
        if case .failure(let error) = cancelled, error is CancellationError { } else {
            try require(false, "a cancelled Verify did not stop: \(cancelled)")
        }
        try require(try record(contended.id)?.verifiedFiles == nil && AppOperationGate.shared.isDrained,
                    "a cancelled Verify wrote evidence or kept its operation lease")

        // Locate hashes outside the lock too, and commits onto the same record.
        let copy = root.appendingPathComponent("store-lock-sources/first-copy")
        try fm.copyItem(at: first.source, to: copy)
        let locating = background { try store.relocateArtifact(first.id, to: copy) }
        guard waitFor(gate.entered, seconds: 10) else { throw ExternalModelError.registry }
        try bounded("resolve during Locate") { _ = try store.resolveArtifact(second.id) }.get()
        gate.release.signal()
        try finish(locating, within: 30, "Locate").get()
        try require(try record(first.id)?.source.resolvingSymlinksInPath().path == copy.resolvingSymlinksInPath().path,
                    "Locate did not commit the located folder")
        // Delete files of the SAME artifact, and Remove all data, are refused at once during its
        // hash; its files stay. Both are refused at the maintenance gate before any store call:
        // this tests that gate, which is the path production takes (Models' Delete files and
        // System's Remove all data both begin with beginMaintenance).
        let ownedFiles = try ModelFileTree.Directory(path: owned.source).snapshot()
        verifying = try startVerify(owned.id)
        let sameDeletion = try bounded("delete the artifact being hashed") {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            try store.deleteOwnedArtifact(owned.id, lease: lease)
        }
        let removeAll = try bounded("Remove all data's admission") { _ = try AppOperationGate.shared.beginMaintenance() }
        try endVerify(verifying).get()
        try require(failure(sameDeletion, is: AppOperationGate.AdmissionError.busy)
                    && failure(removeAll, is: AppOperationGate.AdmissionError.busy)
                    && ModelFileTree.Directory(path: owned.source).snapshot().entries.keys == ownedFiles.entries.keys,
                    "deletion or removal of the artifact being hashed was not refused at once")

        // Locate against Locate of the same artifact: the second is refused at once.
        let secondCopy = root.appendingPathComponent("store-lock-sources/first-second-copy")
        try fm.copyItem(at: copy, to: secondCopy)
        let firstLocate = background { try store.relocateArtifact(first.id, to: first.source) }
        guard waitFor(gate.entered, seconds: 10) else { throw ExternalModelError.registry }
        try require(failure(try bounded("second Locate") { try store.relocateArtifact(first.id, to: secondCopy) }, is: StoredPath.Failure.busy),
                    "a second Locate of the same artifact was not refused at once")
        gate.release.signal()
        _ = try finish(firstLocate, within: 30, "first Locate")

        // Locate takes the same fingerprint: a same-size copy with its time kept is refused.
        let thirdCopy = root.appendingPathComponent("store-lock-sources/first-third-copy")
        try fm.copyItem(at: copy, to: thirdCopy)
        let beforeLocate = try record(first.id)?.source
        try require(failure(Result { try sameSizeStore.relocateArtifact(first.id, to: thirdCopy) }, is: ExternalModelError.changed)
                    && record(first.id)?.source == beforeLocate, "Locate recorded a folder replaced after its hash")

        // A record whose folder moved (its bookmark follows it) and a different copy at its old
        // path: connecting the copy makes its own record and leaves the moved record alone.
        let traveller = try store.registerArtifact(.vae, source: try source("traveller"))
        let travelled = root.appendingPathComponent("store-lock-sources/travelled")
        try fm.moveItem(at: traveller.source, to: travelled)
        try fixture(traveller.source)
        // macOS resolves a bookmark to an item at its saved path first; a bookmark that follows
        // the moved folder by its file ID (as after a move while the app was closed) is injected.
        let followed = travelled.path
        let following = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
                                           resolveBookmark: { _ in URL(fileURLWithPath: followed) })
        let replacement = try following.registerArtifact(.vae, source: traveller.source)
        try require(replacement.id != traveller.id && record(traveller.id)?.source.path == traveller.source.path,
                    "connecting a copy at a moved record's old path returned or changed the moved record")

        // Reconnect follows Locate's phases: other calls finish during its hash, and a record
        // whose folder is back during the hash is not relocated.
        let gone = try store.registerArtifact(.vae, source: try source("reconnect-original"))
        verifying = try startVerify(gone.id)
        try endVerify(verifying).get()
        let goneManifest = try record(gone.id).unwrap("reconnect record missing").manifest.unwrap("no manifest")
        let foundCopy = root.appendingPathComponent("store-lock-sources/reconnect-found")
        try fm.copyItem(at: gone.source, to: foundCopy)
        try fm.removeItem(at: gone.source)
        let goneID = gone.id
        func reconnect() -> Outcome {
            background { _ = try store.reconnectMovedArtifact(goneID, component: .vae, to: foundCopy, manifest: goneManifest) }
        }
        var reconnecting = reconnect()
        guard waitFor(gate.entered, seconds: 10) else { throw ExternalModelError.registry }
        try bounded("resolve during reconnect") { _ = try store.resolveArtifact(second.id) }.get()
        try bounded("select during reconnect") { try store.selectArtifact(second.id) }.get()
        try fm.copyItem(at: foundCopy, to: gone.source)
        gate.release.signal()
        try finish(reconnecting, within: 30, "reconnect").get()
        try require(try record(gone.id)?.source.path == gone.source.path, "a reconnect relocated a record whose folder came back")
        try fm.removeItem(at: gone.source)
        reconnecting = reconnect()
        guard waitFor(gate.entered, seconds: 10) else { throw ExternalModelError.registry }
        gate.release.signal()
        try finish(reconnecting, within: 30, "reconnect").get()
        try require(try record(gone.id)?.source.resolvingSymlinksInPath().path == foundCopy.resolvingSymlinksInPath().path,
                    "a reconnect of a missing folder did not relocate it")

        // A new folder is inspected outside the lock; two simultaneous connections of it make one record.
        let shared = try source("connected-twice")
        final class IDs: @unchecked Sendable { let lock = NSLock(); var values: [String] = [] }
        let ids = IDs()
        let racers = (0..<4).map { _ in
            background {
                let id = try store.registerArtifact(.vae, source: shared).id
                ids.lock.lock(); ids.values.append(id); ids.lock.unlock()
            }
        }
        for racer in racers { try finish(racer, within: 30, "simultaneous registration").get() }
        try require(Set(ids.values).count == 1 && store.artifacts().filter { $0.source.path == shared.resolvingSymlinksInPath().path }.count == 1,
                    "simultaneous connections of one folder made more than one record")
        print("PASS: Verify and Locate hash without the store lock; other calls finish meanwhile; deletion, removal, a second hash, a changed record, changed files, an unplugged disk, a held lease and Quit all end safely")
    }

    /// Quit begins after an import moved its copy into place but before the copy is
    /// registered: the copy is registered, never removed. Begins shutdown of the shared
    /// gate, so it runs last.
    static func shutdownDuringImportCheck(_ root: URL) throws {
        let fm = FileManager.default
        let library = root.appendingPathComponent("shutdown-import")
        let models = library.appendingPathComponent("Models")
        let destination = root.appendingPathComponent("shutdown-import-destination")
        let original = root.appendingPathComponent("shutdown-import-original")
        try fm.createDirectory(at: models, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try fixture(original)
        let store = ExternalModelStore(modelsRoot: models, index: library.appendingPathComponent("external-models.json"),
                                       forbiddenRoots: [], writeCheckpoint: { point in
            if point == "after-copy-move" { AppOperationGate.shared.beginShutdown() }
        })
        let copied = try ModelImportService.copyArtifact(FoundComponent(component: .vae, sourceURL: original, sizeBytes: 0),
                                                        destination: try ModelStorageLocation(url: destination), store: store)
        try require(copied.owned == true && fm.fileExists(atPath: copied.source.path) && fm.fileExists(atPath: original.path),
                    "Quit during an import removed the copy it had just moved into place")
        print("PASS: Quit between an import's move and its registration keeps and registers the copy")
    }

    /// Finder writes metadata into a folder the user opens while a confirmed deletion
    /// waits or runs. A proven deletion still finishes; any other new file stops it.
    static func finderMetadataReplayChecks(_ root: URL) throws {
        let fm = FileManager.default
        let library = root.appendingPathComponent("finder-replay")
        let models = library.appendingPathComponent("Models")
        let index = library.appendingPathComponent("external-models.json")
        let destination = root.appendingPathComponent("finder-replay-destination")
        let original = root.appendingPathComponent("finder-replay-original")
        try fm.createDirectory(at: models, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try fixture(original)
        let found = FoundComponent(component: .vae, sourceURL: original, sizeBytes: 0)
        let location = try ModelStorageLocation(url: destination)
        let store = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [])
        func copy() throws -> ExternalModelStore.Record {
            let record = try ModelImportService.copyArtifact(found, destination: location, store: store)
            try require(record.ownedContents != nil, "copied artifact did not capture owned contents")
            return record
        }
        func delete(_ id: String, from registry: ExternalModelStore = store) throws {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            try registry.deleteOwnedArtifact(id, lease: lease)
        }
        func pending(_ id: String) throws -> ExternalModelStore.DeletionPlan? {
            try store.artifacts().first { $0.id == id }?.pendingDeletion
        }
        func interrupted(_ action: @escaping @Sendable (String) throws -> Void) -> ExternalModelStore {
            ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [], writeCheckpoint: action)
        }

        // A disk that cannot lock folders: a permanent, plain refusal before any plan.
        let lockless = try copy()
        let locklessFiles = try ModelFileTree.Directory(path: lockless.source).snapshot()
        for code in [POSIXErrorCode.ENOLCK, .EOPNOTSUPP, .ENOTSUP] {
            let noLocks = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
                                             lockFolder: { _ in throw POSIXError(code) })
            try fails({ try delete(lockless.id, from: noLocks) }, with: ExternalModelError.cannotLock,
                      "a folder without locks was deleted (\(code))")
            try require(try pending(lockless.id) == nil && ModelFileTree.Directory(path: lockless.source).snapshot() == locklessFiles,
                        "a refused lock saved a plan or changed files (\(code))")
        }

        // Another real volume's identity: the volume check itself refuses. Only macOS system
        // volumes are used, never a user's disk; the folder there does not exist.
        let otherVolume = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? [])
            .filter { $0.path.hasPrefix("/System/Volumes/") && $0.path != "/System/Volumes/Data" }
            .compactMap { try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
            .first { $0 != lockless.volumeID }
        if let otherVolume {
            struct VolumeCatalog: Codable { var version = 2; var records: [ExternalModelStore.Record] }
            let saved = try Data(contentsOf: index)
            var catalog = try JSONDecoder().decode(VolumeCatalog.self, from: saved)
            let position = try catalog.records.firstIndex { $0.id == lockless.id }.unwrap("record missing")
            catalog.records[position].volumeID = otherVolume
            try JSONEncoder().encode(catalog).write(to: index, options: .atomic)
            try fails({ try delete(lockless.id) }, with: ExternalModelError.unavailable, "another mounted volume's identity authorized deletion")
            try saved.write(to: index, options: .atomic)
            try require(try ModelFileTree.Directory(path: lockless.source).snapshot() == locklessFiles, "a volume mismatch changed files")
        } else {
            try require(false, "no second macOS system volume is mounted, so the real-volume identity check cannot run")
        }
        try delete(lockless.id)

        // Replay meets a symlinked or hard-linked .DS_Store: refused, nothing more unlinked.
        let linkedFinder = try copy()
        do {
            try delete(linkedFinder.id, from: interrupted { point in
                if point == "after-delete-entry" { throw CancellationError() }
            })
            try require(false, "replay fixture was not interrupted")
        } catch is CancellationError { }
        let remainder = try ModelFileTree.Directory(path: linkedFinder.source).snapshot()
        let finderLink = linkedFinder.source.appendingPathComponent(".DS_Store")
        let outside = root.appendingPathComponent("finder-replay-outside")
        try Data("outside".utf8).write(to: outside)
        try fm.createSymbolicLink(at: finderLink, withDestinationURL: outside)
        try fails({ try delete(linkedFinder.id) }, with: ExternalModelError.unknownFile(".DS_Store"), "a symlinked .DS_Store joined a replay")
        try fm.removeItem(at: finderLink)
        try fm.linkItem(at: outside, to: finderLink)
        try fails({ try delete(linkedFinder.id) }, with: ExternalModelError.deletionProof, "a hard-linked .DS_Store joined a replay")
        try fm.removeItem(at: finderLink)
        try require(try ModelFileTree.Directory(path: linkedFinder.source).snapshot() == remainder
                    && Data(contentsOf: outside) == Data("outside".utf8), "a refused replay unlinked something")
        try delete(linkedFinder.id)
        try require(!fm.fileExists(atPath: linkedFinder.source.path) && fm.fileExists(atPath: outside.path),
                    "the replay did not finish after the links were gone")

        // Finder writes .DS_Store after the plan is durable and before the first unlink.
        let early = try copy()
        let earlyFinder = early.source.appendingPathComponent(".DS_Store").path
        let earlyFolder = early.source.path
        try delete(early.id, from: interrupted { point in
            if point == "after-registry-write", FileManager.default.fileExists(atPath: earlyFolder),
               !FileManager.default.fileExists(atPath: earlyFinder) {
                try dsStore.write(to: URL(fileURLWithPath: earlyFinder))
            }
        })
        try require(!fm.fileExists(atPath: early.source.path), "metadata written after plan persistence stopped the deletion")

        // Mid-deletion: one entry is gone, then Finder adds metadata beside the remainder.
        let middle = try copy()
        let middleFinder = middle.source.appendingPathComponent(".DS_Store").path
        let middleSidecar = middle.source.appendingPathComponent("._diffusion_pytorch_model.safetensors").path
        do {
            try delete(middle.id, from: interrupted { point in
                if point == "after-delete-entry" {
                    try dsStore.write(to: URL(fileURLWithPath: middleFinder))
                    try appleDouble.write(to: URL(fileURLWithPath: middleSidecar))
                    throw CancellationError()
                }
            })
            try require(false, "mid-deletion checkpoint did not interrupt")
        } catch is CancellationError { }
        try require(try pending(middle.id) != nil, "interrupted deletion lost its plan")
        let foreign = middle.source.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: foreign)
        try fails({ try delete(middle.id) }, with: ExternalModelError.unknownFile("notes.txt"), "a foreign file joined a resumed deletion")
        try require(try Data(contentsOf: foreign) == Data("mine".utf8), "a resumed deletion touched a foreign file")
        try fm.removeItem(at: foreign)
        let unrelated = middle.source.appendingPathComponent("._unrelated")
        try Data([3]).write(to: unrelated)
        try fails({ try delete(middle.id) }, with: ExternalModelError.unknownFile("._unrelated"), "an unrelated sidecar joined a resumed deletion")
        try fm.removeItem(at: unrelated)
        try delete(middle.id)
        try require(!fm.fileExists(atPath: middle.source.path), "metadata added mid-deletion blocked the resumed deletion")

        // Before the final rmdir: every planned entry is gone and Finder adds .DS_Store.
        let late = try copy()
        let lateFolder = late.source.path
        let lateFinder = late.source.appendingPathComponent(".DS_Store").path
        let planned = try ModelFileTree.Directory(path: late.source).names().count
        do {
            try delete(late.id, from: interrupted { point in
                if point == "after-delete-entry", (try? FileManager.default.contentsOfDirectory(atPath: lateFolder))?.isEmpty == true {
                    try dsStore.write(to: URL(fileURLWithPath: lateFinder))
                }
            })
            try require(false, "metadata before the final rmdir did not stop it")
        } catch let error as POSIXError where error.code == .ENOTEMPTY { }
        try require(planned > 0 && (try pending(late.id)) != nil, "a refused final rmdir lost the plan")
        store.recoverPendingDeletions()
        if fm.fileExists(atPath: late.source.path) { try delete(late.id) }
        try require(!fm.fileExists(atPath: late.source.path) && (try store.artifacts().allSatisfy { $0.id != late.id }),
                    "metadata before the final rmdir blocked the resumed deletion")

        // Nothing removed: the first unlink fails after Finder added metadata. The intact model is usable.
        // Setting the immutable flag changes ctime, so use a managed model, proven by its manifest.
        try fixture(models.appendingPathComponent(ImportableComponent.vae.relPath))
        try store.adoptManagedFolders()
        let intact = try store.artifacts().first { $0.source.path.hasPrefix(models.path) }.unwrap("managed model not adopted")
        let intactFinder = intact.source.appendingPathComponent(".DS_Store").path
        let intactFolder = intact.source.path
        let payload = intact.source.appendingPathComponent("config.json")
        guard chflags(payload.path, UInt32(UF_IMMUTABLE)) == 0 else { throw ModelFileTree.posix() }
        defer { _ = chflags(payload.path, 0) }
        do {
            try delete(intact.id, from: interrupted { point in
                if point == "after-registry-write", FileManager.default.fileExists(atPath: intactFolder),
                   !FileManager.default.fileExists(atPath: intactFinder) {
                    try dsStore.write(to: URL(fileURLWithPath: intactFinder))
                }
            })
            try require(false, "the immutable first unlink did not fail")
        } catch let error as POSIXError where error.code == .EPERM { }
        try require(try pending(intact.id) == nil, "Finder metadata made an intact model look partly deleted")
        try require(try store.resolveArtifact(intact.id).path == intact.source.path, "the intact model became unusable")
        _ = chflags(payload.path, 0)
        try delete(intact.id)
        try require(!fm.fileExists(atPath: intact.source.path), "the intact model could not be deleted afterwards")
        print("PASS: Finder metadata after plan persistence, mid-deletion and before the final rmdir joins a proven deletion; foreign files still refuse; an intact model with new metadata stays usable")
    }

    /// Records from older builds carry `owned` without a file inventory. Outside the
    /// private models root nothing binds such a folder to this library: never deleted in-app.
    static func legacyOwnershipChecks(_ root: URL, store: ExternalModelStore, models: URL, location: ModelStorageLocation,
                                      download: ModelDownloadFile, extra: Data,
                                      delete: (String, ModelDownloadJob?) throws -> Void) throws {
        let fm = FileManager.default
        let destination = try location.resolve()
        let revision = String(repeating: "c", count: 40)
        struct CatalogFixture: Codable { var version = 2; var records: [ExternalModelStore.Record] }
        let index = models.deletingLastPathComponent().appendingPathComponent("external-models.json")
        func snapshot(_ url: URL) throws -> ModelFileTree.Snapshot { try ModelFileTree.Directory(path: url).snapshot() }
        func savePlan(for id: String, tree: ModelFileTree.Snapshot) throws {
            var catalog = try JSONDecoder().decode(CatalogFixture.self, from: Data(contentsOf: index))
            let position = try catalog.records.firstIndex { $0.id == id }.unwrap("record missing")
            let library = models.deletingLastPathComponent()
            let libraryVolume = try ExternalModelStore.deletionVolume(at: library)
            catalog.records[position].pendingDeletion = .init(
                library: ModelFileTree.Identity(try ModelFileTree.Directory(path: library).info),
                libraryVolume: libraryVolume, volume: try catalog.records[position].volumeID.unwrap("no volume"), tree: tree)
            try JSONEncoder().encode(catalog).write(to: index, options: .atomic)
        }

        for finderMetadata in [false, true] {
            // An older "Copy into destination" import, or a Finder copy of one that Locate accepted.
            let imported = destination.appendingPathComponent("Typhoon Models/vae-" + UUID().uuidString)
            try fixture(imported)
            if finderMetadata {
                try Data([1]).write(to: imported.appendingPathComponent(".DS_Store"))
                try Data([2]).write(to: imported.appendingPathComponent("._config.json"))
            }
            let before = try snapshot(imported)
            let record = try store.registerArtifact(.vae, source: imported, owned: true)
            try require(record.owned == true && record.ownedContents == nil, "fixture is not a legacy owned record")
            try fails({ try delete(record.id, nil) }, with: ExternalModelError.deletionProof,
                      "legacy import outside the private root was deleted (metadata: \(finderMetadata))")
            try require(try snapshot(imported) == before, "refused legacy import changed files")
            try require(try store.artifacts().first { $0.id == record.id }?.pendingDeletion == nil, "refusal saved a plan")
            // A plan an older build saved for such a folder does not list a download marker.
            try savePlan(for: record.id, tree: before)
            try fails({ try delete(record.id, nil) }, with: ExternalModelError.deletionProof,
                      "a saved legacy plan without download proof was replayed")
            store.recoverPendingDeletions()
            try require(try snapshot(imported) == before, "startup replayed a legacy plan without download proof")
            try store.forgetArtifact(record.id)
            try require(try !store.artifacts().contains { $0.id == record.id } && snapshot(imported) == before,
                        "the refused legacy import could not be disconnected without touching its files")
        }

        // An older build's download outside the app's data: its record, completed job and marker
        // are identical in every copy of the library, so no library may delete it.
        let mirror = root.appendingPathComponent("legacy-mirror-library")
        try fm.createDirectory(at: mirror, withIntermediateDirectories: true)
        for finderMetadata in [false, true] {
            var job = ModelDownloadJob(id: UUID(), component: .vae, destination: location, revision: revision,
                                       files: [download], state: .complete, progress: 1)
            let folder = destination.appendingPathComponent("Typhoon Models/" + job.folderName)
            try fixture(folder)
            try Data(job.id.uuidString.utf8).write(to: folder.appendingPathComponent(".typhoon-owner"))
            try extra.write(to: folder.appendingPathComponent(download.name))
            if finderMetadata { try Data([1]).write(to: folder.appendingPathComponent(".DS_Store")) }
            let record = try store.registerArtifact(.vae, source: folder, owned: true, revision: revision)
            job.artifactID = record.id
            let before = try snapshot(folder)
            try fails({ try delete(record.id, job) }, with: ExternalModelError.deletionProof,
                      "a legacy download outside the private root was deleted with its marker and job (metadata: \(finderMetadata))")
            let mirrorIndex = mirror.appendingPathComponent("external-models.json")
            try? fm.removeItem(at: mirrorIndex)
            try fm.copyItem(at: index, to: mirrorIndex)
            let copied = ExternalModelStore(modelsRoot: mirror.appendingPathComponent("Models"), index: mirrorIndex, forbiddenRoots: [])
            let lease = try AppOperationGate.shared.beginMaintenance()
            try fails({ try copied.deleteOwnedArtifact(record.id, lease: lease, completedJob: job) }, with: ExternalModelError.deletionProof,
                      "a copied library deleted a legacy download")
            lease.finish()
            try require(try snapshot(folder) == before, "a refused legacy download changed files")
            // A plan an older build saved, listing the marker, is not resumed either.
            try savePlan(for: record.id, tree: before)
            try fails({ try delete(record.id, job) }, with: ExternalModelError.deletionProof, "an older legacy download plan was replayed")
            store.recoverPendingDeletions()
            try require(try snapshot(folder) == before, "startup replayed an older legacy download plan")
            try store.forgetArtifact(record.id)
            try require(try !store.artifacts().contains { $0.id == record.id } && snapshot(folder) == before,
                        "the refused legacy download could not be disconnected without touching its files")
        }

        // Inside the private models root the legacy proof is unchanged.
        for finderMetadata in [false, true] {
            let managed = models.appendingPathComponent("Typhoon Models/vae-" + UUID().uuidString)
            try fixture(managed)
            if finderMetadata { try dsStore.write(to: managed.appendingPathComponent(".DS_Store")) }
            let record = try store.registerArtifact(.vae, source: managed, owned: true)
            try delete(record.id, nil)
            try require(!fm.fileExists(atPath: managed.path), "private legacy model was not deleted (metadata: \(finderMetadata))")
        }
        print("PASS: legacy owned records outside the private root are never deleted, also with marker and completed job and in a copied library; kept and disconnectable; private root unchanged")
    }

    /// "Find my models in a folder…" fills and repairs slots only from the folder shown.
    static func slotFillingChecks(_ root: URL) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("slot-filling")
        let index = directory.appendingPathComponent("registry.json")
        let store = ExternalModelStore(modelsRoot: directory.appendingPathComponent("app-models"), index: index,
                                       forbiddenRoots: [], resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let preferences = ModelSetupStateStore(url: directory.appendingPathComponent("model-setup.json"))
        let queue = ModelConnectionPins()
        func model(_ path: String, _ component: ImportableComponent, variant: Int? = nil) throws -> URL {
            let folder = directory.appendingPathComponent(path)
            try ModelTensorFixtures.write(at: folder, component: component)
            if let variant {
                let config = folder.appendingPathComponent("config.json")
                var content = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
                content["fixture_variant"] = variant
                try JSONSerialization.data(withJSONObject: content, options: .sortedKeys).write(to: config)
            }
            return folder
        }
        func editRecord(_ id: String, _ edit: (inout [String: Any]) -> Void) throws {
            var catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
            var records = catalog["records"] as! [[String: Any]]
            edit(&records[records.firstIndex { $0["artifactID"] as? String == id }!])
            catalog["records"] = records
            try JSONSerialization.data(withJSONObject: catalog).write(to: index)
        }
        func connect(_ folder: URL) -> [String] {
            let found = ModelImportService.scanSources(folder: folder, externalStore: store, adoptLegacy: false).found
            return ModelImportService.connectFound(found, store: store, preferences: preferences, queue: queue)
        }

        // A folder holding only the 9B encoder leaves the 4B encoder slot, whose preferred disk is
        // unplugged, as it is, although another 4B encoder is connected elsewhere; it names it.
        let unpluggedFolder = try model("unplugged/encoder", .qwen4B4bit)
        let unplugged = try store.registerArtifact(.qwen4B4bit, source: unpluggedFolder)
        try editRecord(unplugged.id) {
            $0["volumeID"] = UUID().uuidString
            $0["volumeRelativePath"] = "encoder"
            $0["source"] = URL(fileURLWithPath: "/Volumes/Typhoon Fixture Unplugged/encoder").absoluteString
            $0.removeValue(forKey: "bookmark")
        }
        try fm.removeItem(at: unpluggedFolder)
        let elsewhere = try store.registerArtifact(.qwen4B4bit, source: try model("elsewhere/encoder", .qwen4B4bit, variant: 1))
        let scanned = try model("scanned/encoder-9b", .qwen8B4bit)
        let problems = connect(scanned.deletingLastPathComponent())
        let encoders = try store.artifacts().filter { $0.component == .qwen4B4bit }
        try require(encoders.contains { $0.id == unplugged.id && $0.isPreferred } && encoders.contains { $0.id == elsewhere.id && !$0.isPreferred }
                    && (try store.preferredArtifact(.qwen8B4bit)?.source.path) == scanned.path,
                    "a slot was filled from a source outside the folder shown")
        try require(problems.count == 1 && problems[0].contains("Typhoon Fixture Unplugged"),
                    "the slot left as it is was not named with its unplugged disk: \(problems)")

        // Locate refuses a look-alike (same layout and headers, other weight bytes) of a verified
        // record and goes on to the exact copy; a record whose only match was refused is kept.
        func lookAlike(of folder: URL, at target: URL, _ component: ImportableComponent) throws {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: folder, to: target)
            let handle = try FileHandle(forUpdating: target.appendingPathComponent(ModelTensorFixtures.weightName(for: component)))
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: end - 1); try handle.write(contentsOf: Data([1])); try handle.close()
        }
        let decoderFolder = try model("refused/original/decoder", .vae)
        let decoder = try store.verifyArtifact(store.registerArtifact(.vae, source: decoderFolder).id, catalog: [])
        try lookAlike(of: decoderFolder, at: directory.appendingPathComponent("refused/found/decoder"), .vae)
        let exact = directory.appendingPathComponent("refused/found/exact")
        try fm.copyItem(at: decoderFolder, to: exact)
        try fm.removeItem(at: decoderFolder)
        _ = connect(exact.deletingLastPathComponent())
        try require(try store.artifacts().contains { $0.id == decoder.id && $0.source.path == exact.path && $0.isPreferred },
                    "the exact copy was not found after a look-alike was refused")
        let encoderFolder = try model("refused/original/encoder", .qwen4B)
        let encoder = try store.verifyArtifact(store.registerArtifact(.qwen4B, source: encoderFolder).id, catalog: [])
        let onlyLookAlike = directory.appendingPathComponent("refused/look-alike-only/encoder")
        try lookAlike(of: encoderFolder, at: onlyLookAlike, .qwen4B)
        try fm.removeItem(at: encoderFolder)
        try require(store.canForgetAbsentConnection(encoder.id, pinned: []), "fixture record is not provably absent")
        _ = connect(onlyLookAlike.deletingLastPathComponent())
        try require(try store.artifacts().contains { $0.id == encoder.id && $0.source.path == encoderFolder.path } &&
                    (try store.preferredArtifact(.qwen4B)?.source.path) == onlyLookAlike.path,
                    "a record whose look-alike was refused was forgotten in the same run")

        // Copy mode does one thing per model: the moved original is copied and the copy fills
        // the slot; the old record is neither relocated to the original nor forgotten.
        let copiedFolder = try model("copy/original/encoder", .qwen8B)
        let beforeCopy = try store.registerArtifact(.qwen8B, source: copiedFolder)
        let movedOriginal = directory.appendingPathComponent("copy/found/encoder")
        try fm.createDirectory(at: movedOriginal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: copiedFolder, to: movedOriginal)
        let storage = directory.appendingPathComponent("copy/storage")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        let copyProblems = ModelImportService.connectFound(
            ModelImportService.scanSources(folder: movedOriginal.deletingLastPathComponent(), externalStore: store, adoptLegacy: false).found,
            store: store, preferences: preferences, queue: queue, copyTo: try ModelStorageLocation(url: storage))
        let copy = try store.preferredArtifact(.qwen8B)
        try require(copyProblems.allSatisfy { $0.contains("Typhoon Fixture Unplugged") } && copy?.owned == true && copy.map { ExternalModelStore.contains(storage, $0.source) } == true,
                    "copy mode did not fill the slot with the copy: \(copyProblems)")
        try require(try store.artifacts().contains { $0.id == beforeCopy.id && $0.source.path == copiedFolder.path && !$0.isPreferred }
                    && fm.fileExists(atPath: movedOriginal.path),
                    "copy mode also relocated the old record to the original, or forgot it")

        // A record whose bookmark still finds its folder (moved, then changed, so not usable) is
        // not provably absent, although nothing is left at its saved path.
        let bookmarkTarget = directory.appendingPathComponent("bookmark/moved")
        let bookmarked = ExternalModelStore(modelsRoot: directory.appendingPathComponent("app-models"),
                                            index: directory.appendingPathComponent("bookmark-registry.json"),
                                            forbiddenRoots: [], resolveBookmark: { _ in bookmarkTarget })
        let savedFolder = try model("bookmark/saved", .vae)
        let followed = try bookmarked.registerArtifact(.vae, source: savedFolder)
        try require(followed.bookmark != nil, "fixture record has no bookmark")
        try fm.moveItem(at: savedFolder, to: bookmarkTarget)
        _ = try model("bookmark/moved", .vae, variant: 6)
        try require((try? bookmarked.resolveArtifact(followed.id)) == nil, "fixture record is still usable")
        try require(!bookmarked.canForgetAbsentConnection(followed.id, pinned: []) &&
                    !(try bookmarked.forgetAbsentConnection(followed.id, preferences: preferences, queue: queue)) &&
                    bookmarked.artifacts().contains { $0.id == followed.id },
                    "a record whose bookmark finds its folder was treated as absent")

        // An available record with a same-model copy in the folder shown is left where it is.
        let availableFolder = try model("available/original/transformer", .transformer4BBase)
        let available = try store.registerArtifact(.transformer4BBase, source: availableFolder)
        let availableCopy = directory.appendingPathComponent("available/found/copy")
        try fm.createDirectory(at: availableCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: availableFolder, to: availableCopy)
        // Looked up once, as the app does: its record is then up to date and needs no refresh.
        _ = try store.resolveArtifact(available.id)
        _ = connect(availableCopy.deletingLastPathComponent())
        try require(try store.artifacts().contains { $0.id == available.id && $0.source.path == availableFolder.path && $0.isPreferred },
                    "an available record was relocated to a copy of its model")

        // Permission denied on the leaf lookup itself (the parent opens, but cannot be searched)
        // is not absence.
        let deniedLeaf = try model("denied-leaf/parent/transformer", .transformer9B)
        let deniedRecord = try store.registerArtifact(.transformer9B, source: deniedLeaf)
        try fm.removeItem(at: deniedLeaf)
        let deniedParent = deniedLeaf.deletingLastPathComponent()
        try require(chmod(deniedParent.path, 0o400) == 0, "fixture did not restrict the parent")
        do {
            defer { _ = chmod(deniedParent.path, 0o700) }
            var info = stat()
            let parentFD = open(deniedParent.path, O_RDONLY | O_DIRECTORY)
            defer { if parentFD >= 0 { close(parentFD) } }
            try require(parentFD >= 0 && fstatat(parentFD, deniedLeaf.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == -1 && errno == EACCES,
                        "fixture did not reach a denied leaf lookup")
            try require(!store.canForgetAbsentConnection(deniedRecord.id, pinned: []) &&
                        !(try store.forgetAbsentConnection(deniedRecord.id, preferences: preferences, queue: queue)),
                        "a denied leaf lookup was treated as absence")
        }

        // A common move: the parent folder itself is renamed. The record is kept (the
        // proof needs the saved parent), another model may fill the slot, and searching the
        // renamed folder relocates the record with its identity.
        let parentMovedFolder = try model("parent-moved/models/transformer", .transformer4B)
        let parentMoved = try store.registerArtifact(.transformer4B, source: parentMovedFolder)
        let renamed = directory.appendingPathComponent("parent-moved/renamed")
        try fm.moveItem(at: parentMovedFolder.deletingLastPathComponent(), to: renamed)
        try require(!store.canForgetAbsentConnection(parentMoved.id, pinned: []), "a moved parent was treated as absence")
        let otherModel = try model("parent-moved/other/transformer", .transformer4B, variant: 7)
        _ = connect(otherModel.deletingLastPathComponent())
        try require(try store.artifacts().contains { $0.id == parentMoved.id && !$0.isPreferred } &&
                    (try store.preferredArtifact(.transformer4B)?.source.path) == otherModel.path,
                    "a record whose parent moved was forgotten, or the other model did not fill the slot")
        _ = connect(renamed)
        try require(try store.artifacts().contains { $0.id == parentMoved.id && $0.source.path == renamed.appendingPathComponent("transformer").path },
                    "searching the renamed parent did not relocate the record")
        // Finder writing `.DS_Store` into a subfolder of a model during its hash does not make
        // Verify call the files changed.
        let finderStore = ExternalModelStore(modelsRoot: directory.appendingPathComponent("app-models"),
                                             index: directory.appendingPathComponent("finder-registry.json"), forbiddenRoots: [],
                                             hashSource: { url, component, catalog in
            try Data([0]).write(to: url.appendingPathComponent("sub/.DS_Store"))
            return try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
        }, resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let finderFolder = try model("finder/model", .vae)
        try fm.createDirectory(at: finderFolder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let finderRecord = try finderStore.registerArtifact(.vae, source: finderFolder)
        try require(try finderStore.verifyArtifact(finderRecord.id, catalog: []).verifiedFiles != nil,
                    "Finder metadata written into a model subfolder failed Verify")
        // The Models screen's absence count proves absence without the store lock: another
        // store call finishes while the proof is resolving a bookmark.
        final class ProbeBox: @unchecked Sendable { var store: ExternalModelStore?; var finished: Bool? }
        let probe = ProbeBox()
        let probeStore = ExternalModelStore(modelsRoot: directory.appendingPathComponent("app-models"),
                                            index: directory.appendingPathComponent("probe-registry.json"), forbiddenRoots: [],
                                            resolveBookmark: { _ in
            if let store = probe.store, probe.finished == nil {
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { _ = try? store.artifacts(); done.signal() }
                probe.finished = done.wait(timeout: .now() + 5) == .success
            }
            throw ExternalModelError.unavailable
        })
        let probeFolder = try model("probe/model", .vae)
        let probeRecord = try probeStore.registerArtifact(.vae, source: probeFolder)
        try fm.removeItem(at: probeFolder)
        probe.store = probeStore
        let probeAbsent = probeStore.canForgetAbsentConnection(probeRecord.id, pinned: [])
        try require(probeAbsent && probe.finished == true, "the absence probe held the store lock during its disk checks")
        print("PASS: slot filling uses only the folder shown; a slot it cannot fill is named; a refused look-alike passes to the next copy and its record is kept; copy mode only copies; a bookmark that finds the folder is not absence; available records stay; denied leaf and moved parent are not absence")
    }

    /// Cancelling a folder search between two records commits the first and touches nothing after.
    static func slotFillingCancellationChecks(_ root: URL) async throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("slot-filling-cancel")
        let found = directory.appendingPathComponent("found")
        let store = ExternalModelStore(modelsRoot: directory.appendingPathComponent("app-models"),
                                       index: directory.appendingPathComponent("registry.json"), forbiddenRoots: [],
                                       hashSource: { url, component, catalog in
            let result = try ModelSourceCatalog.verify(at: url, component: component, catalog: catalog)
            // The search's own task is cancelled once the first record's copy is hashed.
            if url.resolvingSymlinksInPath().path.hasPrefix(found.resolvingSymlinksInPath().path + "/") { withUnsafeCurrentTask { $0?.cancel() } }
            return result
        }, resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let preferences = ModelSetupStateStore(url: directory.appendingPathComponent("model-setup.json"))
        let queue = ModelConnectionPins()
        var records: [ExternalModelStore.Record] = []
        for (name, component) in [("a", ImportableComponent.transformer4BBF16), ("b", .transformer9B)] {
            let folder = directory.appendingPathComponent("original/" + name)
            try ModelTensorFixtures.write(at: folder, component: component)
            records.append(try store.verifyArtifact(store.registerArtifact(component, source: folder).id, catalog: []))
            try fm.createDirectory(at: found, withIntermediateDirectories: true)
            try fm.moveItem(at: folder, to: found.appendingPathComponent(name))
        }
        let items = ModelImportService.scanSources(folder: found, externalStore: store, adoptLegacy: false).found
        let problems = await Task.detached {
            ModelImportService.connectFound(items, store: store, preferences: preferences, queue: queue)
        }.value
        let after = try store.artifacts()
        try require(problems.isEmpty && after.count == 2 &&
                    after.contains { $0.id == records[0].id && $0.source.path == found.appendingPathComponent("a").path } &&
                    after.contains { $0.id == records[1].id && $0.source.path == records[1].source.path },
                    "cancellation between records did not stop the search after the first: \(problems) \(after.map(\.source.path))")
        print("PASS: cancelling a folder search between records commits the first and stops")
    }

    static func folderReconnectChecks(_ root: URL) throws {
        let fm = FileManager.default
        let directory = root.appendingPathComponent("folder-reconnect")
        let models = directory.appendingPathComponent("app-models")
        let index = directory.appendingPathComponent("registry.json")
        let store = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
                                       resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let preferences = ModelSetupStateStore(url: directory.appendingPathComponent("model-setup.json"))
        let queue = ModelConnectionPins()

        func model(_ path: String, _ component: ImportableComponent = .vae, variant: Int? = nil) throws -> URL {
            let folder = directory.appendingPathComponent(path)
            try ModelTensorFixtures.write(at: folder, component: component)
            if let variant {
                let config = folder.appendingPathComponent(component == .transformer9B ? "model_index.json" : "config.json")
                var content = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as! [String: Any]
                content["fixture_variant"] = variant
                try JSONSerialization.data(withJSONObject: content, options: .sortedKeys).write(to: config)
            }
            return folder
        }

        func scan(_ path: URL) -> [FoundComponent] {
            ModelImportService.scanSources(folder: path, externalStore: store, adoptLegacy: false).found
        }

        func connect(_ path: URL, catalog: [ModelSourceDefinition] = []) -> [String] {
            ModelImportService.connectFound(scan(path), store: store, preferences: preferences, queue: queue, catalog: catalog)
        }

        func editRecord(_ id: String, _ edit: (inout [String: Any]) -> Void) throws {
            var catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
            var records = catalog["records"] as! [[String: Any]]
            edit(&records[records.firstIndex { $0["artifactID"] as? String == id }!])
            catalog["records"] = records
            try JSONSerialization.data(withJSONObject: catalog).write(to: index)
        }

        let oldDecoder = try model("original")
        let old = try store.registerArtifact(.vae, source: oldDecoder, owned: true)
        let digest = try ModelSourceCatalog.verify(at: oldDecoder, component: .vae, catalog: [])
        let catalog = [ModelSourceDefinition(component: .vae, repo: "fixture/decoder", revision: "fixture",
            label: "Standard", kind: .standard, conversion: nil, files: old.manifest!.map {
                .init(name: $0.name, size: $0.size, algorithm: "sha256", digest: digest.hashes[$0.name]!)
            })]
        let verified = try store.verifyArtifact(old.id, catalog: catalog)
        let moved = directory.appendingPathComponent("moved")
        try fm.moveItem(at: oldDecoder, to: moved)
        try require(connect(moved).isEmpty, "moved verified folder was refused")
        let reconnected = try store.preferredArtifact(.vae)!
        try require(reconnected.id == old.id && reconnected.source.path == moved.path && reconnected.isPreferred,
                    "folder search did not keep moved identity and preference")
        try require(reconnected.verifiedSHA256 == verified.verifiedSHA256 && reconnected.provenance == verified.provenance
                    && reconnected.owned != true && ModelArtifactReference(old).matchesIdentity(ModelArtifactReference(reconnected)),
                    "Locate lost verification or transferred ownership to a different folder")

        let differentDecoder = try model("different-decoder", variant: 1)
        try require(connect(differentDecoder).isEmpty, "connecting an alternative failed")
        try require(try store.preferredArtifact(.vae)?.id == old.id, "available user's choice was replaced")
        try fm.removeItem(at: moved)
        try require(store.connectionProblem(reconnected, error: ExternalModelError.unavailable) == .folder,
                    "a missing folder on the same disk was reported as an unplugged disk")
        try require(connect(differentDecoder).isEmpty, "different model could not fill the broken slot")
        try require(try store.preferredArtifact(.vae)?.source.path == differentDecoder.path &&
                    store.artifacts().allSatisfy { $0.id != old.id }, "provably absent non-owned source was not forgotten")
        try require(fm.fileExists(atPath: differentDecoder.path) && !fm.fileExists(atPath: moved.path),
                    "search changed fixture files")

        let offlineURL = try model("offline-encoder", .qwen8B4bit)
        let offline = try store.registerArtifact(.qwen8B4bit, source: offlineURL)
        let savedVolumePath = URL(fileURLWithPath: "/Volumes/Typhoon Fixture Offline/encoder")
        try editRecord(offline.id) {
            $0["volumeID"] = UUID().uuidString
            $0["volumeRelativePath"] = "encoder"
            $0["source"] = savedVolumePath.absoluteString
            $0.removeValue(forKey: "bookmark")
        }
        let foundEncoder = directory.appendingPathComponent("found-encoder")
        try fm.moveItem(at: offlineURL, to: foundEncoder)
        let offlineRecord = try store.preferredArtifact(.qwen8B4bit)!
        try require(store.connectionProblem(offlineRecord, error: ExternalModelError.unavailable) == .disk("Typhoon Fixture Offline"),
                    "disk reason did not name the saved disk")
        try require(connect(foundEncoder).isEmpty, "an offline source blocked an explicit repair")
        try require(try store.preferredArtifact(.qwen8B4bit)?.id != offline.id && store.artifacts().contains {
            $0.id == offline.id && $0.source == savedVolumePath && !$0.isPreferred
        }, "an unplugged disk's record was relocated or forgotten")

        let denied = try model("denied/encoder", .qwen4B4bit)
        let deniedRecord = try store.registerArtifact(.qwen4B4bit, source: denied)
        let parent = denied.deletingLastPathComponent()
        try fm.removeItem(at: denied)
        try require(chmod(parent.path, 0) == 0, "fixture did not set denied parent")
        defer { _ = chmod(parent.path, 0o700) }
        var info = stat()
        try require(lstat(denied.path, &info) == -1 && errno == EACCES, "fixture did not encounter permission denial")
        try require(store.connectionProblem(deniedRecord, error: ExternalModelError.unavailable) == .unreadable &&
                    !store.canForgetAbsentConnection(deniedRecord.id, pinned: []), "permission denial was classified as absence")
        let differentEncoder = try model("different-encoder", .qwen4B4bit, variant: 2)
        try require(connect(differentEncoder).isEmpty, "repair with a denied original did not connect the alternative")
        try require(try store.artifacts().contains { $0.id == deniedRecord.id }, "replacing a denied source forgot its connection")

        let pendingFolder = try model("pending-encoder", .qwen4B)
        let pending = try store.registerArtifact(.qwen4B, source: pendingFolder, owned: true, captureOwnedContents: true)
        try editRecord(pending.id) { $0["pendingDeletion"] = $0["ownedContents"]! }
        let pendingMoved = directory.appendingPathComponent("pending-moved")
        try fm.moveItem(at: pendingFolder, to: pendingMoved)
        try require(connect(pendingMoved).isEmpty, "a pending deletion blocked connecting a separate source")
        let pendingAfter = try store.preferredArtifact(.qwen4B)
        try require(pendingAfter?.id == pending.id && pendingAfter?.source.path == pendingFolder.path &&
                    pendingAfter?.pendingDeletion != nil, "search relocated or replaced a pending deletion")

        let oldOwned = try model("owned-original", .transformer9B)
        let owned = try store.registerArtifact(.transformer9B, source: oldOwned, owned: true)
        try fm.removeItem(at: oldOwned)
        let newOwned = try model("owned-replacement", .transformer9B, variant: 1)
        try require(connect(newOwned).isEmpty, "owned absent record stopped other sources")
        try require(try store.preferredArtifact(.transformer9B)?.id != owned.id &&
                    store.artifacts().contains { $0.id == owned.id && $0.owned == true }, "search forgot an owned record")

        let oldPinned = try model("queue-original", .qwen8B)
        let queueRecord = try store.registerArtifact(.qwen8B, source: oldPinned)
        let oldProfile = try model("profile-original", .transformer4B)
        let profileRecord = try store.registerArtifact(.transformer4B, source: oldProfile)
        queue.update([queueRecord.id])
        let profile = ModelGenerationProfile(id: "saved", name: "Fixture profile", tierRawValue: "klein4B",
            qualityRawValue: "low", bundle: ModelBundleSelection(transformer: ModelArtifactReference(profileRecord),
                encoder: ModelArtifactReference(queueRecord), vae: ModelArtifactReference(reconnected)))
        try preferences.update { $0.profiles = [profile] }
        try fm.removeItem(at: oldPinned)
        try fm.removeItem(at: oldProfile)
        let newPinned = try model("profiles/queue-replacement", .qwen8B, variant: 3)
        _ = try model("profiles/saved-replacement", .transformer4B, variant: 4)
        try require(connect(newPinned.deletingLastPathComponent()).isEmpty, "pinned sources blocked repair")
        try require(try store.artifacts().contains { $0.id == profileRecord.id && !$0.isPreferred } &&
                    store.artifacts().contains { $0.id == queueRecord.id && !$0.isPreferred },
                    "queued or saved references were forgotten")
        let profileStillSaved = try preferences.read().profiles?.first?.bundle.matchesIdentity(profile.bundle)
        try require(profileStillSaved == true, "repair changed a saved profile")
        let kept = try store.forgetAbsentConnection(queueRecord.id, preferences: preferences, queue: queue)
        try require(!kept, "explicit forget ignored live references")
        try preferences.update { $0.profiles = [] }
        try require(try !store.forgetAbsentConnection(queueRecord.id, preferences: preferences, queue: queue),
                    "the queue alone did not protect its reference")
        queue.update([])
        try require(try store.forgetAbsentConnection(queueRecord.id, preferences: preferences, queue: queue),
                    "explicit forget did not remove a now-unpinned absent record")

        let legacyTarget = try model("legacy-transformer", .transformer4BBF16)
        let legacy = try store.registerArtifact(.transformer4BBF16, source: legacyTarget)
        try editRecord(legacy.id) { $0.removeValue(forKey: "artifactID") }
        let link = models.appendingPathComponent(ImportableComponent.transformer4BBF16.relPath)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: legacyTarget)
        try fm.removeItem(at: legacyTarget)
        try require(try store.forgetAbsentConnection("legacy-transformer4BBF16", preferences: preferences, queue: queue),
                    "explicit forget could not retire a legacy connection")
        try require(try fm.destinationOfSymbolicLink(atPath: link.path) == legacyTarget.path &&
                    store.artifacts().allSatisfy { $0.id != "legacy-transformer4BBF16" }, "forget altered or re-adopted the legacy link")

        // Slot filling ranks by what the manifest already holds and hashes no weights: a
        // source whose configuration differs from the catalog's loses to the catalog layout,
        // and sources that differ only in weight bytes keep their order (Verify tells them apart).
        func catalogEntry(_ folder: URL, _ component: ImportableComponent) throws -> ModelSourceDefinition {
            let hashes = try ModelSourceCatalog.verify(at: folder, component: component, catalog: []).hashes
            return ModelSourceDefinition(component: component, repo: "fixture/standard", revision: "fixture",
                label: "Standard", kind: .standard, conversion: nil,
                files: try ExternalModelValidation.manifest(at: folder, component: component).map {
                    .init(name: $0.name, size: $0.size, algorithm: "sha256", digest: hashes[$0.name]!)
                })
        }
        func position(_ found: [FoundComponent], _ name: String) -> Int {
            found.firstIndex { $0.sourceURL.lastPathComponent == name } ?? Int.max
        }
        let candidate = try model("batch/known", .transformer4BBase)
        let first = try model("batch/first", .transformer4BBase)
        // Same size and meaning, different bytes: only the digest tells it from the catalog.
        let pipeline = first.appendingPathComponent("model_index.json")
        let reordered = Data(#"{"is_distilled":false,"_class_name":"Flux2KleinPipeline"}"#.utf8)
        try require(try Data(contentsOf: pipeline).count == reordered.count, "fixture configuration changed size")
        try reordered.write(to: pipeline)
        let flipped = try model("batch/a-flipped", .transformer9BBase)
        let exact = try model("batch/b-exact", .transformer9BBase)
        let weight = flipped.appendingPathComponent(ModelTensorFixtures.weightName(for: .transformer9BBase))
        let handle = try FileHandle(forUpdating: weight)
        let end = try handle.seekToEnd()
        try handle.seek(toOffset: end - 1); try handle.write(contentsOf: Data([1])); try handle.close()
        let knownCatalog = [try catalogEntry(candidate, .transformer4BBase), try catalogEntry(exact, .transformer9BBase)]
        let doomed = try model("batch/failed", .vae)
        let found = scan(candidate.deletingLastPathComponent())
        try require(position(found, "first") < position(found, "known") && position(found, "a-flipped") < position(found, "b-exact"),
                    "batch fixture scanned in an unexpected order")
        try fm.removeItem(at: doomed)
        let problems = ModelImportService.connectFound(found, store: store, preferences: preferences, queue: queue, catalog: knownCatalog)
        try require(problems.contains { $0.contains(doomed.lastPathComponent) } &&
                    (try store.preferredArtifact(.transformer4BBase)?.source.path) == candidate.path,
                    "failed item blocked catalog-preferred source or was not reported")
        try require((try store.preferredArtifact(.transformer9BBase)?.source.path) == flipped.path &&
                    (try store.artifacts()).filter { $0.component == .transformer9BBase }.allSatisfy { $0.verifiedFiles == nil },
                    "slot filling hashed weights to rank sources")

        let registered = try store.artifacts()
        let absent = registered.first { $0.id == profileRecord.id }!
        let proofPath = absent.source
        // Linked model folder, replacement volume, linked parent and unknown
        // registry contents each independently defeat the proof.
        try fm.createSymbolicLink(at: proofPath, withDestinationURL: newPinned)
        try require(!store.canForgetAbsentConnection(absent.id, pinned: []), "a link was treated as a missing folder")
        try fm.removeItem(at: proofPath)
        try editRecord(absent.id) { $0["volumeID"] = UUID().uuidString }
        try require(!store.canForgetAbsentConnection(absent.id, pinned: []), "a different disk authorized forgetting")
        let actual = proofPath.deletingLastPathComponent()
        let alias = directory.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: actual)
        try editRecord(absent.id) {
            $0["source"] = alias.appendingPathComponent(proofPath.lastPathComponent).absoluteString
            $0["volumeID"] = absent.volumeID
            $0["volumeRelativePath"] = absent.volumeRelativePath
        }
        try require(!store.canForgetAbsentConnection(absent.id, pinned: []), "a linked parent authorized forgetting")
        let validBytes = try Data(contentsOf: index)
        for corrupt in [Data(), Data("broken".utf8), Data("{\"version\":999,\"records\":[]}".utf8)] {
            try corrupt.write(to: index)
            try fails({ _ = try store.forgetAbsentConnection(absent.id, preferences: preferences, queue: queue) },
                      with: ExternalModelError.registry, "unknown registry authorized forgetting")
            try require(try Data(contentsOf: index) == corrupt, "unknown registry was overwritten")
        }
        try validBytes.write(to: index)

        // One folder, one record: two dead records of one model and one found copy.
        let twinA = try model("twins/a", .transformer9BBase)
        let twinRecordA = try store.registerArtifact(.transformer9BBase, source: twinA)
        let twinB = try model("twins/b", .transformer9BBase)
        let twinRecordB = try store.registerArtifact(.transformer9BBase, source: twinB)
        let twinCopy = directory.appendingPathComponent("twins-found/copy")
        try fm.createDirectory(at: twinCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: twinA, to: twinCopy)
        try fm.removeItem(at: twinA)
        try fm.removeItem(at: twinB)
        // The twin left without the copy is the slot's choice; it is kept, not forgotten.
        try store.selectArtifact(twinRecordB.id)
        _ = connect(twinCopy.deletingLastPathComponent())
        let twins = try store.artifacts().filter { $0.component == .transformer9BBase }
        try require(twins.filter { $0.source.resolvingSymlinksInPath().path == twinCopy.resolvingSymlinksInPath().path }.count == 1
                    && twins.contains { $0.id == twinRecordA.id } && twins.contains { $0.id == twinRecordB.id },
                    "two dead records were relocated onto one folder, or one was dropped")

        // The found folder is already connected by a live, app-owned record: the dead record is
        // not relocated onto it, no duplicate row appears, and Delete files still passes.
        let deadVision = try model("vision-dead/model", .qwenVLM35)
        let dead = try store.registerArtifact(.qwenVLM35, source: deadVision)
        let liveVision = directory.appendingPathComponent("vision-live/Typhoon Models/\(ImportableComponent.qwenVLM35.rawValue)-\(UUID().uuidString)")
        try fm.createDirectory(at: liveVision.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: deadVision, to: liveVision)
        let live = try store.registerArtifact(.qwenVLM35, source: liveVision, owned: true, captureOwnedContents: true)
        try fm.removeItem(at: deadVision)
        _ = connect(liveVision.deletingLastPathComponent())
        let visions = try store.artifacts().filter { $0.component == .qwenVLM35 }
        // The dead record may be forgotten as provably absent; it is never moved onto the live folder.
        try require((visions.first { $0.id == dead.id }.map { $0.source.path == deadVision.path } ?? true)
                    && visions.filter { $0.source.resolvingSymlinksInPath().path == liveVision.resolvingSymlinksInPath().path }.count == 1,
                    "a dead record was relocated onto a folder a live record uses")
        let lease = try AppOperationGate.shared.beginMaintenance()
        try store.deleteOwnedArtifact(live.id, lease: lease)
        lease.finish()
        try require(!fm.fileExists(atPath: liveVision.path), "the live owned record could no longer be deleted")

        // A stale record at a path never makes a later registration of that folder fail while a
        // valid record exists there; with only the stale record, registration still says changed.
        let staleFolder = try model("stale/transformer", .transformer4B)
        let staleRecord = try store.registerArtifact(.transformer4B, source: staleFolder)
        _ = try model("stale/transformer", .transformer4B, variant: 5)
        try fails({ _ = try store.registerArtifact(.transformer4B, source: staleFolder) }, with: ExternalModelError.changed,
                  "a folder whose record no longer matches it was registered over that record")
        let preferredBefore = try store.preferredArtifact(.transformer4B)?.id
        let replacement = try store.connectFoundArtifact(.transformer4B, at: staleFolder)
        try require(replacement.id != staleRecord.id && (try store.preferredArtifact(.transformer4B)?.id) == preferredBefore,
                    "connecting a new source reused the stale record or changed the preferred source")
        let registeredAgain = try store.registerArtifact(.transformer4B, source: staleFolder)
        try require(registeredAgain.id == replacement.id && store.artifacts().contains { $0.id == staleRecord.id },
                    "a stale record at the path made a plain registration fail or was dropped")
        print("PASS: folder reconciliation, catalog ranking, exact ownership and identity, pending/unknown deletion, pinned refs, offline/denied/link proofs and one-item failure")
    }

    @MainActor static func main() async throws {
        let fm = FileManager.default
        if CommandLine.arguments.count > 2 && CommandLine.arguments[2] != "--schema-only" {
            let mode = CommandLine.arguments[2]
            let canonical = AppPaths.models.appendingPathComponent(ImportableComponent.vae.relPath)
            let store = ExternalModelStore.shared
            if mode == "inspect" {
                let folder = URL(fileURLWithPath: CommandLine.arguments[3])
                let found = ModelImportService.scanSources(folder: folder, externalStore: store).found
                for item in found { print("RECOGNIZED: \(item.component.rawValue) (\(item.sizeBytes) bytes)") }
                try require(!found.isEmpty, "no complete model components recognized")
            } else if mode == "volume-connect" {
                let source = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("model")
                try fixture(source)
                _ = try store.registerArtifact(.vae, source: source)
                let found = FoundComponent(component: .vae, sourceURL: source, sizeBytes: 0)
                _ = try ModelImportService.copyArtifact(found, destination: ModelStorageLocation(url: source.deletingLastPathComponent()), store: store)
                print("PASS: connected actual mounted fixture volume")
            } else if mode == "volume-offline" {
                try fails({ _ = try store.resolve(canonical: canonical) }, with: ExternalModelError.unavailable, "unmounted volume allowed fallback")
                let owned = try store.artifacts().first(where: { $0.owned == true }).unwrap("offline owned model missing")
                let lease = try AppOperationGate.shared.beginMaintenance()
                defer { lease.finish() }
                try fails({ try store.deleteOwnedArtifact(owned.id, lease: lease) }, with: ExternalModelError.unavailable, "unmounted volume authorized deletion")
                print("PASS: actual unmount retains unavailable connection across process restart")
            } else if mode == "volume-reconnected" {
                let source = URL(fileURLWithPath: CommandLine.arguments[3]).appendingPathComponent("model")
                let owned = try store.artifacts().first(where: { $0.owned == true }).unwrap("remounted owned model missing")
                let copied = source.deletingLastPathComponent().appendingPathComponent("Typhoon Models")
                    .appendingPathComponent(owned.source.lastPathComponent)
                try require(owned.volumeRelativePath == "Typhoon Models/" + copied.lastPathComponent,
                            "unexpected saved relative path: \(owned.volumeRelativePath ?? "unavailable")")
                let snapshot = try ModelFileTree.Directory(path: copied).snapshot()
                try require(owned.ownedContents?.tree == snapshot, "mount changed the ownership snapshot")
                do {
                    let lease = try AppOperationGate.shared.beginMaintenance()
                    defer { lease.finish() }
                    try store.deleteOwnedArtifact(owned.id, lease: lease)
                }
                try require(!fm.fileExists(atPath: copied.path), "remounted copy survived deletion")
                let resolved = try store.resolve(canonical: canonical)
                try require(resolved?.standardizedFileURL.path == source.standardizedFileURL.path, "native bookmark/UUID did not recover changed mount")
                let registered = try store.artifacts().first.unwrap("mount recovery lost connection")
                try store.forgetArtifact(registered.id)
                try require(fm.fileExists(atPath: source.appendingPathComponent("diffusion_pytorch_model.safetensors").path), "forget deleted volume source")
                print("PASS: native bookmark/volume identity recovered changed mount; originals preserved")
            } else {
                throw NSError(domain: "ExternalModelChecks", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unknown check mode"])
            }
            return
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        #if !ENGINE_CHECKS
        try ModelTensorCompatibilityChecks.run(root: root)
        if CommandLine.arguments.contains("--schema-only") {
            print("PASS: complete model schema suite (native bookmark/store tests run in wrapper and CI)")
            return
        }
        try ModelProvenanceChecks.run(root: root)
        try folderReconnectChecks(root)
        try slotFillingChecks(root)
        try await slotFillingCancellationChecks(root)
        #endif
        try ownedDeletionChecks(root)
        try finderMetadataReplayChecks(root)
        try await storeLockChecks(root)
        let source = root.appendingPathComponent("disk/model")
        let moved = root.appendingPathComponent("renamed-share/model")
        try fixture(source)
        try fm.createDirectory(at: AppPaths.models, withIntermediateDirectories: true)
        let index = root.appendingPathComponent("connections.json")
        let store = ExternalModelStore.shared
        let canonical = AppPaths.models.appendingPathComponent(ImportableComponent.vae.relPath)
        let found = try ModelImportService.scanSources(folder: source, externalStore: store).found.first.unwrap("source not found")
        let registered = try store.registerArtifact(found.component, source: found.sourceURL)
        try require(!fm.fileExists(atPath: canonical.path), "link import copied or materialized source")
        let resolved = try store.resolve(canonical: canonical)

        try require(resolved?.path == source.path, "resolve linked source: \(resolved?.path ?? "nil") != \(source.path)")
        try require(try store.registerArtifact(.vae, source: source).id == registered.id, "reimport duplicated connection")
        let restart = ExternalModelStore(modelsRoot: AppPaths.models, index: index, forbiddenRoots: [AppPaths.models])
        try require(try restart.resolve(canonical: canonical)?.path == source.path, "restart lost connection")
        print("PASS: import without copy, persisted restart, idempotent registration")
        #if ENGINE_CHECKS
        ModelRegistry.customModelsDirectory = AppPaths.models
        TextEncoderModelDownloader.customModelsDirectory = AppPaths.models
        Flux2ModelDownloader.externalModelResolver = { try restart.resolve(canonical: $0) }
        TextEncoderModelDownloader.externalModelResolver = { try restart.resolve(canonical: $0) }
        try require(Flux2ModelDownloader.findModelPath(for: .vae(.standard))?.path == source.path, "engine VAE lookup bypassed source")
        let engineVAE = try await Flux2ModelDownloader().download(.vae(.standard))
        try require(engineVAE.path == source.path, "engine downloader did not return external source")
        try fails({ try Flux2ModelDownloader.delete(.vae(.standard)) }, with: CocoaError(.fileWriteNoPermission), "engine delete accepted external source")
        print("PASS: actual engine VAE lookup/download/delete uses read-only resolver")
        #endif

        let savedConfig = try Data(contentsOf: source.appendingPathComponent("config.json"))
        try fm.removeItem(at: source.appendingPathComponent("config.json"))
        try fails({ _ = try restart.resolve(canonical: canonical) }, with: ExternalModelError.incomplete, "missing file accepted")
        #if ENGINE_CHECKS
        try require(!Flux2ModelDownloader.isDownloaded(.vae(.standard)), "engine reports incomplete external source as installed")
        do {
            _ = try await Flux2ModelDownloader().download(.vae(.standard))
            throw NSError(domain: "ExternalModelChecks", code: 4)
        } catch ExternalModelError.incomplete { }
        try require(!fm.fileExists(atPath: canonical.path), "failed engine load created download destination")
        print("PASS: engine blocks incomplete external source before download fallback")
        #endif
        try savedConfig.write(to: source.appendingPathComponent("config.json"))
        let weight = source.appendingPathComponent("diffusion_pytorch_model.safetensors")
        let savedManifest = try ExternalModelValidation.manifest(at: source, component: .vae)
        let weightHandle = try FileHandle(forWritingTo: weight)
        let weightSize = try weightHandle.seekToEnd()
        try weightHandle.truncate(atOffset: weightSize - 1)
        try weightHandle.close()
        try fails({ _ = try restart.resolve(canonical: canonical) }, with: ExternalModelError.incomplete, "truncated weights accepted")
        try ModelTensorFixtures.weights(at: weight, component: .vae)
        var changedConfig = ModelTensorFixtures.config(for: .vae)
        changedConfig["fixture_revision"] = 2
        try JSONSerialization.data(withJSONObject: changedConfig).write(to: source.appendingPathComponent("config.json"))
        try fails({ _ = try restart.resolve(canonical: canonical) }, with: ExternalModelError.changed, "changed source accepted")
        try savedConfig.write(to: source.appendingPathComponent("config.json"))
        print("PASS: missing JSON, truncated weights, changed manifest, restore")

        // Simulate an unavailable volume without depending on an actual disk/share or bookmark search.
        let offline = ExternalModelStore(modelsRoot: AppPaths.models, index: index, forbiddenRoots: [AppPaths.models],
            resolveBookmark: { _ in throw ExternalModelError.unavailable })
        try fm.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.moveItem(at: source, to: moved)
        try fails({ _ = try offline.resolve(canonical: canonical) }, with: ExternalModelError.unavailable, "offline source treated as local missing model")
        try require(fm.fileExists(atPath: index.path), "offline source lost registry")
        try fm.moveItem(at: moved, to: source)
        try require(try offline.resolve(canonical: canonical)?.path == source.path, "reconnect same mount")
        try fm.moveItem(at: source, to: moved)
        let remount = ExternalModelStore(modelsRoot: AppPaths.models, index: index, forbiddenRoots: [AppPaths.models], resolveBookmark: { _ in moved })
        try require(try remount.resolve(canonical: canonical)?.path == moved.path, "bookmark remount")
        try require(try remount.artifacts().first { $0.id == registered.id }?.source.path == moved.path, "remount was not persisted")
        try offline.relocateArtifact(registered.id, to: moved)
        try require(try offline.resolve(canonical: canonical)?.path == moved.path, "manual Locate")
        print("PASS: unavailable/reconnected source, changed mount via bookmark, Locate, persistence")

        let wrong = root.appendingPathComponent("wrong-model")
        try fixture(wrong)
        try weights(wrong.appendingPathComponent("diffusion_pytorch_model.safetensors"), elements: 8)
        let firstMissingTensor = ModelTensorFixtures.tensors(for: .vae).keys.filter { $0 != "bn.num_batches_tracked" }.sorted().first!
        do {
            try offline.relocateArtifact(registered.id, to: wrong)
            try require(false, "Locate silently substituted model")
        } catch let error as ModelTensorCompatibility.Failure where error.detail == "missing \(firstMissingTensor)" { }
        try require(try offline.resolve(canonical: canonical)?.path == moved.path, "failed Locate damaged existing connection")
        try require(offline.protects(moved.deletingLastPathComponent()), "cleanup can delete source")
        try fails({ try offline.removeManagedItem(at: moved.deletingLastPathComponent()) }, with: CocoaError(.fileWriteNoPermission), "cleanup removed connected source")
        try require(fm.fileExists(atPath: moved.path), "protected cleanup damaged original")
        try require(!offline.protects(root.appendingPathComponent("unrelated")), "unrelated cleanup blocked")
        try offline.forgetArtifact(registered.id)
        try require(try ExternalModelValidation.manifest(at: moved, component: .vae) == savedManifest, "disconnect modified originals")
        print("PASS: wrong Locate rollback, cleanup protection, disconnect preserves originals")

        // Official BFL 4B and 9B single files map to distinct BF16 slots.
        for (name, expected) in [("4b", ImportableComponent.transformer4BBF16), ("9b", .transformer9B), ("base-4b", .transformer4BBase)] {
            let folder = root.appendingPathComponent("bfl-" + name)
            try ModelTensorFixtures.write(at: folder, component: expected)
            let item = try ModelImportService.scanSources(folder: folder, externalStore: offline).found.first.unwrap("official BFL layout not recognized")
            try require(item.component == expected, "BFL layout put in wrong slot")
            let artifact = try offline.registerArtifact(item.component, source: item.sourceURL)
            try require(try offline.resolve(canonical: AppPaths.models.appendingPathComponent(expected.relPath))?.path == folder.path, "BFL external connection")
            #if ENGINE_CHECKS
            let variant: ModelRegistry.TransformerVariant = expected == .transformer4BBF16 ? .klein4B_bf16
                : expected == .transformer4BBase ? .klein4B_base_bf16 : .klein9B_bf16
            try require(Flux2ModelDownloader.findModelPath(for: .transformer(variant))?.path == folder.path, "engine BFL transformer slot mismatch")
            let loaded = try await Flux2ModelDownloader().download(.transformer(variant))
            try require(loaded.path == folder.path, "engine transformer copied external weights")
            #endif
            try offline.forgetArtifact(artifact.id)
        }
        print("PASS: official BFL 4B BF16 / 9B / 4B Base layouts in distinct slots")

        // Legacy dangling links survive catalog refresh; remove only removes the link.
        try fm.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: canonical, withDestinationURL: source)
        let legacy = try offline.artifacts().first { $0.component == .vae }.unwrap("offline legacy link not adopted")
        try require(legacy.id == "legacy-vae", "legacy record identity changed")
        try require(try fm.destinationOfSymbolicLink(atPath: canonical.path) == source.path, "offline legacy link swept")
        try offline.relocateArtifact(legacy.id, to: moved)
        try offline.forgetArtifact(legacy.id)
        try require(try offline.artifacts().isEmpty, "legacy link re-adopted after removal")
        try require(fm.fileExists(atPath: moved.path), "legacy disconnect removed original")
        print("PASS: legacy dangling-link migration and safe removal")

        // HF-style blob symlinks are protected even outside the model directory.
        let snapshot = root.appendingPathComponent("hub/repo/snapshot")
        let blobs = root.appendingPathComponent("hub/repo/blobs")
        try fixture(snapshot)
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent("weights")
        try fm.moveItem(at: snapshot.appendingPathComponent("diffusion_pytorch_model.safetensors"), to: blob)
        try fm.createSymbolicLink(at: snapshot.appendingPathComponent("diffusion_pytorch_model.safetensors"), withDestinationURL: blob)
        let linked = try offline.registerArtifact(.vae, source: snapshot)
        try require(offline.protects(blobs), "cleanup does not protect HF blob dependency")
        try offline.forgetArtifact(linked.id)
        try require(fm.fileExists(atPath: blob.path), "disconnect deleted blob")
        let forbidden = ExternalModelStore(modelsRoot: AppPaths.models, index: root.appendingPathComponent("forbidden.json"), forbiddenRoots: [blobs])
        try fails({ _ = try forbidden.registerArtifact(.vae, source: snapshot) }, with: ExternalModelError.unsafeSource, "source with app-owned dependency accepted")
        print("PASS: HF snapshot/blob protection, forbidden dependency")

        // Exercise both overload paths and both text-encoder families with sparse synthetic layouts.
        for component in [ImportableComponent.qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit, .qwenVLM35, .qwenVLM358bit] {
            let folder = root.appendingPathComponent(component.rawValue)
            try ModelTensorFixtures.write(at: folder, component: component)
            let item = try ModelImportService.scanSources(folder: folder, externalStore: offline).found.first.unwrap("encoder not recognized")
            try require(item.component == component, "encoder placed in wrong slot")
            let artifact = try offline.registerArtifact(item.component, source: item.sourceURL)
            #if ENGINE_CHECKS
            let qwenVariants: [ImportableComponent: Qwen3Variant] = [.qwen4B: .qwen3_4B_8bit, .qwen4B4bit: .qwen3_4B_4bit,
                .qwen8B: .qwen3_8B_8bit, .qwen8B4bit: .qwen3_8B_4bit]
            let visionVariant: Qwen35Variant = component == .qwenVLM358bit ? .qwen35_4B_8bit : .qwen35_4B_4bit
            let result: URL
            if let variant = qwenVariants[component] {
                try require(TextEncoderModelDownloader.findQwen3ModelPath(for: variant)?.path == folder.path, "Qwen3 external lookup")
                result = try await TextEncoderModelDownloader().downloadQwen3(variant: variant)
            } else {
                try require(TextEncoderModelDownloader.findQwen35ModelPath(for: visionVariant)?.path == folder.path, "Qwen3.5 external lookup")
                result = try await TextEncoderModelDownloader().downloadQwen35(variant: visionVariant)
            }
            try require(result.path == folder.path, "encoder download copied external weights")
            try fm.removeItem(at: folder.appendingPathComponent("model.safetensors"))
            do {
                if let variant = qwenVariants[component] { _ = try await TextEncoderModelDownloader().downloadQwen3(variant: variant) }
                else { _ = try await TextEncoderModelDownloader().downloadQwen35(variant: visionVariant) }
                throw NSError(domain: "ExternalModelChecks", code: 5)
            } catch ExternalModelError.incomplete { }
            #else
            try fm.removeItem(at: folder.appendingPathComponent("model.safetensors"))
            try fails({ _ = try offline.resolve(canonical: AppPaths.models.appendingPathComponent(component.relPath)) }, with: ExternalModelError.incomplete, "incomplete encoder accepted")
            #endif
            try offline.forgetArtifact(artifact.id)
        }
        print("PASS: all six Qwen3/Qwen3.5 variants, distinct slots and missing-weight refusal")

        // An index cannot reference ../outside files; a malformed header cannot allocate arbitrarily.
        let qwen = root.appendingPathComponent("qwen")
        try ModelTensorFixtures.write(at: qwen, component: .qwen4B)
        let shard = qwen.appendingPathComponent("model-00001-of-00001.safetensors")
        try fm.moveItem(at: qwen.appendingPathComponent("model.safetensors"), to: shard)
        let map = ModelTensorFixtures.tensors(for: .qwen4B).mapValues { _ in shard.lastPathComponent }
        try JSONSerialization.data(withJSONObject: ["weight_map": map]).write(to: qwen.appendingPathComponent("model.safetensors.index.json"))
        _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B)
        try Data("{\"weight_map\":{\"weight\":\"../outside.safetensors\"}}".utf8).write(to: qwen.appendingPathComponent("model.safetensors.index.json"))
        try fails({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B) }, with: ExternalModelError.incomplete, "index traversal accepted")
        try Data(repeating: 255, count: 8).write(to: moved.appendingPathComponent("diffusion_pytorch_model.safetensors"))
        try fails({ _ = try ExternalModelValidation.manifest(at: moved, component: .vae) }, with: ExternalModelError.incomplete, "unbounded header accepted")
        try Data("broken".utf8).write(to: index)
        try require(offline.protects(root.appendingPathComponent("anything")), "corrupt registry allowed cleanup")
        try fails({ _ = try offline.resolve(canonical: canonical) }, with: ExternalModelError.registry, "corrupt registry allowed fallback")
        print("PASS: sharded index, traversal rejection, invalid header, corrupt registry fails closed")

        // Repeated source checks reuse the manifest while every file keeps
        // its stat identity; an in-place same-size change with the old mtime is still re-read.
        let encoder = root.appendingPathComponent("cache/qwen")
        try ModelTensorFixtures.write(at: encoder, component: .qwen4B4bit)
        let tokenizer = encoder.appendingPathComponent("tokenizer.json")
        let large = Data(("{\"vocab\":\"" + String(repeating: "a", count: 48 << 20) + "\"}").utf8)
        try large.write(to: tokenizer)
        let cacheStore = ExternalModelStore(modelsRoot: root.appendingPathComponent("cache/models"),
            index: root.appendingPathComponent("cache/connections.json"), forbiddenRoots: [])
        let cached = try cacheStore.registerArtifact(.qwen4B4bit, source: encoder)
        var started = Date()
        _ = try cacheStore.resolveArtifact(cached.id)
        let cold = Date().timeIntervalSince(started)
        started = Date()
        for _ in 0..<5 { _ = try cacheStore.resolveArtifact(cached.id) }
        let warm = Date().timeIntervalSince(started) / 5
        try require(warm * 10 < cold, "repeated source check re-read the manifest (cold \(cold) s, warm \(warm) s)")
        let modified = try fm.attributesOfItem(atPath: tokenizer.path)[.modificationDate] as! Date
        var altered = large
        altered[altered.count - 3] = UInt8(ascii: "b")
        try altered.write(to: tokenizer)
        try fm.setAttributes([.modificationDate: modified], ofItemAtPath: tokenizer.path)
        try fails({ _ = try cacheStore.resolveArtifact(cached.id) }, with: ExternalModelError.changed, "cached manifest hid a same-size change")
        try large.write(to: tokenizer)
        _ = try cacheStore.resolveArtifact(cached.id)
        // Clear cache and disconnecting the source evict the folder's cached manifest: the next
        // check reads the folder again (a re-read costs a fraction of the first cold read).
        func timed(_ body: () throws -> Void) rethrows -> TimeInterval { let t = Date(); try body(); return Date().timeIntervalSince(t) }
        ExternalModelValidation.evictCachedManifests()
        let afterClear = try timed { _ = try cacheStore.resolveArtifact(cached.id) }
        try require(afterClear * 10 > cold, "Clear cache kept the cached manifest (\(afterClear) s vs cold \(cold) s)")
        // The cache is per process: a second registry connected to the same folder shows whether
        // disconnecting it in the first one evicted the folder's manifest.
        let observer = ExternalModelStore(modelsRoot: root.appendingPathComponent("cache/observer-models"),
            index: root.appendingPathComponent("cache/observer.json"), forbiddenRoots: [])
        let observed = try observer.registerArtifact(.qwen4B4bit, source: encoder)
        _ = try observer.resolveArtifact(observed.id)
        let observedWarm = try timed { _ = try observer.resolveArtifact(observed.id) }
        try cacheStore.forgetArtifact(cached.id)
        let afterForget = try timed { _ = try observer.resolveArtifact(observed.id) }
        try require(observedWarm * 10 < cold && afterForget * 10 > cold,
            "disconnecting a source kept its cached manifest (warm \(observedWarm) s, after \(afterForget) s, cold \(cold) s)")
        print("PASS: repeated source checks reuse the manifest (cold \(Int(cold * 1000)) ms, warm \(Int(warm * 1000)) ms); same-size change with restored mtime detected; Clear cache and disconnect evict it")
        try shutdownDuringImportCheck(root)
    }
}

extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw NSError(domain: "ExternalModelChecks", code: 3, userInfo: [NSLocalizedDescriptionKey: message]) }
        return value
    }
}
