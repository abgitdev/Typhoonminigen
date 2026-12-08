import CoreGraphics
import Foundation

struct ImageEditInstructionCompositeDiagnostics: Sendable {
    let dilationPixels: Int
    let featherPixels: Int
    let adjacentChangedPixels: Int
    /// A measured, bounded constant RGB correction; never a gradient-domain solve.
    let toneCorrectionRGB: [Double]
    let haloSuppressedPixels: Int
    let textureMatchedPixels: Int
    let textureMatchMeanAbsoluteDifference: Double
    let backgroundMatchedPixels: Int
    let backgroundCorrectionRGB: [Double]
}

struct ImageEditInstructionCompositeResult: @unchecked Sendable {
    let raster: ImageEditRaster
    let mask: ImageEditMask
    let diagnostics: ImageEditInstructionCompositeDiagnostics
    /// The candidate preview and final write share this exact full-resolution alpha.
    let continuationMask: ImageEditMask?
    let boundaryRisk: Bool
}

private struct InstructionCompositeGeometry {
    let dilation: Int
    let feather: Int
    let adjacentReach: Int
    let continuationLimit: Int
    let supportLimit: Int
    init(width: Int, height: Int, softness: Int, operation: ImageEditOperation) {
        let shortSide = Double(min(width, height))
        // Native-pixel distances define both the displayed support and final alpha.
        // Connected foreground can consume one extra feather plus adjacentReach;
        // a complete feather remains beyond that bounded opaque continuation.
        dilation = min(96, max(12, Int(ceil(shortSide * 0.03))))
        feather = min(128, max(16, max(min(64, max(0, softness)), Int(ceil(shortSide * 0.045)))))
        adjacentReach = min(64, max(12, Int(ceil(shortSide * 0.025))))
        continuationLimit = dilation + adjacentReach + (operation == .remove ? 0 : feather)
        supportLimit = continuationLimit + feather
    }
}

private struct InstructionToneField {
    let tile: Int, width: Int, height: Int
    let values: [[Double]]
    func value(x: Int, y: Int, channel: Int) -> Double {
        let gx = max(0, min(Double(width - 1), (Double(x) + 0.5) / Double(tile) - 0.5))
        let gy = max(0, min(Double(height - 1), (Double(y) + 0.5) / Double(tile) - 0.5))
        let ix = Int(gx), iy = Int(gy), xx = min(width - 1, ix + 1), yy = min(height - 1, iy + 1)
        let fx = gx - Double(ix), fy = gy - Double(iy), v = values[channel]
        return (v[iy * width + ix] * (1 - fx) + v[iy * width + xx] * fx) * (1 - fy)
            + (v[yy * width + ix] * (1 - fx) + v[yy * width + xx] * fx) * fy
    }
}

extension ImageEditMask {
    /// Conditioning must surround every pixel the final compositor may write.
    /// Otherwise a model's harmless context drift can end at an opaque crop
    /// boundary and introduce a rectangular frame inside the visible matte.
    /// This is crop context only; it never broadens final edit permission.
    func instructionContextSupport(operation: ImageEditOperation = .modify) -> Self {
        guard width > 0, height > 0, values.count == width * height, !isEmpty else { return self }
        let geometry = InstructionCompositeGeometry(width: width, height: height, softness: 64, operation: operation)
        let reach = geometry.supportLimit
        let distance = instructionDistances(limit: reach + 2)
        var support = self
        for p in support.values.indices { support.values[p] = Int(distance[p]) <= reach * 3 ? 255 : 0 }
        return support
    }

    /// The masked Replace fallback needs the same bounded shape allowance as
    /// the instruction compositor. A small generic dilation would constrain
    /// the replacement to the old silhouette before compositing ever sees it.
    /// Protect and manual exclusions remain absolute denoising barriers.
    func replacementInstructionRegion(softness: Int = 16, protection: Self) -> Self {
        guard width > 0, height > 0, values.count == width * height, !isEmpty,
              protection.width == width, protection.height == height,
              protection.values.count == values.count else { return self }
        let geometry = InstructionCompositeGeometry(width: width, height: height,
            softness: softness, operation: .replace)
        let distance = instructionDistances(limit: geometry.supportLimit + 2)
        var region = self
        for p in region.values.indices {
            region.values[p] = protection.values[p] == 0
                && Int(distance[p]) <= geometry.supportLimit * 3 ? 255 : 0
        }
        return region
    }

    /// One alpha calculation for selection preview, candidate preview and final
    /// output. Candidate evidence may extend the core, never subtract from the
    /// displayed support. Distances and the smoothstep feather are computed at
    /// output resolution, without a resized binary matte.
    func instructionBlend(protection: Self, operation: ImageEditOperation, softness: Int = 16,
                          continuation: Self? = nil) -> Self {
        guard width > 0, height > 0, values.count == width * height,
              protection.width == width, protection.height == height,
              protection.values.count == values.count, !isEmpty else { return self }
        let geometry = InstructionCompositeGeometry(width: width, height: height, softness: softness, operation: operation)
        let coreLimit = geometry.continuationLimit
        let distance = instructionDistances(limit: coreLimit + 2)
        let extra = continuation.flatMap {
            $0.width == width && $0.height == height && $0.values.count == values.count ? $0 : nil
        }
        var core = self
        for p in values.indices {
            let inside = Int(distance[p]) <= geometry.dilation * 3
                || (extra?.values[p] ?? 0) > 0 && Int(distance[p]) <= coreLimit * 3
            core.values[p] = protection.values[p] == 0 && inside ? 255 : 0
        }
        return core.instructionBlend(distance: core.instructionDistances(limit: geometry.feather + 2),
            protection: protection, dilation: 0, feather: geometry.feather)
    }

    /// Material preserves the selection's shape and alpha; Replace/Add may reshape it.
    func instructionSourceObjectBlend(source: ImageEditRaster, protection: Self) throws -> Self {
        guard width == source.width, height == source.height,
              values.count == width * height, protection.width == width,
              protection.height == height, protection.values.count == values.count else {
            throw ImageEditError.invalidMask
        }
        var blend = self
        for p in blend.values.indices {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if protection.values[p] > 0 || source.pixels[p * 4 + 3] == 0 { blend.values[p] = 0 }
        }
        return blend
    }

