import Foundation
import CoreGraphics

/// Serializes publication with deletion/cache clearing. Decoding stays outside the lock.
enum GenerationThumbnailCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var revision: UInt64 = 0

    static func epoch() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return revision
    }

    static func clear<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        revision &+= 1
        return try body()
    }

    static func publish(_ image: CGImage, for gen: Generation, epoch: UInt64) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        guard epoch == revision, !AppOperationGate.shared.isInMaintenance,
              fm.fileExists(atPath: gen.imageURL.path) else { return false }
        if fm.fileExists(atPath: AppPaths.thumbnails.path),
           try fm.attributesOfItem(atPath: AppPaths.thumbnails.path)[.type] as? FileAttributeType != .typeDirectory {
            throw CleanupFailure(count: 1)
        }
        let url = try ImageSaver.savePNG(image, into: AppPaths.thumbnails, name: gen.imageFileName)
        // A gallery delete may have removed the source while savePNG was writing.
        guard fm.fileExists(atPath: gen.imageURL.path) else {
            do { try fm.removeItem(at: url) }
            catch { throw CleanupFailure(count: 1) }
            return false
        }
        return true
    }

    static func removeOrphans(keeping names: Set<String>, in directory: URL = AppPaths.thumbnails) throws {
        // Index reads also sweep orphans. Serialize with publication without invalidating
        // in-flight thumbnails of retained originals; only an explicit cache clear does that.
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let files: [URL]
        do {
            // A cache-root symlink does not establish ownership over its target.
            guard try fm.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw CleanupFailure(count: 1)
            }
            files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch { throw CleanupFailure(count: 1) }
        var failures = 0
        for file in files where !names.contains(file.lastPathComponent) {
            do { try fm.removeItem(at: file) }
            catch { failures += 1 }
        }
        if failures > 0 { throw CleanupFailure(count: failures) }
    }

    struct CleanupFailure: LocalizedError {
        let count: Int
        var errorDescription: String? {
            L10n.tr("Thumbnail cleanup incomplete: \(count) item(s) could not be removed. Try again.")
        }
    }
}
