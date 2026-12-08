import Foundation
import MLX

/// Logs, cache cleanup and full data removal. Cache clearing never deletes model files
/// (see `modelProtectors`), so a cache-clear can't cost a multi-GB re-download.
enum MaintenanceService {
    /// Clear the app log file. Returns bytes freed AND bytes still on disk afterwards.
    static func clearLogs() -> AppLog.CleanupResult {
        AppLog.shared.clear(additionalLogFiles: [AppPaths.legacyLogFile])
    }

    /// Clear current and legacy app-owned caches; the caller flushes the MLX GPU pool.
    /// Returns bytes freed and failure categories, never generation filenames or paths.
    static func clearCaches() -> (freed: Int64, failures: [String]) {
        ExternalModelValidation.evictCachedManifests()   // in-memory model folder manifests
        let protectors = modelProtectors(in: [AppPaths.appSupport, AppPaths.legacySupport])
        var result: (freed: Int64, failures: [String]) = GenerationThumbnailCache.clear {
            var freed: Int64 = 0, failures: [String] = []
            for root in AppPaths.maintenanceCacheRoots {
                let cleared = OwnedCacheCleanup.clear(in: root,
                    protects: { url in protectors.contains { $0.protects(url) } },
                    remove: { try ExternalModelStore.shared.removeManagedItem(at: $0) })
                freed += cleared.freed
                failures += cleared.failures
            }
            return (freed, failures)
        }
        do { try CustomRecipePreviewCleanup.removeOrphans() }
        catch { result.failures.append("card preview cleanup") }
        if !result.failures.isEmpty { AppLog.error("Cache cleanup incomplete") }
        return result
    }

    /// Flush the MLX GPU buffer pool. Kept OUT of clearCaches()/removeAllData() (which run their
    /// file walk off-actor) so the caller can re-check "not busy" right before it — flushing the
    /// pool while a generation is in flight could corrupt its GPU buffers (a TOCTOU race).
    static func clearMLXPool() { Memory.clearCache() }

    // MARK: Remove all data

    /// Outcome of `removeAllData()` — honest accounting behind the "nothing is left behind"
    /// claim: bytes actually freed, plus failed target categories without sensitive paths.
    struct RemovalReport: Sendable {
        var freed: Int64 = 0
        var failures: [String] = []
        /// Where linked app folders point. Their files were not deleted.
        var linkedLocations: [URL] = []
        /// A link was left in place (top level, or inside a folder that was not removed),
        /// so the app finds those files again.
        var keptLinks = false
        /// Folders whose walk for links could not be completed; files may remain behind them.
        var uncheckedFolders: [URL] = []
    }

    /// Links anywhere inside `root` whose target lies outside it (dangling ones included),
    /// with their depth, found without following any link. A link that stays inside the tree,
    /// such as a cache's snapshot entry pointing to its blob, is removed with the tree.
    private static func outsideLinks(in root: URL) -> (links: [(depth: Int, target: URL)], complete: Bool) {
        let bases = Set([root.path, root.standardizedFileURL.path, root.resolvingSymlinksInPath().path].flatMap { [$0, "/private" + $0] })
        func isInside(_ path: String) -> Bool { bases.contains { path == $0 || path.hasPrefix($0 + "/") } }
        // A file target (a journal) holds no links; only folders are walked.
        guard (try? FileManager.default.attributesOfItem(atPath: root.path)[.type]) as? FileAttributeType == .typeDirectory else {
            return ([], true)
        }
        var complete = true
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [],
                                                          errorHandler: { _, _ in complete = false; return true }) else {
            return ([], false)
        }
        var found: [(depth: Int, target: URL)] = []
        for case let entry as URL in walker {
            guard (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true,
                  let target = linkTarget(entry), !isInside(target.path) else { continue }
            found.append((walker.level, target))
        }
        return (found, complete)
    }

