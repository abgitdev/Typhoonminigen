import Foundation
import CoreGraphics
import CoreVideo
import Vision

/// Foreground selection remains a proposal: Vision cannot separate every pair
/// of touching subjects. Other detected instances are excluded automatically.
enum ImageObjectSelection {
    struct Proposal: Sendable {
        let mask: ImageEditMask
        let automaticProtection: ImageEditMask
        /// Indicates discarded components of the clicked instance, not proof
        /// that Vision has identified the user's intended semantic object.
        let ambiguous: Bool
    }

    static func proposal(image: CGImage, point: CGPoint, wholeObject: Bool = false,
                         modelDirectory: URL? = nil) throws -> Proposal? {
        try validate(point)
        let instance: Proposal?
        do { instance = try wholeProposal(image: image, point: point) }
        catch is CancellationError { throw CancellationError() }
        catch { instance = nil }
        return try resolvedProposal(image: image, point: point, wholeObject: wholeObject, instance: instance) {
            guard let modelDirectory, ImagePromptedSegmentation.shared.isReady(directory: modelDirectory) else { return nil }
            return try ImagePromptedSegmentation.shared.mask(image: image, point: point,
                directory: modelDirectory, wholeObject: wholeObject)
        }
    }

    /// Resolve native and optional learned proposals in one place. Keeping the
    /// model call lazy also lets whole-object fallback work without model setup.
    static func resolvedProposal(image: CGImage, point: CGPoint, wholeObject: Bool,
                                 instance: Proposal?, learnedMask: () throws -> ImageEditMask?) throws -> Proposal? {
        try validate(point)
        // Whole means the complete clicked foreground component. A learned
        // door, vessel or garment must never replace this with a smaller part.
        // Preserve Vision's native contour exactly, including its soft fringe;
        // refining it again can shrink an otherwise usable whole-object mask.
        if wholeObject, let instance { return instance }
        do {
            if var mask = try learnedMask() {
                let protection = instance?.automaticProtection ?? ImageEditMask(width: image.width, height: image.height)
                let raster = try ImageEditRaster(image)
                for p in mask.values.indices where protection.values[p] > 0 || raster.pixels[p * 4 + 3] == 0 {
                    mask.values[p] = 0
                }
                if !mask.isEmpty {
                    mask = try mask.edgeAwareRecolorMask(source: raster, protection: protection, radius: 2)
                    return Proposal(mask: mask, automaticProtection: protection, ambiguous: instance?.ambiguous ?? false)
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            // Missing/offline/incompatible optional weights must never take
            // away the built-in selection tools. No download is initiated.
        }
        return try localProposal(image: image, point: point, instance: instance) ?? instance
    }

    private static func wholeProposal(image: CGImage, point: CGPoint) throws -> Proposal? {
        try validate(point)
        if let result = try foreground(image: image, point: point) { return result }
        // A small foreground object can disappear in full-frame detection.
        // Local retries must contain its complete contour before acceptance.
        for fraction in [0.4, 0.25] {
            let side = max(128, Int(Double(min(image.width, image.height)) * fraction))
            let w = min(image.width, side), h = min(image.height, side)
            let x = max(0, min(image.width - w, Int(point.x * Double(image.width)) - w / 2))
            let y = max(0, min(image.height - h, Int(point.y * Double(image.height)) - h / 2))
            guard let croppedView = image.cropping(to: CGRect(x: x, y: y, width: w, height: h)),
                  let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
            // A CGImage crop can retain a parent stride with a shorter final
            // row. Materialise its pixels before Core Image/Vision reads it.
            context.draw(croppedView, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let cropped = context.makeImage() else { continue }
            let local = CGPoint(x: (point.x * Double(image.width) - Double(x)) / Double(w),
                                y: (point.y * Double(image.height) - Double(y)) / Double(h))
            guard let result = try foreground(image: cropped, point: local) else { continue }
            let selected = result.mask
            let touchesBorder = (0..<w).contains { selected.values[$0] >= 26 || selected.values[(h - 1) * w + $0] >= 26 }
                || (0..<h).contains { selected.values[$0 * w] >= 26 || selected.values[$0 * w + w - 1] >= 26 }
            guard !touchesBorder else { continue }
            var mask = ImageEditMask(width: image.width, height: image.height)
            var protection = mask
            for row in 0..<h {
                let start = (y + row) * image.width + x
                mask.values.replaceSubrange(start..<(start + w), with: selected.values[(row * w)..<((row + 1) * w)])
                protection.values.replaceSubrange(start..<(start + w),
                    with: result.automaticProtection.values[(row * w)..<((row + 1) * w)])
            }
            return Proposal(mask: mask, automaticProtection: protection, ambiguous: result.ambiguous)
        }
        return nil
    }

    private static func validate(_ point: CGPoint) throws {
        guard point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else { throw ImageEditError.invalidMask }
    }

    /// Isolate the clicked high-confidence component without any area cutoff.
    /// Soft coverage is assigned to its nearest connected confidence core;
    /// disconnected islands never enlarge the selected object's working area.
    static func componentProposal(mask: ImageEditMask, otherInstances: ImageEditMask,
                                  point: CGPoint) throws -> Proposal? {
        try validate(point)
        let (count, overflow) = mask.width.multipliedReportingOverflow(by: mask.height)
        guard !overflow, mask.width > 0, mask.height > 0, count <= Int(Int32.max),
              mask.values.count == count, otherInstances.width == mask.width,
              otherInstances.height == mask.height, otherInstances.values.count == count else {
            throw ImageEditError.invalidMask
        }
        let x = min(mask.width - 1, Int(point.x * Double(mask.width)))
        let y = min(mask.height - 1, Int(point.y * Double(mask.height)))
        let clicked = y * mask.width + x
        guard mask.values[clicked] >= 128 else { return nil }
        var ownership = [UInt8](repeating: 0, count: count)
        var queue = [Int32](); queue.reserveCapacity(min(count, 262_144))
        ownership[clicked] = 1; queue.append(Int32(clicked))
        var cursor = 0
        while cursor < queue.count {
            let p = Int(queue[cursor]); cursor += 1
            let px = p % mask.width, py = p / mask.width
            for ny in max(0, py - 1)...min(mask.height - 1, py + 1) {
                for nx in max(0, px - 1)...min(mask.width - 1, px + 1) {
                    let q = ny * mask.width + nx
                    if ownership[q] == 0, mask.values[q] >= 128 {
                        ownership[q] = 1; queue.append(Int32(q))
                    }
                }
            }
        }
        // All remaining confident cores compete for their own soft fringe.
        // This prevents a weak bridge from joining two otherwise separate
        // subjects that Vision happened to label as a single instance.
        queue.removeAll(keepingCapacity: true)
        for p in mask.values.indices where mask.values[p] >= 128 {
            if ownership[p] == 0 { ownership[p] = 2 }
            queue.append(Int32(p))
        }
        cursor = 0
        while cursor < queue.count {
            let p = Int(queue[cursor]); cursor += 1
            let px = p % mask.width, py = p / mask.width
            for ny in max(0, py - 1)...min(mask.height - 1, py + 1) {
                for nx in max(0, px - 1)...min(mask.width - 1, px + 1) {
                    let q = ny * mask.width + nx
                    if ownership[q] == 0, mask.values[q] > 0 {
                        ownership[q] = ownership[p]; queue.append(Int32(q))
                    }
                }
            }
        }
        var selected = ImageEditMask(width: mask.width, height: mask.height)
        var protection = otherInstances
        var discarded = false
        for p in mask.values.indices where mask.values[p] > 0 {
            if ownership[p] == 1 { selected.values[p] = mask.values[p] }
            else {
                discarded = true
                protection.values[p] = max(protection.values[p], mask.values[p])
            }
        }
        return Proposal(mask: selected, automaticProtection: protection, ambiguous: discarded)
    }

    private static func foreground(image: CGImage, point: CGPoint) throws -> Proposal? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        guard let observation = request.results?.first else { return nil }
        let instances = observation.instanceMask
        CVPixelBufferLockBaseAddress(instances, .readOnly)
        let label: UInt8
        if CVPixelBufferGetPixelFormatType(instances) == kCVPixelFormatType_OneComponent8,
           let address = CVPixelBufferGetBaseAddress(instances) {
            let x = min(CVPixelBufferGetWidth(instances) - 1, Int(point.x * Double(CVPixelBufferGetWidth(instances))))
            let y = min(CVPixelBufferGetHeight(instances) - 1, Int(point.y * Double(CVPixelBufferGetHeight(instances))))
            label = address.assumingMemoryBound(to: UInt8.self)[y * CVPixelBufferGetBytesPerRow(instances) + x]
        } else { label = 0 }
        CVPixelBufferUnlockBaseAddress(instances, .readOnly)
        guard label != 0, observation.allInstances.contains(Int(label)) else { return nil }
        let buffer = try observation.generateScaledMaskForImage(forInstances: IndexSet(integer: Int(label)), from: handler)
        let selected = try readMask(buffer, width: image.width, height: image.height)
        let neighbours = observation.allInstances.subtracting(IndexSet(integer: Int(label)))
        var otherInstances = ImageEditMask(width: image.width, height: image.height)
        if !neighbours.isEmpty {
            let others = try observation.generateScaledMaskForImage(forInstances: neighbours, from: handler)
            otherInstances = try readMask(others, width: image.width, height: image.height)
        }
        return try componentProposal(mask: selected, otherInstances: otherInstances, point: point)
    }

    private static func readMask(_ buffer: CVPixelBuffer, width: Int, height: Int) throws -> ImageEditMask {
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else {
            throw ImageEditError.invalidMask
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { throw ImageEditError.invalidMask }
        let format = CVPixelBufferGetPixelFormatType(buffer), stride = CVPixelBufferGetBytesPerRow(buffer)
        guard format == kCVPixelFormatType_OneComponent32Float || format == kCVPixelFormatType_OneComponent8 else {
            throw ImageEditError.invalidMask
        }
        var mask = ImageEditMask(width: width, height: height)
        for y in 0..<height { for x in 0..<width {
            let coverage = format == kCVPixelFormatType_OneComponent32Float
                ? Double(address.advanced(by: y * stride).assumingMemoryBound(to: Float.self)[x])
                : Double(address.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)[x]) / 255
            mask.values[y * width + x] = coverage.isFinite && coverage > 0.01
                ? UInt8((min(1, coverage) * 255).rounded()) : 0
        }}
        return mask
    }
}

extension ImageObjectSelection {
    /// Colour/edge evidence supplies a local surface proposal when Vision only
    /// sees a larger subject (or no foreground subject). It never claims semantic
    /// hair/clothing recognition. Whole-object selection remains available.
    static func localProposal(image: CGImage, point: CGPoint, instance: Proposal?) throws -> Proposal? {
        let scale = min(1, 512.0 / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded()))
        let h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let analysis = context.makeImage() else { throw ImageEditError.format }
        let raster = try ImageEditRaster(analysis)
        var domain = ImageEditMask(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let p = min(image.height - 1, Int((Double(y) + 0.5) / Double(h) * Double(image.height))) * image.width
                + min(image.width - 1, Int((Double(x) + 0.5) / Double(w) * Double(image.width)))
            domain.values[y * w + x] = (instance?.automaticProtection.values[p] ?? 0) >= 128 ? 0
                : instance?.mask.values[p] ?? 255
        } }
        guard let small = try localRegion(source: raster, domain: domain, point: point) else { return nil }
        let area = small.values.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        let domainArea = domain.values.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        // Keep native Vision detail if the click's surface already accounts for
        // most of the subject; no useful internal split was found.
        if let instance, area * 100 >= domainArea * 65
            || (domainArea * 5 < w * h && area * 100 >= domainArea * 40) { return instance }
        var selected = ImageEditMask(width: image.width, height: image.height)
        let protection = instance?.automaticProtection ?? selected
        for y in 0..<image.height { for x in 0..<image.width {
            let q = min(h - 1, y * h / image.height) * w + min(w - 1, x * w / image.width)
            let p = y * image.width + x
            selected.values[p] = min(small.values[q], instance?.mask.values[p] ?? 255)
        } }
        let native = try ImageEditRaster(image)
        selected = try selected.edgeAwareRecolorMask(source: native, protection: protection, radius: 2)
        for p in selected.values.indices {
            if let instance { selected.values[p] = min(selected.values[p], instance.mask.values[p]) }
            if protection.values[p] > 0 || native.pixels[p * 4 + 3] == 0 { selected.values[p] = 0 }
        }
        return Proposal(mask: selected, automaticProtection: protection, ambiguous: instance?.ambiguous ?? false)
    }

