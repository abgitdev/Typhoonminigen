import Foundation
import CoreGraphics
import ImageIO

/// Identical orientation and downsampling for first use and recipe restoration.
enum ReferenceImageLoader {
    static func load(_ url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(thumbnail)
    }
    static func load(_ data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(thumbnail)
    }
    private static func thumbnail(_ source: CGImageSource) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1448
        ] as CFDictionary)
    }
}
