import AppKit
import SwiftUI

extension View {
    /// An independently movable/resizable image workspace. All frame writes use
    /// AppRuntime's injected preferences, including the fail-closed test variant.
    func imageWorkspaceWindow<Item: Identifiable, Content: View>(
        item: Binding<Item?>, title: String, autosaveName: String,
        canClose: @escaping () -> Bool = { true },
        raiseSource: Int = 0, onBecomeKey: @escaping () -> Void = {},
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        background(ImageWorkspacePresenter(item: item, title: title, autosaveName: autosaveName,
                                           canClose: canClose, raiseSource: raiseSource, onBecomeKey: onBecomeKey,
                                           content: content).frame(width: 0, height: 0))
    }
}

/// A separate hosting view does not inherit the main window's environment: apply the app's
/// theme, accent tint and language the same way the main window does.
private struct WorkspaceRoot<Content: View>: View {
    let content: Content
    var body: some View {
        content
            .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
            .tint(Color.fxAccent)
            .environment(\.locale, L10n.locale)
    }
}

private struct ImageWorkspacePresenter<Item: Identifiable, Content: View>: NSViewRepresentable {
    @Binding var item: Item?
    let title: String
    let autosaveName: String
    let canClose: () -> Bool
    /// Each new value brings the window that hosts this presenter forward; the workspace stays open.
    let raiseSource: Int
    let onBecomeKey: () -> Void
    let content: (Item) -> Content

    func makeNSView(context: Context) -> NSView { NSView() }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.update(self, source: view.window)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.close() }

    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        var window: NSWindow?
        var host: NSHostingView<WorkspaceRoot<Content>>?
        var owner: ImageWorkspacePresenter?
        var closing = false
        private var presentedID: AnyHashable?
        private var raisedSource = 0

        func update(_ owner: ImageWorkspacePresenter, source: NSWindow?) {
            self.owner = owner
            if owner.raiseSource != raisedSource {
                raisedSource = owner.raiseSource
                // After the SwiftUI update: key-change observers may write view state.
                Task { @MainActor in source?.makeKeyAndOrderFront(nil) }
            }
            guard let item = owner.item else { close(); return }
            if let host, let window {
                host.rootView = WorkspaceRoot(content: owner.content(item))
                window.title = owner.title
                window.standardWindowButton(.closeButton)?.isEnabled = owner.canClose()
                // Another item shown in an open window (a different Gallery image, a new edit):
                // bring the window forward, or the change happens behind the main window.
                if AnyHashable(item.id) != presentedID {
                    presentedID = AnyHashable(item.id)
                    window.makeKeyAndOrderFront(nil)
                }
                return
            }
            presentedID = AnyHashable(item.id)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 850),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = owner.title
            window.identifier = NSUserInterfaceItemIdentifier(owner.autosaveName)
            let preferred = source?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
            window.minSize = CGSize(width: min(560, preferred.width), height: min(480, preferred.height))
            let host = NSHostingView(rootView: WorkspaceRoot(content: owner.content(item)))
            host.sizingOptions = []
            window.contentView = host
            let frame = ImageWorkspaceFrame.fitted(
                ImageWorkspaceFrame.read(key: owner.autosaveName, defaults: AppRuntime.defaults),
                screens: NSScreen.screens.map(\.visibleFrame), preferred: preferred)
            window.setFrame(frame, display: false)
            self.window = window; self.host = host
            window.delegate = self
            window.standardWindowButton(.closeButton)?.isEnabled = owner.canClose()
            window.makeKeyAndOrderFront(nil)
        }

        func close() {
            guard let window else { return }
            saveFrame()
            closing = true
            window.delegate = nil
            window.close()
            window.contentView = nil
            self.window = nil; host = nil
            presentedID = nil
            closing = false
        }

        func saveFrame() {
            guard let window, let owner else { return }
            ImageWorkspaceFrame.write(window.frame, key: owner.autosaveName, defaults: AppRuntime.defaults)
        }
        func windowDidMove(_ notification: Notification) { saveFrame() }
        func windowDidResize(_ notification: Notification) { saveFrame() }
        func windowShouldClose(_ sender: NSWindow) -> Bool { owner?.canClose() ?? true }
        func windowDidBecomeKey(_ notification: Notification) {
            // Key changes can arrive inside a SwiftUI update; observed state changes after it.
            let action = owner?.onBecomeKey
            Task { @MainActor in action?() }
        }
        func windowWillClose(_ notification: Notification) {
            saveFrame()
            guard !closing else { return }
            owner?.item = nil
            window?.contentView = nil
            window = nil; host = nil
            presentedID = nil
        }
    }
}
