import CoreGraphics

/// One transform for drawing an image and mapping selection points. Coordinates
/// use a top-left origin, matching mask pixels, AppKit's flipped view and SwiftUI.
struct ImageViewportTransform: Equatable {
    private(set) var zoom: CGFloat = 1
    private(set) var offset: CGSize = .zero

    static func fitScale(image: CGSize, viewport: CGSize) -> CGFloat {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return 1 }
        return min(viewport.width / image.width, viewport.height / image.height)
    }

    func imageRect(image: CGSize, viewport: CGSize) -> CGRect {
        let scale = Self.fitScale(image: image, viewport: viewport) * zoom
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (viewport.width - size.width) / 2 + offset.width,
                      y: (viewport.height - size.height) / 2 + offset.height,
                      width: size.width, height: size.height)
    }

    /// Shared with the selection gesture, whose local origin is the image origin.
    static func normalizedImagePoint(_ point: CGPoint, displayedSize: CGSize) -> CGPoint? {
        guard displayedSize.width > 0, displayedSize.height > 0,
              point.x.isFinite, point.y.isFinite else { return nil }
        let p = CGPoint(x: point.x / displayedSize.width, y: point.y / displayedSize.height)
        return CGPoint(x: min(1, max(0, p.x)), y: min(1, max(0, p.y)))
    }

    mutating func fit() { zoom = 1; offset = .zero }

    mutating func zoom(to requested: CGFloat, around anchor: CGPoint, image: CGSize, viewport: CGSize) {
        guard requested.isFinite, anchor.x.isFinite, anchor.y.isFinite else { return }
        let maximum = max(32, 8 / Self.fitScale(image: image, viewport: viewport))
        let next = min(maximum, max(0.1, requested))
        let ratio = next / zoom
        // Preserve the source pixel beneath the cursor. Do not clamp offset here:
        // clamping would move that pixel during a pinch near an image edge.
        offset.width = anchor.x - viewport.width / 2 - (anchor.x - viewport.width / 2 - offset.width) * ratio
        offset.height = anchor.y - viewport.height / 2 - (anchor.y - viewport.height / 2 - offset.height) * ratio
        zoom = next
    }

    mutating func pan(by delta: CGSize) {
        guard delta.width.isFinite, delta.height.isFinite else { return }
        offset.width += delta.width
        offset.height += delta.height
    }
}
