import Foundation

/// Multi-index deletion journal. Call under the store's file lock. Before commit recovery
/// restores both records and files; after commit it completes only the owned trash removal.
enum StorageTransaction {
    struct Update { let url: URL; let data: Data }
    private struct Record: Codable { let path: String; let before: Data?; let after: Data }
    private struct Journal: Codable {
        var version = 1
        let id: UUID
        let records: [Record]
        let paths: [String]
        var committed = false
    }
    private static func location(_ root: URL) -> URL { root.appendingPathComponent(".storage-transaction.json") }
    private static func save(_ journal: Journal, root: URL) throws {
        try JSONEncoder().encode(journal).write(to: location(root), options: .atomic)
        let handle = try FileHandle(forWritingTo: location(root)); defer { try? handle.close() }
        try handle.synchronize()
    }
    private static func relative(_ url: URL, in root: URL) throws -> String {
        let prefix = root.standardizedFileURL.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw StoredPath.Failure.outsideRoot }
        let value = String(url.standardizedFileURL.path.dropFirst(prefix.count))
        _ = try StoredPath.relative(value, in: root)
        return value
    }
    static func recover(in root: URL) throws {
        let fm = FileManager.default
        let file = location(root)
        guard fm.fileExists(atPath: file.path) else { return }
        _ = try StoredPath.child(file.lastPathComponent, in: root)
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        guard journal.version == 1 else { throw DataMigration.Failure.futureSchema }
        let stage = try StoredPath.child(".transaction-" + journal.id.uuidString, in: root)
        for record in journal.records {
            let url = try StoredPath.relative(record.path, in: root)
            let current = fm.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            guard current == record.before || current == record.after else { throw DataMigration.Failure.conflict }
        }
        if !journal.committed {
            for (index, path) in journal.paths.enumerated() {
                let source = try StoredPath.relative(path, in: root)
                let backup = try StoredPath.child(String(index), in: stage)
                if fm.fileExists(atPath: backup.path) {
                    guard !fm.fileExists(atPath: source.path) else { throw DataMigration.Failure.conflict }
                    try fm.moveItem(at: backup, to: source)
                }
            }
            for record in journal.records {
                let url = try StoredPath.relative(record.path, in: root)
                if let before = record.before { try before.write(to: url, options: .atomic) }
                else if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
            }
        }
        if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
        try fm.removeItem(at: file)
    }
    static func delete(_ sources: [URL], updates: [Update], in root: URL,
                       checkpoint: (String) throws -> Void = { _ in }) throws {
        try recover(in: root)
        let fm = FileManager.default
        let paths = try sources.filter { fm.fileExists(atPath: $0.path) }.map { try relative($0, in: root) }
        let records = try updates.map { update in
            Record(path: try relative(update.url, in: root),
                   before: fm.fileExists(atPath: update.url.path) ? try Data(contentsOf: update.url) : nil, after: update.data)
        }
        var journal = Journal(id: UUID(), records: records, paths: paths)
        let stage = try StoredPath.child(".transaction-" + journal.id.uuidString, in: root)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try save(journal, root: root)
        // Fault hooks deliberately leave the journal like a process interruption.
        try checkpoint("journal")
        do {
            for (index, path) in paths.enumerated() {
                try fm.moveItem(at: try StoredPath.relative(path, in: root), to: try StoredPath.child(String(index), in: stage))
            }
            try checkpoint("files-staged")
            for record in records {
                let url = try StoredPath.relative(record.path, in: root)
                try record.after.write(to: url, options: .atomic)
                let handle = try FileHandle(forWritingTo: url); try handle.synchronize(); try handle.close()
                try checkpoint("index-written")
            }
            journal.committed = true
            try save(journal, root: root)
        } catch {
            try recover(in: root)
            throw error
        }
        try checkpoint("committed")
        try recover(in: root)
    }
}
