import Foundation
import CoreGraphics
import CryptoKit
import ImageIO

/// Wraps the pinned official `realesrgan-ncnn-vulkan` release (BSD-3).
/// Downloads it once (~50 MB) into Application Support/Tools. The native model produces
/// ×4; the ×2 result is derived by resizing that output, never by passing `-s 2`.
enum UpscaleService {
    static let releaseURL = URL(string:
        "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesrgan-ncnn-vulkan-20220424-macos.zip")!
    /// Supply-chain pin: SHA-256 of the official v0.2.5.0 macOS zip, computed from a fresh
    /// download and byte-compared against the shipped binary. A re-uploaded asset or
    /// corrupted download is rejected before anything gets executed.
    static let releaseZipSHA256 = "e0ad05580abfeb25f8d8fb55aaf7bedf552c375b5b4d9bd3c8d59764d2cc333a"

    static var toolDir: URL { AppPaths.appSupport.appendingPathComponent("Tools/realesrgan", isDirectory: true) }
    static var binary: URL { toolDir.appendingPathComponent("realesrgan-ncnn-vulkan") }
    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: binary.path) }

    // The tool process currently running (at most one — upscales are serialized by the
    // `inFlight` gate). Tracked so app quit can terminate it instead of orphaning a
    // GPU-heavy child to launchd.
    nonisolated(unsafe) private static var currentProcess: Process?
    nonisolated(unsafe) private static var currentCompletion: DispatchGroup?
    /// The one-time upscaler download, tracked so quit cancels it instead of waiting for it.
    nonisolated(unsafe) private static var downloadSession: URLSession?
    nonisolated(unsafe) private static var shuttingDown = false
    /// One upscale end-to-end (download → exec). The canvas and gallery-detail entry points
    /// share this single child slot — without the gate two concurrent runs would clobber
    /// currentProcess (orphaning a GPU child on quit) and collide on the same output file.
    nonisolated(unsafe) private static var inFlight = false
    private static let processLock = NSLock()

    /// True for the WHOLE upscale operation — including the one-time ~50 MB upscaler download +
    /// install, not only while the child process runs. The quit/maintenance guards use this so a
    /// "Remove all data" or quit during the download phase is still caught.
    static var isBusy: Bool {
        processLock.lock(); defer { processLock.unlock() }
        return inFlight
    }

    /// Called from applicationWillTerminate: stop a running tool so it doesn't outlive the app.
    static func terminateCurrent() {
        processLock.lock()
        shuttingDown = true
        let process = currentProcess, completion = currentCompletion, download = downloadSession
        processLock.unlock()
        download?.invalidateAndCancel()
        if let process, let completion { stopAndJoin(process, completion: completion) }
    }

    /// Registers the download's session for quit; refuses once quit has begun.
    private static func beginDownload(_ session: URLSession) -> Bool {
        processLock.lock(); defer { processLock.unlock() }
        guard !shuttingDown else { return false }
        downloadSession = session
        return true
    }
    private static func endDownload(_ session: URLSession) {
        processLock.lock()
        if downloadSession === session { downloadSession = nil }
        processLock.unlock()
        session.finishTasksAndInvalidate()
    }

    /// Sync gate helpers (NSLock is unavailable from async contexts). acquireGate returns
    /// false if an upscale is already in flight.
    private static func acquireGate() -> Bool {
        processLock.lock(); defer { processLock.unlock() }
        if inFlight || shuttingDown { return false }
        inFlight = true
        return true
    }
    private static func releaseGate() {
        processLock.lock(); defer { processLock.unlock() }
        inFlight = false
    }

    /// Upscale `input` by 2 or 4; returns the written `<name>_x<scale>.png` next to the input.
    static func upscale(
        _ input: URL,
        scale: Int,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let token = UUID()
        do {
            let output = try await upscale(input, scale: scale, token: token, onStatus: onStatus)
            await activity.finish(token, result: .success(output))
            return output
        } catch {
            await activity.finish(token, result: .failure(error))
            throw error
        }
    }

    /// One run in the single slot; `token` ties its phases and its result to this call.
    private static func upscale(
        _ input: URL,
        scale: Int,
        token: UUID,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        try AppRuntime.requireExternalExecution()
        // Single global gate: refuse a second concurrent upscale (canvas vs gallery-detail).
        // The lock lives in a sync helper — NSLock can't be taken from an async context.
        let operation = try AppOperationGate.shared.beginOperation()
        defer { operation.finish() }
        // Declared before the gate's release so it runs after it: no window shows the slot
        // free while a new request would still be refused.
        defer { Task { @MainActor in activity.end(token) } }
        guard acquireGate() else { throw UpscaleError.busy }
        defer { releaseGate() }
        await activity.begin(token, input: input, scale: scale)
        func report(_ status: String) async {
            onStatus(status)
            await activity.update(token, status: status)
        }
        // Deletion/Repair require an exclusive lease. Hold this shared lease through the
        // child process and its final rename, including the download phase.
        let filesLease = try StorageFileLock.acquire(
            at: GenerationStore.Locations.application.filesLock, exclusive: false, wait: false)
        defer { filesLease.unlock() }
        _ = try StoredPath.child(input.lastPathComponent, in: input.deletingLastPathComponent())

        if !isInstalled {
            await report(L10n.tr("Downloading upscaler (~50 MB, one time)…"))
            let session = URLSession(configuration: .ephemeral)
            guard beginDownload(session) else { session.invalidateAndCancel(); throw CancellationError() }
            defer { endDownload(session) }
            let (tmpZip, _) = try await session.download(from: releaseURL)
            defer { try? FileManager.default.removeItem(at: tmpZip) }
            await report(L10n.tr("Verifying download…"))
            try verify(zip: tmpZip)
            await report(L10n.tr("Installing upscaler…"))
            try await Task.detached(priority: .userInitiated) { try install(from: tmpZip) }.value
        }
        let stem = input.deletingPathExtension().lastPathComponent
        let dir = input.deletingLastPathComponent()
        let outURL = try StoredPath.child("\(stem)_x\(scale).png", in: dir)
        await report(L10n.tr("Upscaling ×\(scale)…"))
        try await Task.detached(priority: .userInitiated) {
            // realesrgan-x4plus is a NATIVE ×4 model — passing "-s 2" produces broken tiles
            // with transparent holes. Always run the real ×4 into a UUID temp first, then
            // atomically swap it in — a kill/timeout/OOM mid-run must not truncate a
            // previously-good _x4.png (the ×2 path writes atomically through ImageSaver).
            let fm = FileManager.default
            let tmp = try StoredPath.child("\(stem)_x4_tmp_\(UUID().uuidString).png", in: dir)
            defer { try? fm.removeItem(at: tmp) }
            try run(binary, ["-i", input.path, "-o", tmp.path, "-s", "4", "-n", "realesrgan-x4plus"])
            if scale == 4 {
                if fm.fileExists(atPath: outURL.path) { _ = try fm.replaceItemAt(outURL, withItemAt: tmp) }
                else { try fm.moveItem(at: tmp, to: outURL) }
            } else {
                try downscale(tmp, to: outURL, factor: Double(scale) / 4.0)
            }
        }.value
        guard FileManager.default.fileExists(atPath: outURL.path) else { throw UpscaleError.noOutput }
        return outURL
    }

    private static func verify(zip: URL) throws {
        let data = try Data(contentsOf: zip)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == releaseZipSHA256 else {
            try? FileManager.default.removeItem(at: zip)
            throw UpscaleError.checksumMismatch
        }
    }

    /// High-quality CoreGraphics resize (used to derive ×2 from the native ×4 output).
    private static func downscale(_ src: URL, to dst: URL, factor: Double) throws {
        guard let source = CGImageSourceCreateWithURL(src as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw UpscaleError.noOutput
        }
        let w = max(1, Int(Double(img.width) * factor))
        let h = max(1, Int(Double(img.height) * factor))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw UpscaleError.noOutput
        }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { throw UpscaleError.noOutput }
        _ = try ImageSaver.savePNG(out, into: dst.deletingLastPathComponent(), name: dst.lastPathComponent)
    }

    private static func install(from zip: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: toolDir, withIntermediateDirectories: true)
        try run(URL(fileURLWithPath: "/usr/bin/unzip"), ["-oq", zip.path, "-d", toolDir.path])
        // We only ever run realesrgan-x4plus — drop the anime model variants (~13 MB).
        let modelsDir = toolDir.appendingPathComponent("models")
        if let files = try? fm.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil) {
            for f in files where !f.lastPathComponent.hasPrefix("realesrgan-x4plus.") {
                try? fm.removeItem(at: f)
            }
        }
        // Strip the quarantine flag or Gatekeeper refuses to exec the downloaded binary.
        try? run(URL(fileURLWithPath: "/usr/bin/xattr"), ["-cr", toolDir.path])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        guard isInstalled else { throw UpscaleError.installFailed }
    }

    private static func run(_ executable: URL, _ args: [String], timeout: TimeInterval = 300) throws {
        let p = Process()
        p.executableURL = executable
        p.arguments = args
        // realesrgan needs no secrets. The engine setenv's HF_TOKEN into our own process env,
        // which a spawned child inherits by default — strip the token vars from the child.
        var env = ProcessInfo.processInfo.environment
        for key in ["HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "HUGGINGFACE_TOKEN", "HF_API_TOKEN"] {
            env.removeValue(forKey: key)
        }
        p.environment = env
        p.currentDirectoryURL = toolDir   // the tool finds its models/ next to the binary
        p.standardOutput = FileHandle.nullDevice
        // The tool prints input/output paths, including generation seeds. Do not retain raw
        // diagnostics in a crash-residue temp file, the app log, or an error string in memory.
        p.standardError = FileHandle.nullDevice

        // Quit and launch share one lock: no successfully spawned child can exist
        // outside the termination slot when shutdown captures it.
        let done = DispatchGroup()
        processLock.lock()
        guard !shuttingDown else { processLock.unlock(); throw CancellationError() }
        done.enter()
        p.terminationHandler = { _ in done.leave() }
        do { try p.run() }
        catch {
            p.terminationHandler = nil
            done.leave()
            processLock.unlock()
            throw error
        }
        currentProcess = p
        currentCompletion = done
        processLock.unlock()
        defer {
            processLock.lock()
            if currentProcess === p { currentProcess = nil; currentCompletion = nil }
            processLock.unlock()
        }
        // A group supports both the worker and quit waiting for the same exit.
        if done.wait(timeout: .now() + timeout) == .timedOut {
            stopAndJoin(p, completion: done)
            throw UpscaleError.timedOut
        }
        guard p.terminationStatus == 0 else {
            throw UpscaleError.toolFailed(Int(p.terminationStatus))
        }
    }

    private static func stopAndJoin(_ process: Process, completion: DispatchGroup) {
        if completion.wait(timeout: .now()) == .success { return }
        process.terminate()
        if completion.wait(timeout: .now() + 5) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            _ = completion.wait(timeout: .now() + 5)
        }
    }

    enum UpscaleError: LocalizedError {
        case installFailed
        case checksumMismatch
        case toolFailed(Int)
        case noOutput
        case timedOut
        case busy

        var errorDescription: String? {
            switch self {
            case .busy: return L10n.tr("Another upscale is already running — wait for it to finish.")
            case .installFailed: return L10n.tr("Upscaler install failed.")
            case .checksumMismatch:
                return L10n.tr("Upscaler download didn't match the expected checksum — install aborted. Try again later.")
            case .toolFailed(let code): return L10n.tr("Upscaler exited with code \(code).")
            case .noOutput: return L10n.tr("Upscaler produced no output file.")
            case .timedOut: return L10n.tr("Upscaler didn't finish in time and was stopped.")
            }
        }
    }
}

