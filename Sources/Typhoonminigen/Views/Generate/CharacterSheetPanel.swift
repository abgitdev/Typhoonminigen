import SwiftUI

struct CharacterSheetPanel: View {
    @Binding var settings: CharacterSheetSettings?
    @Binding var prompt: String
    var applyRecommendedSize: (Int, Int) -> Void
    @State private var lastLayout: CharacterSheetLayout = .identityThree

    private var selectedLayout: CharacterSheetLayout { settings?.layout ?? lastLayout }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(L10n.tr("Character sheet"), systemImage: "person.crop.rectangle.stack")
                    .labelStyle(FxSettingsLabelStyle())
                    .font(.fx(12, weight: .semibold))
                Spacer(minLength: 8)
                Toggle(L10n.tr("Character sheet"), isOn: Binding(
                    get: { settings != nil },
                    set: { enabled in
                        if let settings { lastLayout = settings.layout }
                        settings = enabled ? CharacterSheetSettings(layout: lastLayout) : nil
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Color.fxAccent)
                .accessibilityIdentifier("characterSheet.enabled")
            }

            if settings != nil {
                Picker(L10n.tr("Layout"), selection: Binding(
                    get: { selectedLayout },
                    set: { settings = CharacterSheetSettings(layout: $0); lastLayout = $0 }
                )) {
                    ForEach(CharacterSheetLayout.allCases) { layout in
                        Text(layout.localizedTitle).tag(layout)
                    }
                }
                .pickerStyle(.menu)
                .font(.fx(12))
                .accessibilityIdentifier("characterSheet.layout")

                CharacterSheetLayoutPreview(layout: selectedLayout)
                    .frame(height: selectedLayout == .storyboardNine ? 156 : 104)
                    .accessibilityLabel(selectedLayout.localizedSummary)

                Text(selectedLayout.localizedSummary)
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)

                let size = selectedLayout.recommendedSize
                Button(L10n.tr("Use recommended size · \(size.width) × \(size.height)")) {
                    applyRecommendedSize(size.width, size.height)
                }
                .buttonStyle(FxSecondaryButtonStyle(height: 28))
                .accessibilityIdentifier("characterSheet.size")

                Menu {
                    ForEach(CharacterSheetStarter.all) { starter in
                        Button(starter.localizedTitle) { prompt = starter.subject }
                    }
                } label: {
                    Label(L10n.tr("Replace prompt with example"), systemImage: "person.crop.rectangle.badge.plus")
                        .font(.fx(11.5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(Color.fxAccent)
                .accessibilityIdentifier("characterSheet.examples")

                Text(L10n.tr("Describe one character in the prompt. Add a reference image to guide their appearance. Enhance stays off for this layout."))
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.tr("Layouts guide composition. Panel counts, angles and character identity can vary in the result."))
                    .font(.fx(10.5)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
                if selectedLayout == .turnaroundFive || selectedLayout == .studiesTen {
                    Text(L10n.tr("Views may repeat, flip or appear in a different order."))
                        .font(.fx(10.5)).foregroundStyle(Color.fxWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if selectedLayout == .studiesTen {
                    Text(L10n.tr("Experimental: this layout may produce fewer panels than requested."))
                        .font(.fx(10.5)).foregroundStyle(Color.fxWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(L10n.tr("Create a character reference sheet or a storyboard from one character description."))
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Color.fxText)
        .onAppear { if let settings { lastLayout = settings.layout } }
    }
}

/// A schematic of the requested composition, never a claim of mask conditioning.
struct CharacterSheetLayoutPreview: View {
    let layout: CharacterSheetLayout

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                ForEach(layout.panels) { panel in
                    VStack(spacing: 5) {
                        Image(systemName: symbol(for: panel))
                            .font(.system(size: layout == .storyboardNine ? 15 : 21, weight: .light))
                        Text("\(panel.index + 1)").font(.fxMono(9))
                    }
                    .foregroundStyle(Color.fxAccent.opacity(0.8))
                    .frame(width: max(0, geometry.size.width * panel.width - 4),
                           height: max(0, geometry.size.height * panel.height - 4))
                    .background(Color.fxAccentSoft, in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.fxAccentLine, lineWidth: 0.5))
                    .offset(x: geometry.size.width * panel.x + 2, y: geometry.size.height * panel.y + 2)
                }
            }
        }
        .accessibilityElement(children: .ignore)
    }

    private func symbol(for panel: CharacterSheetPanelSpec) -> String {
        switch layout {
        case .frontSideTwo: "figure.stand"
        case .identityThree: panel.index == 2 ? "person.crop.square" : "figure.stand"
        case .identityFour: panel.index == 3 ? "person.crop.square" : "figure.stand"
        case .turnaroundFive: "figure.stand"
        case .studiesTen: panel.index < 5 ? "person.crop.square" : "figure.stand"
        case .storyboardNine:
            switch panel.index {
            case 0: "mountain.2"
            case 1: "figure.stand"
            case 2, 3, 4: "person.crop.square"
            case 5: "eye"
            case 6: "tshirt"
            case 7: "person.fill.turn.right"
            default: "arrow.down.right"
            }
        }
    }
}

extension CharacterSheetLayout {
    var localizedTitle: String {
        switch self {
        case .frontSideTwo: L10n.tr("Front & side · 2 panels")
        case .identityThree: L10n.tr("Identity · 3 panels")
        case .identityFour: L10n.tr("Identity · 4 panels")
        case .turnaroundFive: L10n.tr("Turnaround · 5 panels")
        case .studiesTen: L10n.tr("Head & body · 10 panels")
        case .storyboardNine: L10n.tr("Storyboard · 9 panels")
        }
    }

    var localizedSummary: String {
        switch self {
        case .frontSideTwo: L10n.tr("Requested layout: full-body front · side profile, in two equal panels.")
        case .identityThree: L10n.tr("Requested layout: front · back · portrait, with a wider portrait panel.")
        case .identityFour: L10n.tr("Requested layout: front · side profile · back · portrait, in four equal panels.")
        case .turnaroundFive: L10n.tr("Front · three-quarter left · left profile · back · three-quarter right.")
        case .studiesTen: L10n.tr("Five head studies above five full-body views, with matching identity and outfit.")
        case .storyboardNine: L10n.tr("Nine shots in a 3 × 3 grid, from an establishing view to portraits and details.")
        }
    }
}

private extension CharacterSheetStarter {
    var localizedTitle: String {
        switch id {
        case "studio": L10n.tr("Studio portrait")
        case "scientist": L10n.tr("Field scientist")
        case "ranger": L10n.tr("Fantasy ranger")
        default: L10n.tr("Friendly robot")
        }
    }
}
