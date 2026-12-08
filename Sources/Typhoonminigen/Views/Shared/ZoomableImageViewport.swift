import AppKit
import SwiftUI

/// Reusable image workspace. The content receives its exact displayed size, so
/// image overlays and selection gestures share the same coordinate system.
struct ZoomableImageViewport<Content: View>: View {
    let imageSize: CGSize
    let handTool: Binding<Bool>?
    let canvasFocused: Bool
    let onCanvasFocus: () -> Void
    let onSpacePanning: (Bool) -> Void
    @FocusState private var viewportFocused: Bool
    @State private var spacePanning = false
    private let content: (CGSize) -> Content
    @State private var transform = ImageViewportTransform()
    @State private var dragTranslation: CGSize = .zero
    @State private var viewportSize: CGSize = .zero

    init(imageSize: CGSize, handTool: Binding<Bool>? = nil,
         canvasFocused: Bool = false, onCanvasFocus: @escaping () -> Void = {},
         onSpacePanning: @escaping (Bool) -> Void = { _ in },
         @ViewBuilder content: @escaping (CGSize) -> Content) {
        self.imageSize = imageSize
        self.handTool = handTool
        self.canvasFocused = canvasFocused
        self.onCanvasFocus = onCanvasFocus
        self.onSpacePanning = onSpacePanning
        self.content = content
    }

    private var canDrag: Bool { !spacePanning && (handTool?.wrappedValue ?? true) }
    private var pixelScale: CGFloat { ImageViewportTransform.fitScale(image: imageSize, viewport: viewportSize) * transform.zoom }
    private var center: CGPoint { CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2) }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button(L10n.tr("Fit to window")) { transform.fit() }
                    .accessibilityIdentifier("imageViewport.fit")
                Button(L10n.tr("Full size")) { setPixelScale(1) }
                    .accessibilityIdentifier("imageViewport.fullSize")
                if let handTool {
                    Button { handTool.wrappedValue.toggle() } label: {
                        Label(L10n.tr("Hand"), systemImage: "hand.draw")
                    }
                    .tint(handTool.wrappedValue ? .fxAccent : .fxText2)
                    .accessibilityAddTraits(handTool.wrappedValue ? .isSelected : [])
                    .accessibilityIdentifier("imageViewport.hand")
                }
                Spacer(minLength: 2)
                Button { zoom(by: 1 / 1.25, around: center) } label: { Image(systemName: "minus.magnifyingglass") }
                    .accessibilityLabel(L10n.tr("Zoom out"))
                Menu {
                    ForEach([50, 100, 200, 300, 400, 800], id: \.self) { percent in
                        Button("\(percent)%") { setPixelScale(CGFloat(percent) / 100) }
                    }
                } label: {
                    Text("\(Int((pixelScale * 100).rounded()))%")
                        .font(.fxMono(11)).frame(minWidth: 48)
                }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel(L10n.tr("Zoom"))
                .accessibilityIdentifier("imageViewport.zoom")
                Button { zoom(by: 1.25, around: center) } label: { Image(systemName: "plus.magnifyingglass") }
                    .accessibilityLabel(L10n.tr("Zoom in"))
            }
            .buttonStyle(.borderless).font(.fx(11))
            .padding(.horizontal, 10).padding(.top, 8)
            .help(L10n.tr("Mouse wheel or pinch to zoom; two-finger scroll to pan. Hold Space and drag to pan. Double-click empty canvas or press ⌘0 to fit; ⌘+ and ⌘− zoom."))
            GeometryReader { geometry in
                let rect = transform.imageRect(image: imageSize, viewport: geometry.size)
                ZStack(alignment: .topLeading) {
                    Color.fxCanvas
                    content(rect.size)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .clipped()
                .simultaneousGesture(DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard canDrag else { return }
                        transform.pan(by: CGSize(width: value.translation.width - dragTranslation.width,
                                                 height: value.translation.height - dragTranslation.height))
                        dragTranslation = value.translation
                    }
                    .onEnded { _ in dragTranslation = .zero })
                .focusable(handTool == nil)
                .focused($viewportFocused)
                .background(ImageViewportEvents(imageRect: rect,
                    canvasFocused: canvasFocused || viewportFocused,
                    onCanvasFocus: {
                        if handTool == nil { viewportFocused = true }
                        onCanvasFocus()
                    },
                    onSpacePanning: { active in
                        spacePanning = active
                        onSpacePanning(active)
                    },
                    onPan: { transform.pan(by: $0) },
                    onZoom: { factor, point in zoom(by: factor, around: point) },
                    onFit: { transform.fit() }))
                .onAppear { viewportSize = geometry.size }
                .onChange(of: geometry.size) { _, size in viewportSize = size }
            }
        }
        .onChange(of: imageSize) { _, _ in transform.fit() }
    }

    private func zoom(by factor: CGFloat, around anchor: CGPoint) {
        transform.zoom(to: transform.zoom * factor, around: anchor, image: imageSize, viewport: viewportSize)
    }

    private func setPixelScale(_ scale: CGFloat) {
        transform.zoom(to: scale / ImageViewportTransform.fitScale(image: imageSize, viewport: viewportSize),
                       around: center, image: imageSize, viewport: viewportSize)
    }
}

/// Observe only this visible viewport's window. The NSView never intercepts
/// clicks, so SwiftUI keeps native accessibility and precise brush gestures.
private struct ImageViewportEvents: NSViewRepresentable {
    var imageRect: CGRect
    var canvasFocused: Bool
    var onCanvasFocus: () -> Void
    var onSpacePanning: (Bool) -> Void
    var onPan: (CGSize) -> Void
    var onZoom: (CGFloat, CGPoint) -> Void
    var onFit: () -> Void

