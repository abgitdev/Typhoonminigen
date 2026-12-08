import SwiftUI
import Observation
import AppKit

@MainActor
@Observable
final class SystemViewModel {
    let telemetry: TelemetryService     // shared, app-lifetime (status bar + rail also read it)
    private var logRevision = 0
    /// Never retain a second copy of lines erased from AppLog by a gallery deletion.
    var logLines: [String] {
        _ = logRevision
        return Array(AppLog.shared.recent().suffix(200).reversed())
    }
    var lastAction: ActionMessage? = nil
    private(set) var isRemovingData = false
    @ObservationIgnored private var maintenanceLease: AppOperationGate.Lease?

    private let engine: FluxEngine
    private let store: GenerationStore   // wiped by removeAllData so the gallery keeps no "missing" ghosts
    // Injected by TyphoonminigenApp so maintenance actions refuse to run while work is in flight.
    @ObservationIgnored var isBusyProvider: (() -> Bool)?
    /// Fired after freeMemory() so the header model chip re-syncs immediately.
    @ObservationIgnored var onModelStateChange: (() -> Void)? = nil
    /// Fired after Repair Library so the Gallery view refreshes its stored records.
    @ObservationIgnored var onDataRemoved: (() -> Void)? = nil
    /// Deliver recovered deletion keys before any reload can discard the completed journal.
    @ObservationIgnored var onDeletionRecovered: ((GenerationStore.DeletionReceipt) -> Void)? = nil
    /// Erase view-model memory after the whole data tree has been removed. No disk writes.
    @ObservationIgnored var onAllDataRemoved: (() -> Void)? = nil
    /// Arms AppDelegate's quit-confirm bypass (wired in TyphoonminigenApp.wireQuitGuard) —
    /// called right before removeAllData()'s self-initiated terminate so the quit-guard modal
    /// can't re-interrogate the user over freshly-wiped state.
    @ObservationIgnored var bypassQuitGuard: (() -> Void)? = nil

    init(engine: FluxEngine, telemetry: TelemetryService, store: GenerationStore) {
        self.engine = engine
        self.telemetry = telemetry
        self.store = store
    }

    func onAppear() {
        telemetry.start()   // idempotent; the shared sampler is already running
        refreshLogs()
    }

    func refreshLogs() {
        logRevision &+= 1
    }

    private func beginDataOperation() -> AppOperationGate.Lease? {
        do { return try AppOperationGate.shared.beginOperation() }
        catch { lastAction = .error(error); return nil }
    }

    func clearLogs() {
        guard let operation = beginDataOperation() else { return }
        defer { operation.finish() }
        let result = MaintenanceService.clearLogs()
        refreshLogs()
        if result.remaining == 0, result.failures == 0 {
            lastAction = .ok(localized: "Logs cleared — freed \(ByteFormat.message(result.freed)) (0 bytes left).")
        } else {
            // These logs hold seeds / file names / LoRA names — don't claim erasure that didn't happen.
            lastAction = .error(localized: "Log cleanup incomplete — \(result.failures) operation(s) failed. Try again.")
        }
    }

    func clearCaches() {
        guard let operation = beginDataOperation() else { return }
        // Clearing the MLX buffer pool during generation can corrupt in-flight GPU buffers
        if isBusyProvider?() == true {
            lastAction = .error(localized: "Busy — a render, describe, download, import or upscale is running. Try again when it finishes.")
            return
        }
        lastAction = .ok(localized: "Clearing cache…")
        Task { @MainActor in
            defer { operation.finish() }
            // Walk + delete the caches tree OFF the main actor so the window doesn't beachball.
            let result = await Task.detached(priority: .userInitiated) { MaintenanceService.clearCaches() }.value
            // Re-gate the GPU-pool flush: the FS walk ran off-actor, so a generation could have begun
            // in the gap. Only flush if still idle (closes that TOCTOU window).
            if isBusyProvider?() != true { MaintenanceService.clearMLXPool() }
            // Don't report a clean clear over a locked/undeletable item — every failure was
            // already AppLog.error'd by MaintenanceService, so "see the log" actually works.
            if result.failures.isEmpty {
                lastAction = .ok(localized: result.freed > 0
                    ? L10n.message("Cache cleared — freed \(ByteFormat.message(result.freed)).")
                    : L10n.message("Cache already empty — 0 bytes."))
                AppLog.info("Cache cleared")
            } else {
                lastAction = .error(localized: (result.failures.count == 1
                    ? L10n.message("Cache partially cleared — freed \(ByteFormat.message(result.freed)), \(result.failures.count) item couldn't be deleted (see the log below).")
                    : L10n.message("Cache partially cleared — freed \(ByteFormat.message(result.freed)), \(result.failures.count) items couldn't be deleted (see the log below).")))
            }
            refreshLogs()
        }
    }

