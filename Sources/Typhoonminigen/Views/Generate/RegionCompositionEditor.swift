import SwiftUI

struct RegionCompositionEditor: View {
    let onSave: (String, RegionComposition, UInt64?) -> Void
    let onCancel: () -> Void
    @State private var prompt: String
    @State private var algorithm: String
    @State private var canvasWidth: Int
    @State private var canvasHeight: Int
    @State private var background: String
    @State private var regions: [RegionDescriptor]
    @State private var seedText: String
    @State private var selected: UUID?
    @State private var collapsed = false
    @State private var panelSize = CGSize(width: 920, height: 650)
    @State private var panelOffset = CGSize.zero
    @State private var invalidFields: Set<String> = []

    init(prompt: String, composition: RegionComposition, seed: UInt64?,
         onSave: @escaping (String, RegionComposition, UInt64?) -> Void, onCancel: @escaping () -> Void) {
        self.onSave = onSave; self.onCancel = onCancel
        _algorithm = State(initialValue: composition.algorithm)
        _canvasWidth = State(initialValue: composition.canvasWidth)
        _canvasHeight = State(initialValue: composition.canvasHeight)
        _prompt = State(initialValue: prompt); _background = State(initialValue: composition.backgroundPrompt)
        _regions = State(initialValue: composition.regions); _selected = State(initialValue: composition.regions.first?.id)
        _seedText = State(initialValue: seed.map(String.init) ?? "")
    }
    private var composition: RegionComposition {
        RegionComposition(algorithm: algorithm, canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                          backgroundPrompt: background, regions: regions)
    }
    private var issue: L10n.Message? {
        do { _ = try composition.effectivePrompts(globalPrompt: prompt) }
        catch { return L10n.errorMessage(error) }
        if !invalidFields.isEmpty { return L10n.message("Enter a number from 0 to 100.") }
        if !seedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && GenerateViewModel.seedDigits(seedText).flatMap(UInt64.init) == nil { return L10n.message("Invalid seed") }
        return nil
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("Regions")).font(.fx(16, weight: .bold))
            TextEditor(text: $prompt).frame(height: 65).font(.fx(12)).fxInsetField()
                .accessibilityLabel(L10n.tr("Prompt"))
            HStack { Text(L10n.tr("Seed")); TextField(L10n.tr("random"), text: $seedText).textFieldStyle(.roundedBorder) }
            GeometryReader { geometry in
                RegionLayoutPanel(globalPrompt: $prompt, backgroundPrompt: $background,
                    profileDescription: "FLUX.2 · \(canvasWidth) × \(canvasHeight)",
                    canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                    isEnabled: .constant(true), regions: $regions, selectedRegionID: $selected,
                    isPresented: .constant(true), isCollapsed: $collapsed, panelSize: $panelSize,
                    panelOffset: $panelOffset, containerSize: geometry.size, scopeIssue: issue,
                    allowsEnableToggle: false,
                    showsSavedBehavior: algorithm == RegionComposition.legacyAlgorithm,
                    upgradeAccessibilityPrefix: "queue.region",
                    onUpgrade: { algorithm = RegionComposition.currentAlgorithm },
                    onCanvasSizeChange: { canvasWidth = $0; canvasHeight = $1 },
                    onCoordinateCommitStatusChange: { key, valid in
                        if valid { invalidFields.remove(key) } else { invalidFields.insert(key) }
                    })
                    .onAppear { panelSize = CGSize(width: geometry.size.width - 16, height: geometry.size.height - 16) }
                    .onChange(of: geometry.size) { _, size in
                        panelSize = CGSize(width: size.width - 16, height: size.height - 16)
                    }
            }
            HStack {
                Spacer()
                Button(L10n.tr("Cancel"), action: onCancel).keyboardShortcut(.cancelAction)
                Button(L10n.tr("Save")) {
                    guard issue == nil else { return }
                    onSave(prompt, composition, GenerateViewModel.seedDigits(seedText).flatMap(UInt64.init))
                }.disabled(issue != nil)
            }
        }.padding(16).frame(minWidth: 520, minHeight: 440, maxHeight: .infinity)
    }
}