    func makeNSView(context: Context) -> EventView {
        let view = EventView()
        view.install()
        return view
    }
    func updateNSView(_ view: EventView, context: Context) {
        view.imageRect = imageRect; view.canvasFocused = canvasFocused
        view.onCanvasFocus = onCanvasFocus; view.onSpacePanning = onSpacePanning
        view.onPan = onPan; view.onZoom = onZoom; view.onFit = onFit
    }
    static func dismantleNSView(_ view: EventView, coordinator: ()) { view.uninstall() }

    final class EventView: NSView {
        var imageRect: CGRect = .zero
        var canvasFocused = false
        var onCanvasFocus: () -> Void = {}
        var onSpacePanning: (Bool) -> Void = { _ in }
        var onPan: (CGSize) -> Void = { _ in }
        var onZoom: (CGFloat, CGPoint) -> Void = { _, _ in }
        var onFit: () -> Void = {}
        private var monitor: Any?
        private var input = ImageViewportInputState()
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func install() {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResigned(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: nil)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .keyDown, .keyUp,
                                                                   .leftMouseDown, .leftMouseDragged, .leftMouseUp, .mouseMoved,
                                                                   .otherMouseDown, .otherMouseDragged, .otherMouseUp]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, !self.visibleRect.isEmpty,
                      window.isKeyWindow || !ImageViewportInputState.requiresKeyWindow(
                          scrollOrMagnify: event.type == .scrollWheel || event.type == .magnify) else { return event }
                var point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if event.type == .keyDown || event.type == .keyUp {
                    if event.keyCode == 49 {
                        let editingText = window.firstResponder is NSTextView
                        if self.input.space(down: event.type == .keyDown, canvasFocused: self.canvasFocused,
                                            editingText: editingText,
                                            commandModified: !event.modifierFlags.intersection([.command, .control, .option]).isEmpty) {
                            self.updatePanning()
                            return nil
                        }
                    }
                    guard event.type == .keyDown, event.modifierFlags.contains(.command),
                          event.modifierFlags.intersection([.control, .option]).isEmpty else { return event }
                    if !self.visibleRect.contains(point) { point = CGPoint(x: self.bounds.midX, y: self.bounds.midY) }
                    switch event.charactersIgnoringModifiers {
                    case "+", "=": self.onZoom(1.25, point)
                    case "-": self.onZoom(1 / 1.25, point)
                    case "0": self.onFit()
                    default: return event
                    }
                    return nil
                }
                point = self.convert(event.locationInWindow, from: nil)
                if event.type == .otherMouseDown || event.type == .otherMouseDragged || event.type == .otherMouseUp {
                    // Middle button (number 2) pans; other buttons keep their own meaning.
                    guard event.buttonNumber == 2 else { return event }
                    switch event.type {
                    case .otherMouseDown:
                        guard self.visibleRect.contains(point) else { return event }
                        self.input.beginMiddleDrag(at: point)
                        return nil
                    case .otherMouseDragged:
                        guard let delta = self.input.dragMiddle(to: point) else { return event }
                        self.onPan(delta)
                        return nil
                    default:
                        return self.input.endMiddleDrag() ? nil : event
                    }
                }
                if event.type == .mouseMoved {
                    if self.input.spaceHeld, self.visibleRect.contains(point) { self.updatePanning() }
                    return event
                }
                if event.type == .leftMouseUp {
                    let consumed = self.input.endPointer()
                    self.updatePanning()
                    return consumed ? nil : event
                }
                if event.type == .leftMouseDragged {
                    if let delta = self.input.dragPointer(to: point) {
                        self.onPan(delta)
                        self.updatePanning()
                        return nil
                    }
                    return event
                }
                guard self.visibleRect.contains(point) else { return event }
                if event.type == .leftMouseDown {
                    self.onCanvasFocus()
                    if ImageViewportInputState.fitsOnDoubleClick(clickCount: event.clickCount, point: point,
                                                                imageRect: self.imageRect, spaceHeld: self.input.spaceHeld) {
                        self.onFit()
                        return nil
                    }
                    self.input.beginPointer(at: point)
                    return self.input.spaceHeld ? nil : event
                }
                let action = event.type == .magnify
                    ? ImageViewportScrollAction.magnify(by: event.magnification)
                    : ImageViewportScrollAction.route(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                                      precise: event.hasPreciseScrollingDeltas)
                if let action {
                    switch action {
                    case .pan(let delta): self.onPan(delta)
                    case .zoom(let factor): self.onZoom(factor, point)
                    }
                }
                return nil
            }
        }
        private func updatePanning() {
            onSpacePanning(input.pausesSelection)
            if input.spaceDragging { NSCursor.closedHand.set() }
            else if input.spaceHeld { NSCursor.openHand.set() }
            else { NSCursor.arrow.set() }
        }
        @objc private func windowResigned(_ notification: Notification) {
            guard let resigned = notification.object as? NSWindow, resigned === window else { return }
            input.reset()
            updatePanning()
        }
        func uninstall() {
            // SwiftUI dismantles this NSView while invalidating its graph. Calling any
            // view callback here writes @State during GraphHost.invalidate and traps
            // Swift's exclusivity check. Only native/local state may change on teardown.
            onCanvasFocus = {}
            onSpacePanning = { _ in }
            onPan = { _ in }
            onZoom = { _, _ in }
            onFit = {}
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            input.reset()
        }
    }
}

// NSImage.size can contain DPI-scaled points; zoom percentages use raster pixels.
extension NSImage {
    var viewportPixelSize: CGSize {
        if let representation = representations.max(by: { $0.pixelsWide < $1.pixelsWide }),
           representation.pixelsWide > 0, representation.pixelsHigh > 0 {
            return CGSize(width: representation.pixelsWide, height: representation.pixelsHigh)
        }
        return size
    }
}
