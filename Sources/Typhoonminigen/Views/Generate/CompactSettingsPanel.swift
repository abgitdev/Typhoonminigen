import SwiftUI

extension View {
    func compactSettingsAnchor<Item: Hashable>(_ item: Item) -> some View {
        anchorPreference(key: CompactSettingsAnchors<Item>.self, value: .bounds) { [item: $0] }
    }

    /// Present inside the workspace, above the selected chip. A system popover may
    /// move or grow outside its parent window; these panels must never do that.
    func compactSettingsOverlay<Item: Hashable, Panel: View>(
        selection: Binding<Item?>, width: @escaping (Item) -> CGFloat,
        @ViewBuilder panel: @escaping (Item, CGFloat, CGFloat) -> Panel
    ) -> some View {
        overlayPreferenceValue(CompactSettingsAnchors<Item>.self) { anchors in
            GeometryReader { viewport in
                if let item = selection.wrappedValue, let anchor = anchors[item] {
                    let chip = viewport[anchor]
                    let inset: CGFloat = 12
                    let bottom = max(inset, chip.minY - 8)
                    let panelWidth = min(width(item), max(1, viewport.size.width - 2 * inset))
                    let panelHeight = min(520, max(1, bottom - inset))
                    let left = max(inset, min(chip.minX, viewport.size.width - inset - panelWidth))

                    // Canvas clicks dismiss; the chip row and prompt remain directly
                    // usable, including switching panels with one click.
                    Color.clear.contentShape(Rectangle())
                        .frame(height: bottom)
                        .onTapGesture { selection.wrappedValue = nil }
                        .accessibilityHidden(true)

                    panel(item, panelWidth, panelHeight)
                        .id(item)
                        .frame(width: panelWidth, height: panelHeight, alignment: .bottom)
                        .offset(x: left, y: bottom - panelHeight)
                }
            }
        }
    }
}

private struct CompactSettingsAnchors<Item: Hashable>: PreferenceKey {
    static var defaultValue: [Item: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [Item: Anchor<CGRect>],
                       nextValue: () -> [Item: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// A chip's panel hugs short content and scrolls only after reaching the window limit.
/// Measure inside the scroll view, where content keeps its natural height even when capped.
struct CompactSettingsPanel<Content: View>: View {
    let title: String
    let icon: String
    let width: CGFloat
    let maxHeight: CGFloat
    let close: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat = 1

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(title, systemImage: icon)
                    .labelStyle(FxSettingsLabelStyle())
                    .font(.fx(13, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 8)
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel(L10n.tr("Close panel"))
                    .keyboardShortcut(.cancelAction)
            }
            .foregroundStyle(Color.fxText).padding(.horizontal, 14)
            .frame(height: 44)
            Divider()
            ScrollView {
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: {
                        contentHeight = $0
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(contentHeight, max(1, maxHeight - 45)))
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .fxCard(padding: 0, radius: 12, glassControl: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
    }
}