    /// A fixed seed-colour anchor prevents gradual colour ramps from leaking
    /// into neighbouring surfaces; neighbour gradients stop abrupt boundaries.
    /// The grid is bounded by the caller, giving linear memory and work.
    static func localRegion(source: ImageEditRaster, domain: ImageEditMask, point: CGPoint,
                            seedTolerance: Float = 15, neighbourTolerance: Float = 9,
                            lightnessWeight: Float = 0.36) throws -> ImageEditMask? {
        let w = source.width, h = source.height, n = w * h
        guard domain.width == w, domain.height == h, domain.values.count == n,
              source.pixels.count == n * 4, point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else { throw ImageEditError.invalidMask }
        let sx = min(w - 1, Int(point.x * Double(w))), sy = min(h - 1, Int(point.y * Double(h)))
        let seed = sy * w + sx
        guard domain.values[seed] >= 26, source.pixels[seed * 4 + 3] > 0 else { return nil }
        var lab = [SIMD3<Float>](repeating: .zero, count: n)
        let profile = try ImageEditLabProfile(source.colorSpace)
        for y in 0..<h {
            if y % 32 == 0 { try Task.checkCancellation() }
            for x in 0..<w {
                // A small triangular kernel averages knit/JPEG noise while
                // retaining thin objects and edges at the analysis resolution.
                var rgb = SIMD3<Double>.zero, weight = 0.0
                for dy in -1...1 { for dx in -1...1 {
                    let xx = min(w - 1, max(0, x + dx)), yy = min(h - 1, max(0, y + dy))
                    let i = (yy * w + xx) * 4
                    let a = Double(source.pixels[i + 3]) / 255
                    let t = Double((dx == 0 ? 2 : 1) * (dy == 0 ? 2 : 1)) * a
                    rgb += SIMD3(Double(source.pixels[i]), Double(source.pixels[i + 1]), Double(source.pixels[i + 2])) * t
                    weight += t
                } }
                rgb /= max(1, weight) * 255
                let value: (Double, Double, Double)
                if let p3 = profile.knownP3 { value = ImageEditLabProfile.lab(red: rgb.x, green: rgb.y, blue: rgb.z, p3: p3) }
                else {
                    guard let color = CGColor(colorSpace: source.colorSpace, components: [rgb.x, rgb.y, rgb.z, 1]),
                          let converted = color.converted(to: profile.labSpace, intent: .relativeColorimetric, options: nil),
                          let c = converted.components, c.count >= 3 else { throw ImageEditError.format }
                    value = (Double(c[0]), Double(c[1]), Double(c[2]))
                }
                lab[y * w + x] = SIMD3(Float(value.0), Float(value.1), Float(value.2))
            }
        }
        func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
            let d = a - b
            return lightnessWeight * d.x * d.x + d.y * d.y + d.z * d.z
        }
        var selected = ImageEditMask(width: w, height: h)
        var queue = [Int32](); queue.reserveCapacity(n / 4)
        selected.values[seed] = 255; queue.append(Int32(seed))
        var cursor = 0
        while cursor < queue.count {
            if cursor % 8192 == 0 { try Task.checkCancellation() }
            let p = Int(queue[cursor]); cursor += 1
            let x = p % w, y = p / w
            for yy in max(0, y - 1)...min(h - 1, y + 1) {
                for xx in max(0, x - 1)...min(w - 1, x + 1) {
                    let q = yy * w + xx
                    if selected.values[q] == 0, domain.values[q] >= 26, source.pixels[q * 4 + 3] > 0,
                       distance(lab[q], lab[seed]) <= seedTolerance * seedTolerance,
                       distance(lab[q], lab[p]) <= neighbourTolerance * neighbourTolerance {
                        selected.values[q] = 255; queue.append(Int32(q))
                    }
                }
            }
        }
        return selected
    }
}
