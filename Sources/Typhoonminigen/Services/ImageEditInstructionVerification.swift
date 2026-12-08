import CoreGraphics
import Foundation

enum ImageEditInstructionAttempt: Sendable {
    case initial, retry, maskedFallback
}

enum ImageEditInstructionVerificationIssue: String, Sendable, Codable {
    case passed, notApplicable, insufficientEvidence, unchangedObject, retainedObjectStructure
}

/// Aggregate measurements only. Never includes an instruction, seed, image,
/// gallery identifier, path or other user content.
struct ImageEditInstructionVerificationMetrics: Sendable, Codable {
    let sampledPixels: Int
    let meanRGBDifference: Double
    let originalMatchFraction: Double
    let changedFraction: Double
    let retainedStructureFraction: Double
    let structureSampleCount: Int
    let largestUnchangedRegionFraction: Double
    /// Low-frequency object edges survive transparency and model smoothing.
    let silhouetteRetainedFraction: Double
    let silhouetteGradientCorrelation: Double
    let silhouetteSampleCount: Int

    /// The verifier's own floor for "unchanged": on average the selected samples moved less than this.
    static let unchangedMeanRGBDifference = 18.0
    var isBelowUnchangedFloor: Bool { meanRGBDifference < Self.unchangedMeanRGBDifference }
    /// For the editor's message only (no verification decision uses it): "nothing changed" is said
    /// only when the area is under the unchanged floor AND fewer than 0.5 % of its samples crossed
    /// the per-sample change threshold. A thin object that really changed inside a broad selection
    /// averages under the floor too, but changes far more samples than that.
    static let nothingChangedSampleShare = 0.005
    /// Without any usable sample there is no evidence either way, so never "certainly unchanged".
    var isNearlyUnchanged: Bool {
        sampledPixels > 0 && isBelowUnchangedFloor && changedFraction < Self.nothingChangedSampleShare
    }
}

struct ImageEditInstructionVerificationResult: Sendable, Codable {
    let accepted: Bool
    let issue: ImageEditInstructionVerificationIssue
    let metrics: ImageEditInstructionVerificationMetrics
}

/// What the editor says about a finished preview: exactly one message, by priority. Presentation
/// only: whether a save is recorded as unverified and whether the user's automatic retry runs still
/// follow the verifier's acceptance.
enum ImageEditResultMessage: Equatable, Sendable {
    /// The new object went outside the selection: a real defect, saved only deliberately.
    case outsideSelection
    /// The selected area is unchanged beyond doubt (see `isNearlyUnchanged`).
    case nothingChanged
    /// The verifier could not confirm the edit but found no defect: a small change, too little
    /// visible area, or the old outline kept (which accepted results show too).
    case unconfirmed
    case verified

    static func classify(boundaryRisk: Bool, issue: ImageEditInstructionVerificationIssue?,
                         nearlyUnchanged: Bool?) -> Self {
        if boundaryRisk { return .outsideSelection }
        switch issue {
        // When in doubt the calm line: a warning only when nothing changed for certain.
        case .unchangedObject?: return nearlyUnchanged == true ? .nothingChanged : .unconfirmed
        case .insufficientEvidence?, .retainedObjectStructure?: return .unconfirmed
        case .passed?, .notApplicable?, nil: return .verified
        }
    }

    /// Warnings ask for a deliberate "Save anyway"; every other state saves with the ordinary button.
    var isWarning: Bool { self == .outsideSelection || self == .nothingChanged }
}

/// A bounded three-attempt policy (initial, retry, masked fallback).
/// A candidate and its published composite both have to pass. An exhausted
/// failure is a flagged preview; it must never silently become an accepted edit.
enum ImageEditInstructionVerificationPolicy {
    static func requiresVerification(operation: ImageEditOperation) -> Bool {
        operation == .remove || operation == .replace
    }

    static func next(after attempt: ImageEditInstructionAttempt,
                     verification: ImageEditInstructionVerificationResult) -> ImageEditInstructionAttempt? {
        guard !verification.accepted, verification.issue != .insufficientEvidence else { return nil }
        switch attempt {
        case .initial: return .retry
        case .retry: return .maskedFallback
        case .maskedFallback: return nil
        }
    }

