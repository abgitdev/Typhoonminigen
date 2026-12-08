import SwiftUI
import AppKit
import CryptoKit
import Flux2Core
import FluxTextEncoders

// Explicit fixtures replace app startup, paths, account and defaults. No production data or GPU work.
enum AppPaths {
    static var appSupport: URL { URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath() }
    static var models: URL { appSupport.appendingPathComponent("managed") }
}
extension Bundle {
    static var module: Bundle {
        ProcessInfo.processInfo.environment["TYPHOON_MODEL_SETUP_RESOURCES"]
            .flatMap { Bundle(url: URL(fileURLWithPath: $0)) } ?? .main
    }
}
extension ExternalModelStore {
    static let shared = ExternalModelStore(modelsRoot: AppPaths.models, index: AppPaths.appSupport.appendingPathComponent("sources.json"), forbiddenRoots: [AppPaths.models], resolveBookmark: { _ in throw ExternalModelError.unavailable })
}
@MainActor enum DescribeService {
    static var chosen: ImportableComponent = .qwenVLM35
    static var variant: VisionModelCatalog.Option { VisionModelCatalog.option(for: chosen)! }
    static func setPreferred(_ component: ImportableComponent) { chosen = component }
}
@MainActor @Observable final class ModelsViewModel {
    let setup = ModelSetupController()
    var hfToken = ""
    var tokenSaved = false
    var lastAction: ActionMessage?
    func persistToken() {}
}
extension AppAppearance { static let shared = AppAppearance(defaults: ModelSetupChecks.defaults) }

@main struct ModelSetupChecks {
    static let suite = "org.typhoon.model-setup-checks.\(UUID().uuidString)"
    @MainActor static let defaults: UserDefaults = {
        if Bundle.main.bundleIdentifier == suite { return .standard }
        guard let store = UserDefaults(suiteName: suite) else {
            preconditionFailure("Could not open fixture preferences.")
        }
        return store
    }()
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw NSError(domain: "ModelSetupChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func fails<E: Error & Equatable>(_ body: () throws -> Void, with expected: E, _ message: String) throws {
        do { try body() }
        catch let error as E where error == expected { return }
        catch { try require(false, "\(message): \(error)"); return }
        try require(false, message)
    }
    static func fixture(_ component: ImportableComponent, _ name: String) throws -> URL {
        let url = AppPaths.appSupport.appendingPathComponent("originals").appendingPathComponent(name)
        try ModelTensorFixtures.write(at: url, component: component)
        return url
    }


