extension GenerateViewModel {
    func fixtureStartQueue(_ requests: [GenerationRequest]) {
        queue = requests.map { QueueItem(request: $0, referenceImages: [], label: "Synthetic recovery check") }
        startQueue()
    }
    func fixtureResumeQueue() { startQueue() }
    func fixtureRunOne(_ request: GenerationRequest) async -> Bool {
        await runOne(.init(request: request, referenceImages: [], label: "Synthetic state check"))
    }
}
