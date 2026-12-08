import Foundation
import CoreGraphics
import CoreML
import Vision

/// Offline English object names for the model instruction. The user can correct
/// this suggestion; uncertain or scene-only classifications retain the generic
/// spatial description. No model download or GPU inference is involved.
enum ImageEditObjectNaming {
    /// Task cancellation also reaches Vision's synchronous active request.
    /// The worker still owns its data lease until perform has actually returned.
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var request: VNRequest?
        private var cancelled = false
        func install(_ request: VNRequest) throws {
            try lock.withLock {
                guard !cancelled else { throw CancellationError() }
                self.request = request
            }
        }
        func clear(_ request: VNRequest) {
            lock.withLock { if self.request === request { self.request = nil } }
        }
        func cancel() {
            let active = lock.withLock { cancelled = true; return request }
            active?.cancel()
        }
    }
    // TaskLocal is used directly instead of the @TaskLocal macro: nested
    // compilers run inside Xcode's plugin sandbox, where a second macro-plugin
    // sandbox is unavailable.
    static let cancellationContext = TaskLocal<Cancellation?>(wrappedValue: nil)
    static var cancellation: Cancellation? { cancellationContext.get() }

    struct Result: Sendable {
        let name: String
    }

    struct Classification: Sendable {
        let identifier: String
        let confidence: Float
    }

    /// Run off the main actor. The caller must discard results if the source or
    /// selection changes while Vision is working.
    static func identify(image: CGImage, selection: ImageEditMask) throws -> Result? {
        try Task.checkCancellation()
        guard let bounds = try selectionBounds(image: image, selection: selection) else { return nil }
        // A little context retains recognisable contours clipped by a brush,
        // without classifying the entire room around the selected subject.
        let padding = max(8, min(64, Int(Double(max(bounds[2], bounds[3])) * 0.10)))
        let rect = CGRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3])
        let context = rect.insetBy(dx: CGFloat(-padding), dy: CGFloat(-padding))
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let crop = image.cropping(to: context) else { throw ImageEditError.format }
        if let result = choose(try classify(crop), minimumConfidence: 0.75) { return result }

        // Some small subjects need their surroundings to be recognisable, but
        // an ordinary wider crop names the surrounding plate/cushion instead.
        // Keep the selected RGB intact and dim only the context. Agreement on
        // two neutral backgrounds avoids accepting one background artefact.
        try Task.checkCancellation()
        let source = try ImageEditRaster(image)
        let dark = try focusedCrop(source: source, selection: selection, bounds: bounds, background: 0)
        let neutral = try focusedCrop(source: source, selection: selection, bounds: bounds, background: 128)
        return consensus(try classify(dark), try classify(neutral))
    }

    static func selectionBounds(image: CGImage, selection: ImageEditMask) throws -> [Int]? {
        let (count, overflow) = selection.width.multipliedReportingOverflow(by: selection.height)
        guard !overflow, selection.width == image.width, selection.height == image.height,
              selection.width > 0, selection.height > 0, selection.values.count == count else {
            throw ImageEditError.invalidMask
        }
        var left = selection.width, top = selection.height, right = -1, bottom = -1
        for p in selection.values.indices where selection.values[p] >= 26 {
            left = min(left, p % selection.width); right = max(right, p % selection.width)
            top = min(top, p / selection.width); bottom = max(bottom, p / selection.width)
        }
        // A few paint pixels do not describe an object reliably.
        guard right - left >= 7, bottom - top >= 7 else { return nil }
        return [left, top, right - left + 1, bottom - top + 1]
    }

    /// A crop can retain its parent's stride and a shortened final row. Vision
    /// must always receive complete, tightly backed sRGB pixels.
    static func classificationImage(_ image: CGImage) throws -> CGImage {
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let materialized = context.makeImage() else { throw ImageEditError.format }
        return materialized
    }

    private static func classify(_ source: CGImage) throws -> [Classification] {
        try Task.checkCancellation()
        let image = try classificationImage(source)
        let request = VNClassifyImageRequest()
        let cancellation = cancellation
        try cancellation?.install(request)
        defer { cancellation?.clear(request) }
        request.revision = VNClassifyImageRequestRevision2
        // Explicitly pin every supported stage, including preprocessing, to
        // CPU. If Vision offers no CPU path, fail safely to the generic name.
        let devices = try request.supportedComputeStageDevices
        guard !devices.isEmpty else { throw ImageEditError.format }
        for (stage, supported) in devices {
            guard let cpu = supported.first(where: { device in
                if case .cpu = device { return true }
                return false
            }) else { throw ImageEditError.format }
            request.setComputeDevice(cpu, for: stage)
        }
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        try Task.checkCancellation()
        return (request.results ?? []).map { Classification(identifier: $0.identifier, confidence: $0.confidence) }
    }

    /// Scene/material/taxonomy labels describe many unrelated objects at once;
    /// they are unsafe nouns for "Remove the …" even at high confidence.
    private static let broadLabels: Set<String> = [
        "animal", "mammal", "feline", "canine", "vertebrate", "invertebrate",
        "machine", "vehicle", "watercraft", "conveyance", "structure", "portal",
        "material", "textile", "raw_glass", "wood_processed", "metal", "plastic",
        "food", "dessert", "baked_goods", "seafood", "shellfish", "seasonings",
        "tableware", "utensil", "container", "tool", "clothing", "footwear",
        "art", "illustrations", "document", "screenshot", "printed_page",
        "outdoor", "indoor", "interior_room", "land", "landscape", "scenery",
        "sky", "night_sky", "water_body", "liquid", "recreation", "sport",
        "celebration", "people", "adult", "child", "foliage"
    ]

    static func choose(_ classifications: [Classification], minimumConfidence: Float = 0.75) -> Result? {
        let candidates = classifications.filter {
            $0.confidence.isFinite && $0.confidence >= 0 && $0.confidence <= 1
                && !broadLabels.contains($0.identifier)
                && !$0.identifier.isEmpty && $0.identifier.count <= 80
                && $0.identifier.unicodeScalars.allSatisfy { CharacterSet.lowercaseLetters.contains($0) || $0 == "_" }
        }.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            if lhs.identifier.count != rhs.identifier.count { return lhs.identifier.count < rhs.identifier.count }
            return lhs.identifier < rhs.identifier
        }
        guard let best = candidates.first, best.confidence >= minimumConfidence else { return nil }
        if let competing = candidates.dropFirst().first(where: { !sameFamily(best.identifier, $0.identifier) }),
           best.confidence - competing.confidence < 0.12 { return nil }
        return Result(name: best.identifier.replacingOccurrences(of: "_", with: " "))
    }

    /// Vision reports both parent and child classifications. They must not
    /// count as competing objects (e.g. "adult_cat"/"cat"). These taxonomy
    /// relations only merge labels actually returned by Vision; they never
    /// produce a name or raise its confidence.
    private static func sameFamily(_ a: String, _ b: String) -> Bool {
        if a == b || a.hasSuffix("_" + b) || b.hasSuffix("_" + a) { return true }
        let relations: [String: Set<String>] = [
            "boat": ["rowboat", "canoe", "kayak", "sailboat", "motorboat"],
            "egg": ["yolk"], "cat": ["kitten"], "dog": ["puppy"],
            "bird": ["chick"], "flower": ["blossom"], "tree": ["bonsai"]
        ]
        return relations[a]?.contains(b) == true || relations[b]?.contains(a) == true
    }

    static func consensus(_ first: [Classification], _ second: [Classification]) -> Result? {
        guard let a = choose(first, minimumConfidence: 0.60),
              let b = choose(second, minimumConfidence: 0.60), a.name == b.name else { return nil }
        return a
    }

    /// Preserve source coordinates and colour space. Brush opacity is edit
    /// strength, not object transparency; using it as opacity would draw dark
    /// stripes through the subject and change what Vision recognises.
    static func focusedCrop(source: ImageEditRaster, selection: ImageEditMask,
                            bounds: [Int], background: UInt8) throws -> CGImage {
        let side = max(8, Int(Double(max(bounds[2], bounds[3])) * 2.5))
        let size = min(1024, side)
        let originX = bounds[0] - (side - bounds[2]) / 2
        let originY = bounds[1] - (side - bounds[3]) / 2
        var bytes = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size { for x in 0..<size {
            let sx = originX + x * side / size, sy = originY + y * side / size
            let q = (y * size + x) * 4
            guard sx >= 0, sy >= 0, sx < source.width, sy < source.height else {
                for c in 0..<3 { bytes[q + c] = background }
                continue
            }
            let p = sy * source.width + sx
            let strength = selection.values[p] >= 26 ? 1.0 : 0.2
            let alpha = strength * Double(source.pixels[p * 4 + 3]) / 255
            for c in 0..<3 {
                bytes[q + c] = UInt8((Double(source.pixels[p * 4 + c]) * alpha
                    + Double(background) * (1 - alpha)).rounded())
            }
        }}
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: size * 4, space: source.colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw ImageEditError.format
        }
        return image
    }
}