extension UpscaleService {
    /// The single upscale slot as observable state, so every window (including one reopened
    /// while the run continues) shows which image is being upscaled, the current phase and how
    /// the last run of each image ended. Memory only; Gallery deletion and clearing forget it.
    @MainActor @Observable final class Activity {
        private(set) var input: URL?
        private(set) var scale = 0
        private(set) var status: String?
        private var results: [URL: Result<URL, any Error>] = [:]
        @ObservationIgnored private var token: UUID?
        @ObservationIgnored private var running: [UUID: URL] = [:]

        func result(for input: URL) -> Result<URL, any Error>? { results[input.standardizedFileURL] }
        func forgetResults(named fileNames: Set<String>) {
            results = results.filter { !fileNames.contains($0.key.lastPathComponent) }
        }
        func forgetAllResults() { results = [:] }

        fileprivate func begin(_ token: UUID, input: URL, scale: Int) {
            self.token = token; self.input = input; self.scale = scale; status = nil
            running[token] = input.standardizedFileURL
            results[input.standardizedFileURL] = nil
        }
        /// Only a run that held the slot leaves a result; a refused request does not replace it.
        fileprivate func finish(_ token: UUID, result: Result<URL, any Error>) {
            guard let input = running.removeValue(forKey: token) else { return }
            results[input] = result
        }
        fileprivate func update(_ token: UUID, status: String) {
            if self.token == token { self.status = status }
        }
        fileprivate func end(_ token: UUID) {
            guard self.token == token else { return }
            self.token = nil; input = nil; scale = 0; status = nil
        }
    }
    @MainActor static let activity = Activity()
}

/// What a window shows for its image: its own request counts from the click, before the
/// service reports; the shared slot decides for every other image.
enum UpscaleItemState: Equatable {
    case idle
    case working(scale: Int, status: String?)
    case unavailable

    static func of(item: URL, requestedScale: Int?, slot: (input: URL, scale: Int, status: String?)?) -> Self {
        if let slot, slot.input.standardizedFileURL == item.standardizedFileURL {
            return .working(scale: slot.scale, status: slot.status)
        }
        if let requestedScale { return .working(scale: requestedScale, status: nil) }
        return slot == nil ? .idle : .unavailable
    }
}
