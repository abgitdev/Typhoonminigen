import Foundation

enum LoRAImportCollision { case keepBoth, replace }

/// Owns the LoRA folder: discover, import (copy in), delete, and per-LoRA trigger words
/// (stored in a small `.triggers.json` so the user never has to remember them).
actor LoRAStore {
    private var sidecarReadFailed = false
    private let root: URL
    private let cardsRoot: URL
    private let publicationCheckpoint: @Sendable (String) throws -> Void
    init(root: URL = AppPaths.loras, cardsRoot: URL? = nil,
         publicationCheckpoint: @escaping @Sendable (String) throws -> Void = { _ in }) {
        self.root = root
        self.cardsRoot = cardsRoot ?? root.appendingPathComponent(".cards", isDirectory: true)
        self.publicationCheckpoint = publicationCheckpoint
    }
    private func admission() throws -> (AppOperationGate.Lease, StorageFileLock) {
        let operation = try AppOperationGate.shared.beginOperation()
        do {
            let lock = try StorageFileLock.acquire(at: root.appendingPathComponent(".lora-index.lock"))
            try recoverPublications()
            sidecarReadFailed = false
            return (operation, lock)
        }
        catch { operation.finish(); throw error }
    }
    private func deleteCard(for name: String) throws {
        let url = try StoredPath.child(name, in: cardsRoot)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    private var triggersURL: URL { StoredPath.displayURL(for: ".triggers.json", in: root) }
    private var defaultScalesURL: URL { StoredPath.displayURL(for: ".default-scales.json", in: root) }
    private var cardsURL: URL { StoredPath.displayURL(for: ".cards.json", in: root) }

    /// Decode a sidecar dict; if the file EXISTS but won't decode, move it aside to a
    /// timestamped quarantine BEFORE returning [:]. Every mutation here is load → mutate →
    /// save, so a silent [:] from one corrupt read would let the very next edit atomically
    /// OVERWRITE the user's only copy of all triggers/scales/cards with a near-empty dict.
    /// Quarantines keep the newest 3 per sidecar (bounded disk, enough evidence to recover
    /// by hand); names stay dot-prefixed so discover()/Finder never see them.
    private func loadSidecar<V: Decodable>(at url: URL) -> [String: V] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        catch { sidecarReadFailed = true; AppLog.error("Library metadata could not be read"); return [:] }
        if let dict = try? JSONDecoder().decode([String: V].self, from: data) { return dict }
        let fm = FileManager.default
        let name = url.lastPathComponent                       // e.g. ".triggers.json"
        let quarantine = url.deletingLastPathComponent()
            .appendingPathComponent("\(name).corrupt.\(Int(Date().timeIntervalSince1970))")
        do { try fm.moveItem(at: url, to: quarantine) }
        catch { sidecarReadFailed = true; AppLog.error("Unreadable library metadata could not be preserved"); return [:] }
        // Prune: epoch stamp is fixed-width until 2286, so a lexicographic sort is newest-first.
        if let stale = try? fm.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter({ $0.lastPathComponent.hasPrefix("\(name).corrupt.") })
            .sorted(by: { $0.lastPathComponent > $1.lastPathComponent })
            .dropFirst(3) {
            for f in stale { try? fm.removeItem(at: f) }
        }
        AppLog.error("Library metadata unreadable — 1 backup preserved; starting empty")
        return [:]
    }

    private func loadTriggers() -> [String: String] {
        loadSidecar(at: triggersURL)
    }

    @discardableResult
    private func saveTriggers(_ dict: [String: String]) -> Bool {
        guard !sidecarReadFailed, let data = try? JSONEncoder().encode(dict) else { return false }
        do { try data.write(to: triggersURL, options: .atomic); return true }
        catch { return false }
    }

    // Per-adapter sweet-spot strength (mirrors the triggers sidecar).
    private func loadDefaultScales() -> [String: Float] {
        loadSidecar(at: defaultScalesURL)
    }

    @discardableResult
    private func saveDefaultScales(_ dict: [String: Float]) -> Bool {
        guard !sidecarReadFailed, let data = try? JSONEncoder().encode(dict) else { return false }
        do { try data.write(to: defaultScalesURL, options: .atomic); return true }
        catch { return false }
    }

    /// Save (or clear, if nil) the strength Generate pre-selects when this adapter is added.
    @discardableResult
    func setDefaultScale(_ scale: Float?, forFileName name: String) -> Bool {
        guard (try? StoredPath.child(name, in: root)) != nil else { return false }
        guard let (operation, lock) = try? admission() else { return false }
        defer { lock.unlock(); operation.finish() }
        var dict = loadDefaultScales()
        if let s = scale {
            guard SafetensorsInspector.validStrength(s) else { return false }
            dict[name] = s
        } else { dict.removeValue(forKey: name) }
        return saveDefaultScales(dict)
    }

    // Per-adapter identity cards (description / added date / provenance) — third sidecar.
    private func loadCards() -> [String: LoRACardInfo] {
        loadSidecar(at: cardsURL)
    }

    @discardableResult
    private func saveCards(_ dict: [String: LoRACardInfo]) -> Bool {
        guard !sidecarReadFailed, let data = try? PreservedJSON.encode(dict, at: cardsURL) else { return false }
        do { try data.write(to: cardsURL, options: .atomic); return true }
        catch { return false }
    }

    /// Set (or clear, if empty) the free-text description for a LoRA file.
    @discardableResult
    func setAbout(_ text: String, forFileName name: String) -> Bool {
        guard (try? StoredPath.child(name, in: root)) != nil else { return false }
        guard let (operation, lock) = try? admission() else { return false }
        defer { lock.unlock(); operation.finish() }
        var dict = loadCards()
        var card = dict[name] ?? LoRACardInfo()
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        card.about = t.isEmpty ? nil : String(t.prefix(500))
        if card.isEmpty { dict.removeValue(forKey: name) } else { dict[name] = card }
        return saveCards(dict)
    }

    /// Merge non-nil fields into the adapter's card, stamping `addedAt` on first write.
    /// Used by import / URL import / bake / merge to record provenance without clobbering
    /// whatever the user already typed into the description.
    @discardableResult
    func annotate(fileName: String, about: String? = nil,
                  provenance: String? = nil, sourceRunID: String? = nil) -> Bool {
        guard (try? StoredPath.child(fileName, in: root)) != nil else { return false }
        guard let (operation, lock) = try? admission() else { return false }
        defer { lock.unlock(); operation.finish() }
        var dict = loadCards()
        var card = dict[fileName] ?? LoRACardInfo()
        if card.addedAt == nil { card.addedAt = Date() }
        if let about, !about.isEmpty, (card.about?.isEmpty ?? true) { card.about = String(about.prefix(500)) }
        if let provenance, !provenance.isEmpty { card.provenance = String(provenance.prefix(300)) }
        if let sourceRunID, !sourceRunID.isEmpty { card.sourceRunID = sourceRunID }
        dict[fileName] = card
        return saveCards(dict)
    }

    func discover() -> [LoRAItem] {
        guard let (operation, lock) = try? admission() else { return [] }
        defer { lock.unlock(); operation.finish() }
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return []
        }
        let files = urls.filter {
            $0.pathExtension.lowercased() == "safetensors" && !$0.lastPathComponent.hasPrefix(".")
                && (try? StoredPath.child($0.lastPathComponent, in: root)) != nil
        }
        // Self-heal the sidecars: drop entries whose .safetensors was deleted outside
        // the app (in-app delete already prunes; Finder deletes would leave keys forever).
        var stored = loadTriggers()
        let names = Set(files.map(\.lastPathComponent))
        let stale = stored.keys.filter { !names.contains($0) }
        if !stale.isEmpty {
            for key in stale { stored.removeValue(forKey: key) }
            saveTriggers(stored)
        }
        var scales = loadDefaultScales()
        let staleScales = scales.keys.filter { !names.contains($0) }
        if !staleScales.isEmpty {
            for key in staleScales { scales.removeValue(forKey: key) }
            saveDefaultScales(scales)
        }
        var cards = loadCards()
        let staleCards = cards.keys.filter { !names.contains($0) }
        if !staleCards.isEmpty {
            for key in staleCards { cards.removeValue(forKey: key) }
            saveCards(cards)
        }
        // Model-card FOLDERS are keyed by filename too — a Finder-deleted adapter leaves its
        // `.cards/<name>/` behind forever, and a later same-named import would inherit the wrong
        // card (recipe, loss curve, validation images). Sweep orphans alongside the sidecars.
        if let cardDirs = try? fm.contentsOfDirectory(at: cardsRoot, includingPropertiesForKeys: nil) {
            for dir in cardDirs
            where dir.lastPathComponent.lowercased().hasSuffix(".safetensors") && !names.contains(dir.lastPathComponent) {
                try? deleteCard(for: dir.lastPathComponent)
            }
        }
        return files
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            .map { item(for: $0, stored: stored, scales: scales, cards: cards) }
    }

    /// Case-insensitive lookup also protects libraries on case-sensitive volumes.
    /// Explicit replacements preserve the on-disk spelling used by existing recipes.
    private func existingFile(named name: String) -> URL? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        return urls.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// `provenance` (optional) is recorded on the adapter's identity card — e.g.
    /// "Hugging Face: user/repo" from the URL importer. The publish path passes nothing
    /// and keeps its filename-derived provenance (see `item(for:)`).
    /// `preservingUserMeta`: a replace normally prunes the old adapter's default strength and
    /// identity card (a DIFFERENT file must not inherit them) — the publish path passes `true`
    /// because a republish replaces the SAME run's adapter and the user's pinned strength and
    /// typed description must survive it.
    func importLoRA(from src: URL, provenance: String? = nil, preservingUserMeta: Bool = false,
                    collision: LoRAImportCollision = .keepBoth) throws -> LoRAItem {
        let (operation, lock) = try admission()
        defer { lock.unlock(); operation.finish() }
        return try importLocked(from: src, provenance: provenance,
                                preservingUserMeta: preservingUserMeta, collision: collision)
    }

    private func importLocked(from src: URL, provenance: String? = nil,
                              preservingUserMeta: Bool = false,
                              collision: LoRAImportCollision = .keepBoth) throws -> LoRAItem {
        guard src.pathExtension.lowercased() == "safetensors", StoredPath.isComponent(src.lastPathComponent),
              !src.lastPathComponent.hasPrefix(".") else { throw StoredPath.Failure.invalidName }
        let inspection = SafetensorsInspector.inspect(at: src)
        guard inspection.tier != nil else { throw LoRAImportError.invalid(inspection.note) }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Keep both adapters by default. An intentional republish can explicitly replace,
        // preserving the old filename casing used by existing recipes.
        let existing = existingFile(named: src.lastPathComponent)
        var dest = try StoredPath.child(existing?.lastPathComponent ?? src.lastPathComponent, in: root)

        // Self-import: the user picked a file ALREADY inside the LoRAs folder (open panel or
        // drag). Remove-then-copy would delete the source and then fail with 'no such file',
        // losing the adapter for good (no Trash). Just return it untouched.
        // Case-insensitive: APFS is case-insensitive and `dest` carries the on-disk casing, so a
        // differently-cased re-import of the same file (Style vs style) is still a self-import —
        // a case-sensitive compare would treat it as a replace and wipe the trigger word below.
        if src.standardizedFileURL.path.caseInsensitiveCompare(dest.standardizedFileURL.path) == .orderedSame {
            return item(for: dest, stored: loadTriggers())
        }

        let replacing = existing != nil && collision == .replace
        if existing != nil && !replacing {
            let stem = src.deletingPathExtension().lastPathComponent
            var number = 2
            repeat {
                dest = try StoredPath.child("\(stem)-\(number).safetensors", in: root)
                number += 1
            } while existingFile(named: dest.lastPathComponent) != nil
        }

        // Copy to a temp name first, then atomically swap it in. A failed copy (ejected drive,
        // permission error) cannot destroy the adapter that was already at `dest`.
        let tmp = root.appendingPathComponent(".import-\(UUID().uuidString).tmp")
        var ownsTemporaryFile = false
        do {
            try SingleFileMaterializer.copyBytes(from: src, to: tmp,
                                                 onDestinationCreated: { ownsTemporaryFile = true })
            // Validate the copied snapshot too: the external file could change while copying.
            let copied = SafetensorsInspector.inspect(at: tmp)
            guard copied.tier != nil else { throw LoRAImportError.invalid(copied.note) }
            if replacing {
                _ = try fm.replaceItemAt(dest, withItemAt: tmp)
                // Prune the old trigger ONLY after the new file is actually in place — pruning it
                // before the copy/replace would strip the trigger off the still-intact existing
                // adapter if the copy threw. The pinned default strength belongs to the OLD file
                // too — a replacement must not inherit it. Same for the identity card: a different
                // adapter under the same name must not inherit a stale description/provenance.
                var dict = loadTriggers()
                if dict.removeValue(forKey: dest.lastPathComponent) != nil, !saveTriggers(dict) { throw LoRAImportError.metadataSave }
                if !preservingUserMeta {
                    var scales = loadDefaultScales()
                    if scales.removeValue(forKey: dest.lastPathComponent) != nil, !saveDefaultScales(scales) { throw LoRAImportError.metadataSave }
                    var cards = loadCards()
                    if cards.removeValue(forKey: dest.lastPathComponent) != nil, !saveCards(cards) { throw LoRAImportError.metadataSave }
                }
                // A different adapter under the same name must not inherit the old MODEL CARD
                // either (the publish path re-writes a fresh one right after its replace).
                if !preservingUserMeta { try deleteCard(for: dest.lastPathComponent) }
            } else {
                try fm.moveItem(at: tmp, to: dest)
                // A brand-new file can still shadow an adapter deleted OUTSIDE the app (Finder):
                // its model-card folder survives the sidecar self-heal, and the new adapter must
                // not inherit the old run's recipe/validation images.
                try deleteCard(for: dest.lastPathComponent)
            }
        } catch {
            if ownsTemporaryFile { try? fm.removeItem(at: tmp) }
            throw error
        }
        var cards = loadCards()
        var card = cards[dest.lastPathComponent] ?? LoRACardInfo()
        if card.addedAt == nil { card.addedAt = Date() }
        if let provenance { card.provenance = String(provenance.prefix(300)) }
        cards[dest.lastPathComponent] = card
        guard saveCards(cards) else { throw LoRAImportError.metadataSave }
        return item(for: dest, stored: loadTriggers())
    }

    private struct PublicationTarget: Codable { let area: String; let name: String; let backup: String? }
    private struct PublicationJournal: Codable { var version = 1; let targets: [PublicationTarget]; var committed = false }
    private func recoverPublications() throws {
        let fm = FileManager.default
        for candidate in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = candidate.lastPathComponent
            guard name.hasPrefix(".publication-"), UUID(uuidString: String(name.dropFirst(".publication-".count))) != nil else { continue }
            let backup = try StoredPath.child(name, in: root)
            let file = try StoredPath.child("publication.json", in: backup)
            if !fm.fileExists(atPath: file.path), !fm.fileExists(atPath: backup.appendingPathComponent("targets.json").path) {
                // A crash while copying snapshots precedes every public mutation. Only the
                // new protocol's numbered snapshots are safe to discard automatically.
                let names = try fm.contentsOfDirectory(atPath: backup.path)
                guard names.allSatisfy({ Int($0).map { (0..<5).contains($0) } == true }) else { throw LoRAImportError.publicationRecovery(name) }
                try fm.removeItem(at: backup)
                continue
            }
            guard let data = try? Data(contentsOf: file), let journal = try? JSONDecoder().decode(PublicationJournal.self, from: data), journal.version == 1 else {
                throw LoRAImportError.publicationRecovery(name)
            }
            if !journal.committed {
                for target in journal.targets {
                    guard target.area == "cards" || target.area == "root" else { throw StoredPath.Failure.invalidName }
                    let destination = try StoredPath.child(target.name, in: target.area == "cards" ? cardsRoot : root)
                    if let saved = target.backup {
                        let original = try StoredPath.child(saved, in: backup)
                        guard fm.fileExists(atPath: original.path) else { throw LoRAImportError.publicationRecovery(name) }
                        // Copy, do not move: a second crash during recovery must retain its backup.
                        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                        try fm.copyItem(at: original, to: destination)
                    } else if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                }
            }
            try fm.removeItem(at: backup)
        }
    }

    /// Publish weights, library metadata and the caller's model card as one operation.
    /// A reported failure restores the previous publication before releasing the index lock.
    func publishLoRA(from source: URL, trigger: String, provenance: String, sourceRunID: String,
                     complete: @Sendable (LoRAItem) throws -> Void) throws -> LoRAItem {
        let (operation, lock) = try admission()
        defer { lock.unlock(); operation.finish() }
        guard StoredPath.isComponent(source.lastPathComponent),
              source.pathExtension.lowercased() == "safetensors" else { throw StoredPath.Failure.invalidName }
        let name = existingFile(named: source.lastPathComponent)?.lastPathComponent ?? source.lastPathComponent
        let destination = try StoredPath.child(name, in: root)
        let card = try StoredPath.child(name, in: cardsRoot)
        let metadata = try [".triggers.json", ".default-scales.json", ".cards.json"].map { try StoredPath.child($0, in: root) }
        let targets = [destination, card] + metadata
        let fm = FileManager.default
        let backup = try StoredPath.child(".publication-\(UUID().uuidString)", in: root)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        var retainBackup = false
        defer { if !retainBackup { try? fm.removeItem(at: backup) } }
        var snapshots: [(target: URL, saved: URL?)] = []
        for (index, target) in targets.enumerated() {
            let saved = backup.appendingPathComponent(String(index))
            if fm.fileExists(atPath: target.path) {
                try fm.copyItem(at: target, to: saved)
                snapshots.append((target, saved))
            } else { snapshots.append((target, nil)) }
        }
        // Recovery information remains with backups if rollback itself is interrupted/fails.
        let manifest = snapshots.enumerated().map { index, snapshot in
            PublicationTarget(area: snapshot.target == card ? "cards" : "root",
                name: snapshot.target.lastPathComponent, backup: snapshot.saved == nil ? nil : String(index))
        }
        var publication = PublicationJournal(targets: manifest)
        try JSONEncoder().encode(publication).write(to: backup.appendingPathComponent("publication.json"), options: .atomic)
        let item: LoRAItem
        do {
            item = try importLocked(from: source, preservingUserMeta: true, collision: .replace)
            try publicationCheckpoint("before-trigger")
            var triggers = loadTriggers()
            triggers[item.fileName] = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard saveTriggers(triggers) else { throw LoRAImportError.metadataSave }
            try publicationCheckpoint("before-annotation")
            var cards = loadCards()
            var info = cards[item.fileName] ?? LoRACardInfo()
            if info.addedAt == nil { info.addedAt = Date() }
            info.provenance = String(provenance.prefix(300))
            info.sourceRunID = sourceRunID
            cards[item.fileName] = info
            guard saveCards(cards) else { throw LoRAImportError.metadataSave }
            try publicationCheckpoint("before-card")
            try complete(item)
            try publicationCheckpoint("after-card")
            publication.committed = true
            try JSONEncoder().encode(publication).write(to: backup.appendingPathComponent("publication.json"), options: .atomic)
        } catch {
            do {
                for snapshot in snapshots.reversed() {
                    if fm.fileExists(atPath: snapshot.target.path) { try fm.removeItem(at: snapshot.target) }
                    if let saved = snapshot.saved { try fm.copyItem(at: saved, to: snapshot.target) }
                }
            } catch {
                retainBackup = true
                throw LoRAImportError.publicationRecovery(backup.lastPathComponent)
            }
            throw LoRAImportError.publicationRolledBack(error.localizedDescription)
        }
        // All public files now agree. Cleanup failure is an explicit committed outcome.
        do { try fm.removeItem(at: backup) }
        catch { retainBackup = true; throw LoRAImportError.publicationCleanup(backup.lastPathComponent) }
        return item
    }

    /// Prepare every live/retained metadata dictionary before erasing an adapter. Use
    /// untyped JSON so one unrelated wrong-typed value cannot hide the target in a
    /// newly created quarantine. Unparseable/unsafe backups refuse deletion, allowing
    /// a retry; no new copy of private metadata is made by this path.
    private func deletionSidecars(for name: String) throws -> [(URL, Data)] {
        let fm = FileManager.default
        let liveNames = [".triggers.json", ".default-scales.json", ".cards.json"]
        let urls = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { url in liveNames.contains { url.lastPathComponent == $0 || url.lastPathComponent.hasPrefix($0 + ".corrupt.") } }
        return try urls.compactMap { url in
            _ = try StoredPath.child(url.lastPathComponent, in: root)
            let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  var dict = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
                throw LoRAImportError.deleteMetadata
            }
            guard dict.removeValue(forKey: name) != nil else { return nil }
            return (url, try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]))
        }
    }

    /// Keep the adapter visible if any metadata or log cleanup fails. Atomic rewrites
    /// preserve unrelated dictionary entries, including recoverable unknown schemas.
    func delete(_ item: LoRAItem) throws {
        let (operation, lock) = try admission()
        defer { lock.unlock(); operation.finish() }
        let owned = try StoredPath.child(item.fileName, in: root)
        guard owned.standardizedFileURL == item.url.standardizedFileURL else { throw StoredPath.Failure.outsideRoot }
        let sidecars = try deletionSidecars(for: item.fileName)
        try AppLog.shared.removeLines(containing: [item.fileName, item.id, item.url.path],
                                      additionalLogFiles: [AppPaths.legacyLogFile], exactIdentities: true)
        for (url, data) in sidecars { try data.write(to: url, options: .atomic) }
        try deleteCard(for: item.fileName)
        try FileManager.default.removeItem(at: owned)
    }

    /// Save the explicit trigger override (including an empty value to disable it). Returns whether the sidecar
    /// was actually written, so the UI doesn't claim "Trigger saved" on a swallowed write error.
    @discardableResult
    func setTrigger(_ trigger: String, forFileName name: String) -> Bool {
        guard (try? StoredPath.child(name, in: root)) != nil else { return false }
        guard let (operation, lock) = try? admission() else { return false }
        defer { lock.unlock(); operation.finish() }
        var dict = loadTriggers()
        let t = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        dict[name] = t // Empty is an explicit user override, distinct from metadata fallback.
        return saveTriggers(dict)
    }

    /// Remove the override and intentionally return to the file's metadata trigger.
    @discardableResult
    func resetTriggerToMetadata(forFileName name: String) -> Bool {
        guard (try? StoredPath.child(name, in: root)) != nil,
              let (operation, lock) = try? admission() else { return false }
        defer { lock.unlock(); operation.finish() }
        var dict = loadTriggers()
        dict.removeValue(forKey: name)
        return saveTriggers(dict)
    }

    private func item(for url: URL, stored: [String: String],
                      scales: [String: Float]? = nil, cards: [String: LoRACardInfo]? = nil) -> LoRAItem {
        let insp = SafetensorsInspector.inspect(at: url)
        let name = url.lastPathComponent
        // Presence is the override: even an empty saved string suppresses metadata.
        let trigger = stored[name] ?? insp.trigger ?? ""
        let card = (cards ?? loadCards())[name]
        // addedAt: sidecar first, FS creation date as a display fallback for pre-card files.
        let addedAt = card?.addedAt
            ?? ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date)
        return LoRAItem(id: name, fileName: name, url: url, tier: insp.tier, note: insp.note,
                        trigger: trigger, defaultScale: (scales ?? loadDefaultScales())[name],
                        about: card?.about ?? "", addedAt: addedAt,
                        provenance: card?.provenance ?? Self.publishedProvenance(fileName: name),
                        usesMetadataTrigger: stored[name] == nil)
    }

    /// Provenance fallback for adapters the in-app trainer published BEFORE identity cards
    /// existed (publish names files "<trigger>-<tier>-<run8>.safetensors" — see
    /// TrainingViewModel.publishedName). Derived on the fly, never persisted.
    private static func publishedProvenance(fileName: String) -> String? {
        guard let r = fileName.range(of: "-(klein4B|klein9B)-([0-9A-Fa-f]{8})\\.safetensors$",
                                     options: .regularExpression) else { return nil }
        let run8 = String(fileName[r.lowerBound...].split(separator: "-").last?.prefix(8) ?? "")
        return "Published from the in-app trainer (run \(run8.lowercased()))"
    }
}

private enum LoRAImportError: LocalizedError {
    case invalid(String), metadataSave, deleteMetadata, publicationRecovery(String), publicationCleanup(String), publicationRolledBack(String)
    var errorDescription: String? {
        switch self {
        case .publicationRolledBack(let reason): return L10n.tr("Publication was not completed; the previous adapter, metadata and model card were restored. \(reason)")
        case .publicationRecovery(let folder): return L10n.tr("Publication rollback could not finish. Previous files are preserved in \(folder). Repair is required before publishing again.")
        case .publicationCleanup(let folder): return L10n.tr("The adapter and model card were published, but their previous backup could not be removed: \(folder).")
        case .invalid(let detail): return L10n.tr("Adapter was not imported: \(detail)")
        case .metadataSave: return L10n.tr("Adapter file was imported, but its library metadata could not be saved.")
        case .deleteMetadata: return L10n.tr("Adapter file was deleted, but some library metadata could not be removed.")
        }
    }
}
