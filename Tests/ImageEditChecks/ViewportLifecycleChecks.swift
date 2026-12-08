import Foundation

@MainActor final class NSWindow {
    static let didResignKeyNotification = Notification.Name("FixtureWindowDidResignKey")
    var isKeyWindow = true
    var attachedSheet: NSWindow?
}
@MainActor let NSApp = FixtureApplication()
@MainActor final class FixtureApplication { var modalWindow: NSWindow? }
@MainActor class NSView: NSObject {
    var window: NSWindow?
    var isFlipped: Bool { false }
    func hitTest(_ point: NSPoint) -> NSView? { self }
    func convert(_ point: CGPoint, from: NSView?) -> CGPoint { point }
}
@MainActor final class NSEvent {
    enum EventType { case scrollWheel, magnify, otherMouseDown, otherMouseDragged, otherMouseUp, unrelated }
    let type: EventType
    let window: NSWindow?
    let locationInWindow: CGPoint
    var buttonNumber = 0
    var scrollingDeltaX: CGFloat = 0
    var scrollingDeltaY: CGFloat = 0
    var magnification: CGFloat = 0
    var hasPreciseScrollingDeltas = false
    init(_ type: EventType, window: NSWindow?, point: CGPoint) {
        self.type = type; self.window = window; locationInWindow = point
    }
    static var removed: [Int] = []
    static var eventTypes: Set<EventType> = []
    static var handler: ((NSEvent) -> NSEvent?)?
    static func addLocalMonitorForEvents(matching types: Set<EventType>, handler: @escaping (NSEvent) -> NSEvent?) -> Any? {
        eventTypes = types; self.handler = handler
        return 42
    }
    static func removeMonitor(_ token: Any) {
        let id = token as! Int
        removed.append(id)
        if id == 42 { handler = nil }
    }
    static func dispatch(_ event: NSEvent) -> NSEvent? {
        guard let handler, eventTypes.contains(event.type) else { return event }
        return handler(event)
    }
}
@MainActor final class NotificationCenter {
    static let `default` = NotificationCenter()
    var observers = Set<ObjectIdentifier>()
    private var selectors: [(observer: NSObject, selector: Selector, name: Notification.Name?)] = []
    func addObserver(_ observer: NSObject, selector: Selector, name: Notification.Name?, object: Any?) {
        observers.insert(ObjectIdentifier(observer)); selectors.append((observer, selector, name))
    }
    func removeObserver(_ observer: AnyObject) {
        observers.remove(ObjectIdentifier(observer)); selectors.removeAll { $0.observer === observer }
    }
    func post(name: Notification.Name, object: NSWindow) {
        for entry in selectors where entry.name == name {
            _ = entry.observer.perform(entry.selector, with: Notification(name: name, object: object))
        }
    }
}
@MainActor final class CallbackCapture {
    var calls = 0
    func called() { calls += 1 }
}
@MainActor final class EventHarness {
    var input = ImageViewportInputState()
    var monitor: Any?
    var onCanvasFocus: () -> Void = {}
    var onSpacePanning: (Bool) -> Void = { _ in }
    var onPan: (CGSize) -> Void = { _ in }
    var onZoom: (CGFloat, CGPoint) -> Void = { _, _ in }
    var onFit: () -> Void = {}
    // PRODUCTION_UNINSTALL
}

// PRODUCTION_GENERATE_MONITOR