    /// Where a link at this path points, read without following it; nil for anything else.
    /// The target is worked out from the link text alone (joined with the link's folder,
    /// "." and ".." removed), so a link to a stale network path cannot block the walk.
    private static func linkTarget(_ url: URL) -> URL? {
        guard let text = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return nil }
        let joined = text.hasPrefix("/") ? text : url.deletingLastPathComponent().path + "/" + text
        var parts: [Substring] = []
        for part in joined.split(separator: "/") {
            if part == "." { continue }
            if part == ".." { _ = parts.popLast(); continue }
            parts.append(part)
        }
        return URL(fileURLWithPath: "/" + parts.joined(separator: "/"), isDirectory: false)
    }

    /// Remove current and legacy libraries, retained migration copies, caches, logs and
    /// preferences. Shared download caches and external originals remain protected.
    /// Returns failure categories so a partial removal cannot be mistaken for completion.
    static func removeAllData() -> RemovalReport {
        let fm = FileManager.default
        var report = RemovalReport()
        var lifecycleLeases: [StorageFileLock] = []
        defer { lifecycleLeases.forEach { $0.unlock() } }
        do {
            for root in [AppPaths.appSupport, AppPaths.legacySupport] {
                lifecycleLeases.append(try DataMigration.lifecycleLease(for: root))
            }
        } catch { report.failures.append("migration coordination"); return report }
        // This marker must survive even when only a legacy library exists. If it cannot
        // be written, do not begin a wipe that an old-root import could undo at relaunch.
        do {
            try fm.createDirectory(at: AppPaths.appSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataMigration.markExplicitReset(AppPaths.appSupport)
        } catch { report.failures.append("reset protection"); return report }

        var targets = [AppPaths.appSupport, AppPaths.legacySupport, AppPaths.logs, AppPaths.legacyLogs]
            + AppPaths.maintenanceCacheRoots + AppPaths.maintenanceHTTPRoots
        var libraryRoots = [AppPaths.appSupport, AppPaths.legacySupport]
        for root in [AppPaths.appSupport, AppPaths.legacySupport] {
            do {
                let retained = try DataMigration.removalTargets(for: root)
                targets += retained
                libraryRoots += retained.filter { $0.pathExtension != "json" }
            } catch { report.failures.append("retained library enumeration") }
        }
        let protectors = modelProtectors(in: libraryRoots)
        // Snapshot protection BEFORE any registry is removed. A later target must not
        // become unprotected just because its owning legacy registry was deleted first.
        let protected = Set(targets.filter { url in
            protectors.contains { $0.protects(url, includingOwnedModels: true) }
        }.map(\.standardizedFileURL.path))
        // A linked log folder keeps its files because the app never deletes through a link.
        // Logs written by older builds can contain prompts; the loop below names that
        // location as not deleted so the user can remove it in Finder.
        let linkedLogs = Set([AppPaths.logs, AppPaths.legacyLogs].filter { linkTarget($0) != nil }.map(\.standardizedFileURL.path))
        let logs = AppLog.shared.prepareForRemoval(additionalLogFiles: [AppPaths.legacyLogFile], linkedFolders: linkedLogs)
        report.freed += logs.freed
        if logs.failures > 0 { report.failures.append("log cleanup") }
        var seen = Set<String>()
        var links: [(depth: Int, target: URL)] = []
        for url in targets where seen.insert(url.standardizedFileURL.path).inserted {
            // Never follow a link to delete: the files at a linked app folder's target
            // stay, and the result names that location instead of claiming success. The
            // link is tested first, so one to a disk that is not attached is named too.
            if let target = linkTarget(url) {
                links.append((0, target))
                report.keptLinks = true
                continue
            }
            guard fm.fileExists(atPath: url.path) else { continue }
            // Removing a folder removes a link inside it only as an entry, at any depth
            // (Images, Training/Workshops, …); the files at its target stay and are named.
            let inside = outsideLinks(in: url)
            links += inside.links
            if !inside.complete { report.uncheckedFolders.append(url) }
            guard !protected.contains(url.standardizedFileURL.path) else {
                report.failures.append("protected app data")
                // The folder stays, so do its links: the app uses those files again.
                if !inside.links.isEmpty { report.keptLinks = true }
                continue
            }
            let sz = directorySize(url)
            // Count bytes only on success; failure categories stay in the result, not a newly
            // recreated log. Detailed filesystem errors can contain generation filenames.
            do {
                try ExternalModelStore.shared.removeManagedItem(at: url, includingOwnedModels: true)
                report.freed += sz
            }
            catch {
                report.failures.append("app data removal")
                // A failed removal can leave the folder and its links in place.
                if !inside.links.isEmpty { report.keptLinks = true }
            }
        }
        // Shallowest first, so the locations the user is most likely to know come first; then
        // by path, so the message does not depend on the file system's directory order.
        report.linkedLocations = links.sorted { ($0.depth, $0.target.path) < ($1.depth, $1.target.path) }.map(\.target)
        // The Keychain HF token + ALL the app's UserDefaults are NOT files — they survive a disk
        // wipe, so "Remove all data" (a clean uninstall: "nothing is left behind") must
        // clear the secret credential AND every stored setting/flag.
        if !HFToken.delete() { report.failures.append("Hugging Face credential") }
        // Clear both complete settings domains, including their in-process dictionaries.
        if !AppRuntime.resetPreferences() { report.failures.append("preferences cleanup") }
        // No Memory.clearCache() here: the caller (SystemViewModel.removeAllData) already unloaded the
        // model via engine.freeMemory(), which flushed the pool while holding the engine actor.
        return report
    }

    private static func modelProtectors(in roots: [URL]) -> [ExternalModelStore] {
        let fm = FileManager.default
        var stores = [ExternalModelStore.shared]
        var seen = Set([AppPaths.appSupport.standardizedFileURL.path])
        for root in roots where seen.insert(root.standardizedFileURL.path).inserted {
            // Never follow a substituted legacy root into another application's data.
            guard (try? fm.attributesOfItem(atPath: root.path)[.type]) as? FileAttributeType == .typeDirectory else { continue }
            stores.append(ExternalModelStore(modelsRoot: root.appendingPathComponent("Models", isDirectory: true),
                index: root.appendingPathComponent("external-models.json"), forbiddenRoots: []))
        }
        return stores
    }

    // MARK: Launch temp-residue sweep

    /// How old a crash temp must be before the sweep may delete it — a user relaunching out of
    /// a crash-loop could have an import/bake temp that is seconds old and about to be retried.
    private static let crashTempMaxAge: TimeInterval = 60 * 60           // 1 hour
    /// `.url-import` staging holds resumable `.part` downloads — keep those for two weeks
    /// before deciding nobody is ever going to resume them.
    private static let stagingMaxAge: TimeInterval = 14 * 24 * 60 * 60   // 14 days

    /// Sweep crash/quit residue that NO other code path cleans (run at launch, when none of
    /// the producers can be mid-write):
    ///  • `LoRAs/.import-<UUID>.tmp`  — LoRAStore.importLoRA's copy-then-swap temp
    ///  • `LoRAs/.tmp-<UUID>-…`       — SafetensorsInspector.saveViaTemp bake/merge temps
    ///  • `Training/Runs/smoke`       — a stranded throwaway training dir (can be GBs of latents)
    ///  • `LoRAs/.url-import/*`       — URL-import staging: stale-empty dirs, plus dirs whose
    ///    newest content is older than the resume-retention window
    /// All of these are dot-prefixed / internal, so they're invisible in the app AND in Finder.
    /// Safety rules: exact name patterns only, everything age-gated, symlinks never followed
    /// (attributesOfItem doesn't resolve links; the enumerator doesn't descend into them).
    /// Silent — one AppLog.info only when something was actually freed.
    static func sweepTempResidue() {
        let fm = FileManager.default
        let now = Date()
        var freed: Int64 = 0

        /// Newest modification date of the item and (for a real directory) everything under
        /// it, without following symlinks. nil = couldn't stat → treated as recent, kept.
        func newestWrite(_ url: URL) -> Date? {
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
            var newest = (attrs[.modificationDate] as? Date) ?? .distantPast
            if attrs[.type] as? FileAttributeType == .typeDirectory,
               let en = fm.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey]) {
                for case let f as URL in en {
                    if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                       d > newest { newest = d }
                }
            }
            return newest
        }

        func isOlder(_ url: URL, than age: TimeInterval) -> Bool {
            guard let newest = newestWrite(url) else { return false }
            return now.timeIntervalSince(newest) > age
        }

        func remove(_ url: URL) {
            guard (try? StoredPath.child(url.lastPathComponent, in: url.deletingLastPathComponent())) != nil,
                  !ExternalModelStore.shared.protects(url) else { return }
            let sz = directorySize(url)
            do { try ExternalModelStore.shared.removeManagedItem(at: url); freed += sz } catch { /* in use or gone — leave it */ }
        }

        // Reject redirected roots before enumerating. A folder name does not confer ownership
        // over a symlink target belonging to another program.
        guard [AppPaths.loras, AppPaths.trainingRunsDir].allSatisfy({ root in
            guard let attrs = try? fm.attributesOfItem(atPath: root.path) else { return true }
            return attrs[.type] as? FileAttributeType == .typeDirectory
        }) else { return }

        // LoRA-folder crash temps. Both patterns are dot-prefixed → LoRAStore.discover never
        // sees them, so without this they'd sit there forever.
        if let items = try? fm.contentsOfDirectory(at: AppPaths.loras, includingPropertiesForKeys: nil) {
            for f in items {
                let name = f.lastPathComponent
                let isImportTmp = name.hasPrefix(".import-") && name.hasSuffix(".tmp")
                let isEditTmp = name.hasPrefix(".tmp-")      // .tmp-<UUID>-<destName>
                guard isImportTmp || isEditTmp, isOlder(f, than: crashTempMaxAge) else { continue }
                remove(f)
            }
        }

        // Stranded `smoke` training dir. Age-gated like the rest so the rule stays uniform.
        let smoke = AppPaths.trainingRunsDir.appendingPathComponent("smoke", isDirectory: true)
        if fm.fileExists(atPath: smoke.path), isOlder(smoke, than: crashTempMaxAge) {
            remove(smoke)
        }

        // URL-import staging: an EMPTY per-repo dir has nothing to resume (gate it on the
        // short age anyway, in case a sweep ever runs concurrently with a starting download);
        // a dir with content survives until its newest `.part` write is past retention.
        let staging = AppPaths.loras.appendingPathComponent(".url-import", isDirectory: true)
        // attributesOfItem does not follow links: a linked staging root is never entered.
        if (try? fm.attributesOfItem(atPath: staging.path))?[.type] as? FileAttributeType == .typeDirectory,
           let dirs = try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            for dir in dirs {
                guard (try? fm.attributesOfItem(atPath: dir.path))?[.type] as? FileAttributeType == .typeDirectory
                else { continue }
                let isEmpty = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? ["…"]).isEmpty
                if isEmpty {
                    // rmdir(2) refuses a folder a starting download filled after the check.
                    if isOlder(dir, than: crashTempMaxAge) { _ = rmdir(dir.path) }
                } else if isOlder(dir, than: stagingMaxAge) {
                    remove(dir)
                }
            }
            // Drop the empty root too — frees ~nothing, so it isn't counted. Non-recursive.
            _ = rmdir(staging.path)
        }

        if freed > 0 { AppLog.info("Removed stale temp residue") }
    }

    private static func directorySize(_ url: URL) -> Int64 { OwnedCacheCleanup.size(url) }
}
