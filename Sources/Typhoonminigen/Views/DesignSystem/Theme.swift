import SwiftUI
import AppKit

// Design tokens: the Amber, Storm, Porcelain, Aurora and Glass palettes, fonts, radii and surfaces.

extension Color {
    /// Hex with optional alpha, sRGB. e.g. `Color(hex: 0xD8A06E)`.
    init(hex: UInt, alpha: Double = 1) {
        let r = Double((hex >> 16) & 0xFF) / 255
        let g = Double((hex >> 8) & 0xFF) / 255
        let b = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    // Palette reads participate in SwiftUI observation without rebuilding the view tree.
    @MainActor static var fxBg: Color { palette(0x121317, 0x0B171C, 0xF5F0E7, 0x161221, 0xE5EEF5) }
    @MainActor static var fxSidebar: Color { palette(0x141519, 0x0D1D24, 0xECE5D8, 0x241929, 0xE9F1F8) }
    @MainActor static var fxPanel: Color { palette(0x1B1D22, 0x122932, 0xFFFCF5, 0x30223C, 0xF5F9FC) }
    @MainActor static var fxInset: Color { palette(0x131419, 0x091B22, 0xEEE7DD, 0x1B172B, 0xE6EFF6) }
    @MainActor static var fxInsetSoft: Color { palette(0x181A1F, 0x10232D, 0xF3EDE4, 0x282137, 0xEEF4F9) }
    @MainActor static var fxLogBg: Color { palette(0x0E0F11, 0x07171D, 0xE8E1D6, 0x13101E, 0xDEE8F0) }
    @MainActor static var fxText: Color { palette(0xECECED, 0xE1F1F0, 0x302F32, 0xF5EBF4, 0x182C40) }
    @MainActor static var fxText2: Color { palette(0xA4A6AD, 0xA1C0C1, 0x635B55, 0xCDBAD0, 0x465F74) }
    @MainActor static var fxText3: Color { palette(0x92959F, 0x86A9AF, 0x736359, 0xB7A2C1, 0x526E83) }
    @MainActor static var fxAccent: Color { palette(0xD8A06E, 0x65D3C5, 0x945632, 0xE8B2A0, 0x1464B4) }
    @MainActor static var fxAccentDeep: Color { palette(0xBB8350, 0x389D9D, 0x713E26, 0xC77A80, 0x0D488E) }
    @MainActor static var fxOnAccent: Color { palette(0x1C1308, 0x082221, 0xFFF9ED, 0x311621, 0xFFFFFF) }
    @MainActor static var fxOk: Color { palette(0x6FB9A0, 0x88C9A0, 0x356B52, 0x87D9C5, 0x247354) }
    @MainActor static var fxOkDeep: Color { palette(0x3F7A55, 0x3F8363, 0x28563F, 0x478B80, 0x18543D) }
    @MainActor static var fxDanger: Color { palette(0xE5685F, 0xFA9185, 0xB13F3E, 0xFFA8B9, 0xB73649) }
    @MainActor static var fxWarning: Color { palette(0xD8A06E, 0xE9B978, 0x885710, 0xEBC78C, 0x895B17) }
    @MainActor static var fxHdrBg: Color { palette(0x0D0F13, 0x08161C, 0xFBF7EF, 0x1D1528, 0xEAF2F9) }
    @MainActor static var fxHdrBorder: Color { palette(0x1A1E24, 0x24424C, 0xDDD2C2, 0x53405A, 0xC4D5E4) }
    @MainActor static var fxHdrText: Color { palette(0xE9E7E2, 0xE1F1F0, 0x302F32, 0xF5EBF4, 0x182C40) }
    @MainActor static var fxHdrMuted: Color { palette(0x969DAA, 0x9ABCC1, 0x635B55, 0xC6ADC8, 0x465F74) }
    @MainActor static var fxHdrFaint: Color { palette(0x8B92A0, 0x82A8B1, 0x78695F, 0xAA94B5, 0x526E83) }
    @MainActor static var fxHdrBtnBg: Color { palette(0x1B1F26, 0x15333E, 0xEAE0D2, 0x3B2A46, 0xD9E8F4) }
    @MainActor static var fxHdrBtnBorder: Color { palette(0x303640, 0x345864, 0xD0BCA6, 0x674C6D, 0xACCADF) }
    @MainActor static var fxEmber: Color { palette(0xDD9B5F, 0x65D3C5, 0x945632, 0xE8B2A0, 0x1464B4) }
    @MainActor static var fxEmberHi: Color { palette(0xEEBD8A, 0xADF5DC, 0x713E26, 0xF4D0B8, 0x115B9F) }
    @MainActor static var fxEmberDeep: Color { palette(0xB87840, 0x389D9D, 0x713E26, 0xC77A80, 0x0D488E) }
    @MainActor static var fxOnEmber: Color { palette(0x1A120A, 0x082221, 0xFFF9ED, 0x311621, 0xFFFFFF) }
    @MainActor static var fxGreen: Color { palette(0x5CC685, 0x88C9A0, 0x356B52, 0x87D9C5, 0x247354) }
    @MainActor static var fxCanvasTop: Color { palette(0x1C1D21, 0x102D36, 0xF9F5ED, 0x35253F, 0xF2F8FC) }
    @MainActor static var fxCanvas: Color { palette(0x141518, 0x081B23, 0xEDE5D8, 0x1B172B, 0xDAE6F0) }
    @MainActor static var fxAccentLine: Color { fxAccent.opacity(0.45) }
    @MainActor static var fxAccentSoft: Color { fxAccent.opacity(0.12) }
    @MainActor static var fxOkSoft: Color { fxOk.opacity(0.16) }
    @MainActor static var fxDangerSoft: Color { fxDanger.opacity(0.16) }
    @MainActor static var fxEmberBg: Color { fxEmber.opacity(0.13) }
    @MainActor static var fxEmberBorder: Color { fxEmber.opacity(0.32) }
    @MainActor static var fxHover: Color { (AppAppearance.shared.theme.colorScheme == .light ? Color.black : .white).opacity(0.065) }
    @MainActor static var fxBorder: Color { (AppAppearance.shared.theme.colorScheme == .light ? Color.black : .white).opacity(0.12) }
    @MainActor static var fxBorderStrong: Color { (AppAppearance.shared.theme.colorScheme == .light ? Color.black : .white).opacity(0.24) }

    @MainActor private static func palette(_ amber: UInt, _ storm: UInt, _ porcelain: UInt, _ aurora: UInt, _ glass: UInt) -> Color {
        color(for: AppAppearance.shared.theme, amber: amber, storm: storm, porcelain: porcelain, aurora: aurora, glass: glass)
    }
    static func color(for theme: AppTheme, amber: UInt, storm: UInt, porcelain: UInt, aurora: UInt, glass: UInt) -> Color {
        let hex: UInt = switch theme {
        case .amber: amber
        case .storm: storm
        case .porcelain: porcelain
        case .aurora: aurora
        case .glass: glass
        }
        return Color(hex: hex)
    }

}

extension Font {
    /// System SF at an explicit point size.
    static func fx(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
    /// SF Mono — for data, numbers, logs, telemetry.
    static func fxMono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

enum FxRadius {
    static let card: CGFloat   = 12
    static let field: CGFloat  = 9
    static let drop: CGFloat   = 10
    static let button: CGFloat = 9
    static let pill: CGFloat   = 7
}

extension View {
    /// Field/section label: 12 / medium / text3.
    func fxLabel() -> some View {
        font(.fx(12, weight: .medium)).foregroundStyle(Color.fxText3)
    }

    /// Card surface — panel bg, hairline border, soft elevation.
    func fxCard(padding: CGFloat = 14, radius: CGFloat = FxRadius.card, shadow: Bool = true, glassControl: Bool = false) -> some View {
        self
            .padding(padding)
            .modifier(FxSurface(radius: radius, shadow: shadow, glassControl: glassControl))
    }

    /// Inline capsule chip (inset bg + hairline). `accent` swaps to the soft accent colour.
    func fxChip(accent: Bool = false, padV: CGFloat = 5, padH: CGFloat = 10, radius: CGFloat = 8) -> some View {
        self
            .padding(.vertical, padV).padding(.horizontal, padH)
            .background(accent ? Color.fxAccentSoft : Color.fxInset, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(accent ? Color.fxAccentLine : Color.fxBorder, lineWidth: 1))
    }

    /// "ok" pill — ok-colour text on its soft tint, used for compatibility / loaded badges.
    func fxPillOk() -> some View {
        font(.fxMono(11))
            .foregroundStyle(Color.fxOk)
            .padding(.vertical, 4).padding(.horizontal, 9)
            .background(Color.fxOkSoft, in: RoundedRectangle(cornerRadius: FxRadius.pill, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: FxRadius.pill, style: .continuous).strokeBorder(Color.fxOkSoft, lineWidth: 1))
    }

    /// Recessed input surface (inset bg + border + radius).
    func fxInsetField(radius: CGFloat = FxRadius.field) -> some View {
        background(Color.fxInset, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
    }
}

/// Translucency is confined to surfaces; text always uses opaque semantic colours.
struct FxSurface: ViewModifier {
    var radius: CGFloat = 12
    var shadow = true
    var glassControl = false
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    static func usesGlass(theme: AppTheme, reduceTransparency: Bool) -> Bool {
        (theme == .aurora || theme == .glass) && !reduceTransparency
    }

    func body(content: Content) -> some View {
        let glass = Self.usesGlass(theme: AppAppearance.shared.theme, reduceTransparency: reduceTransparency)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if glass, AppAppearance.shared.theme == .glass, glassControl {
                    FxLiquidGlassBackdrop(radius: radius)
                } else if glass {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Color.fxPanel.opacity(AppAppearance.shared.theme == .glass ? 0.35 : 0.66))
                } else {
                    shape.fill(Color.fxPanel)
                }
            }
            .overlay(shape.strokeBorder(contrast == .increased ? Color.fxText2 : .fxBorder, lineWidth: 1))
            .shadow(color: .black.opacity(shadow ? (AppAppearance.shared.theme.colorScheme == .light ? 0.08 : 0.24) : 0),
                    radius: 12, x: 0, y: 5)
    }
}

/// Native glass belongs to the floating controls and navigation layer. Ordinary cards
/// use a quieter material, so content doesn't compete with nested glass effects.
private struct FxLiquidGlassBackdrop: View {
    let radius: CGFloat
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.regular, in: shape)
        } else {
            shape.fill(.ultraThinMaterial)
        }
    }
}

