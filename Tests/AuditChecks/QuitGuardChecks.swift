import Foundation

enum L10n { static func tr(_ value: String) -> String { value } }
struct Runtime { var currentStep = 1 }
struct Run { var runtime = Runtime() }
final class Training {
    var activeRunID: UUID?; var activeRun: Run?; var finishingRun = false
    var captioning = false; var forging = false
    var finalizingRunID: UUID?; var unsavedRunStateID: UUID?; var retryingRunState = false
    var isTrainingActive: Bool { activeRunID != nil }
    // PRODUCTION_PENDING_STATE
}
final class Generate { var queueRunning = false; var isBusy = false; var queue: [Int] = []; var isDescribing = false }
final class Setup { var activeJobID: UUID?; var preparing = false; var importing = false }
final class Models { var setup = Setup() }
final class Lora { var urlDownloading = false; var editBusy = false }
final class CustomRecipeStore: @unchecked Sendable {
    static let shared = CustomRecipeStore(); var hasPendingSave = false
}
enum UpscaleService { nonisolated(unsafe) static var isBusy = false }
func describe(_ trainingVM: Training, _ generateVM: Generate, _ modelsVM: Models, _ loraVM: Lora) -> String? {
    // PRODUCTION_QUIT_GUARD
}
@main enum QuitGuardChecks {
    struct Failure: Error {}
    static func check(_ name: String, guarded: Bool = true, prepare: (Training, Generate, Models, Lora) -> Void) throws {
        let training = Training(), generate = Generate(), models = Models(), lora = Lora()
        CustomRecipeStore.shared.hasPendingSave = false
        UpscaleService.isBusy = false
        prepare(training, generate, models, lora)
        let message = describe(training, generate, models, lora)
        guard (message != nil) == guarded else { throw Failure() }
        if training.hasPendingFinalState {
            guard message?.contains("has not been saved") == true, message?.contains("step") == false else { throw Failure() }
        }
        print("PASS quit guard: " + name)
    }
    static func main() throws {
        try check("idle", guarded: false) { _, _, _, _ in }
        try check("card preview save") { _, _, _, _ in CustomRecipeStore.shared.hasPendingSave = true }
        try check("training") { t, _, _, _ in t.activeRunID = UUID(); t.activeRun = Run() }
        try check("final persistence await") { t, _, _, _ in t.finishingRun = true }
        try check("finalizing run") { t, _, _, _ in t.finalizingRunID = UUID() }
        try check("unsaved terminal state") { t, _, _, _ in t.unsavedRunStateID = UUID() }
        try check("retrying terminal state") { t, _, _, _ in t.retryingRunState = true }
        try check("render") { _, g, _, _ in g.isBusy = true }
        try check("render queue") { _, g, _, _ in g.queueRunning = true }
        try check("setup download") { _, _, m, _ in m.setup.activeJobID = UUID() }
        try check("setup preparation") { _, _, m, _ in m.setup.preparing = true }
        try check("setup import") { _, _, m, _ in m.setup.importing = true }
        try check("adapter download") { _, _, _, l in l.urlDownloading = true }
        try check("adapter bake") { _, _, _, l in l.editBusy = true }
        try check("upscale") { _, _, _, _ in UpscaleService.isBusy = true }
        try check("describe") { _, g, _, _ in g.isDescribing = true }
        try check("captions") { t, _, _, _ in t.captioning = true }
        try check("forge") { t, _, _, _ in t.forging = true }
    }
}
