import CoreGraphics
import Foundation

enum ImageEditAddition {
    static func instruction(_ request: String, mask: ImageEditMask, crop: ImageEditCrop) -> String {
        var left = mask.width, right = -1, top = mask.height, bottom = -1
        for i in mask.values.indices where mask.values[i] > 0 {
            left = min(left, i % mask.width); right = max(right, i % mask.width)
            top = min(top, i / mask.width); bottom = max(bottom, i / mask.width)
        }
        guard right >= left, bottom >= top else { return request }
        let x = Double(left + right + 1 - crop.x * 2) / Double(crop.width * 2)
        let y = Double(top + bottom + 1 - crop.y * 2) / Double(crop.height * 2)
        let horizontal = x < 0.35 ? "left" : x > 0.65 ? "right" : "centre"
        let vertical = y < 0.35 ? "upper" : y > 0.65 ? "lower" : "middle"
        // Apply portrait guidance only to positively requested new people,
        // before location/preservation context or explicit human negation.
        let words = request.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let context = Set(["beside", "near", "behind", "against", "around", "above", "below", "under", "underneath",
            "next", "on", "in", "at", "to", "for", "between", "with", "without", "keep", "preserve"])
        let action = Array(words.prefix { !context.contains($0) })
        let humans = Set(["person", "people", "human", "humans", "man", "men", "woman", "women",
            "boy", "boys", "girl", "girls", "child", "children", "adult", "adults", "family", "couple"])
        let negations = Set(["no", "not", "never", "without", "exclude", "excluding", "avoid"])
        let addsPeople = action.enumerated().contains { pair in
            humans.contains(pair.element) && !action.prefix(pair.offset).suffix(3).contains { negations.contains($0) }
        }
        let peopleFraming = addsPeople
            ? " People beside an existing person must have comparable head size and the same portrait framing." : ""
        return "Add a new, additional subject in the \(vertical) \(horizontal) area of this image: " + request
            + ". The new subject must be separate from any existing subject. Keep existing objects unchanged."
            + " Match the existing camera framing, perspective, subject scale and soft lighting." + peopleFraming
            + " Continue the background naturally around the new subject with integrated contact shadows. Do not render a miniature, pasted cut-out, outline, frame or border."
    }
}

extension ImageEditMask {
    /// Bounded clearance includes the usual contact shadow / VAE receptive-field
    /// edge. The complete support is shown before preview; Protect and manual
    /// subtraction still remove pixels from it. Distant shadows need painting.
    var removalClearance: Int {
        guard let bounds = pixelBounds else { return 0 }
        return min(64, max(8, Int(ceil(Double(max(bounds[2], bounds[3])) * 0.06))))
    }

    /// Removal needs a fully editable object and a blending margin in its
    /// surroundings. Feathering inside the original silhouette keeps a ghost
    /// of that very object. This region is shown before the user starts a preview.
    func removalRegion(softness: Int, protection: Self) -> Self {
        guard protection.width == width, protection.height == height,
              protection.values.count == values.count else { return self }
        var region = self
        var selected = false
        for i in region.values.indices where region.values[i] > 0 {
            region.values[i] = 255
            selected = true
        }
        guard selected else { return region }
        // Preserve full denoise across the silhouette, its contact shadow and
        // the feather band. A large subject needs more than a fixed 16-pixel rim.
        let contourSoftness = min(32, max(0, softness))
        var remaining = min(64, max(removalClearance, contourSoftness + 8))
        while remaining > 0 {
            let amount = min(32, remaining)
            region = region.expanded(by: amount)
            for i in region.values.indices where region.values[i] > 0 { region.values[i] = 255 }
            remaining -= amount
        }
        for i in region.values.indices {
            region.values[i] = protection.values[i] > 0 ? 0 : (region.values[i] > 0 ? 255 : 0)
        }
        return region
    }

