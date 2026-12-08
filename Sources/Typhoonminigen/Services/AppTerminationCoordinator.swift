import Foundation

/// Arbitration must also work when native work blocks the main actor.
private final class TerminationCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
}

/// Keeps AppKit alive while workers cancel/join. The independent dispatch
/// deadline can exit even if a synchronous native call blocks the main actor.
@MainActor
final class AppTerminationCoordinator {
    private(set) var started = false
    private var deadlineWork: DispatchWorkItem?

    func start(timeout: Duration = .seconds(60),
               cleanup: @escaping @MainActor () async -> Void,
               finished: @escaping @MainActor () -> Void,
               timedOut: @escaping @Sendable () -> Void) {
        guard !started else { return }
        started = true
        let completion = TerminationCompletion()
        let deadline = DispatchWorkItem { @Sendable in
            guard completion.claim() else { return }
            timedOut()
        }
        deadlineWork = deadline
        let components = timeout.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, seconds), execute: deadline)
        Task { @MainActor in
            await cleanup()
            guard completion.claim() else { return }
            deadlineWork?.cancel()
            deadlineWork = nil
            finished()
        }
    }
}
