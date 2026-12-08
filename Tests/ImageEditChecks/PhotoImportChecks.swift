import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

extension Checks {
    static func photoSource(_ image: CGImage, type: UTType = .png,
                            properties: [CFString: Any] = [:]) throws -> CGImageSource {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw ImageEditError.format
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        try check(CGImageDestinationFinalize(destination), "synthetic photo encoding failed")
        guard let source = CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ImageEditError.format
        }
        return source
    }

    static func photoImportChecks() throws {
        // Six broad colour tiles make JPEG orientation tests insensitive to
        // chroma subsampling at edges. Test all rotations AND EXIF mirrors.
        let tile = 32, width = tile * 3, height = tile * 2
        let colours: [[UInt8]] = [[230, 30, 30], [30, 230, 30], [30, 30, 230],
                                 [230, 230, 30], [230, 30, 230], [30, 230, 230]]
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let colour = colours[(y / tile) * 3 + x / tile]
            for c in 0..<3 { bytes[(y * width + x) * 4 + c] = colour[c] }
        } }
        let expected = [[0, 1, 2, 3, 4, 5], [2, 1, 0, 5, 4, 3],
                        [5, 4, 3, 2, 1, 0], [3, 4, 5, 0, 1, 2],
                        [0, 3, 1, 4, 2, 5], [3, 0, 4, 1, 5, 2],
                        [5, 2, 4, 1, 3, 0], [2, 5, 1, 4, 0, 3]]
        for orientation in 1...8 {
            let source = try photoSource(image(bytes, width, height), type: .jpeg,
                properties: [kCGImagePropertyOrientation: orientation,
                             kCGImageDestinationLossyCompressionQuality: 1.0])
            let imported = try ImageEditRaster(ImageEditPhotoLoader.decode(source))
            let columns = orientation >= 5 ? 2 : 3, rows = orientation >= 5 ? 3 : 2
            try check(imported.width == columns * tile && imported.height == rows * tile,
                      "photo import resized or failed EXIF axis swap")
            for y in 0..<rows { for x in 0..<columns {
                let offset = ((y * tile + tile / 2) * imported.width + x * tile + tile / 2) * 4
                let colour = colours[expected[orientation - 1][y * columns + x]]
                try check((0..<3).allSatisfy { abs(Int(imported.pixels[offset + $0]) - Int(colour[$0])) < 16 },
                          "photo import ignored an EXIF rotation/mirror or inverted image coordinates")
            } }
        }

        // ImageEditRaster alone rejects grayscale and high-bit-depth photos;
        // import converts them, preserving alpha and mapping to 8-bit sRGB.
        let gray = CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 8,
            bytesPerRow: 2, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
            provider: CGDataProvider(data: Data([0, 255]) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
        let sixteen = CGImage(width: 2, height: 1, bitsPerComponent: 16, bitsPerPixel: 64,
            bytesPerRow: 16, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: [.byteOrder16Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)],
            provider: CGDataProvider(data: Data([255,255, 0,0, 0,0, 255,255,
                                               0,0, 255,255, 0,0, 255,255]) as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let p3 = image([128, 90, 70, 255, 100, 160, 190, 128], 2, 1, 32, nil,
                       CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGColorSpace(name: CGColorSpace.displayP3)!)
        for (index, input) in [gray, sixteen, p3].enumerated() {
            let decoded = try ImageEditPhotoLoader.decode(photoSource(input))
            let raster = try ImageEditRaster(decoded)
            try check(decoded.bitsPerComponent == 8 && decoded.bitsPerPixel == 32
                      && raster.colorSpace.name == CGColorSpace.sRGB && raster.width == 2 && raster.height == 1,
                      "photo import did not normalize format/profile without resizing")
            if index == 0 {
                try check(raster.pixels == [0, 0, 0, 255, 255, 255, 255, 255], "grayscale import changed endpoints")
            } else if index == 1 {
                try check(raster.pixels == [255, 0, 0, 255, 0, 255, 0, 255], "16-bit RGB conversion changed channels")
            } else {
                try check(raster.pixels[3] == 255 && abs(Int(raster.pixels[7]) - 128) <= 1,
                          "profile conversion discarded transparency")
                try check(Array(raster.pixels.prefix(3)) != [128, 90, 70],
                          "Display P3 photo was relabelled sRGB without converting its colours")
            }
        }

        // Both edge and area limits use actual encoded sources; the decoder
        // reads metadata and rejects before creating the full-size thumbnail.
        for (w, h) in [(8193, 1), (1, 8193), (4097, 4096)] {
            let oversized = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                provider: CGDataProvider(data: Data(repeating: 0, count: w * h) as CFData)!,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            do {
                _ = try ImageEditPhotoLoader.decode(photoSource(oversized))
                throw NSError(domain: "oversized external photo accepted", code: 1)
            } catch ImageEditError.size {}
            do {
                _ = try FileDigest.pixels(oversized)
                throw NSError(domain: "oversized source hash accepted", code: 1)
            } catch let error as CocoaError {
                try check(error.code == .fileReadCorruptFile, "unexpected oversized hash error")
            }
        }
        // A native source/crop can be wider or taller than 4096 while staying
        // within 16 MP. Both VM source and adapter reference receipts hash it.
        for (w, h) in [(4097, 1), (1, 4097), (8192, 1), (1, 8192)] {
            let pixels = [UInt8](repeating: 255, count: w * h * 4)
            let source = image(pixels, w, h)
            var digest = SHA256()
            digest.update(data: Data("\(w)x\(h):RGBA8:".utf8))
            digest.update(data: Data(pixels))
            let expectedHash = digest.finalize().map { String(format: "%02x", $0) }.joined()
            try check(try FileDigest.pixels(source) == expectedHash,
                      "admitted wide/tall photo or native crop failed canonical source hashing")
        }
        for (w, h) in [(8192, 2048), (4096, 4096)] { try ImageEditRaster.validateSize(width: w, height: h) }
        for (w, h) in [(0, 1), (1, -1), (Int.max, Int.max)] {
            do {
                try ImageEditRaster.validateSize(width: w, height: h)
                throw NSError(domain: "invalid photo dimensions accepted", code: 1)
            } catch ImageEditError.size {}
        }

        // Exercise the chosen-file API with a synthetic PNG only; no original
        // is copied, modified, or converted in place.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("synthetic-photo.png")
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, p3, nil)
        try check(CGImageDestinationFinalize(destination), "file fixture encoding failed")
        try (data as Data).write(to: file)
        let original = try Data(contentsOf: file)
        _ = try ImageEditRaster(ImageEditPhotoLoader.load(from: file))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try check(try Data(contentsOf: file) == original && names == ["synthetic-photo.png"],
                  "photo import changed or copied the original file")
        try Data("invalid image".utf8).write(to: file)
        do {
            _ = try ImageEditPhotoLoader.load(from: file)
            throw NSError(domain: "corrupt photo accepted", code: 1)
        } catch ImageEditError.format {}
        do {
            _ = try ImageEditPhotoLoader.load(from: directory.appendingPathComponent("missing.png"))
            throw NSError(domain: "missing photo accepted", code: 1)
        } catch ImageEditError.format {}
        print("PASS: external photo EXIF8, sRGB/gray/16-bit/P3/alpha, full size, raster/hash limits and read-only file import")
    }
}