    fileprivate func instructionBlend(distance: [UInt16], protection: Self,
                                      dilation: Int, feather: Int) -> Self {
        var result = self
        for p in values.indices {
            guard protection.values[p] == 0 else { result.values[p] = 0; continue }
            let outward = Double(distance[p]) / 3 - Double(dilation)
            if outward <= 0 { result.values[p] = 255 }
            else if outward >= Double(feather) { result.values[p] = 0 }
            else {
                let t = outward / Double(feather)
                result.values[p] = UInt8((255 * (1 - t * t * (3 - 2 * t))).rounded())
            }
        }
        return result
    }

    /// A 16-bit 3/4 chamfer transform (values are thirds of a native pixel), so
    /// wide supports are not clipped to a byte range. Frame edges are
    /// continuous, so a full-frame edit has no artificial rim.
    fileprivate func instructionDistances(limit: Int) -> [UInt16] {
        let cap = min(65_530, max(1, limit) * 3)
        var d = values.map { $0 > 0 ? UInt16(0) : UInt16(cap) }
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            var v = Int(d[p])
            if x > 0 { v = min(v, Int(d[p - 1]) + 3) }
            if y > 0 {
                v = min(v, Int(d[p - width]) + 3)
                if x > 0 { v = min(v, Int(d[p - width - 1]) + 4) }
                if x + 1 < width { v = min(v, Int(d[p - width + 1]) + 4) }
            }
            d[p] = UInt16(v)
        } }
        for y in stride(from: height - 1, through: 0, by: -1) {
            for x in stride(from: width - 1, through: 0, by: -1) {
                let p = y * width + x
                var v = Int(d[p])
                if x + 1 < width { v = min(v, Int(d[p + 1]) + 3) }
                if y + 1 < height {
                    v = min(v, Int(d[p + width]) + 3)
                    if x > 0 { v = min(v, Int(d[p + width - 1]) + 4) }
                    if x + 1 < width { v = min(v, Int(d[p + width + 1]) + 4) }
                }
                d[p] = UInt16(v)
            }
        }
        return d
    }
}

