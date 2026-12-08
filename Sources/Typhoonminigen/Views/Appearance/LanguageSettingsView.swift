import SwiftUI

struct LanguageSettingsView: View {
    @Bindable var preferences: LanguagePreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 8)
                    picker
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 10) {
                    title
                    picker
                }
            }
            Text(L10n.tr("Changes apply immediately and are remembered. Your prompts and saved recipes keep their original text."))
                .font(.fx(12)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: false, vertical: true)
            if preferences.selection == .system {
                Text(L10n.tr("System language: \(preferences.resolvedLanguage.nativeName)"))
                    .font(.fx(11)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(Color.fxText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 16)
    }

    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: "globe").foregroundStyle(Color.fxAccent)
            Text(L10n.tr("Interface language")).font(.fx(15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var picker: some View {
        Picker(L10n.tr("Interface language"), selection: $preferences.selection) {
            Text(AppLanguage.system.nativeName).tag(AppLanguage.system)
            Divider()
            ForEach(AppLanguage.supported) { language in
                Text(language.nativeName).tag(language)
            }
        }
        .labelsHidden().pickerStyle(.menu)
        .frame(minWidth: 160, maxWidth: 260)
        .accessibilityLabel(L10n.tr("Interface language"))
        .accessibilityIdentifier("appearance.language")
    }
}
