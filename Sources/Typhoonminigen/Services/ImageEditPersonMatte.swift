import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import Vision

/// Local, accurate person opacity. Vision does not segment hair or clothing:
/// this is only an outline constraint on a user-selected part of a person.
/// The session owns the result and drops it with its source; no global cache.
enum ImageEditPersonMatte {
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
        func clear() { lock.withLock { request = nil } }
        func cancel() {
            let active = lock.withLock { cancelled = true; return request }
            active?.cancel()
        }
    }
    static let cancellationContext = TaskLocal<Cancellation?>(wrappedValue: nil)

    /// The CPU path also keeps selection work from competing with generation.
    static func generate(source: ImageEditRaster) throws -> ImageEditMask? {
        try Task.checkCancellation()
        guard min(source.width, source.height) >= 128 else { return nil }
        let request = VNGeneratePersonSegmentationRequest()
        request.revision = VNGeneratePersonSegmentationRequestRevision1
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let cancellation = cancellationContext.get()
        try cancellation?.install(request)
        defer { cancellation?.clear() }
        let stages = try request.supportedComputeStageDevices
        guard !stages.isEmpty else { return nil }
        for (stage, devices) in stages {
            guard let cpu = devices.first(where: { if case .cpu = $0 { true } else { false } }) else { return nil }
            request.setComputeDevice(cpu, for: stage)
        }
        // A fresh raster supplies complete, tightly backed image rows.
        try VNImageRequestHandler(cgImage: source.image(), orientation: .up).perform([request])
        try Task.checkCancellation()
        guard let buffer = request.results?.first?.pixelBuffer,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0, row >= w else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var result = ImageEditMask(width: source.width, height: source.height)
        for y in 0..<source.height {
            if y.isMultiple(of: 64) { try Task.checkCancellation() }
            let yy = max(0, min(Double(h - 1), (Double(y) + 0.5) * Double(h) / Double(source.height) - 0.5))
            let y0 = Int(yy), y1 = min(h - 1, y0 + 1), fy = yy - Double(y0)
            for x in 0..<source.width {
                let xx = max(0, min(Double(w - 1), (Double(x) + 0.5) * Double(w) / Double(source.width) - 0.5))
                let x0 = Int(xx), x1 = min(w - 1, x0 + 1), fx = xx - Double(x0)
                let top = Double(bytes[y0 * row + x0]) * (1 - fx) + Double(bytes[y0 * row + x1]) * fx
                let bottom = Double(bytes[y1 * row + x0]) * (1 - fx) + Double(bytes[y1 * row + x1]) * fx
                result.values[y * source.width + x] = UInt8((top * (1 - fy) + bottom * fy).rounded())
            }
        }
        return result.values.contains(where: { $0 >= 128 }) ? result : nil
    }
}

extension ImageEditMask {
    /// Only a selection predominantly on a person can adopt their silhouette.
    /// An unrelated object beside a person must retain its existing support.
    func overlapsPerson(_ person: Self) -> Bool {
        guard person.width == width, person.height == height, person.values.count == values.count else { return false }
        var selected = 0, inside = 0
        for p in values.indices where values[p] >= 128 {
            selected += 1
            if person.values[p] >= 192 { inside += 1 }
        }
        return selected >= 16 && inside * 10 >= selected * 7
    }

    func personRefinedSupport(source: ImageEditRaster, protection: Self, support: Self,
                              person: Self, hair: Bool) throws -> Self {
        guard width == source.width, height == source.height, values.count == width * height,
              protection.width == width, protection.height == height, protection.values.count == values.count,
              support.width == width, support.height == height, support.values.count == values.count,
              person.width == width, person.height == height, person.values.count == values.count else {
            throw ImageEditError.invalidMask
        }
        guard overlapsPerson(person) else { return support }
        var result = support
        if !hair {
            // Replacement coverage becomes fully opaque early in the matte;
            // literal subject opacity would mix the old garment into its edge.
            for p in values.indices {
                if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let t = min(1, Double(person.values[p]) / 64)
                // An outline hint cannot revoke the user's explicit selection;
                // segmentation can miss small garment corners and fine cloth.
                let coverage = values[p] > 0 ? 1 : t * t * (3 - 2 * t)
                result.values[p] = UInt8((Double(support.values[p]) * coverage).rounded())
                if protection.values[p] > 0 || source.pixels[p * 4 + 3] == 0 { result.values[p] = 0 }
            }
            return result
        }
        // A person outline cannot expand hair selection or raise strand alpha.
        for p in values.indices {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if protection.values[p] > 0 || source.pixels[p * 4 + 3] == 0 { result.values[p] = 0 }
        }
        return result
    }
}
