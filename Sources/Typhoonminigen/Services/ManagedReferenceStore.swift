import Foundation
import CoreGraphics
import ImageIO

/// Private inputs are addressed by decoded pixels, never by the user's source name/path.
/// Ownership comes from the two authoritative indexes, so no identifying tombstones remain.
enum ManagedReferenceStore {
    static func isIdentifier(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func lease(support: URL = AppPaths.appSupport) throws -> StorageFileLock {
        try StorageFileLock.acquire(at: try StoredPath.child(".reference-assets.lock", in: support), wait: false)
    }

    static func directory(support: URL = AppPaths.appSupport) throws -> URL {
        try StoredPath.child("References", in: support)
    }

    static func url(for id: String, support: URL = AppPaths.appSupport) throws -> URL {
        guard isIdentifier(id) else { throw StoredPath.Failure.invalidName }
        return try StoredPath.child(id + ".png", in: directory(support: support))
    }

    static func load(_ id: String, support: URL = AppPaths.appSupport) throws -> CGImage {
        let file = try url(for: id, support: support)
        guard let source = CGImageSourceCreateWithURL(file as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              try FileDigest.pixels(image) == id else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    /// Call with the CGImages already used by inference, not a second read of source files.
    /// A lossless decode/hash check is required before an asset can become a saved input.
    static func store(images: [CGImage], expectedHashes: [String] = [], support: URL = AppPaths.appSupport,
                      locked: Bool = false) throws -> [String] {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        let lock = locked ? nil : try lease(support: support); defer { lock?.unlock() }
        guard images.count <= 4, expectedHashes.isEmpty || expectedHashes.count == images.count else {
            throw StoredJSON.Failure.invalidRecord
        }
        let root = try directory(support: support)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        var created: [URL] = []
        do {
            return try images.enumerated().map { offset, image in
                let id = try FileDigest.pixels(image)
                guard expectedHashes.isEmpty || expectedHashes[offset] == id else { throw StoredJSON.Failure.invalidRecord }
                let file = try url(for: id, support: support)
                if !FileManager.default.fileExists(atPath: file.path) {
                    let data = try ImageSaver.pngData(image)
                    try data.write(to: file, options: .atomic)
                    created.append(file)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
                _ = try load(id, support: support)
                return id
            }
        } catch {
            for file in created { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    /// Read raw rows to retain forward-compatible extension fields and fail closed on corrupt indexes.
    /// Card previews and Gallery PNGs are derivatives: only live recipes own reference assets.
    static func collectUnused(support: URL = AppPaths.appSupport, locked: Bool = false) throws {
        let operation = try AppOperationGate.shared.beginOperation(); defer { operation.finish() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: support.path) else { return }
        let lock = locked ? nil : try lease(support: support); defer { lock?.unlock() }
        let root = try directory(support: support)
        guard fm.fileExists(atPath: root.path) else { return }
        var owned = Set<String>()
        func collect(_ value: Any) throws {
            if let row = value as? [String: Any] {
                if let raw = row["managedReferenceIDs"] {
                    guard let ids = raw as? [String], ids.count <= 4, ids.allSatisfy(isIdentifier) else {
                        throw StoredJSON.Failure.invalidRecord
                    }
                    owned.formUnion(ids)
                }
                if let archived = row["archivedGeneration"] { try collect(archived) }
            } else if let rows = value as? [Any] { for row in rows { try collect(row) } }
        }
        for name in ["generations.json", "custom-recipes.json"] {
            let index = try StoredPath.child(name, in: support)
            if fm.fileExists(atPath: index.path) {
                let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: index))
                guard raw is [Any] else { throw StoredJSON.Failure.invalidRecord }
                try collect(raw)
            }
        }
        for candidate in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = candidate.lastPathComponent
            let id = candidate.deletingPathExtension().lastPathComponent
            // Only `<pixel SHA-256>.png` is an asset. Anything else in this private folder is
            // residue (Finder's .DS_Store, an interrupted atomic write): remove it instead of
            // failing every Gallery and card cleanup that follows.
            guard candidate.pathExtension == "png", isIdentifier(id) else {
                try fm.removeItem(at: try StoredPath.child(name, in: root))
                continue
            }
            if !owned.contains(id) {
                let file = try StoredPath.child(name, in: root)
                // Scrub before unlinking: an interrupted cleanup still has the content ID
                // in its filename and can retry without retaining a separate tombstone.
                let tokens = [id, name, file.path]
                try AppLog.shared.removeLines(containing: tokens, additionalLogFiles: [AppPaths.legacyLogFile], exactIdentities: true)
                try GenerationMigrationPrivacy.removeGenerations(in: support, tokens: tokens, all: false)
                try fm.removeItem(at: file)
            }
        }
    }
}
