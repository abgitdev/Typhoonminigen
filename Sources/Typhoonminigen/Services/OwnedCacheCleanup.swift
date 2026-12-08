import Foundation

/// Cleanup accepts an explicit application-owned root, never an inferred list of repos in
/// a shared cache. A symlink at the root is not evidence that the target belongs to us.
enum OwnedCacheCleanup {
    static func size(_ root: URL) -> Int64 {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: root.path) else { return 0 }
        if attrs[.type] as? FileAttributeType != .typeDirectory {
            return (attrs[.size] as? NSNumber)?.int64Value ?? 0
        }
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return 0 }
        var result: Int64 = 0
        for case let file as URL in enumerator {
            if let attributes = try? fm.attributesOfItem(atPath: file.path),
               attributes[.type] as? FileAttributeType != .typeDirectory {
                result += (attributes[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        return result
    }
    static func clear(in root: URL, protects: (URL) -> Bool = { _ in false },
                      remove: (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) })
        -> (freed: Int64, failures: [String]) {
        var freed: Int64 = 0, failures: [String] = []
        do {
            let fm = FileManager.default
            guard fm.fileExists(atPath: root.path) else { return (0, []) }
            guard (try fm.attributesOfItem(atPath: root.path))[.type] as? FileAttributeType == .typeDirectory else {
                throw StoredPath.Failure.outsideRoot
            }
            for file in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                guard (try? StoredPath.child(file.lastPathComponent, in: root)) != nil else {
                    failures.append("unsafe cache item"); continue
                }
                guard !protects(file) else { failures.append("protected cache item"); continue }
                let bytes = size(file)
                do { try remove(file); freed += bytes }
                catch { failures.append("cache item removal") }
            }
        } catch { failures.append("cache enumeration") }
        return (freed, failures)
    }
}