    /// Repair Library: reconcile the gallery index with the images folder (adopt recipe-bearing
    /// strays, quarantine unreadable ones, prune dead records). Safe while idle only — a render
    /// mid-save could race the scan.
    func repairLibrary() {
        guard let operation = beginDataOperation() else { return }
        if isBusyProvider?() == true {
            lastAction = .error(localized: "Busy — a render, describe, download, import or upscale is running. Try again when it finishes.")
            return
        }
        lastAction = .ok(localized: "Repairing library…")
        Task { @MainActor in
            defer { operation.finish() }
            do {
            let r = try await store.repairLibraryWithReceipt()
            onDeletionRecovered?(r.receipt)
            onDataRemoved?()   // reload the gallery view from the repaired index
            if r.adopted == 0, r.quarantined == 0, r.pruned == 0 {
                lastAction = .ok(localized: "Library is already in sync — nothing to repair.")
            } else {
                var parts: [L10n.Message] = []
                if r.adopted > 0 { parts.append((r.adopted == 1
                    ? L10n.message("\(r.adopted) image adopted from their embedded recipes")
                    : L10n.message("\(r.adopted) images adopted from their embedded recipes"))) }
                if r.pruned > 0 { parts.append((r.pruned == 1
                    ? L10n.message("\(r.pruned) dead record removed")
                    : L10n.message("\(r.pruned) dead records removed"))) }
                if r.quarantined > 0 { parts.append((r.quarantined == 1
                    ? L10n.message("\(r.quarantined) file without a recipe moved to Images/Quarantine")
                    : L10n.message("\(r.quarantined) files without a recipe moved to Images/Quarantine"))) }
                var summary = [L10n.message("Repaired — ")]
                for (index, part) in parts.enumerated() {
                    if index > 0 { summary.append(", ") }
                    summary.append(part)
                }
                summary.append(".")
                lastAction = .ok(localizedParts: summary)
            }
            refreshLogs()
            } catch {
                if let failure = error as? GenerationStore.DeletionFailure {
                    onDeletionRecovered?(failure.receipt)
                    onDataRemoved?()
                }
                lastAction = .error(error)
                refreshLogs()
            }
        }
    }

    func freeMemory() {
        guard let operation = beginDataOperation() else { return }
        Task { @MainActor in
            defer { operation.finish() }
            let freed = await engine.freeMemory()
            if freed {
                await Task.detached(priority: .userInitiated) { ImagePromptedSegmentation.shared.unload() }.value
                AppLog.info("Model unloaded from memory (System)")
                lastAction = .ok(localized: "Model unloaded from memory.")
            } else {
                lastAction = .error(localized: "The model is in use (a render or describe is running) — try again when it finishes.")
            }
            refreshLogs()
            onModelStateChange?()
        }
    }

