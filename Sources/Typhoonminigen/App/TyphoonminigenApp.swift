import SwiftUI
import AppKit
import Flux2Core
import FluxTextEncoders

@main
struct TyphoonminigenApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    @State private var session: ApplicationSession?
    @State private var startupStarted = false

    init() {
        L10n.configure(defaults: AppRuntime.defaults)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let session {
                    ContentView(generateVM: session.generateVM, galleryVM: session.galleryVM,
                                modelsVM: session.modelsVM, loraVM: session.loraVM,
                                trainingVM: session.trainingVM, systemVM: session.systemVM,
                                telemetry: session.telemetry, sessionStats: session.sessionStats)
                        .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
                        .tint(Color.fxAccent)
                        .background(Color.fxBg)
                        .disabled(session.systemVM.isRemovingData)
                        .task { wireQuitGuard(session) }
                } else {
                    ProgressView(L10n.tr("Preparing library…"))
                }
            }
            .frame(minWidth: WorkspaceLayout.minimumWidth, minHeight: WorkspaceLayout.minimumHeight)
            .environment(\.locale, L10n.locale)
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                L10n.preferences.refreshSystemLocale()
            }
            .task {
                guard !startupStarted else { return }
                startupStarted = true
                // Startup dialogs need the running AppKit event loop. No data-owning
                // stores are created until the writer lease and migration have succeeded.
                await Task.yield()
                session = await ApplicationSession()
                appDelegate.applicationDataDidBecomeReady()
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            // Single-window app: a second window (⌘N) would re-run the onboarding gating
            // (duplicate Tutorial/What's-new sheets, last-writer-wins consent).
            CommandGroup(replacing: .newItem) {}
            // The app ships no Help Book, so the system Help item would only open a modal
            // "Help isn't available" error. In-app help lives on the Help tab.
            CommandGroup(replacing: .help) {}
            // Keep the native About panel (icon + name + version), but add clickable
            // project + Ko-fi links to its credits area.
            CommandGroup(replacing: .appInfo) {
                Button(L10n.tr("About Typhoonminigen")) { showAboutPanel() }
            }
        }
    }

    /// The standard macOS About panel with a credits block holding the project, Ko-fi and
    /// licence-notice links. `.credits` takes an NSAttributedString; the `.link` attribute makes
    /// each line clickable, and `.foregroundColor` pins them to the brand amber.
    private func showAboutPanel() {
        let accent = NSColor(srgbRed: 0xD8/255.0, green: 0xA0/255.0, blue: 0x6E/255.0, alpha: 1)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.paragraphSpacing = 3

        let credits = NSMutableAttributedString()
        func line(_ text: String, _ url: String, last: Bool = false) {
            credits.append(NSAttributedString(string: text, attributes: [
                .link: URL(string: url)!,
                .foregroundColor: accent,
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .paragraphStyle: para,
            ]))
            if !last { credits.append(NSAttributedString(string: "\n")) }
        }
        line(L10n.tr("Project on GitHub"), "https://github.com/abgitdev/Typhoonminigen")
        line(L10n.tr("Support on Ko-fi"), "https://ko-fi.com/abgitdev")
        if let url = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "ThirdPartyNotices") {
            line(L10n.tr("Third-party licenses and notices"), url.absoluteString, last: true)
        }

        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }

    /// Quit-confirmation: name the work Cmd-Q would kill. Wired through the adaptor's instance — `NSApp.delegate` is SwiftUI's
    /// own wrapper under @NSApplicationDelegateAdaptor, so casting it to AppDelegate
    /// returns nil and the guard would be dead code.
    private func wireQuitGuard(_ session: ApplicationSession) {
        let systemVM = session.systemVM
        let generateVM = session.generateVM
        let modelsVM = session.modelsVM
        let trainingVM = session.trainingVM
        let loraVM = session.loraVM
        // "Remove all data" ends in a self-initiated terminate — it must skip the quit-confirm
        // modal (the guard would re-interrogate the user over freshly-wiped state, and
        // isBusyProvider reads stores that were just reset).
        systemVM.bypassQuitGuard = { [weak appDelegate] in appDelegate?.bypassNextQuitConfirmation() }
        appDelegate.busyWorkDescription = { [generateVM, modelsVM, trainingVM, loraVM] in
            if CustomRecipeStore.shared.hasPendingSave {
                return L10n.tr("A card is still being saved. Quitting now may discard the changes.")
            }
            if trainingVM.hasPendingFinalState {
                return L10n.tr("The final training state has not been saved yet — wait for saving or retry before quitting.")
            }
            if trainingVM.isTrainingActive {
                let step = trainingVM.activeRun?.runtime.currentStep ?? 0
                return L10n.tr("A LoRA training is running (step \(step)) — quitting now loses progress since the last checkpoint.")
            }
            if trainingVM.captioning {
                return L10n.tr("Auto-captioning is running — finished captions are kept, the current image's is lost.")
            }
            if trainingVM.forging {
                return L10n.tr("A dataset is being frozen for training — quitting now abandons the run being forged.")
            }
            if generateVM.queueRunning || generateVM.isBusy {
                let pending = generateVM.queue.count
                return pending > 1
                    ? L10n.tr("A render queue is running (\(pending) items) — the work in progress will be lost.")
                    : L10n.tr("A render is in progress — the image being made will be lost.")
            }
            if modelsVM.setup.activeJobID != nil || modelsVM.setup.preparing {
                return L10n.tr("A model download is running — it stops if you quit (finished files are kept and reused).")
            }
            if modelsVM.setup.importing {
                return L10n.tr("A weights import is in progress — quitting now can leave a half-imported model.")
            }
            if loraVM.urlDownloading {
                return L10n.tr("An adapter download is running — it stops if you quit (partial file is kept for resume).")
            }
            if loraVM.editBusy {
                return L10n.tr("A LoRA bake/merge is writing a new adapter file — quitting now abandons it.")
            }
            // Covers BOTH upscale entry points (canvas and gallery detail) — the child
            // process is global to the app.
            if UpscaleService.isBusy { return L10n.tr("An upscale is running — it will be terminated.") }
            if generateVM.isDescribing { return L10n.tr("The AI is describing your references — the result will be lost.") }
            return nil
        }
        appDelegate.prepareForTermination = { [session] in
            // Settings persist as they change, so an untouched Region visit is undone first.
            session.generateVM.endRegionEditingForTermination()
            AppOperationGate.shared.beginShutdown()
            session.generateVM.cancelForTermination()
            session.trainingVM.cancelForTermination()
            session.modelsVM.setup.cancelForTermination()
            session.loraVM.cancelURLImport()
            UpscaleService.terminateCurrent()
            while !AppOperationGate.shared.isDrained {
                try? await Task.sleep(for: .milliseconds(50))
            }
            await session.releaseModelsForTermination()
        }
        appDelegate.installCloseGuard()
    }
}

