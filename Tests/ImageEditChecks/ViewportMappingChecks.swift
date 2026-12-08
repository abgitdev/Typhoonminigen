import Foundation
import CoreGraphics

@main
struct ViewportMappingChecks {
    static func near(_ actual: CGFloat, _ expected: CGFloat, _ message: String) {
        precondition(abs(actual - expected) < 0.000_001, "\(message): \(actual) != \(expected)")
    }
    static func point(_ actual: CGPoint?, _ expected: CGPoint, _ message: String) {
        guard let actual else { preconditionFailure("\(message): point missing") }
        near(actual.x, expected.x, message + " x")
        near(actual.y, expected.y, message + " y")
    }
    static func gesturePoint(_ point: CGPoint, in rect: CGRect) -> CGPoint? {
        let local = CGPoint(x: point.x - rect.minX, y: point.y - rect.minY)
        return ImageViewportTransform.normalizedImagePoint(local, displayedSize: rect.size)
    }
    static func main() {
        // Independent source-pixel oracles cover landscape, portrait, odd pixel
        // sizes and both small-screen and large desktop viewports.
        for image in [CGSize(width: 1200, height: 800), CGSize(width: 701, height: 1199), CGSize(width: 1025, height: 1025)] {
            for viewport in [CGSize(width: 503, height: 257), CGSize(width: 1400, height: 900)] {
                var state = ImageViewportTransform()
                let fit = min(viewport.width / image.width, viewport.height / image.height)
                let firstRect = state.imageRect(image: image, viewport: viewport)
                near(firstRect.width, image.width * fit, "fit width")
                near(firstRect.height, image.height * fit, "fit height")
                near(firstRect.midX, viewport.width / 2, "fit centered x")
                near(firstRect.midY, viewport.height / 2, "fit centered y")
                let anchor = CGPoint(x: viewport.width * 0.61, y: viewport.height * 0.43)
                let anchoredPixel = gesturePoint(anchor, in: firstRect)!
                for scale in [CGFloat(0.5), 1, 2, 3, 8] {
                    state.zoom(to: scale / fit, around: anchor, image: image, viewport: viewport)
                    point(gesturePoint(anchor, in: state.imageRect(image: image, viewport: viewport)), anchoredPixel, "cursor centered at \(scale)")
                    state.pan(by: CGSize(width: 39.5, height: -21.25))
                    let rect = state.imageRect(image: image, viewport: viewport)
                    // Brush, rectangle, Object, Subtract and Protect all use
                    // this same normalized mapping; test pixel-center fiducials.
                    for pixel in [CGPoint(x: 0.5, y: 0.5), CGPoint(x: image.width - 0.5, y: image.height - 0.5), CGPoint(x: 117.5, y: 221.5)] {
                        let expected = CGPoint(x: pixel.x / image.width, y: pixel.y / image.height)
                        let screen = CGPoint(x: rect.minX + pixel.x * scale, y: rect.minY + pixel.y * scale)
                        point(gesturePoint(screen, in: rect), expected, "gesture fiducial")
                    }
                    // A brush's source-pixel radius is unchanged by pan/zoom.
                    let p0 = CGPoint(x: rect.midX, y: rect.midY)
                    let p1 = CGPoint(x: rect.midX + 12 * scale, y: rect.midY)
                    let a = gesturePoint(p0, in: rect)!
                    let b = gesturePoint(p1, in: rect)!
                    near((b.x - a.x) * image.width, 12, "brush source radius")
                    // Undo pan before the next cursor-anchor invariant check.
                    state.pan(by: CGSize(width: -39.5, height: 21.25))
                }
                state.fit()
                precondition(state.zoom == 1 && state.offset == .zero, "fit must reset pan and zoom")
                let reset = state.imageRect(image: image, viewport: viewport)
                precondition(reset == firstRect, "fit must exactly restore drawing geometry")
                let outside = CGPoint(x: reset.minX - 1, y: reset.midY)
                point(gesturePoint(outside, in: reset), CGPoint(x: 0, y: 0.5), "drag leaving image clamps")
                let resized = CGSize(width: viewport.width + 117, height: viewport.height + 93)
                let resizedRect = state.imageRect(image: image, viewport: resized)
                point(gesturePoint(CGPoint(x: resizedRect.midX, y: resizedRect.midY), in: resizedRect), CGPoint(x: 0.5, y: 0.5), "window resize mapping")
            }
        }
        var invalid = ImageViewportTransform()
        invalid.zoom(to: .nan, around: .zero, image: .zero, viewport: .zero)
        invalid.pan(by: CGSize(width: CGFloat.infinity, height: 0))
        precondition(invalid == ImageViewportTransform(), "invalid input must not poison transform")
        precondition(ImageViewportTransform.normalizedImagePoint(.zero, displayedSize: .zero) == nil)
        // Identical physical deltas must route by device precision, not by magnitude.
        precondition(ImageViewportScrollAction.route(deltaX: 2.5, deltaY: -3.25, precise: true)
                     == .pan(CGSize(width: 2.5, height: -3.25)))
        guard case .zoom(let wheelIn)? = ImageViewportScrollAction.route(deltaX: 0, deltaY: 1, precise: false),
              case .zoom(let wheelOut)? = ImageViewportScrollAction.route(deltaX: 0, deltaY: -1, precise: false) else {
            preconditionFailure("Mouse wheel must zoom, not pan")
        }
        precondition(wheelIn > 1 && wheelOut < 1)
        near(wheelIn * wheelOut, 1, "wheel directions reverse each other")
        precondition(ImageViewportScrollAction.route(deltaX: .nan, deltaY: 0, precise: true) == nil)
        var input = ImageViewportInputState()
        precondition(!input.space(down: true, canvasFocused: false, editingText: false, commandModified: false))
        precondition(!input.space(down: true, canvasFocused: true, editingText: true, commandModified: false), "Prompt spaces must remain text")
        precondition(!input.space(down: true, canvasFocused: true, editingText: false, commandModified: true), "System shortcuts must remain available")
        precondition(input.space(down: true, canvasFocused: true, editingText: false, commandModified: false))
        precondition(input.pausesSelection, "Space must pause painting before mouse down")
        input.beginPointer(at: CGPoint(x: 100, y: 200))
        precondition(input.dragPointer(to: CGPoint(x: 111.5, y: 193.25)) == CGSize(width: 11.5, height: -6.75))
        precondition(input.spaceDragging)
        precondition(input.space(down: false, canvasFocused: false, editingText: false, commandModified: false))
        precondition(input.pausesSelection, "Releasing Space mid-drag must not paint the remaining drag")
        precondition(input.endPointer() && !input.pausesSelection)
        input.beginPointer(at: .zero)
        precondition(input.dragPointer(to: CGPoint(x: 20, y: 30)) == nil, "Ordinary brush drags must pass through")
        precondition(!input.endPointer())
        // Middle-button drag pans on its own, without Space and without touching a brush drag.
        precondition(input.dragMiddle(to: CGPoint(x: 5, y: 5)) == nil, "A middle drag needs its button press")
        input.beginMiddleDrag(at: CGPoint(x: 10, y: 10))
        precondition(!input.pausesSelection, "Middle-button pan must not hold Space state")
        precondition(input.dragMiddle(to: CGPoint(x: 22, y: 4)) == CGSize(width: 12, height: -6))
        precondition(input.dragMiddle(to: CGPoint(x: 20, y: 9)) == CGSize(width: -2, height: 5))
        precondition(input.endMiddleDrag() && !input.endMiddleDrag(), "Middle release must end the pan once")
        precondition(input.dragMiddle(to: CGPoint(x: 30, y: 30)) == nil)
        input.beginMiddleDrag(at: .zero)
        _ = input.space(down: true, canvasFocused: true, editingText: false, commandModified: false)
        input.reset()
        precondition(input.dragMiddle(to: CGPoint(x: 1, y: 1)) == nil, "Losing key window must end a middle pan")
        precondition(!input.pausesSelection, "Losing key window must release Space")
        precondition(!ImageViewportInputState.requiresKeyWindow(scrollOrMagnify: true), "Wheel and pinch must work in a window that is not key")
        precondition(ImageViewportInputState.requiresKeyWindow(scrollOrMagnify: false), "Keys and clicks stay with the key window")
        let imageRect = CGRect(x: 30, y: 20, width: 100, height: 100)
        precondition(ImageViewportInputState.fitsOnDoubleClick(clickCount: 2, point: .zero, imageRect: imageRect, spaceHeld: false))
        precondition(!ImageViewportInputState.fitsOnDoubleClick(clickCount: 2, point: CGPoint(x: 50, y: 50), imageRect: imageRect, spaceHeld: false), "Image double-click must not steal selection")
        precondition(!ImageViewportInputState.fitsOnDoubleClick(clickCount: 1, point: .zero, imageRect: imageRect, spaceHeld: false))
        print("PASS: viewport geometry 50–800%, cursor anchors, wheel zoom versus precise pan, Space focus/text/drag lifecycle, and empty-canvas double-click fit")

        // A local monitor sees every window's events: the canvas may act only on its own.
        final class Window {}
        let generate = Window(), editor = Window()
        let canvas = CGRect(x: 240, y: 60, width: 600, height: 420), inside = CGPoint(x: 500, y: 260)
        func accepts(_ window: Window?, key: Bool = true, sheet: Bool = false, modal: Bool = false,
                     at point: CGPoint = inside, overlays: [CGRect] = []) -> Bool {
            ImageViewportEventScope.accepts(eventWindow: window.map { ObjectIdentifier($0) },
                canvasWindow: ObjectIdentifier(generate), canvasWindowIsKey: key, canvasWindowHasSheet: sheet,
                appHasModalWindow: modal, point: point, canvas: canvas, overlays: overlays)
        }
        precondition(accepts(generate), "The canvas must zoom on its own window's scrolls")
        precondition(!accepts(editor), "Edit image, Gallery and Reference windows must keep their scrolls")
        precondition(!accepts(nil), "Window-less events must pass through")
        precondition(!accepts(generate, key: false), "A background Generate window must not take scrolls")
        precondition(!accepts(generate, sheet: true), "The Save as card sheet must keep its scrolls")
        precondition(!accepts(generate, modal: true), "Open and Save panels must keep their scrolls")
        precondition(!accepts(generate, at: CGPoint(x: 120, y: 260)), "Scrolls outside the canvas must pass through")
        precondition(!accepts(generate, overlays: [CGRect(x: 420, y: 200, width: 300, height: 200)]),
                     "A settings or Region panel drawn over the canvas must keep its scrolls")
        precondition(accepts(generate, overlays: [CGRect(x: 0, y: 0, width: 100, height: 100)]))
        print("PASS: canvas event scope accepts only its own key window, outside sheets, modal panels and overlays")
    }
}
