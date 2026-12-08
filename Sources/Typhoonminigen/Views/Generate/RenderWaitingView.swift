import SwiftUI
import AppKit

/// Decorative waiting surface only: no model work, image decoding or invented progress.
/// The timeline is scoped to the dot field so labels and the rest of Generate don't tick.
struct RenderWaitingView: View {
    let phase: String
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RenderWaitingSurface(phase: phase, progress: progress, reduceMotion: reduceMotion)
    }
}

/// Explicit presentation inputs also allow isolated previews without app/model state.
struct RenderWaitingSurface: View {
    let phase: String
    let progress: Double?
    let reduceMotion: Bool
    @State private var windowVisible = false

    private var percentage: Int? {
        guard let progress, progress.isFinite else { return nil }
        return Int((min(1, max(0, progress)) * 100).rounded(.down))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0,
                                    paused: reduceMotion || !windowVisible)) { timeline in
                RenderDotField(time: reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate)
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            HStack(alignment: .bottom, spacing: 12) {
                Text(phase)
                    .font(.fx(12, weight: .medium))
                    .foregroundStyle(Color.fxText2)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(Color.fxCanvas.opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
                Spacer(minLength: 0)
                if let percentage {
                    Text("\(percentage)%")
                        .font(.fxMono(18, weight: .medium))
                        .foregroundStyle(Color.fxText)
                        .fixedSize()
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Color.fxPanel, in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.fxText3.opacity(0.14)))
                }
            }
            .padding(18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RenderWindowVisibility { windowVisible = $0 })
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(phase))
        .accessibilityValue(Text(percentage.map { "\($0)%" } ?? ""))
        .accessibilityIdentifier("generate.renderWaiting")
    }
}

/// One immediate-mode canvas, with a bounded grid and batched fills rather than a
/// SwiftUI view/animation per dot. Broad waves keep the effect calm at 24 fps.
struct RenderDotField: View {
    let time: TimeInterval

    var body: some View {
        let color = Color.fxAccent
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let spacing = max(18.0, max(size.width, size.height) / 52.0)
            let columns = max(1, Int(size.width / spacing))
            let rows = max(1, Int(size.height / spacing))
            let originX = (size.width - Double(columns - 1) * spacing) / 2
            let originY = (size.height - Double(rows - 1) * spacing) / 2
            // Periodic phases avoid precision loss in long-running sessions.
            let t = time.truncatingRemainder(dividingBy: 120) * (.pi / 60)
            var paths = Array(repeating: Path(), count: 16)
            for row in 0..<rows {
                let y = originY + Double(row) * spacing
                let ny = y / size.height
                for column in 0..<columns {
                    let x = originX + Double(column) * spacing
                    let nx = x / size.width
                    let wave = (sin(nx * 5.5 + ny * 3.5 - t * 11)
                              + sin(ny * 6.0 - nx * 2.5 + t * 7) + 2) / 4
                    let edge = min(1, min(nx, 1 - nx) * 8) * min(1, min(ny, 1 - ny) * 8)
                    let intensity = max(0, min(1, wave * edge))
                    let radius = 0.75 + intensity * 2.0
                    let bucket = min(15, Int(intensity * 15))
                    paths[bucket].addEllipse(in: CGRect(x: x - radius, y: y - radius,
                                                       width: radius * 2, height: radius * 2))
                }
            }
            for bucket in paths.indices {
                context.fill(paths[bucket], with: .color(color.opacity(0.06 + Double(bucket) / 15 * 0.64)))
            }
        }
    }
}

/// Stop the timeline when its own window is hidden, minimized or fully occluded.
/// A second visible app window must not keep this canvas running in the background.
/// The main window uses the same signal to pause live telemetry.
struct RenderWindowVisibility: NSViewRepresentable {
    var onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> VisibilityView {
        let view = VisibilityView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: VisibilityView, context: Context) {
        nsView.onChange = onChange
    }

    static func dismantleNSView(_ nsView: VisibilityView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class VisibilityView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var lastVisible: Bool?
        private var delivery: Task<Void, Never>?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            let center = NotificationCenter.default
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(visibilityChanged), name: name, object: window)
                }
                for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(visibilityChanged), name: name, object: NSApp)
                }
            }
            reportVisibility()
        }

        @objc private func visibilityChanged(_ notification: Notification) { reportVisibility() }

        private func reportVisibility() {
            let visible = window.map { $0.isVisible && !$0.isMiniaturized
                && $0.occlusionState.contains(.visible) && !NSApp.isHidden } ?? false
            guard visible != lastVisible else { return }
            lastVisible = visible
            delivery?.cancel()
            // NSView attachment can happen during a SwiftUI update. Deliver next turn.
            delivery = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                self?.onChange?(visible)
            }
        }

        func stopObserving() {
            delivery?.cancel()
            delivery = nil
            NotificationCenter.default.removeObserver(self)
            onChange = nil
        }
    }
}