    /// `request` is the fully assembled first instruction. Preserve the target
    /// description and append a stronger completion constraint for the retry.
    static func strongerInstruction(operation: ImageEditOperation, request: String) -> String {
        let detail = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard requiresVerification(operation: operation) else { return detail }
        let completion = operation == .remove
            ? " Remove the ENTIRE selected object and its shadow. Every visible part of the original object must be absent; do not erase only a small part or leave its silhouette. Fill the whole former object area with continuous natural background matching the surrounding scene."
            : " Completely replace the ENTIRE selected original object with the requested replacement. The original object must not remain beside, underneath or inside the new object. Do not merely recolor or partially modify the original object."
        let preservation = operation == .replace
            ? " Give the new subject its complete natural outline, even where it extends beyond the original silhouette. Reconstruct background exposed by the removed silhouette. Keep protected areas and all other subjects unchanged; preserve the background outside the old and new outlines."
            : " Keep every unselected and protected part of the image unchanged."
        return detail + completion + preservation
    }

    /// Wrapping addition remains safe for every UInt64, including max. Each
    /// retry has a different reproducible seed; callers retain it privately.
    static func seed(for attempt: ImageEditInstructionAttempt, initialSeed: UInt64) -> UInt64 {
        switch attempt {
        case .initial: return initialSeed
        case .retry: return initialSeed &+ 1
        case .maskedFallback: return initialSeed &+ 2
        }
    }
}

private struct InstructionVerificationGrid {
    let x: Int, y: Int, sourceWidth: Int, sourceHeight: Int, width: Int, height: Int

    init(source: ImageEditRaster, bounds: [Int]) {
        // A selection-relative crop keeps tiny targets observable even in a
        // 16-MP photo. The ring is only for measuring nuisance model tone drift.
        let pad = max(24, Int(ceil(Double(max(bounds[2], bounds[3])) * 0.12)))
        x = max(0, bounds[0] - pad); y = max(0, bounds[1] - pad)
        sourceWidth = min(source.width, bounds[0] + bounds[2] + pad) - x
        sourceHeight = min(source.height, bounds[1] + bounds[3] + pad) - y
        let scale = min(1, 512 / Double(max(sourceWidth, sourceHeight)))
        width = max(1, Int((Double(sourceWidth) * scale).rounded()))
        height = max(1, Int((Double(sourceHeight) * scale).rounded()))
    }

    func raster(_ image: CGImage, fullWidth: Int, fullHeight: Int) throws -> ImageEditRaster {
        guard let context = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.interpolationQuality = .high
        let sx = Double(width) / Double(sourceWidth), sy = Double(height) / Double(sourceHeight)
        // CoreGraphics drawing origins are bottom left; raster rows and masks
        // are top left. Convert the crop's y explicitly to avoid mirrored ROIs.
        context.draw(image, in: CGRect(x: -Double(x) * sx,
            y: -Double(fullHeight - y - sourceHeight) * sy,
            width: Double(fullWidth) * sx, height: Double(fullHeight) * sy))
        guard let result = context.makeImage() else { throw ImageEditError.format }
        return try ImageEditRaster(result)
    }
}

