import Foundation
import CoreGraphics

/// Device routing is separate from geometry so event semantics can be checked
/// without an NSWindow, a pointer driver or an inference job.
enum ImageViewportScrollAction: Equatable {
    case pan(CGSize)
    case zoom(CGFloat)

    static func magnify(by delta: CGFloat) -> Self? {
        guard delta.isFinite else { return nil }
        return .zoom(max(0.05, 1 + delta))
    }

    static func route(deltaX: CGFloat, deltaY: CGFloat, precise: Bool) -> Self? {
        guard deltaX.isFinite, deltaY.isFinite else { return nil }
        if precise { return .pan(CGSize(width: deltaX, height: deltaY)) }
        let delta = deltaY == 0 ? deltaX : deltaY
        guard delta != 0 else { return nil }
        return .zoom(pow(1.12, min(8, max(-8, delta))))
    }
}

/// Generate's result canvas keeps a bounded pan: no travel at fit, and a zoomed image always keeps
/// the canvas centre covered, so neither a flick nor zooming beside the image can lose it from view.
enum CanvasResultPan {
    static func clamped(_ pan: CGSize, zoom: CGFloat, fitted: CGSize) -> CGSize {
        guard zoom > 1 else { return .zero }
        let maxX = fitted.width * (zoom - 1) / 2, maxY = fitted.height * (zoom - 1) / 2
        return CGSize(width: min(maxX, max(-maxX, pan.width)), height: min(maxY, max(-maxY, pan.height)))
    }
}

/// Whether a process-wide (local) event monitor may act on an event for its canvas.
/// Only plain values are compared, so the decision is checked without windows or devices.
enum ImageViewportEventScope {
    /// `point`, `canvas` and `overlays` share the canvas window's content coordinates.
    static func accepts(eventWindow: ObjectIdentifier?, canvasWindow: ObjectIdentifier?,
                        canvasWindowIsKey: Bool, canvasWindowHasSheet: Bool, appHasModalWindow: Bool,
                        point: CGPoint, canvas: CGRect, overlays: [CGRect]) -> Bool {
        guard let canvasWindow, eventWindow == canvasWindow, canvasWindowIsKey,
              !canvasWindowHasSheet, !appHasModalWindow else { return false }
        return canvas.contains(point) && !overlays.contains { $0.contains(point) }
    }
}

struct ImageViewportInputState {
    private(set) var spaceHeld = false
    private(set) var spaceDragging = false
    private var pointerDown = false
    private var previousPoint: CGPoint?
    var pausesSelection: Bool { spaceHeld || spaceDragging }

    mutating func space(down: Bool, canvasFocused: Bool, editingText: Bool, commandModified: Bool) -> Bool {
        if !down, spaceHeld { spaceHeld = false; return true }
        guard canvasFocused, !editingText, !commandModified else { return false }
        spaceHeld = down
        return true
    }

    mutating func beginPointer(at point: CGPoint) { pointerDown = true; previousPoint = point }
    mutating func dragPointer(to point: CGPoint) -> CGSize? {
        defer { if pointerDown { previousPoint = point } }
        guard pointerDown, pausesSelection, let previousPoint else { return nil }
        spaceDragging = true
        return CGSize(width: point.x - previousPoint.x, height: point.y - previousPoint.y)
    }
    mutating func endPointer() -> Bool {
        let consumed = spaceDragging
        pointerDown = false; previousPoint = nil; spaceDragging = false
        return consumed
    }
    /// Middle-button drag pans without Space; the selection gesture never sees these events.
    private var middlePoint: CGPoint?
    mutating func beginMiddleDrag(at point: CGPoint) { middlePoint = point }
    mutating func dragMiddle(to point: CGPoint) -> CGSize? {
        guard let previous = middlePoint else { return nil }
        middlePoint = point
        return CGSize(width: point.x - previous.x, height: point.y - previous.y)
    }
    mutating func endMiddleDrag() -> Bool {
        defer { middlePoint = nil }
        return middlePoint != nil
    }

    mutating func reset() { self = Self() }

    /// Scroll and pinch go to the window under the pointer even when it is not key: zoom and
    /// pan must work there without a focusing click. Keys and clicks stay with the key window.
    static func requiresKeyWindow(scrollOrMagnify: Bool) -> Bool { !scrollOrMagnify }

    static func fitsOnDoubleClick(clickCount: Int, point: CGPoint, imageRect: CGRect, spaceHeld: Bool) -> Bool {
        clickCount == 2 && !spaceHeld && !imageRect.contains(point)
    }
}
