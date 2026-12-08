import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics

/// Pauses one fixture decode to verify actor progress and maintenance admission.
final class PreviewDecodeProbe: @unchecked Sendable {
    static let shared = PreviewDecodeProbe()
    private let lock = NSLock()
    private var armed = false
    private var entered = false
    private let resume = DispatchSemaphore(value: 0)
    func arm() { lock.lock(); armed = true; entered = false; lock.unlock() }
    var started: Bool { lock.lock(); defer { lock.unlock() }; return entered }
    func checkpoint() throws {
        precondition(!Thread.isMainThread, "Imported image decoding must run off the main thread")
        lock.lock(); let pause = armed; armed = false; if pause { entered = true }; lock.unlock()
        if pause, resume.wait(timeout: .now() + 5) != .success { throw CocoaError(.fileReadUnknown) }
    }
    func release() { resume.signal() }
}

extension UXChecks {
    @MainActor static func checkCustomPreview(root: URL) async throws {
        let directory = root.appendingPathComponent("synthetic-custom-preview")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appendingPathComponent("index.json"), previews = directory.appendingPathComponent("previews")
        let fault = WriteFault()
        let store = CustomRecipeStore(fileURL: index, previews: previews, checkpoint: { phase in
            if phase == "before-index-write" { try fault.check() }
        })
        let recipe = SceneRecipe(id: "custom.rcp.synthetic-preview", studio: "synthetic", title: "Synthetic preview",
            subjectExample: "Synthetic adult portrait", chipIDs: [], note: "Synthetic fixture", badge: .green, featured: false)
        let context = CGContext(data: nil, width: 2048, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2048, height: 1024))
        let input = directory.appendingPathComponent("synthetic-oriented.jpg")
        let destination = CGImageDestinationCreateWithURL(input as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "synthetic preview fixture written")
        PreviewDecodeProbe.shared.arm()
        let save = store.save(recipe, previewFrom: input)
        try check(store.hasPendingSave, "quit guard sees preview save before task dispatch")
        for _ in 0..<500 where !PreviewDecodeProbe.shared.started { try await Task.sleep(for: .milliseconds(2)) }
        try check(PreviewDecodeProbe.shared.started, "main actor progresses while preview decode waits off-thread")
        do {
            let unexpected = try AppOperationGate.shared.beginMaintenance(); unexpected.finish()
            throw NSError(domain: "Maintenance admitted during preview save", code: 1)
        } catch AppOperationGate.AdmissionError.busy { }
        PreviewDecodeProbe.shared.release()
        let saved = await save.value
        try check(saved && store.items.count == 1 && !store.hasPendingSave, "preview and card commit together after background decode")
        let preview = previews.appendingPathComponent(recipe.id + ".jpg")
        let storedBytes = try Data(contentsOf: preview), storedIndex = try Data(contentsOf: index)
        let decoded = CGImageSourceCreateWithData(storedBytes as CFData, nil)!
        let image = CGImageSourceCreateImageAtIndex(decoded, 0, nil)!
        try check(image.width == 160 && image.height == 320, "preview is bounded and applies source orientation")
        let start = Date()
        _ = try await CustomRecipeStore.previewData(from: input)
        print("MEASURE ordinary 2048x1024 preview decode seconds: \(Date().timeIntervalSince(start))")

        let wrong = directory.appendingPathComponent("synthetic-wrong.txt")
        try Data(contentsOf: input).write(to: wrong)
        let empty = directory.appendingPathComponent("synthetic-empty.png"); try Data().write(to: empty)
        let truncated = directory.appendingPathComponent("synthetic-truncated.jpg")
        try Data(contentsOf: input).prefix(16).write(to: truncated)
        for invalid in [wrong, empty, truncated, directory.appendingPathComponent("missing/image.png")] {
            let accepted = await store.save(recipe, previewFrom: invalid).value
            try check(!accepted && store.lastErrorMessage != nil && store.items.count == 1,
                "ordinary invalid preview reports error without replacing card")
            try check(try Data(contentsOf: preview) == storedBytes && Data(contentsOf: index) == storedIndex,
                "invalid preview preserves stored bytes")
        }
        PreviewDecodeProbe.shared.arm()
        let cancelled = store.save(recipe, previewFrom: input)
        for _ in 0..<500 where !PreviewDecodeProbe.shared.started { try await Task.sleep(for: .milliseconds(2)) }
        try check(PreviewDecodeProbe.shared.started, "cancellation reached background decode")
        cancelled.cancel(); PreviewDecodeProbe.shared.release()
        let accepted = await cancelled.value
        try check(!accepted && store.lastErrorMessage != nil, "cancelled import cannot commit")
        try check(try Data(contentsOf: preview) == storedBytes && Data(contentsOf: index) == storedIndex,
            "cancelled preview preserves index and image")
        fault.set(true)
        let refused = await store.save(recipe, previewFrom: input).value
        fault.set(false)
        try check(!refused && store.lastErrorMessage != nil, "preview write refusal reports error")
        try check(try Data(contentsOf: preview) == storedBytes && Data(contentsOf: index) == storedIndex,
            "preview write refusal rolls back atomically")
        let maintenance = try AppOperationGate.shared.beginMaintenance(); maintenance.finish()
        try check(store.save(recipe, removePreview: true) && !FileManager.default.fileExists(atPath: preview.path),
            "preview removal retains synchronous atomic card edit")
    }
}
