import Foundation
import CryptoKit

enum ModelProvenanceChecks {
    static func run(root: URL) throws {
        let directory = root.appendingPathComponent("source-evidence")
        let source = directory.appendingPathComponent("uncensored-name-is-not-proof")
        try ModelTensorFixtures.write(at: source, component: .vae)
        try Data("{\"source_repo\":\"invented/claim\"}".utf8).write(to: source.appendingPathComponent("conversion.json"))
        let store = ExternalModelStore(modelsRoot: directory.appendingPathComponent("models"),
            index: directory.appendingPathComponent("registry.json"), forbiddenRoots: [])
        let original = try store.registerArtifact(.vae, source: source)
        let reference = ModelArtifactReference(original)
        try require(original.provenance == nil && original.origin == nil, "folder/report falsely established provenance")
        let measured = try ModelSourceCatalog.verify(at: source, component: .vae, catalog: [])
        try require(measured.provenance == nil, "unknown source falsely attributed")
        let stamps = try ExternalModelValidation.manifest(at: source, component: .vae)
        let catalog = [ModelSourceDefinition(component: .vae, repo: "fixture/decoder", revision: "synthetic-revision",
            label: "Synthetic decoder", kind: .standard, conversion: nil,
            files: stamps.map { .init(name: $0.name, size: $0.size, algorithm: "sha256", digest: measured.hashes[$0.name]!) })]
        let verified = try store.verifyArtifact(original.id, catalog: catalog)
        try require(verified.provenance?.repo == "fixture/decoder" && verified.verifiedFiles != nil, "full hash match was not recorded")
        try require(reference.matchesIdentity(ModelArtifactReference(verified)), "metadata enrichment broke queued identity")
        let restarted = ExternalModelStore(modelsRoot: directory.appendingPathComponent("models"),
            index: directory.appendingPathComponent("registry.json"), forbiddenRoots: [])
        _ = try restarted.resolveArtifact(original.id)
        // Payload changes with exactly the same size/header must invalidate old verification.
        let weight = source.appendingPathComponent(ModelTensorFixtures.weightName(for: .vae))
        let file = try FileHandle(forUpdating: weight)
        let end = try file.seekToEnd()
        try file.seek(toOffset: end - 1); try file.write(contentsOf: Data([1])); try file.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: weight.path)
        do {
            _ = try restarted.resolveArtifact(original.id)
            throw CheckFailure.failed("changed payload retained verified status")
        } catch is CheckFailure { throw CheckFailure.failed("changed payload retained verified status") }
        catch { }
        let changed = try ModelSourceCatalog.verify(at: source, component: .vae, catalog: catalog)
        try require(changed.provenance == nil, "non-matching payload accepted as known source")
        let originalDate = verified.verifiedFiles!.first { $0.name == weight.lastPathComponent }!.modified!
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: weight.path)
        do {
            try restarted.relocateArtifact(original.id, to: source)
            throw CheckFailure.failed("Locate laundered changed payload into queued identity")
        } catch is CheckFailure { throw CheckFailure.failed("Locate laundered changed payload into queued identity") }
        catch { }
        // An identical restore is allowed even when copying changes file timestamps.
        let restoredFile = try FileHandle(forUpdating: weight)
        try restoredFile.seek(toOffset: end - 1); try restoredFile.write(contentsOf: Data([0])); try restoredFile.close()
        try restarted.relocateArtifact(original.id, to: source)
        let relocated = try restarted.artifacts().first { $0.id == original.id }!
        try require(relocated.provenance == verified.provenance && relocated.verifiedSHA256 == verified.verifiedSHA256, "identical restore lost source attestation")
        try require(reference.matchesIdentity(ModelArtifactReference(relocated)), "relink changed queued identity")
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference)) as! [String: Any]
        legacy.removeValue(forKey: "details"); legacy.removeValue(forKey: "provenance")
        let decoded = try JSONDecoder().decode(ModelArtifactReference.self, from: JSONSerialization.data(withJSONObject: legacy))
        try require(decoded.matchesIdentity(reference) && decoded.details == nil, "legacy reference migration failed")
        print("PASS: source fingerprint, unknown provenance, payload mutation, restart, legacy recipe and metadata enrichment")
    }
    private enum CheckFailure: Error { case failed(String) }
    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure.failed(message) }
    }
}
