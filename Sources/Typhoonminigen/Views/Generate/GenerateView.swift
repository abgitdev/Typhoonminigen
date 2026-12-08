import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// Wraps an `NSItemProvider` so it can be captured inside another load completion (a `@Sendable`
/// closure). `NSItemProvider`'s `load*` methods are documented thread-safe but the type isn't
/// `Sendable`; this is the narrow, honest escape — we only call those thread-safe methods on it.
private struct SendableProvider: @unchecked Sendable {
    let provider: NSItemProvider
    init(_ provider: NSItemProvider) { self.provider = provider }
}

/// Generation screen — compact canvas/composer, with optional classic columns on large windows.
struct GenerateView: View {
    @Bindable var vm: GenerateViewModel
    @Bindable var telemetry: TelemetryService
    var railVisible: Bool = true   // toggled from the titlebar (mirrors the sidebar)
    var openModels: () -> Void = {}   // canvas CTA → Models tab (ContentView owns the section)
    var modelSetup: ModelSetupController? = nil
    var openQueue: () -> Void = {}    // footer link → Queue tab
    @State private var recipeDropTargeted = false
    @State private var openPanel: CompactPanel?
    @State private var widthText = ""
    @State private var heightText = ""
    @State private var widthDraftBase = 1024
    @State private var heightDraftBase = 1024
    @State private var regionPresented = false
    @State private var regionCollapsed = false
    @State private var regionPanelSize = CGSize(width: 900, height: 740)
    @State private var regionPanelOffset = CGSize(width: 16, height: 16)
    @State private var regionPanelFrame: CGRect = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum CompactPanel: String, CaseIterable, Identifiable {
        case model, settings, styles, character, references, more, telemetry, insights
        var id: String { rawValue }
        var title: String {
            switch self {
            case .model: L10n.tr("Model")
            case .settings: L10n.tr("Size & LoRA")
            case .styles: L10n.tr("Styles")
            case .character: L10n.tr("Character sheet")
            case .references: L10n.tr("References")
            case .more: L10n.tr("Render options")
            case .telemetry: L10n.tr("Telemetry")
            case .insights: L10n.tr("AI insights")
            }
        }
        var icon: String {
            switch self {
            case .model: "cube"
            case .settings: "slider.horizontal.3"
            case .styles: "paintpalette"
            case .character: "person.crop.rectangle.stack"
            case .references: "photo.on.rectangle"
            case .more: "ellipsis"
            case .telemetry: "gauge.with.dots.needle.bottom.50percent"
            case .insights: "sparkles"
            }
        }
    }
    @AppStorage("panelsCollapsed", store: AppRuntime.defaults) private var panelsCollapsed = false   // hide the panels under the prompt
    @State private var resultZoom: CGFloat = 1
    @State private var resultPan: CGSize = .zero      // pan offset that keeps the point under the cursor fixed
    @State private var flippedRefID: UUID? = nil      // flip-compare: showing this reference (by IDENTITY — indexes shift when refs are removed) instead of the result
    @State private var resultImageFrame: CGRect = .zero  // the fitted (unscaled) image rect, global coords
    @State private var canvasFrame: CGRect = .zero    // canvas bounds in global coords, for the scroll monitor
    @State private var aiQuestion = ""   // "Ask AI about this image" field
    @State private var saveCardDraft: SceneRecipe?   // "Save as card" → the card editor sheet

    var body: some View {
        GeometryReader { viewport in
            ZStack(alignment: .topLeading) {
            if WorkspaceLayout.compactGenerate(width: viewport.size.width,
                                               preferred: AppAppearance.shared.compactWorkspace) {
                compactWorkspace
            } else {
                classicWorkspace(availableWidth: viewport.size.width)
            }
            if regionPresented {
                RegionLayoutPanel(globalPrompt: $vm.prompt, backgroundPrompt: $vm.regionBackground,
                    profileDescription: "FLUX.2 \(vm.tier.shortName) · \(vm.width) × \(vm.height) · \(vm.steps)",
                    canvasWidth: vm.width, canvasHeight: vm.height,
                    isEnabled: Binding(get: { vm.regionEnabled }, set: { vm.setRegionEnabled($0) }),
                    regions: $vm.regionDrafts, selectedRegionID: $vm.selectedRegionID,
                    isPresented: $regionPresented, isCollapsed: $regionCollapsed,
                    panelSize: $regionPanelSize, panelOffset: $regionPanelOffset,
                    containerSize: viewport.size, scopeIssue: vm.regionScopeIssue,
                    showsSavedBehavior: vm.regionDraftAlgorithm == RegionComposition.legacyAlgorithm,
                    onUpgrade: { vm.upgradeRegionDraft() },
                    onCanvasSizeChange: { vm.applyRegionCanvasSize($0, $1); syncDimensionText() },
                    selectedTier: vm.tier, onTierChange: { vm.tier = $0 },
                    openModels: vm.regionShowsModelIssue && modelSetup == nil ? openModels : nil,
                    modelSetup: vm.regionShowsModelIssue ? modelSetup : nil,
                    missingModelPart: vm.regionMissingModelPart,
                    onDraftChange: { vm.regionDraftDidChange() },
                    onFrameChange: { regionPanelFrame = $0 },
                    onCoordinateCommitStatusChange: { vm.regionCoordinateCommitStatusChanged($0, $1) })
            }
            }
        }
        .fxPageBackground()
        .modelFolderSearch(modelSetup, at: .region)
        .id(vm.privacyRevision) // Discard native text editors' undo history with deleted recipes.
            .sheet(item: $saveCardDraft) { draft in
                CardEditorView(draft: draft, previewFrom: vm.lastSavedURL,
                               describeFrom: vm.lastSavedURL ?? vm.references.first?.url,
                               onDescribe: { try await vm.describeForArchive(imageURL: $0) }) { saved in
                    saveCardDraft = nil
                } onCancel: { saveCardDraft = nil }
            }
        .onAppear { syncDimensionText() }
        // Leaving the section dismantles the Region panel without its close hook.
        .onDisappear { commitDimensions(); vm.endRegionEditing() }
        .onChange(of: vm.width) { _, value in widthDraftBase = value; widthText = String(value) }
        .onChange(of: vm.height) { _, value in heightDraftBase = value; heightText = String(value) }
        .onChange(of: vm.privacyRevision) { _, _ in
            aiQuestion = ""; saveCardDraft = nil; flippedRefID = nil
            regionPresented = false; regionPanelFrame = .zero
        }
        .onChange(of: openPanel) { oldPanel, panel in
            if oldPanel == .settings { commitDimensions() }
            if panel != nil { regionPresented = false }
        }
        .onChange(of: regionPresented) { _, shown in
            if !shown {
                vm.endRegionEditing()
                regionPanelFrame = .zero
            }
        }
        .onChange(of: vm.regionRestoreRevision) { _, _ in regionPresented = vm.regionEnabled; openPanel = nil }
        // A new Generate render resets zoom + flip; an edit leaves this canvas's picture alone.
        .onChange(of: vm.isBusy) { _, busy in if busy && !vm.editorRendering { resultZoom = 1; resultPan = .zero; flippedRefID = nil } }
        // Removing/replacing references while flipped must not silently swap WHICH image shows.
        .onChange(of: vm.references.map(\.id)) { _, ids in
            if let id = flippedRefID, !ids.contains(id) { flippedRefID = nil }
        }
        .task {
            await vm.syncModelState()
            vm.reloadLoRAs()
        }
    }

    private func syncDimensionText() {
        widthDraftBase = vm.width; heightDraftBase = vm.height
        widthText = String(vm.width); heightText = String(vm.height)
    }

    /// Capture actions and panel dismissal need not move native text-field focus first.
    /// A newer external recipe/aspect size wins over a stale local editing buffer.
    private func commitDimensions() {
        let grain = vm.regionEnabled ? 32 : ReferenceSize.grain
        if widthDraftBase == vm.width {
            vm.width = ReferenceSize.committed(widthText, previous: vm.width, grain: grain)
        }
        if heightDraftBase == vm.height {
            vm.height = ReferenceSize.committed(heightText, previous: vm.height, grain: grain)
        }
        syncDimensionText()
    }

    private func generateFromForm() {
        if vm.isRenderingRegion { vm.cancel(); return }
        commitDimensions(); vm.generate()
    }
    private func queueFromForm() { commitDimensions(); vm.addTaskToQueue() }
    private func saveCardFromForm() { commitDimensions(); saveCardDraft = vm.draftCardFromCurrentState() }

    /// A single prompt editor and action bar stay visible; settings use one small,
    /// scrollable panel above its chip, constrained to the workspace.
    private var compactWorkspace: some View {
        VStack(spacing: 10) {
            canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
            if vm.isBusy || vm.errorMessage != nil || !vm.statusMessage.isEmpty || vm.regionScopeIssue != nil {
                HStack(spacing: 8) {
                    if vm.editorRendering {
                        Text(L10n.tr("Edit image is working in its own window."))
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    } else if vm.isBusy {
                        Spacer(minLength: 4)
                        Button(vm.runStopLabel) { vm.cancel() }
                            .disabled(vm.isStopRequested)
                            .buttonStyle(FxGhostButtonStyle(height: 24, accentText: true))
                            .keyboardShortcut(openPanel == nil && !regionPresented ? .cancelAction : nil)
                    } else {
                        Text(vm.errorMessage ?? vm.regionScopeIssue.map(L10n.tr) ?? vm.statusMessage)
                            .foregroundStyle(vm.errorMessage == nil ? Color.fxText2 : .fxDanger)
                            .lineLimit(2).textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                }.font(.fx(11)).foregroundStyle(Color.fxText2)
                .padding(.horizontal, 6)
            }
            GenerateComposer(prompt: $vm.prompt, generateTitle: vm.generateLabel, canGenerate: vm.canGenerate,
                             canStop: vm.isRenderingRegion, stopRequested: vm.isRenderingRegion && vm.isStopRequested,
                             onGenerate: generateFromForm, onQueue: queueFromForm,
                             onSaveCard: saveCardFromForm,
                             onImport: { vm.importRecipeFromPNG() }, onOpenQueue: openQueue) {
                ScrollView(.horizontal) { HStack(spacing: 6) {
                    ForEach(CompactPanel.allCases.filter { $0 != .insights || vm.resultImage != nil }) { panel in
                        Button { openPanel = openPanel == panel ? nil : panel } label: {
                            Label(panelLabel(panel), systemImage: panel.icon)
                                .labelStyle(FxSettingsLabelStyle())
                                .font(.fx(11.5, weight: .medium)).lineLimit(1)
                        }
                        .buttonStyle(FxSecondaryButtonStyle(height: 28, accentText: openPanel == panel))
                        .help(panel.title)
                        .accessibilityIdentifier("generate.panel.\(panel.rawValue)")
                        .compactSettingsAnchor(panel)
                        if panel == .character { regionChip }
                    }
                } }.scrollIndicators(.hidden)
            } metadata: {
                HStack(spacing: 8) {
                    Text(L10n.tr("\(vm.width) × \(vm.height) · \(vm.steps) steps"))
                    Text(L10n.tr("≈ \(vm.promptWordCount) words")).foregroundStyle(wordCountColor)
                    if !vm.activeLoRASlots.isEmpty {
                        Text(activeLoRASummary).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.fxAccent)
                    }
                    Spacer(minLength: 0)
                    if !vm.queue.isEmpty {
                        Button(L10n.tr("\(vm.queue.count) in queue →"), action: openQueue).buttonStyle(.plain)
                    }
                }.font(.fxMono(10.5)).foregroundStyle(Color.fxText3).lineLimit(1)
            }

        }
        .padding(12)
        .compactSettingsOverlay(selection: $openPanel, width: { $0 == .telemetry ? 300 : 390 }) { panel, width, height in
            panelContent(panel, width: width, height: height)
        }
    }

    private var regionChip: some View {
        Button {
            openPanel = nil
            if !regionPresented { vm.beginRegionEditing() }
            regionPresented.toggle()
        } label: {
            Label(vm.regionChipLabel, systemImage: "rectangle.dashed")
                .labelStyle(FxSettingsLabelStyle()).font(.fx(11.5, weight: .medium))
        }
        .buttonStyle(FxSecondaryButtonStyle(height: 28, accentText: vm.regionEnabled))
        .accessibilityIdentifier("generate.region.open")
    }

