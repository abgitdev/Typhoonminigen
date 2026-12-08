import Foundation
import CoreGraphics

enum ImageEditError: LocalizedError {
    case format, size, emptyMask, invalidMask, missingGenerationDetails
    var errorDescription: String? {
        switch self {
        case .format: L10n.tr("Editing requires an 8-bit RGB image. Export a PNG or JPEG and try again.")
        case .size: L10n.tr("Choose an image up to 16 megapixels for local editing.")
        case .emptyMask: L10n.tr("Select the area to change first.")
        case .invalidMask: L10n.tr("The selection could not be prepared.")
        case .missingGenerationDetails: L10n.tr("The edit did not return its generation details. Preview the change again.")
        }
    }
}

/// Straight-alpha RGBA bytes in image coordinates (origin at top left).
/// Keep the original RGB colour space; zero-mask pixels are copied, never redrawn.
struct ImageEditRaster: @unchecked Sendable {
    let width: Int
    let height: Int
    let colorSpace: CGColorSpace
    var pixels: [UInt8]

    static func validateSize(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              width * height <= 16_777_216 else { throw ImageEditError.size }
    }

    init(_ image: CGImage) throws {
        try Self.validateSize(width: image.width, height: image.height)
        guard image.bitsPerComponent == 8, [24, 32].contains(image.bitsPerPixel),
              let space = image.colorSpace, space.model == .rgb,
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= image.bytesPerRow * image.height else { throw ImageEditError.format }
        width = image.width; height = image.height; colorSpace = space
        pixels = [UInt8](repeating: 255, count: width * height * 4)
        let bpp = image.bitsPerPixel / 8
        let little = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
        let first = [.first, .premultipliedFirst, .noneSkipFirst].contains(image.alphaInfo)
        let alpha = [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
        let premultiplied = [.premultipliedFirst, .premultipliedLast].contains(image.alphaInfo)
        for y in 0..<height {
            for x in 0..<width {
                let input = y * image.bytesPerRow + x * bpp, output = (y * width + x) * 4
                func component(_ logical: Int) -> UInt8 { bytes[input + (little && bpp == 4 ? 3 - logical : logical)] }
                let a = alpha ? component(first ? 0 : 3) : 255
                for c in 0..<3 {
                    let v = component(c + (first ? 1 : 0))
                    pixels[output + c] = premultiplied && a != 255
                        ? (a == 0 ? 0 : UInt8(min(255, (Int(v) * 255 + Int(a) / 2) / Int(a)))) : v
                }
                pixels[output + 3] = a
            }
        }
    }

    func image() throws -> CGImage {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                  bitsPerPixel: 32, bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageEditError.format
        }
        return image
    }

    private init(width: Int, height: Int, colorSpace: CGColorSpace, pixels: [UInt8]) {
        self.width = width; self.height = height; self.colorSpace = colorSpace; self.pixels = pixels
    }

    func cropped(to crop: ImageEditCrop) throws -> Self {
        guard crop.x >= 0, crop.y >= 0, crop.width > 0, crop.height > 0,
              crop.x + crop.width <= width, crop.y + crop.height <= height else { throw ImageEditError.invalidMask }
        var bytes = [UInt8](); bytes.reserveCapacity(crop.width * crop.height * 4)
        for y in crop.y..<(crop.y + crop.height) {
            let start = (y * width + crop.x) * 4
            bytes.append(contentsOf: pixels[start..<(start + crop.width * 4)])
        }
        return Self(width: crop.width, height: crop.height, colorSpace: colorSpace, pixels: bytes)
    }