    static func discardChecks() async throws {
        let fm = FileManager.default
        let library = AppPaths.appSupport.appendingPathComponent("discard-workspace")
        let destination = library.appendingPathComponent("destination")
        let index = library.appendingPathComponent("sources.json")
        let journalURL = library.appendingPathComponent("jobs.json")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let store = ExternalModelStore(modelsRoot: library.appendingPathComponent("Models"),
                                       index: index, forbiddenRoots: [])
        let journal = ModelSetupStateStore(url: journalURL)
        let installer = ModelInstallService(stateStore: journal, sources: store)
        try store.initializeDownloadRegistry()
        let libraryBinding = try journal.libraryBinding()
        let chosen = try ModelStorageLocation(url: destination)
        let revision = String(repeating: "a", count: 40)
        let file = ModelDownloadFile(path: "vae/config.json", size: 10, sha256: String(repeating: "b", count: 64), gitSHA1: nil)
        func makeJob(_ state: ModelDownloadJob.State = .paused) -> ModelDownloadJob {
            ModelDownloadJob(id: UUID(), component: .vae, destination: chosen, revision: revision,
                             files: [file], state: state, progress: 0.4)
        }
        func folder(_ job: ModelDownloadJob, final: Bool = false) -> URL {
            job.destination.url.appendingPathComponent(final ? "Typhoon Models" : ".typhoon-downloads")
                .appendingPathComponent(final ? job.folderName : job.id.uuidString)
        }
        func stage(_ job: ModelDownloadJob, final: Bool = false, writeBinding: Bool = true) throws -> URL {
            let url = folder(job, final: final)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(job.id.uuidString.utf8).write(to: url.appendingPathComponent(".typhoon-owner"))
            if writeBinding {
                try JSONEncoder().encode(libraryBinding).write(to: url.appendingPathComponent(ModelInstallService.libraryMarker))
            }
            try Data([1, 2, 3]).write(to: url.appendingPathComponent(file.name))
            return url
        }
        func save(_ job: ModelDownloadJob) throws {
            _ = try journal.update { $0.jobs = [job] }
        }
        func discard(_ job: ModelDownloadJob) async throws -> (state: ModelSetupStateStore.State, keptFolders: [URL]) {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            let result = try await installer.discard(job.id, lease: lease)
            return (result.state, result.keptFolders)
        }
        func expectRefused<E: Error & Equatable>(_ job: ModelDownloadJob, _ expected: E, _ description: String) async throws {
            do { _ = try await discard(job) }
            catch let error as E where error == expected { return }
            catch { try require(false, "\(description): \(error)"); return }
            try require(false, description)
        }
        // Every entry under the destination, by lstat identity, without following links.
        func fingerprint() throws -> [String] {
            try fm.subpathsOfDirectory(atPath: destination.path).sorted().map { path in
                let attributes = try fm.attributesOfItem(atPath: destination.appendingPathComponent(path).path)
                return "\(path)|\(attributes[.systemFileNumber] ?? 0)|\(attributes[.size] ?? 0)|\(attributes[.modificationDate] ?? 0)"
            }
        }
        // An unproven folder: the job leaves the list, every file stays, and the job is saved
        // again for the next hostile state.
        func expectKept(_ job: ModelDownloadJob, _ description: String) async throws {
            let before = try fingerprint()
            let result = try await discard(job)
            try require(!result.state.jobs.contains { $0.id == job.id } && !result.keptFolders.isEmpty,
                        "\(description): the job was not dropped with its folders kept")
            try require(try fingerprint() == before, "\(description): files changed")
            try save(job)
        }

        let fresh = makeJob()
        try save(fresh)
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        SyntheticTransferProtocol.set(get: 404)
        do {
            _ = try await installer.install(fresh, token: nil) { _, _ in }
            try require(false, "fixture transfer unexpectedly completed")
        } catch ResumableDownloadError.http(404, _) { }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        let freshMarker = folder(fresh).appendingPathComponent(ModelInstallService.libraryMarker)
        let freshBinding = try JSONDecoder().decode(ModelSetupStateStore.LibraryBinding.self, from: Data(contentsOf: freshMarker))
        try require(freshBinding == libraryBinding, "a new stage was not bound to its journal library")
        let freshResult = try await discard(fresh)
        try require(freshResult.state.jobs.isEmpty && freshResult.keptFolders.isEmpty && !fm.fileExists(atPath: folder(fresh).path),
                    "the library could not discard the folder created by its installer")

        let paused = makeJob()
        try save(paused)
        let partial = try stage(paused)
        let identity = ResumableDownloader.DownloadIdentity(repo: paused.component.repo, revision: revision,
                                                           path: file.path, size: file.size)
        let transfer = partial.appendingPathComponent(".transfers/" + identity.key)
        try fm.createDirectory(at: transfer, withIntermediateDirectories: true)
        try Data([9]).write(to: transfer.appendingPathComponent(file.name + ".part"))
        try (Data([0x00, 0x00, 0x00, 0x01, 0x42, 0x75, 0x64, 0x31]) + Data(repeating: 0, count: 24))
            .write(to: partial.appendingPathComponent(".DS_Store"))
        try (Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]) + Data(repeating: 0, count: 18))
            .write(to: transfer.appendingPathComponent("._" + file.name + ".part"))
        let neighbor = try stage(makeJob())
        let afterPaused = try await discard(paused)
        try require(afterPaused.state.jobs.isEmpty && afterPaused.keptFolders.isEmpty && !fm.fileExists(atPath: partial.path)
                    && fm.fileExists(atPath: neighbor.path), "discard touched another job or retained the paused job")

        let failed = makeJob(.failed)
        try save(failed)
        let staged = try stage(failed)
        let promoted = try stage(failed, final: true)
        let afterFailed = try await discard(failed)
        try require(afterFailed.state.jobs.isEmpty && afterFailed.keptFolders.isEmpty
                    && !fm.fileExists(atPath: staged.path) && !fm.fileExists(atPath: promoted.path),
                    "failed job left unregistered post-rename files")

        let anotherLibrary = library.appendingPathComponent("other-library")
        try fm.createDirectory(at: anotherLibrary, withIntermediateDirectories: false)
        let otherJournal = ModelSetupStateStore(url: anotherLibrary.appendingPathComponent("jobs.json"))
        let otherBinding = try otherJournal.libraryBinding()
        let foreign = makeJob()
        try save(foreign)
        let foreignStage = try stage(foreign)
        let foreignFinal = try stage(foreign, final: true)
        for folder in [foreignStage, foreignFinal] {
            try JSONEncoder().encode(otherBinding).write(to: folder.appendingPathComponent(ModelInstallService.libraryMarker))
        }
        let foreignResult = try await discard(foreign)
        try require(foreignResult.state.jobs.isEmpty && foreignResult.keptFolders.map(\.path) == [foreignStage.path, foreignFinal.path],
                    "copied journal did not report both folders owned by another library")
        for folder in [foreignStage, foreignFinal] {
            try require(try Data(contentsOf: folder.appendingPathComponent(file.name)) == Data([1, 2, 3]),
                        "another library's files were removed")
        }

        let legacyExternal = makeJob()
        try save(legacyExternal)
        let legacyExternalFolder = try stage(legacyExternal, writeBinding: false)
        let legacyResult = try await discard(legacyExternal)
        try require(legacyResult.state.jobs.isEmpty && legacyResult.keptFolders.map(\.path) == [legacyExternalFolder.path],
                    "legacy external folder was not reported")
        try require(try Data(contentsOf: legacyExternalFolder.appendingPathComponent(file.name)) == Data([1, 2, 3]),
                    "legacy external files were changed")

        try fm.createDirectory(at: store.modelsRoot, withIntermediateDirectories: false)
        var legacyPrivate = makeJob()
        legacyPrivate.destination = try ModelStorageLocation(url: store.modelsRoot)
        try save(legacyPrivate)
        let legacyPrivateFolder = try stage(legacyPrivate, writeBinding: false)
        let privateResult = try await discard(legacyPrivate)
        try require(privateResult.state.jobs.isEmpty && privateResult.keptFolders.isEmpty
                    && !fm.fileExists(atPath: legacyPrivateFolder.path), "private legacy job was retained")

        var queued = makeJob(.queued)
        try save(queued)
        try await expectRefused(queued, AppOperationGate.AdmissionError.busy, "queued job discarded without first pausing")
        queued.state = .paused
        try save(queued)
        let afterQueue = try await discard(queued)
        try require(afterQueue.state.jobs.isEmpty, "paused never-started job retained")

        var hostile = makeJob(.downloading)
        let victim = try stage(hostile)
        let marker = victim.appendingPathComponent(".typhoon-owner")
        let partialFile = victim.appendingPathComponent(file.name)
        try save(hostile)
        try await expectRefused(hostile, AppOperationGate.AdmissionError.busy, "active journal job discarded")
        hostile.state = .paused
        try save(hostile)
        do {
            let inUse = try ModelFileTree.Directory(path: victim)
            try inUse.lockForDownload()
            try await expectRefused(hostile, StoredPath.Failure.busy, "another install held the job directory")
            withExtendedLifetime(inUse) {}
        }
        let validJournal = try Data(contentsOf: journalURL)
        let validRegistry = try Data(contentsOf: index)
        for broken in [Data(), Data("{".utf8), Data("{\"version\":99,\"records\":[]}".utf8)] {
            try broken.write(to: index)
            try await expectRefused(hostile, ExternalModelError.registry, "damaged or future registry allowed discard")
        }
        try fm.removeItem(at: index)
        try await expectRefused(hostile, ExternalModelError.registry, "missing registry allowed discard")
        try validRegistry.write(to: index)
        let duplicate = Data(("{\"version\":1," + String(decoding: validJournal, as: UTF8.self).dropFirst()).utf8)
        for broken in [Data(), Data("{".utf8), Data("{\"version\":99,\"jobs\":[]}".utf8), duplicate] {
            try broken.write(to: journalURL)
            try await expectRefused(hostile, ExternalModelError.registry, "damaged or future journal allowed discard")
        }
        try fm.removeItem(at: journalURL)
        try await expectRefused(hostile, ExternalModelError.registry, "missing journal allowed discard")
        try validJournal.write(to: journalURL)
        var wrongVolume = hostile
        wrongVolume.destination.volumeID = UUID().uuidString
        try save(wrongVolume)
        do {
            _ = try await discard(wrongVolume)
            try require(false, "discard accepted a different volume")
        } catch ModelSetupError.destination { }
        try require(try journal.read().jobs == [wrongVolume], "discard dropped an unavailable job")
        try save(hostile)

        try fm.removeItem(at: marker)
        try fm.createSymbolicLink(at: marker, withDestinationURL: neighbor.appendingPathComponent(".typhoon-owner"))
        try await expectKept(hostile, "symbolic owner marker")
        try fm.removeItem(at: marker)
        try Data("another job".utf8).write(to: marker)
        try await expectKept(hostile, "foreign marker")
        try fm.removeItem(at: marker)
        try await expectKept(hostile, "missing marker")
        try Data(hostile.id.uuidString.utf8).write(to: marker)

        let added = victim.appendingPathComponent("personal.txt")
        try Data("personal".utf8).write(to: added)
        try await expectKept(hostile, "unexpected payload")
        try fm.removeItem(at: added)
        let unrelated = victim.appendingPathComponent("._unrelated")
        let finder = victim.appendingPathComponent(".DS_Store")
        try Data([7]).write(to: unrelated)
        try await expectKept(hostile, "unrelated AppleDouble sidecar")
        try fm.removeItem(at: unrelated)
        let plainSidecar = victim.appendingPathComponent("._" + file.name)
        try Data("notes".utf8).write(to: plainSidecar)
        try await expectKept(hostile, "a \"._\" file without the AppleDouble header")
        try fm.removeItem(at: plainSidecar)
        try fm.createSymbolicLink(at: finder, withDestinationURL: partialFile)
        try await expectKept(hostile, "symlinked Finder metadata")
        try fm.removeItem(at: finder)
        try fm.linkItem(at: neighbor.appendingPathComponent(file.name), to: finder)
        try await expectKept(hostile, "hard-linked Finder metadata")
        try fm.removeItem(at: finder)
        try fm.createDirectory(at: finder, withIntermediateDirectories: false)
        try await expectKept(hostile, "directory named like Finder metadata")
        try fm.removeItem(at: finder)
        try fm.removeItem(at: partialFile)
        try fm.createSymbolicLink(at: partialFile, withDestinationURL: neighbor.appendingPathComponent(file.name))
        try await expectKept(hostile, "nested symlink")
        try fm.removeItem(at: partialFile)
        try Data([1, 2, 3]).write(to: partialFile)

        let staging = victim.deletingLastPathComponent()
        let moved = destination.appendingPathComponent("moved-staging")
        try fm.moveItem(at: staging, to: moved)
        try fm.createSymbolicLink(at: staging, withDestinationURL: moved)
        try await expectKept(hostile, "symlinked staging parent")
        try fm.removeItem(at: staging)
        try fm.moveItem(at: moved, to: staging)
        try fm.moveItem(at: victim, to: moved)
        try fm.createSymbolicLink(at: victim, withDestinationURL: moved)
        try await expectKept(hostile, "symlinked staging item")
        try fm.removeItem(at: victim)
        try fm.moveItem(at: moved, to: victim)

        let registeredFolder = folder(hostile, final: true)
        try ModelTensorFixtures.write(at: registeredFolder, component: .vae)
        try Data(hostile.id.uuidString.utf8).write(to: registeredFolder.appendingPathComponent(".typhoon-owner"))
        let registered = try store.registerArtifact(.vae, source: registeredFolder, owned: true)
        try await expectKept(hostile, "registered final folder")
        try require(try store.resolveArtifact(registered.id).path == registeredFolder.path,
                    "discard damaged a registered folder")
        try require(try Data(contentsOf: partialFile) == Data([1, 2, 3]), "refused discard changed staged data")
        try store.forgetArtifact(registered.id)
        try fm.removeItem(at: registeredFolder)

        // Simulate the final two unlinks around a crash using the plan schema.
        let snapshot = try ModelFileTree.Directory(path: victim).snapshot()
        let binding = ModelFileTree.Identity(try ModelFileTree.Directory(path: library).info)
        let volume = try ExternalModelStore.deletionVolume(at: library)
        hostile.pendingDiscard = .init(library: binding, libraryVolume: volume, volume: volume, trees: [snapshot, nil])
        var stale = hostile
        stale.state = .queued
        try JSONEncoder().encode(ModelSetupStateStore.State(jobs: [stale])).write(to: journalURL, options: .atomic)
        try require(try journal.read().jobs.first?.pendingDiscard == nil, "stale discard blocked a resumed job")
        try journal.update { _ in }
        let rewritten = try JSONDecoder().decode(ModelSetupStateStore.State.self, from: Data(contentsOf: journalURL))
        try require(rewritten.jobs.first?.pendingDiscard == nil, "stale discard survived a journal write")
        try save(hostile)
        try fm.removeItem(at: partialFile)
        try fm.removeItem(at: victim.appendingPathComponent(ModelInstallService.libraryMarker))
        try fm.removeItem(at: marker)
        try fm.moveItem(at: victim, to: moved)
        try fm.createDirectory(at: victim, withIntermediateDirectories: false)
        try await expectKept(hostile, "replacement directory after a saved plan")
        try fm.removeItem(at: victim)
        try fm.moveItem(at: moved, to: victim)
        // A folder the saved plan never listed, created by an older build after a downgrade.
        let unplanned = folder(hostile, final: true)
        try fm.createDirectory(at: unplanned, withIntermediateDirectories: true)
        try await expectKept(hostile, "folder newer than the saved plan")
        try fm.removeItem(at: unplanned)
        let afterRetry = try await discard(hostile)
        try require(afterRetry.state.jobs.isEmpty && !fm.fileExists(atPath: victim.path), "discard retry stranded its original job")
        try require(try Data(contentsOf: neighbor.appendingPathComponent(file.name)) == Data([1, 2, 3]), "other library payload changed")
        print("PASS: discard stages, final recovery, queued/active state, journal and registry checks, same volume, no-follow ownership, directory lock and retry")
    }

    @MainActor static func main() async {
        if CommandLine.arguments.last == "window-free" {
            do { try await run() }
            catch { print("FAIL: \(error)"); exit(1) }
        } else {
            runWithAppKit()
        }
    }

    @MainActor private static func runWithAppKit() {
        Task { @MainActor in
            do {
                try await run()
                if CommandLine.arguments.last != "live" { exit(0) }
            } catch {
                print("FAIL: \(error)"); exit(1)
            }
        }
        NSApplication.shared.run()
    }

    static func checkImportBounds(store: ExternalModelStore, destination: ModelStorageLocation) throws {
        let fm = FileManager.default
        var failures: [String] = []
        func record(_ ok: Bool, _ name: String) {
            print("\(ok ? "PASS" : "FAIL"): \(name)")
            if !ok { failures.append(name) }
        }
        let limit = 4 * 1024 * 1024
        for component in [ImportableComponent.qwen4B4bit, .vae, .transformer4BBF16] {
            let source = try fixture(component, "bounded-json-" + component.rawValue)
            let name = component == .transformer4BBF16 ? "model_index.json" : "config.json"
            let file = source.appendingPathComponent(name)
            let original = try Data(contentsOf: file)
            var padded = original
            padded.append(Data(repeating: 32, count: limit - original.count))
            try padded.write(to: file)
            record(ModelImportService.identify(source) == component, "config/index accepts valid JSON at 4 MiB boundary")
            padded.append(32); try padded.write(to: file)
            record(ModelImportService.identify(source) == nil, "config/index rejects valid JSON above 4 MiB")
            var invalid = false
            do { _ = try ExternalModelValidation.manifest(at: source, component: component) }
            catch { invalid = true }
            record(invalid, "model validation rejects oversized config/index")
            try original.write(to: file)
        }
        // No payload in the cyclic fixture: a copy that follows the link creates directories
        // until the OS path limit, so a failing run cannot multiply model weight files.
        let cyclic = AppPaths.appSupport.appendingPathComponent("cyclic-copy")
        try fm.createDirectory(at: cyclic, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: cyclic.appendingPathComponent("loop"), withDestinationURL: cyclic)
        let found = FoundComponent(component: .vae, sourceURL: cyclic, sizeBytes: 0)
        var cycleMessage: String?
        do { _ = try ModelImportService.copyArtifact(found, destination: destination, store: store) }
        catch { cycleMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        record(cycleMessage == "The model folder contains a directory link cycle. Remove the cyclic link and try again.",
            "cyclic directory copy fails with bounded traversal error")
        let staging = try destination.resolve().appendingPathComponent(".typhoon-imports")
        record(try fm.contentsOfDirectory(atPath: staging.path).isEmpty,
            "refused cyclic copy removes staging")
        record((try? fm.destinationOfSymbolicLink(atPath: cyclic.appendingPathComponent("loop").path)) != nil,
            "refused cyclic copy preserves original link")
        let deep = try fixture(.vae, "deep-copy")
        var nested = deep
        for _ in 0..<65 {
            nested.appendPathComponent("d")
            try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        }
        var depthMessage: String?
        do {
            _ = try ModelImportService.copyArtifact(.init(component: .vae, sourceURL: deep,
                sizeBytes: 0), destination: destination, store: store)
        } catch { depthMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
        record(depthMessage == "The model folder exceeds safe copy limits. Choose a single model component folder and try again.",
            "directory depth guard rejects excessive nesting")
        record(try fm.contentsOfDirectory(atPath: staging.path).isEmpty, "depth refusal removes staging")

        let linked = try fixture(.vae, "file-link-copy")
        let weight = linked.appendingPathComponent("diffusion_pytorch_model.safetensors")
        let blob = AppPaths.appSupport.appendingPathComponent("synthetic-weight-blob")
        try fm.moveItem(at: weight, to: blob)
        try fm.createSymbolicLink(at: weight, withDestinationURL: blob)
        let sharedDirectory = linked.appendingPathComponent("metadata")
        try fm.createDirectory(at: sharedDirectory, withIntermediateDirectories: false)
        try Data("synthetic".utf8).write(to: sharedDirectory.appendingPathComponent("note.txt"))
        try fm.createSymbolicLink(at: linked.appendingPathComponent("metadata-alias"), withDestinationURL: sharedDirectory)
        let copied = try ModelImportService.copyArtifact(.init(component: .vae, sourceURL: linked,
            sizeBytes: 0), destination: destination, store: store)
        let copiedWeight = copied.source.appendingPathComponent(weight.lastPathComponent)
        record((try? fm.destinationOfSymbolicLink(atPath: copiedWeight.path)) == nil && fm.fileExists(atPath: copiedWeight.path),
            "HF file symlink copies materialize weights")
        record(fm.fileExists(atPath: copied.source.appendingPathComponent("metadata-alias/note.txt").path),
            "noncyclic directory alias remains copyable within shared limits")
        record((try? fm.destinationOfSymbolicLink(atPath: weight.path)) != nil && fm.fileExists(atPath: blob.path),
            "copy preserves original HF blob and link")
        try require(failures.isEmpty, failures.joined(separator: "; "))
    }

    @MainActor static func run() async throws {
        setbuf(stdout, nil)
        defer { defaults.removePersistentDomain(forName: suite) }
        // window-free: every functional check except the editor-offer window snapshots,
        // the MLX pipeline preflight and the final renders (runnable without graphics/models).
        let windowFree = CommandLine.arguments.last == "window-free"
        try await visionSelection()
        try await downloadDestinationChecks()
        if !windowFree { try await objectSelectionEditorOfferChecks() }
        let fm = FileManager.default, store = ExternalModelStore.shared
        let vae = try fixture(.vae, "shared-vae")
        let transformer = try fixture(.transformer4BBF16, "4b-transformer")
        let q4 = try fixture(.qwen4B4bit, "encoder-q4")
        let q8 = try fixture(.qwen4B, "encoder-q8")
        _ = try store.registerArtifact(.vae, source: vae)
        // Restore the v1 schema and ID fallback before checking the first v2 write.
        let index = AppPaths.appSupport.appendingPathComponent("sources.json")
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        var records = old["records"] as! [[String: Any]]
        try require(records.count == 1 && records[0]["artifactID"] != nil, "unexpected v2 seed record")
        records[0].removeValue(forKey: "artifactID")
        records[0].removeValue(forKey: "preferred")
        old["records"] = records
        old["version"] = 1
        let oldBytes = try JSONSerialization.data(withJSONObject: old)
        try oldBytes.write(to: index)
        let t = try store.registerArtifact(.transformer4BBF16, source: transformer)
        let four = try store.registerArtifact(.qwen4B4bit, source: q4)
        let eight = try store.registerArtifact(.qwen4B, source: q8)
        try require(try Data(contentsOf: index.appendingPathExtension("v1-backup")) == oldBytes, "v1 backup missing")
        let selection = try ModelsLibrary.selection(tier: .klein4B, quality: .better)
        try require(selection.vae.id == "legacy-vae", "v1 VAE identity changed")
        try require(selection.encoder.id == four.id, "8-bit overrode 4-bit")
        let paths = try ModelsLibrary.resolve(selection)
        try require(paths.textEncoder.path == q4.path && paths.transformer.path == transformer.path && paths.vae.path == vae.path, "wrong explicit model set")
        let moved = q8.appendingPathExtension("offline")
        try fm.moveItem(at: q8, to: moved)
        _ = try ModelsLibrary.resolve(selection)
        try fails({ _ = try ModelsLibrary.selection(tier: .klein4B, quality: .best) }, with: ExternalModelError.unavailable, "selected offline encoder allowed")
        try require(try store.artifacts().contains { $0.id == eight.id }, "offline source lost")
        let alternative = try fixture(.qwen4B4bit, "alternate-q4")
        let alt = try store.registerArtifact(.qwen4B4bit, source: alternative)
        try store.selectArtifact(alt.id)
        try require(try ModelsLibrary.resolve(selection).textEncoder.path == q4.path, "queued selection followed UI switch")
        try require(try ModelsLibrary.selection(tier: .klein4B, quality: .better).encoder.id == alt.id, "new selection ignored alternative")
        try require(try store.registerArtifact(.qwen4B4bit, source: alternative).id == alt.id, "duplicate import")
        let encoded = try JSONEncoder().encode(selection)
        try require(try JSONDecoder().decode(ModelBundleSelection.self, from: encoded) == selection, "recipe identities lost")
        try store.forgetArtifact(alt.id)
        try require(fm.fileExists(atPath: alternative.path), "original deleted")
        try store.selectArtifact(four.id)
        try require(t.id != four.id, "artifact collision")
        print("PASS: v1 backup, independent artifact IDs, exact 4-bit, offline unused source, queue snapshot, recipe roundtrip, original preserved")

        let scans = ModelImportService.scanSources(folder: q4.deletingLastPathComponent(), externalStore: store)
        try require(scans.found.filter { $0.component == .qwen4B4bit }.count == 2, "scan discarded alternative")
        let destinationURL = AppPaths.appSupport.appendingPathComponent("destination")
        try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let destination = try ModelStorageLocation(url: destinationURL)
        try fails({ _ = try ModelImportService.copyArtifact(scans.found.first { $0.component == .vae }!, destination: ModelStorageLocation(url: vae), store: store) }, with: ExternalModelError.unsafeSource, "recursive self-copy allowed")
        let copy = try ModelImportService.copyArtifact(scans.found.first { $0.component == .vae }!, destination: destination, store: store)
        try require(copy.owned == true && copy.source != vae, "copy ownership or location")
        try store.forgetArtifact(copy.id)
        try require(fm.fileExists(atPath: vae.path) && fm.fileExists(atPath: copy.source.path), "forget erased payload")
        let refusal = RegistryWriteRefusal()
        let refusalRoot = AppPaths.appSupport.appendingPathComponent("registry-refusal")
        try fm.createDirectory(at: refusalRoot, withIntermediateDirectories: true)
        let refusalDestination = try ModelStorageLocation(url: refusalRoot)
        let refusalStore = ExternalModelStore(modelsRoot: refusalRoot.appendingPathComponent("managed"),
            index: refusalRoot.appendingPathComponent("sources.json"), forbiddenRoots: [], writeCheckpoint: refusal.check)
        let foundVAE = scans.found.first { $0.component == .vae }!
        refusal.set("before-registry-write")
        for _ in 0..<2 {
            try fails({ _ = try ModelImportService.copyArtifact(foundVAE, destination: refusalDestination, store: refusalStore) },
                with: ExternalModelError.registry, "registry refusal was accepted")
            try require(try fm.contentsOfDirectory(atPath: refusalRoot.appendingPathComponent("Typhoon Models").path).isEmpty,
                "failed copy left an unregistered final folder")
            try require(try fm.contentsOfDirectory(atPath: refusalRoot.appendingPathComponent(".typhoon-imports").path).isEmpty,
                "failed copy left a staging folder")
            try require(fm.fileExists(atPath: vae.path), "failed copy changed original model")
        }
        refusal.set("after-registry-write")
        let committedCopy = try ModelImportService.copyArtifact(foundVAE, destination: refusalDestination, store: refusalStore)
        refusal.set(nil)
        try require(try refusalStore.artifacts().contains { $0.id == committedCopy.id }, "committed copy lost on acknowledgement failure")
        try require(fm.fileExists(atPath: committedCopy.source.path), "registered copy was rolled back")
        print("PASS: refused registry writes roll back only new copies; committed record and original preserved")
        try checkImportBounds(store: store, destination: destination)

        let journal = ModelSetupStateStore(url: AppPaths.appSupport.appendingPathComponent("jobs.json"))
        let file = ModelDownloadFile(path: "model.bin", size: 3, sha256: SHA256.hash(data: Data([1,2,3])).map { String(format: "%02x", $0) }.joined(), gitSHA1: nil)
        let job = ModelDownloadJob(id: UUID(), component: .vae, destination: destination, revision: String(repeating: "a", count: 40), files: [file], state: .paused, progress: 0.5)
        try journal.update { $0.jobs = [job]; $0.destination = destination; $0.qualities = ["klein4B":"better"] }
        let restored = try ModelSetupStateStore(url: AppPaths.appSupport.appendingPathComponent("jobs.json")).read()
        try require(restored.jobs.first?.id == job.id && restored.jobs.first?.progress == 0.5, "queue not persisted")
        try Data([1,2,3]).write(to: destinationURL.appendingPathComponent(file.name))
        try ModelInstallService.verify([file], at: destinationURL)
        try Data([1,2,4]).write(to: destinationURL.appendingPathComponent(file.name))
        try fails({ try ModelInstallService.verify([file], at: destinationURL) }, with: ModelSetupError.checksum(file.name), "same-size corruption accepted")
        var wrongVolume = destination; wrongVolume.bookmark = nil; wrongVolume.volumeID = "unmounted-fixture-volume"
        try fails({ _ = try wrongVolume.resolve() }, with: ModelSetupError.destination, "wrong volume accepted")
        print("PASS: multiple source scan, copy ownership, persisted queue/destination, checksum corruption, wrong volume")
        let installer = ModelInstallService(stateStore: journal, sources: store)
        try await segmentationModelChecks(installer: installer, store: store, destination: destination)
        let payloadFiles = try ["config.json", "diffusion_pytorch_model.safetensors"].map { name -> ModelDownloadFile in
            let data = try Data(contentsOf: vae.appendingPathComponent(name))
            return ModelDownloadFile(path: name, size: Int64(data.count), sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), gitSHA1: nil)
        }
        let resumed = ModelDownloadJob(id: UUID(), component: .vae, destination: destination, revision: String(repeating: "b", count: 40), files: payloadFiles, state: .paused, progress: 0.8)
        let stage = destinationURL.appendingPathComponent(".typhoon-downloads").appendingPathComponent(resumed.id.uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(resumed.id.uuidString.utf8).write(to: stage.appendingPathComponent(".typhoon-owner"))
        // A staging folder this library created; older unbound staging is covered in copiedLibraryInstallChecks.
        try JSONEncoder().encode(journal.libraryBinding()).write(to: stage.appendingPathComponent(ModelInstallService.libraryMarker))
        for file in payloadFiles { try fm.copyItem(at: vae.appendingPathComponent(file.name), to: stage.appendingPathComponent(file.name)) }
        let installed = try await installer.install(resumed, token: nil, progress: { _, _ in })
        try require(installed.owned == true && installed.revision == resumed.revision, "install provenance lost")
        try require(ExternalModelStore.contains(destinationURL, installed.source), "install left chosen destination")
        try require(!fm.fileExists(atPath: stage.path), "staging not atomically finalized")
        let recovered = try await installer.install(resumed, token: nil, progress: { _, _ in })
        try require(recovered.id == installed.id, "recovery duplicated installed artifact")
        let missingConfig = installed.source.appendingPathComponent("config.json")
        try fm.removeItem(at: missingConfig)
        SyntheticTransferProtocol.reset(try Data(contentsOf: vae.appendingPathComponent("config.json")), etag: "\"fixture-repair\"")
        let repaired = try await installer.install(resumed, token: nil, progress: { _, _ in })
        try require(repaired.id == installed.id && fm.fileExists(atPath: missingConfig.path), "Resume did not repair missing finalized file")
        try require(SyntheticTransferProtocol.requests.count == 1 && SyntheticTransferProtocol.requests[0].url?.lastPathComponent == "config.json",
            "Resume fetched more than the missing owned file")
        try ModelInstallService.verify(payloadFiles, at: repaired.source)
        print("PASS: ordinary missing finalized file repaired by Resume; valid weights reused")
        let probeJournal = ModelSetupStateStore(url: AppPaths.appSupport.appendingPathComponent("restart.json"))
        var interrupted = resumed; interrupted.state = .verifying
        try probeJournal.update { $0.jobs = [interrupted] }
        let controller = ModelSetupController(sources: store, preferences: probeJournal)
        controller.refresh()
        for _ in 0..<100 where !controller.loaded { try await Task.sleep(for: .milliseconds(20)) }
        try require(controller.jobs.first?.state == .paused && controller.activeJobID == nil, "interrupted queue automatically restarted")
        print("PASS: real install finalization, immutable revision/checksums, destination containment, post-rename recovery, interrupted job paused")
        controller.scanResults = scans.found
        controller.artifacts = try store.artifacts().map { ModelArtifactStatus(record: $0, available: true, problem: nil) }
        try require(controller.suggestedImports(for: [.qwen4B4bit]).first == scans.found.first { $0.sourceURL.lastPathComponent == "encoder-q4" }?.id, "rescan replaced chosen source")
        for tier in ModelTier.allCases {
            for quality in tier.qualityPresets {
                let components = ModelSetupCatalog.generation(tier, quality)
                try require(components.count == 3 && components[2] == .vae, "generation includes optional files")
                try require(components[1].precision == (tier.qualitySpec(for: quality).encoder == .mlx4bit ? "MLX 4-bit" : "MLX 8-bit"), "precision mapping mismatch")
            }
        }
        let canonical = AppPaths.models.appendingPathComponent(ImportableComponent.qwen4B4bit.relPath)
        try fm.createDirectory(at: canonical.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: q4, to: canonical)
        try store.adoptManagedFolders()
        try require(store.protects(AppPaths.models), "ordinary cleanup may erase owned source")
        try require(!store.protects(AppPaths.models, includingOwnedModels: true), "explicit internal wipe blocked by owned weights")
        try require(store.protects(vae, includingOwnedModels: true), "explicit wipe may erase external original")
        try store.adoptManagedFolders()
        try require(try store.artifacts().filter { $0.source.path == canonical.path }.count == 1, "managed adoption not idempotent")
        let managed = try store.artifacts().first { $0.source.path == canonical.path }!
        try store.forgetArtifact(managed.id)
        try store.adoptManagedFolders()
        try require(try !store.artifacts().contains { $0.id == managed.id }, "removed managed connection resurrected")
        try require(fm.fileExists(atPath: canonical.path), "disconnect erased managed payload")
        print("PASS: planner dependency table, rescan preserves selection, idempotent managed adoption, explicit cleanup respects ownership")
        try await independentFolders()
        try await folderSearchReadiness()
        try await folderSearchUIChecks()
        try await replaceGonePartChecks()
        try await DownloadChecks.run(at: AppPaths.appSupport)
        try await discardChecks()
        try await discardConfirmationChecks()
        try await linkedLibraryChecks()
        try await copiedLibraryInstallChecks()
        try await ownedConnectionChecks()
        try await quitCancelsDownload()
        try await relocateRunsOffMain()
        try failedPartChecks()
        try storedQualityChecks()

        if windowFree { return }
        // The actual pipeline accepts the explicit source set without discovering/downloading alternatives.
        let pipeline = Flux2Pipeline(model: .klein4B, quantization: .balanced, modelPaths: paths)
        try await pipeline.loadModels()
        try fm.moveItem(at: q4, to: q4.appendingPathExtension("offline"))
        let unavailable = Flux2Pipeline(model: .klein4B, quantization: .balanced, modelPaths: paths)
        do { try await unavailable.loadModels(); try require(false, "pipeline accepted offline paths") }
        catch Flux2Error.modelNotLoaded { }
        try fm.moveItem(at: q4.appendingPathExtension("offline"), to: q4)
        print("PASS: real pipeline explicit file preflight, unavailable selection fails before download")
        if CommandLine.arguments.last == "network-metadata" {
            for component in ImportableComponent.allCases where !component.isGated {
                let prepared = try await installer.prepare(component, destination: destination, token: nil)
                try require(prepared.files.contains { $0.name.hasSuffix(".safetensors") }, "weight missing in manifest")
                print("PASS: live public metadata \(component.rawValue), \(prepared.files.count) files, pinned revision and hashes")
            }
        }
        if CommandLine.arguments.last != "checks-only" { try await render(store: store, journal: journal, job: job) }
        if CommandLine.arguments.last == "live" { live(store: store, journal: journal, job: job) }
    }

    static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The rung Models keeps is used only when the tier offers it; an unreadable preference
    /// file is reported, so the caller can keep its own last rung instead of a default.
    @MainActor static func storedQualityChecks() throws {
        let saved = try ModelsLibrary.preferences.read().qualities
        defer { _ = try? ModelsLibrary.preferences.update { $0.qualities = saved } }
        try ModelsLibrary.preferences.update { $0.qualities = [:] }
        try require(try ModelsLibrary.storedQuality(tier: .klein4B) == .low
                    && ModelsLibrary.storedQuality(tier: .klein9B) == .standard, "unset rung changed")
        try ModelsLibrary.preferences.update { $0.qualities[ModelTier.klein9B.rawValue] = QualityPreset.best.rawValue }
        try require(try ModelsLibrary.storedQuality(tier: .klein9B) == .best, "stored 9B Best not used")
        for unoffered in [QualityPreset.low.rawValue, QualityPreset.compact.rawValue, "unknown"] {
            try ModelsLibrary.preferences.update { $0.qualities[ModelTier.klein9B.rawValue] = unoffered }
            try require(try ModelsLibrary.storedQuality(tier: .klein9B) == ModelTier.klein9B.defaultQuality,
                        "a rung the tier does not offer (\(unoffered)) was used")
        }
        let maintenance = try AppOperationGate.shared.beginMaintenance()
        var unreadable = false
        do { _ = try ModelsLibrary.storedQuality(tier: .klein9B) } catch { unreadable = true }
        maintenance.finish()
        try require(unreadable, "unreadable preferences looked like a stored rung")
        print("PASS: stored Models rung validated against the tier; unreadable preferences reported")
    }

    /// Edit image, Region and Generate warnings name which of the three parts cannot be used;
    /// queue and engine callers keep the plain store error their offline decisions match on.
    @MainActor static func failedPartChecks() throws {
        let fm = FileManager.default
        let editParts: [(ModelTier, QualityPreset, [ImportableComponent])] = [
            (.klein9B, .compact, [.transformer9B, .qwen8B4bit, .vae]),
            (.klein4B, .better, [.transformer4BBF16, .qwen4B4bit, .vae]),
        ]
        for (tier, quality, expected) in editParts {
            let root = AppPaths.appSupport.appendingPathComponent("failed-part-" + tier.rawValue)
            let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
                index: root.appendingPathComponent("sources.json"), forbiddenRoots: [],
                resolveBookmark: { _ in throw ExternalModelError.unavailable })
            let parts = ModelSetupCatalog.generation(tier, quality)
            try require(parts == expected, "\(tier.rawValue) edit parts changed")
            // Each part without any source keeps its own named "Prepare … in Models" message.
            var sources: [URL] = []
            for part in parts {
                try fails({ _ = try ModelsLibrary.selection(tier: tier, quality: quality, store: store, namingFailedPart: true) },
                          with: ModelSetupError.missing(part.displayName), "\(part.rawValue) without a source lost its own named message")
                let source = try fixture(part, "failed-part-\(tier.rawValue)-\(part.rawValue)")
                _ = try store.registerArtifact(part, source: source)
                sources.append(source)
            }
            let restored = try ModelsLibrary.selection(tier: tier, quality: quality, store: store, namingFailedPart: true)
            for (part, source) in zip(parts, sources) {
                let away = source.appendingPathExtension("away")
                try fm.moveItem(at: source, to: away)
                do {
                    _ = try ModelsLibrary.selection(tier: tier, quality: quality, store: store, namingFailedPart: true)
                    try require(false, "an unavailable \(part.rawValue) was accepted")
                } catch let error as ModelPartUnavailableError {
                    let text = error.localizedDescription
                    try require(error.component == part && (error.underlying as? ExternalModelError) == .unavailable
                        && text.contains(part.roleTitle) && text.contains(part.displayName)
                        && text.contains(ExternalModelError.unavailable.localizedDescription),
                        "the warning did not name \(part.rawValue): \(text)")
                }
                try fails({ _ = try ModelsLibrary.selection(tier: tier, quality: quality, store: store) },
                          with: ExternalModelError.unavailable, "queue selection lost the plain store error")
                // A Remix pins its saved selection; the same warning names the part it cannot resolve.
                do {
                    _ = try ModelsLibrary.resolve(restored, store: store, namingFailedPart: true)
                    try require(false, "a pinned selection with an unavailable \(part.rawValue) was accepted")
                } catch let error as ModelPartUnavailableError {
                    try require(error.component == part && error.localizedDescription.contains(part.displayName),
                                "the pinned selection's warning did not name \(part.rawValue)")
                }
                try fails({ _ = try ModelsLibrary.resolve(restored, store: store) },
                          with: ExternalModelError.unavailable, "queue resolve lost the plain store error")
                try fm.moveItem(at: away, to: source)
                _ = try ModelsLibrary.selection(tier: tier, quality: quality, store: store, namingFailedPart: true)
                _ = try ModelsLibrary.resolve(restored, store: store, namingFailedPart: true)
            }
        }
        print("PASS: Klein 4B and 9B edit parts: a missing or unavailable image model, text encoder or VAE is named, also for a pinned selection; all available resolves; queue errors unchanged")
    }

    /// Quit cancels a stalled model download at once and
    /// keeps a resumable partial; a public repository never receives the Hugging Face token.
    @MainActor static func quitCancelsDownload() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("quit-download")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
            index: root.appendingPathComponent("sources.json"), forbiddenRoots: [],
            resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let target = root.appendingPathComponent("destination")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let destination = try ModelStorageLocation(url: target)
        let vae = try fixture(.vae, "quit-vae")
        let config = try Data(contentsOf: vae.appendingPathComponent("config.json"))
        let weights = try Data(contentsOf: vae.appendingPathComponent("diffusion_pytorch_model.safetensors"))
        let files = [("config.json", config), ("diffusion_pytorch_model.safetensors", weights)].map {
            ModelDownloadFile(path: $0.0, size: Int64($0.1.count), sha256: hex($0.1), gitSHA1: nil)
        }
        let job = ModelDownloadJob(id: UUID(), component: .vae, destination: destination,
            revision: String(repeating: "f", count: 40), files: files, state: .queued, progress: 0)
        // Only config.json travels through the stalled transport; the weights are already staged.
        let stage = target.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(job.id.uuidString.utf8).write(to: stage.appendingPathComponent(".typhoon-owner"))
        try weights.write(to: stage.appendingPathComponent("diffusion_pytorch_model.safetensors"))
        let journal = ModelSetupStateStore(url: root.appendingPathComponent("setup.json"))
        try journal.update { $0.jobs = [job] }
        SyntheticTransferProtocol.reset(config, etag: "\"quit-fixture\"")
        SyntheticTransferProtocol.set(stall: 8)
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.tokenProvider = { "fixture-token" }
        setup.refresh()
        let identity = ResumableDownloader.DownloadIdentity(repo: ImportableComponent.vae.repo, revision: job.revision!,
            path: "config.json", size: Int64(config.count))
        let part = stage.appendingPathComponent(".transfers").appendingPathComponent(identity.key).appendingPathComponent("config.json.part")
        for _ in 0..<500 where (try? Data(contentsOf: part))?.count != 8 { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.activeJobID == job.id && SyntheticTransferProtocol.requests.count == 1 && (try? Data(contentsOf: part)) == config.prefix(8),
            "stalled fixture download did not start: \(setup.jobs.map(\.state)) \(setup.message ?? "")")
        try require(SyntheticTransferProtocol.requests[0].value(forHTTPHeaderField: "Authorization") == nil,
            "public repository received the Hugging Face token")
        // The fixture transfer never finishes on its own, so only cancellation can end the
        // worker (and release its operation lease in its defer). Assert that state, with a
        // generous deadline for a loaded machine, not a duration or the process-wide counter.
        setup.cancelForTermination()
        for _ in 0..<500 where setup.activeJobID != nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.activeJobID == nil, "quit did not cancel a stalled model download")
        try require(setup.jobs.first?.state == .paused && (try? Data(contentsOf: part)) == config.prefix(8),
            "cancelled download lost its resumable partial")
        try await settle(setup)
        SyntheticTransferProtocol.reset(config, etag: "\"quit-fixture\"")
        setup.resume(setup.jobs[0])
        try await settleDownload(setup)
        let requests = SyntheticTransferProtocol.requests
        try require(setup.jobs.first?.state == .complete && requests.count == 1
            && requests[0].value(forHTTPHeaderField: "Range") == "bytes=8-"
            && requests[0].value(forHTTPHeaderField: "Authorization") == nil,
            "resume after quit did not continue the kept partial")
        // The installed model holds only model files, no downloader bookkeeping.
        let installed = try fm.contentsOfDirectory(atPath: target.appendingPathComponent("Typhoon Models").appendingPathComponent(job.folderName).path)
        try require(Set(installed) == [".typhoon-owner", "config.json", "diffusion_pytorch_model.safetensors"],
            "installed model contains download bookkeeping: \(installed.sorted())")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: quit cancels a stalled download, drains its lease, keeps a resumable partial; public repo gets no token")
    }

    /// Locate on a verified source rehashes off the main actor.
    @MainActor static func relocateRunsOffMain() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("relocate")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
            index: root.appendingPathComponent("sources.json"), forbiddenRoots: [],
            resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let original = try fixture(.vae, "relocate-vae")
        let record = try store.registerArtifact(.vae, source: original)
        try store.verifyArtifact(record.id, catalog: [])
        let moved = root.appendingPathComponent("moved-vae")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.moveItem(at: original, to: moved)
        let setup = ModelSetupController(sources: store, preferences: ModelSetupStateStore(url: root.appendingPathComponent("setup.json")))
        setup.refresh(); try await settle(setup)
        guard let status = setup.artifacts.first(where: { $0.id == record.id }), !status.available else {
            try require(false, "moved verified source not reported unavailable"); return
        }
        // Locate works while other model work runs; only a running
        // Verify/Locate, which owns the single progress slot, refuses a second one.
        setup.verifyingSourceID = "another-source"
        setup.relocate(status, to: moved)
        try require(setup.verifyingSourceID == "another-source", "Locate started during another Verify/Locate")
        setup.verifyingSourceID = nil
        setup.activeJobID = UUID() // a running download
        setup.relocate(status, to: moved)
        setup.activeJobID = nil
        try require(setup.verifyingSourceID == record.id && setup.busy, "Locate refused during a download, or rehashed on the main actor")
        for _ in 0..<500 where setup.verifyingSourceID != nil { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(setup)
        try require(!setup.isError && setup.verifyingSourceID == nil, "Locate failed: \(setup.message ?? "")")
        try require(try store.resolveArtifact(record.id).resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path,
            "Locate did not reconnect the verified source")
        print("PASS: Locate of a verified source rehashes off the main actor and reconnects it")
    }

    @MainActor static func settle(_ setup: ModelSetupController) async throws {
        for _ in 0..<500 {
            if !setup.checking && !setup.scanning && !setup.importing { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(false, "model setup did not finish")
    }

    /// The Discard confirmation is decided by a read-only run of the same proof, and
    /// what it promises is what happens: deletion, or the job leaves the list and files stay.
    @MainActor static func discardConfirmationChecks() async throws {
        let fm = FileManager.default
        let library = AppPaths.appSupport.appendingPathComponent("discard-confirmation")
        let destination = library.appendingPathComponent("destination")
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let store = ExternalModelStore(modelsRoot: library.appendingPathComponent("Models"),
                                       index: library.appendingPathComponent("sources.json"), forbiddenRoots: [])
        let journalURL = library.appendingPathComponent("jobs.json")
        let journal = ModelSetupStateStore(url: journalURL)
        let installer = ModelInstallService(stateStore: journal, sources: store)
        try store.initializeDownloadRegistry()
        let binding = try journal.libraryBinding()
        let otherLibrary = library.appendingPathComponent("other-library")
        try fm.createDirectory(at: otherLibrary, withIntermediateDirectories: true)
        let otherBinding = try ModelSetupStateStore(url: otherLibrary.appendingPathComponent("jobs.json")).libraryBinding()
        let chosen = try ModelStorageLocation(url: destination)
        let file = ModelDownloadFile(path: "config.json", size: 10, sha256: String(repeating: "b", count: 64), gitSHA1: nil)
        func staged(_ binding: ModelSetupStateStore.LibraryBinding?) throws -> (ModelDownloadJob, URL) {
            let job = ModelDownloadJob(id: UUID(), component: .vae, destination: chosen, revision: String(repeating: "a", count: 40),
                                       files: [file], state: .paused, progress: 0.4)
            let url = destination.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(job.id.uuidString.utf8).write(to: url.appendingPathComponent(".typhoon-owner"))
            if let binding { try JSONEncoder().encode(binding).write(to: url.appendingPathComponent(ModelInstallService.libraryMarker)) }
            try Data([1, 2, 3]).write(to: url.appendingPathComponent(file.name))
            try journal.update { $0.jobs = [job] }
            return (job, url)
        }
        func withLease<T>(_ body: (AppOperationGate.Lease) async throws -> T) async throws -> T {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            return try await body(lease)
        }
        func snapshot(_ url: URL) throws -> ModelFileTree.Snapshot { try ModelFileTree.Directory(path: url).snapshot() }

        // A folder without this library's marker: the preview says keep, saves nothing, changes nothing.
        let (older, olderFolder) = try staged(nil)
        let olderFiles = try snapshot(olderFolder)
        let olderJournal = try Data(contentsOf: journalURL)
        let olderPreview = try await withLease { try await installer.discardPreview(older.id, lease: $0) }
        try require(olderPreview.keptFolders.map(\.path) == [olderFolder.path] && olderPreview.keptBytes == olderFiles.bytes,
                    "the preview did not report the kept folder and its size")
        try require(try Data(contentsOf: journalURL) == olderJournal && snapshot(olderFolder) == olderFiles,
                    "the preview changed the journal or the files")
        let olderResult = try await withLease { try await installer.discard(older.id, lease: $0, allowDeletion: false) }
        try require(olderResult.state.jobs.isEmpty && olderResult.keptFolders.map(\.path) == [olderFolder.path]
                    && snapshot(olderFolder) == olderFiles, "keep outcome did not drop the job and keep the files")

        // This library's own folder: the preview says delete, but a keep confirmation still keeps.
        let (own, ownFolder) = try staged(binding)
        let ownFiles = try snapshot(ownFolder)
        let ownPreview = try await withLease { try await installer.discardPreview(own.id, lease: $0) }
        try require(ownPreview.keptFolders.isEmpty && (try journal.read().jobs.first?.pendingDiscard) == nil
                    && snapshot(ownFolder) == ownFiles, "the deletion preview saved a plan or changed files")
        let kept = try await withLease { try await installer.discard(own.id, lease: $0, allowDeletion: false) }
        try require(kept.state.jobs.isEmpty && kept.keptFolders.map(\.path) == [ownFolder.path] && snapshot(ownFolder) == ownFiles,
                    "a keep confirmation deleted files")

        // A destination without folder locks: another library could be writing, so this library's own folder is kept.
        for code in [POSIXErrorCode.ENOLCK, .EOPNOTSUPP] {
            let noLocks = ModelInstallService(stateStore: journal, sources: store, lockFolder: { _ in throw POSIXError(code) })
            let (unlocked, unlockedFolder) = try staged(binding)
            let unlockedFiles = try snapshot(unlockedFolder)
            let preview = try await withLease { try await noLocks.discardPreview(unlocked.id, lease: $0) }
            let result = try await withLease { try await noLocks.discard(unlocked.id, lease: $0) }
            try require(preview.keptFolders.map(\.path) == [unlockedFolder.path] && result.state.jobs.isEmpty
                        && result.keptFolders.map(\.path) == [unlockedFolder.path] && snapshot(unlockedFolder) == unlockedFiles,
                        "Discard without folder locks did not keep (\(code))")
        }

        // A disk error stops the check: the job leaves the list, the folder is listed, and the
        // result says the check was not completed. The dropped job is flushed to disk.
        let failing = ModelInstallService(stateStore: journal, sources: store, lockFolder: { _ in throw POSIXError(.EIO) })
        let (broken, brokenFolder) = try staged(binding)
        let brokenFiles = try snapshot(brokenFolder)
        let brokenPreview = try await withLease { try await failing.discardPreview(broken.id, lease: $0) }
        let brokenResult = try await withLease { try await failing.discard(broken.id, lease: $0) }
        try require(brokenPreview.checkIncomplete && brokenPreview.keptFolders.map(\.path) == [brokenFolder.path]
                    && brokenResult.checkIncomplete && brokenResult.state.jobs.isEmpty
                    && brokenResult.keptFolders.map(\.path) == [brokenFolder.path] && snapshot(brokenFolder) == brokenFiles
                    && (try journal.read().jobs.isEmpty),
                    "a disk error during Discard was not reported as an incomplete check")

        // The marker read fails and the folder is then gone (a disk ejected mid-check): the
        // refused proof finds no folder, which is still an incomplete check, never "discarded".
        let (vanishing, vanishingFolder) = try staged(binding)
        let vanishingPath = vanishingFolder.path, awayPath = library.appendingPathComponent("ejected-" + vanishing.id.uuidString).path
        let ejecting = ModelInstallService(stateStore: journal, sources: store, lockFolder: { _ in
            try FileManager.default.removeItem(atPath: vanishingPath + "/.typhoon-owner")
            try FileManager.default.moveItem(atPath: vanishingPath, toPath: awayPath)
        })
        let ejected = try await withLease { try await ejecting.discard(vanishing.id, lease: $0) }
        try require(ejected.checkIncomplete && ejected.keptFolders.isEmpty && ejected.state.jobs.isEmpty
                    && FileManager.default.fileExists(atPath: awayPath + "/" + file.name),
                    "a refused proof that found no folder was reported as a completed discard")

        // A saved plan an older build outdated by resuming the job: the job leaves the list, files stay.
        let (outdated, staleFolder) = try staged(binding)
        var stale = outdated
        let identity = ModelFileTree.Identity(try ModelFileTree.Directory(path: library).info)
        let volume = try ExternalModelStore.deletionVolume(at: library)
        stale.pendingDiscard = .init(library: identity, libraryVolume: volume, volume: volume,
                                     trees: [try snapshot(staleFolder), nil])
        try journal.update { $0.jobs = [stale] }
        try Data([4, 5, 6, 7]).write(to: staleFolder.appendingPathComponent(file.name))
        let staleFiles = try snapshot(staleFolder)
        let staleResult = try await withLease { try await installer.discard(stale.id, lease: $0) }
        try require(staleResult.state.jobs.isEmpty && staleResult.keptFolders.map(\.path) == [staleFolder.path]
                    && snapshot(staleFolder) == staleFiles, "an outdated discard plan blocked the job or deleted files")

        // The preview promised deletion; another library's marker appeared before the real run.
        let (changed, changedFolder) = try staged(binding)
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.refresh()
        try await settle(setup)
        setup.requestDiscard(changed)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        guard let confirmation = setup.discardConfirmation, !confirmation.keepsFiles else {
            try require(false, "this library's download was not offered for deletion: \(setup.message ?? "")"); return
        }
        try JSONEncoder().encode(otherBinding).write(to: changedFolder.appendingPathComponent(ModelInstallService.libraryMarker))
        let changedFiles = try snapshot(changedFolder)
        setup.discard(confirmation)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        try require(!setup.isError && setup.jobs.isEmpty && snapshot(changedFolder) == changedFiles
                    && setup.message?.contains(L10n.tr("The app could not confirm that these files belong to this download, so it kept them.")) == true
                    && setup.message?.contains(changedFolder.path) == true
                    && setup.keptDownloads?.folders.map(\.path) == [changedFolder.path]
                    && setup.keptDownloads?.message == setup.message,
                    "a deletion the proof refused was not reported as kept: \(setup.message ?? "")")
        print("PASS: Discard preview is read-only and matches the outcome; keep confirmations never delete; outdated plans and refused proofs keep files and drop the job")
    }

    /// A library folder moved to another disk and linked back downloads as before;
    /// destructive paths still refuse to walk through the link.
    @MainActor static func linkedLibraryChecks() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("linked-library")
        let real = root.appendingPathComponent("moved-library")
        let linked = root.appendingPathComponent("library-link")
        let destination = root.appendingPathComponent("destination")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        // The library existed before the user moved it and linked it back.
        try ModelSetupStateStore(url: real.appendingPathComponent("jobs.json")).update { _ in }
        try ExternalModelStore(modelsRoot: real.appendingPathComponent("Models"), index: real.appendingPathComponent("sources.json"),
                               forbiddenRoots: []).initializeDownloadRegistry()
        try fm.createSymbolicLink(at: linked, withDestinationURL: real)
        // As in the app, the private Models folder is not a valid connected source.
        let store = ExternalModelStore(modelsRoot: linked.appendingPathComponent("Models"),
                                       index: linked.appendingPathComponent("sources.json"),
                                       forbiddenRoots: [linked.appendingPathComponent("Models")])
        let journal = ModelSetupStateStore(url: linked.appendingPathComponent("jobs.json"))
        let installer = ModelInstallService(stateStore: journal, sources: store)
        try store.initializeDownloadRegistry()
        let binding = try journal.libraryBinding()
        try require(binding.identity == ModelFileTree.Identity(try ModelFileTree.Directory(path: real).info),
                    "the library binding is not the real library folder")
        let file = ModelDownloadFile(path: "config.json", size: 10, sha256: String(repeating: "b", count: 64), gitSHA1: nil)
        let job = ModelDownloadJob(id: UUID(), component: .vae, destination: try ModelStorageLocation(url: destination),
                                   revision: String(repeating: "a", count: 40), files: [file], state: .paused, progress: 0)
        try journal.update { $0.jobs = [job] }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        SyntheticTransferProtocol.set(get: 404)
        do {
            _ = try await installer.install(job, token: nil) { _, _ in }
            try require(false, "fixture transfer unexpectedly completed")
        } catch ResumableDownloadError.http(404, _) { }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        let stage = destination.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
        let marker = try JSONDecoder().decode(ModelSetupStateStore.LibraryBinding.self,
                                              from: Data(contentsOf: stage.appendingPathComponent(ModelInstallService.libraryMarker)))
        try require(marker == binding, "a download in a linked library was not bound to the real library")
        // Discard cannot prove the library through the link: it keeps, touching only the journal.
        let before = try ModelFileTree.Directory(path: stage).snapshot()
        let lease = try AppOperationGate.shared.beginMaintenance()
        let preview = try await installer.discardPreview(job.id, lease: lease)
        let kept = try await installer.discard(job.id, lease: lease)
        lease.finish()
        try require(preview.keptFolders.map(\.path) == [stage.path] && kept.state.jobs.isEmpty
                    && kept.keptFolders.map(\.path) == [stage.path] && journal.read().jobs.isEmpty
                    && ModelFileTree.Directory(path: stage).snapshot() == before,
                    "Discard in a linked library did not keep the files and drop the job")

        // Older staging in the private Models folder, reached through the link, finishes as owned.
        let vae = try fixture(.vae, "linked-library-vae")
        let files = try ["config.json", "diffusion_pytorch_model.safetensors"].map { name -> ModelDownloadFile in
            let data = try Data(contentsOf: vae.appendingPathComponent(name))
            return ModelDownloadFile(path: name, size: Int64(data.count), sha256: hex(data), gitSHA1: nil)
        }
        try fm.createDirectory(at: real.appendingPathComponent("Models"), withIntermediateDirectories: true)
        let privateJob = ModelDownloadJob(id: UUID(), component: .vae,
            destination: try ModelStorageLocation(url: linked.appendingPathComponent("Models")),
            revision: String(repeating: "e", count: 40), files: files, state: .paused, progress: 0.9)
        let privateStage = real.appendingPathComponent("Models/.typhoon-downloads").appendingPathComponent(privateJob.id.uuidString)
        try fm.createDirectory(at: privateStage, withIntermediateDirectories: true)
        try Data(privateJob.id.uuidString.utf8).write(to: privateStage.appendingPathComponent(".typhoon-owner"))
        for file in files { try fm.copyItem(at: vae.appendingPathComponent(file.name), to: privateStage.appendingPathComponent(file.name)) }
        let installed = try await installer.install(privateJob, token: nil, progress: { _, _ in })
        let again = try await installer.install(privateJob, token: nil, progress: { _, _ in })
        try require(installed.owned == true && again.id == installed.id, "older private staging in a linked library did not finish")

        // Delete files says why it does not delete there and offers Remove connection.
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.refresh()
        try await settle(setup)
        guard let status = setup.artifacts.first(where: { $0.id == installed.id }) else { throw ExternalModelError.incomplete }
        let installedFiles = try ModelFileTree.Directory(path: installed.source).snapshot()
        setup.deleteFiles(status)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        let refusal = setup.message ?? ""
        try require(setup.isError && refusal.contains(ExternalModelError.linkedLibrary.localizedDescription)
                    && refusal.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                    && setup.canRemoveConnection(status)
                    && ModelFileTree.Directory(path: installed.source).snapshot() == installedFiles,
                    "Delete files in a linked library was not refused plainly with Remove connection: \(refusal)")
        print("PASS: a linked library opens its registry, binds and finishes downloads; Discard keeps and Delete files refuses plainly through the link")
    }

    /// Two libraries (a Migration Assistant copy or a restored backup) hold the same job.
    /// Only the library whose marker is in the staging folder may own the finished model.
    @MainActor static func copiedLibraryInstallChecks() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("copied-library-install")
        let destinationURL = root.appendingPathComponent("destination")
        try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        let destination = try ModelStorageLocation(url: destinationURL)
        let vae = try fixture(.vae, "copied-library-vae")
        let files = try ["config.json", "diffusion_pytorch_model.safetensors"].map { name -> ModelDownloadFile in
            let data = try Data(contentsOf: vae.appendingPathComponent(name))
            return ModelDownloadFile(path: name, size: Int64(data.count), sha256: hex(data), gitSHA1: nil)
        }
        func library(_ name: String) throws -> (ExternalModelStore, ModelInstallService, ModelSetupStateStore) {
            let folder = root.appendingPathComponent(name)
            try fm.createDirectory(at: folder.appendingPathComponent("Models"), withIntermediateDirectories: true)
            let store = ExternalModelStore(modelsRoot: folder.appendingPathComponent("Models"),
                index: folder.appendingPathComponent("sources.json"), forbiddenRoots: [],
                resolveBookmark: { _ in throw ExternalModelError.unavailable })
            let journal = ModelSetupStateStore(url: folder.appendingPathComponent("setup.json"))
            return (store, ModelInstallService(stateStore: journal, sources: store), journal)
        }
        let (original, originalInstaller, originalJournal) = try library("original")
        let (copy, copyInstaller, _) = try library("copy")
        func stagedJob(in location: ModelStorageLocation, binding: ModelSetupStateStore.LibraryBinding?) throws -> ModelDownloadJob {
            let job = ModelDownloadJob(id: UUID(), component: .vae, destination: location,
                revision: String(repeating: "d", count: 40), files: files, state: .paused, progress: 0.9)
            let stage = location.url.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            try Data(job.id.uuidString.utf8).write(to: stage.appendingPathComponent(".typhoon-owner"))
            if let binding {
                try JSONEncoder().encode(binding).write(to: stage.appendingPathComponent(ModelInstallService.libraryMarker))
            }
            for file in files { try fm.copyItem(at: vae.appendingPathComponent(file.name), to: stage.appendingPathComponent(file.name)) }
            return job
        }
        func expectNotDeletable(_ store: ExternalModelStore, _ record: ExternalModelStore.Record, _ description: String) throws {
            let lease = try AppOperationGate.shared.beginMaintenance()
            defer { lease.finish() }
            try fails({ try store.deleteOwnedArtifact(record.id, lease: lease) }, with: ExternalModelError.deletionProof, description)
        }

        // Staging from an older build has only the job marker, which both libraries carry.
        let older = try stagedJob(in: destination, binding: nil)
        let first = try await originalInstaller.install(older, token: nil, progress: { _, _ in })
        let second = try await copyInstaller.install(older, token: nil, progress: { _, _ in })
        try require(first.source.path == second.source.path, "the two libraries registered different folders")
        for (store, record, name) in [(original, first, "original"), (copy, second, "copy")] {
            try require(record.owned != true && record.ownedContents == nil,
                        "the \(name) library took ownership of a model built from older staging")
            try require(try store.resolveArtifact(record.id).path == record.source.path, "the connected \(name) model is unusable")
            try expectNotDeletable(store, record, "the \(name) library could delete a model built from older staging")
        }
        try ModelInstallService.verify(files, at: first.source)
        // A damaged unproven model is not moved back into staging for repair.
        let damaged = first.source.appendingPathComponent("config.json")
        let config = try Data(contentsOf: damaged)
        try Data(repeating: 0, count: config.count).write(to: damaged)
        do {
            _ = try await copyInstaller.install(older, token: nil, progress: { _, _ in })
            try require(false, "an unproven damaged model was repaired")
        } catch ModelSetupError.occupied { }
        try require(fm.fileExists(atPath: first.source.appendingPathComponent(files[1].name).path)
                    && !fm.fileExists(atPath: destinationURL.appendingPathComponent(".typhoon-downloads/" + older.id.uuidString).path),
                    "an unproven model was moved or changed")
        try config.write(to: damaged)

        // Staging with this library's marker: owned by it, refused by the copy.
        let bound = try stagedJob(in: destination, binding: originalJournal.libraryBinding())
        let ownedRecord = try await originalInstaller.install(bound, token: nil, progress: { _, _ in })
        try require(ownedRecord.owned == true && ownedRecord.ownedContents != nil, "this library's own staging was not owned")
        do {
            _ = try await copyInstaller.install(bound, token: nil, progress: { _, _ in })
            try require(false, "the copied library registered another library's model")
        } catch ModelSetupError.occupied { }
        try require(try !copy.artifacts().contains { $0.source.path == ownedRecord.source.path }, "the copy connected a foreign model")

        // An ordinary first-time download still repairs a corrupt file: its new staging holds this library's marker.
        let firstTime = ModelDownloadJob(id: UUID(), component: .vae, destination: destination,
            revision: String(repeating: "f", count: 40), files: files, state: .queued, progress: 0)
        let firstStage = destinationURL.appendingPathComponent(".typhoon-downloads").appendingPathComponent(firstTime.id.uuidString)
        SyntheticTransferProtocol.reset(Data(repeating: 9, count: Int(files[0].size)), etag: "\"first-time-corrupt\"")
        do {
            _ = try await originalInstaller.install(firstTime, token: nil, progress: { _, _ in })
            try require(false, "a corrupt first-time download was accepted")
        } catch ModelSetupError.checksum(let name) where name == files[0].name { }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        try require(!fm.fileExists(atPath: firstStage.appendingPathComponent(files[0].name).path)
                    && fm.fileExists(atPath: firstStage.appendingPathComponent(ModelInstallService.libraryMarker).path),
                    "an ordinary download did not remove its corrupt file for repair")

        // A corrupt file in older staging is not removed: the staging may be another library's.
        let corrupt = try stagedJob(in: destination, binding: nil)
        let corruptFile = destinationURL.appendingPathComponent(".typhoon-downloads").appendingPathComponent(corrupt.id.uuidString)
            .appendingPathComponent(files[0].name)
        let wrong = Data(repeating: 7, count: Int(files[0].size))
        try wrong.write(to: corruptFile)
        SyntheticTransferProtocol.reset(wrong, etag: "\"corrupt-fixture\"")
        do {
            _ = try await copyInstaller.install(corrupt, token: nil, progress: { _, _ in })
            try require(false, "a corrupt file in unproven staging was accepted")
        } catch ModelSetupError.occupied { }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        try require(fm.fileExists(atPath: corruptFile.path), "checksum repair removed a file from unproven staging")

        // The app's private Models folder keeps older staging owned.
        let privateJob = try stagedJob(in: try ModelStorageLocation(url: original.modelsRoot), binding: nil)
        let privateRecord = try await originalInstaller.install(privateJob, token: nil, progress: { _, _ in })
        try require(privateRecord.owned == true && privateRecord.ownedContents != nil, "private older staging lost ownership")
        print("PASS: older staging resumed by two libraries is connected, never owned or repaired by either; own marker and private Models still own")
    }

    @MainActor static func ownedConnectionChecks() async throws {
        let fm = FileManager.default
        let library = AppPaths.appSupport.appendingPathComponent("owned-connections")
        let models = library.appendingPathComponent("Models")
        let index = library.appendingPathComponent("sources.json")
        let destination = library.appendingPathComponent("destination")
        try fm.createDirectory(at: models, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let store = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [])
        let setup = ModelSetupController(sources: store,
                                         preferences: ModelSetupStateStore(url: library.appendingPathComponent("setup.json")))
        let source = try fixture(.vae, "owned-connection-original")
        let found = FoundComponent(component: .vae, sourceURL: source, sizeBytes: 0)
        let location = try ModelStorageLocation(url: destination)
        let missing = try ModelImportService.copyArtifact(found, destination: location, store: store)
        setup.refresh()
        try await settle(setup)
        guard let healthy = setup.selected(.vae) else { throw ExternalModelError.incomplete }
        try require(healthy.available && !setup.canRemoveConnection(healthy), "healthy owned model offered a disconnect")
        setup.sourceInUse = { $0.id == healthy.id }
        setup.deleteFiles(healthy)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.isError && setup.message == L10n.tr("This model is in use. Wait for current work to finish or free model memory, then try again.")
                    && fm.fileExists(atPath: missing.source.path), "Models deleted a source reported in use")
        setup.sourceInUse = nil

        // A user's file in the folder: named, nothing deleted, connection removal offered.
        let readme = missing.source.appendingPathComponent("README.txt")
        try Data("notes".utf8).write(to: readme)
        let unchanged = try ModelFileTree.Directory(path: missing.source).snapshot()
        setup.deleteFiles(healthy)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        let refusal = setup.message ?? ""
        try require(setup.isError && refusal.contains(ExternalModelError.unknownFile("README.txt").localizedDescription)
                    && refusal.contains(L10n.tr("No files were deleted.")) && refusal.contains(missing.source.path)
                    && refusal.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                    && setup.canRemoveConnection(healthy)
                    && ModelFileTree.Directory(path: missing.source).snapshot() == unchanged,
                    "a refused deletion did not name the user's file or say nothing was deleted: \(refusal)")
        try fm.removeItem(at: readme)
        // A passing lock conflict: nothing deleted, and no advice to disconnect.
        do {
            let held = try ModelFileTree.Directory(path: missing.source)
            try held.lockForDownload()
            let retry = ModelSetupController(sources: store,
                                             preferences: ModelSetupStateStore(url: library.appendingPathComponent("setup.json")))
            retry.refresh()
            try await settle(retry)
            guard let locked = retry.selected(.vae) else { throw ExternalModelError.incomplete }
            retry.deleteFiles(locked)
            for _ in 0..<500 where retry.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
            let busy = retry.message ?? ""
            try require(retry.isError && busy.contains(L10n.tr("No files were deleted."))
                        && busy.contains(missing.source.path)
                        && !busy.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                        && !retry.canRemoveConnection(locked) && fm.fileExists(atPath: missing.source.path),
                        "a busy folder was reported as needing disconnection: \(busy)")
            withExtendedLifetime(held) {}
        }
        // Registry held by another holder, or damaged by one byte: neither claim nor advice.
        for state in ["catalog lock held", "registry byte damaged"] {
            let retry = ModelSetupController(sources: store,
                                             preferences: ModelSetupStateStore(url: library.appendingPathComponent("setup.json")))
            retry.refresh()
            try await settle(retry)
            guard let shown = retry.selected(.vae) else { throw ExternalModelError.incomplete }
            let registry = try Data(contentsOf: index)
            var lease: StorageFileLock?
            if state == "catalog lock held" {
                lease = try StorageFileLock.acquire(at: index.appendingPathExtension("lock"), wait: false)
            } else {
                var damaged = registry
                damaged[0] = 0x00
                try damaged.write(to: index)
            }
            retry.deleteFiles(shown)
            for _ in 0..<500 where retry.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
            lease?.unlock()
            try registry.write(to: index)
            let text = retry.message ?? ""
            try require(retry.isError && !text.contains(L10n.tr("No files were deleted."))
                        && !text.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                        && !retry.canRemoveConnection(shown) && fm.fileExists(atPath: missing.source.path),
                        "\(state): an unreadable registry produced a claim or disconnect advice: \(text)")
        }
        // A disk without folder locks: a plain permanent refusal with Remove connection.
        do {
            let noLocks = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
                                             lockFolder: { _ in throw POSIXError(.ENOLCK) })
            let retry = ModelSetupController(sources: noLocks,
                                             preferences: ModelSetupStateStore(url: library.appendingPathComponent("setup.json")))
            retry.refresh()
            try await settle(retry)
            guard let shown = retry.selected(.vae) else { throw ExternalModelError.incomplete }
            retry.deleteFiles(shown)
            for _ in 0..<500 where retry.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
            let text = retry.message ?? ""
            try require(retry.isError && text.contains(ExternalModelError.cannotLock.localizedDescription)
                        && text.contains(L10n.tr("No files were deleted."))
                        && text.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                        && retry.canRemoveConnection(shown) && fm.fileExists(atPath: missing.source.path),
                        "a disk without locks gave no plain refusal and exit: \(text)")
        }
        // A link above the model folder: a plain refusal with Remove connection, nothing deleted.
        do {
            let models = missing.source.deletingLastPathComponent()
            let moved = destination.appendingPathComponent("moved-typhoon-models")
            let retry = ModelSetupController(sources: store,
                                             preferences: ModelSetupStateStore(url: library.appendingPathComponent("setup.json")))
            retry.refresh()
            try await settle(retry)
            guard let shown = retry.selected(.vae) else { throw ExternalModelError.incomplete }
            // The link appears after the model was listed (a refresh would follow it to the real folder).
            try fm.moveItem(at: models, to: moved)
            try fm.createSymbolicLink(at: models, withDestinationURL: moved)
            retry.deleteFiles(shown)
            for _ in 0..<500 where retry.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
            let text = retry.message ?? ""
            try require(retry.isError && text.contains(ExternalModelError.linkedPath.localizedDescription)
                        && text.contains(L10n.tr("No files were deleted."))
                        && text.contains(L10n.tr("Choose Remove connection to keep any remaining files and download the model again."))
                        && retry.canRemoveConnection(shown) && fm.fileExists(atPath: moved.appendingPathComponent(missing.source.lastPathComponent).path),
                        "a link above the model folder gave no plain refusal and exit: \(text)")
            try fm.removeItem(at: models)
            try fm.moveItem(at: moved, to: models)
            // The refresh after the refusal followed the link; reconnect the record to the real path.
            retry.refresh()
            try await settle(retry)
            try require(try store.artifacts().first { $0.id == shown.id }?.source.path == missing.source.path,
                        "the record did not return to the restored folder")
        }
        try fm.removeItem(at: missing.source)
        setup.refresh()
        try await settle(setup)
        guard let absent = setup.selected(.vae) else { throw ExternalModelError.incomplete }
        try require(!absent.available && setup.canRemoveConnection(absent), "absent source did not offer disconnect")
        setup.deleteFiles(absent)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(setup)
        try require(!setup.removingFiles && !setup.isError && setup.missing.contains(.vae) && setup.unavailable.isEmpty,
                    "deleting the absent source did not unblock Download missing files")
        try require(setup.message == L10n.tr("The model was removed from the list. Its files were already gone."),
                    "an absent folder was reported as deleted: \(setup.message ?? "")")

        for pending in [false, true] {
            let copied = try ModelImportService.copyArtifact(found, destination: location, store: store)
            struct Catalog: Codable { let version: Int; var records: [ExternalModelStore.Record] }
            var catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: index))
            guard let position = catalog.records.firstIndex(where: { $0.id == copied.id }),
                  let plan = copied.ownedContents else { throw ExternalModelError.registry }
            let offlineVolume = UUID().uuidString
            catalog.records[position].volumeID = offlineVolume
            if pending {
                catalog.records[position].pendingDeletion = .init(library: plan.library, libraryVolume: plan.libraryVolume,
                                                                  volume: offlineVolume, tree: plan.tree)
            }
            try JSONEncoder().encode(catalog).write(to: index, options: .atomic)
            if pending {
                let recovery = ExternalModelStore(modelsRoot: models, index: index, forbiddenRoots: [],
                    resolveBookmark: { _ in fatalError("startup tried to resolve an offline bookmark") })
                recovery.recoverPendingDeletions()
                try require(try store.artifacts().first?.pendingDeletion != nil, "startup cleared an offline plan")
            }
            setup.refresh()
            try await settle(setup)
            guard let offline = setup.selected(.vae) else { throw ExternalModelError.incomplete }
            try require(!offline.available && setup.canRemoveConnection(offline), "offline owned source had no disconnect")
            setup.forget(offline)
            try await settle(setup)
            let remaining = try ModelFileTree.Directory(path: copied.source).snapshot()
            try require(setup.missing.contains(.vae) && setup.unavailable.isEmpty && remaining == plan.tree,
                        "disconnect changed offline files or retained a blocking connection")
        }

        // An older import outside the private root: refused, located for the user, disconnectable.
        let legacyFolder = destination.appendingPathComponent("Typhoon Models/vae-" + UUID().uuidString)
        try ModelTensorFixtures.write(at: legacyFolder, component: .vae)
        let legacy = try store.registerArtifact(.vae, source: legacyFolder, owned: true)
        try store.selectArtifact(legacy.id)
        let legacyFiles = try ModelFileTree.Directory(path: legacy.source).snapshot()
        setup.refresh()
        try await settle(setup)
        guard let unproven = setup.selected(.vae), unproven.id == legacy.id else { throw ExternalModelError.incomplete }
        try require(unproven.available && !setup.canRemoveConnection(unproven), "legacy owned model offered a disconnect before a refusal")
        setup.deleteFiles(unproven)
        for _ in 0..<500 where setup.removingFiles { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(setup)
        try require(setup.isError && setup.message?.contains(legacy.source.path) == true && setup.canRemoveConnection(unproven),
                    "refused legacy deletion did not say where the files are or offer Remove connection: \(setup.message ?? "")")
        try require(try ModelFileTree.Directory(path: legacy.source).snapshot() == legacyFiles, "refused legacy deletion changed files")
        setup.forget(unproven)
        try await settle(setup)
        try require(try !store.artifacts().contains { $0.id == legacy.id }
                    && ModelFileTree.Directory(path: legacy.source).snapshot() == legacyFiles,
                    "legacy owned model could not be disconnected without touching its files")
        print("PASS: owned connection removal and absent-file deletion through Models setup")
    }

    @MainActor static func settleDownload(_ setup: ModelSetupController) async throws {
        for _ in 0..<1000 {
            if !setup.preparing && setup.activeJobID == nil && !setup.checking { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(false, "selection model download did not settle")
    }

    @MainActor static func downloadDestinationChecks() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("download-destinations")
        let original = root.appendingPathComponent("Flux 2")
        let renamed = root.appendingPathComponent("Flux 2.0")
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        let chosen = try ModelStorageLocation(url: original)
        try require(chosen.bookmark != nil, "download destination did not create a rename-tracking bookmark")
        var ordinary = chosen
        ordinary.bookmark = try original.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let journal = ModelSetupStateStore(url: root.appendingPathComponent("setup.json"))
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
            index: root.appendingPathComponent("sources.json"), forbiddenRoots: [])
        let installer = ModelInstallService(stateStore: journal, sources: store)
        let pending = ModelDownloadJob(id: UUID(), component: .vae, destination: chosen,
            revision: nil, files: [], state: .paused, progress: 0)
        try journal.update { $0.destination = chosen; $0.jobs = [pending] }
        try fm.moveItem(at: original, to: renamed)
        let refreshed = try await installer.destination(for: .vae, chosen: chosen)
        try require(refreshed.url.path == renamed.path && refreshed.relativePath?.hasSuffix("Flux 2.0") == true,
                    "renamed bookmark did not refresh URL and volume-relative destination: \(refreshed.url.path), \(refreshed.relativePath ?? "nil")")
        try require(try ordinary.resolve().path == renamed.path, "ordinary bookmark fallback lost renamed destination")
        let saved = try journal.read()
        try require(saved.destination == refreshed && saved.jobs.first?.destination == refreshed
                    && saved.jobs.first?.id == pending.id,
                    "moved destination was not persisted for the chosen folder and queued job")
        try require(refreshed.volumeID == chosen.volumeID && refreshed.bookmark != nil,
                    "destination refresh lost volume identity or bookmark")
        let alias = root.appendingPathComponent("folder-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        var throughAlias = refreshed
        throughAlias.url = alias.appendingPathComponent(renamed.lastPathComponent)
        throughAlias.bookmark = nil
        try require(try throughAlias.resolve().path == renamed.path, "metadata resolution rejected a saved directory alias")
        // A controller reopening an untouched old journal also refreshes paths.
        try journal.update { $0.destination = ordinary; $0.jobs[0].destination = ordinary }
        let reopened = ModelSetupController(sources: store, preferences: journal)
        reopened.refresh(); try await settle(reopened)
        try require(reopened.destination?.url.path == renamed.path && reopened.jobs.first?.destination.url.path == renamed.path,
                    "reopening setup displayed an obsolete renamed destination")

        let missingURL = root.appendingPathComponent("removed-destination")
        try fm.createDirectory(at: missingURL, withIntermediateDirectories: false)
        let missing = try ModelStorageLocation(url: missingURL)
        _ = try missing.resolve() // Preflight succeeded before the disk/folder disappeared.
        try fm.removeItem(at: missingURL)
        do { _ = try missing.resolve(); try require(false, "missing destination was accepted") }
        catch ModelSetupError.destination { }
        for code in [CocoaError.Code.fileReadNoSuchFile, .fileNoSuchFile] {
            let error = CocoaError(code)
            try require(missing.normalizedDownloadError(error) is ModelSetupError,
                        "post-preflight missing-folder race exposed raw Cocoa error")
            try require((refreshed.normalizedDownloadError(error) as? CocoaError)?.code == code,
                        "ordinary missing file in available download folder was masked")
        }
        try require(missing.normalizedDownloadError(CancellationError()) is CancellationError,
                    "destination race masked cancellation")
        try require((missing.normalizedDownloadError(URLError(.cancelled)) as? URLError)?.code == .cancelled,
                    "destination race masked transport cancellation")
        try require((missing.normalizedDownloadError(CocoaError(.fileWriteNoPermission)) as? CocoaError)?.code == .fileWriteNoPermission,
                    "destination race masked permission error")
        let managed = try await installer.destination(for: .sam21Tiny, chosen: missing)
        let helper = try await installer.prepare(.sam21Tiny, destination: managed, token: nil)
        try require(helper.destination.url.path == store.modelsRoot.path && !fm.fileExists(atPath: missingURL.path),
                    "optional helper inherited or recreated a missing external destination")
        let defaultManaged = try await installer.destination(for: .sam21Tiny, chosen: nil)
        try require(defaultManaged.url.path == store.modelsRoot.path,
                    "optional helper requires a generation download destination")
        let failed = ModelSetupController(sources: store, preferences: ModelSetupStateStore(url: root.appendingPathComponent("missing-setup.json")))
        failed.loaded = true; failed.destination = missing
        SyntheticTransferProtocol.offline()
        failed.downloadVisionModel(); try await settleDownload(failed)
        try require(failed.isError && failed.needsDownloadFolder
                    && failed.message == ModelSetupError.destination.localizedDescription
                    && failed.jobs.isEmpty && SyntheticTransferProtocol.requests.isEmpty,
                    "missing destination did not show Choose folder recovery before network access")
        failed.downloadObjectSelectionModel(); try await settleDownload(failed)
        try require(failed.jobs.count == 1 && failed.jobs[0].component == .sam21Tiny
                    && failed.jobs[0].destination.url.path == store.modelsRoot.path
                    && failed.destination == missing && !fm.fileExists(atPath: missingURL.path),
                    "Models optional-helper action inherited missing external storage or replaced generation storage")
        let language = L10n.preferences.selection
        defer { L10n.preferences.selection = language }
        let english = "The download folder is unavailable or is on a different disk. Reconnect it or choose its new location."
        for locale in AppLanguage.supported {
            L10n.preferences.selection = locale
            try require(locale == .en || (ModelSetupError.destination.localizedDescription != english
                        && L10n.tr("Choose folder…") != "Choose folder…"),
                        "download folder recovery is not localized for \(locale.rawValue)")
        }
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: renamed scoped/ordinary bookmark destination, persisted URL/relative metadata and queued identity, managed SAM default, missing folder localized recovery in 12 languages")
    }

    @MainActor static func objectSelectionEditorOfferChecks() async throws {
        let root = AppPaths.appSupport.appendingPathComponent("editor-selection-offer")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
            index: root.appendingPathComponent("sources.json"), forbiddenRoots: [])
        let journal = ModelSetupStateStore(url: root.appendingPathComponent("setup.json"))
        let setup = ModelSetupController(sources: store, preferences: journal)
        SyntheticTransferProtocol.offline()
        try await checkSelectionOfferAppearance(setup, expectedAvailable: false)
        try require(setup.loaded && !setup.objectSelectionModelAvailable && setup.objectSelectionDownload == nil,
                    "first editor visit did not offer the absent optional model")
        try require(setup.destination == nil && setup.jobs.isEmpty && SyntheticTransferProtocol.requests.isEmpty,
                    "opening or declining the offer downloaded files or chose storage")
        let generation = setup.generationComponents
        setup.importing = true
        setup.downloadObjectSelectionModelFromEditor()
        try require(setup.destination == nil && setup.jobs.isEmpty, "busy editor offer changed download state")
        setup.importing = false
        let maintenance = try AppOperationGate.shared.beginMaintenance()
        setup.downloadObjectSelectionModelFromEditor()
        try require(setup.destination == nil && setup.jobs.isEmpty, "offer bypassed data-maintenance admission")
        maintenance.finish()
        setup.downloadObjectSelectionModelFromEditor()
        setup.downloadObjectSelectionModelFromEditor()
        try await settleDownload(setup)
        try require(setup.destination == nil && setup.jobs.count == 1 && setup.jobs[0].destination.url.path == store.modelsRoot.path,
                    "one-click offer changed generation storage, missed managed storage or duplicated its job")
        guard let job = setup.objectSelectionDownload else { throw CocoaError(.fileReadUnknown) }
        try require(job.component == .sam21Tiny && job.state == .failed && job.message != nil,
                    "offline offer failed to retain a recoverable Models job and error")
        try require(!setup.objectSelectionModelAvailable && setup.generationComponents == generation
                    && setup.useCount == 0 && setup.includeObjectSelection == false,
                    "optional editor download changed generation configuration or required the model")
        try require(SyntheticTransferProtocol.requests.allSatisfy { $0.url?.path.contains(ModelSegmentationCatalog.repo) == true },
                    "editor offer downloaded unrelated models")
        setup.downloadObjectSelectionModelFromEditor()
        try require(setup.jobs.count == 1 && setup.activeJobID == job.id, "retry replaced the shared Models job")
        setup.pause(job)
        try await settleDownload(setup)
        try require(setup.objectSelectionDownload?.id == job.id && setup.objectSelectionDownload?.state == .paused,
                    "pause lost the resumable selection model job")
        setup.jobs[0].progress = 0.42
        try require(setup.objectSelectionDownload?.progress == 0.42, "editor progress did not follow Models progress")
        let restored = ModelSetupController(sources: store, preferences: journal)
        restored.refresh(); try await settle(restored)
        try require(restored.objectSelectionDownload?.id == job.id && restored.objectSelectionDownload?.state == .paused,
                    "editor job was not resumable in Models after reopening")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        try await renderSelectionOffer(setup, job: job)
        print("PASS: editor model offer opt-in, one-click managed destination, busy/privacy admission, no unrelated downloads, offline fallback, shared progress/pause/retry and journal recovery")
    }

    @MainActor static func checkSelectionOfferAppearance(_ setup: ModelSetupController, expectedAvailable: Bool) async throws {
        var readyCallbacks = 0
        let host = NSHostingView(rootView: ImageSelectionModelOfferView(setup: setup, onReady: { readyCallbacks += 1 }))
        host.frame = NSRect(x: 0, y: 0, width: 644, height: 190)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host; host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        for _ in 0..<250 {
            if setup.loaded && !setup.checking { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(50))
        try require(setup.loaded && !setup.checking && setup.objectSelectionModelAvailable == expectedAvailable,
                    "first editor appearance did not refresh model availability before visiting Models")
        try require(readyCallbacks == (expectedAvailable ? 1 : 0),
                    "installed selection model did not notify the open editor exactly once")
    }

    @MainActor static func renderSelectionOffer(_ setup: ModelSetupController, job: ModelDownloadJob) async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let previousLanguage = L10n.preferences.selection
        defer { L10n.preferences.selection = previousLanguage; setup.jobs = [job]; setup.activeJobID = nil }
        for language in AppLanguage.supported {
            L10n.preferences.selection = language
            try require(language == .en || L10n.tr("Better object selection") != "Better object selection",
                        "editor offer missing a localized title")
            for state in ["offer", "progress", "offline"] {
                var displayed = job
                displayed.state = state == "progress" ? .downloading : .failed
                displayed.progress = 0.42
                displayed.message = state == "progress" ? L10n.tr("Preparing…") : L10n.tr("Paused. Downloaded bytes are kept.")
                setup.jobs = state == "offer" ? [] : [displayed]
                setup.activeJobID = state == "progress" ? job.id : nil
                let view = ImageSelectionModelOfferView(setup: setup)
                    .padding(12).frame(width: 644, height: 190, alignment: .top)
                    .background(Color.fxBg).foregroundStyle(Color.fxText)
                    .preferredColorScheme(.dark)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: 644, height: 190)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host; host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(
                    to: output.appendingPathComponent("selection-\(language.rawValue)-\(state).png"))
                window.orderOut(nil)
                try await settle(setup)
            }
        }
        print("PASS: editor offer, shared download progress and offline recovery rendered at minimum editor width in 12 locales")
    }

    @MainActor static func segmentationModelChecks(installer: ModelInstallService, store: ExternalModelStore,
                                                  destination: ModelStorageLocation) async throws {
        let job = try await installer.prepare(.sam21Tiny, destination: destination, token: nil)
        try require(job.revision == ModelSegmentationCatalog.revision && job.files.count == 10
                    && job.files.reduce(Int64(0), { $0 + $1.size }) == 79_646_476,
                    "segmentation download is not pinned to the complete official package set")
        try require(Set(job.files.map(\.name)).count == 10 && job.files.allSatisfy {
            $0.name == $0.path && $0.sha256?.count == 64 && StoredPath.isRelative($0.name)
        }, "Core ML package files were flattened, duplicated or lack checksum identity")
        let notices = try destination.resolve().appendingPathComponent("isolated-sam-notices")
        try FileManager.default.createDirectory(at: notices, withIntermediateDirectories: true)
        try ModelSegmentationCatalog.installNotices(at: notices)
        try require(try String(contentsOf: notices.appendingPathComponent("LICENSE"), encoding: .utf8).contains("Apache License")
                    && String(contentsOf: notices.appendingPathComponent("SAM-NOTICE.txt"), encoding: .utf8).contains(ModelSegmentationCatalog.revision)
                    && String(contentsOf: notices.appendingPathComponent("README.md"), encoding: .utf8).contains("license: apache-2.0"),
                    "offline SAM license, attribution or model card was not installed")
        try ModelInstallService.verify([job.files.last!], at: notices)
        print("PASS: pinned model-card download plus full offline Apache license and attribution")
        let vaeFile = ModelDownloadFile(path: "vae/config.json", size: 2, sha256: nil, gitSHA1: nil)
        try require(vaeFile.name == "config.json", "nested Core ML support changed ordinary VAE download layout")
        var bad = job
        bad.files[0].relativeDestination = "../outside"
        var refused = false
        do { _ = try await installer.install(bad, token: nil, progress: { _, _ in }) }
        catch ModelSetupError.manifest { refused = true }
        try require(refused, "edited segmentation package destination reached the downloader")
        bad = job; bad.revision = String(repeating: "a", count: 40)
        refused = false
        do { _ = try await installer.install(bad, token: nil, progress: { _, _ in }) }
        catch ModelSetupError.manifest { refused = true }
        try require(refused, "unapproved segmentation model revision reached the downloader")
        let linkJob = try await installer.prepare(.sam21Tiny, destination: destination, token: nil)
        let linkRoot = try destination.resolve()
        let linkStage = linkRoot.appendingPathComponent(".typhoon-downloads").appendingPathComponent(linkJob.id.uuidString)
        try FileManager.default.createDirectory(at: linkStage, withIntermediateDirectories: true)
        try Data(linkJob.id.uuidString.utf8).write(to: linkStage.appendingPathComponent(".typhoon-owner"))
        try FileManager.default.createSymbolicLink(at: linkStage.appendingPathComponent(ModelSegmentationCatalog.packages[0]),
                                                   withDestinationURL: linkRoot)
        refused = false
        do { _ = try await installer.install(linkJob, token: nil, progress: { _, _ in }) }
        catch StoredPath.Failure.outsideRoot { refused = true }
        try require(refused, "nested package symlink escaped the owned staging directory")
        let setup = ModelSetupController(sources: store, preferences: .init(url: AppPaths.appSupport.appendingPathComponent("sam-setup.json")))
        let generation = setup.generationComponents
        setup.includeObjectSelection = true
        try require(setup.components.contains(.sam21Tiny) && setup.generationComponents == generation,
                    "optional segmentation replaced an image-generation component")
        print("PASS: pinned Core ML package set, distinct nested filenames, unchanged VAE layout, altered revision/path refusal and optional UI component")

        // Optional local fixture validates a real downloaded official package set;
        // it copies only into this check's isolated root and never performs inference.
        guard let fixturePath = ProcessInfo.processInfo.environment["TYPHOON_SEGMENTATION_FIXTURE"] else { return }
        let original = URL(fileURLWithPath: fixturePath)
        let root = try destination.resolve(), fm = FileManager.default
        let stage = root.appendingPathComponent(".typhoon-downloads").appendingPathComponent(job.id.uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data(job.id.uuidString.utf8).write(to: stage.appendingPathComponent(".typhoon-owner"))
        try JSONEncoder().encode(installer.stateStore.libraryBinding())
            .write(to: stage.appendingPathComponent(ModelInstallService.libraryMarker))
        for file in job.files {
            let target = try StoredPath.relative(file.name, in: stage)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: original.appendingPathComponent(file.path), to: target)
        }
        let installed = try await installer.install(job, token: nil, progress: { _, _ in })
        try await checkSelectionOfferAppearance(setup, expectedAvailable: true)
        try require(setup.objectSelectionModelAvailable, "completed download still offered an installed model")
        let jobsBefore = setup.jobs
        setup.downloadObjectSelectionModelFromEditor()
        try require(setup.jobs == jobsBefore, "editor downloaded an already available selection model")
        try require(installed.component == .sam21Tiny && installed.owned == true
                    && installed.revision == ModelSegmentationCatalog.revision && installed.verifiedSHA256?.count == 10,
                    "segmentation registration lost ownership, revision or checksums")
        try require(try store.resolveArtifact(installed.id) == installed.source,
                    "registered segmentation source did not resolve offline")
        let recovered = try await installer.install(job, token: nil, progress: { _, _ in })
        try require(recovered.id == installed.id, "Core ML install recovery duplicated the source")
        let metadata = installed.source.appendingPathComponent(job.files[0].name)
        let saved = try Data(contentsOf: metadata)
        try fm.removeItem(at: metadata)
        SyntheticTransferProtocol.reset(saved, etag: "\"fixture-coreml-repair\"")
        let repaired = try await installer.install(job, token: nil, progress: { _, _ in })
        try require(repaired.id == installed.id && (try Data(contentsOf: metadata)) == saved
                    && SyntheticTransferProtocol.requests.count == 1
                    && SyntheticTransferProtocol.requests[0].url?.path.hasSuffix(job.files[0].path) == true,
                    "nested package repair flattened files, refetched valid weights or changed identity")
        var altered = saved; altered[0] ^= 1; try altered.write(to: metadata)
        try fails({ _ = try store.resolveArtifact(installed.id) }, with: ExternalModelError.changed, "same-length Core ML package corruption was accepted")
        try saved.write(to: metadata)
        _ = try store.resolveArtifact(installed.id)
        try store.forgetArtifact(installed.id)
        try require(fm.fileExists(atPath: original.appendingPathComponent(job.files[0].path).path)
                    && fm.fileExists(atPath: installed.source.path), "forgetting the segmentation source removed model files")
        print("PASS: official Core ML packages install/register/resolve/recover offline; nested repair preserves identity; corruption rejected; disconnect preserves originals")
    }

    @MainActor static func visionSelection() async throws {
        let root = AppPaths.appSupport.appendingPathComponent("vision-selection")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
            index: root.appendingPathComponent("sources.json"), forbiddenRoots: [],
            resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let journal = ModelSetupStateStore(url: root.appendingPathComponent("setup.json"))
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.refresh(); try await settle(setup)
        setup.includeDescribe = true
        setup.installedMemoryGB = 64 // every size is admitted on the reference Mac
        try require(VisionModelCatalog.all.count == 6, "vision choices missing")
        try require(VisionModelCatalog.option(preferenceID: "qwen35-4b-8bit")?.component == .qwenVLM358bit,
                    "legacy VLM preference no longer decodes")
        for option in VisionModelCatalog.all {
            let folder = try fixture(option.component, "vision-" + option.preferenceID)
            try require(ModelImportService.identify(folder) == option.component, "vision size identified incorrectly")
            setup.chooseVision(option.component)
            setup.scanSource(folder, for: option.component); try await settle(setup)
            setup.confirmImport(); try await settle(setup)
            try require(setup.visionReady, "connected vision choice not ready")
            let generationBefore = setup.generationComponents
            setup.useVisionModel()
            try require(DescribeService.chosen == option.component && !setup.isError, "wrong active VLM")
            try require(setup.generationComponents == generationBefore && setup.useCount == 0,
                        "vision-only use changed generation or navigation")
            try require(try ModelsLibrary.componentURL(option.component, store: store).resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path,
                        "vision source resolved to wrong path")
            let restored = ModelSetupController(sources: store, preferences: journal)
            restored.refresh(); try await settle(restored)
            try require(restored.visionComponent == option.component, "vision selection lost after restart")
        }
        let selected = VisionModelCatalog.all.last!
        let source = try ModelsLibrary.componentURL(selected.component, store: store)
        let offline = source.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: source, to: offline)
        setup.refresh(); try await settle(setup)
        try require(!setup.visionReady && setup.visionComponent == selected.component,
                    "offline selected vision model silently fell back")
        setup.chooseVision(.qwenVLM35)
        try require(setup.visionReady, "unselected offline vision model blocks active choice")
        // On a 24 GB Mac the 27B model can be neither chosen nor activated.
        try FileManager.default.moveItem(at: offline, to: source)
        setup.refresh(); try await settle(setup)
        DescribeService.chosen = .qwenVLM35
        setup.installedMemoryGB = 24
        setup.chooseVision(.qwenVLM3827B4bit)
        try require(setup.visionComponent == .qwenVLM35 && !setup.visionFits(VisionModelCatalog.option(for: .qwenVLM3827B4bit)!),
                    "27B vision model chosen on a 24 GB Mac")
        setup.visionComponent = .qwenVLM3827B4bit // an older stored choice
        try require(setup.visionReady, "reconnected 27B fixture not ready")
        setup.useVisionModel()
        try require(setup.isError && DescribeService.chosen == .qwenVLM35, "27B vision model activated on a 24 GB Mac")
        setup.visionComponent = .qwenVLM35; setup.installedMemoryGB = 64
        print("PASS: Models refuses choosing or activating a vision model above installed memory")
        DescribeService.chosen = .qwenVLM35
        print("PASS: five VLM sizes, exact folder import/use, stable legacy IDs, persisted choice, independent generation, offline no-fallback")
    }

    @MainActor static func folderSearchReadiness() async throws {
        let root = AppPaths.appSupport.appendingPathComponent("folder-search-readiness")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
                                       index: root.appendingPathComponent("sources.json"), forbiddenRoots: [],
                                       resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let preferences = ModelSetupStateStore(url: root.appendingPathComponent("settings.json"))
        try preferences.update { $0.qualities = ["klein4B": QualityPreset.medium.rawValue, "klein9B": QualityPreset.best.rawValue] }
        let setup = ModelSetupController(sources: store, preferences: preferences)

        let generate = root.appendingPathComponent("generate")
        let editing = root.appendingPathComponent("editing")
        for part in [ImportableComponent.transformer4B, .qwen4B, .transformer9B, .qwen8B, .vae] {
            try ModelTensorFixtures.write(at: generate.appendingPathComponent(part.rawValue), component: part)
        }
        for part in [ImportableComponent.transformer4BBF16, .qwen4B4bit, .qwen8B4bit] {
            try ModelTensorFixtures.write(at: editing.appendingPathComponent(part.rawValue), component: part)
        }
        setup.refresh(); try await settle(setup)
        setup.scanSource(generate, for: nil, location: .editor); try await settle(setup)
        try require(setup.selectedImports.count == 5 && !setup.copyImported && setup.searchLocation == .editor &&
                    store.artifacts().isEmpty, "the shared confirmation did not select all sources without copying")
        setup.confirmImport(); try await settle(setup)
        try require(setup.ready && setup.status(for: .klein4B) == L10n.tr("Ready to generate") &&
                    setup.status(for: .klein9B) == L10n.tr("Ready to generate"), "generate-only files claimed edit readiness")
        try require(setup.editingMissing(for: .klein4B) == [.transformer4BBF16, .qwen4B4bit] &&
                    setup.editingMissing(for: .klein9B) == [.qwen8B4bit], "edit readiness identified the wrong parts")
        try require(setup.connectionResult?.count == 2 && setup.connectionProblems.isEmpty,
                    "folder search did not report separate model card results")
        let encoderSize = ImportableComponent.qwen8B4bit.estimatedBytes.formatted(.byteCount(style: .file).locale(L10n.locale))
        try require(setup.connectionResult?.last == L10n.tr("Klein 9B is ready to generate. Edit image needs \(ImportableComponent.qwen8B4bit.displayName).")
                        + " " + L10n.tr("\(ImportableComponent.qwen8B4bit.displayName) can be downloaded in Models (\(encoderSize))."),
                    "the folder search result was not plain sentences: \(setup.connectionResult ?? [])")
        var used: QualityPreset?
        setup.onUse = { _, precision in used = precision }
        setup.useModel()
        try require(used == .medium, "missing edit files blocked Use this model")
        let available = try store.preferredArtifact(.qwen4B)!
        func copyForPicker(_ id: String, preferred: Bool) -> ModelArtifactStatus {
            var record = available
            record.artifactID = id; record.preferred = preferred
            return ModelArtifactStatus(record: record, available: false, problem: nil, connectionProblem: .folder)
        }
        let preferredUnavailable = copyForPicker("selected-offline", preferred: true)
        setup.artifacts.removeAll { $0.id == available.id }
        setup.artifacts += [preferredUnavailable, copyForPicker("old-offline", preferred: false)]
        try require(setup.alternatives(for: .qwen4B).map(\.id) == [preferredUnavailable.id] &&
                    setup.alternatives(for: .qwen4B4bit).isEmpty &&
                    preferredUnavailable.pickerDescription == L10n.tr(ModelConnectionProblem.folder.message),
                    "a picker offered an unselected unavailable source or lost its reason")

        do {
            _ = try ModelsLibrary.selection(tier: .klein9B, quality: .compact, store: store,
                                            namingFailedPart: true, explainsConnection: true)
            try require(false, "edit probe claimed the missing encoder resolved")
        } catch let issue as ModelPartUnavailableError {
            try require(issue.download == .qwen8B4bit && issue.localizedDescription.contains(issue.component.displayName),
                        "the in-place warning did not identify its downloadable part")
        }
        setup.scanSource(editing, for: nil, location: .region); try await settle(setup)
        setup.confirmImport(); try await settle(setup)
        try require(setup.status(for: .klein4B) == L10n.tr("Ready") && setup.status(for: .klein9B) == L10n.tr("Ready") &&
                    setup.tier == .klein4B && setup.quality == .medium &&
                    preferences.read().qualities["klein9B"] == QualityPreset.best.rawValue && setup.jobs.isEmpty,
                    "folder repair changed precision, started a download, or failed to refresh readiness")
        for tier in ModelTier.allCases {
            _ = try ModelsLibrary.selection(tier: tier, quality: ModelSetupCatalog.editingQuality(tier), store: store,
                                            namingFailedPart: true, explainsConnection: true)
        }

        let original = try store.preferredArtifact(.qwen8B4bit)!
        let other = root.appendingPathComponent("different-9b-encoder")
        try ModelTensorFixtures.write(at: other, component: .qwen8B4bit)
        try Data("{\"fixture\":true}".utf8).write(to: other.appendingPathComponent("tokenizer.json"))
        let current = setup.selected(.qwen8B4bit)!
        setup.relocate(current, to: other)
        for _ in 0..<500 where setup.verifyingSourceID != nil { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.locateRefusal?.sourceID == current.id && setup.locateRefusal?.replacement?.component == .qwen8B4bit &&
                    setup.message == nil, "Locate had no replacement action in its own row")
        setup.connectReplacementSource()
        for _ in 0..<500 where setup.verifyingSourceID != nil { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(setup)
        try require(setup.locateRefusal == nil && !setup.isError && setup.message == L10n.tr("The folder is connected as a new source."),
                    "connecting the replacement did not say so plainly")
        try require(try store.preferredArtifact(.qwen8B4bit)?.source.path == other.path &&
                    store.resolveArtifact(original.id).path == original.source.path,
                    "explicit replacement changed the original identity")
        let freshRoot = root.appendingPathComponent("first-visit")
        let freshStore = ExternalModelStore(modelsRoot: freshRoot.appendingPathComponent("models"),
                                            index: freshRoot.appendingPathComponent("registry.json"), forbiddenRoots: [])
        let freshPreferences = ModelSetupStateStore(url: freshRoot.appendingPathComponent("preferences.json"))
        let freshSetup = ModelSetupController(sources: freshStore, preferences: freshPreferences)
        let bf16 = editing.appendingPathComponent(ImportableComponent.transformer4BBF16.rawValue)
        try FileManager.default.createDirectory(at: freshRoot, withIntermediateDirectories: true)
        freshSetup.scanSource(bf16, for: nil, location: .editor); try await settle(freshSetup)
        freshSetup.copyImported = true
        freshSetup.confirmImport(); try await settle(freshSetup)
        try require(freshSetup.connectionResult?.count == 1 && freshSetup.connectionResult?.first?.hasPrefix("Klein 4B") == true,
                    "the result mentioned a model card with nothing connected")
        let copied = try freshStore.preferredArtifact(.transformer4BBF16)!
        try require(copied.owned == true && copied.ownedContents != nil &&
                    ExternalModelStore.contains(freshStore.modelsRoot, copied.source) && FileManager.default.fileExists(atPath: bf16.path),
                    "the opt-in copy did not stay in app storage or changed the original")
        freshSetup.refresh()
        try await settle(freshSetup)
        try require(freshSetup.quality == .better && freshPreferences.read().qualities["klein4B"] == QualityPreset.better.rawValue,
                    "a first folder search did not take the precision its BF16 files allow")

        print("PASS: shared folder action, 4B and 9B readiness, available-only pickers, precise warning and Locate replacement")
    }

    @MainActor static func independentFolders() async throws {
        let fm = FileManager.default
        let root = AppPaths.appSupport.appendingPathComponent("independent")
        let index = root.appendingPathComponent("connections.json")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"), index: index,
                                       forbiddenRoots: [], resolveBookmark: { _ in throw ExternalModelError.unavailable })
        let setup = ModelSetupController(sources: store, preferences: ModelSetupStateStore(url: root.appendingPathComponent("settings.json")))
        setup.refresh(); try await settle(setup)
        setup.quality = .low
        let image = try fixture(.transformer4BBF16, "separate-image-location")
        let encoder = try fixture(.qwen4B4bit, "separate-text-location")
        let vae = try fixture(.vae, "separate-decoder-location")
        let eight = try fixture(.qwen4B, "separate-eight-bit-location")
        // A cancelled picker/scan must not change quality. BF16 is an alternative
        // to the requested int8 transformer and needs no new encoder/download.
        setup.scanSource(image, for: .transformer4B); try await settle(setup)
        try require(setup.quality == .low && setup.scanResults.count == 1, "scan changed selection before confirmation")
        setup.confirmImport(); try await settle(setup)
        try require(setup.quality == .better && setup.missing == [.qwen4B4bit, .vae], "image-only folder required an encoder or selected wrong precision")
        setup.scanSource(vae, for: .qwen4B4bit); try await settle(setup)
        try require(setup.scanResults.isEmpty && !setup.scanNotes.isEmpty, "wrong role offered as encoder")
        setup.showsImport = false
        for (component, folder) in [(ImportableComponent.qwen4B4bit, encoder), (.vae, vae)] {
            setup.scanSource(folder, for: component); try await settle(setup)
            setup.confirmImport(); try await settle(setup)
        }
        try require(setup.ready && setup.missingBytes == 0, "three independent folders not ready")
        var used = false
        setup.onUse = { tier, quality in used = tier == .klein4B && quality == .better }
        setup.useModel()
        try require(used && setup.useCount == 1, "Use model did not pass the selected set")
        let bundle = try ModelsLibrary.selection(tier: .klein4B, quality: .better, store: store)
        let paths = try ModelsLibrary.resolve(bundle, store: store)
        try require(paths.transformer.path == image.path && paths.textEncoder.path == encoder.path && paths.vae.path == vae.path, "separate paths lost")

        // Regression: a converter report is added after import, then the folder
        // moves. It must retain the old queued identity.
        let report = encoder.appendingPathComponent("conversion.json")
        try Data("{\"source_repo\":\"example/encoder\"}".utf8).write(to: report)
        _ = try ModelsLibrary.resolve(bundle, store: store)
        let moved = encoder.appendingPathExtension("moved")
        try fm.moveItem(at: encoder, to: moved)
        try store.relocateArtifact(bundle.encoder.id, to: moved)
        try require(try ModelsLibrary.resolve(bundle, store: store).textEncoder.path == moved.path, "relocation changed queued reference")
        setup.refresh(); try await settle(setup)
        try require(setup.selected(.qwen4B4bit)?.record.source.path == moved.path && setup.ready, "relocated source UI stale")

        // Legacy records which already included the report keep their digest
        // when that auxiliary file changes, including after Locate.
        var saved = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as! [String: Any]
        var records = saved["records"] as! [[String: Any]]
        let i = records.firstIndex { $0["artifactID"] as? String == bundle.encoder.id }!
        var manifest = records[i]["manifest"] as! [[String: Any]]
        manifest.append(["name": "conversion.json", "size": 10, "digest": "legacy-report"])
        manifest.sort { ($0["name"] as! String) < ($1["name"] as! String) }
        records[i]["manifest"] = manifest; saved["records"] = records
        try JSONSerialization.data(withJSONObject: saved).write(to: index)
        let legacy = try ModelsLibrary.selection(tier: .klein4B, quality: .better, store: store)
        try fm.removeItem(at: moved.appendingPathComponent("conversion.json"))
        try store.relocateArtifact(bundle.encoder.id, to: moved)
        _ = try ModelsLibrary.resolve(legacy, store: store)
        // Genuine runtime metadata changes still fail closed.
        let originalTokenizer = try Data(contentsOf: moved.appendingPathComponent("tokenizer.json"))
        try Data("{\"changed\":true}".utf8).write(to: moved.appendingPathComponent("tokenizer.json"))
        try fails({ _ = try ModelsLibrary.resolve(legacy, store: store) }, with: ExternalModelError.changed, "changed tokenizer accepted")

        // One rejected source must not block an unrelated valid component.
        let result = ModelImportService.scanSources(folder: moved, externalStore: store)
        let additional = ModelImportService.scanSources(folder: eight, externalStore: store)
        setup.scanResults = result.found + additional.found
        setup.selectedImports = Set(setup.scanResults.map(\.id))
        setup.confirmImport(); try await settle(setup)
        try require(setup.selected(.qwen4B)?.available == true && setup.isError
                    && setup.message?.contains(moved.lastPathComponent) == true, "batch failed to keep successes or identify the failed folder")
        // Restore fixture, select Q4 through the visible source picker from Q8.
        try originalTokenizer.write(to: moved.appendingPathComponent("tokenizer.json"))
        setup.quality = .best
        setup.refresh(); try await settle(setup)
        setup.selectSource(bundle.encoder.id); try await settle(setup)
        try require(setup.quality == .better && setup.ready && setup.message == nil, "encoder choice changed transformer or left stale error")

        // An incomplete Qwen3.5 config must not impersonate a supported VLM or text encoder.
        let wrong = try fixture(.qwen4B4bit, "wrong-qwen-family")
        try Data("{\"model_type\":\"qwen3_5\",\"text_config\":{\"hidden_size\":4096,\"num_hidden_layers\":32},\"vision_config\":{},\"quantization\":{\"bits\":4}}".utf8).write(to: wrong.appendingPathComponent("config.json"))
        try require(ModelImportService.identify(wrong) == nil, "Qwen3.5 9B misidentified as a supported component")
        let bookmarkOriginal = try fixture(.qwen4B4bit, "bookmark-before-report")
        let bookmarkMoved = bookmarkOriginal.appendingPathExtension("moved")
        let bookmarkStore = ExternalModelStore(modelsRoot: root.appendingPathComponent("bookmark-managed"),
            index: root.appendingPathComponent("bookmark-registry.json"), forbiddenRoots: [], resolveBookmark: { _ in bookmarkMoved })
        let beforeMove = try bookmarkStore.registerArtifact(.qwen4B4bit, source: bookmarkOriginal)
        let beforeRef = ModelArtifactReference(beforeMove)
        try Data("{}".utf8).write(to: bookmarkOriginal.appendingPathComponent("conversion.json"))
        try fm.moveItem(at: bookmarkOriginal, to: bookmarkMoved)
        let reimported = try bookmarkStore.registerArtifact(.qwen4B4bit, source: bookmarkMoved)
        try require(reimported.source.path == bookmarkMoved.path && ModelArtifactReference(reimported) == beforeRef,
                    "bookmark reimport returned stale path or changed identity")
        try require(try bookmarkStore.artifacts().count == 1, "bookmark reimport duplicated source")
        print("PASS: controller imports separate image/encoder/VAE folders, use callback, alternate precision, wrong role rejected, conversion report migration, moved source/queue identity, tokenizer change blocked, partial batch, stale error cleared, wrong Qwen architecture rejected")
    }

    @MainActor static func live(store: ExternalModelStore, journal: ModelSetupStateStore, job: ModelDownloadJob) {
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.loaded = true; setup.qualities = ["klein4B":"better"]; setup.destination = job.destination
        setup.artifacts = (try? store.artifacts().map { ModelArtifactStatus(record: $0, available: (try? store.resolveArtifact($0.id)) != nil, problem: "Example disconnected source") }) ?? []
        setup.jobs = []
        setup.scanResults = ModelImportService.scanSources(folder: AppPaths.appSupport.appendingPathComponent("originals"), externalStore: store).found
        assert(setup.suggestedImports(for: [.qwen4B4bit]).first == setup.scanResults.first { $0.sourceURL.lastPathComponent == "encoder-q4" }?.id)
        AppAppearance.shared.theme = ProcessInfo.processInfo.environment["TYPHOON_MODEL_CHECK_LIGHT"] == "1" ? .porcelain : .amber
        NSApplication.shared.setActivationPolicy(.regular)
        let view = ModelSetupContent(setup: setup, token: .constant(""), tokenSaved: false, saveToken: {})
            .preferredColorScheme(AppAppearance.shared.theme.colorScheme).tint(Color.fxAccent)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 150, width: 740, height: 760), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Isolated model setup check"
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        print("READY: isolated model setup window", terminator: "\n")
    }

    @MainActor static func render(store: ExternalModelStore, journal: ModelSetupStateStore, job: ModelDownloadJob) async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let setup = ModelSetupController(sources: store, preferences: journal)
        setup.loaded = true; setup.qualities = ["klein4B":"better"]; setup.destination = job.destination
        let records = try store.artifacts()
        let states = ["empty", "ready", "offline", "downloading", "error"]
        for theme in AppTheme.allCases {
            AppAppearance.shared.theme = theme
            for state in states {
                setup.artifacts = state == "empty" ? [] : records.map { ModelArtifactStatus(record: $0, available: state != "offline", problem: state == "offline" ? "Reconnect the example network share, then Retry or Locate." : nil) }
                setup.message = state == "error" ? "The chosen disk is full. Partial files are kept; free space and resume." : nil
                setup.isError = state == "error"; setup.jobs = state == "downloading" ? [job] : []
                let view = ModelSetupContent(setup: setup, token: .constant(""), tokenSaved: false, saveToken: {})
                    .frame(width: 660, height: 820).preferredColorScheme(theme.colorScheme).tint(Color.fxAccent)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: 660, height: 820)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: theme.colorScheme == .dark ? .darkAqua : .aqua)
                window.contentView = host; host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("models-\(theme.rawValue)-\(state).png"))
                window.orderOut(nil)
            }
        }
        setup.includeDescribe = true
        setup.message = nil; setup.isError = false; setup.jobs = []
        setup.artifacts = records.map { ModelArtifactStatus(record: $0, available: true, problem: nil) }
        for theme in [AppTheme.amber, .porcelain] {
            AppAppearance.shared.theme = theme
            for option in VisionModelCatalog.all {
                setup.visionComponent = option.component
                let view = ModelSetupContent(setup: setup, token: .constant(""), tokenSaved: false, saveToken: {})
                    .frame(width: 660, height: 1900).preferredColorScheme(theme.colorScheme).tint(Color.fxAccent)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: 660, height: 1900)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: theme.colorScheme == .dark ? .darkAqua : .aqua)
                window.contentView = host; host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
                let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("vision-\(theme.rawValue)-\(option.preferenceID).png"))
                window.orderOut(nil)
            }
        }
        print("PASS: six vision choices rendered in dark/light at narrow Models width")
        print("PASS: actual SwiftUI model setup screen, five states in all five themes, narrow 660 px content")
    }
}


