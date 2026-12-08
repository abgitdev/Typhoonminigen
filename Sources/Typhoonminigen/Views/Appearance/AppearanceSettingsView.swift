import SwiftUI

/// Theme picker and compact-workspace toggle, shown on the System page.
struct AppearanceSettingsView: View {
    @Bindable var appearance: AppAppearance

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "paintpalette").foregroundStyle(Color.fxAccent)
                Text(L10n.tr("Appearance")).font(.fx(15, weight: .semibold))
            }
            Text(L10n.tr("Choose your workspace. Changes apply immediately and are remembered."))
                .font(.fx(12)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 10)], spacing: 10) {
                ForEach(AppTheme.allCases) { theme in
                    Button { appearance.theme = theme } label: {
                        VStack(alignment: .leading, spacing: 9) {
                            ThemeSwatch(theme: theme).frame(height: 64)
                            HStack {
                                Image(systemName: theme.icon)
                                Text(theme.title)
                                Spacer(minLength: 0)
                                if appearance.theme == theme { Image(systemName: "checkmark.circle.fill") }
                            }
                            .font(.fx(12, weight: .medium))
                            .foregroundStyle(appearance.theme == theme ? Color.fxAccent : .fxText2)
                        }
                        .padding(10)
                        .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(appearance.theme == theme ? Color.fxAccent : .fxBorder,
                                          lineWidth: appearance.theme == theme ? 2 : 1))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(theme.title)
                    .accessibilityValue(appearance.theme == theme ? L10n.tr("Selected") : "")
                    .accessibilityAddTraits(appearance.theme == theme ? .isSelected : [])
                    .accessibilityIdentifier("appearance.theme.\(theme.rawValue)")
                    .help(theme.summary)
                }
            }
            Text(appearance.theme.summary)
                .font(.fx(12)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: false, vertical: true)
            Divider().overlay(Color.fxBorder)
            Toggle(L10n.tr("Compact Generate workspace"), isOn: $appearance.compactWorkspace)
                .toggleStyle(.switch).font(.fx(12, weight: .medium))
                .accessibilityIdentifier("appearance.compactWorkspace")
            Text(L10n.tr("Keep the canvas large, with a prompt bar and settings that open when needed. Small windows always use this layout."))
                .font(.fx(11)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.fxText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 16)
    }
}

private struct ThemeSwatch: View {
    let theme: AppTheme
    private var background: Color { Color.color(for: theme, amber: 0x121317, storm: 0x0B171C, porcelain: 0xF5F0E7, aurora: 0x30223C, glass: 0xE5EEF5) }
    private var accent: Color { Color.color(for: theme, amber: 0xD8A06E, storm: 0x65D3C5, porcelain: 0x945632, aurora: 0xE8B2A0, glass: 0x1464B4) }
    var body: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.2)).frame(width: 20)
            VStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.12))
                HStack(spacing: 4) {
                    Capsule().fill(accent.opacity(0.3))
                    Capsule().fill(accent).frame(width: 24)
                }.frame(height: 9)
            }
        }
        .padding(8).background(background, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }
}