extension ImageEditRaster {
    /// Conservative image evidence for Remove/Replace, not semantic recognition.
    /// Measure selected RGB changes, connected retained source regions and
    /// retained local edge direction/magnitude in a common sRGB grid. Luminance
    /// or noise alone cannot certify object absence; this catches unchanged and
    /// partial candidates, but a wrong fully changed object can still pass.
    ///
    /// Inspect the mapped candidate before compositing and the resulting image
    /// afterwards. Protection/transparent source pixels never supply evidence.
    func instructionVerification(candidate: CGImage, selection: ImageEditMask,
                                 protection: ImageEditMask,
                                 operation: ImageEditOperation) throws -> ImageEditInstructionVerificationResult {
        let empty = ImageEditInstructionVerificationMetrics(sampledPixels: 0, meanRGBDifference: 0,
            originalMatchFraction: 0, changedFraction: 0, retainedStructureFraction: 0,
            structureSampleCount: 0, largestUnchangedRegionFraction: 0,
            silhouetteRetainedFraction: 0, silhouetteGradientCorrelation: 0, silhouetteSampleCount: 0)
        guard ImageEditInstructionVerificationPolicy.requiresVerification(operation: operation) else {
            return .init(accepted: true, issue: .notApplicable, metrics: empty)
        }
        guard selection.width == width, selection.height == height,
              selection.values.count == width * height,
              protection.width == width, protection.height == height,
              protection.values.count == width * height else { throw ImageEditError.invalidMask }
        guard let bounds = selection.pixelBounds else { throw ImageEditError.emptyMask }
        try Task.checkCancellation()
        let grid = InstructionVerificationGrid(source: self, bounds: bounds)
        let original = try grid.raster(image(), fullWidth: width, fullHeight: height)
        let generated = try grid.raster(candidate, fullWidth: width, fullHeight: height)
        try Task.checkCancellation()
        let count = grid.width * grid.height
        var eligible = [UInt8](repeating: 0, count: count)
        var exterior = [UInt8](repeating: 0, count: count)
        var excluded = [UInt8](repeating: 0, count: count)
        for gy in 0..<grid.height {
            if gy.isMultiple(of: 32) { try Task.checkCancellation() }
            let y0 = grid.y + gy * grid.sourceHeight / grid.height
            let y1 = grid.y + (gy + 1) * grid.sourceHeight / grid.height
            for gx in 0..<grid.width {
                let x0 = grid.x + gx * grid.sourceWidth / grid.width
                let x1 = grid.x + (gx + 1) * grid.sourceWidth / grid.width
                var selected = 0, visible = 0, protected = 0
                for yy in y0..<max(y0 + 1, y1) { for xx in x0..<max(x0 + 1, x1) {
                    let p = yy * width + xx
                    if pixels[p * 4 + 3] >= 128 { visible += 1 }
                    if protection.values[p] > 0 { protected += 1 }
                    if selection.values[p] > 0 { selected += 1 }
                } }
                let p = gy * grid.width + gx, area = max(1, (y1 - y0) * (x1 - x0))
                // Direct mask coverage excludes protection and transparency;
                // a conservative three-cell margin below also guards the
                // downsampling filter's neighborhood at their boundaries.
                if protected == 0 && visible == area {
                    if selected * 4 >= area * 3 { eligible[p] = 1 }
                    if selected == 0 { exterior[p] = 1 }
                } else {
                    excluded[p] = 1
                }
            }
        }
        for y in 0..<grid.height { for x in 0..<grid.width where excluded[y * grid.width + x] > 0 {
            for yy in max(0, y - 3)...min(grid.height - 1, y + 3) {
                for xx in max(0, x - 3)...min(grid.width - 1, x + 3) {
                    eligible[yy * grid.width + xx] = 0; exterior[yy * grid.width + xx] = 0
                }
            }
        } }
        let selectedCount = eligible.reduce(0) { $0 + Int($1) }
        guard selectedCount >= 16 else { return .init(accepted: false, issue: .insufficientEvidence, metrics: empty) }
        let transparentCandidate = eligible.indices.reduce(0) {
            $0 + (eligible[$1] > 0 && generated.pixels[$1 * 4 + 3] < 128 ? 1 : 0)
        }
        guard transparentCandidate * 20 <= selectedCount else {
            return .init(accepted: false, issue: .insufficientEvidence, metrics: empty)
        }

        // Median outside-target RGB offsets remove small global model shifts
        // from the comparison; the measured correction never edits either image.
        // Rejecting based on raw model noise would mistake drift for an edit.
        var histograms = [[Int]](repeating: [Int](repeating: 0, count: 511), count: 3)
        var exteriorCount = 0
        for p in exterior.indices where exterior[p] > 0 {
            for c in 0..<3 {
                let delta = Int(generated.pixels[p * 4 + c]) - Int(original.pixels[p * 4 + c])
                histograms[c][delta + 255] += 1
            }
            exteriorCount += 1
        }
        var offset = [Double](repeating: 0, count: 3)
        if exteriorCount >= 32 {
            for c in 0..<3 {
                var cumulative = 0
                for value in histograms[c].indices {
                    cumulative += histograms[c][value]
                    if cumulative * 2 >= exteriorCount { offset[c] = Double(max(-16, min(16, value - 255))); break }
                }
            }
        }
        var originalLuma = [Double](repeating: 0, count: count)
        var generatedLuma = originalLuma
        var matching = [UInt8](repeating: 0, count: count)
        var difference = 0.0, matches = 0, changed = 0
        for p in 0..<count {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            var delta = 0.0
            for c in 0..<3 {
                let a = Double(original.pixels[p * 4 + c])
                let b = Double(generated.pixels[p * 4 + c]) - offset[c]
                let weight = c == 0 ? 0.2126 : c == 1 ? 0.7152 : 0.0722
                originalLuma[p] += a * weight; generatedLuma[p] += b * weight
                delta += abs(a - b) / 3
            }
            guard eligible[p] > 0 else { continue }
            difference += delta
            if delta <= 14 { matching[p] = 1; matches += 1 }
            if delta >= 24 { changed += 1 }
        }
        var structureCount = 0, retainedStructure = 0
        if grid.width >= 3 && grid.height >= 3 {
            for y in 1..<(grid.height - 1) { for x in 1..<(grid.width - 1) {
                let p = y * grid.width + x
                guard eligible[p] > 0, eligible[p - 1] > 0, eligible[p + 1] > 0,
                      eligible[p - grid.width] > 0, eligible[p + grid.width] > 0 else { continue }
                let ax = originalLuma[p + 1] - originalLuma[p - 1]
                let ay = originalLuma[p + grid.width] - originalLuma[p - grid.width]
                let bx = generatedLuma[p + 1] - generatedLuma[p - 1]
                let by = generatedLuma[p + grid.width] - generatedLuma[p - grid.width]
                let a2 = ax * ax + ay * ay, b2 = bx * bx + by * by
                guard a2 >= 144 else { continue }
                structureCount += 1
                // Cosine >= .85 and comparable gradient magnitude. Unlike
                // simple RGB difference, these survive a recolored old object.
                let dot = ax * bx + ay * by
                if dot > 0 && dot * dot >= 0.7225 * a2 * b2,
                   b2 >= a2 * 0.2025 && b2 <= a2 * 4.84 { retainedStructure += 1 }
            } }
        }
        // Pixel differences and fine texture miss a translucent, smoothed old
        // object: its RGB can change everywhere while its outline and large
        // folds remain recognisable. A bounded coarse edge comparison keeps
        // those structures, tolerates contrast attenuation, and ignores a
        // constant glow/tone field. Require both widespread aligned edges and
        // their signed, contrast-normalized correlation; isolated surviving
        // background lines are insufficient to veto an otherwise clean edit.
        // Only Remove demands disappearance of the old silhouette. A requested
        // replacement can legitimately share the original object's outline.
        var silhouetteCount = 0, retainedSilhouette = 0
        var gradientDot = 0.0, originalEnergy = 0.0, generatedEnergy = 0.0
        // Whole-selection averages can hide a retained torso or two legs when
        // a model changes the head and a large surrounding background. Keep
        // independent overlapping local windows; every substantial surviving
        // source structure must disappear, even if it is a minority of pixels.
        let localSide = 48, localStride = 24
        let localWidth = (grid.width + localStride - 1) / localStride
        let localHeight = (grid.height + localStride - 1) / localStride
        var localCount = [Int](repeating: 0, count: localWidth * localHeight)
        var localRetained = localCount
        var localMatching = localCount
        var localDot = [Double](repeating: 0, count: localCount.count)
        var localOriginalEnergy = localDot, localGeneratedEnergy = localDot
        if operation == .remove, grid.width >= 9, grid.height >= 9 {
            let radius = 3
            func smooth(_ input: [Double]) throws -> [Double] {
                var horizontal = input, result = input
                for y in 0..<grid.height {
                    if y.isMultiple(of: 32) { try Task.checkCancellation() }
                    for x in 0..<grid.width {
                        let lo = max(0, x - radius), hi = min(grid.width - 1, x + radius)
                        var sum = 0.0
                        for xx in lo...hi { sum += input[y * grid.width + xx] }
                        horizontal[y * grid.width + x] = sum / Double(hi - lo + 1)
                    }
                }
                for y in 0..<grid.height {
                    if y.isMultiple(of: 32) { try Task.checkCancellation() }
                    let lo = max(0, y - radius), hi = min(grid.height - 1, y + radius)
                    for x in 0..<grid.width {
                        var sum = 0.0
                        for yy in lo...hi { sum += horizontal[yy * grid.width + x] }
                        result[y * grid.width + x] = sum / Double(hi - lo + 1)
                    }
                }
                return result
            }
            let a = try smooth(originalLuma), b = try smooth(generatedLuma)
            var safe = eligible
            // The coarse stencil reaches four grid cells. Exclude its entire
            // footprint around protection/transparent source pixels, including
            // the existing three-cell interpolation guard, so arbitrary hidden
            // RGB can never change the decision or its reported measurements.
            let exclusionRadius = radius + 1 + 3
            for y in 0..<grid.height {
                if y.isMultiple(of: 8) { try Task.checkCancellation() }
                for x in 0..<grid.width where excluded[y * grid.width + x] > 0 {
                    for yy in max(0, y - exclusionRadius)...min(grid.height - 1, y + exclusionRadius) {
                        for xx in max(0, x - exclusionRadius)...min(grid.width - 1, x + exclusionRadius) {
                            safe[yy * grid.width + xx] = 0
                        }
                    }
                }
            }
            for y in 4..<(grid.height - 4) {
                if y.isMultiple(of: 32) { try Task.checkCancellation() }
                for x in 4..<(grid.width - 4) {
                    let p = y * grid.width + x
                    guard safe[p] > 0 else { continue }
                    // Neighbours may lie outside selection: that is how the
                    // original silhouette supplies evidence. Selection still
                    // determines sample centres; protection supplies none.
                    let ax = a[p + 1] - a[p - 1], ay = a[p + grid.width] - a[p - grid.width]
                    let bx = b[p + 1] - b[p - 1], by = b[p + grid.width] - b[p - grid.width]
                    let a2 = ax * ax + ay * ay, b2 = bx * bx + by * by
                    guard a2 >= 64 else { continue }
                    silhouetteCount += 1
                    let dot = ax * bx + ay * by
                    gradientDot += dot; originalEnergy += a2; generatedEnergy += b2
                    // Ten percent residual source contrast is still a visible
                    // ghost; a two-level floor excludes numerical/noise edges.
                    let survives = dot > 0 && dot * dot >= 0.7225 * a2 * b2
                        && b2 >= max(4, a2 * 0.01) && b2 <= a2 * 4.84
                    if survives { retainedSilhouette += 1 }
                    // Broad hand-painted masks can include real background
                    // texture which should remain after a clean removal. A
                    // local veto therefore needs independent source-foreground
                    // evidence against nearby unselected context. Protected or
                    // transparent context never attests that evidence.
                    var nearestBackground = Double.infinity
                    var nearestDistance = Int.max
                    for yy in stride(from: max(0, y - 64), through: min(grid.height - 1, y + 64), by: 8) {
                        for xx in stride(from: max(0, x - 64), through: min(grid.width - 1, x + 64), by: 8) {
                            let r = yy * grid.width + xx
                            guard exterior[r] > 0 else { continue }
                            let spatial = (xx - x) * (xx - x) + (yy - y) * (yy - y)
                            guard spatial <= nearestDistance else { continue }
                            var squared = 0.0
                            for c in 0..<3 {
                                let delta = Double(original.pixels[p * 4 + c]) - Double(original.pixels[r * 4 + c])
                                squared += delta * delta / 3
                            }
                            nearestBackground = spatial < nearestDistance ? squared : min(nearestBackground, squared)
                            nearestDistance = spatial
                        }
                    }
                    guard nearestBackground.isFinite, nearestBackground >= 24 * 24 else { continue }
                    for wy in max(0, y / localStride - 1)...(y / localStride) {
                        for wx in max(0, x / localStride - 1)...(x / localStride) {
                            guard x - wx * localStride < localSide, y - wy * localStride < localSide else { continue }
                            let q = wy * localWidth + wx
                            localCount[q] += 1
                            if survives { localRetained[q] += 1 }
                            if matching[p] > 0 { localMatching[q] += 1 }
                            localDot[q] += dot; localOriginalEnergy[q] += a2; localGeneratedEnergy[q] += b2
                        }
                    }
                }
            }
        }
        var largest = 0
        for start in matching.indices {
            if start.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard matching[start] > 0 else { continue }
            var queue = [start], head = 0
            matching[start] = 0
            while head < queue.count {
                if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let p = queue[head]; head += 1
                let x = p % grid.width, y = p / grid.width
                for q in [x > 0 ? p - 1 : -1, x + 1 < grid.width ? p + 1 : -1,
                          y > 0 ? p - grid.width : -1, y + 1 < grid.height ? p + grid.width : -1] where q >= 0 {
                    if matching[q] > 0 { matching[q] = 0; queue.append(q) }
                }
            }
            largest = max(largest, queue.count)
        }
        let denominator = Double(selectedCount)
        let matchFraction = Double(matches) / denominator
        let changedFraction = Double(changed) / denominator
        let retainedFraction = Double(retainedStructure) / Double(max(1, structureCount))
        let largestFraction = Double(largest) / denominator
        let silhouetteFraction = Double(retainedSilhouette) / Double(max(1, silhouetteCount))
        let silhouetteCorrelation = gradientDot / max(1, sqrt(originalEnergy * generatedEnergy))
        let metrics = ImageEditInstructionVerificationMetrics(sampledPixels: selectedCount,
            meanRGBDifference: difference / denominator, originalMatchFraction: matchFraction,
            changedFraction: changedFraction, retainedStructureFraction: retainedFraction,
            structureSampleCount: structureCount, largestUnchangedRegionFraction: largestFraction,
            silhouetteRetainedFraction: silhouetteFraction, silhouetteGradientCorrelation: silhouetteCorrelation,
            silhouetteSampleCount: silhouetteCount)
        let unchanged = matchFraction >= (operation == .remove ? 0.50 : 0.60)
            || largestFraction >= (operation == .remove ? 0.32 : 0.42)
            || changedFraction < 0.30 || metrics.isBelowUnchangedFloor
        let enoughStructure = structureCount >= max(32, selectedCount / 200)
        let enoughSilhouette = silhouetteCount >= max(32, selectedCount / 200)
        let retained = enoughStructure && (retainedFraction >= 0.78
            || (retainedFraction >= 0.55 && matchFraction >= 0.25))
        let retainedGhost = enoughSilhouette
            && silhouetteFraction >= 0.50 && silhouetteCorrelation >= 0.55
        let retainedPart = operation == .remove && localCount.indices.contains { q in
            localCount[q] >= max(48, silhouetteCount / 100)
                && Double(localRetained[q]) / Double(localCount[q]) >= 0.80
                && Double(localMatching[q]) / Double(localCount[q]) >= 0.35
                && localDot[q] / max(1, sqrt(localOriginalEnergy[q] * localGeneratedEnergy[q])) >= 0.80
        }
        // A broad selection can contain mostly unchanged background even when
        // its object is gone. For Remove alone, disappearance of both fine
        // structure and the coarse silhouette outweighs those area averages.
        // Sparse evidence never qualifies; a surviving part or ghost still
        // vetoes success independently of the whole-object fractions.
        let objectAbsent = operation == .remove && enoughStructure && enoughSilhouette
            && retainedFraction <= 0.10 && silhouetteFraction <= 0.10
            && !retainedPart && !retainedGhost
        let issue: ImageEditInstructionVerificationIssue = unchanged && !objectAbsent ? .unchangedObject
            : retained || retainedGhost || retainedPart ? .retainedObjectStructure : .passed
        return .init(accepted: issue == .passed || (operation == .replace && issue == .retainedObjectStructure),
                     issue: issue, metrics: metrics)
    }
}
