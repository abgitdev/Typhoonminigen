import Foundation
import CoreGraphics

extension Checks {
    static func edgeChecks() throws {
        let w = 96, h = 72
        var selection = ImageEditMask(width: w, height: h)
        for y in 12..<60 { for x in 12..<64 { selection.values[y * w + x] = 255 } }
        // A disjoint one-pixel stroke must not vanish beside a much wider area.
        for y in 18..<54 { selection.values[y * w + 84] = 200 }
        selection.values[36 * w + 12] = 80

        var point = ImageEditMask(width: w, height: h)
        point.values[36 * w + 48] = 255
        let grown = point.expanded(by: 5)
        try check(grown.values[36 * w + 48] == 255, "dilation lost original core")
        try check(grown.values[36 * w + 53] > 0 && grown.values[36 * w + 54] == 0, "dilation radius/support")
        try check(grown.values[39 * w + 51] > 0 && grown.values[41 * w + 53] == 0, "dilation diagonal geometry")
        try check(point.expanded(by: 0).values == point.values, "zero dilation changed selection")
        try check(point.expanded(by: 40).values == point.expanded(by: 32).values, "dilation limit")
        var edge = ImageEditMask(width: w, height: h)
        edge.values[30 * w + w - 1] = 255
        let grownEdge = edge.expanded(by: 5)
        try check(grownEdge.values[31 * w] == 0 && grownEdge.values[30 * w + w - 4] > 0, "dilation wrapped rows")
        let empty = ImageEditMask(width: w, height: h)
        try check(empty.expanded(by: 12).isEmpty, "empty mask gained permission")

        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            bytes[i * 4] = 30; bytes[i * 4 + 1] = 55; bytes[i * 4 + 2] = 80
        }
        // A softened insertion retains exact exterior RGBA even after PNG encoding.
        for i in 0..<(w * h) { bytes[i * 4 + 3] = UInt8((i * 17) % 256) }
        let alphaSource = try ImageEditRaster(image(bytes, w, h))
        let contrasting = image(Array(repeating: [UInt8(240), 230, 20, 255], count: w * h).flatMap { $0 }, w, h)
        let composed = try alphaSource.composite(contrasting, mask: selection)
        let decoded = try ImageEditRaster(png(composed.image()))
        for i in selection.values.indices {
            try check(decoded.pixels[i * 4 + 3] == bytes[i * 4 + 3], "soft insertion changed original alpha")
            if selection.values[i] == 0 {
                try check(Array(decoded.pixels[i * 4..<i * 4 + 4]) == Array(bytes[i * 4..<i * 4 + 4]), "soft insertion leaked outside visible support")
            }
        }
    }
}
