import Foundation

/// Minimal app logger: writes to a file (clearable) + keeps an in-memory ring buffer for the
/// in-app log viewer. Generation content must never be logged. Older log files can contain
/// it, so erasure covers both files and the ring buffer under the writer's lock. Nothing is
/// mirrored to the macOS unified log, which cannot be cleared by the app.
final class AppLog: @unchecked Sendable {
    static let shared = AppLog()

    private let lock = NSLock()
    private var buffer: [String] = []
    private var isRemovingData = false
    private var keptFolders: Set<String> = []
    private let maxLines = 500
    private let logFile: URL

    init(logFile: URL = AppPaths.logFile) { self.logFile = logFile }
    // Single persistent FileHandle — avoids open/close overhead on every line.
    // Access is serialized by `lock`, so no data races on concurrent writes.
    private var fileHandle: FileHandle?

    // A compile-time literal boundary prevents private content from reaching either sink.
    static func info(_ m: StaticString) { shared.write("INFO", String(describing: m)) }
    static func warn(_ m: StaticString) { shared.write("WARN", String(describing: m)) }
    static func error(_ m: StaticString) { shared.write("ERROR", String(describing: m)) }

    private func write(_ level: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !isRemovingData else { return }
        // DateFormatter is not thread-safe → format inside the lock.
        let line = "\(Self.timeFormatter.string(from: Date())) [\(level)] \(message)"
        buffer.append(line)
        if buffer.count > maxLines { buffer.removeFirst(buffer.count - maxLines) }
        appendToFile(line)  // called under lock to prevent a race on the FileHandle position
    }

    func recent() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    struct CleanupFailure: LocalizedError {
        let count: Int
        var errorDescription: String? { L10n.tr("Log cleanup incomplete: \(count) operation(s) failed. Try again.") }
    }

    /// No path or underlying filesystem description escapes into a later error log.
    typealias CleanupResult = (freed: Int64, remaining: Int64, failures: Int)

    /// Erase legacy generation lines without retaining their matching tokens. The open handle
    /// is closed before atomic replacement, otherwise later writes target the unlinked inode.
    func removeLines(containing tokens: [String], additionalLogFiles: [URL] = [], exactIdentities: Bool = false) throws {
        lock.lock(); defer { lock.unlock() }
        let operation = try AppOperationGate.shared.beginOperation()
        defer { operation.finish() }
        guard !tokens.isEmpty else { return }
        buffer.removeAll { GenerationPrivacy.contains($0, tokens: tokens, exactIdentities: exactIdentities) }
        var failures = closeHandle()
        for url in logFiles(including: additionalLogFiles) {
            do {
                let data: Data
                do { data = try Data(contentsOf: url) }
                catch where Self.isMissing(error) { continue }
                let original = String(decoding: data, as: UTF8.self)
                let kept = GenerationPrivacy.removingMatchingLines(from: original, tokens: tokens, exactIdentities: exactIdentities)
                if kept != original { try Data(kept.utf8).write(to: url, options: .atomic) }
            } catch { failures += 1 }
        }
        if failures > 0 { throw CleanupFailure(count: failures) }
    }

    func removeAllLines(additionalLogFiles: [URL] = []) throws {
        let result = clear(additionalLogFiles: additionalLogFiles)
        if result.failures > 0 || result.remaining > 0 {
            throw CleanupFailure(count: max(1, result.failures))
        }
    }

    /// Remove both log generations and the in-memory buffer. A missing file is success;
    /// unreadable size metadata or a failed removal is never reported as a clean zero.
    func clear(additionalLogFiles: [URL] = []) -> CleanupResult {
        lock.lock(); defer { lock.unlock() }
        guard let operation = try? AppOperationGate.shared.beginOperation() else {
            return (freed: 0, remaining: logSize(additionalLogFiles: additionalLogFiles).bytes, failures: 1)
        }
        defer { operation.finish() }
        return clearLocked(additionalLogFiles: additionalLogFiles)
    }

    /// Called by exclusive Remove all data before deleting its trees. Keep subsequent status
    /// messages out of both storage and memory until the process exits.
    /// Files in `linkedFolders` (log folders that are links) are left in place: nothing
    /// follows a link to delete, and the caller names those locations as not deleted.
    func prepareForRemoval(additionalLogFiles: [URL] = [], linkedFolders: Set<String> = []) -> CleanupResult {
        lock.lock(); defer { lock.unlock() }
        isRemovingData = true
        keptFolders = linkedFolders
        return clearLocked(additionalLogFiles: additionalLogFiles)
    }

    private func clearLocked(additionalLogFiles: [URL]) -> CleanupResult {
        buffer.removeAll()
        let before = logSize(additionalLogFiles: additionalLogFiles)
        var failures = before.failures + closeHandle()
        for url in logFiles(including: additionalLogFiles) {
            do { try FileManager.default.removeItem(at: url) }
            catch where Self.isMissing(error) { }
            catch { failures += 1 }
        }
        let after = logSize(additionalLogFiles: additionalLogFiles)
        failures += after.failures
        return (freed: max(0, before.bytes - after.bytes), remaining: after.bytes, failures: failures)
    }

    private func closeHandle() -> Int {
        let handle = fileHandle
        fileHandle = nil
        do { try handle?.close(); return 0 }
        catch { return 1 }
    }

    private func logSize(additionalLogFiles: [URL]) -> (bytes: Int64, failures: Int) {
        var bytes: Int64 = 0, failures = 0
        for url in logFiles(including: additionalLogFiles) {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                bytes += (attrs[.size] as? NSNumber)?.int64Value ?? 0
            } catch where Self.isMissing(error) { }
            catch { failures += 1 }
        }
        return (bytes, failures)
    }

    private func logFiles(including additionalLogFiles: [URL]) -> [URL] {
        Array(Set(([logFile] + additionalLogFiles).flatMap { [$0, $0.appendingPathExtension("1")] }))
            .filter { !keptFolders.contains($0.deletingLastPathComponent().standardizedFileURL.path) }
    }

    private static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code)
    }

    // Called under `lock`. Opens the handle once and reuses it; recreates after clear()/rotation.
    private func appendToFile(_ line: String) {
        // The memory buffer remains available for the removal report. A lease makes
        // admission atomic with maintenance, including first-open and log rotation.
        guard let operation = try? AppOperationGate.shared.beginOperation() else { return }
        defer { operation.finish() }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        let url = logFile
        if fileHandle == nil {
            // The Logs directory may not exist yet (logging can fire before bootstrap()).
            let dir = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if !FileManager.default.fileExists(atPath: url.path) {
                try? Data().write(to: url)
            }
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
        }
        try? fileHandle?.write(contentsOf: data)
        // Rotation: past ~1 MB keep a single .1 generation and start fresh, so the file can
        // never grow without bound.
        if let offset = try? fileHandle?.offset(), offset > 1_000_000 {
            try? fileHandle?.close()
            fileHandle = nil
            let rotated = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: rotated)
            try? FileManager.default.moveItem(at: url, to: rotated)
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"  // multi-day logs need the date
        return f
    }()
}