    /// Remove current and legacy app-owned data after unloading resident models. Shared
    /// download caches and external originals are preserved; partial failures remain visible.
    func removeAllData() {
        if isBusyProvider?() == true {
            lastAction = .error(localized: "Busy — a render, describe, download, import or upscale is running. Try again when it finishes.")
            return
        }
        do {
            maintenanceLease = try AppOperationGate.shared.beginMaintenance()
            isRemovingData = true
        } catch {
            lastAction = .error(error)
            return
        }
        Task { @MainActor in
            // Unload any resident model so nothing is mid-read. `false` means the engine latch
            // is HELD — a render/describe/cold load slipped in between the isBusyProvider check
            // above and this suspension point (the check itself can't see a cold load that
            // started this instant). Proceeding would wipe the Models tree under an in-flight
            // read, so bail honestly instead.
            let unloaded = await engine.freeMemory()
            if !unloaded {
                maintenanceLease?.finish()
                maintenanceLease = nil
                isRemovingData = false
                lastAction = .error(localized: "Busy — a render, describe or model load started just now. Nothing was deleted; try again when it finishes.")
                return
            }
            await Task.detached(priority: .userInitiated) { ImagePromptedSegmentation.shared.unload() }.value
            // Walk + delete the multi-GB Models/HF-cache tree OFF the main actor; on the main
            // actor it would beachball the window for seconds-to-minutes.
            let report = await Task.detached(priority: .userInitiated) { MaintenanceService.removeAllData() }.value
            // Keep maintenance until shutdown permanently closes admission. Memory
            // cleanup must not recreate files in the directory just removed.
            await store.forgetInMemory()
            onAllDataRemoved?()
            // Linked locations are named in every outcome, never replaced by a later message.
            // At most five locations keep the message readable; the rest are counted.
            var linked: [L10n.Message] = report.linkedLocations.prefix(5).map { location in
                L10n.message("A folder of the app's data is a link to another location. Remove all data does not delete files there: \(location.path). Delete them in Finder if you no longer need them.")
            }
            if report.linkedLocations.count > 5 {
                linked.append(L10n.message("…and \(report.linkedLocations.count - 5) more."))
            }
            linked += report.uncheckedFolders.map { folder in
                L10n.message("Some folders in \(folder.path) could not be checked for links to other locations, so files may remain there.")
            }
            if report.keptLinks {
                linked.append(L10n.message("The app will use the files there again while the link exists."))
            }
            // The parts of an error result; a later preferences failure is added to them.
            var parts = linked
            if report.failures.isEmpty && linked.isEmpty {
                lastAction = .ok(localized: "Removed all models & data — freed \(ByteFormat.message(report.freed)). Quitting now so nothing is left behind — then drag the app to the Trash.")
            } else if report.failures.isEmpty {
                parts.append(L10n.message("Everything else was removed — freed \(ByteFormat.message(report.freed)). Quitting now — then drag the app to the Trash."))
                lastAction = .error(localizedParts: parts, separator: "\n")
            } else {
                parts.append(L10n.message("Cleanup incomplete — \(report.failures.count) operation(s) failed. Quitting now; reopen the app and retry Remove all data."))
                lastAction = .error(localizedParts: parts, separator: "\n")
            }
            onModelStateChange?()
            refreshLogs()
            // Purge the settings domain LAST. MaintenanceService already removed it, but a default
            // can still be written AFTER that (an @AppStorage view, a preference setter) — and a write after
            // removePersistentDomain flushes cfprefsd's cached pre-wipe dictionary back to disk,
            // resurrecting old flags (e.g. hasSeenTutorial would survive the wipe, so the welcome
            // tour would never re-show on fresh data). Removing key-by-key also scrubs the in-process
            // cache so nothing can bring the old values back before we quit.
            if !AppRuntime.resetPreferences() {
                // Added to what was shown, so failure counts and linked locations survive.
                lastAction = .error(localizedParts: parts + [L10n.message("Preferences cleanup incomplete. Reopen the app and retry Remove all data.")], separator: "\n")
            }
            // Quit after a moment (so the message is readable): any in-memory @AppStorage value would
            // otherwise re-write the just-cleared settings domain on the next interaction, leaving
            // stale flags behind — contradicting "nothing is left behind". A partial wipe gets a
            // longer beat: the failure message (and the log lines behind it) need to be readable.
            // A linked location's path must stay on screen long enough to be noted.
            let delay: TimeInterval = !linked.isEmpty ? 10 : report.failures.isEmpty ? 1.6 : 4.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                // Swap the maintenance barrier for permanent shutdown admission
                // before releasing it, so async quit can observe a drained gate
                // without allowing new writes to recreate the deleted data tree.
                AppOperationGate.shared.beginShutdown()
                self?.maintenanceLease?.finish()
                self?.maintenanceLease = nil
                // Arm the bypass at the LAST moment (not when scheduling): the quit-guard
                // modal must never appear over the wiped app, but a manual quit during the
                // delay window still goes through the normal guard until this fires.
                self?.bypassQuitGuard?()
                NSApplication.shared.terminate(nil)
            }
        }
    }
}
