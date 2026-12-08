import Foundation
import CryptoKit
import CoreGraphics

enum FileDigest {
    /// `cancellable`: stop with CancellationError when the calling task is cancelled
    /// (download receipts hash multi-GB files; Pause and Quit must not wait for them).
    static func sha256(_ url: URL, cancellable: Bool = false) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            if cancellable { try Task.checkCancellation() }
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func pixels(_ image: CGImage) throws -> String {
        // Local editing retains the full source and native context crop. Match
        // the editor's bounded raster budget, including tall/wide photographs.
        guard image.width > 0, image.height > 0, image.width <= 8192, image.height <= 8192,
              image.width * image.height <= 16_777_216,
              let context = CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let bytes = context.data else {
            throw CocoaError(.fileReadCorruptFile)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var digest = SHA256()
        digest.update(data: Data("\(image.width)x\(image.height):RGBA8:".utf8))
        digest.update(data: Data(bytes: bytes, count: context.bytesPerRow * image.height))
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
