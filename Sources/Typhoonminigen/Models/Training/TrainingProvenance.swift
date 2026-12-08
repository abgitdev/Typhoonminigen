import Foundation
import CryptoKit

/// Portable byte identities, with no machine paths. A legacy run has no original receipt;
/// a later observation is labelled explicitly and never presented as its original inputs.
struct TrainingProvenance: Codable, Hashable, Sendable {
    struct File: Codable, Hashable, Sendable { let name: String; let size: Int64; let sha256: String }
    var schema = 1
    let capturedAt: Date
    let origin: String
    let files: [File]
    let digest: String
    var selectedFiles: [String]? = nil

    static func capture(dataset: URL, origin: String, selectedFiles: [String]? = nil) throws -> Self {
        let fm = FileManager.default
        let urls = try selectedFiles.map { try $0.map { try StoredPath.child($0, in: dataset) } }
            // Hidden files are not training inputs (training skips them too); Finder may add a
            // .DS_Store when the folder is browsed, which must not block Resume/Extend.
            ?? fm.contentsOfDirectory(at: dataset, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                      options: [.skipsHiddenFiles])
        let files = try urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  StoredPath.isComponent(url.lastPathComponent) else { throw StoredPath.Failure.invalidName }
            return File(name: url.lastPathComponent, size: Int64(values.fileSize ?? 0), sha256: try FileDigest.sha256(url))
        }
        guard !files.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let digest = SHA256.hash(data: try encoder.encode(files)).map { String(format: "%02x", $0) }.joined()
        return Self(capturedAt: Date(), origin: origin, files: files, digest: digest, selectedFiles: selectedFiles)
    }
    func verify(dataset: URL) throws {
        guard schema == 1 else { throw DataMigration.Failure.futureSchema }
        let actual = try Self.capture(dataset: dataset, origin: origin, selectedFiles: selectedFiles)
        guard actual.files == files, actual.digest == digest else { throw Failure.changedDataset }
    }
    enum Failure: LocalizedError {
        case changedDataset
        var errorDescription: String? { L10n.tr("The frozen dataset or captions changed. Training was not started. Forge a new run to use the changed inputs.") }
    }
}