extension ImageEditRaster {
    /// The full unboxed instruction result supplies RGB directly. Poisson can
    /// pull white fabric toward its black source boundary, and an inward matte
    /// can blend the removed subject back in: neither belongs on this route.
    /// Exact source RGBA remains outside support; every source alpha is retained.
    func instructionComposite(_ candidate: CGImage, selection: ImageEditMask,
                              protection: ImageEditMask, operation: ImageEditOperation,
                              softness: Int = 16, allowToneCorrection: Bool = true,
                              recolorMatte: ImageEditMask? = nil,
                              personMatte: ImageEditMask? = nil,
                              restrictToSourceObject: Bool = false) throws -> ImageEditInstructionCompositeResult {
        guard selection.width == width, selection.height == height,
              selection.values.count == width * height,
              protection.width == width, protection.height == height,
              protection.values.count == width * height else { throw ImageEditError.invalidMask }
        guard !selection.isEmpty else { throw ImageEditError.emptyMask }
        if let recolorMatte {
            guard operation == .modify, recolorMatte.width == width, recolorMatte.height == height,
                  recolorMatte.values.count == width * height, !recolorMatte.isEmpty else { throw ImageEditError.invalidMask }
        }
        try Task.checkCancellation()
        let replacement: Self
        if candidate.width == width, candidate.height == height,
           candidate.colorSpace.map({ CFEqual($0, colorSpace) }) == true {
            replacement = try Self(candidate)
        } else {
            guard let context = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
            context.interpolationQuality = .high
            context.draw(candidate, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let converted = context.makeImage() else { throw ImageEditError.format }
            replacement = try Self(converted)
        }
        let geometry = InstructionCompositeGeometry(width: width, height: height, softness: softness, operation: operation)
        let maximumSupport = geometry.supportLimit
        let distance = selection.instructionDistances(limit: maximumSupport + 2)
        try Task.checkCancellation()
        var core = selection
        for p in core.values.indices {
            core.values[p] = protection.values[p] == 0 && Int(distance[p]) <= geometry.dilation * 3 ? 255 : 0
        }
        var adjacentChanged = 0
        if operation == .remove {
            // Grow only small, connected changes attached to the initial core:
            // strands, contact shadows and outlines. Neither global model drift
            // nor a distant changed object grants permission to rewrite a frame.
            var visited = [UInt8](repeating: 0, count: width * height)
            let reach = (geometry.dilation + geometry.adjacentReach) * 3
            let selectedCount = selection.values.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
            let componentLimit = max(64, min(width * height / 100, selectedCount / 3))
            func changed(_ p: Int) -> Bool {
                guard core.values[p] == 0, protection.values[p] == 0,
                      Int(distance[p]) <= reach, pixels[p * 4 + 3] > 0 else { return false }
                let delta = (0..<3).map { abs(Int(pixels[p * 4 + $0]) - Int(replacement.pixels[p * 4 + $0])) }
                return delta.reduce(0, +) >= 75 && (delta.max() ?? 0) >= 40
            }
            for start in core.values.indices {
                if start.isMultiple(of: 16_384) { try Task.checkCancellation() }
                guard visited[start] == 0 && changed(start) else { continue }
                var queue = [start], head = 0, attached = false
                visited[start] = 1
                while head < queue.count {
                    if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
                    let p = queue[head]; head += 1
                    let x = p % width, y = p / width
                    for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                              y > 0 ? p - width : -1, y + 1 < height ? p + width : -1] where q >= 0 {
                        if core.values[q] > 0 { attached = true }
                        else if visited[q] == 0 && changed(q) { visited[q] = 1; queue.append(q) }
                    }
                }
                if attached && queue.count <= componentLimit {
                    for p in queue { core.values[p] = 255 }
                    adjacentChanged += queue.count
                }
            }
        }
        let backgroundReach = geometry.dilation + geometry.feather + 12
        var background = operation != .remove && recolorMatte == nil ? try instructionBackgroundMatch(candidate: replacement,
            selection: selection, protection: protection, distance: distance, reach: backgroundReach,
            addition: operation == .add) : nil
        if background == nil, operation == .add, recolorMatte == nil {
            let reach = min(256, max(backgroundReach, min(width, height) / 4))
            background = try instructionBackgroundMatch(candidate: replacement, selection: selection,
                protection: protection, distance: selection.instructionDistances(limit: reach + 2),
                reach: reach, addition: true, broaderAdditionContext: true)
        }
        // Background correction is a color operation, not permission to punch
        // holes in the alpha. Foreground evidence only grows the displayed core.
        let sourceObject = restrictToSourceObject && operation == .modify && recolorMatte == nil
            ? try selection.instructionSourceObjectBlend(source: self, protection: protection).values : nil
        let foreground = operation != .remove && recolorMatte == nil
            ? try instructionContinuation(candidate: replacement, selection: selection, protection: protection,
                distance: distance, geometry: geometry, background: background, operation: operation,
                sourceObject: sourceObject) : nil
        let continuation = foreground?.core ?? core
        var blend = selection.instructionBlend(protection: protection, operation: operation,
            softness: softness, continuation: continuation)
        if let sourceObject {
            for p in blend.values.indices { blend.values[p] = min(blend.values[p], sourceObject[p]) }
        }
        let haloSuppressed = foreground?.suppressed ?? 0
        let texture = operation == .remove ? try instructionTextureContinuation(candidate: replacement,
            selection: selection, core: core, protection: protection, distance: distance,
            reach: geometry.dilation + geometry.feather) : nil
        let tone = operation == .remove && allowToneCorrection
            ? instructionTone(candidate: replacement, distance: distance, protection: protection,
                exteriorStart: maximumSupport + 2) : [0, 0, 0]
        let toneField = operation == .remove && allowToneCorrection && texture == nil
            ? try instructionToneField(candidate: replacement, selection: selection,
                protection: protection, distance: distance, exteriorStart: geometry.dilation + 2) : nil
        if let recolorMatte {
            // Hair strand coverage is an actual soft alpha matte. Expanding it
            // into an opaque generic garment core would recolor adjacent skin
            // and background; protection always wins over supplied coverage.
            blend = recolorMatte
            for p in blend.values.indices where protection.values[p] > 0 || pixels[p * 4 + 3] == 0 {
                blend.values[p] = 0
            }
        }
        if let personMatte, recolorMatte == nil, operation == .modify || operation == .replace,
           selection.overlapsPerson(personMatte) {
            // A replacement may move the silhouette. Union the candidate's
            // person outline with the source to cover both the removed edge
            // and its new position, always inside the shared bounded support.
            if let generated = try? ImageEditPersonMatte.generate(source: replacement),
               selection.overlapsPerson(generated) {
                var outline = personMatte
                for p in outline.values.indices { outline.values[p] = max(outline.values[p], generated.values[p]) }
                blend = try selection.personRefinedSupport(source: self, protection: protection,
                    support: blend, person: outline, hair: false)
            }
        }
        try Task.checkCancellation()
        var result = self, textureMatched = 0, backgroundMatched = 0
        for p in blend.values.indices {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard blend.values[p] > 0 else { continue }
            let alpha = Double(blend.values[p]) / 255
            var backgroundWeight = 0.0
            if let background {
                var squared = 0.0
                for channel in 0..<3 {
                    let delta = Double(replacement.pixels[p * 4 + channel]) - background.candidateRGB[channel]
                    squared += delta * delta
                }
                let t = min(1, max(0, (sqrt(squared / 3) - 16) / 20))
                backgroundWeight = 1 - t * t * (3 - 2 * t)
                if backgroundWeight > 0 { backgroundMatched += 1 }
            }
            var donor: Int?
            if let texture {
                let x = p % width + texture.dx, y = p / width + texture.dy
                if x >= 0, x < width, y >= 0, y < height {
                    let q = y * width + x
                    // A donor may never contain the old object, protection or
                    // transparent RGB, even at the outward fade's far corner.
                    if selection.values[q] == 0 && protection.values[q] == 0 && pixels[q * 4 + 3] == 255 &&
                       (0..<3).allSatisfy({ abs(Double(pixels[q * 4 + $0]) - texture.means[$0]) <= texture.deviations[$0] * 4 + 6 }) { donor = q }
                }
                if donor != nil { textureMatched += 1 }
            }
            for c in 0..<3 {
                var value: Double
                if texture != nil {
                    value = Double(pixels[(donor ?? p) * 4 + c])
                } else {
                    let correction = toneField?.value(x: p % width, y: p / width, channel: c) ?? tone[c]
                    value = max(0, min(255, Double(replacement.pixels[p * 4 + c]) + correction
                        + backgroundWeight * (background?.correction[c] ?? 0)))
                    if let foreground {
                        let keep = Double(foreground.candidateWeight[p]) / 255
                        value = Double(pixels[p * 4 + c]) * (1 - keep) + value * keep
                    }
                }
                result.pixels[p * 4 + c] = UInt8((Double(pixels[p * 4 + c]) * (1 - alpha) + value * alpha).rounded())
            }
        }
        let boundary = foreground.map {
            instructionBoundaryEvidence(candidate: replacement, final: result, blend: blend,
                protection: protection, distance: distance, geometry: geometry,
                coherent: $0.coherent, possibleOverflow: $0.boundaryRisk)
        } ?? false
        return ImageEditInstructionCompositeResult(raster: result, mask: blend,
            diagnostics: .init(dilationPixels: recolorMatte != nil || sourceObject != nil ? 0 : geometry.dilation,
                featherPixels: recolorMatte != nil || sourceObject != nil ? 0 : geometry.feather,
                adjacentChangedPixels: adjacentChanged, toneCorrectionRGB: tone,
                haloSuppressedPixels: haloSuppressed, textureMatchedPixels: textureMatched,
                textureMatchMeanAbsoluteDifference: texture?.error ?? 0,
                backgroundMatchedPixels: backgroundMatched, backgroundCorrectionRGB: background?.correction ?? [0, 0, 0]),
            continuationMask: recolorMatte == nil && sourceObject == nil ? continuation : nil,
            boundaryRisk: boundary)
    }

