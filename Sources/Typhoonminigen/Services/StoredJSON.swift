import Foundation

/// Small JSON catalogs reload under a nonblocking process-shared lock. A failed write never
/// changes the caller's published snapshot. Optional sidecars share a recovery journal.
enum StoredJSON {
    struct Sidecar { let url: URL; let data: Data? }
    private struct Change: Codable { let path: String; let before: Data?; let after: Data? }
    private struct Journal: Codable { let before: Data?; let after: Data; let changes: [Change]; var committed = false }
    enum Failure: LocalizedError {
        case recovery, invalidRecord
        var errorDescription: String? {
            switch self {
            case .recovery: L10n.tr("Stored changes need recovery. Original data has been preserved.")
            case .invalidRecord: L10n.tr("A stored record is invalid. No changes were saved.")
            }
        }
    }
    private static func data(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }
    private static func write(_ data: Data?, to url: URL) throws {
        if let data {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
    private static func journalURL(_ index: URL) -> URL { index.appendingPathExtension("transaction") }
    private static func lease(_ index: URL) throws -> StorageFileLock {
        _ = try StoredPath.child(index.lastPathComponent, in: index.deletingLastPathComponent())
        return try StorageFileLock.acquire(at: index.appendingPathExtension("lock"), wait: false)
    }
    private static func validateSidecar(_ url: URL, roots: [URL]) throws {
        let candidate = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard roots.contains(where: { root in
            let path = root.resolvingSymlinksInPath().standardizedFileURL.path
            return candidate.hasPrefix(path.hasSuffix("/") ? path : path + "/")
        }) else { throw StoredPath.Failure.outsideRoot }
    }
    private static func recover(_ index: URL, allowedSidecarRoots: [URL]) throws {
        let location = journalURL(index)
        _ = try StoredPath.child(location.lastPathComponent, in: index.deletingLastPathComponent())
        guard let saved = try data(at: location) else { return }
        let journal = try JSONDecoder().decode(Journal.self, from: saved)
        let current = try data(at: index)
        guard current == journal.before || current == journal.after else { throw Failure.recovery }
        let committed = journal.committed || (current == journal.after && current != journal.before)
        for change in journal.changes {
            let url = try StoredPath.relative(change.path, in: index.deletingLastPathComponent())
            try validateSidecar(url, roots: allowedSidecarRoots)
            try write(committed ? change.after : change.before, to: url)
        }
        try FileManager.default.removeItem(at: location)
    }
    static func read<T: Codable>(_ type: T.Type, at index: URL, fallback: T,
                                 allowedSidecarRoots: [URL] = []) throws -> T {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        let lock = try lease(index); defer { lock.unlock() }
        try recover(index, allowedSidecarRoots: allowedSidecarRoots)
        guard let data = try data(at: index) else { return fallback }
        return try JSONDecoder().decode(type, from: data)
    }
    static func mutate<T: Codable>(at index: URL, fallback: T, allowedSidecarRoots: [URL] = [],
        checkpoint: (String) throws -> Void = { _ in },
        _ edit: (inout T) throws -> [Sidecar]) throws -> T {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        let lock = try lease(index); defer { lock.unlock() }
        try recover(index, allowedSidecarRoots: allowedSidecarRoots)
        let before = try data(at: index)
        var value = try before.map { try JSONDecoder().decode(T.self, from: $0) } ?? fallback
        let sidecars = try edit(&value)
        let after = try PreservedJSON.encode(value, preserving: before)
        let parent = index.deletingLastPathComponent().standardizedFileURL.path + "/"
        var changes: [Change] = []
        for sidecar in sidecars {
            let path = sidecar.url.standardizedFileURL.path
            guard path.hasPrefix(parent) else { throw StoredPath.Failure.outsideRoot }
            let relative = String(path.dropFirst(parent.count))
            let destination = try StoredPath.relative(relative, in: index.deletingLastPathComponent())
            try validateSidecar(destination, roots: allowedSidecarRoots)
            changes.append(Change(path: relative, before: try data(at: destination), after: sidecar.data))
        }
        var journal = Journal(before: before, after: after, changes: changes)
        let location = journalURL(index)
        if !changes.isEmpty { try JSONEncoder().encode(journal).write(to: location, options: .atomic) }
        do {
            try checkpoint("after-journal")
            for (change, sidecar) in zip(changes, sidecars) { try write(change.after, to: sidecar.url) }
            try checkpoint("after-sidecars")
            try checkpoint("before-index-write")
            try after.write(to: index, options: .atomic)
        } catch {
            // Recovery sees the unchanged index and restores every preview before reporting failure.
            do { try recover(index, allowedSidecarRoots: allowedSidecarRoots) } catch { throw Failure.recovery }
            throw error
        }
        try checkpoint("after-index-write")
        if !changes.isEmpty {
            journal.committed = true
            try JSONEncoder().encode(journal).write(to: location, options: .atomic)
        }
        // Committed data is authoritative even if journal cleanup fails. The next read retries it.
        if !changes.isEmpty { try FileManager.default.removeItem(at: location) }
        return value
    }
}