    /// Centre-aligned cubic expansion of the generated crop, with range-clamped
    /// RGB to prevent ringing. Subtle sharpening affects only the local edit
    /// mask; it cannot reconstruct detail the model never rendered. The source
    /// photo does not enter this path, so removed source strands/objects cannot
    /// leak back in as purported high-frequency detail.
    func instructionResampled(width outputWidth: Int, height outputHeight: Int,
                              sharpeningMask: ImageEditMask) throws -> Self {
        try Self.validateSize(width: outputWidth, height: outputHeight)
        guard sharpeningMask.width == outputWidth, sharpeningMask.height == outputHeight,
              sharpeningMask.values.count == outputWidth * outputHeight else { throw ImageEditError.invalidMask }
        if outputWidth == width && outputHeight == height { return self }
        // Downsampling uses CoreGraphics' area-aware high-quality filter;
        // cubic expansion is reserved for the unavoidable low-resolution case.
        if outputWidth <= width && outputHeight <= height {
            guard let context = CGContext(data: nil, width: outputWidth, height: outputHeight,
                bitsPerComponent: 8, bytesPerRow: outputWidth * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
            context.interpolationQuality = .high
            context.draw(try image(), in: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
            guard let generated = context.makeImage() else { throw ImageEditError.format }
            return try Self(generated)
        }
        func weights(_ t: Double) -> [Double] {
            let t2 = t * t, t3 = t2 * t
            return [-0.5 * t + t2 - 0.5 * t3, 1 - 2.5 * t2 + 1.5 * t3,
                0.5 * t + 2 * t2 - 1.5 * t3, -0.5 * t2 + 0.5 * t3]
        }
        var bytes = [UInt8](repeating: 0, count: outputWidth * outputHeight * 4)
        let coordinates = (0..<outputWidth).map { x -> (Int, [Double]) in
            let f = (Double(x) + 0.5) * Double(width) / Double(outputWidth) - 0.5
            let i = Int(floor(f)); return (i, weights(f - Double(i)))
        }
        for y in 0..<outputHeight {
            if y.isMultiple(of: 32) { try Task.checkCancellation() }
            let fy = (Double(y) + 0.5) * Double(height) / Double(outputHeight) - 0.5
            let iy = Int(floor(fy)), wy = weights(fy - Double(iy))
            for x in 0..<outputWidth {
                let (ix, wx) = coordinates[x]
                for c in 0..<4 {
                    var value = 0.0, low = 255.0, high = 0.0
                    for ky in 0..<4 { for kx in 0..<4 {
                        let sx = min(width - 1, max(0, ix + kx - 1))
                        let sy = min(height - 1, max(0, iy + ky - 1))
                        let sample = Double(pixels[(sy * width + sx) * 4 + c])
                        value += sample * wy[ky] * wx[kx]
                        low = min(low, sample); high = max(high, sample)
                    } }
                    bytes[(y * outputWidth + x) * 4 + c] = UInt8(min(high, max(low, value)).rounded())
                }
            }
        }
        let expanded = bytes
        for y in 0..<outputHeight {
            if y.isMultiple(of: 32) { try Task.checkCancellation() }
            for x in 0..<outputWidth {
                let p = y * outputWidth + x, strength = Double(sharpeningMask.values[p]) / 255 * 0.18
                guard strength > 0 else { continue }
                for c in 0..<3 {
                    var sum = 0.0, weight = 0.0
                    for ky in -1...1 { for kx in -1...1 {
                        let sx = min(outputWidth - 1, max(0, x + kx)), sy = min(outputHeight - 1, max(0, y + ky))
                        let w = Double((kx == 0 ? 2 : 1) * (ky == 0 ? 2 : 1))
                        sum += Double(expanded[(sy * outputWidth + sx) * 4 + c]) * w; weight += w
                    } }
                    let value = Double(expanded[p * 4 + c])
                    let detail = min(6, max(-6, (value - sum / weight) * strength))
                    bytes[p * 4 + c] = UInt8(min(255, max(0, value + detail)).rounded())
                }
            }
        }
        return Self(width: outputWidth, height: outputHeight, colorSpace: colorSpace, pixels: bytes)
    }

    /// The crop is rendered at useful detail, then only selected pixels return to
    /// the original. Neither the original nor the surrounding pixels are resized.
    func composite(_ generated: CGImage, mask: ImageEditMask, crop: ImageEditCrop) throws -> Self {
        guard mask.width == width, mask.height == height else { throw ImageEditError.invalidMask }
        let original = try cropped(to: crop)
        let localMask = try mask.cropped(to: crop)
        let edited = try original.composite(generated, mask: localMask)
        var result = self
        for y in 0..<crop.height {
            let start = ((crop.y + y) * width + crop.x) * 4
            result.pixels.replaceSubrange(start..<(start + crop.width * 4),
                with: edited.pixels[(y * crop.width * 4)..<((y + 1) * crop.width * 4)])
        }
        return result
    }

    /// Convert the generated candidate into this source's dimensions and colour space.
    /// The source itself never passes through this resampling path.
    func composite(_ generated: CGImage, mask: ImageEditMask) throws -> Self {
        guard mask.width == width, mask.height == height, mask.values.count == width * height else {
            throw ImageEditError.invalidMask
        }
        guard mask.values.contains(where: { $0 > 0 }) else { throw ImageEditError.emptyMask }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.interpolationQuality = .high
        context.draw(generated, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw ImageEditError.format }
        let replacement = try Self(image)
        var result = self
        for pixel in 0..<(width * height) where mask.values[pixel] != 0 {
            let weight = Int(mask.values[pixel])
            // Preserve source alpha, including partially transparent photo cutouts.
            for channel in 0..<3 {
                let i = pixel * 4 + channel
                result.pixels[i] = UInt8((Int(pixels[i]) * (255 - weight) + Int(replacement.pixels[i]) * weight + 127) / 255)
            }
        }
        return result
    }
}

struct ImageEditMask: Sendable {
    let width: Int
    let height: Int
    var values: [UInt8]

    init(width: Int, height: Int) {
        self.width = width; self.height = height
        values = [UInt8](repeating: 0, count: width * height)
    }
    var isEmpty: Bool { !values.contains(where: { $0 > 0 }) }

    /// Actual editable bounds in source pixels, independent of the click marker
    /// and of the larger context crop sent to the model.
    var pixelBounds: [Int]? {
        guard width > 0, height > 0, values.count == width * height else { return nil }
        var left = width, top = height, right = -1, bottom = -1
        for i in values.indices where values[i] > 0 {
            left = min(left, i % width); right = max(right, i % width)
            top = min(top, i / width); bottom = max(bottom, i / width)
        }
        guard right >= left else { return nil }
        return [left, top, right - left + 1, bottom - top + 1]
    }

    /// An explicit, undoable selection enlargement. New pixels are visible in
    /// the overlay before generation; the outer one-pixel transition is soft.
    func expanded(by radius: Int) -> Self {
        guard radius > 0, width > 0, height > 0,
              values.count == width * height, !isEmpty else { return self }
        let radius = min(32, radius)
        let distances = selectionDistances(limit: radius + 1)
        var result = self
        for i in values.indices {
            let t = min(1, max(0, Double(radius) + 0.5 - Double(distances[i]) / 3))
            let coverage = UInt8((255 * t * t * (3 - 2 * t)).rounded())
            result.values[i] = max(values[i], coverage)
        }
        return result
    }

    /// Bounded 3/4 chamfer distances use one byte per pixel. Unlike padding the
    /// image with zeros, this treats a selection reaching the frame as continuous.
    private func selectionDistances(limit: Int) -> [UInt8] {
        let cap = min(252, max(1, limit) * 3)
        var distance = values.map { $0 > 0 ? UInt8(0) : UInt8(cap) }
        for y in 0..<height { for x in 0..<width {
            let i = y * width + x
            var d = Int(distance[i])
            if x > 0 { d = min(d, Int(distance[i - 1]) + 3) }
            if y > 0 {
                d = min(d, Int(distance[i - width]) + 3)
                if x > 0 { d = min(d, Int(distance[i - width - 1]) + 4) }
                if x + 1 < width { d = min(d, Int(distance[i - width + 1]) + 4) }
            }
            distance[i] = UInt8(d)
        } }
        for y in stride(from: height - 1, through: 0, by: -1) {
            for x in stride(from: width - 1, through: 0, by: -1) {
                let i = y * width + x
                var d = Int(distance[i])
                if x + 1 < width { d = min(d, Int(distance[i + 1]) + 3) }
                if y + 1 < height {
                    d = min(d, Int(distance[i + width]) + 3)
                    if x > 0 { d = min(d, Int(distance[i + width - 1]) + 4) }
                    if x + 1 < width { d = min(d, Int(distance[i + width + 1]) + 4) }
                }
                distance[i] = UInt8(d)
            }
        }
        return distance
    }

    func cropped(to crop: ImageEditCrop) throws -> Self {
        guard values.count == width * height, crop.x >= 0, crop.y >= 0,
              crop.width > 0, crop.height > 0, crop.x + crop.width <= width,
              crop.y + crop.height <= height else { throw ImageEditError.invalidMask }
        var result = Self(width: crop.width, height: crop.height)
        for y in 0..<crop.height {
            let start = (crop.y + y) * width + crop.x
            result.values.replaceSubrange((y * crop.width)..<((y + 1) * crop.width),
                with: values[start..<(start + crop.width)])
        }
        return result
    }

    /// SwiftUI masks read alpha. Supply it explicitly instead of relying on
    /// grayscale texture/luminance conversion in the display renderer.
    func displayImage() throws -> CGImage {
        guard values.count == width * height else { throw ImageEditError.invalidMask }
        var rgba = [UInt8](repeating: 255, count: values.count * 4)
        for i in values.indices { rgba[i * 4 + 3] = values[i] }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                  bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageEditError.invalidMask
        }
        return image
    }

    func image() throws -> CGImage {
        guard values.count == width * height,
              let provider = CGDataProvider(data: Data(values) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8,
                  bitsPerPixel: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ImageEditError.invalidMask
        }
        return image
    }

    /// Brush points are normalized to the image, independent of zoom/window size.
    /// Feathering stays INSIDE the painted radius: the shown boundary is the edit limit.
    mutating func paint(points: [CGPoint], radius: Double) {
        guard radius.isFinite, radius > 0, radius <= 1,
              !points.isEmpty, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return }
        let r = max(1, radius * Double(min(width, height)))
        let positions = points.map { CGPoint(x: min(1, max(0, $0.x)) * Double(width), y: min(1, max(0, $0.y)) * Double(height)) }
        for i in positions.indices {
            let a = positions[max(0, i - 1)], b = positions[i]
            let minX = max(0, Int(floor(min(a.x, b.x) - r))), maxX = min(width - 1, Int(ceil(max(a.x, b.x) + r)))
            let minY = max(0, Int(floor(min(a.y, b.y) - r))), maxY = min(height - 1, Int(ceil(max(a.y, b.y) + r)))
            guard minX <= maxX, minY <= maxY else { continue }
            let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
            for y in minY...maxY { for x in minX...maxX {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let t = length > 0 ? min(1, max(0, ((px - a.x) * dx + (py - a.y) * dy) / length)) : 0
                let distance = hypot(px - a.x - t * dx, py - a.y - t * dy)
                guard distance < r else { continue }
                let coverage = UInt8(min(255, max(0, ((r - distance) / min(2, r) * 255).rounded())))
                let p = y * width + x
                values[p] = max(values[p], coverage)
            }}
        }
    }
}

