import Foundation
import Darwin

/// A separate data root keeps older binaries from writing to the new library. Originals,
/// unknown files and external links are retained; neither migration nor rollback removes them.
enum DataMigration {
    static let currentSchema = 3
    struct Entry: Codable, Equatable {
        let path: String
        let kind: String
        let size: Int64
        let sha256: String?
        let link: String?
    }
    struct Manifest: Codable {
        var schema = currentSchema
        let migrationID: UUID
        let sourceSchema: Int
        let entries: [Entry]
        let warnings: [String]
    }
    struct Journal: Codable {
        let id: UUID
        var phase: String
        let entries: [Entry]
        var completed: Set<String>
        var preparedEntries: [Entry]? = nil
    }
    enum Failure: LocalizedError {
        case futureSchema, changedSource, invalidTree, rolledBack, conflict
        var errorDescription: String? {
            switch self {
            case .futureSchema: L10n.tr("This data format needs a newer version of Typhoonminigen. The library was not changed.")
            case .changedSource: L10n.tr("The original library changed during migration. Close the other copy and restart migration; both copies are preserved.")
            case .invalidTree: L10n.tr("The library contains an invalid path or unsupported file. Migration stopped without changing the original.")
            case .rolledBack: L10n.tr("This migration was rolled back. The surviving library is available in the original location. Gallery deletions also apply to retained copies.")
            case .conflict: L10n.tr("Migration found conflicting saved state. All copies are preserved for recovery.")
            }
        }
    }
    static func hasLinkedImages(in library: URL) -> Bool {
        var info = stat()
        // lstat observes the leaf itself, including a dangling link.
        return lstat(library.appendingPathComponent("Images").path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    static func manifestURL(_ root: URL) -> URL { root.appendingPathComponent("storage-format.json") }
    static func shouldImportLegacy(into destination: URL) -> Bool {
        !FileManager.default.fileExists(atPath: destination.appendingPathExtension("reset").path)
    }
    /// A relaunch after explicit removal must not resurrect older data or settings.
    static func markExplicitReset(_ destination: URL) throws {
        try write(["schema": currentSchema], to: destination.appendingPathExtension("reset"))
    }
    static func estimatedBytes(_ root: URL) throws -> Int64 {
        var bytes: Int64 = 0
        if let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) {
            for case let file as URL in entries {
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                if values.isRegularFile == true, values.isSymbolicLink != true { bytes += Int64(values.fileSize ?? 0) }
            }
        }
        return bytes
    }
    static func checkSchema(_ root: URL) throws {
        let data = try Data(contentsOf: manifestURL(root))
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.schema == currentSchema else { throw Failure.futureSchema }
    }
    private static func journalURL(_ destination: URL) -> URL { destination.appendingPathExtension("migration.json") }
    private static func staging(_ destination: URL, _ id: UUID) -> URL { destination.appendingPathExtension("staging-" + id.uuidString) }
    private static func archive(_ destination: URL, _ id: UUID) -> URL { destination.appendingPathExtension("archive-" + id.uuidString) }
    static func lifecycleLease(for destination: URL) throws -> StorageFileLock {
        try StorageFileLock.acquire(at: destination.appendingPathExtension("migration.lock"), wait: false)
    }

    /// Exact names authored by migration; never follow a substituted root symlink.
    static func retainedLibraryRoots(for destination: URL) throws -> [URL] {
        let fm = FileManager.default, parent = destination.deletingLastPathComponent()
        guard fm.fileExists(atPath: parent.path) else { return [] }
        return try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).filter { file in
            let prefixes = [destination.lastPathComponent + ".archive-", destination.lastPathComponent + ".staging-"]
            guard prefixes.contains(where: { file.lastPathComponent.hasPrefix($0)
                && UUID(uuidString: String(file.lastPathComponent.dropFirst($0.count))) != nil }) else { return false }
            guard try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw Failure.invalidTree
            }
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func removalTargets(for destination: URL) throws -> [URL] {
        try retainedLibraryRoots(for: destination) + [journalURL(destination)]
    }

    /// Gallery deletion runs only against a fully settled migration. In particular do not
    /// redact a copying/prepared receipt and thereby invalidate its retry inventory.
    static func recoverBeforeGenerationDeletion(source: URL, destination: URL,
        validate: (URL) throws -> [String]) throws {
        let file = journalURL(destination)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        _ = try StoredPath.child(file.lastPathComponent, in: file.deletingLastPathComponent())
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        if journal.phase == "committed" { return }
        try prepare(source: source, destination: destination, validate: validate)
    }
    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(value).write(to: url, options: .atomic)
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.synchronize()
    }