    private func panelLabel(_ panel: CompactPanel) -> String {
        switch panel {
        case .model: vm.tier.shortName
        case .references: vm.references.isEmpty ? panel.title : L10n.tr("References · \(vm.references.count)")
        case .character: vm.characterSheet.map { L10n.tr("Sheet · \($0.layout.panelCount)") } ?? panel.title
        case .more: L10n.tr("More")
        case .telemetry: L10n.tr("Stats")
        case .insights: "AI"
        default: panel.title
        }
    }

    private func panelContent(_ panel: CompactPanel, width: CGFloat, height: CGFloat) -> some View {
        CompactSettingsPanel(title: panel.title, icon: panel.icon,
                             width: width, maxHeight: height,
                             close: { openPanel = nil }) {
                VStack(alignment: .leading, spacing: 10) {
                    switch panel {
                    case .model: modelCard
                    case .settings: paramsCard
                    case .styles: PresetsSection(vm: vm, initiallyExpanded: true)
                    case .character: characterSheetCard
                    case .references: ReferenceImageSection(vm: vm)
                    case .more: footer(showActions: false)
                    case .telemetry: rail
                    case .insights: aiInsightsCard
                    }
                }
        }
    }

    private func classicWorkspace(availableWidth: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 16) {
            ScrollViewReader { proxy in
                ScrollView { controls.padding(.trailing, 2).id("controls-top") }
                    .frame(width: 360)
                    // A collapse is invisible when scrolled down — snap back to the prompt.
                    .onChange(of: panelsCollapsed) { _, collapsed in
                        if collapsed { withAnimation { proxy.scrollTo("controls-top", anchor: .top) } }
                    }
            }
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if railVisible && WorkspaceLayout.inlineTelemetry(width: availableWidth) {
                ScrollView { rail }
                    .frame(width: 250)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fxPageBackground()
    }

    // MARK: Column 1 — controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            modelCard
            promptCard
            if !panelsCollapsed {
                paramsCard
                    .transition(.opacity.combined(with: .move(edge: .top)))
                PresetsSection(vm: vm)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                characterSheetCard
                regionChip
                    .transition(.opacity.combined(with: .move(edge: .top)))
                ReferenceImageSection(vm: vm)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            footer()
            if vm.resultImage != nil {
                aiInsightsCard
                    .transition(.opacity)
            }
        }
        // Belt-and-suspenders: also animate the panel show/hide off the panelsCollapsed VALUE,
        // so the collapse transitions fire even if the @AppStorage write-back lands in a separate
        // (un-animated) transaction from the chevron's withAnimation — it never silently pops.
        .animation(.easeInOut(duration: 0.18), value: panelsCollapsed)
    }

