import SwiftUI
import UniformTypeIdentifiers

// Reusable indicator and control atoms: dot, sparkline, ring, meter, buttons, steppers,
// drop zone, flow layout.

enum FxTone { case ok, amber, danger, idle }

/// Status dot with optional soft glow ring + gentle "breathing" when `live`
/// (opacity 1 → 0.35 → 1, ~2.6s ease-in-out — not a hard blink; off under Reduce Motion).
struct FxDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var tone: FxTone = .ok
    var live: Bool = false
    var size: CGFloat = 8

    @State private var breathe = false

    private var color: Color {
        switch tone { case .ok: .fxOk; case .amber: .fxAccent; case .danger: .fxDanger; case .idle: .fxText3 }
    }
    private var glow: Color {
        switch tone { case .ok: .fxOkSoft; case .amber: .fxAccentSoft; case .danger: .fxDangerSoft; case .idle: .clear }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .opacity(tone == .idle ? 0.6 : (breathe ? 0.35 : 1))
            .background(Circle().fill(glow).frame(width: size + 6, height: size + 6))
            .accessibilityHidden(true)
            .onAppear { if live && !reduceMotion { startBreathing() } }
            .onChange(of: live) { _, on in on && !reduceMotion ? startBreathing() : stopBreathing() }
            .onChange(of: reduceMotion) { _, reduced in reduced || !live ? stopBreathing() : startBreathing() }
    }

    private func startBreathing() {
        withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { breathe = true }
    }
    private func stopBreathing() {
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { breathe = false }
    }
}

/// Mini line chart with a soft gradient fill beneath the stroke.
struct Sparkline: View {
    var data: [Double]
    var color: Color = .fxAccent

    var body: some View {
        Canvas { ctx, size in
            guard data.count > 1 else { return }
            let minV = data.min() ?? 0
            let maxV = data.max() ?? 1
            let span = (maxV - minV) == 0 ? 1 : (maxV - minV)
            func pt(_ i: Int) -> CGPoint {
                let x = CGFloat(i) / CGFloat(data.count - 1) * size.width
                let y = size.height - 2 - CGFloat((data[i] - minV) / span) * (size.height - 4)
                return CGPoint(x: x, y: y)
            }
            var line = Path()
            line.move(to: pt(0))
            for i in 1..<data.count { line.addLine(to: pt(i)) }

            var area = line
            area.addLine(to: CGPoint(x: size.width, y: size.height))
            area.addLine(to: CGPoint(x: 0, y: size.height))
            area.closeSubpath()
            ctx.fill(area, with: .linearGradient(
                Gradient(colors: [color.opacity(0.22), color.opacity(0)]),
                startPoint: CGPoint(x: size.width / 2, y: 0),
                endPoint: CGPoint(x: size.width / 2, y: size.height)))
            ctx.stroke(line, with: .color(color),
                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Circular progress ring (track + accent arc, rounded caps, starts at top).
struct Ring: View {
    var pct: Double          // 0…1
    var size: CGFloat = 66
    var lineWidth: CGFloat = 6

    var body: some View {
        ZStack {
            Circle().stroke(Color.fxInset, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0, min(1, pct)))
                .stroke(Color.fxAccent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.4), value: pct)
        }
        .frame(width: size, height: size)
    }
}

/// Horizontal progress meter (6pt). Accent colour by default, ok colour via `ok`.
struct Meter: View {
    var value: Double        // 0…1
    var ok: Bool = false
    var height: CGFloat = 6

    /// `part / whole` clamped to 0…1; 0 when `whole` is not positive.
    static func fraction(_ part: Double, _ whole: Double) -> Double {
        whole > 0 ? max(0, min(1, part / whole)) : 0
    }

    var body: some View {
        GeometryReader { geo in
            Capsule(style: .continuous).fill(Color.fxInset)
                .overlay(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(LinearGradient(
                            colors: ok ? [.fxOkDeep, .fxOk] : [.fxAccentDeep, .fxAccent],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(0, min(1, value)) * geo.size.width)
                }
        }
        .frame(height: height)
    }
}

/// Version tag — green status dot + mono version and build (status bar, bottom-left).
struct BuildBadge: View {
    var version: String

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color.fxGreen).frame(width: 6, height: 6)
            Text(L10n.tr("VERSION \(version) BUILD \(AppVersion.build)")).font(.fxMono(11)).foregroundStyle(Color.fxHdrMuted)
        }
    }
}

