extension FluxEngine {
    nonisolated static func fixtureFusionContentChanges(_ request: GenerationRequest, at url: URL) throws -> Bool {
        func key(_ req: GenerationRequest) throws -> [FusedLoRA] {
            // PRODUCTION_FUSION_PREPARATION
            return wantFused
        }
        let timestamp = Date(timeIntervalSince1970: 1_000_000)
        let fm = FileManager.default
        var request = request
        request.loras = [LoRAUse(path: url.path, name: "synthetic", scale: 1)]
        try Data([0, 1, 2, 3]).write(to: url)
        try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        let first = try key(request)
        guard try key(request) == first else { return false }
        try Data([4, 5, 6, 7]).write(to: url)
        try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
        let changed = try key(request)
        return first != changed
    }
}
