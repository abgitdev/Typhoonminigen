import Flux2Core
import FluxTextEncoders

extension ExternalModelStore {
    static let shared = ExternalModelStore(
        modelsRoot: AppPaths.models,
        index: AppPaths.appSupport.appendingPathComponent("external-models.json"),
        forbiddenRoots: [AppPaths.appSupport, AppPaths.caches, AppPaths.logs, AppRuntime.temporaryDirectory])
}

enum ExternalModels {
    static func configure() {
        Flux2ModelDownloader.externalModelResolver = { try ExternalModelStore.shared.resolve(canonical: $0) }
        TextEncoderModelDownloader.externalModelResolver = { try ExternalModelStore.shared.resolve(canonical: $0) }
    }

    static func requireGenerationSources(_ request: GenerationRequest) throws {
        let selection = try request.modelSelection ?? ModelsLibrary.selection(components: request.modelComponents)
        guard selection.references.map(\.component) == request.modelComponents else { throw ExternalModelError.changed }
        _ = try ModelsLibrary.resolve(selection)
    }
}