    /// Interpolate only a measured, smooth context tone residual. The source
    /// object never supplies samples: its hole is filled from nearby exterior
    /// measurements. This corrects a model-wide warm/bright cast before it is
    /// confined to the removal silhouette, which otherwise creates a tone blob.
    /// It preserves generated texture and geometry; this is not image Poisson.
    private func instructionToneField(candidate: Self, selection: ImageEditMask,
        protection: ImageEditMask, distance: [UInt16], exteriorStart: Int) throws -> InstructionToneField? {
        let tile = max(16, (max(width, height) + 63) / 64)
        let gw = (width + tile - 1) / tile, gh = (height + tile - 1) / tile
        let step = max(1, tile / 8), cells = gw * gh
        var measured = [UInt8](repeating: 0, count: cells)
        var fields = [[Double]](repeating: [Double](repeating: 0, count: cells), count: 3)
        var stableCells = 0, shiftedCells = 0
        for yy in 0..<gh {
            try Task.checkCancellation()
            for xx in 0..<gw {
                var deltas = [[Int]](repeating: [], count: 3)
                var possible = 0
                for y in stride(from: yy * tile, to: min(height, (yy + 1) * tile), by: step) {
                    for x in stride(from: xx * tile, to: min(width, (xx + 1) * tile), by: step) {
                        possible += 1
                        let p = y * width + x
                        guard selection.values[p] == 0, protection.values[p] == 0,
                              Int(distance[p]) >= exteriorStart * 3,
                              pixels[p * 4 + 3] == 255, candidate.pixels[p * 4 + 3] == 255 else { continue }
                        for c in 0..<3 { deltas[c].append(Int(pixels[p * 4 + c]) - Int(candidate.pixels[p * 4 + c])) }
                    }
                }
                guard deltas[0].count >= 16, deltas[0].count * 2 >= possible else { continue }
                var medians = [Double](), stable = true
                for c in 0..<3 {
                    deltas[c].sort()
                    let median = deltas[c][deltas[c].count / 2]
                    let deviations = deltas[c].map { abs($0 - median) }.sorted()
                    if deviations[deviations.count / 2] > 8 || abs(median) > 96 { stable = false }
                    medians.append(Double(median))
                }
                guard stable else { continue }
                let p = yy * gw + xx
                measured[p] = 1; stableCells += 1
                if medians.map(abs).max()! >= 6 { shiftedCells += 1 }
                for c in 0..<3 { fields[c][p] = medians[c] }
            }
        }
        guard stableCells >= 16, shiftedCells >= max(8, stableCells / 20) else { return nil }
        // Pinned exterior samples define a harmonic low-frequency tone field.
        // Unknown object cells read neighbours only, never selected source RGB.
        for c in 0..<3 {
            let mean = fields[c].reduce(0, +) / Double(stableCells)
            for p in measured.indices where measured[p] == 0 { fields[c][p] = mean }
            for iteration in 0..<240 {
                if iteration.isMultiple(of: 16) { try Task.checkCancellation() }
                var largest = 0.0
                for parity in 0...1 { for y in 0..<gh { for x in 0..<gw where (x + y) % 2 == parity {
                    let p = y * gw + x
                    guard measured[p] == 0 else { continue }
                    var sum = 0.0, neighbours = 0
                    if x > 0 { sum += fields[c][p - 1]; neighbours += 1 }
                    if x + 1 < gw { sum += fields[c][p + 1]; neighbours += 1 }
                    if y > 0 { sum += fields[c][p - gw]; neighbours += 1 }
                    if y + 1 < gh { sum += fields[c][p + gw]; neighbours += 1 }
                    let value = sum / Double(max(1, neighbours))
                    largest = max(largest, abs(value - fields[c][p])); fields[c][p] = value
                } } }
                if largest < 0.02 { break }
            }
        }
        return .init(tile: tile, width: gw, height: gh, values: fields)
    }