private final class RegistryWriteRefusal: @unchecked Sendable {
    private let lock = NSLock()
    private var phase: String?
    func set(_ phase: String?) { lock.lock(); defer { lock.unlock() }; self.phase = phase }
    func check(_ phase: String) throws {
        lock.lock(); defer { lock.unlock() }
        if self.phase == phase { throw CocoaError(.fileWriteNoPermission) }
    }
}

/// UI-side checks of the folder search: the controller state the Models screen, the editor and
/// the Region panel read.
extension ModelSetupChecks {
    /// A connected part whose folder is gone can be downloaded again from its recovery line; an
    /// unplugged disk cannot (plugging it in repairs it). No file and no connection is touched.
    @MainActor static func replaceGonePartChecks() async throws {
        let root = AppPaths.appSupport.appendingPathComponent("replace-gone-part")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
                                       index: root.appendingPathComponent("sources.json"), forbiddenRoots: [])
        let preferences = ModelSetupStateStore(url: root.appendingPathComponent("settings.json"))
        let downloads = root.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let destination = try ModelStorageLocation(url: downloads)
        try preferences.update { $0.destination = destination }
        let gone = root.appendingPathComponent("gone-vae")
        try ModelTensorFixtures.write(at: gone, component: .vae)
        let record = try store.registerArtifact(.vae, source: gone)
        try FileManager.default.removeItem(at: gone)
        let setup = ModelSetupController(sources: store, preferences: preferences)
        setup.refresh(); try await settle(setup)
        try require(setup.selected(.vae)?.connectionProblem == .folder && setup.canReplacePart(.vae) && !setup.canDownloadPart(.vae),
                    "a part whose folder is gone offered no download in its recovery line")
        var unplugged = setup.selected(.vae)!
        unplugged.connectionProblem = .disk("Models SSD")
        setup.artifacts = [unplugged]
        try require(!setup.canReplacePart(.vae), "an unplugged disk offered a second download")
        setup.refresh(); try await settle(setup)
        SyntheticTransferProtocol.offline()
        setup.downloadPart(.vae); try await settleDownload(setup)
        try require(setup.message != L10n.tr("\(ImportableComponent.vae.displayName) is already connected; reconnect its folder instead of downloading it again.")
                    && !SyntheticTransferProtocol.requests.isEmpty,
                    "Download in the recovery line was refused as already connected")
        try require(try store.artifacts().map(\.id) == [record.id] && store.preferredArtifact(.vae)?.id == record.id,
                    "asking for the download changed the registry before any file arrived")
        // The journal flag that makes the finished download the part's source survives a relaunch,
        // and a journal from an older build, without it, still loads.
        var job = ModelDownloadJob(id: UUID(), component: .vae, destination: destination, revision: nil,
                                   files: [], state: .paused, progress: 0)
        job.replacesArtifactID = record.id
        try preferences.update { $0.jobs = [job] }
        try require(try preferences.read().jobs.first?.replacesArtifactID == record.id, "the replaced connection was not saved")
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as! [String: Any]
        legacy.removeValue(forKey: "replacesArtifactID")
        let decoded = try JSONDecoder().decode(ModelDownloadJob.self, from: JSONSerialization.data(withJSONObject: legacy))
        try require(decoded.replacesArtifactID == nil && decoded.id == job.id, "an older journal's job did not load")
        // The finished download becomes the source only while the dead connection still is one.
        let downloaded = root.appendingPathComponent("downloaded-vae"), chosen = root.appendingPathComponent("chosen-vae")
        try ModelTensorFixtures.write(at: downloaded, component: .vae)
        try ModelTensorFixtures.write(at: chosen, component: .vae)
        let fresh = try store.registerArtifact(.vae, source: downloaded)
        try require(fresh.isPreferred == false && store.selectArtifact(fresh.id, replacing: record.id)
                    && store.preferredArtifact(.vae)?.id == fresh.id && store.artifacts().contains { $0.id == record.id },
                    "the finished download did not replace the dead connection, or the connection was forgotten")
        let picked = try store.registerArtifact(.vae, source: chosen)
        try store.selectArtifact(picked.id)
        try require(!(try store.selectArtifact(fresh.id, replacing: record.id)) && store.preferredArtifact(.vae)?.id == picked.id,
                    "a finished download replaced a source the user chose meanwhile")
        // The dead connection working again under its own id also wins: its folder back at the
        // old place, or Locate / a folder search moving the record to a live folder.
        try store.selectArtifact(record.id)
        try ModelTensorFixtures.write(at: gone, component: .vae)
        try require(!(try store.selectArtifact(fresh.id, replacing: record.id)) && store.preferredArtifact(.vae)?.id == record.id,
                    "a finished download replaced a connection whose folder came back")
        try FileManager.default.removeItem(at: gone)
        let moved = root.appendingPathComponent("moved-vae")
        try ModelTensorFixtures.write(at: moved, component: .vae)
        try store.relocateArtifact(record.id, to: moved)
        try require(!(try store.selectArtifact(fresh.id, replacing: record.id)) && store.preferredArtifact(.vae)?.id == record.id
                    && store.preferredArtifact(.vae)?.source.resolvingSymlinksInPath() == moved.resolvingSymlinksInPath(),
                    "a finished download replaced a connection reconnected under the same id")
        // A folder that is back but changed is still unusable (Models offers the download for it):
        // the finished download becomes the source.
        let movedConfig = moved.appendingPathComponent("config.json")
        var config = try JSONSerialization.jsonObject(with: Data(contentsOf: movedConfig)) as! [String: Any]
        config["force_upcast"] = true
        try JSONSerialization.data(withJSONObject: config, options: .sortedKeys).write(to: movedConfig)
        try fails({ _ = try store.resolveArtifact(record.id) }, with: ExternalModelError.changed, "a changed folder still resolved")
        try require(try store.selectArtifact(fresh.id, replacing: record.id) && store.preferredArtifact(.vae)?.id == fresh.id,
                    "a finished download did not replace a connection whose folder came back changed")
        SyntheticTransferProtocol.reset(Data(), etag: nil)
        print("PASS: a part whose folder is gone offers Download in its recovery line; an unplugged disk does not; no connection changes")
    }

    @MainActor static func folderSearchUIChecks() async throws {
        let root = AppPaths.appSupport.appendingPathComponent("folder-search-ui")
        let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
                                       index: root.appendingPathComponent("sources.json"), forbiddenRoots: [])
        let setup = ModelSetupController(sources: store, preferences: ModelSetupStateStore(url: root.appendingPathComponent("settings.json")))
        let found = root.appendingPathComponent("found")
        try ModelTensorFixtures.write(at: found.appendingPathComponent("vae"), component: .vae)
        setup.refresh(); try await settle(setup)

        // A sheet whose host went away must not keep every Find button disabled.
        setup.scanSource(found, for: nil, location: .editor); try await settle(setup)
        try require(setup.showsImport && !setup.scanResults.isEmpty, "the editor's folder search did not open")
        setup.closeFolderSearch(at: .models)
        try require(setup.showsImport, "another screen closed the editor's folder search")
        setup.closeFolderSearch(at: .editor)
        try require(!setup.showsImport, "closing the editor left its folder search open")
        setup.scanSource(found, for: nil, location: .region)
        try require(setup.scanning && setup.showsImport, "the Region folder search did not start")
        setup.closeFolderSearch(at: .region)
        for _ in 0..<25 { try await Task.sleep(for: .milliseconds(20)) }
        try require(!setup.scanning && !setup.showsImport && setup.scanResults.isEmpty,
                    "a scan whose screen went away reopened its sheet")
        print("PASS: a folder search closes with the screen that hosts it and never blocks the Find buttons")

        // Cancel is offered only while it can stop something: the connect step, not the refresh after it.
        setup.scanSource(found, for: nil, location: .models); try await settle(setup)
        setup.confirmImport()
        try require(setup.importing && setup.connectionCancellable, "Cancel was not offered while connecting")
        try await settle(setup)
        try require(!setup.connectionCancellable && setup.connectionResult != nil && setup.selected(.vae)?.available == true,
                    "the connection finished with Cancel still offered or without a result")
        setup.showsImport = false
        print("PASS: Cancel is shown only while the connect step can still stop")

        // Cancel during the connect step still refreshes: Models, Generate and the editor show what was kept.
        let more = root.appendingPathComponent("more-found")
        try ModelTensorFixtures.write(at: more.appendingPathComponent("encoder"), component: .qwen4B4bit)
        setup.scanSource(more, for: nil, location: .models); try await settle(setup)
        var synced = 0
        setup.onChange = { synced += 1 }
        setup.confirmImport()
        try require(setup.connectionCancellable, "the connect step was not running when Cancel was pressed")
        setup.cancelConnectingModels()
        try await settle(setup)
        // The refresh after the stopped connect step ran to the end: the sheet also says what is ready.
        try require(synced >= 1 && setup.connectionResult?.first == L10n.tr("Stopped. The folders connected so far are kept.")
                    && (setup.connectionResult?.count ?? 0) >= 2
                    && Set(setup.artifacts.map(\.id)) == Set(try store.artifacts().map(\.id)),
                    "Cancel during the connect step left the screens showing the state from before the search")
        setup.onChange = nil
        setup.showsImport = false
        print("PASS: Cancel during the connect step keeps what was connected and refreshes every screen")

        // A folder search takes the precision the found files make ready when the card's own does not
        // resolve: also after a first Models visit saved its default. A precision picked by hand stays.
        let files = root.appendingPathComponent("best-files")
        for part in [ImportableComponent.transformer4BBF16, .qwen4B, .vae] {
            try ModelTensorFixtures.write(at: files.appendingPathComponent(part.rawValue), component: part)
        }
        for start in ["unsaved", "models-visited", "hand-picked", "moved-folder", "downloading"] {
            let folder = root.appendingPathComponent("precision-\(start)")
            let preferences = ModelSetupStateStore(url: folder.appendingPathComponent("settings.json"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let cardStore = ExternalModelStore(modelsRoot: folder.appendingPathComponent("managed"),
                                               index: folder.appendingPathComponent("sources.json"), forbiddenRoots: [])
            if start == "moved-folder" {
                // Low's image model is connected but its folder moved: the card waits for it.
                let moved = folder.appendingPathComponent("int8-transformer")
                try ModelTensorFixtures.write(at: moved, component: .transformer4B)
                _ = try cardStore.registerArtifact(.transformer4B, source: moved)
                try FileManager.default.removeItem(at: moved)
            }
            if start == "downloading" {
                // Low's image model was asked for in Models and is still listed there: the card waits for it.
                // Its Low was saved before the download (a never-saved card stays unset while it runs).
                let job = ModelDownloadJob(id: UUID(), component: .transformer4B, destination: try ModelStorageLocation(url: folder),
                                           revision: nil, files: [], state: .paused, progress: 0)
                try preferences.update { $0.jobs = [job]; $0.qualities = ["klein4B": QualityPreset.low.rawValue] }
            }
            let first = ModelSetupController(sources: cardStore, preferences: preferences)
            var taken: [(ModelTier, QualityPreset)] = []
            first.onPrecisionTaken = { taken.append(($0, $1)) }
            if start != "unsaved" {
                first.refresh(); try await settle(first)   // the first Models visit saves the default
                try require(preferences.read().qualities["klein4B"] == QualityPreset.low.rawValue, "the first Models visit saved no precision")
            }
            if start == "hand-picked" { first.pickQuality(.low) }
            first.scanSource(files, for: nil, location: .editor); try await settle(first)
            first.confirmImport(); try await settle(first)
            let kept = start == "hand-picked" || start == "moved-folder" || start == "downloading"
            let expected: QualityPreset = kept ? .low : .best
            try require(first.quality == expected && preferences.read().qualities["klein4B"] == expected.rawValue
                        && preferences.read().handPickedQualities == (start == "hand-picked" ? ["klein4B"] : nil)
                        && preferences.read().qualities["klein9B"] == QualityPreset.standard.rawValue,
                        "the folder search after \(start) chose \(first.quality) instead of \(expected), or changed 9B")
            // Saved or never saved, Generate is told once about each card the sheet says "now uses …" for.
            try require(first.tier == .klein4B && (kept ? taken.isEmpty : taken.count == 1 && taken[0] == (.klein4B, .best)),
                        "the folder search after \(start) changed the model or told Generate the wrong precision")
            try require(kept || (first.status(for: .klein4B) == L10n.tr("Ready to generate") && first.jobs.isEmpty
                        && first.connectionResult?.first?.hasPrefix(L10n.tr("Klein 4B now uses the \(QualityPreset.best.label) precision.")) == true),
                        "after \(start) the card was not ready at the precision its files allow, or the sheet did not say so: \(first.connectionResult ?? [])")
            first.showsImport = false
        }
        // Generate is told only about a card this search gave a precision: a never-saved card whose
        // found files make its default ready, not a saved card the search's own refresh loaded
        // (Models not opened this session).
        let lowFiles = root.appendingPathComponent("low-files")
        for part in [ImportableComponent.transformer4B, .qwen4B4bit, .vae] {
            try ModelTensorFixtures.write(at: lowFiles.appendingPathComponent(part.rawValue), component: part)
        }
        let imageModelOnly = root.appendingPathComponent("image-model-only")
        try ModelTensorFixtures.write(at: imageModelOnly.appendingPathComponent("transformer"), component: .transformer4B)
        for (start, found) in [("unsaved with Low files", lowFiles), ("saved but not loaded", imageModelOnly),
                               ("unsaved and downloading", files)] {
            let folder = root.appendingPathComponent("precision-\(start.replacingOccurrences(of: " ", with: "-"))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let preferences = ModelSetupStateStore(url: folder.appendingPathComponent("settings.json"))
            let saved = start == "saved but not loaded", downloading = start == "unsaved and downloading"
            if saved {
                try preferences.update { $0.qualities = ["klein4B": QualityPreset.best.rawValue]; $0.handPickedQualities = ["klein4B"] }
            }
            if downloading {
                // Low's image model was asked for from the canvas: the never-saved card waits for it.
                let job = ModelDownloadJob(id: UUID(), component: .transformer4B, destination: try ModelStorageLocation(url: folder),
                                           revision: nil, files: [], state: .paused, progress: 0)
                try preferences.update { $0.jobs = [job] }
            }
            let cardStore = ExternalModelStore(modelsRoot: folder.appendingPathComponent("managed"),
                                               index: folder.appendingPathComponent("sources.json"), forbiddenRoots: [])
            let setup = ModelSetupController(sources: cardStore, preferences: preferences)
            var taken: [(ModelTier, QualityPreset)] = []
            setup.onPrecisionTaken = { taken.append(($0, $1)) }
            setup.scanSource(found, for: nil, location: .editor); try await settle(setup)
            setup.confirmImport(); try await settle(setup)
            let expected: QualityPreset? = saved ? .best : downloading ? nil : .low
            try require(setup.quality == expected ?? .low && preferences.read().qualities["klein4B"] == expected?.rawValue,
                        "the folder search \(start) chose \(setup.quality) instead of \(String(describing: expected))")
            try require(saved || downloading ? taken.isEmpty : taken.count == 1 && taken[0] == (.klein4B, .low)
                        && setup.status(for: .klein4B) == L10n.tr("Ready to generate"),
                        "the folder search \(start) told Generate \(taken) instead of \(saved || downloading ? "nothing" : "Low once")")
            setup.showsImport = false
        }
        print("PASS: a folder search takes the precision the files make ready, also after a first Models visit; a hand-picked one stays")

        // The absence proof reads every unavailable connection's disk: only while Advanced is open.
        let gone = root.appendingPathComponent("gone-encoder")
        try ModelTensorFixtures.write(at: gone, component: .qwen8B4bit)
        _ = try store.registerArtifact(.qwen8B4bit, source: gone)
        try FileManager.default.removeItem(at: gone)
        setup.refresh(); try await settle(setup)
        try require(setup.artifacts.contains { $0.record.component == .qwen8B4bit && !$0.available } && setup.absentConnectionIDs.isEmpty,
                    "a refresh proved absent connections while Advanced was closed")
        setup.countsAbsentConnections = true
        for _ in 0..<250 where setup.absentConnectionIDs.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.absentConnectionIDs.count == 1, "opening Advanced did not count the absent connection")
        setup.forgetAbsentConnections()
        try await settle(setup)
        for _ in 0..<250 where !setup.absentConnectionIDs.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try require(setup.absentConnectionIDs.isEmpty && !setup.artifacts.contains { $0.record.component == .qwen8B4bit },
                    "removing the absent connection did not refresh its count")
        setup.countsAbsentConnections = false
        print("PASS: absent connections are proved off the main actor and only while Advanced is open")
    }
}