    /// Max-pool edit permission onto the model's packed /16 grid BEFORE its
    /// centre-sampling mask processor. Small / disjoint selections must not
    /// disappear after a large source crop is downsampled. This mask constrains
    /// denoising only: the final pixel composite still uses the visible support.
    func denoisingCoverage(renderWidth: Int, renderHeight: Int) -> Self {
        guard width > 0, height > 0, values.count == width * height,
              (16...4096).contains(renderWidth), (16...4096).contains(renderHeight),
              renderWidth.isMultiple(of: 16), renderHeight.isMultiple(of: 16) else { return self }
        let gw = renderWidth / 16, gh = renderHeight / 16
        var occupied = [Bool](repeating: false, count: gw * gh)
        for y in 0..<height { for x in 0..<width where values[y * width + x] > 0 {
            let gx = min(gw - 1, Int((Double(x) + 0.5) * Double(gw) / Double(width)))
            let gy = min(gh - 1, Int((Double(y) + 0.5) * Double(gh) / Double(height)))
            occupied[gy * gw + gx] = true
        } }
        var result = self
        for y in 0..<height { for x in 0..<width {
            let gx = min(gw - 1, Int((Double(x) + 0.5) * Double(gw) / Double(width)))
            let gy = min(gh - 1, Int((Double(y) + 0.5) * Double(gh) / Double(height)))
            result.values[y * width + x] = occupied[gy * gw + gx] ? 255 : 0
        } }
        return result
    }
}

extension ImageEditCrop {
    /// Use complete original scene context when the frame is near-native to the
    /// measured canvas or the edit is broad; otherwise surround the bounded
    /// write support with focused context. The raw selection still independently
    /// controls registration and the final matte.
    static func instructionContext(mask: ImageEditMask, maximumArea: Int,
                                   operation: ImageEditOperation) throws -> Self {
        let local = try Self(mask: mask.instructionContextSupport(operation: operation))
        // A near-native frame already fits the measured canvas budget. Cropping
        // it only makes a model-wide lighting/color drift end at an internal
        // rectangle when the local candidate is restored to source coordinates.
        // Broad edits also need the complete scene. Keep focused detail for a
        // small edit in a substantially larger photograph; never raise the cap.
        let fullArea = Double(mask.width) * Double(mask.height)
        guard fullArea <= Double(maximumArea) * 1.10
                || Double(local.width) * Double(local.height) >= fullArea * 0.5 else { return local }
        return Self(width: mask.width, height: mask.height)
    }

    /// Spend the allowed budget on the context crop, including small selections.
    /// The caller supplies the selected, measured or provisional model budget.
    func renderSize(maxArea: Int = 1024 * 1024) -> (width: Int, height: Int) {
        let areaLimit = min(1536 * 1536, max(512 * 512, maxArea))
        guard let native = ReferenceSize.snapped(width: width, height: height) else { return (512, 512) }
        let scale = sqrt(Double(areaLimit) / Double(ReferenceSize.targetArea))
        return ReferenceSize.capped(width: Int((Double(native.width) * scale).rounded()),
            height: Int((Double(native.height) * scale).rounded()),
            maxArea: areaLimit, grain: ReferenceSize.presetGrain)
    }
}

