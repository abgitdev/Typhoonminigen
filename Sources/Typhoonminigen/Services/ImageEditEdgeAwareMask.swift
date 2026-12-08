extension ImageEditMask {
    /// A bounded trimap refinement for reference-instruction garment edits.
    /// The mask describes replacement coverage, rather than garment opacity:
    /// mixing a literal alpha with the old black garment would retain a fringe.
    /// Native-resolution RGB foreground/background estimates identify partially
    /// covered edge pixels; a luminance-guided filter softens their outer limit.
    /// Explicit Protect and manual subtraction must both be in `protection`.
    /// The caller displays this returned support before generating a preview.
    func edgeAwareRecolorMask(source: ImageEditRaster, protection: Self, radius: Int = 4) throws -> Self {
        guard width == source.width, height == source.height,
              values.count == width * height,
              protection.width == width, protection.height == height,
              protection.values.count == values.count else { throw ImageEditError.invalidMask }
        guard let bounds = pixelBounds else { return self }
        let radius = min(8, max(0, radius))
        if radius == 0 {
            var result = self
            for p in values.indices where protection.values[p] > 0 || source.pixels[p * 4 + 3] == 0 { result.values[p] = 0 }
            return result
        }
        let support = expanded(by: radius)
        var result = Self(width: width, height: height)
        let left = max(0, bounds[0] - radius), top = max(0, bounds[1] - radius)
        let right = min(width, bounds[0] + bounds[2] + radius)
        let bottom = min(height, bounds[1] + bounds[3] + radius)
        let halo = radius * 3 + 4, tileSize = 256
        for tileY in stride(from: top, to: bottom, by: tileSize) {
            try Task.checkCancellation()
            for tileX in stride(from: left, to: right, by: tileSize) {
                let endX = min(right, tileX + tileSize), endY = min(bottom, tileY + tileSize)
                // Constant opaque tiles do not need guide arrays or a filter.
                var needsRefinement = false
                for y in tileY..<endY { for x in tileX..<endX {
                    let p = y * width + x
                    if support.values[p] > 0 && values[p] < 255 && protection.values[p] == 0 { needsRefinement = true }
                } }
                if !needsRefinement {
                    for y in tileY..<endY { for x in tileX..<endX {
                        let p = y * width + x
                        result.values[p] = protection.values[p] > 0 || source.pixels[p * 4 + 3] == 0 ? 0 : values[p]
                    } }
                    continue
                }
                let x0 = max(0, tileX - halo), y0 = max(0, tileY - halo)
                let x1 = min(width, endX + halo), y1 = min(height, endY + halo)
                let w = x1 - x0, h = y1 - y0, count = w * h
                var selected = [Bool](repeating: false, count: count)
                var foreground = [Bool](repeating: false, count: count)
                var background = [Bool](repeating: false, count: count)
                var guide = [Double](repeating: 0, count: count)
                for y in 0..<h { for x in 0..<w {
                    let p = (y + y0) * width + x + x0, q = y * w + x, i = p * 4
                    selected[q] = values[p] >= 128 && protection.values[p] == 0 && source.pixels[i + 3] > 0
                    background[q] = support.values[p] == 0 || protection.values[p] > 0 || source.pixels[i + 3] == 0
                    // Guidance only needs local edge contrast. It does not
                    // reinterpret or transform the image's retained ICC profile.
                    guide[q] = (0.2126 * Double(source.pixels[i]) + 0.7152 * Double(source.pixels[i + 1]) + 0.0722 * Double(source.pixels[i + 2])) / 255
                } }
                for y in 0..<h { for x in 0..<w where selected[y * w + x] {
                    var interior = true
                    for dy in -2...2 { for dx in -2...2 {
                        let xx = x + dx, yy = y + dy
                        if xx >= 0 && xx < w && yy >= 0 && yy < h && !selected[yy * w + xx] { interior = false }
                    } }
                    foreground[y * w + x] = interior
                } }
                if !foreground.contains(true) { foreground = selected }
                let nearForeground = Self.nearestMatteSeed(foreground, width: w, height: h)
                let nearBackground = Self.nearestMatteSeed(background, width: w, height: h)
                var prior = [Double](repeating: 0, count: count)
                for y in 0..<h { for x in 0..<w {
                    let q = y * w + x, p = (y + y0) * width + x + x0
                    if background[q] { continue }
                    if foreground[q] { prior[q] = 1; continue }
                    let f = nearForeground[q], b = nearBackground[q]
                    var coverage = Double(values[p]) / 255
                    if f >= 0, b >= 0 {
                        let fp = ((Int(f) / w + y0) * width + Int(f) % w + x0) * 4
                        let bp = ((Int(b) / w + y0) * width + Int(b) % w + x0) * 4
                        let ip = p * 4
                        var numerator = 0.0, denominator = 0.0
                        for c in 0..<3 {
                            let contrast = (Double(source.pixels[fp + c]) - Double(source.pixels[bp + c])) / 255
                            numerator += (Double(source.pixels[ip + c]) - Double(source.pixels[bp + c])) / 255 * contrast
                            denominator += contrast * contrast
                        }
                        if denominator > 0.006 {
                            let alpha = min(1, max(0, numerator / denominator))
                            // Partial dark-fabric pixels must be replaced fully
                            // once their membership is clear. Feather only the
                            // uncertain outermost transition, not the old cloth.
                            let t = min(1, max(0, (alpha - 0.015) / 0.385))
                            coverage = t * t * (3 - 2 * t)
                        }
                    }
                    prior[q] = values[p] >= 200 ? max(0.98, coverage) : coverage
                } }
                let filtered = Self.guidedMatte(guide: guide, input: prior, width: w, height: h, radius: max(1, radius / 2))
                for y in tileY..<endY { for x in tileX..<endX {
                    let p = y * width + x, q = (y - y0) * w + x - x0
                    guard support.values[p] > 0, protection.values[p] == 0, source.pixels[p * 4 + 3] > 0 else { continue }
                    var alpha = min(1, max(0, filtered[q]))
                    if foreground[q] || values[p] >= 200 { alpha = 1 }
                    // Thin/fractional hand-painted strokes may have no reliable
                    // interior seed. Their original edit permission still wins.
                    if values[p] > 0 { alpha = max(alpha, Double(values[p]) / 255) }
                    // Suppress filter tails: every zero outside the displayed
                    // refined support is retained byte-for-byte at composite.
                    if alpha < 0.015 && values[p] == 0 { continue }
                    result.values[p] = UInt8(min(255, max(1, (alpha * 255).rounded())))
                } }
            }
        }
        return result
    }

    /// Multi-source nearest labels supply local foreground/background colours.
    /// A small tile plus its halo bounds queue and filter memory for 16 MP inputs.
    private static func nearestMatteSeed(_ seeds: [Bool], width: Int, height: Int) -> [Int32] {
        var labels = [Int32](repeating: -1, count: seeds.count), queue = [Int32]()
        queue.reserveCapacity(seeds.count)
        for p in seeds.indices where seeds[p] { labels[p] = Int32(p); queue.append(Int32(p)) }
        var head = 0
        while head < queue.count {
            let p = Int(queue[head]); head += 1
            let x = p % width, y = p / width
            for q in [x > 0 ? p - 1 : -1, x + 1 < width ? p + 1 : -1,
                      y > 0 ? p - width : -1, y + 1 < height ? p + width : -1] where q >= 0 && labels[q] < 0 {
                labels[q] = labels[p]; queue.append(Int32(q))
            }
        }
        return labels
    }

    /// Guided filtering's local linear model (He et al., ECCV 2010, eqs. 5–8).
    /// Box means use separable running sums, O(pixels) regardless of radius.
    private static func guidedMatte(guide: [Double], input: [Double], width: Int, height: Int, radius: Int) -> [Double] {
        let meanI = matteBoxMean(guide, width: width, height: height, radius: radius)
        let meanP = matteBoxMean(input, width: width, height: height, radius: radius)
        let meanII = matteBoxMean(guide.map { $0 * $0 }, width: width, height: height, radius: radius)
        let meanIP = matteBoxMean(zip(guide, input).map { $0.0 * $0.1 }, width: width, height: height, radius: radius)
        var a = [Double](repeating: 0, count: guide.count), b = a
        for p in guide.indices {
            let variance = max(0, meanII[p] - meanI[p] * meanI[p])
            a[p] = (meanIP[p] - meanI[p] * meanP[p]) / (variance + 0.001)
            b[p] = meanP[p] - a[p] * meanI[p]
        }
        let meanA = matteBoxMean(a, width: width, height: height, radius: radius)
        let meanB = matteBoxMean(b, width: width, height: height, radius: radius)
        return guide.indices.map { meanA[$0] * guide[$0] + meanB[$0] }
    }

    private static func matteBoxMean(_ values: [Double], width: Int, height: Int, radius: Int) -> [Double] {
        var horizontal = [Double](repeating: 0, count: values.count), result = horizontal
        for y in 0..<height {
            let base = y * width
            var sum = 0.0
            for x in 0..<min(width, radius + 1) { sum += values[base + x] }
            for x in 0..<width {
                horizontal[base + x] = sum / Double(min(width - 1, x + radius) - max(0, x - radius) + 1)
                if x - radius >= 0 { sum -= values[base + x - radius] }
                if x + radius + 1 < width { sum += values[base + x + radius + 1] }
            }
        }
        for x in 0..<width {
            var sum = 0.0
            for y in 0..<min(height, radius + 1) { sum += horizontal[y * width + x] }
            for y in 0..<height {
                result[y * width + x] = sum / Double(min(height - 1, y + radius) - max(0, y - radius) + 1)
                if y - radius >= 0 { sum -= horizontal[(y - radius) * width + x] }
                if y + radius + 1 < height { sum += horizontal[(y + radius + 1) * width + x] }
            }
        }
        return result
    }
}
