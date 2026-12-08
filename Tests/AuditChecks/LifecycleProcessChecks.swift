import Foundation
import Darwin

// The runner and lifecycle state below are copied verbatim from production.
enum ProcessFixture {
    static let launched = DispatchSemaphore(value: 0)
    static let allowPublication = DispatchSemaphore(value: 0)
    nonisolated(unsafe) static var pausePublication = false
    static var toolDir: URL { URL(fileURLWithPath: CommandLine.arguments[2]) }
    enum UpscaleError: Error { case timedOut, toolFailed(Int) }
    // PRODUCTION_PROCESS_STATE
    // PRODUCTION_PROCESS_RUNNER
    static var isRunning: Bool {
        processLock.lock(); defer { processLock.unlock() }
        return currentProcess?.isRunning == true
    }
    static var pid: Int32? {
        processLock.lock(); defer { processLock.unlock() }
        return currentProcess?.processIdentifier
    }
    static func admitDownload(_ session: URLSession) -> Bool { beginDownload(session) }
}

// PRODUCTION_ITEM_STATE

// The production upscale slot state, without the Observation macro (unavailable to nested compilers).
// PRODUCTION_ACTIVITY

/// A transfer that never answers: only cancellation can end it.
final class StalledTransfer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@main enum LifecycleChecks {
    struct Failure: Error { let message: String }
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(message: message) }
    }
    static func main() throws {
        let mode = CommandLine.arguments[1]
        if mode == "activity" {
            try MainActor.assumeIsolated {
                let activity = Activity()
                let item = URL(fileURLWithPath: "/synthetic/gallery/item.png")
                let other = URL(fileURLWithPath: "/synthetic/gallery/other.png")
                let output = URL(fileURLWithPath: "/synthetic/gallery/item_x2.png")
                let first = UUID(), refused = UUID(), second = UUID()
                activity.begin(first, input: item, scale: 2)
                activity.update(first, status: "Upscaling")
                try require(activity.input == item && activity.status == "Upscaling" && activity.result(for: item) == nil,
                            "the slot does not show the running image")
                activity.end(first)
                activity.finish(first, result: .success(output))
                try require(activity.input == nil, "the slot stayed busy after its run")
                if case .success(let saved)? = activity.result(for: URL(fileURLWithPath: "/synthetic/gallery/../gallery/item.png")) {
                    try require(saved == output, "a reopened window got another result")
                } else { try require(false, "a reopened window lost how the run ended") }
                activity.finish(refused, result: .failure(CancellationError()))   // never held the slot
                if case .success? = activity.result(for: item) {} else { try require(false, "a refused request replaced the result") }
                activity.begin(second, input: item, scale: 4)
                try require(activity.result(for: item) == nil, "a new run kept the previous result")
                activity.finish(second, result: .failure(CancellationError()))
                activity.end(second)
                if case .failure? = activity.result(for: item) {} else { try require(false, "a failed run left no result") }
                activity.begin(UUID(), input: other, scale: 2)
                activity.forgetResults(named: ["item.png"])
                try require(activity.result(for: item) == nil, "deleting the image kept its upscale result")
                activity.forgetAllResults()
                print("PASS upscale results: kept per image for a reopened window, untouched by a refused request, cleared by a new run and by deletion")
            }
            return
        }
        if mode == "item-state" {
            let item = URL(fileURLWithPath: "/synthetic/gallery/item.png")
            let other = URL(fileURLWithPath: "/synthetic/gallery/other.png")
            let same = URL(fileURLWithPath: "/synthetic/gallery/../gallery/item.png")
            typealias State = UpscaleItemState
            try require(State.of(item: item, requestedScale: nil, slot: nil) == .idle, "idle item shows work")
            try require(State.of(item: item, requestedScale: 4, slot: nil) == .working(scale: 4, status: nil),
                        "the click did not show work before the service reported")
            try require(State.of(item: item, requestedScale: 4, slot: (item, 4, "Downloading")) == .working(scale: 4, status: "Downloading"),
                        "the service phase did not reach the window")
            try require(State.of(item: item, requestedScale: nil, slot: (same, 2, "Upscaling")) == .working(scale: 2, status: "Upscaling"),
                        "a reopened window lost the running upscale of its image")
            try require(State.of(item: item, requestedScale: nil, slot: (other, 2, nil)) == .unavailable,
                        "another image's upscale left this one's buttons available")
            try require(State.of(item: item, requestedScale: 2, slot: (other, 4, nil)) == .working(scale: 2, status: nil),
                        "a pending click on this image was hidden by another run")
            print("PASS upscale item state: immediate click, service phases, reopened window and other-item availability")
            return
        }
        if mode == "resistant-child" {
            signal(SIGTERM, SIG_IGN)
            try Data().write(to: ProcessFixture.toolDir.appendingPathComponent("child-ready"))
            Thread.sleep(forTimeInterval: 30)
            return
        }
        defer {
            ProcessFixture.allowPublication.signal()
            ProcessFixture.terminateCurrent()
        }
        if mode == "download-quit" {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StalledTransfer.self]
            let session = URLSession(configuration: configuration)
            try require(ProcessFixture.admitDownload(session), "upscaler download refused before quit")
            let finished = DispatchSemaphore(value: 0)
            let outcome = DispatchQueue(label: "outcome")
            nonisolated(unsafe) var code: URLError.Code?
            session.dataTask(with: URL(string: "https://example.invalid/upscaler.zip")!) { _, _, error in
                outcome.sync { code = (error as? URLError)?.code }
                finished.signal()
            }.resume()
            ProcessFixture.terminateCurrent()
            try require(finished.wait(timeout: .now() + 3) == .success, "quit left the upscaler download running")
            try require(outcome.sync { code } == .cancelled, "upscaler download ended without cancellation")
            try require(!ProcessFixture.admitDownload(URLSession(configuration: .ephemeral)), "upscaler download admitted after quit")
            print("PASS upscaler download cancelled by quit and refused afterwards")
            return
        }
        if mode == "failed-spawn" {
            var refused = false
            do { try ProcessFixture.run(URL(fileURLWithPath: "/synthetic-missing-executable"), []) }
            catch { refused = true }
            try require(refused, "missing tool accepted")
            ProcessFixture.terminateCurrent()
            try require(!ProcessFixture.isRunning, "failed spawn leaves no termination slot")
            print("PASS failed child launch and shutdown")
            return
        }
        if mode == "completed" {
            try ProcessFixture.run(URL(fileURLWithPath: "/usr/bin/true"), [])
            ProcessFixture.terminateCurrent()
            try require(!ProcessFixture.isRunning, "completed child retained")
            print("PASS completed child and shutdown")
            return
        }
        if mode == "timeout" {
            do { try ProcessFixture.run(URL(fileURLWithPath: "/bin/sleep"), ["30"], timeout: 0.05); try require(false, "timeout accepted") }
            catch ProcessFixture.UpscaleError.timedOut { }
            try require(!ProcessFixture.isRunning, "timed-out child retained")
            print("PASS timeout joins ordinary child")
            return
        }
        ProcessFixture.pausePublication = mode == "publication-race"
        let result = DispatchGroup(); result.enter()
        DispatchQueue.global().async {
            defer { result.leave() }
            do {
                let executable = mode == "resistant-quit" ? CommandLine.arguments[0] : "/bin/sleep"
                let arguments = mode == "resistant-quit" ? ["resistant-child", ProcessFixture.toolDir.path] : ["30"]
                try ProcessFixture.run(URL(fileURLWithPath: executable), arguments, timeout: 15)
            } catch { }
        }
        if ProcessFixture.pausePublication {
            try require(ProcessFixture.launched.wait(timeout: .now() + 3) == .success, "launch barrier")
            let quitting = DispatchGroup(); quitting.enter()
            DispatchQueue.global().async {
                defer { quitting.leave() }
                ProcessFixture.terminateCurrent()
            }
            // Quit waits on the real publication lock, then joins the published child.
            try require(quitting.wait(timeout: .now() + 0.05) == .timedOut, "quit escaped publication lock")
            ProcessFixture.allowPublication.signal()
            try require(quitting.wait(timeout: .now() + 8) == .success, "quit did not join child")
        } else {
            let deadline = Date().addingTimeInterval(3)
            while !ProcessFixture.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            try require(ProcessFixture.isRunning, "ordinary child launch")
            let child = ProcessFixture.pid!
            if mode == "resistant-quit" {
                let ready = ProcessFixture.toolDir.appendingPathComponent("child-ready")
                let deadline = Date().addingTimeInterval(3)
                while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                try require(FileManager.default.fileExists(atPath: ready.path), "resistant child readiness")
                defer { try? FileManager.default.removeItem(at: ready) }
            }
            ProcessFixture.terminateCurrent()
            try require(kill(child, 0) == -1 && errno == ESRCH, "child still present after quit")
        }
        try require(result.wait(timeout: .now() + 3) == .success, "run task did not join")
        try require(!ProcessFixture.isRunning, "live slot after quit")
        do { try ProcessFixture.run(URL(fileURLWithPath: "/bin/sleep"), ["30"]); try require(false, "post-quit launch accepted") }
        catch is CancellationError { }
        print("PASS owned child joined and subsequent launch rejected")
    }
}