/// Created once, after AppKit starts but before any data-dependent view.
@MainActor
private final class ApplicationSession {
    let engine: FluxEngine
    let generateVM: GenerateViewModel
    let galleryVM: GalleryViewModel
    let modelsVM: ModelsViewModel
    let loraVM: LoRAViewModel
    let trainingVM: TrainingViewModel
    let systemVM: SystemViewModel

    let telemetry: TelemetryService
    let sessionStats: SessionStats

    init() async {
        do {
            try AppRuntime.prepare()
            if CommandLine.arguments.contains("--rollback-library") {
                let archive = try DataMigration.rollback(destination: AppPaths.appSupport)
                let alert = NSAlert()
                alert.messageText = L10n.tr("Library rollback completed")
                alert.informativeText = L10n.tr("You can now reopen the older application with the surviving original library. New data is preserved in \(archive.lastPathComponent). Gallery deletions apply to all retained library copies, so deleted generations are not restored by rollback. This version's settings remain in its separate preferences domain.")
                _ = Self.startupAlert(alert)
                exit(EXIT_SUCCESS)
            }
            if (!AppRuntime.isIsolated || ProcessInfo.processInfo.environment["TYPHOON_ISOLATED_MIGRATION_UI"] == "1"),
               DataMigration.shouldImportLegacy(into: AppPaths.appSupport),
               FileManager.default.fileExists(atPath: AppPaths.legacySupport.path),
               !FileManager.default.fileExists(atPath: AppPaths.appSupport.path) {
                let bytes = try DataMigration.estimatedBytes(AppPaths.legacySupport)
                let alert = NSAlert()
                alert.messageText = L10n.tr("Prepare a separate library for this version")
                alert.informativeText = L10n.tr("Your original library will be kept for rollback. Gallery deletions will also remove matching generations from the original library and all retained migration copies. Close older copies of Typhoonminigen first. Local files total \(ByteFormat.string(bytes)); APFS copies can share unchanged disk blocks. External models stay in place. Copying and verification may take a few minutes.")
                alert.addButton(withTitle: L10n.tr("Continue"))
                alert.addButton(withTitle: L10n.tr("Quit"))
                guard Self.startupAlert(alert) == .alertFirstButtonReturn else { exit(EXIT_SUCCESS) }
            }
            // Upgrade writes into a distinct root. The 2.x source stays available for rollback.
            try DataMigration.prepare(source: AppPaths.legacySupport, destination: AppPaths.appSupport) { stage in
                try MigrationValidation.prepare(stage, source: AppPaths.legacySupport, destination: AppPaths.appSupport)
            }
            if !AppRuntime.isIsolated, DataMigration.shouldImportLegacy(into: AppPaths.appSupport), !AppRuntime.defaults.bool(forKey: "storage3PreferencesMigrated") {
                let legacy = UserDefaults.standard.persistentDomain(forName: "com.personal.typhoonminigen") ?? [:]
                for (key, value) in legacy where key != HFToken.userDefaultsKey { AppRuntime.defaults.set(value, forKey: key) }
                AppRuntime.defaults.set(true, forKey: "storage3PreferencesMigrated")
            }
            AppPaths.bootstrap()
            // A category only: no path and no user text.
            ModelSetupStateStore.reportFlushFailure = { AppLog.error("Discard journal flush failed") }
            if !AppRuntime.isIsolated, !AppRuntime.defaults.bool(forKey: "storage3MigrationWarningsSeen") {
                let manifest = try JSONDecoder().decode(DataMigration.Manifest.self, from: Data(contentsOf: DataMigration.manifestURL(AppPaths.appSupport)))
                if !manifest.warnings.isEmpty {
                    let alert = NSAlert()
                    alert.messageText = L10n.tr("Some older files need attention")
                    alert.informativeText = L10n.tr("Your original library is preserved. These files were unavailable during migration; restore or reconnect them before continuing the affected work.") + "\n\n" + manifest.warnings.prefix(12).joined(separator: "\n")
                    _ = Self.startupAlert(alert)
                }
                AppRuntime.defaults.set(true, forKey: "storage3MigrationWarningsSeen")
            }
            if DataMigration.hasLinkedImages(in: AppPaths.appSupport) {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L10n.tr("Linked Images folder is not supported")
                alert.informativeText = L10n.tr("The Images folder is a link to another location. New images cannot be saved and Gallery items cannot be deleted while it is a link. Quit the app, replace the link with a regular folder and copy your images into it, then start the app again. Remove all data does not delete files in the linked location.")
                _ = Self.startupAlert(alert)
            }
        }
        catch {
            if AppRuntime.isIsolated {
                print("Isolated startup failed: \(error.localizedDescription)")
                exit(EXIT_FAILURE)
            }
            let alert = NSAlert()
            alert.messageText = L10n.tr("Typhoonminigen could not open its data")
            alert.informativeText = error.localizedDescription
            _ = Self.startupAlert(alert)
            exit(EXIT_FAILURE)
        }
        ModelRegistry.customModelsDirectory = AppPaths.models
        TextEncoderModelDownloader.customModelsDirectory = AppPaths.models
        TextEncoderModelDownloader.allowLegacyCacheLookup = !AppRuntime.isIsolated
        TextEncoderModelDownloader.reconfigureHubApi()
        await Task.detached(priority: .utility) { ExternalModelStore.shared.recoverPendingDeletions() }.value
        ExternalModels.configure()
        let engine = FluxEngine()
        let store = GenerationStore()       // shared: Generate saves into it, Gallery reads it
        let loraStore = LoRAStore()         // shared: LoRA tab manages, Generate picks
        let trainingStore = TrainingStore() // LoRA-training workshops + runs
        // Training crash residue can only be told apart against the run index (see sweepResidue).
        Task { try? await trainingStore.sweepResidue() }
        let telemetry = TelemetryService()  // shared: status bar + rail + System screen
        let stats = SessionStats()
        let gvm = GenerateViewModel(engine: engine, store: store, loraStore: loraStore, sessionStats: stats)
        let svm = SystemViewModel(engine: engine, telemetry: telemetry, store: store)
        let mvm = ModelsViewModel()
        let lvm = LoRAViewModel(store: loraStore)
        let tvm = TrainingViewModel(store: trainingStore, engine: engine, loraStore: loraStore)
        // SystemViewModel needs to know if a generation OR a VLM describe is in flight
        // before clearing the MLX cache (both hold the global pool).
        // Also block while a model download/import is in flight: removeAllData/clearCaches delete
        // the Models tree the downloader is still writing into (the quit-guard already checks these).
        // A LoRA training also holds the global MLX pool — never clear the cache under it.
        svm.isBusyProvider = { [weak gvm, weak mvm, weak tvm, weak lvm] in
            (gvm?.isBusy ?? false) || (gvm?.isDescribing ?? false)
            // queueRunning: between queue items isBusy flickers false — a wipe/cache-clear
            // landing in that gap would run under a queue that immediately resumes rendering.
            || (gvm?.queueRunning ?? false)
            || (mvm?.setup.busy ?? false)
            || !(tvm?.fullyIdle ?? true)
            // Caption jobs hold the engine latch and the MLX pool just like a full
            // training; a forge is mid-write in the Training tree removeAllData would delete.
            || (tvm?.captioning ?? false) || (tvm?.forging ?? false)
            // LoRA URL-import streams into LoRAs/.url-import, and a bake/merge is mid-write of
            // a new adapter file — both trees are exactly what removeAllData deletes.
            || (lvm?.urlDownloading ?? false) || (lvm?.editBusy ?? false)
            || UpscaleService.isBusy
        }
        mvm.setup.sourceInUse = { [weak gvm, weak tvm] artifact in
            if (gvm?.isBusy ?? false) || (gvm?.isDescribing ?? false) || (gvm?.queueRunning ?? false)
                || !(tvm?.fullyIdle ?? true) || (tvm?.captioning ?? false) || (tvm?.forging ?? false) { return true }
            if await engine.holdsArtifact(artifact.id) { return true }
            guard artifact.record.component == .sam21Tiny else { return false }
            return await Task.detached(priority: .utility) {
                ImagePromptedSegmentation.shared.hasLoadedModel
            }.value
        }
        // Cross-queue handoff: "Run all" during a training arms the generation queue; the trainer
        // pings back the moment its runs/queue/captioning are all idle and the queue auto-starts.
        gvm.isTrainingBusy = { [weak tvm] in !(tvm?.fullyIdle ?? true) }
        tvm.onFullyIdle = { [weak gvm] in gvm?.trainingDidBecomeIdle() }
        // Reverse handoff: the engine latch is exclusive, so a queued training/caption job bails
        // (re-queued at the head) when Describe/Ask/Compare hold it — re-drain when they finish.
        gvm.onDescribeIdle = { [weak tvm] in tvm?.generationDescribeDidEnd() }
        // …and the same re-drain when a generation queue ends: a training/caption job queued
        // while a render ran would otherwise stall at the trainer's queue head forever.
        gvm.onGenerationIdle = { [weak tvm] in tvm?.generationQueueDidEnd() }
        // …and the forward guard for the same seam: between two queue items the engine latch is
        // briefly open — the trainer must PARK there, not claim (it would burn the rest of the
        // render queue and evict the model mid-run).
        tvm.generationQueueBusy = { [weak gvm] in gvm?.queueRunning ?? false }
        // The header model chip reads GenerateViewModel — re-sync it the moment the
        // Models/System tabs unload, download, or delete a model.
        let syncChip: () -> Void = { [weak gvm] in Task { @MainActor in await gvm?.syncModelState() } }
        mvm.setup.queuePins = gvm.modelConnectionPins
        mvm.onModelStateChange = { [weak gvm] in
            gvm?.refreshRegionAvailability()
            gvm?.refreshImageEditAvailability()
            syncChip()
        }
        mvm.setup.onUse = { [weak gvm] tier, quality in
            gvm?.tier = tier; gvm?.quality = quality
            syncChip()
        }
        // The sheet says the card now uses that precision: Generate on the same model follows it
        // when its own precision could not run because a part was never connected. Its model is
        // never changed; Region on Klein 9B keeps the Compact precision it needs (on 4B, Region
        // uses Generate's own), and a moved folder or an unplugged disk keeps Generate's precision
        // so it works again once the part is back.
        mvm.setup.onPrecisionTaken = { [weak gvm] tier, quality in
            guard let gvm, gvm.tier == tier, gvm.modelMissing || gvm.encoderMissing,
                  !(gvm.regionEnabled && tier == .klein9B), !gvm.generationPartUnavailable else { return }
            gvm.quality = quality
        }
        svm.onModelStateChange = syncChip
        // Warn when the composed queue still references the adapter being deleted.
        lvm.queueUsesAdapter = { [weak gvm] name in gvm?.queuedItemsReference(loraFileName: name) ?? false }
        // Created here so System's Repair Library and "Remove all data" can refresh it.
        let gallery = GalleryViewModel(store: store)
        svm.onDataRemoved = { [weak gallery] in gallery?.reload() }
        svm.onDeletionRecovered = { [weak gallery, weak gvm, weak svm] receipt in
            gallery?.forgetGenerations([], receipt: receipt)
            gvm?.forgetGenerations([], receipt: receipt)
            svm?.refreshLogs()
        }
        gallery.isUsingGenerations = { [weak gvm] in
            (gvm?.isBusy ?? false) || (gvm?.queueRunning ?? false) || (gvm?.isDescribing ?? false)
        }
        gallery.onGenerationsDeleted = { [weak gvm, weak svm] removed, receipt in
            gvm?.forgetGenerations(removed, receipt: receipt)
            svm?.refreshLogs()
        }
        gvm.onGenerationsDeleted = { [weak gallery, weak svm] removed, receipt in
            gallery?.forgetGenerations(removed, receipt: receipt)
            svm?.refreshLogs()
        }
        svm.onAllDataRemoved = { [weak gvm, weak gallery] in
            gallery?.forgetAllGenerationData()
            gvm?.forgetAllGenerationData()
        }
        self.engine = engine
        self.generateVM = gvm
        self.galleryVM = gallery
        self.modelsVM = mvm
        self.loraVM = lvm
        self.trainingVM = tvm
        self.systemVM = svm
        self.telemetry = telemetry
        self.sessionStats = stats
    }