@main enum ViewportLifecycleChecks {
    @MainActor static func main() {
        let view = EventHarness()
        let other = EventHarness()
        view.monitor = 17; other.monitor = 29
        NotificationCenter.default.observers = [ObjectIdentifier(view), ObjectIdentifier(other)]
        _ = view.input.space(down: true, canvasFocused: true, editingText: false, commandModified: false)
        view.input.beginPointer(at: .zero)
        _ = view.input.dragPointer(to: CGPoint(x: 4, y: 6))
        precondition(view.input.pausesSelection && view.input.spaceDragging)
        var capture: CallbackCapture? = CallbackCapture()
        weak var retainedCapture = capture
        view.onCanvasFocus = { [capture = capture!] in capture.called() }
        view.onSpacePanning = { [capture = capture!] _ in capture.called() }
        view.onPan = { [capture = capture!] _ in capture.called() }
        view.onZoom = { [capture = capture!] _, _ in capture.called() }
        view.onFit = { [capture = capture!] in capture.called() }
        view.uninstall()
        precondition(capture!.calls == 0, "Dismantle invoked a callback into an invalidating SwiftUI graph")
        precondition(!view.input.pausesSelection && !view.input.spaceDragging,
                     "Native Space/drag state survived teardown")
        precondition(view.monitor == nil && NSEvent.removed == [17])
        precondition(NotificationCenter.default.observers == [ObjectIdentifier(other)],
                     "Teardown removed another viewport's observer")
        // Late/reentrant native events must no longer reach closures retaining the old graph.
        view.onCanvasFocus(); view.onSpacePanning(false); view.onPan(.zero); view.onZoom(1, .zero); view.onFit()
        precondition(capture!.calls == 0, "Stale native event reached a dismantled view callback")
        capture = nil
        precondition(retainedCapture == nil, "Teardown retained the old SwiftUI callback graph")
        view.uninstall()
        precondition(NSEvent.removed == [17], "Repeated teardown removed the monitor twice")
        other.uninstall()
        precondition(NSEvent.removed == [17, 29] && NotificationCenter.default.observers.isEmpty)
        print("PASS viewport dismantle: no synchronous/late view callback, released captures, reset Space drag, scoped observer removal and idempotent monitor cleanup")
        checkGenerateMonitor()
    }

    @MainActor static func checkGenerateMonitor() {
        let view = MonitorView(), window = NSWindow(), otherWindow = NSWindow()
        view.window = window
        view.enabled = true
        view.canvasFrame = CGRect(x: 240, y: 60, width: 600, height: 420)
        view.install()
        let inside = CGPoint(x: 100, y: 120)
        let anchor = CGPoint(x: 340, y: 180)
        var zooms: [CGFloat] = [], points: [CGPoint] = [], pans: [CGSize] = []
        view.onZoom = { factor, point in zooms.append(factor); points.append(point) }
        view.onPan = { pans.append($0) }

        let pinch = NSEvent(.magnify, window: window, point: inside)
        pinch.magnification = 0.5
        precondition(NSEvent.dispatch(pinch) == nil && zooms == [1.5] && points == [anchor])
        let scroll = NSEvent(.scrollWheel, window: window, point: inside)
        scroll.scrollingDeltaX = 12; scroll.scrollingDeltaY = -4
        scroll.hasPreciseScrollingDeltas = true
        precondition(NSEvent.dispatch(scroll) == nil && pans == [CGSize(width: 12, height: -4)],
                     "Precise scroll must pan both axes even when middle-button pan is disabled at fit")
        scroll.hasPreciseScrollingDeltas = false; scroll.scrollingDeltaY = 1
        precondition(NSEvent.dispatch(scroll) == nil && abs(zooms[1] - 1.12) < 0.000_001 && points == [anchor, anchor])

        for event in [NSEvent(.scrollWheel, window: window, point: CGPoint(x: -20, y: 120)),
                      NSEvent(.magnify, window: otherWindow, point: inside),
                      NSEvent(.scrollWheel, window: nil, point: inside)] {
            precondition(NSEvent.dispatch(event) === event)
        }
        view.overlays = [CGRect(x: 330, y: 170, width: 80, height: 60)]
        precondition(NSEvent.dispatch(pinch) === pinch)
        view.overlays = []
        window.attachedSheet = otherWindow
        precondition(NSEvent.dispatch(scroll) === scroll)
        window.attachedSheet = nil
        NSApp.modalWindow = otherWindow
        precondition(NSEvent.dispatch(pinch) === pinch)
        NSApp.modalWindow = nil
        window.isKeyWindow = false
        precondition(NSEvent.dispatch(scroll) === scroll)
        window.isKeyWindow = true
        precondition(zooms.count == 2 && pans.count == 1, "Rejected events must never call the canvas")

        view.canPan = true
        let press = NSEvent(.otherMouseDown, window: window, point: inside)
        let drag = NSEvent(.otherMouseDragged, window: window, point: CGPoint(x: 104, y: 117))
        let release = NSEvent(.otherMouseUp, window: window, point: inside)
        press.buttonNumber = 3
        precondition(NSEvent.dispatch(press) === press, "Other buttons must pass through")
        press.buttonNumber = 2; drag.buttonNumber = 2; release.buttonNumber = 2
        precondition(NSEvent.dispatch(press) == nil && NSEvent.dispatch(drag) == nil && NSEvent.dispatch(release) == nil)
        precondition(pans.last == CGSize(width: 4, height: -3))
        // A started middle drag follows the pointer outside the canvas and across overlays until release.
        precondition(NSEvent.dispatch(press) == nil)
        let outsideDrag = NSEvent(.otherMouseDragged, window: window, point: CGPoint(x: -20, y: 120))
        outsideDrag.buttonNumber = 2
        precondition(NSEvent.dispatch(outsideDrag) == nil && pans.last == CGSize(width: -120, height: 0),
                     "Leaving the canvas must not stop the drag")
        view.overlays = [CGRect(x: 330, y: 170, width: 80, height: 60)]
        let overlayDrag = NSEvent(.otherMouseDragged, window: window, point: inside)
        overlayDrag.buttonNumber = 2
        precondition(NSEvent.dispatch(overlayDrag) == nil && pans.last == CGSize(width: 120, height: 0),
                     "Crossing an overlay must not stop the drag")
        let outsideRelease = NSEvent(.otherMouseUp, window: window, point: CGPoint(x: -20, y: 120))
        outsideRelease.buttonNumber = 2
        precondition(NSEvent.dispatch(outsideRelease) == nil && NSEvent.dispatch(drag) === drag,
                     "Release outside the canvas must end the drag")
        precondition(NSEvent.dispatch(press) === press, "A drag must still start only on the uncovered canvas")
        view.overlays = []
        let panCount = pans.count
        // A sheet, a modal or losing key ends the drag; the next drag events pass through.
        for interruption in 0..<4 {
            precondition(NSEvent.dispatch(press) == nil)
            switch interruption {
            case 0: window.attachedSheet = otherWindow
            case 1: NSApp.modalWindow = otherWindow
            case 2: window.isKeyWindow = false
            default:
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: otherWindow)
                precondition(NSEvent.dispatch(drag) == nil, "Another window resigning key ended this drag")
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            }
            let before = pans.count
            precondition(NSEvent.dispatch(drag) === drag)
            window.attachedSheet = nil; NSApp.modalWindow = nil; window.isKeyWindow = true
            precondition(NSEvent.dispatch(drag) === drag && NSEvent.dispatch(release) === release && pans.count == before,
                         "An interrupted drag kept moving the image")
        }
        precondition(pans.count == panCount + 1)

