import Foundation

/// Checks model parts off the main actor: the model store stays locked for minutes while
/// Models verifies or locates a source, and focusing a window must never wait for that.
/// Requests made while a check runs fold into one follow-up check, and an answer is
/// published only when nothing newer was requested or decided in the meantime.
@MainActor final class ModelAvailabilityProbe<Answer: Sendable> {
    struct Check {
        let work: @Sendable () -> Answer
        let publish: @MainActor (Answer) -> Void
    }
    private(set) var task: Task<Void, Never>?
    /// Called on the main actor when no check is pending any more.
    var onSettled: (@MainActor () -> Void)?
    private var prepare: (@MainActor () -> Check?)?
    private var generation = 0
    private var requested = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// `prepare` runs when the check starts and captures what to check; nil skips it.
    func request(_ prepare: @escaping @MainActor () -> Check?) {
        self.prepare = prepare
        generation &+= 1
        requested = true
        guard task == nil else { return }
        task = Task { [weak self] in
            // One check for a burst of triggers: an editor opening, its first key, a Models refresh.
            try? await Task.sleep(for: .milliseconds(50))
            while let self, self.requested, let check = self.prepare?() {
                self.requested = false
                let generation = self.generation
                let answer = await Task.detached(priority: .userInitiated) { check.work() }.value
                if generation == self.generation { check.publish(answer) }
            }
            self?.task = nil
            self?.resumeWaiters()
            self?.onSettled?()
        }
    }

    /// Returns once no check is pending, or as soon as the calling task is cancelled.
    func settled() async {
        guard task != nil else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || task == nil { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume() }
        }
    }

    private func resumeWaiters() {
        let waiting = waiters.values
        waiters = [:]
        for waiter in waiting { waiter.resume() }
    }

    /// An answer decided on the main actor (memory limits, an explicit Generate) wins over a pending check.
    func supersede() {
        generation &+= 1
        requested = false
    }
}
