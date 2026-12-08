import AppKit
import SwiftUI
import Observation

/// The production composer, panel and placement in a visible NSWindow.
/// No app startup, stores, user defaults domain, keychain or inference is linked here.
@MainActor enum PopoverPlacementChecks {
    static func run(interactive: Bool) throws {
        NSApplication.shared.setActivationPolicy(.regular)
        let state = PopoverFixtureState()
        AppAppearance.shared.theme = .porcelain
        let host = NSHostingView(rootView: PopoverWorkspace(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 860, height: 600),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Typhoon — isolated popover check"
        window.contentMinSize = CGSize(width: 640, height: 480)
        window.contentView = host
        window.isReleasedWhenClosed = false
        let screen = (window.screen ?? NSScreen.main)!.visibleFrame
        window.setFrameOrigin(CGPoint(x: screen.minX + 24, y: screen.minY + 24))
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }

        if interactive {
            window.center()
            let delegate = LiveWindowDelegate()
            window.delegate = delegate
            print("READY: isolated live popovers; close the window to finish", terminator: "\n")
            fflush(stdout)
            withExtendedLifetime(delegate) { NSApplication.shared.run() }
            return
        }

        let large = CGSize(width: min(1440, screen.width - 48), height: min(900, screen.height - 72))
        for size in [CGSize(width: 640, height: 480), CGSize(width: 860, height: 600), large] {
            window.setContentSize(size)
            // Leave usable desktop space below the composer. With the wrong edge a short
            // popover fits there and opens down; testing only at the screen bottom masks it.
            window.setFrameOrigin(CGPoint(x: screen.minX + 24,
                                          y: screen.minY + max(24, min(300, screen.height - size.height - 44))))
            pump()
            for panel in PopoverFixturePanel.allCases {
                state.expanded = false
                state.active = panel
                pump()
                try verify(state, host: host, panel: panel, size: size)
                // Keep the SAME panel open while moving/resizing its window and while
                // the composer gains an extra status row (render/download feedback).
                window.setContentSize(CGSize(width: 720, height: 520))
                state.showStatus = true
                pump()
                try verify(state, host: host, panel: panel, size: CGSize(width: 720, height: 520))
                window.setContentSize(size)
                state.showStatus = false
                pump()
                try verify(state, host: host, panel: panel, size: size)
                // Growing an already-presented short panel must retain its upper attachment.
                if panel == .references {
                    state.expanded = true
                    pump()
                    try verify(state, host: host, panel: panel, size: size)
                    state.expanded = false
                    pump()
                    try verify(state, host: host, panel: panel, size: size)
                }
                state.active = nil
                pump()
                precondition(state.popups[panel]?.window == nil, "Panel failed to close")
            }
            // Direct switching without an intermediate dismissal must leave one panel.
            state.active = .styles
            pump()
            state.active = .settings
            pump()
            try verify(state, host: host, panel: .settings, size: size)
            state.active = nil
            pump()
        }
        print("PASS: all seven panels stay inside the workspace above their chips, including live resize, content growth, status changes, switching and reopen")
    }

    private static func verify(_ state: PopoverFixtureState, host: NSView,
                               panel: PopoverFixturePanel, size: CGSize) throws {
        guard let anchor = state.anchors[panel], let anchorWindow = anchor.window,
              let popup = state.popups[panel], let popupWindow = popup.window, popupWindow.isVisible else {
            throw CheckFailure(message: "Popover did not open: \(panel.rawValue)")
        }
        let chipRect = anchorWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let popupRect = popupWindow.convertToScreen(popup.convert(popup.bounds, to: nil))
        let workspace = anchorWindow.convertToScreen(host.convert(host.bounds, to: nil))
        guard popupWindow === anchorWindow,
              popupRect.minY >= chipRect.maxY + 7,
              popupRect.minX >= workspace.minX,
              popupRect.maxX <= workspace.maxX,
              popupRect.maxY <= workspace.maxY + 1,
              popupRect.minY >= workspace.minY,
              popupRect.height <= 521,
              popupRect.height > 100 else {
            throw CheckFailure(message: "Panel \(panel.rawValue) misplaced in \(size): chip=\(chipRect), popover=\(popupRect), workspace=\(workspace)")
        }
        print("PASS: \(panel.rawValue), \(Int(size.width))×\(Int(size.height)), height \(Int(popupRect.height)), above anchor")
    }

    private static func pump() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
    }

    private struct CheckFailure: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    private final class LiveWindowDelegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) { NSApplication.shared.stop(nil) }
    }
}

private enum PopoverFixturePanel: String, CaseIterable {
    case model = "Model", settings = "Size & LoRA", styles = "Styles", references = "References", more = "More", stats = "Stats", insights = "AI"
    var height: CGFloat {
        switch self {
        case .model: 160
        case .settings: 310
        case .styles: 900
        case .references: 120
        case .more: 180
        case .stats: 900
        case .insights: 190
        }
    }
}

@MainActor @Observable private final class PopoverFixtureState {
    var active: PopoverFixturePanel?
    var expanded = false
    var showStatus = false
    var value = 4
    var prompt = "Synthetic prompt — no generation or user data."
    @ObservationIgnored var anchors: [PopoverFixturePanel: NSView] = [:]
    @ObservationIgnored var popups: [PopoverFixturePanel: NSView] = [:]
}

private struct PopoverWorkspace: View {
    @Bindable var state: PopoverFixtureState
    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 12) {
                Text("Isolated UI check — click the chips below")
                    .font(.fx(14, weight: .medium)).padding()
                Color.fxCanvas.overlay { Text("Canvas").foregroundStyle(Color.fxText3) }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                if state.showStatus { Text("Synthetic render status").frame(height: 36) }
                GenerateComposer(prompt: $state.prompt, generateTitle: "Generate", canGenerate: false,
                                 onGenerate: {}, onQueue: {}, onSaveCard: {}, onImport: {}, onOpenQueue: {}) {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(PopoverFixturePanel.allCases, id: \.self) { panel in
                                Button(panel.rawValue) { state.active = state.active == panel ? nil : panel }
                                    .buttonStyle(FxSecondaryButtonStyle(height: 28))
                                    .background(WindowProbe { state.anchors[panel] = $0 })
                                    .compactSettingsAnchor(panel)
                            }
                        }
                    }.scrollIndicators(.hidden)
                } metadata: {
                    Text("1024 × 1024 · synthetic data").font(.fxMono(11))
                }
            }
            .padding(12)
            .compactSettingsOverlay(selection: $state.active, width: { $0 == .stats ? 300 : 390 }) { panel, width, height in
                CompactSettingsPanel(title: panel.rawValue, icon: "slider.horizontal.3",
                                     width: width, maxHeight: height,
                                     close: { state.active = nil }) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Synthetic controls").font(.fx(13, weight: .semibold))
                        Stepper("Steps: \(state.value)", value: $state.value, in: 1...30)
                        if panel == .references {
                            Toggle("Expand content", isOn: $state.expanded)
                        }
                        Spacer(minLength: 0)
                        Text("End of content").font(.fxMono(11))
                    }
                    .padding(12)
                    .frame(height: state.expanded ? 900 : panel.height)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fxCard(padding: 0, shadow: false)
                }
                .background(WindowProbe { state.popups[panel] = $0 })
            }
        }
        .foregroundStyle(Color.fxText)
        .fxPageBackground()
        .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
    }
}

private struct WindowProbe: NSViewRepresentable {
    let capture: (NSView) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { capture(view) }
}