/// Removal must not show the model the very object it is asked to erase.
/// This is only a conditioning image; the final pixels still come from the
/// model and are composited against the untouched original.
extension ImageEditRaster {
    func removalReference(mask: ImageEditMask) throws -> Self {
        guard mask.width == width, mask.height == height,
              mask.values.count == width * height else { throw ImageEditError.invalidMask }
        guard !mask.isEmpty else { throw ImageEditError.emptyMask }
        let scale = max(1, Int(ceil(Double(max(width, height)) / 128)))
        let gw = (width + scale - 1) / scale, gh = (height + scale - 1) / scale
        let count = gw * gh
        var values = [Float](repeating: 0, count: count * 3)
        var samples = [Int](repeating: 0, count: count)
        var unknown = [Bool](repeating: false, count: count)
        var total = [Double](repeating: 0, count: 3), totalSamples = 0
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x, cell = (y / scale) * gw + x / scale
            if mask.values[p] > 0 { unknown[cell] = true; continue }
            samples[cell] += 1; totalSamples += 1
            for c in 0..<3 {
                values[cell * 3 + c] += Float(pixels[p * 4 + c])
                total[c] += Double(pixels[p * 4 + c])
            }
        } }
        // With no visible surrounding image there is no background to restore.
        guard totalSamples > 0 else { throw ImageEditError.invalidMask }
        var queue = [Int](); queue.reserveCapacity(count)
        var reached = [Bool](repeating: false, count: count)
        for p in 0..<count {
            if !unknown[p] && samples[p] > 0 {
                for c in 0..<3 { values[p * 3 + c] /= Float(samples[p]) }
                reached[p] = true; queue.append(p)
            } else {
                unknown[p] = true
                for c in 0..<3 { values[p * 3 + c] = Float(total[c] / Double(totalSamples)) }
            }
        }
        // Seed the hole from its nearest known background, never from any
        // selected source pixel (including partially painted mask pixels).
        var head = 0
        while head < queue.count {
            let p = queue[head]; head += 1
            let x = p % gw, y = p / gw
            for q in [x > 0 ? p - 1 : -1, x + 1 < gw ? p + 1 : -1,
                      y > 0 ? p - gw : -1, y + 1 < gh ? p + gw : -1] where q >= 0 && !reached[q] {
                for c in 0..<3 { values[q * 3 + c] = values[p * 3 + c] }
                reached[q] = true; queue.append(q)
            }
        }
        let holes = (0..<count).filter { unknown[$0] }
        var next = values
        // Bounded harmonic smoothing removes seed-cell seams. The coarse grid
        // caps CPU/memory cost even for a 16 MP source.
        for _ in 0..<96 {
            try Task.checkCancellation()
            for p in holes {
                let x = p % gw, y = p / gw
                let neighbours = [x > 0 ? p - 1 : p, x + 1 < gw ? p + 1 : p,
                                  y > 0 ? p - gw : p, y + 1 < gh ? p + gw : p]
                for c in 0..<3 {
                    next[p * 3 + c] = neighbours.reduce(Float(0)) { $0 + values[$1 * 3 + c] } * 0.25
                }
            }
            swap(&values, &next)
        }
        var result = self
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            guard mask.values[p] > 0 else { continue }
            let fx = max(0, min(Float(gw - 1), (Float(x) + 0.5) / Float(scale) - 0.5))
            let fy = max(0, min(Float(gh - 1), (Float(y) + 0.5) / Float(scale) - 0.5))
            let x0 = Int(fx), y0 = Int(fy), x1 = min(gw - 1, x0 + 1), y1 = min(gh - 1, y0 + 1)
            let dx = fx - Float(x0), dy = fy - Float(y0)
            for c in 0..<3 {
                let a = values[(y0 * gw + x0) * 3 + c] * (1 - dx) + values[(y0 * gw + x1) * 3 + c] * dx
                let b = values[(y1 * gw + x0) * 3 + c] * (1 - dx) + values[(y1 * gw + x1) * 3 + c] * dx
                result.pixels[p * 4 + c] = UInt8(max(0, min(255, (a * (1 - dy) + b * dy).rounded())))
            }
            result.pixels[p * 4 + 3] = 255
        } }
        return result
    }
}

enum ImageEditOperation: String, Sendable { case modify, replace, add, remove }

/// Masked removal excludes the original object from reference/source latents.
/// Native instruction routes retain unmodified original scene conditioning.
struct ImageEditPreparedContext: @unchecked Sendable {
    let crop: ImageEditCrop
    let localMask: ImageEditMask
    let denoisingMask: ImageEditMask?
    let reference: ImageEditRaster
    let renderWidth: Int
    let renderHeight: Int
    /// Native instruction routes aspect-fit the complete crop into the bounded
    /// model canvas. The decoded result must be unpadded before compositing.
    let instructionContentBounds: [Int]?

    init(source: ImageEditRaster, generationMask: ImageEditMask,
         operation: ImageEditOperation, maximumArea: Int, maskedFallback: Bool) throws {
        guard maximumArea >= 512 * 512,
              generationMask.width == source.width, generationMask.height == source.height,
              generationMask.values.count == source.width * source.height else { throw ImageEditError.invalidMask }
        crop = maskedFallback ? try ImageEditCrop(mask: generationMask)
            : try ImageEditCrop.instructionContext(mask: generationMask, maximumArea: maximumArea, operation: operation)
        localMask = try generationMask.cropped(to: crop)
        let localSource = try source.cropped(to: crop)
        let size = crop.renderSize(maxArea: maximumArea)
        renderWidth = size.width; renderHeight = size.height
        if maskedFallback {
            reference = try operation == .remove ? localSource.removalReference(mask: localMask) : localSource
            instructionContentBounds = nil
            denoisingMask = localMask.denoisingCoverage(renderWidth: renderWidth, renderHeight: renderHeight)
        } else {
            let boxed = try localSource.letterboxedInstructionReference(canvasWidth: renderWidth, canvasHeight: renderHeight)
            reference = boxed.raster; instructionContentBounds = boxed.contentBounds
            denoisingMask = nil
        }
    }

    /// Exact pixel-centre viewport mapping, with optional bounded registration
    /// against unselected reference pixels when the model translates the frame.
    func compositingCandidate(_ generated: CGImage) throws -> CGImage {
        let mapped = try instructionViewportCandidate(generated).image
        // Decode pixels are only expanded for this local crop. The original
        // source is never resized; the final instruction matte bounds writes.
        return try ImageEditRaster(mapped).instructionResampled(width: crop.width,
            height: crop.height, sharpeningMask: localMask).image()
    }

