extension TrainingViewModel {
    func fixtureArm(_ run: TrainingRun) {
        activeRun = run; activeRunID = run.id; runSessionID = run.runtime.sessionID ?? UUID()
        activeSession = TrainingSession(outputDirectory: run.outputDir)
        stopRequested = false; pauseRequested = false; resumeRequested = false; checkpointRequested = false
        lastAction = nil
    }
    func fixtureStaleEvent() { acceptRunEvent(.step(999, 999, 9), runID: UUID(), sessionID: UUID()) }
    func fixtureEvent(_ event: TrainingService.RunEvent) { handleRunEvent(event) }
    func fixtureFinish() { finalizeState(success: true, message: "Training completed") }
    func fixturePersist() async -> Bool { await persistFinal() }
}
extension TrainingViewModel {
    func fixtureReload() async { reload(); await reloadTask?.value }
    func fixtureDiscardDiverged(_ run: TrainingRun) async {
        guard let first = divergedFromStep else { return }
        await discardDivergedCheckpoints(runID: run.id, outputDir: run.outputDir, from: first)
    }
}