    /// Local VLM tools on the latest result: ask a free-form question, or score it against the
    /// reference. Shown only after a render; shares the Describe VLM (~3 GB) + busy state.
    private var aiInsightsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").font(.system(size: 12)).foregroundStyle(Color.fxAccent)
                Text(L10n.tr("AI insights")).font(.fx(13, weight: .bold)).foregroundStyle(Color.fxText)
                Spacer(minLength: 6)
                if vm.isDescribing {
                    Button(L10n.tr("Cancel")) { vm.cancelDescribe() }
                        .buttonStyle(FxGhostButtonStyle(height: 24, accentText: true))
                }
            }
            Text(L10n.tr("Ask the local vision model about this image, or score how close it is to your reference. Uses the vision model chosen in Models, the same as Describe with AI — local, one at a time."))
                .font(.fx(11)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField(L10n.tr("Ask anything about this image…"), text: $aiQuestion)
                    .textFieldStyle(.plain).font(.fx(12.5)).foregroundStyle(Color.fxText)
                    .padding(.vertical, 8).padding(.horizontal, 12).fxInsetField(radius: 9)
                    .onSubmit { vm.askAboutImage(aiQuestion) }
                Button { vm.askAboutImage(aiQuestion) } label: { Text(L10n.tr("Ask")) }
                    .buttonStyle(FxPrimaryButtonStyle(height: 30))
                    .disabled(vm.isDescribing || vm.isBusy || vm.queueRunning
                              || aiQuestion.trimmingCharacters(in: .whitespaces).isEmpty)
                    .help(L10n.tr("Ask the local vision model anything about this image — the answer appears below. Runs on this Mac and is disabled while a render or queue is running."))
            }
            if let answer = vm.vlmAnswer {
                Text(answer).font(.fx(12)).foregroundStyle(Color.fxText2).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if !vm.references.isEmpty {
                Button { vm.compareToReference() } label: {
                    HStack(spacing: 6) { Image(systemName: "scalemass"); Text(L10n.tr("Compare to reference")) }
                }
                .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
                .disabled(vm.isDescribing || vm.isBusy || vm.queueRunning)
                .help(L10n.tr("Score how closely this result matches your first reference image (scene + style, 0–10)."))
                if let c = vm.vlmComparison {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 14) {
                            Text(L10n.tr("Scene \(c.sceneScore)/10")).font(.fxMono(12)).foregroundStyle(Color.fxAccent)
                            Text(L10n.tr("Style \(c.styleScore)/10")).font(.fxMono(12)).foregroundStyle(Color.fxAccent)
                        }
                        Text(c.sceneReason).font(.fx(11)).foregroundStyle(Color.fxText3)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(c.styleReason).font(.fx(11)).foregroundStyle(Color.fxText3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard()
    }

    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                FxDot(tone: vm.isModelLoaded ? .ok : .idle)
                Text(L10n.tr("Model")).foregroundColor(.fxText)
                    .font(.fx(14, weight: .bold))
                Spacer(minLength: 6)
                HStack(spacing: 6) {
                    FxDot(tone: vm.isModelLoaded ? .ok : .idle, size: 6)
                    Text(vm.modelStateText)
                }
                .font(.fxMono(10.5))
                .foregroundStyle(vm.isModelLoaded ? Color.fxOk : Color.fxText3)
                .padding(.vertical, 3).padding(.horizontal, 9)
                .background(vm.isModelLoaded ? Color.fxOkSoft : Color.fxInset,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(vm.isModelLoaded ? Color.fxOkSoft : Color.fxBorder, lineWidth: 1))
                .help(GenerateViewModel.modelStateHelp)
            }
            HStack(spacing: 6) {
                ForEach(ModelTier.allCases) { t in
                    tierChip(t)
                }
                Spacer(minLength: 8)
                qualityMenu
            }
            // Active quantization combo for the selected quality (text encoder and transformer).
            HStack(spacing: 6) {
                Image(systemName: "cpu").font(.system(size: 10)).foregroundStyle(Color.fxText3)
                Text(vm.tier.qualitySummary(for: vm.quality))
                    .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
            }
            if let note = nineBEncoderNote {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "info.circle").font(.system(size: 10)).foregroundStyle(Color.fxText3)
                    Text(note).font(.fx(10.5)).foregroundStyle(Color.fxText3)
                        .fixedSize(horizontal: false, vertical: true).lineSpacing(1.5)
                }
            }
            if let hint = vm.qualityDownloadHint {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: vm.generationPartUnavailable ? "externaldrive.badge.exclamationmark" : "arrow.down.circle")
                        .font(.system(size: 11)).foregroundStyle(Color.fxWarning)
                    Text(hint).font(.fx(11)).foregroundStyle(Color.fxWarning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !vm.modelMissing, !vm.encoderMissing, !vm.editingPartsMissing.isEmpty {
                Text(ModelSetupCatalog.editingNeedsText(vm.editingPartsMissing))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning).fixedSize(horizontal: false, vertical: true)
                if let modelSetup {
                    FindModelFolderButton(setup: modelSetup, location: .region)
                    // Only a part with no connection is downloaded: Models may not have read its
                    // connections yet, so the off-main probe decides, as in the editor.
                    ForEach(vm.editingPartsToDownload, id: \.self) { part in
                        if modelSetup.canDownloadPart(part) { ModelPartDownloadButton(setup: modelSetup, part: part) }
                    }
                }
            }
            Text(tierBlurb)
                .font(.fx(11.5)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
            if vm.tier == .klein9B && vm.ramGB < 24 {
                Text(L10n.tr("Klein 9B needs substantial memory headroom. This Mac has \(vm.ramGB) GiB installed; swap and allocation failures are likely. Use Klein 4B here."))
                    .font(.fx(11, weight: .semibold)).foregroundStyle(Color.fxDanger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if vm.tier == .klein9B && vm.ramGB < 32 {
                Text(L10n.tr("Klein 9B has limited headroom on this \(vm.ramGB) GiB Mac. Peak usage depends on the selected files, resolution and references; monitor memory pressure in System."))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if vm.tier == .klein4B && vm.ramGB < 16 {
                Text(L10n.tr("This Mac has \(vm.ramGB) GiB installed. Output is capped to about 0.8 MP to limit the final image-decoding memory spike. This cap reduces risk; it does not guarantee enough free memory."))
                    .font(.fx(11, weight: .semibold)).foregroundStyle(Color.fxWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard()
    }

    private var tierBlurb: String {
        switch vm.tier {
        case .klein4B:
            return L10n.tr("Klein 4B: the lighter tier for faster iterations, no token, Apache 2.0. Download size and memory use depend on the selected profile; inspect its files in Models.")
        case .klein9B:
            return L10n.tr("Klein 9B: the larger tier, gated — needs an HF token in Models. Memory use depends on quality, resolution, references and LoRAs; even 32 GiB does not guarantee operation without swap.")
        }
    }

    private var nineBEncoderNote: String? {
        guard vm.tier == .klein9B else { return nil }
        return L10n.tr("Standard uses the 4-bit text encoder; Best uses 8-bit. Both use the BF16 image model. The chosen files are shown in Models → Advanced.")
    }

    /// Tier selector chip. Disabled while generating: queued items keep their snapshotted
    /// tier anyway, and mid-run switches would only desync the status pill.
    private func tierChip(_ t: ModelTier) -> some View {
        let active = vm.tier == t
        return Button { vm.tier = t } label: {
            Text(t.shortName)
                .font(.fxMono(11.5))
                .foregroundStyle(active ? Color.fxOnAccent : Color.fxText2)
                .padding(.vertical, 5).padding(.horizontal, 12)
                .background(active ? Color.fxAccent : Color.fxInset,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(active ? Color.fxAccent : Color.fxBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(vm.isBusy || vm.queueRunning)
        .opacity((vm.isBusy || vm.queueRunning) && !active ? 0.5 : 1)
        .help(t == .klein4B
              ? L10n.tr("Light model: ~8 GB disk total, no HuggingFace token, Apache 2.0")
              : L10n.tr("Quality model: ~26 GB disk total, needs a HuggingFace token (gated)"))
    }

    /// Quality (quantization) preset dropdown — 4B shows 4 rungs, 9B shows 2.
    private var qualityMenu: some View {
        Menu {
            ForEach(vm.regionEnabled && vm.tier == .klein9B ? [.compact] : vm.tier.qualityPresets) { q in
                Button {
                    vm.quality = q
                } label: {
                    if vm.quality == q { Label(q.label, systemImage: "checkmark") }
                    else { Text(q.label) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(L10n.tr("Quality")).font(.fx(11)).foregroundStyle(Color.fxText3)
                Text(vm.quality.label).font(.fxMono(11.5)).foregroundStyle(Color.fxAccent)
                Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(Color.fxText3)
            }
            .padding(.vertical, 5).padding(.horizontal, 10)
            .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.fxBorder, lineWidth: 1))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .fixedSize()
        // NOT disabled during a render: quality only affects the NEXT enqueued render (the running
        // one keeps its baked quant), so the user can line up a different quality while one renders.
        .help(L10n.tr("Render quality = quantization preset. Higher = sharper but more RAM/time and a bigger download. The transformer precision (8-bit qint8 → Full bf16) is the main lever; the encoder rung is finer. Klein 4B has 4 rungs, Klein 9B has 2."))
    }

    private var promptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.tr("Prompt")).font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxText2)
                Text(L10n.tr("any language")).font(.fx(11)).foregroundStyle(Color.fxText3)
                Spacer()
                Button { vm.importRecipeFromPNG() } label: {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(Color.fxText3)
                .help(L10n.tr("Import recipe from a PNG — restores the prompt, seed, size, model and LoRA from any image made here."))
                Button { withAnimation(.easeInOut(duration: 0.18)) { panelsCollapsed.toggle() } } label: {
                    Image(systemName: panelsCollapsed ? "chevron.down" : "chevron.up").font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain).foregroundStyle(Color.fxText3)
                .help(panelsCollapsed ? L10n.tr("Show the settings below the prompt (size, presets, references)")
                                      : L10n.tr("Hide the settings below the prompt (size, presets, references)"))
                // Live prompt+chips size against Klein's 40–70-word sweet spot:
                // gray below, green inside, amber past it.
                Text(L10n.tr("≈ \(vm.promptWordCount) words"))
                    .font(.fxMono(10.5)).foregroundStyle(wordCountColor)
                    .help(vm.characterSheet == nil
                          ? L10n.tr("Prompt plus selected preset phrases. Klein renders best at 40–70 words.")
                          : L10n.tr("Includes the Character sheet layout instructions. Word count is approximate; the encoder limit is 512 tokens."))
            }
            ZStack(alignment: .topLeading) {
                if vm.prompt.isEmpty {
                    Text(L10n.tr("Describe what to generate…"))
                        .font(.fx(12.5)).foregroundStyle(Color.fxText3)
                        .padding(.horizontal, 13).padding(.vertical, 12)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $vm.prompt)
                    .font(.fx(12.5))
                    .foregroundStyle(Color.fxText)
                    .scrollContentBackground(.hidden)
                    .lineSpacing(3)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    // Grows to fill the freed space when the panels are hidden — a clear
                    // visual confirmation that the collapse actually happened.
                    .frame(minHeight: panelsCollapsed ? 340 : 120)
            }
            .fxInsetField(radius: 10)
            .help(L10n.tr("Describe the image in any language. Selected preset phrases and LoRA trigger words are appended automatically at generation — you only write the subject. To place a trigger word mid-sentence instead, type [trigger] where it should go ([trigger:2] = second LoRA in the list)."))
        }
        .fxCard()
    }

    private var characterSheetCard: some View {
        CharacterSheetPanel(settings: $vm.characterSheet, prompt: $vm.prompt) { width, height in
            vm.width = width
            vm.height = height
        }
        .fxCard()
    }

    private var wordCountColor: Color {
        if vm.promptIsLong { return .fxWarning }
        if vm.promptWordCount >= 40 { return .fxOk }
        return .fxText3
    }

    private var paramsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            aspectRow
            HStack(spacing: 10) {
                FxStepper(label: L10n.tr("Width"), value: $vm.width,
                          range: ReferenceSize.minSide...ReferenceSize.maxSide, step: 128,
                          editableDimension: true, grain: vm.regionEnabled ? 32 : ReferenceSize.grain,
                          text: $widthText)
                    .help(L10n.tr("Output width in pixels — Klein renders best near a 1024×1024 area"))
                FxStepper(label: L10n.tr("Height"), value: $vm.height,
                          range: ReferenceSize.minSide...ReferenceSize.maxSide, step: 128,
                          editableDimension: true, grain: vm.regionEnabled ? 32 : ReferenceSize.grain,
                          text: $heightText)
                    .help(L10n.tr("Output height in pixels — Klein renders best near a 1024×1024 area"))
            }
            if vm.sizeIsLarge {
                Text(L10n.tr("Above ~1.1 MP Klein quality degrades (deformations) — its sweet spot is the 1024×1024 area. Generate near 1 MP, then Upscale ×2/×4."))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning)
                    .fixedSize(horizontal: false, vertical: true)
                if vm.ramGB < 24 {
                    Text(L10n.tr("A larger size also grows the final VAE memory spike — on this \(vm.ramGB) GiB Mac it can cause swap or an allocation failure."))
                        .font(.fx(11, weight: .semibold)).foregroundStyle(Color.fxDanger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            stepsRow
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.tr("Seed")).fxLabel()
                    TextField(L10n.tr("random"), text: $vm.seedText)
                        .textFieldStyle(.plain)
                        .font(.fxMono(12))
                        .foregroundStyle(vm.seedIsInvalid ? Color.fxDanger : Color.fxText)
                        .padding(.vertical, 7).padding(.horizontal, 11)
                        .fxInsetField(radius: 8)
                        .help(L10n.tr("Empty = a new random seed every render. Paste a seed from the Gallery to reproduce an image exactly; a batch counts up from it."))
                    if !vm.regionEnabled && vm.seedIsInvalid { Text(L10n.tr("Invalid seed")).font(.fx(10.5)).foregroundStyle(Color.fxDanger) }
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text("LoRA").fxLabel()
                        if !vm.loraSlots.isEmpty {
                            Text("· \(vm.loraSlots.count)").font(.fxMono(10)).foregroundStyle(Color.fxAccent)
                        }
                    }
                    addLoRAMenu
                    if vm.availableLoRAs.isEmpty, let other = vm.loRAsForOtherTier.first?.tier?.shortName {
                        let n = vm.loRAsForOtherTier.count
                        Text(n == 1
                            ? L10n.tr("You have \(n) adapter for \(other). Switch the model to \(other) on the Models tab to use it.")
                            : L10n.tr("You have \(n) adapters for \(other). Switch the model to \(other) on the Models tab to use them."))
                            .font(.fx(11)).foregroundStyle(Color.fxAccent)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            // Added adapters — unlimited; each fuses into the next render, effects combine.
            ForEach(vm.loraSlots) { slot in
                loraRow(slot)
            }
            if !vm.loraSlots.isEmpty {
                Button { vm.clearAllLoRAs() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "xmark.circle").font(.system(size: 10))
                        Text(L10n.tr("Remove all LoRAs"))
                    }.font(.fx(11))
                }
                .buttonStyle(.plain).foregroundStyle(Color.fxText3)
                .help(L10n.tr("Clear the whole LoRA list"))
            }
            if vm.upsamplePrompt, !vm.isI2IMode, vm.activeLoRASlots.contains(where: { $0.item?.trigger.isEmpty == false }) {
                Text(L10n.tr("Qwen3 may rephrase the LoRA trigger — check the result."))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning)
            }
        }
        .fxCard()
        .onDisappear { commitDimensions() }
    }

    /// One-tap output formats — every chip lands on Klein's ~1 MP sweet spot, so the user
    /// never hand-dials a quality-degrading size; the ⇄ button flips portrait/landscape.
    /// Two rows (4 + 3) so all 7 presets fit the narrow panel without the labels wrapping.
    private var aspectRow: some View {
        let chips = GenerateViewModel.aspectChips
        let topRow = Array(chips.prefix(4))
        let bottomRow = Array(chips.dropFirst(4))
        // 4-column grid: chips stretch to fill each column so the row reads evenly (no left clump).
        return VStack(alignment: .leading, spacing: 6) {
            Text(L10n.tr("Aspect")).fxLabel()
            HStack(spacing: 6) {
                ForEach(topRow, id: \.label) { aspectChip($0) }
            }
            HStack(spacing: 6) {
                ForEach(bottomRow, id: \.label) { aspectChip($0) }
                swapButton
            }
        }
    }

    private var swapButton: some View {
        Button { commitDimensions(); vm.swapOrientation(); syncDimensionText() } label: {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.fxText2)
                .padding(.vertical, 6).padding(.horizontal, 9)
                .frame(maxWidth: .infinity)
                .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.fxBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(L10n.tr("Swap width and height (portrait ↔ landscape)"))
    }

    private func aspectChip(_ chip: (label: String, w: Int, h: Int)) -> some View {
        let active = vm.aspectIsActive(chip.w, chip.h)
        let regionPreset = vm.regionEnabled ? RegionCanvasPreset.all.first(where: { $0.ratioWidth == chip.w && $0.ratioHeight == chip.h }) : nil
        let size = regionPreset.map { (width: $0.width, height: $0.height) } ?? GenerateViewModel.aspectSize(chip.w, chip.h)
        return Button { vm.applyAspect(chip.w, chip.h); syncDimensionText() } label: {
            Text(chip.label)
                .font(.fxMono(11))
                .lineLimit(1)
                .foregroundStyle(active ? Color.fxOnAccent : Color.fxText2)
                .padding(.vertical, 5).padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .background(active ? Color.fxAccent : Color.fxInset,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(active ? Color.fxAccent : Color.fxBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(vm.regionEnabled ? "\(GenerateViewModel.aspectName(chip.w, chip.h)) · \(size.width)×\(size.height)"
              : L10n.tr("\(GenerateViewModel.aspectName(chip.w, chip.h)) · \(size.width)×\(size.height) · ⇄ flips it · targets Klein's ~1 MP sweet spot"))
    }

    /// Denoising-steps slider. Klein's distilled sweet spot is 4, but the engine takes ANY
    /// count with no reload — more steps refine longer.
    private var stepsRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(L10n.tr("Steps")).fxLabel()
                Spacer(minLength: 0)
                Text("\(vm.steps)").font(.fxMono(12)).foregroundStyle(Color.fxText)
                if vm.steps != vm.tier.defaultSteps {
                    Button { vm.steps = vm.tier.defaultSteps } label: {
                        Text(L10n.tr("reset \(vm.tier.defaultSteps)")).font(.fxMono(10))
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.fxAccent)
                    .help(L10n.tr("Back to Klein's distilled default (\(vm.tier.defaultSteps))"))
                } else {
                    Text(L10n.tr("default")).font(.fxMono(10)).foregroundStyle(Color.fxText3)
                }
            }
            Slider(value: Binding(get: { Double(vm.steps) },
                                  set: { vm.steps = Int($0.rounded()) }),
                   in: 1...Double(GenerateViewModel.maxSteps), step: 1)
                .tint(.fxAccent)
            HStack {
                Text(L10n.tr("Fast")).font(.fx(10)).foregroundStyle(Color.fxText3)
                Spacer()
                Text(L10n.tr("Quality")).font(.fx(10)).foregroundStyle(Color.fxText3)
            }
        }
        .help(L10n.tr("Denoising steps. Klein is distilled — 4 is its sweet spot (diminishing returns above). More steps refine detail but take proportionally longer, and the model is NOT reloaded — only the render runs longer (e.g. Klein 9B ≈ 33 s/step → 20 steps ≈ 11 min)."))
    }

    /// "Add LoRA" dropdown — lists every compatible adapter not already in the list. Picking one
    /// appends a row. Unlimited; the engine fuses any number with flat RAM.
    private var addLoRAMenu: some View {
        let addedIDs = Set(vm.loraSlots.compactMap { $0.item?.id })
        let selectable = vm.availableLoRAs.filter { !addedIDs.contains($0.id) }
        return Menu {
            ForEach(selectable) { lora in
                Button(lora.fileName) { vm.addLoRA(lora) }
            }
        } label: {
            HStack {
                Text(L10n.tr("Add LoRA")).font(.fx(12.5)).foregroundStyle(Color.fxText)
                Spacer()
                Image(systemName: "chevron.down").font(.system(size: 10)).foregroundStyle(Color.fxText3)
            }
            .padding(.vertical, 7).padding(.horizontal, 11)
            .fxInsetField(radius: 8)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .disabled(selectable.isEmpty)
        .help(vm.availableLoRAs.isEmpty
              ? (vm.loRAsForOtherTier.isEmpty
                 ? L10n.tr("No \(vm.tier.shortName)-compatible adapters — import one on the LoRA tab.")
                 : L10n.tr("No adapters for \(vm.tier.shortName). The ones you have are built for the other tier — switch the model on the Models tab to use them."))
              : (selectable.isEmpty
                 ? L10n.tr("All compatible adapters are already added.")
                 : L10n.tr("Stack a LoRA into the next render — effects combine, no fixed limit. Changing the set reloads clean weights first (instant when cached, up to ~1 min cold).")))
    }

    /// One added-LoRA row: name + remove, a strength slider, and its trigger note.
    @ViewBuilder private func loraRow(_ slot: GenerateViewModel.LoRASlot) -> some View {
        if let lora = slot.item {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "puzzlepiece.extension").font(.system(size: 10)).foregroundStyle(Color.fxAccent)
                    Text(lora.fileName).font(.fx(12)).foregroundStyle(Color.fxText).lineLimit(1)
                    Spacer(minLength: 6)
                    Button { vm.sweepStrength(slot.id) } label: {
                        Image(systemName: "slider.horizontal.below.square.and.square.filled").font(.system(size: 11))
                            .foregroundStyle(Color.fxText3)
                    }
                    .buttonStyle(.plain)
                    .disabled(!vm.canGenerate)
                    .help(L10n.tr("Strength sweep — queue \(GenerateViewModel.sweepScales.count) renders of this prompt with ONE seed at strengths 0.6→1.1, so you can pick the cleanest (subject LoRAs often mutate at 1.0 and are clean around 0.8)."))
                    Button { vm.removeLoRA(slot.id) } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(Color.fxText3)
                    }
                    .buttonStyle(.plain).help(L10n.tr("Remove this LoRA"))
                }
                HStack(spacing: 10) {
                    Text(L10n.tr("Strength")).fxLabel()
                    Slider(value: Binding(
                        get: { vm.loraSlots.first(where: { $0.id == slot.id })?.scale ?? slot.scale },
                        set: { v in if let i = vm.loraSlots.firstIndex(where: { $0.id == slot.id }) { vm.loraSlots[i].scale = v } }
                    ), in: 0...1.5).tint(.fxAccent)
                    TextField("", text: Binding(
                        get: { String(format: "%.2f", vm.loraSlots.first(where: { $0.id == slot.id })?.scale ?? slot.scale) },
                        set: { s in
                            if let i = vm.loraSlots.firstIndex(where: { $0.id == slot.id }) {
                                vm.loraSlots[i].scale = min(max(Float(s.replacingOccurrences(of: ",", with: ".")) ?? vm.loraSlots[i].scale, 0), 1.5)
                            }
                        }
                    ))
                    .frame(width: 44)
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.plain)
                    .font(.fxMono(11)).foregroundStyle(Color.fxText2)
                    pinDefaultButton(slot, lora)
                }
                .help(L10n.tr("How strongly the adapter modifies the model — 1.00 = as trained. Changing it reloads clean weights before the next render."))
                if lora.trigger.isEmpty {
                    Text(L10n.tr("No trigger set — add one on the LoRA tab if needed."))
                        .font(.fx(11)).foregroundStyle(Color.fxText3)
                } else {
                    // Teaches the [trigger] placeholder right where the trigger matters; flips
                    // to "replaces" once the prompt actually carries this slot's token.
                    let token = vm.triggerPlaceholderToken(for: slot.id) ?? "[trigger]"
                    Text(vm.promptUsesTriggerPlaceholder(for: slot.id)
                         ? L10n.tr("Trigger “\(lora.trigger)” replaces \(token) in the prompt.")
                         : L10n.tr("Trigger “\(lora.trigger)” will be added to the prompt automatically — or type \(token) to place it yourself."))
                        .font(.fx(11)).foregroundStyle(Color.fxAccent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 7).padding(.horizontal, 9)
            .background(Color.fxInset.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    /// Pin the slot's current strength as the adapter's default (filled pin = already the default).
    @ViewBuilder private func pinDefaultButton(_ slot: GenerateViewModel.LoRASlot, _ lora: LoRAItem) -> some View {
        let current = vm.loraSlots.first(where: { $0.id == slot.id })?.scale ?? slot.scale
        let isDefault = lora.defaultScale.map { abs($0 - current) < 0.005 } ?? false
        Button { vm.saveDefaultScale(slot.id) } label: {
            Image(systemName: isDefault ? "pin.fill" : "pin")
                .font(.system(size: 10))
                .foregroundStyle(isDefault ? Color.fxAccent : Color.fxText3)
        }
        .buttonStyle(.plain)
        .disabled(isDefault)
        .help(isDefault
              ? L10n.tr("This strength is the adapter's default — it's pre-selected whenever you add it.")
              : L10n.tr("Save \(current, specifier: "%.2f") as this adapter's default strength, applied whenever you add it."))
    }

    private func footer(showActions: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            enhanceToggle
            previewModeRow

            if vm.hasPresets {
                (Text(L10n.tr("+ adds: ")).foregroundColor(.fxAccent) + Text(vm.presetSuffix).foregroundColor(.fxText3))
                    .font(.fxMono(10.5))
                    .fixedSize(horizontal: false, vertical: true).lineLimit(3)
            }
            if vm.promptIsLong {
                Text(vm.characterSheet == nil
                     ? L10n.tr("Prompt is getting long — Klein works best under ~70 words.")
                     : L10n.tr("This sheet has a long description. Shorten the character details so the layout fits the encoder's 512-token limit."))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning)
            }

            HStack(spacing: 8) {
                Text(L10n.tr("\(vm.steps) steps"))
                StatusSep()
                Text(L10n.tr("guidance \(vm.guidance, specifier: "%.1f")"))
                StatusSep()
                Text(vm.tier.license).lineLimit(1)
            }
            .font(.fxMono(11)).foregroundStyle(Color.fxText3)
            .help(L10n.tr("Steps are adjustable above — Klein's distilled sweet spot is 4; more steps refine detail but take longer (no reload). Guidance stays 1.0: the distilled Klein tiers are CFG-free (the engine ignores guidance for them), so there's no slider."))

            HStack(spacing: 10) {
                FxStepper(label: L10n.tr("Batch (images per click)"), value: $vm.batchCount, range: 1...8, step: 1)
                    .help(L10n.tr("Queue this many variants per click — same prompt, sequential seeds. Different prompts: start one, rewrite, then \u{201C}Add to queue\u{201D}."))
            }

            // The single source of truth for "what fuses into the NEXT render" — right where
            // the user commits, so an active LoRA never styles an image unnoticed.
            if !vm.activeLoRASlots.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 10))
                    Text(L10n.tr("LoRA: ") + activeLoRASummary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                .help(L10n.tr("Exactly these adapters fuse into the next render. Changing the set or a strength reloads clean model weights first — instant when the file is cached, up to ~1 min from a cold disk."))
            }

            if showActions {
                Button { generateFromForm() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: vm.isRenderingRegion ? "stop.fill" : "bolt.fill").font(.system(size: 13))
                        Text(vm.generateLabel)
                    }
                }
                .buttonStyle(FxPrimaryButtonStyle(height: 40, fullWidth: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(vm.isStopRequested || (!vm.canGenerate && !vm.isRenderingRegion))
                .opacity(vm.canGenerate || vm.isRenderingRegion ? 1 : 0.5)
                .help(L10n.tr("⌘⏎ — render now with the current settings. During a run it joins the end of the queue and renders."))

                // Compose a batch without running it now. The Queue tab runs them all.
                HStack(spacing: 10) {
                    Button { queueFromForm() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                            Text(L10n.tr("Add to queue"))
                        }.font(.fx(12))
                    }
                    .buttonStyle(FxGhostButtonStyle(height: 30, accentText: true))
                    .disabled(!vm.canGenerate).opacity(vm.canGenerate ? 1 : 0.5)
                    .help(L10n.tr("Add this as a task WITHOUT running it — line up several different prompts, then open the Queue tab and Run all."))
                    Button { saveCardFromForm() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "square.and.arrow.down").font(.system(size: 11, weight: .semibold))
                            Text(L10n.tr("Save as card"))
                        }.font(.fx(12))
                    }
                    .buttonStyle(FxGhostButtonStyle(height: 30))
                    .disabled(!vm.canGenerate).opacity(vm.canGenerate ? 1 : 0.5)
                    .help(L10n.tr("Save this prompt + chips + settings as your own reusable Library card."))
                    if !vm.queue.isEmpty {
                        Button { openQueue() } label: {
                            Text(L10n.tr("\(vm.queue.count) in queue →")).font(.fx(11.5)).foregroundStyle(Color.fxAccent)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.tr("Open the Queue tab to manage and run your tasks."))
                    }
                    Spacer(minLength: 0)
                }
            }

            if vm.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(L10n.tr("Type a prompt first — the button activates when there's text."))
                    .font(.fx(10.5)).foregroundStyle(Color.fxText3)
            }

            if vm.editorRendering {
                // The edit has its own Stop in its window; this one would stop nothing.
                Text(L10n.tr("Edit image is working in its own window."))
                    .font(.fx(10.5)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            } else if vm.isBusy {
                // Region stops between settled GPU steps; ordinary generation and
                // upscaling keep their finish-frame behavior.
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Button(vm.runStopLabel) { vm.cancel() }
                            .disabled(vm.isStopRequested)
                            .buttonStyle(FxGhostButtonStyle(height: 28, accentText: true))
                            .keyboardShortcut(showActions && !regionPresented ? .cancelAction : nil)
                            .help(vm.isRenderingRegion
                                  ? L10n.tr("Stops at the next safe step. The current Region task and pending tasks stay queued.")
                                  : L10n.tr("The image already rendering can't be interrupted — its GPU step can't be cut off. Stop lets it finish and keeps it; any pending queued tasks won't start. Esc."))
                        Spacer()
                        if let eta = vm.etaSeconds, eta > 0 {
                            Text(Self.etaHuman(eta)).font(.fxMono(11)).foregroundStyle(Color.fxText3)
                        }
                    }
                    // Gate on actual pending work (the running item sits at queue[0], so >1 means
                    // at least one task is still waiting) — queueTotal is the run total and isn't
                    // decremented per image, so it would falsely promise "the queue stops" on the
                    // LAST image of a series when nothing is actually pending. During a queued
                    // UPSCALE item the "current image" phrasing would lie (and one still waiting
                    // on the Real-ESRGAN gate is even kept, not finished) — name the work honestly.
                    Text(vm.isRenderingRegion
                         ? L10n.tr("Stops at the next safe step. The current Region task and pending tasks stay queued.")
                         : vm.isUpscaling
                         ? L10n.tr("Stops after the current upscale — tasks not yet run are kept for Run all.")
                         : (vm.queue.count > 1
                            ? L10n.tr("Can't interrupt the current image — it finishes, then the queue stops (kept for Run all).")
                            : L10n.tr("Can't interrupt the current image — it will finish.")))
                        .font(.fx(10.5)).foregroundStyle(Color.fxText3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if vm.queueRunning && vm.queueTotal > 1 {
                queuePanel
            }

            if let err = vm.errorMessage {
                Text(err).font(.fx(11)).foregroundStyle(Color.fxDanger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !vm.statusMessage.isEmpty {
                // The event feedback channel — "Added to queue", "Saved to…", "Upscaled ×2",
                // "Model auto-unloaded"… Without it, actions like Add to queue give no visible feedback.
                Text(vm.statusMessage).font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // After a Stop, the finished-but-cancelled frame was kept + saved — offer to discard it.
            if vm.lastResultWasCancelled, vm.resultImage != nil, !vm.isBusy {
                Button { vm.deleteLastResult() } label: {
                    Label(L10n.tr("Delete this kept image"), systemImage: "trash").font(.fx(11))
                }
                .buttonStyle(.plain).foregroundStyle(Color.fxDanger)
                .help(L10n.tr("The run was stopped but the finished frame was saved to the gallery — remove it."))
            }

            // Keyed off the ENGINE's resident tier, not the selected one — after a tier
            // switch the other tier's ~4–19 GB stays in RAM and must remain unloadable.
            if let resident = vm.residentTier, !vm.isBusy {
                Button { vm.freeMemory() } label: {
                    Label(L10n.tr("Unload \(resident.shortName) from memory"), systemImage: "memorychip")
                        .font(.fx(11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.fxText3)
                .help(L10n.tr("Unload model tensors from memory. Model files stay on disk and reload for the next render."))
            }
        }
    }

    private var activeLoRASummary: String {
        vm.activeLoRASlots.compactMap { slot in
            slot.item.map { "\($0.fileName) @ \(L10n.number(slot.scale, specifier: "%.2f"))" }
        }.joined(separator: " + ")
    }

    /// Compact queue-row seed: full when short (user-typed), truncated for 20-digit randoms.
    private func seedBadge(_ seed: UInt64?) -> String {
        guard let s = seed else { return "" }
        let str = String(s)
        return str.count > 7 ? L10n.tr("s \(str.prefix(5))…") : L10n.tr("s \(str)")
    }

    /// Pending/running items list. The first row is the running one (live dot, no ✕).
    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.tr("QUEUE")).font(.fx(10.5, weight: .semibold)).tracking(0.8).foregroundStyle(Color.fxText3)
                Spacer()
                Text(L10n.tr("\(vm.queueDone) done · \(vm.queue.count) left"))
                    .font(.fxMono(10)).foregroundStyle(Color.fxText3)
            }
            ForEach(vm.queue) { item in
                HStack(spacing: 7) {
                    FxDot(tone: item.id == vm.currentItemID ? .amber : .idle,
                          live: item.id == vm.currentItemID, size: 6)
                    Text(item.label)
                        .font(.fx(11))
                        .foregroundStyle(item.id == vm.currentItemID ? Color.fxText : Color.fxText2)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    // Seed visible per item — a fixed seed left in the field silently
                    // stamps every queued item with the same value.
                    Text(seedBadge(item.request.seed))
                        .font(.fxMono(9.5)).foregroundStyle(Color.fxText3)
                    Text("\(item.request.width)×\(item.request.height)")
                        .font(.fxMono(9.5)).foregroundStyle(Color.fxText3)
                    if item.id != vm.currentItemID {
                        Button { vm.removeQueued(item.id) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold)).foregroundStyle(Color.fxText3)
                        }
                        .buttonStyle(.plain)
                        .help(L10n.tr("Remove this pending item from the queue"))
                    }
                }
            }
        }
        .padding(.vertical, 9).padding(.horizontal, 11)
        .fxInsetField(radius: 10)
    }

    private var enhanceToggle: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { vm.upsamplePrompt.toggle() } label: {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(vm.upsamplePrompt ? Color.fxAccent : Color.fxInset)
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(vm.upsamplePrompt ? Color.fxAccent : Color.fxBorderStrong, lineWidth: 1))
                        .overlay {
                            if vm.upsamplePrompt {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(Color.fxOnAccent)
                            }
                        }
                        .frame(width: 16, height: 16)
                    (Text(L10n.tr("Enhance prompt ")).foregroundColor(.fxText2)
                     + Text(L10n.tr("(Qwen3 adds detail)")).foregroundColor(.fxText3))
                        .font(.fx(12.5))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(vm.isI2IMode || vm.characterSheet != nil)
            .opacity(vm.isI2IMode || vm.characterSheet != nil ? 0.45 : 1)
            .help(L10n.tr("Qwen3 rewrites the prompt with extra descriptive detail before rendering (runs locally). Ignored in I2I mode — with a reference it would load a 24 GB vision model. May rephrase LoRA trigger words."))
            // With a reference, the engine's "enhance" would load a 24 GB Mistral VLM —
            // it is forced off for I2I (see FluxEngine); tell the user why the box is inert.
            if vm.isI2IMode && vm.upsamplePrompt {
                Text(L10n.tr("Ignored in I2I mode — enhancing with a reference would load a 24 GB vision model."))
                    .font(.fx(11)).foregroundStyle(Color.fxWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if vm.characterSheet != nil {
                Text(L10n.tr("Enhance is off for Character sheet to preserve the panel instructions."))
                    .font(.fx(11)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }


    /// Live render preview as ONE explicit 3-state control (Off / At ~75% / Every step) that reads
    /// at a glance, instead of a checkbox with a hidden sub-option. The three chips map to
    /// (livePreview, previewEveryStep): Off=(false,_), At ~75%=(true,false), Every step=(true,true).
    private var previewModeRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.tr("Live preview")).fxLabel()
            HStack(spacing: 6) {
                previewModeChip(L10n.tr("Off"), live: false, every: false,
                                help: L10n.tr("No preview while rendering — fastest."))
                previewModeChip(L10n.tr("At ~75%"), live: true, every: false,
                                help: L10n.tr("One clean preview near the end (~75%), a few seconds slower."))
                previewModeChip(L10n.tr("Every step"), live: true, every: true,
                                help: L10n.tr("Show the image after every step. Early steps look noisy — a bit slower."))
                Spacer(minLength: 0)
            }
        }
    }

    private func previewModeChip(_ label: String, live: Bool, every: Bool, help: String) -> some View {
        // "Off" is active whenever live preview is off, regardless of the every-step flag.
        let active = live ? (vm.livePreview && vm.previewEveryStep == every) : !vm.livePreview
        return Button {
            vm.livePreview = live
            if live { vm.previewEveryStep = every }
        } label: {
            Text(label)
                .font(.fx(11.5))
                .foregroundStyle(active ? Color.fxOnAccent : Color.fxText2)
                .padding(.vertical, 5).padding(.horizontal, 10)
                .background(active ? Color.fxAccent : Color.fxInset,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(active ? Color.fxAccent : Color.fxBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: Column 2 — canvas

    private var canvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(RadialGradient(colors: [Color.fxCanvasTop, Color.fxCanvas],
                                     center: .top, startRadius: 0, endRadius: 700))
            canvasContent
                // Fade only the arrival of a result; clearing/deleting an image is immediate.
                .animation(reduceMotion || vm.resultImage == nil ? nil : .easeOut(duration: 0.25),
                           value: vm.resultImage != nil)
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(recipeDropTargeted ? Color.fxAccent : Color.fxBorder,
                          lineWidth: recipeDropTargeted ? 1.5 : 1))
        .overlay(alignment: .topTrailing) {
            if vm.resultImage == nil { editPhotoButton.padding(12) }
        }
        .overlay {
            if recipeDropTargeted {
                HStack(spacing: 7) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 12))
                    Text(L10n.tr("Drop a PNG to restore its recipe"))
                }
                .font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxText)
                .padding(.vertical, 8).padding(.horizontal, 14)
                .background(Color.fxPanel.opacity(0.96), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.fxAccent, lineWidth: 1))
            }
        }
        // The canvas reads recipes back out of PNGs (the gallery writes one into every
        // image): prompt, seed, size, model and LoRA return to the form in one drop.
        // References have their own drop box — this one is about the RECIPE.
        .onDrop(of: [UTType.fileURL], isTargeted: $recipeDropTargeted) { providers in
            guard let provider = providers.first, !GenerationPrivacy.isDeleting else { return false }
            let privacyRevision = vm.privacyRevision
            fxResolveDroppedFileURL(provider) { url in
                guard let url else { return }
                DispatchQueue.main.async {
                    guard vm.privacyRevision == privacyRevision, !GenerationPrivacy.isDeleting else { return }
                    // The result's drag-OUT starts inside this same drop region — an
                    // aborted drag released over the canvas must not re-apply the
                    // image's own recipe over the user's edits.
                    if let own = vm.lastSavedURL,
                       url.standardizedFileURL.path == own.standardizedFileURL.path {
                        vm.statusMessage = L10n.tr("That image is already on the canvas — drop an older PNG, or use Remix in the Gallery.")
                        return
                    }
                    vm.applyDroppedRecipe(from: url)
                }
            }
            return true
        }
        .shadow(color: .black.opacity(0.4), radius: 14, x: 0, y: 8)
        .frame(minWidth: 240, minHeight: 180)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { canvasFrame = geo.frame(in: .global) }
                .onChange(of: geo.frame(in: .global)) { old, f in
                    canvasFrame = f
                    // Real window/layout resize — this reader is ABOVE .scaleEffect, so it does NOT
                    // fire on a scroll-zoom. The captured fit-rect is now stale, so snap back to a
                    // clean fit instead of letting zoom-toward-cursor drift.
                    if f.size != old.size, resultZoom != 1 || resultPan != .zero {
                        resultZoom = 1; resultPan = .zero
                    }
                }
        })
        .background(CanvasWheelMonitor(canvasFrame: canvasFrame,
            overlays: (openPanel != nil ? [canvasFrame] : []) + (regionPresented ? [regionPanelFrame] : []),
            enabled: vm.resultImage != nil && !vm.isBusy, canPan: resultZoom > 1,
            onZoom: zoomResult, onPan: panResult))
    }

    /// Drag the finished render out — to Finder, a chat, an editor… The provider carries
    /// the saved gallery FILE (with its embedded recipe), not a re-encoded copy.
    private func resultDragProvider() -> NSItemProvider {
        guard let url = vm.lastSavedURL,
              FileManager.default.fileExists(atPath: url.path),
              let provider = NSItemProvider(contentsOf: url) else { return NSItemProvider() }
        provider.suggestedName = url.lastPathComponent
        return provider
    }

    /// Zoom for the result preview toward `p` in global coordinates.
    private func zoomResult(by magnification: CGFloat, at p: CGPoint) {
        let newZoom = min(max(resultZoom * magnification, 1), 6)
        // Zoom toward the cursor: re-solve the pan so the content point under the cursor Q
        // stays under it as the scale changes around the image centre C. At fit (1×) there's
        // no offset, so scrolling all the way back always lands on a clean centred image.
        let factor = newZoom / resultZoom
        if newZoom <= 1 || resultImageFrame.width <= 0 {
            resultPan = .zero
        } else {
            let cx = resultImageFrame.midX, cy = resultImageFrame.midY
            resultPan = CanvasResultPan.clamped(CGSize(
                width:  p.x - cx - factor * (p.x - cx - resultPan.width),
                height: p.y - cy - factor * (p.y - cy - resultPan.height)), zoom: newZoom, fitted: resultImageFrame.size)
        }
        resultZoom = newZoom
    }

    /// Generate has no Fit control, so at fit a scroll does nothing and a zoomed image stays in view.
    private func panResult(by delta: CGSize) {
        resultPan = CanvasResultPan.clamped(CGSize(width: resultPan.width + delta.width,
                                                   height: resultPan.height + delta.height),
                                            zoom: resultZoom, fitted: resultImageFrame.size)
    }

    @ViewBuilder private var canvasContent: some View {
        if let img = vm.resultImage {
            // Flip-compare: show the picked reference IN PLACE of the result (same frame), so
            // identity/color/geometry drift jumps out. Zoom resets on flip (aspects may differ).
            let flippedRef = flippedRefID.flatMap { id in vm.references.first { $0.id == id } }
            let displayed = flippedRef?.image ?? img
            ZStack {
                Image(decorative: displayed, scale: 1)
                    .resizable().scaledToFit()
                    .background(GeometryReader { geo in
                        Color.clear
                            // Capture the fitted rect ONLY at fit (zoom 1, no pan). This
                            // GeometryReader sits UNDER .scaleEffect/.offset, so once zoomed it
                            // reports the SCALED+offset rect and the zoom-toward-cursor centre C
                            // would drift (the cursor slides off the point as you keep scrolling).
                            // At fit the reported frame IS the constant unscaled rect the solver needs.
                            .onAppear { if resultZoom == 1 && resultPan == .zero { resultImageFrame = geo.frame(in: .global) } }
                            .onChange(of: geo.frame(in: .global)) { _, f in
                                // Capture the fitted rect ONLY at fit. Do NOT reset zoom from here:
                                // this reader sits UNDER .scaleEffect, so scrolling to zoom changes
                                // its OWN frame — an else-branch reset here would cancel the zoom on
                                // every scroll step. The resize-while-zoomed
                                // reset is driven by the OUTER canvas reader, which is above the scale.
                                if resultZoom == 1 && resultPan == .zero { resultImageFrame = f }
                            }
                    })
                    .scaleEffect(resultZoom, anchor: .center)
                    .offset(resultPan)
                    // Drag exports what's DISPLAYED: dragging while flipped must hand out the
                    // reference file, not silently the result (whose help text promises a recipe).
                    .onDrag {
                        if let ref = flippedRef {
                            guard let u = ref.url, let p = NSItemProvider(contentsOf: u) else { return NSItemProvider() }
                            p.suggestedName = u.lastPathComponent
                            return p
                        }
                        return resultDragProvider()
                    }
                    .onTapGesture(count: 2) { withAnimation(.easeOut(duration: 0.15)) { resultZoom = 1; resultPan = .zero } }
                    .help(flippedRef == nil
                          ? L10n.tr("Mouse wheel or pinch to zoom toward the cursor; two-finger scroll or middle-button drag to move a zoomed image · double-click to reset. Drag the image out — into Finder, a chat, an editor. The dragged PNG carries the full recipe (prompt, seed, size, LoRA); re-saving as JPEG strips it.")
                          : L10n.tr("Showing the reference — click its thumbnail again for the result. Dragging exports the reference file."))
                resultOverlays
            }
            .transition(.asymmetric(insertion: .opacity, removal: .identity))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else if vm.isBusy && !vm.editorRendering {   // an edit's progress shows in its own window
            Group {
                if let prev = vm.previewImage {
                    // Live render preview — the image taking shape, crossfading between steps.
                    // Shown RAW: early frames ARE noisy, and that's honest — a soft-focus would
                    // hide what the render is doing.
                    ZStack {
                        Image(decorative: prev, scale: 1)
                            .resizable().scaledToFit()
                            .id(vm.previewStep)               // new identity per step → the fade fires
                            .transition(.opacity)
                        VStack {
                            HStack {
                                Spacer()
                                HStack(spacing: 6) {
                                    FxDot(tone: .amber, live: true, size: 6)
                                    Text(L10n.tr("preview · step \(vm.previewStep)/\(vm.renderSteps)"))
                                }
                                .font(.fxMono(10.5)).foregroundStyle(Color.fxText)
                                .fxChip(padV: 3, padH: 9)
                            }
                            .padding(12)
                            Spacer()
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: vm.previewStep)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    RenderWaitingView(phase: waitingPhase, progress: waitingProgress)
                        .padding(.bottom, 36) // Leave room for the existing canvas footer.
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                canvasBottomBar {
                    Text(vm.renderDetails ?? L10n.tr("Rendering…"))
                    Spacer()
                    if let eta = vm.etaSeconds, eta > 0 { Text(Self.etaHuman(eta)) }
                }
            }
        } else if vm.modelMissing || vm.encoderMissing {
            // Missing model or encoder: point at the Models tab instead of an empty canvas
            // whose Generate button would only produce an error.
            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 42)).foregroundStyle(Color.fxAccent.opacity(0.8))
                        // A connected part that moved or whose disk is unplugged is not a download:
                        // say what happened, in the words Models uses for that connection.
                        Text(vm.generationPartUnavailable
                             ? vm.generationPartIssue.map(L10n.tr)
                                ?? L10n.tr("External model unavailable. Reconnect the disk or network share, then Retry or Locate it in Models. The saved connection is retained.")
                             : vm.modelMissing ? L10n.tr("\(vm.tier.shortName) isn't on this Mac yet")
                             : L10n.tr("\(vm.tier.shortName) is missing its text encoder"))
                            .font(.fx(14, weight: .semibold)).foregroundStyle(Color.fxText)
                            .multilineTextAlignment(.center).frame(maxWidth: 420)
                        if !vm.generationPartUnavailable {
                            Text(vm.modelMissing
                                 ? L10n.tr("Download it once in the Models tab — after that everything runs offline.")
                                 : L10n.tr("Download its Text Encoder row in the Models tab — one click fixes it."))
                                .font(.fx(12)).foregroundStyle(Color.fxText3)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 360)
                        }
                        if !vm.missingAssets.isEmpty && !vm.generationPartUnavailable {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(vm.missingAssets) { a in
                                    HStack(spacing: 8) {
                                        Image(systemName: "shippingbox").font(.system(size: 11)).foregroundStyle(Color.fxText3)
                                        Text(a.label).font(.fx(11.5)).foregroundStyle(Color.fxText2)
                                        Spacer(minLength: 10)
                                        Text(L10n.tr("~\(a.gb) GB")).font(.fxMono(11)).foregroundStyle(Color.fxText3)
                                    }
                                }
                                Divider()
                                HStack {
                                    Text(L10n.tr("Total to download")).font(.fx(11.5, weight: .semibold)).foregroundStyle(Color.fxText2)
                                    Spacer(minLength: 10)
                                    Text(L10n.tr("~\(vm.missingAssetsTotalGB) GB")).font(.fxMono(11)).foregroundStyle(Color.fxAccent)
                                }
                            }
                            .padding(11)
                            .frame(maxWidth: 360)
                            .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        // Find leads only when a connected part became unavailable; a first run
                        // downloads in Models.
                        if vm.generationPartUnavailable && vm.generationPartDiskMissing {
                            // The disk comes back when it is plugged in: check again, nothing to find.
                            Button(L10n.tr("Retry")) {
                                if let modelSetup { modelSetup.refresh(clearMessage: false, migrateQuality: false) }
                                else { Task { await vm.syncModelState() } }
                            }
                            .buttonStyle(FxPrimaryButtonStyle(height: 32))
                            .disabled(modelSetup?.busy == true)   // Models checks again when it is free
                            Button(L10n.tr("Open Models")) { openModels() }
                        } else if vm.generationPartUnavailable, let modelSetup {
                            FindModelFolderButton(setup: modelSetup, location: .region)
                                .buttonStyle(FxPrimaryButtonStyle(height: 32))
                            Button(L10n.tr("Open Models")) { openModels() }
                        } else {
                            Button(L10n.tr("Open Models")) { openModels() }
                                .buttonStyle(FxPrimaryButtonStyle(height: 32))
                            if let modelSetup { FindModelFolderButton(setup: modelSetup, location: .region) }
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                }
            }
        } else {
            VStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 42)).foregroundStyle(Color.fxText3.opacity(0.7))
                Text(L10n.tr("Your image will appear here")).font(.fx(13)).foregroundStyle(Color.fxText3)
                Text("\(vm.width) × \(vm.height) · \(vm.tier.displayName)")
                    .font(.fxMono(11)).foregroundStyle(Color.fxText3.opacity(0.8))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .help(L10n.tr("Drop a Typhoonminigen PNG anywhere on the canvas to restore its full recipe — prompt, seed, size, model and LoRA return to the form."))
        }
    }

    private var waitingPhase: String {
        if vm.isUpscaling { return vm.renderPhase ?? L10n.tr("Upscaling…") }
        if vm.currentStep == 0 { return vm.renderPhase ?? L10n.tr("Preparing…") }
        if vm.currentStep >= vm.renderSteps { return L10n.tr("Finishing image…") }
        return L10n.tr("step \(vm.currentStep) / \(vm.renderSteps)")
    }

    private var waitingProgress: Double? {
        // Percent is denoising progress only, never elapsed time or an invented loading ETA.
        guard !vm.isUpscaling, vm.currentStep > 0, vm.currentStep < vm.renderSteps else { return nil }
        return vm.progress
    }

    private var resultOverlays: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    FxDot(tone: vm.lastSavedURL == nil ? .amber : .ok)
                    Text(vm.savingResult ? L10n.tr("Saving…") : (vm.lastSavedURL == nil ? L10n.tr("Not saved") : L10n.tr("Saved")))
                }
                    .font(.fx(10.5)).foregroundStyle(Color.fxText).fxChip(padV: 3, padH: 9)
                Spacer()
                Button { vm.openImageEditor() } label: {
                    Label(L10n.tr("Edit"), systemImage: "paintbrush.pointed").font(.fx(10.5)).foregroundStyle(Color.fxText)
                }
                .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                .disabled(vm.isBusy || vm.queueRunning || vm.isDescribing)
                .help(L10n.tr("Change a selected area while keeping the surrounding image."))
                Button { vm.upscaleResult(scale: 2) } label: {
                    Text("×2").font(.fx(10.5)).foregroundStyle(Color.fxText)
                }
                .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                .disabled(vm.isUpscaling || vm.lastSavedURL == nil)
                .help(L10n.tr("Upscale ×2 with Real-ESRGAN — saves a new PNG next to the original in the Gallery. Generate near 1 MP, then upscale, instead of rendering large."))
                Button { vm.upscaleResult(scale: 4) } label: {
                    Text(vm.isUpscaling ? "…" : "×4").font(.fx(10.5)).foregroundStyle(Color.fxText)
                }
                .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                .disabled(vm.isUpscaling || vm.lastSavedURL == nil)
                .help(L10n.tr("Upscale ×4 with Real-ESRGAN — saves a new PNG next to the original in the Gallery. Generate near 1 MP, then upscale, instead of rendering large."))
                Button { vm.saveResultAs() } label: { Text(L10n.tr("save")).font(.fx(10.5)).foregroundStyle(Color.fxText) }
                    .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                    .disabled(vm.savingResult || vm.resultImage == nil)
                    .help(vm.lastSavedURL == nil ? L10n.tr("Save image") : L10n.tr("Export a copy to a location you choose (the original is already in the Gallery)"))
                Button { vm.pinLastSeed() } label: { Text(L10n.tr("pin seed")).font(.fx(10.5)).foregroundStyle(Color.fxText) }
                    .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                    .help(L10n.tr("Put this image's seed into the Seed field — follow-up renders iterate on the same composition"))
                Button { vm.useResultAsReference() } label: { Text(L10n.tr("to I2I")).font(.fx(10.5)).foregroundStyle(Color.fxText) }
                    .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
                    .help(L10n.tr("Add this result as an I2I reference (max \(GenerateViewModel.maxReferences)). The first reference also snaps the output size to its aspect ratio."))
                Button { vm.clearPreview() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Color.fxText)
                }
                .buttonStyle(.plain).fxChip(padV: 4, padH: 7)
                .accessibilityLabel(L10n.tr("Clear canvas"))
                .disabled(vm.savingResult)
                .help(L10n.tr("Clear the canvas — the image itself stays in the Gallery"))
            }
            .padding(12)
            .background(LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom))
            HStack(spacing: 8) {
                canvasZoomButton(1 / 1.25, symbol: "minus.magnifyingglass", label: L10n.tr("Zoom out"))
                canvasZoomButton(1.25, symbol: "plus.magnifyingglass", label: L10n.tr("Zoom in"))
                Spacer()
                editPhotoButton
            }
            .padding(.horizontal, 12)
            Spacer()
            if !vm.references.isEmpty { refFlipStrip }
            canvasBottomBar {
                Text(vm.resultDetails ?? L10n.tr("Image details unavailable"))
                Spacer()
                Text(resultMeta)
            }
        }
    }

    private func canvasZoomButton(_ factor: CGFloat, symbol: String, label: String) -> some View {
        Button { zoomResult(by: factor, at: CGPoint(x: canvasFrame.midX, y: canvasFrame.midY)) } label: {
            Image(systemName: symbol).font(.fx(10.5)).foregroundStyle(Color.fxText)
        }
        .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
        .disabled(vm.isBusy)
        .accessibilityLabel(label)
        .help(label)
    }

    private var editPhotoButton: some View {
        Button { vm.selectPhotoForEditing() } label: {
            Label(L10n.tr("Edit a photo…"), systemImage: "photo.badge.pencil")
                .font(.fx(10.5)).foregroundStyle(Color.fxText)
        }
        .buttonStyle(.plain).fxChip(padV: 3, padH: 9)
        .disabled(vm.isBusy || vm.queueRunning || vm.isDescribing)
        .help(L10n.tr("Open your photo to edit a selected area while keeping the surrounding image."))
    }

    /// Flip-compare strip: one thumb per loaded reference; click flips the canvas between that
    /// reference and the result at the same size, click again to return.
    private var refFlipStrip: some View {
        HStack(spacing: 6) {
            ForEach(vm.references) { ref in
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        flippedRefID = (flippedRefID == ref.id) ? nil : ref.id
                        resultZoom = 1; resultPan = .zero   // aspect may differ — re-fit
                    }
                } label: {
                    Image(decorative: ref.image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(flippedRefID == ref.id ? Color.fxAccent : Color.white.opacity(0.35),
                                          lineWidth: flippedRefID == ref.id ? 2 : 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.tr("Compare reference \((vm.references.firstIndex(where: { $0.id == ref.id }) ?? 0) + 1) with result"))
                .accessibilityValue(flippedRefID == ref.id ? L10n.tr("Showing reference") : L10n.tr("Showing result"))
                .help(L10n.tr("Flip between this reference and the result in place — the honest way to judge whether the fine identity survived, not just the general look."))
            }
            if flippedRefID != nil, vm.references.contains(where: { $0.id == flippedRefID }) {
                Text(L10n.tr("showing reference — click again for the result"))
                    .font(.fxMono(9.5)).foregroundStyle(Color.fxText)
                    .fxChip(padV: 3, padH: 8)
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var resultMeta: String {
        var parts: [String] = []
        if let seed = vm.lastSeed { parts.append(L10n.tr("seed \(shortSeed(seed))")) }
        if let t = vm.lastGenText { parts.append(t) }
        return parts.joined(separator: " · ")
    }

    private func shortSeed(_ seed: UInt64) -> String {
        let s = String(seed)
        guard s.count > 10 else { return s }
        return "\(s.prefix(4))…\(s.suffix(5))"
    }

    private func canvasBottomBar<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8) { content() }
            .font(.fxMono(11)).foregroundStyle(Color.fxText2)
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(Color.fxPanel.opacity(0.94))
    }

    // MARK: Column 3 — telemetry rail

    private var rail: some View {
        VStack(spacing: 12) {
            genRailCard
            // Telemetry is read inside this leaf: a sample re-renders these cards, not Generate.
            TelemetryReader(telemetry: telemetry) { s in
                VStack(spacing: 12) {
                    cpuRailCard(s)
                    gpuRailCard(s)
                    ramRailCard(s)
                    mlxRailCard(s)
                    storageRailCard(s)
                }
            }
        }
    }

    /// The card is Generate's own: an edit renders in its window and shows its progress there.
    private var generateRendering: Bool { vm.isBusy && !vm.editorRendering }
    private var genProgress: Double { generateRendering ? vm.progress : (vm.progress > 0 && !vm.editorRendering ? 1 : 0) }

    // Simple and bold: big % inside the ring, one human time line, one small step line.
    // No s/it engineering.
    private var genRailCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                FxDot(tone: .amber, live: generateRendering)
                Text(L10n.tr("GENERATION")).font(.fx(11, weight: .semibold)).tracking(0.8).foregroundStyle(Color.fxText3)
            }
            HStack(spacing: 14) {
                ZStack {
                    Ring(pct: genProgress, size: 72, lineWidth: 7)
                    Text("\(Int(genProgress * 100))%")
                        .font(.fxMono(15, weight: .bold)).foregroundStyle(Color.fxText)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(genStateWord)
                        .font(.fx(13, weight: .semibold))
                        .foregroundStyle(generateRendering ? Color.fxAccent : Color.fxText2)
                    if generateRendering {
                        if let eta = vm.etaSeconds, eta > 0 {
                            Text(Self.etaHuman(eta)).font(.fxMono(11)).foregroundStyle(Color.fxText3)
                        }
                        Text(L10n.tr("step \(vm.currentStep) of \(vm.renderSteps)"))
                            .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                        if vm.queueRunning && vm.queueTotal > 1 {
                            Text(L10n.tr("image \(min(vm.queueDone + 1, vm.queueTotal)) of \(vm.queueTotal)"))
                                .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                        }
                    } else if let t = vm.lastGenText {
                        Text(L10n.tr("in \(t)")).font(.fxMono(11)).foregroundStyle(Color.fxText3)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 12)
    }

    private var genStateWord: String {
        if generateRendering {
            // A queued upscale never ticks a denoise step, so currentStep stays 0 for its whole
            // run — "warming up" would read as a hung render. Name the real work instead.
            if vm.isUpscaling { return L10n.tr("upscaling") }
            return vm.currentStep == 0 ? L10n.tr("warming up") : L10n.tr("rendering")
        }
        return genProgress > 0 ? L10n.tr("done") : L10n.tr("idle")
    }

    /// "~40 s left" under 90 s, "~7 min left" above — no raw three-digit second counts.
    static func etaHuman(_ s: Double) -> String {
        if s < 90 { return L10n.tr("~\(Int(s.rounded())) s left") }
        return L10n.tr("~\(Int((s / 60).rounded(.up))) min left")
    }

    // CPU — load % + history sparkline + core count.
    private func cpuRailCard(_ s: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            metricHead("cpu", "CPU", "\(Int(s.cpuPercent.rounded()))%", tone: loadTone(s.cpuPercent))
            Sparkline(data: telemetry.cpuHistory, color: .fxAccent).frame(height: 40)
            railFootnote(L10n.tr("\(ProcessInfo.processInfo.activeProcessorCount)-core CPU"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 13)
    }

    // GPU — load % + history sparkline + chip name & thermal state.
    private func gpuRailCard(_ s: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            metricHead("display", "GPU", "\(Int(s.gpuPercent.rounded()))%", tone: loadTone(s.gpuPercent))
            railFootnote("\(s.gpuName) · \(s.gpuCoreCount > 0 ? "\(s.gpuCoreCount)-core" : "GPU")")
            Sparkline(data: telemetry.gpuHistory, color: .fxAccent).frame(height: 40)
            railStatDot(L10n.tr("thermal"), thermalLabel(s.thermalState), tone: thermalTone(s.thermalState))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 13)
    }

    // RAM — whole-system memory: % used (big), live load graph, used/total bar.
    private func ramRailCard(_ s: TelemetrySnapshot) -> some View {
        let frac = Meter.fraction(Double(s.systemUsedBytes), Double(s.systemTotalBytes))
        return VStack(alignment: .leading, spacing: 10) {
            metricHead("memorychip", "RAM", "\(Int((frac * 100).rounded()))%", tone: ramTone(frac))
            Sparkline(data: telemetry.ramHistory, color: .fxAccent).frame(height: 40)
            Meter(value: frac, ok: frac < 0.8)
            HStack {
                Text(L10n.tr("\(ByteFormat.memory(s.systemUsedBytes, locale: L10n.locale)) used"))
                Spacer()
                Text(L10n.tr("\(ByteFormat.memory(s.systemTotalBytes, locale: L10n.locale)) total"))
            }
            .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 13)
    }

    // MLX — Klein's framework memory: active (big), trend, peak/total bar, pressure & swap.
    private func mlxRailCard(_ s: TelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            metricHead("square.stack.3d.up.fill", L10n.tr("MLX MEMORY"), ByteFormat.memory(s.mlxActiveBytes, locale: L10n.locale), tone: .fxOk)
            railFootnote(L10n.tr("active tensors · not total app memory"))
            Sparkline(data: telemetry.mlxHistory, color: .fxOk).frame(height: 40)
            // Bar = session PEAK / total (matches the "peak / total" labels below); the live
            // sparkline above already shows the dynamic active trend.
            Meter(value: Meter.fraction(Double(s.mlxPeakBytes), Double(s.systemTotalBytes)), ok: true)
            HStack {
                Text(L10n.tr("\(ByteFormat.memory(s.mlxPeakBytes, locale: L10n.locale)) MLX peak since reset"))
                Spacer()
                Text(L10n.tr("\(ByteFormat.memory(s.systemTotalBytes, locale: L10n.locale)) total"))
            }
            .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
            railDivider
            railStatDot(L10n.tr("pressure"), pressureLabel(s.memoryPressureLevel), tone: pressureTone(s.memoryPressureLevel))
            railStat(L10n.tr("reusable MLX cache"), ByteFormat.memory(s.mlxCacheBytes, locale: L10n.locale))
            railStat(L10n.tr("app footprint"), s.appFootprintBytes > 0 ? ByteFormat.memory(s.appFootprintBytes, locale: L10n.locale) : L10n.tr("Unavailable"))
            railStat(L10n.tr("system swap"), ByteFormat.memory(s.swapUsedBytes, locale: L10n.locale))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 13)
    }

    // Storage — disk: % used (big), used/total bar, free space.
    private func storageRailCard(_ s: TelemetrySnapshot) -> some View {
        let frac = Meter.fraction(Double(s.diskTotalBytes - s.diskFreeBytes), Double(s.diskTotalBytes))
        return VStack(alignment: .leading, spacing: 10) {
            metricHead("externaldrive", L10n.tr("STORAGE"), "\(Int((frac * 100).rounded()))%")
            Meter(value: frac)
            HStack {
                Text(L10n.tr("\(ByteFormat.string(s.diskFreeBytes, locale: L10n.locale)) free"))
                Spacer()
                Text(L10n.tr("\(ByteFormat.string(s.diskTotalBytes, locale: L10n.locale)) total"))
            }
            .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 13)
    }

    // MARK: Rail helpers
    /// Card header: icon + uppercase title (left), big mono value (right).
    private func metricHead(_ icon: String, _ title: String, _ value: String, tone: Color = .fxText) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Color.fxText3)
            Text(title).font(.fx(11, weight: .semibold)).tracking(0.8).foregroundStyle(Color.fxText3)
            Spacer(minLength: 6)
            Text(value).font(.fxMono(18, weight: .bold)).foregroundStyle(tone)
        }
    }
    private func railFootnote(_ text: String) -> some View {
        Text(text).font(.fxMono(10)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
    }
    private func loadTone(_ pct: Double) -> Color { pct >= 90 ? .fxDanger : (pct >= 70 ? .fxAccent : .fxText) }
    private func ramTone(_ frac: Double) -> Color { frac >= 0.9 ? .fxDanger : (frac >= 0.8 ? .fxAccent : .fxText) }
    private func railStat(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.fx(11.5)).foregroundStyle(Color.fxText2)
            Spacer()
            Text(value).font(.fxMono(12)).foregroundStyle(Color.fxText)
        }
    }
    private func railStatDot(_ label: String, _ value: String, tone: FxTone) -> some View {
        HStack {
            Text(label).font(.fx(11.5)).foregroundStyle(Color.fxText2)
            Spacer()
            HStack(spacing: 6) { FxDot(tone: tone); Text(value).font(.fxMono(12)).foregroundStyle(Color.fxText) }
        }
    }
    private var railDivider: some View {
        Rectangle().fill(Color.fxBorder).frame(height: 1).padding(.vertical, 1)
    }
    private func thermalLabel(_ v: Int) -> String { [L10n.tr("normal"), L10n.tr("warm"), L10n.tr("hot"), L10n.tr("critical")][min(3, max(0, v))] }
    private func thermalTone(_ v: Int) -> FxTone {
        switch v { case ...0: return .ok; case 3: return .danger; default: return .amber }
    }
    private func pressureLabel(_ v: Int) -> String {
        switch v { case 1: return L10n.tr("normal"); case 2: return L10n.tr("elevated"); case 4: return L10n.tr("critical"); default: return L10n.tr("unavailable") }
    }
    private func pressureTone(_ v: Int) -> FxTone {
        switch v { case 4: return .danger; case 2: return .amber; case 1: return .ok; default: return .idle }
    }
}