    func releaseModelsForTermination() async {
        // The idle-unload timer may already own teardown without a data lease.
        // Join that engine owner too; false means another owner is still live.
        while !(await engine.freeMemory()) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        await Task.detached(priority: .utility) { ImagePromptedSegmentation.shared.unload() }.value
    }

    private static func startupAlert(_ alert: NSAlert) -> NSApplication.ModalResponse {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        application.activate()
        return alert.runModal()
    }

}

/// Handles launch-time setup that needs AppKit / the engine.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Wired by `wireQuitGuard`: returns a human description of work that would be lost by
    /// quitting now (render in flight / queue / download / upscale), or nil when idle.
    var busyWorkDescription: (@MainActor () -> String?)? = nil

    /// Set just before WE trigger termination from the close-button guard, so we don't prompt twice.
    private var bypassQuitConfirm = false

    /// For SELF-INITIATED terminations outside the close-button path (SystemViewModel's
    /// "Remove all data" delayed quit): arm the same bypass so applicationShouldTerminate
    /// doesn't raise the "Quit anyway?" modal over an app whose data was just wiped — the
    /// user already confirmed the wipe, and the busy probe reads freshly-reset stores.
    @MainActor func bypassNextQuitConfirmation() { bypassQuitConfirm = true }

    var prepareForTermination: (@MainActor () async -> Void)?
    private let termination = AppTerminationCoordinator()

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if termination.started { return .terminateLater }
        if !bypassQuitConfirm, let work = busyWorkDescription?() {
            let alert = NSAlert()
            alert.messageText = L10n.tr("Quit Typhoonminigen?")
            alert.informativeText = work
            alert.alertStyle = .warning
            alert.addButton(withTitle: L10n.tr("Quit Anyway"))
            alert.addButton(withTitle: L10n.tr("Keep Working"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        guard let prepareForTermination else { return .terminateNow }
        termination.start(cleanup: prepareForTermination, finished: {
            sender.reply(toApplicationShouldTerminate: true)
        }, timedOut: {
            // A hung native worker must never race C++ global destruction. The OS
            // reclaims its GPU/process resources; _exit deliberately skips atexit.
            UpscaleService.terminateCurrent()
            _exit(EXIT_SUCCESS)
        })
        return .terminateLater
    }

    /// Re-route the red close button so a click with work in progress confirms BEFORE the window
    /// closes. The default order closes the window first, then asks — so "Keep Working" would leave
    /// the app running with no visible window. Intercepting the button keeps the window open when
    /// the user declines.
    @MainActor func installCloseGuard() {
        guard let window = NSApp.windows.first(where: { $0.standardWindowButton(.closeButton) != nil }),
              let closeButton = window.standardWindowButton(.closeButton) else { return }
        closeButton.target = self
        closeButton.action = #selector(handleCloseButton(_:))
    }

    @objc @MainActor private func handleCloseButton(_ sender: NSButton) {
        guard let describe = busyWorkDescription, let work = describe() else {
            NSApp.terminate(nil)   // idle: the X quits
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.tr("Close Typhoonminigen?")
        alert.informativeText = work
        alert.alertStyle = .warning
        alert.addButton(withTitle: L10n.tr("Quit Anyway"))
        alert.addButton(withTitle: L10n.tr("Keep Working"))
        if alert.runModal() == .alertFirstButtonReturn {
            bypassQuitConfirm = true
            NSApp.terminate(nil)
        }
        // "Keep Working" → do nothing: the window stays open and the render keeps going.
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // When launched from a SwiftPM executable, force a proper foreground app.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate()

    }

    /// Called after the storage lease and migration are ready, never during early AppKit setup.
    func applicationDataDidBecomeReady() {
        // Queue-finished banners should show even when the app is frontmost.
        QueueNotifier.installDelegate()

        // Shared system temporary files are not owned by this application and are left alone.
        // Only OUR OWN crash residue is swept: stranded LoRA import/bake temps, the smoke-run
        // dir and stale .url-import staging — age-gated, exact-name-matched, symlink-safe
        // (see MaintenanceService.sweepTempResidue).
        Task.detached(priority: .utility) {
            MaintenanceService.sweepTempResidue()
            LoRAViewModel.sweepURLImportStaging()   // also drops pre-2.9 readable staging names
        }

        AppLog.info("Typhoonminigen launched")
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Don't orphan a GPU-heavy realesrgan child to launchd if the user quits mid-upscale.
        UpscaleService.terminateCurrent()
        // Drag promises are useless after exit; left in place, the pasteboard server tries to
        // materialize them during teardown (and logs the file's path if the image was deleted).
        NSPasteboard(name: .drag).clearContents()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