    /// Hysteresis on changed, connected foreground controls bounded growth.
    /// Coherent backdrop changes retain their old RGB protection independently
    /// of alpha. In particular, weak regions enclosed by foreground cannot be
    /// flooded from exterior backdrop and keep their complete candidate RGB.
    private func instructionContinuation(candidate: Self, selection: ImageEditMask,
        protection: ImageEditMask, distance: [UInt16], geometry: InstructionCompositeGeometry,
        background: (sourceRGB: [Double], candidateRGB: [Double], correction: [Double])?,
        operation: ImageEditOperation, sourceObject: [UInt8]? = nil) throws
        -> (core: ImageEditMask, candidateWeight: [UInt8], boundaryRisk: Bool, suppressed: Int, coherent: [UInt8]) {
        let count = width * height
        let coreLimit = geometry.continuationLimit
        let supportLimit = coreLimit + geometry.feather
        var eligible = [UInt8](repeating: 0, count: count)
        var surfaceSeed = [UInt8](repeating: 0, count: count)
        var weak = [UInt8](repeating: 0, count: count)
        var weight = [UInt8](repeating: 255, count: count)
        var delta = [UInt8](repeating: 0, count: count)
        // A globally coherent flat cast is not evidence of a new silhouette.
        // Read only exterior pairs; never infer this from selected source RGB.
        var exterior = [[Int]](repeating: [], count: 3)
        var exteriorRGB = exterior
        let sampleStep = max(1, Int(sqrt(Double(count) / 8192)))
        for p in stride(from: 0, to: count, by: sampleStep) where selection.values[p] == 0
            && protection.values[p] == 0 && Int(distance[p]) > supportLimit * 3
            && pixels[p * 4 + 3] == 255 && candidate.pixels[p * 4 + 3] == 255 {
            for c in 0..<3 {
                exterior[c].append(Int(candidate.pixels[p * 4 + c]) - Int(pixels[p * 4 + c]))
                exteriorRGB[c].append(Int(candidate.pixels[p * 4 + c]))
            }
        }
        var globalCast: [Int]?, flatExteriorRGB: [Int]?
        if exterior[0].count >= 64 {
            let medians = exterior.map { $0.sorted()[$0.count / 2] }
            if (0..<3).allSatisfy({ c in exterior[c].filter { abs($0 - medians[c]) <= 4 }.count * 10 >= exterior[c].count * 9 }) {
                globalCast = medians
            }
            let colors = exteriorRGB.map { $0.sorted()[$0.count / 2] }
            if (0..<3).allSatisfy({ c in exteriorRGB[c].filter { abs($0 - colors[c]) <= 8 }.count * 10 >= exteriorRGB[c].count * 9 }) {
                flatExteriorRGB = colors
            }
        }
        if exterior[0].count < 64 {
            // On a small canvas the bounded support can cover the entire frame.
            // Unchanged unselected pairs can still prove a flat backdrop; no
            // selected source object supplies this fallback evidence.
            var paired = [[Int]](repeating: [], count: 3), possible = 0
            for p in stride(from: 0, to: count, by: sampleStep) where selection.values[p] == 0
                && protection.values[p] == 0 && pixels[p * 4 + 3] == 255 && candidate.pixels[p * 4 + 3] == 255 {
                possible += 1
                if (0..<3).allSatisfy({ abs(Int(candidate.pixels[p * 4 + $0]) - Int(pixels[p * 4 + $0])) <= 8 }) {
                    for c in 0..<3 { paired[c].append(Int(candidate.pixels[p * 4 + c])) }
                }
            }
            if paired[0].count >= 64 && paired[0].count * 2 >= possible {
                let colors = paired.map { $0.sorted()[$0.count / 2] }
                if (0..<3).allSatisfy({ c in paired[c].filter { abs($0 - colors[c]) <= 8 }.count * 10 >= paired[c].count * 9 }) {
                    flatExteriorRGB = colors
                }
            }
        }
        for p in 0..<count {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard protection.values[p] == 0, pixels[p * 4 + 3] > 0,
                  candidate.pixels[p * 4 + 3] > 0 else { continue }
            let rgb = (0..<3).map { Double(candidate.pixels[p * 4 + $0]) }
            let change = (0..<3).map { Int(candidate.pixels[p * 4 + $0]) - Int(pixels[p * 4 + $0]) }
            let magnitude = change.map(abs).max() ?? 0
            delta[p] = UInt8(magnitude)
            var backgroundWeight = 0.0, foreground = magnitude >= 24
            var newSurface = foreground && !(flatExteriorRGB.map { color in
                (0..<3).allSatisfy { abs(Int(rgb[$0]) - color[$0]) <= 16 }
            } ?? false)
            if let background {
                let residual = sqrt(zip(rgb, background.candidateRGB).map { pow($0.0 - $0.1, 2) }.reduce(0, +) / 3)
                let t = min(1, max(0, (residual - 16) / 20))
                backgroundWeight = 1 - t * t * (3 - 2 * t)
                let mean = rgb.reduce(0, +) / 3, bg = background.candidateRGB
                let chroma = rgb.max()! - rgb.min()!, bgChroma = bg.max()! - bg.min()!
                let neutral = operation == .add && bgChroma - chroma >= 25
                    && chroma / max(1, rgb.max()!) <= bgChroma / max(1, bg.max()!) - 0.10
                // Diffuse same-hue shadows retain the normal geometric fade.
                foreground = residual >= 36 && (mean >= bg.reduce(0, +) / 3 + 25
                    || chroma - bgChroma >= 25 || neutral)
                newSurface = foreground
                // A disappearing source contour also needs complete coverage.
                if operation != .add {
                    let oldResidual = sqrt((0..<3).map { pow(Double(pixels[p * 4 + $0]) - background.sourceRGB[$0], 2) }.reduce(0, +) / 3)
                    foreground = foreground || oldResidual >= 36 && magnitude >= 24
                }
            }
            let correctedDelta = (0..<3).map {
                abs(Double(change[$0]) + backgroundWeight * (background?.correction[$0] ?? 0))
            }.max() ?? 0
            weak[p] = correctedDelta <= 24 ? 1 : 0
            var drift = false
            if selection.values[p] == 0 && magnitude > 0 {
                if let globalCast, globalCast.map(abs).max()! > 0,
                   (0..<3).allSatisfy({ abs(change[$0] - globalCast[$0]) <= 4 }) { drift = true }
                if !drift && background == nil && magnitude >= 8 {
                    // Texture-preserving paired changes prove a local cast even
                    // in a heterogeneous scene. A new solid object destroys that
                    // source texture, so it cannot satisfy this evidence.
                    let x = p % width, y = p / width
                    var correlated = 0
                    for dy in [-4, 0, 4] { for dx in [-4, 0, 4] where dx != 0 || dy != 0 {
                        let xx = x + dx, yy = y + dy
                        guard xx >= 0, yy >= 0, xx < width, yy < height else { continue }
                        let q = yy * width + xx
                        guard selection.values[q] == 0, protection.values[q] == 0 else { continue }
                        let contrast = (0..<3).map { abs(Int(pixels[q * 4 + $0]) - Int(pixels[p * 4 + $0])) }.max()!
                        if contrast >= 32 && (0..<3).allSatisfy({ c in
                            abs(Int(candidate.pixels[q * 4 + c]) - Int(pixels[q * 4 + c]) - change[c]) <= 12
                        }) { correlated += 1 }
                    } }
                    drift = correlated >= 3
                }
            }
            if drift { weight[p] = 0; weak[p] = 1 }
            if !drift && (foreground || background == nil && magnitude >= 12) { eligible[p] = 1 }
            if !drift && newSurface { surfaceSeed[p] = 1 }
        }
        // Close only tiny gaps in foreground evidence before connectivity.
        // A highlight or near-original-color stripe through an otherwise solid
        // generated object is not a channel of backdrop. Two native pixels
        // bridge a three-pixel strip without joining distant candidate islands.
        var evidence = ImageEditMask(width: width, height: height)
        evidence.values = eligible
        let gapRadius = 2
        let outward = evidence.instructionDistances(limit: gapRadius + 2)
        var inverse = evidence
        for p in 0..<count { inverse.values[p] = Int(outward[p]) <= gapRadius * 3 ? 0 : 255 }
        let inward = inverse.instructionDistances(limit: gapRadius + 2)
        for p in 0..<count where protection.values[p] == 0 && Int(inward[p]) > gapRadius * 3 {
            eligible[p] = 1
        }
        // Follow the candidate surface across weak-difference regions of any
        // width. Every pixel must agree with its original strong seed, so a
        // gradual color walk cannot leak into an unrelated backdrop. Proven
        // drift and protection remain barriers. This also repairs strip ends
        // at the silhouette that a rounded morphological close cannot cover.
        do {
            var anchors = [Int32](repeating: -1, count: count), queue = [Int]()
            // An erased old contour remains eligible for candidate coverage,
            // but cannot seed a flood into identical, unchanged backdrop.
            for p in 0..<count where eligible[p] > 0 && surfaceSeed[p] > 0 {
                anchors[p] = Int32(p); queue.append(p)
            }
            var head = 0
            while head < queue.count {
                if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let p = queue[head]; head += 1
                let anchor = Int(anchors[p]), x = p % width, y = p / width
                for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                          y > 0 ? p - width : -1, y + 1 < height ? p + width : -1]
                    where q >= 0 && anchors[q] < 0 && weak[q] > 0 && weight[q] > 0
                        && protection.values[q] == 0 {
                    if (0..<3).allSatisfy({
                        abs(Int(candidate.pixels[q * 4 + $0]) - Int(candidate.pixels[anchor * 4 + $0])) <= 12
                    }) {
                        anchors[q] = anchors[p]; eligible[q] = 1; queue.append(q)
                    }
                }
            }
        }
        var core = ImageEditMask(width: width, height: height)
        var coherent = [UInt8](repeating: 0, count: count)
        var visited = [UInt8](repeating: 0, count: count), boundaryRisk = false
        for start in 0..<count where eligible[start] > 0 && visited[start] == 0 {
            if start.isMultiple(of: 16_384) { try Task.checkCancellation() }
            var queue = [start], head = 0, attached = false, strong = false
            visited[start] = 1
            while head < queue.count {
                if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let p = queue[head]; head += 1
                if selection.values[p] > 0 { attached = true }
                if delta[p] >= 24 { strong = true }
                let x = p % width, y = p / width
                for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                          y > 0 ? p - width : -1, y + 1 < height ? p + width : -1]
                    where q >= 0 && eligible[q] > 0 && visited[q] == 0 {
                    visited[q] = 1; queue.append(q)
                }
            }
            if attached && strong {
                for p in queue {
                    coherent[p] = 1
                    weight[p] = 255
                    if Int(distance[p]) <= coreLimit * 3 { core.values[p] = 255 }
                    else { boundaryRisk = true }
                    // Strong foreground and its enclosed weak regions always
                    // retain candidate RGB; no per-pixel difference threshold.
                    weak[p] = 0
                }
            } else {
                for p in queue where selection.values[p] == 0 { weight[p] = 0 }
            }
        }
        // Fill enclosed candidate regions before backdrop correction, including
        // holes beyond the raw selection. Exterior means reachable from the
        // image boundary, not merely an unselected pixel inside the new object.
        visited = [UInt8](repeating: 0, count: count)
        var queue = [Int]()
        for p in 0..<count where coherent[p] == 0
            && (p < width || p >= count - width || p % width == 0 || p % width == width - 1) {
            visited[p] = 1; queue.append(p)
        }
        var head = 0
        while head < queue.count {
            if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let p = queue[head]; head += 1
            let x = p % width, y = p / width
            for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                      y > 0 ? p - width : -1, y + 1 < height ? p + width : -1]
                where q >= 0 && coherent[q] == 0 && visited[q] == 0 {
                visited[q] = 1; queue.append(q)
            }
        }
        for p in 0..<count where visited[p] == 0 && protection.values[p] == 0 {
            weak[p] = 0; weight[p] = 255
            if Int(distance[p]) <= coreLimit * 3 { core.values[p] = 255 }
        }
        // The remaining soft color attenuation only affects connected exterior
        // backdrop. The alpha itself is always the shared distance feather.
        queue.removeAll(keepingCapacity: true)
        for p in 0..<count where weak[p] > 0 && visited[p] > 0 && selection.values[p] == 0
            && protection.values[p] == 0 { queue.append(p) }
        visited = [UInt8](repeating: 0, count: count)
        for p in queue { visited[p] = 1 }
        head = 0
        while head < queue.count {
            if head.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let p = queue[head]; head += 1
            if operation == .replace || operation == .add {
                let t = min(1, max(0, Double(Int(delta[p]) - 12) / 12))
                weight[p] = min(weight[p], UInt8((255 * t * t * (3 - 2 * t)).rounded()))
            }
            let x = p % width, y = p / width
            for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                      y > 0 ? p - width : -1, y + 1 < height ? p + width : -1]
                where q >= 0 && weak[q] > 0 && protection.values[q] == 0 && visited[q] == 0 {
                visited[q] = 1; queue.append(q)
            }
        }
        if let sourceObject {
            // Closing cannot cross Material's selected boundary.
            for p in 0..<count where sourceObject[p] == 0 {
                core.values[p] = 0; weight[p] = 0; coherent[p] = 0
            }
        }
        return (core, weight, boundaryRisk, weight.filter { $0 < 255 }.count, coherent)
    }

    /// A component crossing the opaque growth cap is only a possibility, not
    /// a visible truncation. Inspect the actual composite where the cap's final
    /// feather attenuates that component. Require a strong RGB change and a
    /// contiguous stretch of meaningful native-pixel length. Weak context drift,
    /// isolated texture specks, protection and natural image edges do not warn.
    private func instructionBoundaryEvidence(candidate: Self, final: Self, blend: ImageEditMask,
        protection: ImageEditMask, distance: [UInt16], geometry: InstructionCompositeGeometry,
        coherent: [UInt8], possibleOverflow: Bool) -> Bool {
        guard possibleOverflow else { return false }
        let count = width * height
        let bandStart = geometry.continuationLimit + geometry.feather / 2
        let bandEnd = geometry.continuationLimit + geometry.feather * 3 / 4
        let minimumSpan = max(12, Int(ceil(Double(min(width, height)) * 0.05)))
        let sampleRadius = min(6, max(1, Int(ceil(Double(min(width, height)) / 256))))
        let minimumPixels = minimumSpan * max(2, (bandEnd - bandStart) / 2)
        var evidence = [UInt8](repeating: 0, count: count)
        for p in 0..<count where coherent[p] > 0 && protection.values[p] == 0
            && Int(distance[p]) >= bandStart * 3 && Int(distance[p]) <= bandEnd * 3
            && blend.values[p] > 0 && blend.values[p] <= 128 {
            var change = 0, difference = 0, maximumChange = 0, maximumDifference = 0
            for c in 0..<3 {
                let a = abs(Int(candidate.pixels[p * 4 + c]) - Int(pixels[p * 4 + c]))
                let b = abs(Int(candidate.pixels[p * 4 + c]) - Int(final.pixels[p * 4 + c]))
                change += a; difference += b
                maximumChange = max(maximumChange, a); maximumDifference = max(maximumDifference, b)
            }
            guard maximumChange >= 48 && change >= 90 && maximumDifference >= 24 && difference >= 45 else { continue }
            // A displaced highlight or a few regenerated texture grains can
            // have a large per-pixel delta without clipping a new surface.
            // Opposing differences cancel when averaged over a small native
            // neighbourhood; a genuinely changed surface remains strong.
            let x = p % width, y = p / width
            var changes = [Int](repeating: 0, count: 3), samples = 0
            for yy in max(0, y - sampleRadius)...min(height - 1, y + sampleRadius) {
                for xx in max(0, x - sampleRadius)...min(width - 1, x + sampleRadius) {
                    let q = yy * width + xx
                    guard protection.values[q] == 0, pixels[q * 4 + 3] > 0,
                          candidate.pixels[q * 4 + 3] > 0 else { continue }
                    samples += 1
                    for c in 0..<3 { changes[c] += Int(candidate.pixels[q * 4 + c]) - Int(pixels[q * 4 + c]) }
                }
            }
            if samples > 0 && changes.map(abs).max()! >= 48 * samples
                && changes.map(abs).reduce(0, +) >= 90 * samples { evidence[p] = 1 }
        }
        for start in 0..<count where evidence[start] == 1 {
            var queue = [start], head = 0
            evidence[start] = 0
            var minX = start % width, maxX = minX, minY = start / width, maxY = minY
            while head < queue.count {
                let p = queue[head]; head += 1
                let x = p % width, y = p / width
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for yy in max(0, y - 1)...min(height - 1, y + 1) {
                    for xx in max(0, x - 1)...min(width - 1, x + 1) {
                        let q = yy * width + xx
                        if evidence[q] == 1 { evidence[q] = 0; queue.append(q) }
                    }
                }
            }
            let span = max(maxX - minX + 1, maxY - minY + 1)
            if span >= minimumSpan && queue.count >= minimumPixels { return true }
        }
        return false
    }

    /// Measure the two backgrounds on a nearby unselected ring. A robust trim
    /// excludes the new subject, existing neighbours and shadows. Only a dense,
    /// low-contrast ring permits this correction; complex natural scenery keeps
    /// its candidate untouched. Foreground colours/folds are never tone matched.
    private func instructionBackgroundMatch(candidate: Self, selection: ImageEditMask,
        protection: ImageEditMask, distance: [UInt16], reach: Int, addition: Bool,
        broaderAdditionContext: Bool = false) throws
        -> (sourceRGB: [Double], candidateRGB: [Double], correction: [Double])? {
        let step = max(2, Int(ceil(sqrt(Double(width * height) / 32_768))))
        var samples = [Int](), originals = [[Int]](repeating: [], count: 3), generated = originals
        for y in Swift.stride(from: 0, to: height, by: step) {
            if y.isMultiple(of: 64) { try Task.checkCancellation() }
            for x in Swift.stride(from: 0, to: width, by: step) {
                let p = y * width + x
                guard selection.values[p] == 0, protection.values[p] == 0, pixels[p * 4 + 3] == 255,
                      distance[p] >= 24, Int(distance[p]) <= reach * 3 else { continue }
                samples.append(p)
                for c in 0..<3 { originals[c].append(Int(pixels[p * 4 + c])); generated[c].append(Int(candidate.pixels[p * 4 + c])) }
            }
        }
        guard samples.count >= 128 else { return nil }
        var sourceMedian = [Double](), candidateMedian = [Double]()
        for c in 0..<3 {
            originals[c].sort(); generated[c].sort()
            sourceMedian.append(Double(originals[c][samples.count / 2])); candidateMedian.append(Double(generated[c][samples.count / 2]))
        }
        var matched = [Int](), sum = [Double](repeating: 0, count: 3), squared = sum, residuals = originals.map { _ in [Int]() }
        for p in samples {
            if (0..<3).allSatisfy({ abs(Double(pixels[p * 4 + $0]) - sourceMedian[$0]) <= 20 &&
                                  abs(Double(candidate.pixels[p * 4 + $0]) - candidateMedian[$0]) <= 20 }) {
                matched.append(p)
                for c in 0..<3 {
                    let value = Double(pixels[p * 4 + c]); sum[c] += value; squared[c] += value * value
                    residuals[c].append(Int(pixels[p * 4 + c]) - Int(candidate.pixels[p * 4 + c]))
                }
            }
        }
        guard matched.count >= 128, matched.count * 2 >= samples.count else { return nil }
        let deviation = (0..<3).map { sqrt(max(0, squared[$0] / Double(matched.count) - pow(sum[$0] / Double(matched.count), 2))) }
        guard (broaderAdditionContext || (deviation.max() ?? 0) >= 1), (deviation.max() ?? 0) <= 14 else { return nil }
        var correction = [Double]()
        for c in 0..<3 { residuals[c].sort(); correction.append(Double(residuals[c][matched.count / 2])) }
        let maximumCorrection = correction.map(abs).max() ?? 0
        if maximumCorrection > 24 || broaderAdditionContext {
            // A coherent studio backdrop can move farther than the ordinary
            // small-tone bound. Add has no original object to erase, so admit
            // only a tightly paired exterior offset, with the same dense,
            // low-contrast context proof. This enables background suppression;
            // the new foreground retains its candidate RGB.
            guard addition, maximumCorrection <= 48 else { return nil }
            for c in 0..<3 {
                let deviations = residuals[c].map { abs(Double($0) - correction[c]) }.sorted()
                guard deviations[deviations.count / 2] <= 4 else { return nil }
            }
        }
        if broaderAdditionContext {
            // The dense matched cluster, rather than occluding new subjects,
            // supplies the backdrop used to classify neutral dark hair.
            candidateMedian = (0..<3).map { c in matched.map { Int(candidate.pixels[$0 * 4 + c]) }.sorted()[matched.count / 2] }
                .map(Double.init)
        }
        return (sourceMedian, candidateMedian, correction)
    }

    /// A model can remove an object yet invent a different wood/fabric grain.
    /// A second pass is safe only when the *unselected* source ring proves a
    /// low-contrast repeating texture. Search bounded translations, validating
    /// their complete opaque donor core; never read selected-source RGB. Strong
    /// scene structure, nonstationary backgrounds and weak matches keep the
    /// model's fill. This is deliberately stricter than general patch filling.
    private func instructionTextureContinuation(candidate: Self, selection: ImageEditMask,
        core: ImageEditMask, protection: ImageEditMask, distance: [UInt16], reach: Int) throws
        -> (dx: Int, dy: Int, error: Double, means: [Double], deviations: [Double])? {
        guard let bounds = core.pixelBounds, bounds[2] * bounds[3] < width * height / 2 else { return nil }
        var ring = [Int]()
        let sampleStep = max(2, Int(ceil(sqrt(Double(width * height) / 32_768))))
        for y in stride(from: 0, to: height, by: sampleStep) {
            if y.isMultiple(of: 64) { try Task.checkCancellation() }
            for x in stride(from: 0, to: width, by: sampleStep) {
                let p = y * width + x
                if distance[p] >= 12 && Int(distance[p]) <= reach * 3 && protection.values[p] == 0 && pixels[p * 4 + 3] == 255 {
                    ring.append(p)
                }
            }
        }
        guard ring.count >= 128 else { return nil }
        let stride = max(1, (ring.count + 511) / 512)
        ring = Swift.stride(from: 0, to: ring.count, by: stride).map { ring[$0] }
        var means = [Double](repeating: 0, count: 3), variances = means, candidateError = 0.0
        for p in ring { for c in 0..<3 {
            let value = Double(pixels[p * 4 + c]); means[c] += value; variances[c] += value * value
            candidateError += abs(value - Double(candidate.pixels[p * 4 + c]))
        } }
        for c in 0..<3 {
            means[c] /= Double(ring.count)
            variances[c] = sqrt(max(0, variances[c] / Double(ring.count) - means[c] * means[c]))
        }
        candidateError /= Double(ring.count * 3)
        guard candidateError >= 8, (variances.max() ?? 0) <= 20,
              (variances.max() ?? 0) >= 2 else { return nil }

        // Conservatively occupied 8px tiles make donor rectangle rejection O(1)
        // with a small integral table, rather than a 16MP per-pixel Int table.
        let tile = 8, gw = (width + tile - 1) / tile, gh = (height + tile - 1) / tile
        var occupied = [Int](repeating: 0, count: gw * gh)
        for p in selection.values.indices {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if selection.values[p] > 0 || protection.values[p] > 0 || pixels[p * 4 + 3] != 255 {
                occupied[(p / width / tile) * gw + p % width / tile] = 1
            }
        }
        var integral = [Int](repeating: 0, count: (gw + 1) * (gh + 1))
        for y in 0..<gh { for x in 0..<gw {
            let p = (y + 1) * (gw + 1) + x + 1
            integral[p] = occupied[y * gw + x] + integral[p - 1] + integral[p - gw - 1] - integral[p - gw - 2]
        } }
        func validDonor(_ dx: Int, _ dy: Int) -> Bool {
            let left = bounds[0] + dx, top = bounds[1] + dy
            let right = left + bounds[2], bottom = top + bounds[3]
            guard left >= 0, top >= 0, right <= width, bottom <= height else { return false }
            let x0 = left / tile, y0 = top / tile, x1 = (right + tile - 1) / tile, y1 = (bottom + tile - 1) / tile
            return integral[y1 * (gw + 1) + x1] - integral[y0 * (gw + 1) + x1]
                - integral[y1 * (gw + 1) + x0] + integral[y0 * (gw + 1) + x0] == 0
        }
        let limitX = min(width - 1, bounds[2] * 2), limitY = min(height - 1, bounds[3] * 2)
        let searchStep = max(8, max(limitX, limitY) / 80)
        var best: (dx: Int, dy: Int, error: Double)?
        func matchError(_ dx: Int, _ dy: Int) -> Double? {
            guard validDonor(dx, dy) else { return nil }
            var error = 0.0, count = 0
            for p in ring {
                let x = p % width + dx, y = p / width + dy
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let q = y * width + x
                guard selection.values[q] == 0, protection.values[q] == 0, pixels[q * 4 + 3] == 255 else { continue }
                for c in 0..<3 { error += Double(abs(Int(pixels[p * 4 + c]) - Int(pixels[q * 4 + c]))) }
                count += 1
            }
            guard count >= ring.count * 9 / 10 else { return nil }
            return error / Double(count * 3)
        }
        for dy in Swift.stride(from: -limitY, through: limitY, by: searchStep) {
            try Task.checkCancellation()
            for dx in Swift.stride(from: -limitX, through: limitX, by: searchStep) {
                guard validDonor(dx, dy) else { continue }
                guard let error = matchError(dx, dy) else { continue }
                if best == nil || error < best!.error { best = (dx, dy, error) }
            }
        }
        if let coarse = best, coarse.error <= 4 {
            for dy in (coarse.dy - searchStep)...(coarse.dy + searchStep) {
                try Task.checkCancellation()
                for dx in (coarse.dx - searchStep)...(coarse.dx + searchStep) {
                    guard abs(dx) <= limitX, abs(dy) <= limitY, let error = matchError(dx, dy), error < best!.error else { continue }
                    best = (dx, dy, error)
                }
            }
        }
        guard let best, best.error <= 1.75 else { return nil }
        // Ring agreement alone cannot authorize copying an unrelated object in
        // the donor's interior. Require every core sample to share the measured
        // stationary background's colour range as well as its mask permission.
        for p in core.values.indices where core.values[p] > 0 {
            if p.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let q = (p / width + best.dy) * width + p % width + best.dx
            for c in 0..<3 where abs(Double(pixels[q * 4 + c]) - means[c]) > variances[c] * 4 + 6 { return nil }
        }
        return (best.dx, best.dy, best.error, means, variances)
    }

    private func instructionTone(candidate: Self, distance: [UInt16], protection: ImageEditMask,
                                 exteriorStart: Int) -> [Double] {
        let step = max(1, Int(ceil(sqrt(Double(width * height) / 65_536))))
        var residuals = [[Int]](repeating: [], count: 3)
        for y in stride(from: 1, to: height - 1, by: step) {
            for x in stride(from: 1, to: width - 1, by: step) {
                let p = y * width + x
                guard Int(distance[p]) >= exteriorStart * 3, protection.values[p] == 0,
                      pixels[p * 4 + 3] == 255 else { continue }
                let delta = (0..<3).map { Int(pixels[p * 4 + $0]) - Int(candidate.pixels[p * 4 + $0]) }
                for c in 0..<3 { residuals[c].append(delta[c]) }
            }
        }
        let samples = residuals[0].count
        guard samples >= 128 else { return [0, 0, 0] }
        var medians = [Double]()
        for c in 0..<3 { residuals[c].sort(); medians.append(Double(residuals[c][samples / 2])) }
        var coherent = 0
        for y in stride(from: 1, to: height - 1, by: step) {
            for x in stride(from: 1, to: width - 1, by: step) {
                let p = y * width + x
                guard Int(distance[p]) >= exteriorStart * 3, protection.values[p] == 0,
                      pixels[p * 4 + 3] == 255 else { continue }
                if (0..<3).allSatisfy({ abs(Double(Int(pixels[p * 4 + $0]) - Int(candidate.pixels[p * 4 + $0])) - medians[$0]) <= 5 }) {
                    coherent += 1
                }
            }
        }
        let magnitude = medians.map(abs).max() ?? 0
        let measuredGlobalShift = magnitude >= 2 && magnitude <= 12 && Double(coherent) / Double(samples) >= 0.75
        return measuredGlobalShift ? medians.map { min(8, max(-8, $0)) } : [0, 0, 0]
    }
}
