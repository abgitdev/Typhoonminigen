import SwiftUI
import AppKit

/// Keep the gallery's actions reachable even with expanded receipts, long prompts,
/// or a small display. This shell owns no image loading, persistence, or model state.
struct GalleryDetailLayout<Content: View, Footer: View>: View {
    private let content: Content
    private let footer: Footer

    init(@ViewBuilder content: () -> Content, @ViewBuilder footer: () -> Footer) {
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(spacing: 12) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)

            footer
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 400, maxHeight: .infinity)
        .fxPageBackground()
    }
}
