import Foundation

/// Facts read from a supported checkpoint, kept separate from requested runtime settings.
struct ModelArtifactDetails: Codable, Hashable, Sendable {
    let architecture: String
    let format: String
    let storedPrecision: String
    let tensorCount: Int
    let tensorSchemaVerified: Bool

    var verificationSummary: String {
        tensorSchemaVerified ? L10n.tr("Tensor names, shapes and types verified")
            : L10n.tr("File structure checked; tensor compatibility not verified")
    }
}

struct ModelSourceProvenance: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case standard, uncensored }
    let repo: String
    let revision: String?
    let label: String
    let kind: Kind
    let conversion: String?
    let verifiedAt: Date
}

/// Produced by FluxEngine only after a successful render. Old gallery records have no snapshot.
struct ModelRuntimeSnapshot: Codable, Hashable, Sendable {
    let selection: ModelBundleSelection
    let transformerPrecision: String
    let encoderPrecision: String
    let vaePrecision: String
}