/// 15px section title (bold).
struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text).font(.fx(15, weight: .bold)).foregroundStyle(Color.fxText).tracking(0.2)
    }
}

// MARK: Button styles

/// Settings icons share a centered slot so glyph proportions do not move their labels.
struct FxSettingsLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 8) {
            configuration.icon
                .symbolRenderingMode(.monochrome)
                .frame(width: 16, height: 16)
            configuration.title
        }
    }
}

/// Primary button: accent gradient, on-accent text, faint hairline border.
struct FxPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var height: CGFloat = 34
    var fullWidth: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.fx(13, weight: .semibold))
            .foregroundStyle(Color.fxOnAccent)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: height)
            .padding(.horizontal, 16)
            .background(
                LinearGradient(colors: [.fxAccent, .fxAccentDeep], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: FxRadius.button, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: FxRadius.button, style: .continuous).strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.82 : 1))
    }
}

/// Secondary button — inset surface + hairline, hover highlight.
struct FxSecondaryButtonStyle: ButtonStyle {
    var height: CGFloat = 34
    var accentText: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, height: height, accentText: accentText, ghost: false)
    }
}

/// Ghost button — transparent until hover.
struct FxGhostButtonStyle: ButtonStyle {
    var height: CGFloat = 30
    var accentText: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, height: height, accentText: accentText, ghost: true)
    }
}

private struct HoverBody: View {
    @Environment(\.isEnabled) private var isEnabled
    let configuration: ButtonStyle.Configuration
    var height: CGFloat
    var accentText: Bool
    var ghost: Bool
    @State private var hover = false
    var body: some View {
        configuration.label
            .font(.fx(13, weight: .semibold))
            .foregroundStyle(accentText ? Color.fxAccent : Color.fxText)
            .frame(height: height)
            .padding(.horizontal, 14)
            .background(
                (hover ? Color.fxHover : (ghost ? Color.clear : Color.fxInset)),
                in: RoundedRectangle(cornerRadius: FxRadius.button, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: FxRadius.button, style: .continuous)
                .strokeBorder(ghost ? Color.clear : Color.fxBorder, lineWidth: 1))
            .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.7 : 1))
            .onHover { hover = $0 }
            .contentShape(Rectangle())
    }
}

/// 30×30 square icon button (inset, accent on hover).
struct FxIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    var destructive: Bool = false
    func makeBody(configuration: Configuration) -> some View {
        IconHover(configuration: configuration, size: size, destructive: destructive)
    }
    private struct IconHover: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: ButtonStyle.Configuration
        var size: CGFloat
        var destructive: Bool
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(.system(size: 14))
                .foregroundStyle(hover ? (destructive ? Color.fxDanger : Color.fxAccent) : Color.fxText3)
                .frame(width: size, height: size)
                .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
                .opacity(!isEnabled ? 0.45 : (configuration.isPressed ? 0.7 : 1))
                .onHover { hover = $0 }
        }
    }
}

/// A dimension's draft text stays local; only a validated commit reaches its integer binding.
/// Shared by Generate and Queue. Optional buttons commit the draft before taking a step.
struct FxDimensionField: View {
    let label: String
    @Binding var value: Int
    var grain: Int = ReferenceSize.grain
    var step: Int? = nil
    /// A parent can expose its buffer so capture actions also commit a focused field.
    var text: Binding<String>? = nil
    @State private var draft = ""
    @State private var draftBase: Int? = nil
    @FocusState private var focused: Bool
    private var draftText: Binding<String> { text ?? $draft }

    var body: some View {
        HStack(spacing: 6) {
            if let step { pm("minus", delta: -step) }
            TextField(label, text: draftText)
                .textFieldStyle(.plain)
                .font(.fxMono(12)).foregroundStyle(Color.fxText)
                .multilineTextAlignment(.center)
                .frame(minWidth: 44)
                .focused($focused)
                .accessibilityLabel(label)
                .accessibilityHint(L10n.tr("Type a size in pixels. Press Return or leave the field to apply."))
                .onSubmit { commit() }
                .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
            if let step { pm("plus", delta: step) }
        }
        .onAppear { draftBase = value; if text == nil { draft = String(value) } }
        .onChange(of: value) { _, newValue in draftBase = newValue; draftText.wrappedValue = String(newValue) }
        .onChange(of: grain) { _, _ in
            value = ReferenceSize.snap(value, grain: grain)
            draftBase = value
            draftText.wrappedValue = String(value)
        }
    }