struct FxChromeSurface: ViewModifier {
    let color: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        content.background {
            if AppAppearance.shared.theme == .glass && !reduceTransparency {
                FxLiquidGlassBackdrop(radius: 0)
            } else {
                color
            }
        }
    }
}

struct FxWorkspaceBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        ZStack {
            Color.fxBg
            if AppAppearance.shared.theme == .glass && !reduceTransparency {
                GeometryReader { proxy in
                    RadialGradient(colors: [Color(hex: 0x8DD7E8).opacity(0.5), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: proxy.size.width * 0.8)
                    RadialGradient(colors: [Color(hex: 0xA8B9F1).opacity(0.45), .clear],
                                   center: .bottomTrailing, startRadius: 0, endRadius: proxy.size.width * 0.65)
                }.clipped()
            } else if AppAppearance.shared.theme == .aurora && !reduceTransparency {
                GeometryReader { proxy in
                    RadialGradient(colors: [Color(hex: 0x377F84).opacity(0.4), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: proxy.size.width * 0.85)
                    RadialGradient(colors: [Color(hex: 0xAE6B80).opacity(0.42), .clear],
                                   center: .bottomTrailing, startRadius: 0, endRadius: proxy.size.width * 0.75)
                }.clipped()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    func fxPageBackground() -> some View { background { FxWorkspaceBackground() } }
}

/// Keep sheets within the current display's usable height on smaller laptops.
enum FxSheetSize {
    @MainActor static func height(_ preferred: CGFloat) -> CGFloat {
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        return min(preferred, max(360, (screen?.visibleFrame.height ?? 900) - 100))
    }
}
