import Foundation

// Only error localization is stubbed. The coordinator and admission gate are
// compiled directly from the production files by check_termination.py.
enum L10n { static func tr(_ value: String) -> String { value } }

@MainActor
private final class Latch {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
}

@main
enum TerminationChecks {
    struct Failure: Error, CustomStringConvertible { let description: String }
    @MainActor
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(description: message) }
    }
    @MainActor
    static func waitUntil(_ message: String, _ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(2)
        while !condition() {
            if ContinuousClock.now >= limit { throw Failure(description: message) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @MainActor
    static func joinedCleanup() async throws {
        let gate = AppOperationGate()
        let lease = try gate.beginOperation()
        let latch = Latch()
        let coordinator = AppTerminationCoordinator()
        var cleanupCount = 0, finishedCount = 0
        let timeoutCount = LockedCount(), duplicateCount = LockedCount()
        var repliedAfterDrain = false
        coordinator.start(timeout: .milliseconds(100), cleanup: {
            cleanupCount += 1
            gate.beginShutdown()
            await latch.wait()
            lease.finish()
        }, finished: {
            repliedAfterDrain = gate.isDrained
            finishedCount += 1
        }, timedOut: { timeoutCount.increment() })
        // Duplicate quit requests must neither start another cleanup nor reply early.
        coordinator.start(cleanup: { duplicateCount.increment() },
                          finished: { duplicateCount.increment() }, timedOut: { duplicateCount.increment() })
        try check(coordinator.started, "start must synchronously latch repeated quit requests")
        try await waitUntil("cleanup did not start") { cleanupCount == 1 }
        try await Task.sleep(for: .milliseconds(15))
        try check(finishedCount == 0 && timeoutCount.value == 0, "reply preceded worker join")
        try check(!gate.isDrained, "existing operation disappeared during shutdown")
        do { _ = try gate.beginOperation(); throw Failure(description: "shutdown admitted new work") }
        catch is AppOperationGate.AdmissionError {}
        do { _ = try gate.beginMaintenance(); throw Failure(description: "shutdown admitted maintenance") }
        catch is AppOperationGate.AdmissionError {}
        latch.release()
        try await waitUntil("joined cleanup did not reply") { finishedCount == 1 }
        try check(repliedAfterDrain, "reply occurred before the operation lease drained")
        lease.finish() // Duplicate release must remain harmless.
        try check(gate.isDrained, "lease finish must be idempotent")
        try await Task.sleep(for: .milliseconds(120))
        coordinator.start(cleanup: { duplicateCount.increment() },
                          finished: { duplicateCount.increment() }, timedOut: { duplicateCount.increment() })
        try await Task.sleep(for: .milliseconds(5))
        try check(cleanupCount == 1 && finishedCount == 1 && timeoutCount.value == 0 && duplicateCount.value == 0,
                  "completed shutdown must reply exactly once and cancel its deadline")
        print("PASS termination: waits for cleanup and lease drain; start/reply once; deadline cancelled")
    }

    @MainActor
    static func uncooperativeCleanup() async throws {
        let latch = Latch()
        let coordinator = AppTerminationCoordinator()
        var finishedCount = 0
        let timeoutCount = LockedCount()
        let start = ContinuousClock.now
        coordinator.start(timeout: .milliseconds(40), cleanup: {
            // This suspended worker ignores cancellation, like an uncooperative native call.
            await latch.wait()
        }, finished: { finishedCount += 1 }, timedOut: { timeoutCount.increment() })
        try await waitUntil("uncooperative cleanup blocked the deadline") { timeoutCount.value == 1 }
        try check(start.duration(to: .now) < .seconds(1), "shutdown deadline was not bounded")
        try check(finishedCount == 0, "timeout also replied through successful cleanup")
        latch.release() // A late completion must not send a second reply after timeout.
        try await Task.sleep(for: .milliseconds(60))
        try check(timeoutCount.value == 1 && finishedCount == 0, "late cleanup completed twice")
        print("PASS termination: bounded uncooperative timeout; late completion suppressed")
    }

    @MainActor
    static func blockMainActor(_ semaphore: DispatchSemaphore) -> DispatchTimeoutResult {
        semaphore.wait(timeout: .now() + 0.5)
    }

    @MainActor
    static func blockedMainActor() async throws {
        let coordinator = AppTerminationCoordinator()
        let observedDeadline = DispatchSemaphore(value: 0)
        let timeouts = LockedCount()
        var finishedCount = 0
        coordinator.start(timeout: .milliseconds(30), cleanup: {},
                          finished: { finishedCount += 1 }, timedOut: {
            timeouts.increment()
            observedDeadline.signal()
        })
        // Deliberately occupy the main actor with a synchronous wait. A watchdog
        // scheduled on that actor cannot run until this wait returns.
        let result = blockMainActor(observedDeadline)
        try check(result == .success && timeouts.value == 1,
                  "main actor blockage prevented the off-main shutdown deadline")
        try await Task.sleep(for: .milliseconds(20))
        try check(finishedCount == 0 && timeouts.value == 1,
                  "cleanup replied after the off-main deadline won")
        print("PASS termination: deadline fires while main actor is synchronously blocked")
    }

    @MainActor
    static func admittedFinalPersistence() throws {
        let gate = AppOperationGate()
        let parent = try gate.beginOperation()
        let otherGate = AppOperationGate()
        let unrelated = try otherGate.beginOperation()
        defer { unrelated.finish() }
        gate.beginShutdown()
        let persistence = try gate.beginOperation(continuing: parent)
        do {
            _ = try gate.beginOperation(continuing: unrelated)
            throw Failure(description: "shutdown accepted a parent belonging to another gate")
        } catch is AppOperationGate.AdmissionError {}
        parent.finish()
        try check(!gate.isDrained, "parent finish discarded its final persistence child")
        do {
            _ = try gate.beginOperation(continuing: parent)
            throw Failure(description: "shutdown accepted a finished parent")
        } catch is AppOperationGate.AdmissionError {}
        persistence.finish()
        try check(gate.isDrained, "final persistence child did not drain")
        print("PASS termination: admitted final persistence drains; wrong-gate and finished parents rejected")
    }

    /// Storage helpers nested in an admitted deletion continue the task's lease after shutdown.
    @MainActor
    static func nestedTaskContinuation() throws {
        let gate = AppOperationGate()
        let parent = try gate.beginOperation()
        gate.beginShutdown()
        let nested = try AppOperationGate.current.withValue(parent) { try gate.beginOperation() }
        nested.finish()
        do {
            _ = try gate.beginOperation()
            throw Failure(description: "shutdown admitted work outside the admitted task")
        } catch is AppOperationGate.AdmissionError {}
        let otherGate = AppOperationGate()
        let foreign = try otherGate.beginOperation()
        defer { foreign.finish() }
        do {
            _ = try AppOperationGate.current.withValue(foreign) { try gate.beginOperation() }
            throw Failure(description: "shutdown accepted a task lease belonging to another gate")
        } catch is AppOperationGate.AdmissionError {}
        parent.finish()
        do {
            _ = try AppOperationGate.current.withValue(parent) { try gate.beginOperation() }
            throw Failure(description: "shutdown accepted a finished task lease")
        } catch is AppOperationGate.AdmissionError {}
        try check(gate.isDrained, "nested task operation did not drain")
        print("PASS termination: nested helpers continue the admitted task lease; other and finished leases rejected")
    }

    @MainActor
    static func maintenanceDrain() throws {
        let gate = AppOperationGate()
        let maintenance = try gate.beginMaintenance()
        gate.beginShutdown()
        gate.beginShutdown()
        try check(!gate.isDrained, "shutdown ignored existing maintenance")
        maintenance.finish()
        maintenance.finish()
        try check(gate.isDrained, "maintenance did not drain")
        do { _ = try gate.beginOperation(); throw Failure(description: "draining reopened admission") }
        catch is AppOperationGate.AdmissionError {}
        print("PASS termination: maintenance drains; shutdown admission remains closed")
    }

    @MainActor
    static func main() async {
        do {
            try await joinedCleanup()
            try await uncooperativeCleanup()
            try await blockedMainActor()
            try admittedFinalPersistence()
            try nestedTaskContinuation()
            try maintenanceDrain()
        } catch {
            FileHandle.standardError.write(Data("FAIL termination: \(error)\n".utf8))
            exit(1)
        }
    }
}