    /// Hashes are streaming; this never opens models in MLX or follows links to external data.
    static func inventory(_ root: URL) throws -> [Entry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else { throw Failure.invalidTree }
        var result: [Entry] = []
        func walk(_ directory: URL, prefix: String) throws {
            for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard StoredPath.isComponent(url.lastPathComponent) else { throw Failure.invalidTree }
                let path = prefix + url.lastPathComponent
                let attrs = try fm.attributesOfItem(atPath: url.path)
                switch attrs[.type] as? FileAttributeType {
                case .typeDirectory:
                    result.append(Entry(path: path, kind: "directory", size: 0, sha256: nil, link: nil))
                    try walk(url, prefix: path + "/")
                case .typeSymbolicLink:
                    result.append(Entry(path: path, kind: "link", size: 0, sha256: nil, link: try fm.destinationOfSymbolicLink(atPath: url.path)))
                case .typeRegular:
                    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                    let hash = try FileDigest.sha256(url)
                    let after = try fm.attributesOfItem(atPath: url.path)
                    guard (after[.size] as? NSNumber)?.int64Value == size,
                          after[.modificationDate] as? Date == attrs[.modificationDate] as? Date else { throw Failure.changedSource }
                    result.append(Entry(path: path, kind: "file", size: size, sha256: hash, link: nil))
                default: throw Failure.invalidTree
                }
            }
        }
        try walk(root, prefix: "")
        return result
    }

    /// Call under the application data-root lease. The checkpoint hook simulates process
    /// interruption at durable boundaries; retry uses the same journal and stable IDs.
    static func prepare(source: URL, destination: URL,
                        validate: (URL) throws -> [String] = { _ in [] },
                        checkpoint: (String) throws -> Void = { _ in }) throws {
        let lifecycle = try lifecycleLease(for: destination); defer { lifecycle.unlock() }
        let fm = FileManager.default
        guard source.standardizedFileURL.path != destination.standardizedFileURL.path, !destination.path.hasPrefix(source.path + "/"),
              destination.standardizedFileURL.path == destination.resolvingSymlinksInPath().standardizedFileURL.path else { throw Failure.invalidTree }
        let journalPath = journalURL(destination)
        var saved: Journal? = nil
        if fm.fileExists(atPath: journalPath.path) { saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalPath)) }
        if var journal = saved, journal.phase == "rollback-pending" {
            let target = archive(destination, journal.id)
            if fm.fileExists(atPath: destination.path), !fm.fileExists(atPath: target.path) { try fm.moveItem(at: destination, to: target) }
            guard fm.fileExists(atPath: target.path), !fm.fileExists(atPath: destination.path) else { throw Failure.conflict }
            journal.phase = "rolled-back"; try write(journal, to: journalPath); saved = journal
        }
        if saved?.phase == "rolled-back" { throw Failure.rolledBack }
        if fm.fileExists(atPath: destination.path) {
            try checkSchema(destination)
            if var journal = saved, journal.phase != "committed" {
                let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL(destination)))
                guard manifest.migrationID == journal.id else { throw Failure.conflict }
                journal.phase = "committed"; try write(journal, to: journalPath)
            }
            return
        }
        let importing = shouldImportLegacy(into: destination)
        if !importing { saved = nil }
        let entries = importing ? try inventory(source) : []
        if importing, fm.fileExists(atPath: manifestURL(source).path) {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL(source))) as? [String: Any]
            guard object?["schema"] as? Int == 2 else { throw Failure.futureSchema }
        }
        var journal = saved ?? Journal(id: UUID(), phase: "copying", entries: entries, completed: [])
        guard journal.entries == entries, journal.phase == "copying" || journal.phase == "prepared" else { throw Failure.changedSource }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(journal, to: journalPath)
        try checkpoint("journal")
        let stage = staging(destination, journal.id)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        if journal.phase == "prepared" {
            guard let verified = journal.preparedEntries, try inventory(stage) == verified else { throw Failure.conflict }
            try fm.moveItem(at: stage, to: destination)
            journal.phase = "committed"; try write(journal, to: journalPath)
            return
        }
        for entry in entries {
            guard StoredPath.isRelative(entry.path) else { throw Failure.invalidTree }
            // Parent components must be real directories; links are never traversed.
            let target = stage.appendingPathComponent(entry.path)
            let parent = target.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard parent == stage.path || parent.hasPrefix(stage.path + "/") else { throw Failure.invalidTree }
            if journal.completed.contains(entry.path) {
                let kind = (try? fm.attributesOfItem(atPath: target.path))?[.type] as? FileAttributeType
                if entry.kind == "file", kind == .typeRegular, (try? FileDigest.sha256(target)) == entry.sha256 { continue }
                if entry.kind == "directory", kind == .typeDirectory { continue }
                if entry.kind == "link", kind == .typeSymbolicLink {
                    let resolved = URL(fileURLWithPath: entry.link!, relativeTo: originalParent(source, entry.path)).standardizedFileURL
                    let expected = resolved.path.hasPrefix(source.path + "/") ? destination.path + resolved.path.dropFirst(source.path.count) : resolved.path
                    if (try? fm.destinationOfSymbolicLink(atPath: target.path)) == expected { continue }
                }
                // An interrupted validation may already have rebound paths in this JSON.
                // Recopy it from the unchanged source before repeating validation.
                journal.completed.remove(entry.path)
            }
            let original = source.appendingPathComponent(entry.path)
            if entry.kind == "directory" { try fm.createDirectory(at: target, withIntermediateDirectories: true) }
            else {
                // A copy interrupted before its journal update is rebuilt from the original.
                if (try? fm.attributesOfItem(atPath: target.path)) != nil { try fm.removeItem(at: target) }
                if entry.kind == "link", let link = entry.link {
                    let resolved = URL(fileURLWithPath: link, relativeTo: original.deletingLastPathComponent()).standardizedFileURL
                    let translated = resolved.path.hasPrefix(source.path + "/")
                        ? destination.path + resolved.path.dropFirst(source.path.count) : resolved.path
                    try fm.createSymbolicLink(atPath: target.path, withDestinationPath: translated)
                } else {
                    // APFS clones preserve independent bytes without allocating another full
                    // weight file. Other filesystems fall back to an ordinary checked copy.
                    if clonefile(original.path, target.path, 0) != 0 { try fm.copyItem(at: original, to: target) }
                    guard try FileDigest.sha256(target) == entry.sha256 else { throw Failure.changedSource }
                }
            }
            journal.completed.insert(entry.path)
            try write(journal, to: journalPath)
            try checkpoint("copied")
        }
        if importing, try inventory(source) != entries { throw Failure.changedSource }
        let warnings = try validate(stage)
        try write(Manifest(migrationID: journal.id, sourceSchema: entries.isEmpty ? 3 : 2, entries: entries, warnings: warnings), to: manifestURL(stage))
        journal.preparedEntries = try inventory(stage)
        journal.phase = "prepared"; try write(journal, to: journalPath)
        try checkpoint("prepared")
        try fm.moveItem(at: stage, to: destination)
        try checkpoint("committed-root")
        journal.phase = "committed"; try write(journal, to: journalPath)
    }

    private static func originalParent(_ root: URL, _ path: String) -> URL {
        root.appendingPathComponent(path).deletingLastPathComponent()
    }

    /// Preserve ALL post-upgrade data in a separate archive. The 2.x source is untouched;
    /// this is rollback, not a lossy downgrade export into an older schema.
    @discardableResult static func rollback(destination: URL, checkpoint: (String) throws -> Void = { _ in }) throws -> URL {
        let lifecycle = try lifecycleLease(for: destination); defer { lifecycle.unlock() }
        let path = journalURL(destination)
        var journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: path))
        let target = archive(destination, journal.id)
        if journal.phase == "rolled-back" {
            guard FileManager.default.fileExists(atPath: target.path), !FileManager.default.fileExists(atPath: destination.path) else { throw Failure.conflict }
            return target
        }
        if journal.phase == "rollback-pending" {
            if FileManager.default.fileExists(atPath: destination.path), !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.moveItem(at: destination, to: target)
            }
            guard FileManager.default.fileExists(atPath: target.path), !FileManager.default.fileExists(atPath: destination.path) else { throw Failure.conflict }
            journal.phase = "rolled-back"; try write(journal, to: path)
            return target
        }
        try checkSchema(destination)
        guard journal.phase == "committed" else { throw Failure.conflict }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL(destination)))
        guard manifest.migrationID == journal.id else { throw Failure.conflict }
        journal.phase = "rollback-pending"; try write(journal, to: path)
        try checkpoint("rollback-journal")
        try FileManager.default.moveItem(at: destination, to: target)
        try checkpoint("rollback-archive")
        journal.phase = "rolled-back"; try write(journal, to: path)
        return target
    }
}
