import Foundation
import CryptoKit

struct ModelSourceDefinition: Codable, Sendable {
    struct File: Codable, Sendable {
        let name: String
        let size: UInt64
        let algorithm: String
        let digest: String
    }
    let component: ImportableComponent
    let repo: String
    let revision: String?
    let label: String
    let kind: ModelSourceProvenance.Kind
    let conversion: String?
    let files: [File]
}

enum ModelSourceCatalog {
    enum VerificationError: LocalizedError {
        case missingFileMetadata
        var errorDescription: String? {
            L10n.tr("This storage does not provide file modification times. The model can be connected, but source verification cannot be retained here.")
        }
    }
    struct FileVersion: Codable, Equatable, Sendable {
        let name: String
        let size: Int
        let modified: Date?
    }

    static func versions(at source: URL, names: [String]) throws -> [FileVersion] {
        try names.sorted().map { name in
            guard ExternalModelValidation.safeName(name) || ModelSegmentationCatalog.paths.contains(name) else { throw ExternalModelError.incomplete }
            // Ordinary HF snapshot files may be links to protected blob storage.
            // New nested package paths must remain inside their selected root.
            let file = ExternalModelValidation.safeName(name)
                ? source.appendingPathComponent(name) : try StoredPath.relative(name, in: source)
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let size = values.fileSize else { throw ExternalModelError.incomplete }
            guard let modified = values.contentModificationDate else { throw VerificationError.missingFileMetadata }
            return FileVersion(name: name, size: size, modified: modified)
        }
    }
    static var known: [ModelSourceDefinition] {
        guard let url = Bundle.module.url(forResource: "model-sources", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([ModelSourceDefinition].self, from: data) else { return [] }
        return entries
    }

    /// Fingerprints contain only public model metadata. Local paths and conversion
    /// reports are never accepted as evidence of repository ownership.
    static func verify(at source: URL, component: ImportableComponent, catalog: [ModelSourceDefinition]) throws
        -> (hashes: [String: String], provenance: ModelSourceProvenance?, versions: [FileVersion]) {
        let manifest = try ExternalModelValidation.manifest(at: source, component: component)
        let beforeVersions = try versions(at: source, names: manifest.map(\.name))
        let names = Set(manifest.map(\.name))
        let candidates = catalog.filter { entry in
            entry.component == component && !entry.files.isEmpty &&
            Set(entry.files.map(\.name)) == names &&
            entry.files.allSatisfy { expected in
                (ExternalModelValidation.safeName(expected.name) || ModelSegmentationCatalog.paths.contains(expected.name)) &&
                manifest.contains { $0.name == expected.name && $0.size == expected.size }
            }
        }
        var hashes: [String: String] = [:]
        var gitHashes: [String: String] = [:]
        for file in manifest {
            try Task.checkCancellation()
            let url = source.appendingPathComponent(file.name)
            let before = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var sha = SHA256()
            var git = Insecure.SHA1()
            git.update(data: Data("blob \(file.size)\0".utf8))
            var count: UInt64 = 0
            while let data = try input.read(upToCount: 8 * 1024 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                count += UInt64(data.count)
                guard count <= file.size else { throw ExternalModelError.changed }
                sha.update(data: data); git.update(data: data)
            }
            let after = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey])
            guard count == file.size, before.fileSize == after.fileSize,
                  before.contentModificationDate == after.contentModificationDate,
                  String(describing: before.fileResourceIdentifier) == String(describing: after.fileResourceIdentifier) else {
                throw ExternalModelError.changed
            }
            hashes[file.name] = sha.finalize().map { String(format: "%02x", $0) }.joined()
            gitHashes[file.name] = git.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let match = candidates.first { entry in
            entry.files.allSatisfy { file in
                switch file.algorithm {
                case "sha256": return hashes[file.name] == file.digest
                case "git-sha1": return gitHashes[file.name] == file.digest
                default: return false
                }
            }
        }
        let provenance = match.map {
            ModelSourceProvenance(repo: $0.repo, revision: $0.revision, label: $0.label,
                                  kind: $0.kind, conversion: $0.conversion, verifiedAt: Date())
        }
        guard try versions(at: source, names: manifest.map(\.name)) == beforeVersions else { throw ExternalModelError.changed }
        return (hashes, provenance, beforeVersions)
    }
}
