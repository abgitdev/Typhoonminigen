import Foundation

// The production sampling lifecycle (start/stop/setSampling and the health warning) is
// inserted verbatim by tools/check_telemetry_sampling.py. Only the system probes are replaced.
enum SystemRAM { static let bytesPerGiB: Int64 = 1_073_741_824 }

final class SampleLog: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = 0
    private var previous = false
    var count: Int { lock.withLock { samples } }
    var lastHadPreviousTicks: Bool { lock.withLock { previous } }
    func record(previousTicks: Bool) { lock.withLock { samples += 1; previous = previousTicks } }
}

@MainActor final class TelemetryService {
    struct CPUTicks: Sendable { var user: UInt32 = 0, system: UInt32 = 0, idle: UInt32 = 0, nice: UInt32 = 0 }
    var snapshot = TelemetrySnapshot()
    private var warningActive = false
    private var loop: Task<Void, Never>?
    private var prevTicks: CPUTicks?
    private let gpuName = "Synthetic GPU"
    private let gpuCores = 8
    private var running = false
    var isSampling: Bool { loop != nil }
    var healthWarningActive: Bool { warningActive }
    nonisolated static let samples = SampleLog()

    /// A CPU figure exists only against earlier ticks; the swap value is past the danger line.
    nonisolated static func collect(prev: CPUTicks?, fallbackCPU: Double, fallbackGPU: Double,
                                    gpuName: String, gpuCores: Int) -> (TelemetrySnapshot, CPUTicks) {
        samples.record(previousTicks: prev != nil)
        var snapshot = TelemetrySnapshot()
        snapshot.cpuPercent = prev == nil ? 0 : 37
        snapshot.swapUsedBytes = 11 * SystemRAM.bytesPerGiB
        snapshot.diskFreeBytes = 100 * SystemRAM.bytesPerGiB
        return (snapshot, CPUTicks(user: UInt32(samples.count)))
    }
    private func pushHistory(_ s: TelemetrySnapshot) {}
    // PRODUCTION_SAMPLING
}

/// The title-bar rail toggle's own predicate, beside the layout rules the rail itself uses.
// PRODUCTION_WORKSPACE_LAYOUT
enum RailToggle {
    // PRODUCTION_RAIL_FITS
}

@main enum TelemetrySamplingChecks {
    @MainActor static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: message, code: 1) }
    }
    @MainActor static func run() async throws {
        let telemetry = TelemetryService()
        let samples = TelemetryService.samples
        // Polling waits with generous deadlines: no assertion depends on the 1.5 s tick landing
        // inside a fixed sleep, so a loaded Mac cannot make this check flaky.
        func waitUntil(_ failure: String, _ ready: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(10)
            while !ready() && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try check(ready(), failure)
        }
        telemetry.setSampling(true)
        try check(telemetry.isSampling, "a shown window did not start its sampler")
        try await waitUntil("a shown window did not sample at once") { samples.count == 1 && telemetry.snapshot.swapUsedBytes > 0 }
        telemetry.setSampling(true)
        try check(samples.count == 1, "showing twice started a second sampler")
        telemetry.setSampling(false)
        try check(!telemetry.isSampling, "a hidden window kept its sampler")
        try await Task.sleep(for: .seconds(2))
        try check(samples.count == 1, "the paused sampler kept collecting")
        telemetry.setSampling(true)
        try await waitUntil("resumed telemetry showed a stale or zero CPU figure or a stale health warning") {
            samples.count == 2 && samples.lastHadPreviousTicks && telemetry.snapshot.cpuPercent == 37
                && telemetry.healthWarningActive
        }
        try await waitUntil("resumed telemetry did not keep sampling") { samples.count >= 3 }
        telemetry.setSampling(false)
        print("PASS: telemetry samples only while shown, pauses without work and resumes with an immediate fresh sample")

        // The rail toggle appears exactly when the Generate rail can: classic layout and a detail
        // area (window minus sidebar) of at least 1260 pt.
        for width in stride(from: CGFloat(860), through: 2200, by: 10) {
            for sidebar in [false, true] {
                let detail = width - (sidebar ? (width < 1120 ? 62 : 206) : 0)
                try check(RailToggle.railFits(windowWidth: width, sidebarVisible: sidebar, compactWorkspace: false) == (detail >= 1260),
                          "rail toggle and rail disagree at \(width) pt, sidebar \(sidebar)")
                try check(!RailToggle.railFits(windowWidth: width, sidebarVisible: sidebar, compactWorkspace: true),
                          "rail toggle shown in the compact workspace")
            }
        }
        print("PASS: the telemetry rail toggle is shown exactly when the rail fits")
    }
    @MainActor static func main() async {
        do { try await run() } catch { print("FAIL: \(error)"); exit(1) }
    }
}
