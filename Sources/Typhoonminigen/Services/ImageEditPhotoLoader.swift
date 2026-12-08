import Foundation
import CoreGraphics
import ImageIO

/// Read a chosen photo into memory only. The editor saves accepted edits through
/// its usual Gallery writer; neither this loader nor its errors retain a path.
enum ImageEditPhotoLoader {
    static func load(from url: URL) throws -> CGImage {
        guard url.isFileURL else { throw ImageEditError.format }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { throw ImageEditError.format }
        return try decode(source)
    }

    static func decode(_ source: CGImageSource) throws -> CGImage {
        // Read dimensions before asking ImageIO to allocate decoded pixels. Do
        // not silently downsample an oversized original into an admissible edit.
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw ImageEditError.format
        }
        try ImageEditRaster.validateSize(width: width.intValue, height: height.intValue)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width.intValue, height.intValue),
            kCGImageSourceShouldCache: false
        ]
        // Full-size thumbnail decoding bakes all EXIF rotations and mirrors into
        // the pixels. An embedded thumbnail must never replace the actual photo.
        guard let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageEditError.format
        }
        try ImageEditRaster.validateSize(width: oriented.width, height: oriented.height)
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: oriented.width, height: oriented.height,
                  bitsPerComponent: 8, bytesPerRow: oriented.width * 4, space: sRGB,
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ImageEditError.format
        }
        context.setBlendMode(.copy)
        context.draw(oriented, in: CGRect(x: 0, y: 0, width: oriented.width, height: oriented.height))
        guard let image = context.makeImage() else { throw ImageEditError.format }
        return image
    }
}