// MARK: - Reference images (up to 4 slots) / drop zone
private struct ReferenceImageSection: View {
    @Bindable var vm: GenerateViewModel
    @State private var preview: GenerateViewModel.ReferenceSlot?
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "photo.badge.arrow.down").font(.system(size: 13)).foregroundStyle(Color.fxText3)
                Text(L10n.tr("References (I2I)")).font(.fx(12, weight: .medium)).foregroundStyle(Color.fxText3)
                if vm.isI2IMode {
                    Text(vm.references.count > 1 ? L10n.tr("· I2I ×\(vm.references.count)") : L10n.tr("· I2I"))
                        .font(.fx(10.5, weight: .semibold)).foregroundStyle(Color.fxAccent)
                }
                Spacer(minLength: 8)
                if vm.references.count > 1 || vm.pendingReferenceCount > 0 {
                    Button(L10n.tr("Clear")) { vm.clearReferences() }
                        .buttonStyle(FxGhostButtonStyle(height: 22, accentText: true))
                        .help(L10n.tr("Remove all references and return to text-to-image — the output size you had before adding references is restored."))
                }
            }

            if !vm.references.isEmpty {
                HStack(spacing: 8) {
                    ForEach(vm.references) { slot in
                        slotThumb(slot)
                    }
                    Spacer(minLength: 0)
                }
                if vm.references.count >= 2 {
                    Text(L10n.tr("Each reference adds time at 1024² (RAM stays ~flat): Klein 9B — 2 refs ≈ 6–7 min, 3 refs ≈ 10 min, 4 refs ≈ 14 min; Klein 4B is faster."))
                        .font(.fx(11)).foregroundStyle(Color.fxText3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button { vm.describeReferences() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "text.viewfinder").font(.system(size: 11))
                            Text(vm.isDescribing ? L10n.tr("Describing…") : L10n.tr("Describe with AI"))
                        }
                        .font(.fx(11.5))
                    }
                    .buttonStyle(FxGhostButtonStyle(height: 26, accentText: true))
                    .disabled(vm.isDescribing || vm.isBusy || vm.queueRunning)
                    .opacity(vm.isDescribing || vm.isBusy || vm.queueRunning ? 0.5 : 1)
                    .help(L10n.tr("The local vision model chosen in Models looks at each reference and appends its description to the prompt, keeping your original text. You can edit the result freely."))
                    if vm.isDescribing {
                        // Describe must stay abortable — a stuck run would otherwise latch the
                        // whole Generate button until relaunch.
                        Button(L10n.tr("Cancel")) { vm.cancelDescribe() }
                            .buttonStyle(FxGhostButtonStyle(height: 26))
                            .help(L10n.tr("Stops after the current reference; an in-flight download stops immediately"))
                    } else {
                        Text(L10n.tr("writes what it sees into the prompt"))
                            .font(.fx(10.5)).foregroundStyle(Color.fxText3).lineLimit(1)
                    }
                }
            }

            if vm.pendingReferenceCount > 0 {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.tr("Loading references: \(vm.pendingReferenceCount)"))
                        .font(.fx(11)).foregroundStyle(Color.fxText3)
                }
            }
            if vm.references.count + vm.pendingReferenceCount < GenerateViewModel.maxReferences {
                FxDropZone(isTargeted: isTargeted) {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.down.doc").font(.system(size: 20)).foregroundStyle(Color.fxText3.opacity(0.8))
                        (Text(vm.references.isEmpty ? L10n.tr("Drop here or ") : L10n.tr("Add another or ")).foregroundColor(.fxText3)
                         + Text(L10n.tr("choose files…")).foregroundColor(.fxAccent))
                            .font(.fx(12))
                        Text("\(vm.references.count)/\(GenerateViewModel.maxReferences)")
                            .font(.fxMono(10)).foregroundStyle(Color.fxText3)
                    }
                }
                // Register the WHOLE padded box as the hit area — without this the drop
                // (and the click) only land on the icon/text, so a Finder drag onto the empty
                // part of the box silently does nothing.
                .contentShape(Rectangle())
                .onTapGesture { vm.selectReferenceImages() }
                .onDrop(of: [UTType.fileURL, UTType.image], isTargeted: $isTargeted) { providers in
                    let free = GenerateViewModel.maxReferences - vm.references.count - vm.pendingReferenceCount
                    guard free > 0, !providers.isEmpty else { return false }
                    for provider in providers.prefix(free) {
                        guard let reservation = vm.reserveReferenceImport() else { break }
                        // Prefer the image-DATA representation. A Finder/Desktop image file
                        // exposes BOTH a file URL and its image bytes, and loading the bytes is
                        // reliable — whereas loadObject(URL:) intermittently yields nil for Finder
                        // drags on some macOS builds, which would silently lose the drop.
                        // Photos / a browser also vend image data. Fall back to the file URL only
                        // when the provider exposes no image representation at all.
                        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                                // On-disk file (Finder/Desktop): decode from the reliable image
                                // DATA (loadObject(URL:) is flaky for Finder drags),
                                // but ALSO keep the file URL so the saved recipe records this
                                // reference (buildRequest reads slot.url?.path) and the gallery
                                // gets its "Reference:" line + flip. The box captures the
                                // (thread-safe but non-Sendable) provider into the outer
                                // @Sendable completion so the nested data load is warning-free.
                                let box = SendableProvider(provider)
                                fxResolveDroppedFileURL(provider) { url in
                                    _ = box.provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                                        DispatchQueue.main.async {
                                            if let data {
                                                vm.addReference(fromImageData: data, url: url, reservation: reservation)
                                            } else if let url {
                                                // Image bytes unavailable (corrupt/odd file): retry by
                                                // URL, which reports an honest "Couldn't read…" if it
                                                // also fails — no silent drop.
                                                vm.addReference(from: url, reservation: reservation)
                                            } else { vm.failReferenceImport(reservation) }
                                        }
                                    }
                                }
                            } else {
                                // Photos / browser drag — image bytes, no file on disk.
                                _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                                    DispatchQueue.main.async {
                                        if let data { vm.addReference(fromImageData: data, reservation: reservation) }
                                        else { vm.failReferenceImport(reservation); vm.statusMessage = L10n.tr("Couldn't read the dropped image.") }
                                    }
                                }
                            }
                        } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                            fxResolveDroppedFileURL(provider) { url in
                                DispatchQueue.main.async {
                                    if let url { vm.addReference(from: url, reservation: reservation) }
                                    else { vm.failReferenceImport(reservation) }
                                }
                            }
                        } else { vm.failReferenceImport(reservation) }
                    }
                    return true
                }
                .help(L10n.tr("Drop up to \(GenerateViewModel.maxReferences) images here, or click to choose files. The first reference sets the output size to its aspect; the engine downscales references to a ≤1024² area. Each extra reference adds minutes of render time."))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fxCard(padding: 12)
        .imageWorkspaceWindow(item: $preview, title: L10n.tr("Reference"), autosaveName: "referencePreview.windowFrame") { slot in
            VStack(spacing: 12) {
                ZoomableImageViewport(imageSize: CGSize(width: slot.image.width, height: slot.image.height)) { size in
                    Image(decorative: slot.image, scale: 1).resizable().interpolation(.high)
                        .frame(width: size.width, height: size.height)
                }
                HStack {
                    Text(slot.url?.lastPathComponent ?? L10n.tr("generated result")).lineLimit(1)
                    Spacer()
                    Button(L10n.tr("Close")) { preview = nil }.keyboardShortcut(.cancelAction)
                }
            }.padding(16).background(Color.fxBg).foregroundStyle(Color.fxText)
        }
        .onChange(of: vm.references.map(\.id)) { _, ids in
            if let preview, !ids.contains(preview.id) { self.preview = nil }
        }
    }

    private func slotThumb(_ slot: GenerateViewModel.ReferenceSlot) -> some View {
        ZStack(alignment: .topTrailing) {
            Button { preview = slot } label: {
            Image(decorative: slot.image, scale: 1)
                .resizable().scaledToFill()
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
            }.buttonStyle(.plain).accessibilityLabel(L10n.tr("Preview reference"))
            Button { vm.removeReference(slot.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color.fxText)
                    .frame(width: 16, height: 16)
                    .background(Color.fxPanel.opacity(0.96), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(3)
            .help(L10n.tr("Remove this reference"))
        }
        .help(slot.url?.lastPathComponent ?? L10n.tr("generated result"))
    }
}

/// Owns the canvas input monitor for exactly as long as the canvas
/// exists. A local monitor sees every window's events, so it acts only on its own key window's
/// events over the canvas, with no sheet, modal panel or overlay in the way; everything else
/// passes through untouched.
private struct CanvasWheelMonitor: NSViewRepresentable {
    var canvasFrame: CGRect
    var overlays: [CGRect]
    var enabled: Bool
    var canPan: Bool
    var onZoom: (CGFloat, CGPoint) -> Void
    var onPan: (CGSize) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.install()
        return view
    }
    func updateNSView(_ view: MonitorView, context: Context) {
        view.canvasFrame = canvasFrame; view.overlays = overlays
        view.enabled = enabled; view.canPan = canPan
        view.onZoom = onZoom; view.onPan = onPan
    }
    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.uninstall() }

    final class MonitorView: NSView {
        var canvasFrame: CGRect = .zero
        var overlays: [CGRect] = []
        var enabled = false { didSet { if !enabled { input.reset() } } }
        var canPan = false { didSet { if !canPan { _ = input.endMiddleDrag() } } }
        var onZoom: (CGFloat, CGPoint) -> Void = { _, _ in }
        var onPan: (CGSize) -> Void = { _ in }
        private var monitor: Any?
        private var input = ImageViewportInputState()
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func install() {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: nil)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .otherMouseDown,
                                                                  .otherMouseDragged, .otherMouseUp]) { [weak self] event in
                guard let self, self.enabled, let window = self.window else { return event }
                // This view covers the canvas exactly: its own coordinates plus the canvas origin
                // are the global coordinates the zoom and the overlay frames use.
                let local = self.convert(event.locationInWindow, from: nil)
                let point = CGPoint(x: self.canvasFrame.minX + local.x, y: self.canvasFrame.minY + local.y)
                let accepts = { (canvas: CGRect, overlays: [CGRect]) in
                    ImageViewportEventScope.accepts(
                        eventWindow: event.window.map { ObjectIdentifier($0) }, canvasWindow: ObjectIdentifier(window),
                        canvasWindowIsKey: window.isKeyWindow, canvasWindowHasSheet: window.attachedSheet != nil,
                        appHasModalWindow: NSApp.modalWindow != nil,
                        point: point, canvas: canvas, overlays: overlays)
                }
                if event.type == .otherMouseDragged || event.type == .otherMouseUp, event.buttonNumber == 2 {
                    // A middle drag that began on the canvas follows the pointer past its edge and
                    // across overlays until release, like the shared viewport; only a sheet, a modal
                    // or another key window ends it early.
                    guard accepts(.infinite, []) else {
                        _ = self.input.endMiddleDrag()
                        return event
                    }
                    if event.type == .otherMouseUp { return self.input.endMiddleDrag() ? nil : event }
                    guard let delta = self.input.dragMiddle(to: point) else { return event }
                    self.onPan(delta)
                    return nil
                }
                guard accepts(self.canvasFrame, self.overlays) else { return event }
                switch event.type {
                case .scrollWheel, .magnify:
                    let action = event.type == .magnify
                        ? ImageViewportScrollAction.magnify(by: event.magnification)
                        : ImageViewportScrollAction.route(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                                          precise: event.hasPreciseScrollingDeltas)
                    switch action {
                    case .pan(let delta): self.onPan(delta)
                    case .zoom(let factor): self.onZoom(factor, point)
                    case nil: break
                    }
                    return nil   // consume so the controls column doesn't also scroll
                case .otherMouseDown:
                    // Middle button (number 2) pans a zoomed result; other buttons keep their meaning.
                    guard self.canPan, event.buttonNumber == 2 else { return event }
                    self.input.beginMiddleDrag(at: point)
                    return nil
                default:
                    return event
                }
            }
        }
        @objc private func windowResignedKey(_ notification: Notification) {
            guard let resigned = notification.object as? NSWindow, resigned === window else { return }
            _ = input.endMiddleDrag()
        }
        func uninstall() {
            // SwiftUI dismantles this view while invalidating its graph: never call back into view state.
            enabled = false
            onZoom = { _, _ in }
            onPan = { _ in }
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

extension GenerateViewModel {
    /// Where the selected model lives right now, shown by the title bar chip and the Model card;
    /// `modelStateHelp` explains every state it can show.
    var modelStateText: String {
        if isModelLoaded { return L10n.tr("in memory") }
        if modelMissing || encoderMissing {
            return generationPartUnavailable ? L10n.tr("Reconnect source") : L10n.tr("not downloaded")
        }
        return editingPartsMissing.isEmpty ? L10n.tr("on disk") : L10n.tr("Ready to generate")
    }

    static var modelStateHelp: String {
        L10n.tr("“in memory”: the next render starts at once. “on disk”: the model loads on the next render. “Ready to generate”: Edit image still needs a model part. “Reconnect source”: a model folder moved or its disk is not connected. “not downloaded”: get it in Models.")
    }
}
