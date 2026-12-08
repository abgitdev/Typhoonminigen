import CoreGraphics
import Foundation
import ImageIO

extension Checks {
    /// Generated test renders only; never reads a Gallery or user photograph.
    static func realRemovalVerificationChecks() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func load(_ name: String) throws -> CGImage {
            guard let source = CGImageSourceCreateWithURL(directory.appendingPathComponent(name) as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw NSError(domain: "missing generated removal fixture: \(name)", code: 1)
            }
            return image
        }
        func mask(_ name: String) throws -> ImageEditMask {
            let image = try load(name)
            guard image.bitsPerComponent == 8, image.bitsPerPixel == 8,
                  image.colorSpace?.model == .monochrome,
                  let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
                throw NSError(domain: "expected grayscale fixture mask", code: 1)
            }
            var result = ImageEditMask(width: image.width, height: image.height)
            for y in 0..<image.height { for x in 0..<image.width {
                result.values[y * image.width + x] = bytes[y * image.bytesPerRow + x]
            } }
            return result
        }
        let source = try ImageEditRaster(load("teapot-source.png"))
        let selection = try mask("teapot-selection.png")
        let protection = ImageEditMask(width: source.width, height: source.height)
        let empty = try load("teapot-empty.png"), named = try load("teapot-named.png")
        let silhouette = try mask("teapot-silhouette.png")
        var partial = try ImageEditRaster(empty).pixels
        let foreground = silhouette.values.indices.filter { silhouette.values[$0] >= 128 }
        try check(foreground.count > 100, "teapot silhouette lacks foreground evidence")
        // Paste back the bottom 75% of the production-selected object, exactly
        // preserving its source RGBA. The upper quarter stays removed.
        let pasted = Array(foreground.reversed().prefix(foreground.count * 3 / 4))
        for p in pasted { for c in 0..<4 { partial[p * 4 + c] = source.pixels[p * 4 + c] } }
        try check(pasted.count * 2 >= foreground.count, "partial fixture retains less than half the silhouette")
        let partialImage = image(partial, source.width, source.height, 32, nil,
            CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), source.colorSpace)
        let cat = try ImageEditRaster(load("cat-source.png"))
        let catSelection = try mask("cat-selection.png")
        let cases: [(String, ImageEditRaster, CGImage, ImageEditMask, Bool)] = [
            ("teapot-empty", source, empty, selection, true),
            ("teapot-named", source, named, selection, true),
            ("teapot-identity", source, try source.image(), selection, false),
            ("cat-identity", cat, try cat.image(), catSelection, false),
            ("teapot-75-percent-retained", source, partialImage, selection, false)
        ]
        var failures: [String] = []
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        for (name, original, candidate, mask, expected) in cases {
            let verdict = try original.instructionVerification(candidate: candidate, selection: mask,
                protection: ImageEditMask(width: original.width, height: original.height), operation: .remove)
            print("REAL REMOVE \(name) expected=\(expected ? "accept" : "reject") \(String(decoding: try encoder.encode(verdict), as: UTF8.self))")
            if verdict.accepted != expected { failures.append(name) }
        }
        for candidate in [empty, named] {
            let replacement = try source.instructionVerification(candidate: candidate, selection: selection,
                protection: protection, operation: .replace)
            try check(!replacement.accepted && replacement.issue == .unchangedObject,
                "removal absence exception changed Replace's area-wide checks")
            for operation in [ImageEditOperation.modify, .add] {
                try check(try source.instructionVerification(candidate: candidate, selection: selection,
                    protection: protection, operation: operation).issue == .notApplicable,
                    "removal absence exception changed a non-verifying operation")
            }
        }
        print("REAL REMOVE partial fixture retains \(pasted.count)/\(foreground.count) production-selected foreground pixels")
        try check(failures.isEmpty, "real removal verdict regressions: \(failures.joined(separator: ", "))")
        print("PASS: real rendered removals accepted; teapot/cat identities and 75% retained teapot rejected; other modes unchanged")
    }
}
