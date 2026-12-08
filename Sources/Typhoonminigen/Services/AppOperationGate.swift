import Foundation

/// Process-wide admission for data users and destructive maintenance. Leases cover
/// asynchronous work through its final write/teardown, rather than a busy snapshot.
final class AppOperationGate: @unchecked Sendable {
    static let shared = AppOperationGate()
    private let lock = NSLock()
    private var operations = 0
    private var maintenance = false
    private var shuttingDown = false

    /// Close admission before cancelling workers; existing leases remain valid until joined.
    func beginShutdown() {
        lock.lock(); defer { lock.unlock() }
        shuttingDown = true
    }

    var isDrained: Bool {
        lock.lock(); defer { lock.unlock() }
        return operations == 0 && !maintenance
    }

    var isInMaintenance: Bool {
        lock.lock(); defer { lock.unlock() }
        return maintenance
    }

    /// The admitted operation the current task runs under. Storage helpers nested in it
    /// (logs, JSON catalogs, reference assets) continue that lease, so a deletion admitted
    /// before Quit can finish its privacy cleanup. TaskLocal is used directly instead of the
    /// @TaskLocal macro: nested compilers run inside Xcode's plugin sandbox, where a second
    /// macro-plugin sandbox is unavailable.
    static let current = TaskLocal<Lease?>(wrappedValue: nil)

    /// An already admitted worker may finish its final persistence after shutdown
    /// closes admission. The explicit parent (or the task's `current` lease) must still
    /// belong to this gate and be active; this does not reopen admission for unrelated work.
    func beginOperation(continuing parent: Lease? = nil) throws -> Lease {
        let parent = parent ?? Self.current.get()
        lock.lock(); defer { lock.unlock() }
        guard !maintenance, !shuttingDown || parent?.isActive(for: self) == true else {
            throw AdmissionError.maintenance
        }
        operations += 1
        return Lease(owner: self) { [self] in
            lock.lock(); defer { lock.unlock() }
            operations -= 1
        }
    }

    func beginMaintenance() throws -> Lease {
        lock.lock(); defer { lock.unlock() }
        guard !maintenance, !shuttingDown, operations == 0 else { throw AdmissionError.busy }
        maintenance = true
        return Lease(owner: self, maintenance: true) { [self] in
            lock.lock(); defer { lock.unlock() }
            maintenance = false
        }
    }

    func ownsMaintenance(_ lease: Lease) -> Bool {
        lease.maintenance && lease.isActive(for: self)
    }

    enum AdmissionError: LocalizedError {
        case maintenance, busy
        var errorDescription: String? {
            switch self {
            case .maintenance: L10n.tr("Data maintenance is in progress. New work is unavailable.")
            case .busy: L10n.tr("Work is still using the app data. Wait for it to finish.")
            }
        }
    }

    final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private let owner: ObjectIdentifier
        private var release: (@Sendable () -> Void)?
        fileprivate let maintenance: Bool
        fileprivate init(owner: AppOperationGate, maintenance: Bool = false, _ release: @escaping @Sendable () -> Void) {
            self.owner = ObjectIdentifier(owner)
            self.maintenance = maintenance
            self.release = release
        }
        fileprivate func isActive(for gate: AppOperationGate) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return owner == ObjectIdentifier(gate) && release != nil
        }
        func finish() {
            lock.lock()
            let action = release
            release = nil
            lock.unlock()
            action?()
        }
        deinit { finish() }
    }
}