/// A context window around the entire selection, shifted at image edges.
/// Small selections get surrounding context without spending all model tokens on
/// unrelated parts of a large photograph. Multiple painted areas stay together.
struct ImageEditCrop: Sendable, Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    init(width: Int, height: Int) {
        self.x = 0
        self.y = 0
        self.width = width
        self.height = height
    }

    init(mask: ImageEditMask) throws {
        guard mask.width > 0, mask.height > 0,
              mask.values.count == mask.width * mask.height else { throw ImageEditError.invalidMask }
        var x0 = mask.width, y0 = mask.height, x1 = -1, y1 = -1
        for i in mask.values.indices where mask.values[i] > 0 {
            let x = i % mask.width, y = i / mask.width
            x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
        }
        guard x1 >= x0 else { throw ImageEditError.emptyMask }
        let selectionWidth = x1 - x0 + 1, selectionHeight = y1 - y0 + 1
        // Retain context on each axis and avoid extreme aspect ratios that
        // the minimum render side would otherwise distort.
        var w = selectionWidth + 2 * max(32, Int(ceil(Double(selectionWidth) * 0.2)))
        var h = selectionHeight + 2 * max(32, Int(ceil(Double(selectionHeight) * 0.2)))
        w = max(w, Int(ceil(Double(h) / 1.5)))
        h = max(h, Int(ceil(Double(w) / 1.5)))
        width = min(mask.width, w)
        height = min(mask.height, h)
        x = max(0, min(mask.width - width, (x0 + x1 + 1 - width) / 2))
        y = max(0, min(mask.height - height, (y0 + y1 + 1 - height) / 2))
    }
}