        // The canvas pan is bounded: nothing moves at fit, and a zoomed image keeps the centre covered.
        let fitted = CGSize(width: 600, height: 400)
        for delta in [CGSize(width: 900, height: -700), CGSize(width: -5, height: 3), CGSize(width: 1e9, height: 1e9)] {
            precondition(CanvasResultPan.clamped(delta, zoom: 1, fitted: fitted) == .zero, "A scroll at fit moved the image")
        }
        for zoom in [CGFloat(1.12), 2, 6] {
            var pan = CGSize.zero
            for _ in 0..<200 {   // a long momentum flick in one direction
                pan = CanvasResultPan.clamped(CGSize(width: pan.width + 40, height: pan.height - 25), zoom: zoom, fitted: fitted)
                precondition(abs(pan.width) < fitted.width * zoom / 2 && abs(pan.height) < fitted.height * zoom / 2,
                             "A zoomed image moved out of view")
            }
            precondition(pan == CGSize(width: fitted.width * (zoom - 1) / 2, height: -fitted.height * (zoom - 1) / 2))
        }

        var capture: CallbackCapture? = CallbackCapture()
        weak var retained = capture
        view.onZoom = { [capture = capture!] _, _ in capture.called() }
        view.onPan = { [capture = capture!] _ in capture.called() }
        let lateHandler = NSEvent.handler
        precondition(NotificationCenter.default.observers == [ObjectIdentifier(view)])
        view.uninstall()
        precondition(NotificationCenter.default.observers.isEmpty, "Teardown kept the key-window observer")
        view.onZoom(2, anchor); view.onPan(.zero)
        precondition(capture!.calls == 0)
        capture = nil
        precondition(retained == nil && NSEvent.handler == nil && NSEvent.dispatch(pinch) === pinch)
        precondition(lateHandler?(pinch) === pinch)
        view.uninstall()
        precondition(NSEvent.removed == [17, 29, 42])
        print("PASS Generate canvas monitor: pointer-anchored pinch, precise pan, wheel zoom, scope, middle drag past the canvas until release or interruption, bounded pan, and teardown")
    }
}
