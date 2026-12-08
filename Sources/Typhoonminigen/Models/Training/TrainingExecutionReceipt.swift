import Foundation

struct TrainingExecutionReceipt: Codable, Sendable {
    var schema = 1
    let sessionID: UUID
    let runID: UUID
    let dataset: TrainingProvenance
    let params: TrainingParams
    let trigger: String
    let models: ModelBundleSelection
    let validationModels: ModelBundleSelection?
    var resumedCheckpoint: TrainingProvenance? = nil
    var resumedStep: Int? = nil
    var weightsOnlyResume: Bool? = nil
    var loadedImageNames: [String]? = nil
    var skippedImageNames: [String]? = nil
    let appVersion: String
    /// Present only when a packaging pipeline supplies exact source identities.
    let appRevision: String?
    let engineRevision: String?
    let capturedAt: Date
    static func readAll(in output: URL) throws -> [Self]? {
        let root = output.appendingPathComponent("input-receipts")
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map {
                let url = try StoredPath.child($0.lastPathComponent, in: root)
                let receipt = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
                guard receipt.schema == 1 else { throw DataMigration.Failure.futureSchema }
                return receipt
            }
    }
    func save(in output: URL) throws {
        let root = try StoredPath.child("input-receipts", in: output)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: root.appendingPathComponent(sessionID.uuidString + ".json"), options: .atomic)
    }
}