    private func commit() {
        // An aspect/recipe change can arrive before SwiftUI delivers onChange, then blur.
        if draftBase == value {
            value = ReferenceSize.committed(draftText.wrappedValue, previous: value, grain: grain)
        }
        draftBase = value
        draftText.wrappedValue = String(value)
    }

    private func pm(_ symbol: String, delta: Int) -> some View {
        Button {
            commit()
            value = ReferenceSize.snap(value + delta, grain: grain)
            draftBase = value
            draftText.wrappedValue = String(value)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.fxText3)
                .frame(width: 24, height: 24)
                .background(Color.fxHover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol == "minus" ? L10n.tr("Decrease \(label)") : L10n.tr("Increase \(label)"))
        .accessibilityValue(String(value))
        .disabled(!focused && (delta < 0 ? value <= ReferenceSize.minSide : value >= ReferenceSize.maxSide))
    }
}

/// Custom "− [number] +" stepper with a label above; dimensions can opt into typing.
struct FxStepper: View {
    let label: String
    @Binding var value: Int
    var range: ClosedRange<Int>
    var step: Int
    var editableDimension = false
    var grain: Int = ReferenceSize.grain
    var text: Binding<String>? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).fxLabel()
            Group {
                if editableDimension {
                    FxDimensionField(label: label, value: $value, grain: grain, step: step, text: text)
                } else {
                    HStack(spacing: 6) {
                        pm("minus") { value = max(range.lowerBound, value - step) }
                        Spacer(minLength: 0)
                        Text(value.formatted(.number.grouping(.automatic).locale(L10n.locale)))
                            .font(.fxMono(12)).foregroundStyle(Color.fxText)
                            .frame(minWidth: 44)
                        Spacer(minLength: 0)
                        pm("plus") { value = min(range.upperBound, value + step) }
                    }
                }
            }
            .padding(.vertical, 4).padding(.horizontal, 8)
            .fxInsetField(radius: 8)
        }
    }

    private func pm(_ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color.fxText3)
                .frame(width: 24, height: 24)
                .background(Color.fxHover, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol == "minus" ? L10n.tr("Decrease \(label)") : L10n.tr("Increase \(label)"))
        .accessibilityValue(String(value))
        .disabled(symbol == "minus" ? value <= range.lowerBound : value >= range.upperBound)
    }
}

/// Resolve a dropped provider's file URL via `loadItem`, which vends the raw `file://` bytes.
/// `loadObject(ofClass: URL.self)` intermittently yields nil for Finder drags (the drop then
/// silently does nothing and the render records no reference path), while the item-based
/// load reliably returns the URL for an on-disk file. Companion to `FxDropZone`.
func fxResolveDroppedFileURL(_ provider: NSItemProvider,
                             completion: @escaping @Sendable (URL?) -> Void) {
    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        completion((item as? URL)
            ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            ?? (item as? String).flatMap { URL(string: $0) })
    }
}

/// Drop zone (dashed border) for file drops: references, LoRA files, training images.
struct FxDropZone<Content: View>: View {
    var isTargeted: Bool = false
    @ViewBuilder var content: () -> Content
    var body: some View {
        content()
            .frame(maxWidth: .infinity)
            .padding(16)
            .background(Color.fxInsetSoft, in: RoundedRectangle(cornerRadius: FxRadius.drop, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: FxRadius.drop, style: .continuous)
                    .strokeBorder(isTargeted ? Color.fxAccent : Color.fxBorderStrong,
                                  style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            )
    }
}

/// Simple left-to-right flow layout that wraps its subviews onto multiple rows.
struct FxFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(0, rows.count - 1))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: min(maxWidth, width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        var x: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if !current.items.isEmpty && x + size.width > maxWidth {
                rows.append(current)
                current = Row()
                x = 0
            }
            current.items.append(index)
            x += size.width + spacing
            current.width = max(current.width, x - spacing)
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
