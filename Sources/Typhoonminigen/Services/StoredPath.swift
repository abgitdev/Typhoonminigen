import Foundation
import Darwin

/// Validates names read from local indexes before they become filesystem authority.
enum StoredPath {
    enum Failure: LocalizedError {
        case invalidName, outsideRoot, busy
        var errorDescription: String? {
            switch self {
            case .invalidName: return L10n.tr("A saved file name is invalid. No file was changed.")
            case .outsideRoot: return L10n.tr("A saved path leaves its permitted folder. No file was changed.")
            case .busy: return L10n.tr("Another operation is using these files. Try again when it finishes.")
            }
        }
    }

    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\\") && !name.unicodeScalars.contains { $0.value == 0 }
    }

    static func isRelative(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { isComponent(String($0)) }
    }

    static func child(_ name: String, in root: URL) throws -> URL {
        guard isComponent(name) else { throw Failure.invalidName }
        return try relative(name, in: root)
    }

    static func relative(_ path: String, in root: URL) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ isComponent(String($0)) }), root.isFileURL else {
            throw Failure.invalidName
        }
        let candidate = root.appendingPathComponent(path).standardizedFileURL
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical.hasPrefix(canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/") else {
            throw Failure.outsideRoot
        }
        return candidate
    }

    /// Nonthrowing display adapters fail closed. Actual mutations must use the throwing API.
    static func displayURL(for name: String, in root: URL) -> URL {
        (try? child(name, in: root)) ?? URL(fileURLWithPath: "/dev/null/invalid-stored-path")
    }
}

/// Advisory process-wide and cross-process coordination, released even after a crash.
/// Keep an index lock across reload, mutation and atomic write; never across an await.
final class StorageFileLock: @unchecked Sendable {
    private var descriptor: Int32
    private let mutex = NSLock()
    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    static func acquire(at url: URL, exclusive: Bool = true, wait: Bool = true) throws -> StorageFileLock {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Do not follow a substituted lock-file symlink.
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let operation = (exclusive ? LOCK_EX : LOCK_SH) | (wait ? 0 : LOCK_NB)
        while flock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw StoredPath.Failure.busy }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return StorageFileLock(descriptor)
    }
    func unlock() {
        mutex.lock(); defer { mutex.unlock() }
        if descriptor >= 0 { _ = flock(descriptor, LOCK_UN); close(descriptor); descriptor = -1 }
    }
    deinit { unlock() }
}