    /// Place the mapped render on the source canvas before verification and the
    /// instruction composite. A masked fallback is a crop, never a stretched
    /// full-frame candidate. Source exterior and alpha stay exact at this stage.
    func fullFrameCandidate(_ generated: CGImage, source: ImageEditRaster) throws -> CGImage {
        let mapped = try ImageEditRaster(compositingCandidate(generated)).repairingDecodedBorderStrips(
            context: source.cropped(to: crop), selection: localMask).image()
        var coverage = ImageEditMask(width: source.width, height: source.height)
        for y in crop.y..<(crop.y + crop.height) {
            for x in crop.x..<(crop.x + crop.width) { coverage.values[y * source.width + x] = 255 }
        }
        return try source.composite(mapped, mask: coverage, crop: crop).image()
    }

    func instructionViewportCandidate(_ generated: CGImage) throws -> ImageEditInstructionViewportResult {
        guard let bounds = instructionContentBounds else {
            return .init(image: generated, translationX: 0, translationY: 0,
                exteriorMeanAbsoluteDifferenceBefore: 0, exteriorMeanAbsoluteDifferenceAfter: 0)
        }
        let candidate = try ImageEditRaster(generated)
        let sx = Double(candidate.width) / Double(renderWidth), sy = Double(candidate.height) / Double(renderHeight)
        let outputWidth = max(1, Int((Double(bounds[2]) * sx).rounded()))
        let outputHeight = max(1, Int((Double(bounds[3]) * sy).rounded()))
        let comparison: ImageEditRaster
        if CFEqual(candidate.colorSpace, reference.colorSpace) { comparison = candidate }
        else {
            guard let context = CGContext(data: nil, width: candidate.width, height: candidate.height,
                bitsPerComponent: 8, bytesPerRow: candidate.width * 4, space: reference.colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
            context.interpolationQuality = .none
            context.draw(generated, in: CGRect(x: 0, y: 0, width: candidate.width, height: candidate.height))
            guard let normalized = context.makeImage() else { throw ImageEditError.format }
            comparison = try ImageEditRaster(normalized)
        }
        let registration = try instructionTranslation(candidate: comparison, bounds: bounds, scaleX: sx, scaleY: sy)
        var bytes = [UInt8](repeating: 0, count: outputWidth * outputHeight * 4)
        // Fractional endpoints are sampled directly: a decoded pixel belongs to
        // content when its CENTRE falls inside the recorded half-open viewport.
        // Rounding the endpoints (e.g. via a CGImage crop) would admit a
        // right/bottom padding pixel at fractional engine scales.
        // Registration moves content sampling, but it cannot turn a recorded
        // letterbox pixel into content. Clamp to the intersection of the
        // original and translated viewports, using generated interior donors.
        let originalFirstX = max(0, Int(ceil(Double(bounds[0]) * sx - 0.5)))
        let originalFirstY = max(0, Int(ceil(Double(bounds[1]) * sy - 0.5)))
        let originalLastX = min(candidate.width - 1, Int(ceil(Double(bounds[0] + bounds[2]) * sx - 0.5)) - 1)
        let originalLastY = min(candidate.height - 1, Int(ceil(Double(bounds[1] + bounds[3]) * sy - 0.5)) - 1)
        let firstX = max(originalFirstX, Int(ceil(Double(bounds[0]) * sx - 0.5 + registration.dx)))
        let firstY = max(originalFirstY, Int(ceil(Double(bounds[1]) * sy - 0.5 + registration.dy)))
        let lastX = min(originalLastX, Int(ceil(Double(bounds[0] + bounds[2]) * sx - 0.5 + registration.dx)) - 1)
        let lastY = min(originalLastY, Int(ceil(Double(bounds[1] + bounds[3]) * sy - 0.5 + registration.dy)) - 1)
        guard firstX <= lastX, firstY <= lastY else { throw ImageEditError.format }
        for y in 0..<outputHeight {
            if y.isMultiple(of: 64) { try Task.checkCancellation() }
            let fy = Self.instructionRegisteredSample(
                (Double(bounds[1]) + (Double(y) + 0.5) * Double(bounds[3]) / Double(outputHeight)) * sy - 0.5,
                translation: registration.dy, originalFirst: originalFirstY, originalLast: originalLastY,
                first: firstY, last: lastY)
            let y0 = Int(floor(fy)), y1 = min(lastY, y0 + 1), wy = fy - Double(y0)
            for x in 0..<outputWidth {
                let fx = Self.instructionRegisteredSample(
                    (Double(bounds[0]) + (Double(x) + 0.5) * Double(bounds[2]) / Double(outputWidth)) * sx - 0.5,
                    translation: registration.dx, originalFirst: originalFirstX, originalLast: originalLastX,
                    first: firstX, last: lastX)
                let x0 = Int(floor(fx)), x1 = min(lastX, x0 + 1), wx = fx - Double(x0)
                for c in 0..<4 {
                    let top = Double(candidate.pixels[(y0 * candidate.width + x0) * 4 + c]) * (1 - wx)
                        + Double(candidate.pixels[(y0 * candidate.width + x1) * 4 + c]) * wx
                    let bottom = Double(candidate.pixels[(y1 * candidate.width + x0) * 4 + c]) * (1 - wx)
                        + Double(candidate.pixels[(y1 * candidate.width + x1) * 4 + c]) * wx
                    bytes[(y * outputWidth + x) * 4 + c] = UInt8((top * (1 - wy) + bottom * wy).rounded())
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let result = CGImage(width: outputWidth, height: outputHeight, bitsPerComponent: 8,
                bitsPerPixel: 32, bytesPerRow: outputWidth * 4, space: candidate.colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw ImageEditError.format }
        return .init(image: result, translationX: registration.dx, translationY: registration.dy,
            exteriorMeanAbsoluteDifferenceBefore: registration.before,
            exteriorMeanAbsoluteDifferenceAfter: registration.after)
    }

    /// Retain registration in the interior and at the opposite edge. Only
    /// the clipping side tapers to valid generated content; repeating its last
    /// row/column would stretch selected fabric into a visible border strip.
    /// The 16...64 decoded-pixel band is monotone: its smoothstep derivative
    /// can reduce the sampling slope by at most 3/8. Small viewports keep the
    /// plain clamp rather than changing unsupported geometry.
    static func instructionRegisteredSample(_ position: Double, translation: Double,
        originalFirst: Int, originalLast: Int, first: Int, last: Int) -> Double {
        let taperWidth = min(64, max(16, abs(translation) * 4))
        guard translation != 0, abs(translation) <= 16,
              Double(originalLast - originalFirst) >= taperWidth + abs(translation) else {
            return min(Double(last), max(Double(first), position + translation))
        }
        let edgeDistance = translation > 0 ? Double(originalLast) - position : position - Double(originalFirst)
        let t = min(1, max(0, edgeDistance / taperWidth))
        let offset = translation * t * t * (3 - 2 * t)
        // Membership is still the intersection of the recorded unshifted and
        // translated pixel-centre viewports. Neither axis may sample padding.
        return min(Double(last), max(Double(first), position + offset))
    }

    private func instructionTranslation(candidate: ImageEditRaster, bounds: [Int], scaleX: Double, scaleY: Double) throws
        -> (dx: Double, dy: Double, before: Double, after: Double) {
        let limit = max(1, min(16, Int((Double(min(candidate.width, candidate.height)) * 0.02).rounded())))
        let step = max(2, Int(ceil(sqrt(Double(bounds[2] * bounds[3]) / 4096))))
        // Never use changed/selected source content to register an instruction
        // result. A clearance also excludes its new silhouette/contact shadow.
        let baseExclusion = localMask.instructionBlend(
            protection: ImageEditMask(width: localMask.width, height: localMask.height), operation: .remove)
        let exclusion = baseExclusion.expanded(by: min(32,
            max(12, Int(ceil(Double(min(localMask.width, localMask.height)) * 0.025)))))
        var samples = [(x: Int, y: Int, reference: Int)]()
        let insetX = Int(ceil(Double(limit + 2) / scaleX)), insetY = Int(ceil(Double(limit + 2) / scaleY))
        guard bounds[2] > insetX * 2, bounds[3] > insetY * 2 else { return (0, 0, 0, 0) }
        for y in stride(from: bounds[1] + insetY, to: bounds[1] + bounds[3] - insetY, by: step) {
            for x in stride(from: bounds[0] + insetX, to: bounds[0] + bounds[2] - insetX, by: step) {
                let mx = min(localMask.width - 1, Int((Double(x - bounds[0]) + 0.5) * Double(localMask.width) / Double(bounds[2])))
                let my = min(localMask.height - 1, Int((Double(y - bounds[1]) + 0.5) * Double(localMask.height) / Double(bounds[3])))
                guard exclusion.values[my * exclusion.width + mx] == 0 else { continue }
                let p = y * reference.width + x
                guard reference.pixels[p * 4 + 3] >= 250 else { continue }
                samples.append((Int(((Double(x) + 0.5) * scaleX - 0.5).rounded()),
                    Int(((Double(y) + 0.5) * scaleY - 0.5).rounded()), p))
            }
        }
        guard samples.count >= 128 else { return (0, 0, 0, 0) }
        func error(_ dx: Int, _ dy: Int) -> Double {
            var sum = 0
            for sample in samples {
                let q = ((sample.y + dy) * candidate.width + sample.x + dx) * 4
                for c in 0..<3 { sum += abs(Int(reference.pixels[sample.reference * 4 + c]) - Int(candidate.pixels[q + c])) }
            }
            return Double(sum) / Double(samples.count * 3)
        }
        let before = error(0, 0)
        if before < 1 { return (0, 0, before, before) }
        var best = before, bestX = 0, bestY = 0
        for dy in -limit...limit {
            try Task.checkCancellation()
            for dx in -limit...limit {
                let value = error(dx, dy)
                if value < best { best = value; bestX = dx; bestY = dy }
            }
        }
        if before - best >= 1, best <= before * 0.90 {
            return (Double(bestX), Double(bestY), before, best)
        }
        // A large common illumination cast can dominate raw RGB error and hide
        // a real translation. Remove its mean offset for registration scoring
        // only; candidate pixels and the recorded raw RGB metrics stay untouched.
        func residualError(_ dx: Int, _ dy: Int) -> Double {
            var offset = [Double](repeating: 0, count: 3)
            for sample in samples {
                let q = ((sample.y + dy) * candidate.width + sample.x + dx) * 4
                for c in 0..<3 {
                    offset[c] += Double(candidate.pixels[q + c]) - Double(reference.pixels[sample.reference * 4 + c])
                }
            }
            for c in 0..<3 { offset[c] /= Double(samples.count) }
            var sum = 0.0
            for sample in samples {
                let q = ((sample.y + dy) * candidate.width + sample.x + dx) * 4
                for c in 0..<3 {
                    sum += abs(Double(candidate.pixels[q + c]) - Double(reference.pixels[sample.reference * 4 + c]) - offset[c])
                }
            }
            return sum / Double(samples.count * 3)
        }
        let residualBefore = residualError(0, 0)
        if residualBefore < 1 { return (0, 0, before, before) }
        var residualBest = residualBefore
        bestX = 0; bestY = 0
        for dy in -limit...limit {
            try Task.checkCancellation()
            for dx in -limit...limit {
                let value = residualError(dx, dy)
                if value < residualBest { residualBest = value; bestX = dx; bestY = dy }
            }
        }
        guard residualBefore - residualBest >= 1, residualBest <= residualBefore * 0.90,
              error(bestX, bestY) <= before + 2 else { return (0, 0, before, before) }
        return (Double(bestX), Double(bestY), before, error(bestX, bestY))
    }
}

struct ImageEditInstructionViewportResult: @unchecked Sendable {
    let image: CGImage
    let translationX: Double
    let translationY: Double
    let exteriorMeanAbsoluteDifferenceBefore: Double
    let exteriorMeanAbsoluteDifferenceAfter: Double
}

extension ImageEditRaster {
    /// A decoder can introduce a thin flat/repeated strip at a canvas edge.
    /// Require a sharp candidate-only discontinuity corroborated by unselected
    /// source context. Extend generated interior pixels; never restore a selected
    /// source object or infer a frame from changed source pixels.
    func repairingDecodedBorderStrips(context: Self, selection: ImageEditMask) throws -> Self {
        guard width == context.width, height == context.height,
              selection.width == width, selection.height == height,
              selection.values.count == width * height else { throw ImageEditError.invalidMask }
        guard min(width, height) >= 64 else { return self }
        var result = self
        let tileSize = 64, limit = min(16, min(width, height) / 16)
        struct Proof {
            let tile: Int, prefix: Int, depth: Int
            let outer: [Double], transition: [Double]
        }
        for edge in 0..<4 {
            try Task.checkCancellation()
            let length = edge < 2 ? width : height
            func index(_ along: Int, _ depth: Int) -> Int {
                switch edge {
                case 0: return depth * width + along
                case 1: return (height - 1 - depth) * width + along
                case 2: return along * width + depth
                default: return along * width + width - 1 - depth
                }
            }
            var depths = [Int](repeating: 0, count: (length + tileSize - 1) / tileSize)
            var proofs = [Proof]()
            func measure(_ start: Int, _ end: Int, prefix: Int, depth: Int)
                -> (repeated: Double, jump: Double, cumulative: Double, sourceJump: Double,
                    mismatch: Double, outer: [Double], transition: [Double])? {
                var count = 0, repeated = 0.0, jump = 0.0, cumulative = 0.0, sourceJump = 0.0, mismatch = 0.0
                var outerRGB = [Double](repeating: 0, count: 3), transition = outerRGB
                for along in start..<end {
                    let outer = index(along, 0), previous = index(along, prefix - 1)
                    let first = index(along, prefix), inner = index(along, depth)
                    // Every source read is independently outside selection.
                    guard [outer, previous, first, inner].allSatisfy({ selection.values[$0] == 0
                        && context.pixels[$0 * 4 + 3] >= 250 && pixels[$0 * 4 + 3] >= 250 }) else { continue }
                    count += 1
                    for c in 0..<3 {
                        repeated += abs(Double(pixels[previous * 4 + c]) - Double(pixels[outer * 4 + c]))
                        jump += abs(Double(pixels[first * 4 + c]) - Double(pixels[previous * 4 + c]))
                        cumulative += abs(Double(pixels[inner * 4 + c]) - Double(pixels[previous * 4 + c]))
                        sourceJump += abs(Double(context.pixels[inner * 4 + c]) - Double(context.pixels[previous * 4 + c]))
                        mismatch += abs(Double(pixels[outer * 4 + c]) - Double(context.pixels[outer * 4 + c]))
                        outerRGB[c] += Double(pixels[outer * 4 + c])
                        transition[c] += Double(pixels[inner * 4 + c]) - Double(pixels[previous * 4 + c])
                    }
                }
                guard count >= 24, count * 2 >= end - start else { return nil }
                let denominator = Double(count * 3)
                return (repeated / denominator, jump / denominator, cumulative / denominator,
                    sourceJump / denominator, mismatch / denominator,
                    outerRGB.map { $0 / Double(count) }, transition.map { $0 / Double(count) })
            }
            for start in stride(from: 0, to: length, by: tileSize) {
                let end = min(length, start + tileSize)
                guard end - start >= 24 else { continue }
                let tile = start / tileSize
                for depth in 1...limit {
                    guard let m = measure(start, end, prefix: depth, depth: depth) else { continue }
                    if m.repeated <= 2, m.jump >= 8, m.sourceJump <= 3,
                       m.jump >= max(8, m.sourceJump * 3), m.mismatch >= 8 {
                        depths[tile] = depth
                        proofs.append(.init(tile: tile, prefix: depth, depth: depth, outer: m.outer, transition: m.transition))
                        break
                    }
                }
                // Some decoders soften a repeated strip over three rows rather
                // than making one hard step. Keep this looser proof separate
                // and require corroboration by several same-edge tiles below.
                if depths[tile] == 0, limit >= 5 {
                    for prefix in 2...(limit - 3) {
                        let depth = prefix + 3
                        guard let m = measure(start, end, prefix: prefix, depth: depth) else { continue }
                        if m.repeated <= 6, m.jump >= 6, m.cumulative >= 12, m.sourceJump <= 3,
                           m.cumulative >= m.sourceJump * 4, m.mismatch >= 12 {
                            proofs.append(.init(tile: tile, prefix: prefix, depth: depth, outer: m.outer, transition: m.transition))
                            break
                        }
                    }
                }
            }
            let groups = Dictionary(grouping: proofs, by: { $0.depth * 32 + $0.prefix })
            if let consensus = groups.values.max(by: { $0.count < $1.count }), consensus.count >= 3 {
                let depth = consensus[0].depth, prefix = consensus[0].prefix
                let outer = (0..<3).map { c in consensus.map { $0.outer[c] }.sorted()[consensus.count / 2] }
                let direction = (0..<3).map { c in consensus.map { $0.transition[c] }.sorted()[consensus.count / 2] }
                for proof in consensus { depths[proof.tile] = depth }
                for start in stride(from: 0, to: length, by: tileSize) where depths[start / tileSize] == 0 {
                    let end = min(length, start + tileSize)
                    // Propagation repairs the missing selected part of a proven
                    // decoder edge. An unselected natural edge which supplies
                    // no independent proof never inherits this correction.
                    guard end - start >= 24,
                          (start..<end).filter({ selection.values[index($0, 0)] > 0 }).count * 2 >= end - start else { continue }
                    var count = 0, repeated = 0.0, cumulative = 0.0
                    var rgb = [Double](repeating: 0, count: 3), transition = rgb
                    for along in start..<end {
                        let edgePixel = index(along, 0), previous = index(along, prefix - 1), inner = index(along, depth)
                        guard pixels[edgePixel * 4 + 3] >= 250, pixels[previous * 4 + 3] >= 250,
                              pixels[inner * 4 + 3] >= 250 else { continue }
                        count += 1
                        for c in 0..<3 {
                            repeated += abs(Double(pixels[previous * 4 + c]) - Double(pixels[edgePixel * 4 + c]))
                            cumulative += abs(Double(pixels[inner * 4 + c]) - Double(pixels[previous * 4 + c]))
                            rgb[c] += Double(pixels[edgePixel * 4 + c])
                            transition[c] += Double(pixels[inner * 4 + c]) - Double(pixels[previous * 4 + c])
                        }
                    }
                    guard count >= 24, count * 2 >= end - start else { continue }
                    let d = Double(count * 3)
                    for c in 0..<3 { rgb[c] /= Double(count); transition[c] /= Double(count) }
                    let dot = zip(direction, transition).reduce(0) { $0 + $1.0 * $1.1 }
                    let energy = sqrt(direction.map { $0 * $0 }.reduce(0, +) * transition.map { $0 * $0 }.reduce(0, +))
                    guard repeated / d <= (prefix == depth ? 2 : 6),
                          cumulative / d >= (prefix == depth ? 8 : 12),
                          zip(rgb, outer).allSatisfy({ abs($0.0 - $0.1) <= 24 }),
                          dot > 0, dot >= energy * 0.50 else { continue }
                    depths[start / tileSize] = depth
                }
            }
            for start in stride(from: 0, to: length, by: tileSize) {
                let frameDepth = depths[start / tileSize]
                guard frameDepth > 0 else { continue }
                let end = min(length, start + tileSize)
                for along in start..<end {
                    let donor = index(along, frameDepth)
                    for depth in 0..<frameDepth {
                        let destination = index(along, depth)
                        for c in 0..<3 { result.pixels[destination * 4 + c] = result.pixels[donor * 4 + c] }
                    }
                }
            }
        }
        return result
    }
}

extension ImageEditRaster {
    /// Preserve crop composition within the chosen output/token budget.
    /// Padding extends the nearest image edge, so the model receives neither a
    /// stretched person nor artificial black bars. Only the recorded viewport
    /// is eligible for the eventual native-source composite.
    func letterboxedInstructionReference(canvasWidth: Int, canvasHeight: Int) throws -> (raster: Self, contentBounds: [Int]) {
        guard canvasWidth >= 32, canvasHeight >= 32,
              canvasWidth <= 1536, canvasHeight <= 1536,
              canvasWidth * canvasHeight <= 1536 * 1536 else { throw ImageEditError.invalidMask }
        try Task.checkCancellation()
        let ratio = min(Double(canvasWidth) / Double(width), Double(canvasHeight) / Double(height))
        let rw = min(canvasWidth, max(1, Int((Double(width) * ratio).rounded())))
        let rh = min(canvasHeight, max(1, Int((Double(height) * ratio).rounded())))
        let x0 = (canvasWidth - rw) / 2, y0 = (canvasHeight - rh) / 2
        guard let context = CGContext(data: nil, width: rw, height: rh,
            bitsPerComponent: 8, bytesPerRow: rw * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.interpolationQuality = .high
        context.draw(try image(), in: CGRect(x: 0, y: 0, width: rw, height: rh))
        guard let rendered = context.makeImage() else { throw ImageEditError.format }
        let content = try Self(rendered)
        var boxed = self
        // A raster's dimensions are immutable; construct a profile-aware canvas
        // carrier and fill it with nearest-edge content bytes in straight alpha.
        guard let provider = CGDataProvider(data: Data(repeating: 0, count: canvasWidth * canvasHeight * 4) as CFData),
              let carrier = CGImage(width: canvasWidth, height: canvasHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: canvasWidth * 4, space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw ImageEditError.format }
        boxed = try Self(carrier)
        for y in 0..<canvasHeight {
            if y.isMultiple(of: 64) { try Task.checkCancellation() }
            let cy = min(rh - 1, max(0, y - y0))
            for x in 0..<canvasWidth {
                let cx = min(rw - 1, max(0, x - x0)), p = (y * canvasWidth + x) * 4, q = (cy * rw + cx) * 4
                for c in 0..<4 { boxed.pixels[p + c] = content.pixels[q + c] }
            }
        }
        return (boxed, [x0, y0, rw, rh])
    }
}
