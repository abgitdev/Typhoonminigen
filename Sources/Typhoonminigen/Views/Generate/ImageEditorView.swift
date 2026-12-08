import SwiftUI
import AppKit

struct ImageEditorView: View {
    @Bindable var vm: GenerateViewModel
    @Bindable var session: ImageEditSession
    var modelSetup: ModelSetupController? = nil
    var openModels: () -> Void = {}
    @State private var stroke: [CGPoint] = []
    @State private var handTool = false
    @State private var spacePanning = false
    @State private var selectionShift = false
    @State private var hover: CGPoint?
    @State private var softnessDraft = 12.0
    @State private var adjustingSoftness = false
    @State private var keyboardSelection = ImageEditorKeyboardSelection()
    @State private var showPreviewSelection = false
    @FocusState private var canvasFocused: Bool

    private var canPreview: Bool {
        keyboardSelection.areaStart == nil
            && !session.selecting && !session.masksPending && !session.editModelBlocked && session.modelAvailabilityChecked && !session.startWaitsForModelCheck && session.modelAvailabilityIssue == nil && !session.effectiveMask.isEmpty
            && (!session.mode.requiresPrompt || !session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                editorHeader.padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 6)
                ScrollView {
                    editorContent(canvasHeight: max(250, viewport.size.height - 440))
                        .frame(minHeight: max(0, viewport.size.height - 90))
                        .padding(18)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(minWidth: 520, idealWidth: 1100, minHeight: 420, idealHeight: 900)
        .background(Color.fxBg).foregroundStyle(Color.fxText)
        .preferredColorScheme(AppAppearance.shared.theme.colorScheme)
        .modelFolderSearch(modelSetup, at: .editor)
        .onAppear { softnessDraft = session.edgeSoftness; vm.refreshImageEditAvailability() }
        .onChange(of: session.replacementTier) { _, _ in vm.refreshImageEditAvailability() }
        .onChange(of: session.mode) { _, _ in vm.refreshImageEditAvailability() }
        .task(id: "\(session.revision)-\(session.mode.rawValue)-\(session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)") {
            // Let a short sequence of brush/selection changes settle before
            // classifying; Preview can still resolve a name immediately.
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await vm.refreshImageEditRemovalName()
        }
        .onChange(of: session.edgeSoftness) { _, value in softnessDraft = value }
        .onChange(of: session.tool) { _, _ in keyboardSelection.cancelArea() }
        .onChange(of: session.revision) { _, _ in keyboardSelection.cancelArea() }
        .onChange(of: session.locked) { _, locked in
            if locked { keyboardSelection.cancelArea() }
        }
        .onChange(of: ObjectIdentifier(session.current.image)) { _, _ in keyboardSelection.reset() }
        .id(session.id)
    }

    private var editorHeader: some View {
            HStack(spacing: 12) {
                Text(L10n.tr("Edit image")).font(.fx(18, weight: .semibold))
                Text(L10n.tr("Beta")).font(.fx(11, weight: .semibold))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.fxAccentSoft, in: Capsule())
                    .foregroundStyle(Color.fxAccent)
                Text(L10n.tr("History \(session.index + 1) / \(session.versions.count)"))
                    .font(.fxMono(11)).foregroundStyle(Color.fxText2)
                Button { session.moveVersion(-1) } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(!session.canUndo).help(L10n.tr("Previous accepted version"))
                    .accessibilityLabel(L10n.tr("Previous accepted version"))
                Button { session.moveVersion(1) } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(!session.canRedo).help(L10n.tr("Next accepted version"))
                    .accessibilityLabel(L10n.tr("Next accepted version"))
                // Save writes the Gallery record at once; this version is there now.
                if session.current.savedToGallery {
                    HStack(spacing: 6) {
                        FxDot(tone: .ok)
                        Text(L10n.tr("Saved to Gallery"))
                    }
                    .font(.fx(12)).foregroundStyle(Color.fxText2)
                    .accessibilityElement(children: .combine)
                }
                Spacer()
                // In the fixed header, so a slow model check never moves the canvas.
                if vm.imageEditCheckingVisible {
                    Text(L10n.tr("Checking…")).font(.fx(12)).foregroundStyle(Color.fxText2)
                }
                if session.startWaitsForModelCheck || (session.busy && (vm.canCancelImageEdit || session.stopRequested)) {
                    Button(session.stopRequested ? L10n.tr("Stopping…") : L10n.tr("Stop")) { vm.cancelImageEdit() }
                        .disabled(session.stopRequested || !(vm.canCancelImageEdit || session.startWaitsForModelCheck))
                        .accessibilityIdentifier("imageEditor.stop")
                }
                Button(L10n.tr("Close")) { vm.imageEditor = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(session.busy || session.selecting)
            }
    }

    private func editorContent(canvasHeight: CGFloat) -> some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                toolControls
                if let issue = session.modelAvailabilityIssue {
                    HStack(alignment: .top, spacing: 12) {
                        Text(L10n.tr(issue)).font(.fx(12)).foregroundStyle(Color.fxWarning)
                            .fixedSize(horizontal: false, vertical: true)
                        if session.canFindModelFolder {
                            if let modelSetup {
                                VStack(alignment: .leading, spacing: 6) {
                                    FindModelFolderButton(setup: modelSetup, location: .editor)
                                        .buttonStyle(.borderedProminent)
                                    if let part = vm.imageEditMissingModelPart, modelSetup.canDownloadPart(part) {
                                        ModelPartDownloadButton(setup: modelSetup, part: part)
                                    }
                                }
                            } else {
                                Button(L10n.tr("Open Models")) { openModels() }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                selectionControls
                if let hint = selectionHint {
                    Text(hint)
                        .font(.fx(11)).foregroundStyle(Color.fxText2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.disabled(session.locked)
            if let modelSetup {
                ImageSelectionModelOfferView(setup: modelSetup,
                    onReady: { vm.prepareImageObjectSelection() })
            }
            if keyboardSelection.areaStart != nil {
                HStack(spacing: 10) {
                    Text(L10n.tr("Area start set. Move the cursor and activate again to finish the area."))
                        .font(.fx(11)).fixedSize(horizontal: false, vertical: true)
                    Button(L10n.tr("Cancel area start")) { keyboardSelection.cancelArea() }
                }
                .foregroundStyle(Color.fxText2)
                .disabled(session.locked)
            }
            canvas
                .frame(height: canvasHeight)
                .background(Color.fxCanvas, in: RoundedRectangle(cornerRadius: 14))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            if let error = session.error, error != session.modelAvailabilityIssue.map(L10n.tr) {
                Text(error).font(.fx(12)).foregroundStyle(Color.fxDanger)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            if let diagnostics = session.renderDiagnostics {
                renderDiagnostics(diagnostics)
            }
            if let candidate = session.candidate, let result = session.resultMessage {
                // One message per preview; only a real defect or an unchanged area is a warning.
                if let text = resultText(result) {
                    Text(text).font(.fx(12))
                        .foregroundStyle(result.isWarning ? Color.fxWarning : Color.fxText2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 16) {
                    Toggle(L10n.tr("Show selection"), isOn: $showPreviewSelection)
                        .toggleStyle(.checkbox)
                    Spacer(minLength: 0)
                }
                HStack {
                    Toggle(L10n.tr("Before"), isOn: $session.compare).toggleStyle(.switch)
                    // A warning already says what to do; the row adds nothing that repeats it.
                    if !result.isWarning {
                        Text(L10n.tr("Accept to save this version and continue editing."))
                            .font(.fx(12)).foregroundStyle(Color.fxText2)
                    }
                    Spacer()
                    Button(L10n.tr("Adjust selection")) { session.reject() }
                        .help(L10n.tr("Discard this preview and keep the selection for adjustment."))
                    // The label follows the message; what is recorded still follows the verifier,
                    // so an unconfirmed result is saved as unverified exactly as before.
                    Button(result.isWarning ? L10n.tr("Save anyway") : L10n.tr("Save & continue")) {
                        vm.acceptImageEdit(allowUnverified: candidate.instructionFailure)
                    }
                    .buttonStyle(FxPrimaryButtonStyle(height: 34))
                    .disabled(vm.imageEditSaveBlocked)
                    // The editor's own work already shows its phase, and the reason names a render or
                    // the queue only: a Gallery deletion blocks too but is not what it describes.
                    .help((vm.isBusy || vm.queueRunning) && !session.busy
                          ? L10n.tr("Generation data is in use — wait for the current render or image analysis to finish.") : "")
                }.disabled(session.busy)
            } else {
                HStack(spacing: 14) {
                    Picker(L10n.tr("Change"), selection: Binding(
                        get: { session.mode }, set: { session.mode = $0 })) {
                        Text(L10n.tr("Recolor")).tag(ImageEditSession.Mode.recolor)
                        Text(L10n.tr("Material / finish")).tag(ImageEditSession.Mode.modify)
                        Text(L10n.tr("Replace object")).tag(ImageEditSession.Mode.replace)
                        Text(L10n.tr("Add object")).tag(ImageEditSession.Mode.add)
                        Text(L10n.tr("Remove object")).tag(ImageEditSession.Mode.remove)
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                    Spacer(minLength: 0)
                }.disabled(session.locked)
                if session.mode == .recolor {
                    Picker(L10n.tr("Surface"), selection: $session.recolorSubject) {
                        Text(L10n.tr("Surface")).tag(ImageEditRecolorSurface.surface)
                        Text(L10n.tr("Hair")).tag(ImageEditRecolorSurface.hair)
                    }
                    .pickerStyle(.segmented).disabled(session.locked)
                    ColorPicker(L10n.tr("Target color"), selection: Binding(
                        get: { Color(.sRGB, red: session.recolorTarget.red, green: session.recolorTarget.green,
                                     blue: session.recolorTarget.blue, opacity: 1) },
                        set: { color in
                            if let rgb = NSColor(color).usingColorSpace(.sRGB) {
                                session.recolorTarget = ImageEditRecolorTarget(red: rgb.redComponent,
                                    green: rgb.greenComponent, blue: rgb.blueComponent)
                            }
                        }), supportsOpacity: false)
                        .disabled(session.locked)
                }
                modelControls.disabled(session.locked)
                Text(precisionNote)
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let sourceTier = session.sourceTier, sourceTier != session.replacementTier {
                    Text(L10n.tr("This edit will be generated with \(session.replacementTier.shortName); the source was generated with \(sourceTier.shortName)."))
                        .font(.fx(11)).foregroundStyle(Color.fxText2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(alignment: .center, spacing: 12) {
                    TextField(promptPlaceholder, text: $session.prompt, axis: .vertical)
                        // VoiceOver names the field by what to write, not by the English example.
                        .accessibilityLabel(requestHint)
                        .lineLimit(2...3).textFieldStyle(.plain).font(.fx(13))
                        .padding(10).fxInsetField(radius: 10).disabled(session.busy || session.startWaitsForModelCheck)
                    if session.busy {
                        if vm.canCancelImageEdit || session.stopRequested {
                            Button(session.stopRequested ? L10n.tr("Stopping…") : L10n.tr("Stop")) {
                                vm.cancelImageEdit()
                            }
                            .disabled(session.stopRequested || !vm.canCancelImageEdit)
                        }
                    } else {
                        Button(L10n.tr("Preview change")) { vm.generateImageEdit() }
                            .buttonStyle(FxPrimaryButtonStyle(height: 38))
                            .disabled(!canPreview)
                            .opacity(canPreview ? 1 : 0.4)
                    }
                }.disabled(session.selecting)
                Text(requestHint)
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityHidden(true)   // the field above already carries it as its label
                if session.suggestedRecolorTarget != nil {
                    HStack(alignment: .top, spacing: 12) {
                        Button(L10n.tr("Recolor")) { session.useSuggestedRecolor() }
                            .disabled(session.locked)
                        Text(L10n.tr("The selected material is regenerated while the surrounding image is preserved. Protect details you want to keep."))
                            .font(.fx(11)).foregroundStyle(Color.fxText2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                // The request hint already asks to name what to remove.
                if session.mode == .remove && session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let name = session.suggestedRemovalObject {
                    HStack {
                        Text(L10n.tr("Detected locally: \(name). You can change the name before removing it."))
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L10n.tr("Edit name")) { session.prompt = "the " + name }
                            .disabled(session.locked)
                    }
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 12) {
                    Text(L10n.tr("Seed \(session.editSeed)"))
                        .font(.fxMono(10)).foregroundStyle(Color.fxText2)
                        .textSelection(.enabled)
                    Button(L10n.tr("New variant")) { session.newVariant() }
                        .help(L10n.tr("Choose a new seed. Retrying a change keeps the current seed."))
                        .disabled(session.locked)
                    Spacer(minLength: 0)
                    if let point = session.point {
                        Text(L10n.tr("x: \(point.x * 100, specifier: "%.1f")%, y: \(point.y * 100, specifier: "%.1f")%"))
                            .font(.fxMono(10)).foregroundStyle(Color.fxText2)
                    }
                }
                if session.mode == .replace || session.mode == .remove {
                    Toggle(L10n.tr("Retry automatically (up to 3 full renders)"), isOn: $session.automaticRetries)
                        .toggleStyle(.checkbox).disabled(session.locked)
                }
                Text(modeHint)
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Advice, not a finding: one note at a time, in the secondary colour, and none while a
            // preview's own message and advice are on screen.
            if session.candidate == nil {
                Text(session.mode == .remove
                     ? L10n.tr("Removal can fail. Review the preview; retry or adjust the selection.")
                     : L10n.tr("Draft editing: object details and background lines can shift. Review shape, edges and shadows before saving."))
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// A canvas below this Mac's measured cap is the edit's own crop size, nothing the user can or
    /// needs to change, so it belongs with the grey facts rather than in a coloured line.
    private func renderDiagnostics(_ diagnostics: ImageEditSession.RenderDiagnostics) -> some View {
        let cap = diagnostics.measuredMaximumArea
        let facts = renderDiagnosticDescription(diagnostics)
            + (diagnostics.isBelowMeasuredCap ? " · " + L10n.tr("This render canvas is below the measured cap of \(cap) pixels.") : "")
        return Text(facts)
            .font(.fxMono(10)).foregroundStyle(Color.fxText2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
    }

    private func resultText(_ result: ImageEditResultMessage) -> String? {
        switch result {
        case .outsideSelection:
            session.mode == .add
                ? L10n.tr("The new object extends beyond the selection — enlarge the selection, or say in the request what it sits on.")
                : L10n.tr("The new object extends beyond the selection — enlarge the selection and try again")
        case .nothingChanged:
            L10n.tr("Nothing changed in the selected area. Try other wording or another selection.")
        case .unconfirmed:
            L10n.tr("Could not check this result automatically — review it yourself before saving.")
        case .verified:
            nil
        }
    }

    private func renderDiagnosticDescription(_ diagnostics: ImageEditSession.RenderDiagnostics) -> String {
        var parts: [String] = []
        if let width = diagnostics.width, let height = diagnostics.height {
            parts.append(L10n.tr("Rendered edit")
                + ": \(width) × \(height)")
        }
        parts.append(L10n.tr("Edit route: \(renderRouteName(diagnostics.route))"))
        parts.append(L10n.tr("Attempt \(diagnostics.attempt)"))
        return parts.joined(separator: " · ")
    }

    private func renderRouteName(_ route: ImageEditSession.RenderRoute) -> String {
        switch route {
        case .instruction: L10n.tr("Instruction")
        case .maskedFallback: L10n.tr("Masked fallback")
        }
    }

    private var toolControls: some View {
        ViewThatFits(in: .horizontal) {
            toolRow(ImageEditSession.Tool.allCases)
                .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                toolRow(Array(ImageEditSession.Tool.allCases.prefix(3)))
                toolRow(Array(ImageEditSession.Tool.allCases.suffix(2)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toolRow(_ tools: [ImageEditSession.Tool]) -> some View {
        HStack(spacing: 10) {
            ForEach(tools, id: \.self) { tool in
                Button(toolName(tool)) { session.tool = tool }
                    .buttonStyle(FxGhostButtonStyle(height: 28, accentText: session.tool == tool))
                    .fixedSize(horizontal: true, vertical: false)
                    .help(toolHint(tool))
                    .accessibilityAddTraits(session.tool == tool ? .isSelected : [])
                    .disabled((tool == .erase || tool == .protect) && session.mask.isEmpty)
                    .opacity(session.locked || ((tool == .erase || tool == .protect) && session.mask.isEmpty) ? 0.4 : 1)
            }
        }
    }

    private var selectionControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                brushSettings
                Spacer(minLength: 8)
                selectionActions
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                brushSettings
                selectionActions
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var brushSettings: some View {
        HStack(spacing: 10) {
            Text(L10n.tr("Brush size")).font(.fx(11)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: true, vertical: false)
            Slider(value: $session.radius, in: 0.004...0.15).frame(width: 110).tint(.fxAccent)
                .accessibilityLabel(L10n.tr("Brush size"))
                .accessibilityValue(Text(session.radius, format: .percent.precision(.fractionLength(1)).locale(L10n.locale)))
                .disabled(session.tool != .brush && session.tool != .erase)
            if session.mode != .recolor && session.mode != .modify {
            Text(L10n.tr("Soft edge")).font(.fx(11)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: true, vertical: false)
            Slider(value: $softnessDraft, in: 0...32, step: 1) { editing in
                adjustingSoftness = editing
                if !editing { session.edgeSoftness = softnessDraft }
            }
            .frame(width: 85).tint(.fxAccent)
            .accessibilityLabel(L10n.tr("Soft edge"))
            .accessibilityValue(Text(Int(softnessDraft), format: .number.locale(L10n.locale)))
            .onChange(of: softnessDraft) { _, value in
                // Keyboard and accessibility adjustments commit
                // immediately; a mouse drag commits on release.
                if !adjustingSoftness { session.edgeSoftness = value }
            }
            .help(L10n.tr("Blend inside the selection. Pixels outside it stay unchanged."))
            }
        }
    }

    private var selectionActions: some View {
        HStack(spacing: 10) {
            Button(L10n.tr("Expand")) { session.expandSelection() }.disabled(session.mask.isEmpty)
                .help(L10n.tr("Expand the selection by 12 pixels. Check the highlight before previewing."))
            Button(L10n.tr("Undo selection")) { session.undoSelection() }.disabled(session.maskUndo.isEmpty)
            Button(L10n.tr("Clear")) { session.clearSelection() }
                .disabled(session.mask.isEmpty && session.protection.isEmpty
                    && session.automaticProtection.isEmpty && session.manualExclusion.isEmpty)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var modelControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                modelSelection
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                modelSelection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var modelSelection: some View {
        HStack(spacing: 12) {
            // A choice here is the user's: later model checks never move it.
            Picker(L10n.tr("Edit model"), selection: Binding(
                get: { session.replacementTier }, set: { session.chooseTier($0) })) {
                Text(ModelTier.klein4B.shortName).tag(ModelTier.klein4B)
                Text(L10n.tr("\(ModelTier.klein9B.shortName) · 8-bit")).tag(ModelTier.klein9B)
                    .disabled(!session.canUse9BEdits)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 230, alignment: .leading)
            Picker(L10n.tr("Steps"), selection: $session.editSteps) {
                ForEach(session.stepChoices, id: \.self) { steps in
                    Text(steps, format: .number.locale(L10n.locale)).tag(steps)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            if let sourceTier = session.sourceTier {
                Text(L10n.tr("Source: \(sourceTier.shortName)"))
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    /// The editor's quality is fixed per model (Compact for 9B, Better for 4B), not a user choice.
    private var precisionNote: String {
        session.replacementQuality == .compact
            ? L10n.tr("Precision: 8-bit image model and 4-bit text encoder. Edit image always uses this for Klein 9B.")
            : L10n.tr("Precision: full 16-bit image model and 4-bit text encoder. Edit image always uses this for Klein 4B.")
    }

    /// The field's placeholder is the English example itself, the same in every interface language:
    /// it is what the user should type. The line under the field says it in the user's language.
    private var promptPlaceholder: String {
        switch session.mode {
        case .modify: "matte black leather"
        case .replace: "replace the two gold chains with one thin blue chain"
        // Add sends only a coarse location with the text: naming the surface places the object.
        case .add: "add a small silver brooch on the sweater"
        // A bare object name gets the location clause; a request starting "remove " is sent as is.
        case .remove: "the necklace"
        // The text names the surface and the colour comes from the picker; with the Hair preset
        // the surface is already named, so no example could fit.
        case .recolor: session.recolorSubject == .surface ? "the car body" : ""
        }
    }

    /// How to write the request: the model follows English requests that name the things far
    /// better. The example is the field's placeholder.
    private var requestHint: String {
        switch session.mode {
        case .replace: L10n.tr("Write in English: what to replace and with what.")
        case .add: L10n.tr("Write in English: what to add and on what.")
        case .remove: L10n.tr("Write in English: what to remove. Optional, but it helps.")
        case .modify: L10n.tr("Write in English: the new material or finish.")
        case .recolor: L10n.tr("Write in English: what to recolor.")
        }
    }

    private var modeHint: String {
        switch session.mode {
        case .recolor, .modify:
            L10n.tr("The selected material is regenerated while the surrounding image is preserved. Protect details you want to keep.")
        case .replace:
            L10n.tr("Select space for the entire replacement object, its edges and shadow. Only the highlighted area can change.")
        case .add:
            L10n.tr("Select space for the entire new object and its shadow. Protect · click keeps an existing foreground object unchanged.")
        case .remove:
            L10n.tr("Include the object, its shadow and reflections in the selection. Check that lines and textures continue naturally in the preview.")
        }
    }

    private func toolName(_ tool: ImageEditSession.Tool) -> String {
        switch tool {
        case .object: L10n.tr("Object · click")
        case .brush: L10n.tr("Brush")
        case .erase: L10n.tr("Subtract selection")
        case .rectangle: L10n.tr("Area")
        case .protect: L10n.tr("Protect · click")
        }
    }

    /// While a preview is shown its one line of advice sits next to the buttons instead.
    private var selectionHint: String? {
        guard session.candidate == nil else { return nil }
        if session.mode == .remove {
            return (session.tool == .object ? toolHint(.object) + " " : "")
                + L10n.tr("Removal includes a surrounding margin to clear the outline. Check the highlighted area and protect anything to keep.")
        }
        return toolHint(session.tool)
    }

    private func toolHint(_ tool: ImageEditSession.Tool) -> String {
        switch tool {
        case .object: L10n.tr("Click a part or surface. Click the same spot again to switch between part and whole object; Shift-click starts with the whole object. Other detected objects are protected. Use Brush or Area to correct the selection.")
        case .brush: L10n.tr("Paint over the area to change. A single click only marks a small area.")
        case .erase: L10n.tr("Drag over the highlight to subtract from the selection. To erase an object, select it and choose Remove object.")
        case .rectangle: L10n.tr("Drag around the object, including its edges and shadow. You can add several areas before previewing.")
        case .protect: L10n.tr("Click a foreground object to protect it, including from later brush strokes or expansion. Undo or Clear removes protection.")
        }
    }

    private var canvas: some View {
        let base = session.current.image
        return ZoomableImageViewport(imageSize: CGSize(width: base.width, height: base.height), handTool: $handTool,
                                     canvasFocused: canvasFocused, onCanvasFocus: { canvasFocused = true },
                                     onSpacePanning: { active in
                                         spacePanning = active
                                         if active { stroke = []; keyboardSelection.cancelArea() }
                                     }) { size in
            accessibleCanvas(keyboardCanvas(pointerCanvas(base: base, size: size)))
        }
        .overlay { canvasPhase }
    }

    private func canvasImage(base: CGImage, size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(decorative: session.compare ? base : session.candidate?.image ?? base, scale: 1)
                .resizable().interpolation(.high)
            if session.candidate == nil, !session.busy { selectionOverlay(size: size) }
            if session.candidate != nil, showPreviewSelection, let mask = session.maskImage {
                selectionImage(mask, size: size)
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func selectionOverlay(size: CGSize) -> some View {
        if let mask = session.maskImage {
            selectionImage(mask, size: size)
        }
        if !stroke.isEmpty { pendingStroke(size: size).allowsHitTesting(false) }
        if let hover, !handTool, !spacePanning, session.tool == .brush || session.tool == .erase {
            brushCursor(at: hover, size: size)
        }
        if keyboardSelection.visible {
            keyboardCursor(size: size).allowsHitTesting(false).accessibilityHidden(true)
        }
        if let point = session.point { selectedPoint(at: point, size: size) }
    }

    /// displayImage already carries white RGB and the exact selection alpha.
    /// Draw that raster with the source image's explicit geometry, avoiding an
    /// independently laid-out offscreen mask when the canvas exceeds the window.
    private func selectionImage(_ mask: CGImage, size: CGSize) -> some View {
        Image(decorative: mask, scale: 1).resizable().interpolation(.high)
            .frame(width: size.width, height: size.height)
            .colorMultiply(.fxAccent).opacity(0.45)
            .allowsHitTesting(false)
    }

    private func brushCursor(at point: CGPoint, size: CGSize) -> some View {
        let diameter = session.radius * min(size.width, size.height) * 2
        return Circle().stroke(.black.opacity(0.7), lineWidth: 3)
            .overlay(Circle().stroke(.white, lineWidth: 1))
            .frame(width: diameter, height: diameter)
            .position(point).allowsHitTesting(false)
    }

    private func selectedPoint(at point: CGPoint, size: CGSize) -> some View {
        Text("\(session.index + 1)")
            .font(.fx(11, weight: .bold)).foregroundStyle(.white)
            .frame(width: 23, height: 23).background(Color.blue, in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 1))
            .position(x: point.x * size.width, y: point.y * size.height)
            .allowsHitTesting(false)
    }

    private func pointerCanvas(base: CGImage, size: CGSize) -> some View {
        canvasImage(base: base, size: size)
            .onContinuousHover { phase in
                switch phase {
                case .active(let location): hover = location
                case .ended: hover = nil
                }
            }
            .gesture(selectionGesture(size: size))
    }

    private func selectionGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !session.locked, !handTool, !spacePanning else { return }
                if stroke.isEmpty {
                    selectionShift = NSEvent.modifierFlags.contains(.shift)
                }
                keyboardSelection.pointerBegan()
                guard let p = ImageViewportTransform.normalizedImagePoint(value.location, displayedSize: size) else { return }
                if stroke.last != p { stroke.append(p) }
            }
            .onEnded { _ in
                defer { stroke = [] }
                guard !session.locked, !handTool, !spacePanning, !stroke.isEmpty else { return }
                if session.tool == .object || session.tool == .protect {
                    vm.selectEditObject(at: stroke[0], shift: selectionShift)
                } else { session.stroke(stroke) }
            }
    }

    private func keyboardCanvas<Content: View>(_ content: Content) -> some View {
        content
            .focusable(!session.locked)
            .focused($canvasFocused)
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
                handleCanvasArrow(press)
            }
            .onKeyPress(keys: [.return]) { press in
                guard !session.locked,
                      press.modifiers.intersection([.control, .option, .command]).isEmpty else { return .ignored }
                activateKeyboardSelection(shift: press.modifiers.contains(.shift))
                return .handled
            }
    }

    private func handleCanvasArrow(_ press: KeyPress) -> KeyPress.Result {
        // VoiceOver owns Control/Option commands. Arrow events may also carry
        // system modifier flags; only user shortcut modifiers suppress motion.
        guard !session.locked, press.modifiers.intersection([.control, .option, .command]).isEmpty else { return .ignored }
        let step: CGFloat = press.modifiers.contains(.shift) ? 0.002 : 0.02
        switch press.key {
        case .leftArrow: keyboardSelection.move(x: -step, y: 0)
        case .rightArrow: keyboardSelection.move(x: step, y: 0)
        case .upArrow: keyboardSelection.move(x: 0, y: -step)
        case .downArrow: keyboardSelection.move(x: 0, y: step)
        default: return .ignored
        }
        return .handled
    }

    private func accessibleCanvas<Content: View>(_ content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.tr("Image selection canvas"))
            .accessibilityValue(selectionCursorValue)
            .accessibilityHint(selectionCursorHint)
            .accessibilityAction { activateKeyboardSelection() }
            .accessibilityAction(named: Text(L10n.tr("Move selection cursor left"))) { moveKeyboardSelection(x: -0.02, y: 0) }
            .accessibilityAction(named: Text(L10n.tr("Move selection cursor right"))) { moveKeyboardSelection(x: 0.02, y: 0) }
            .accessibilityAction(named: Text(L10n.tr("Move selection cursor up"))) { moveKeyboardSelection(x: 0, y: -0.02) }
            .accessibilityAction(named: Text(L10n.tr("Move selection cursor down"))) { moveKeyboardSelection(x: 0, y: 0.02) }
            .accessibilityAction(named: Text(L10n.tr("Apply selection tool"))) { activateKeyboardSelection() }
            .accessibilityAction(named: Text(L10n.tr("Cancel area start"))) {
                guard !session.locked else { return }
                keyboardSelection.cancelArea()
            }
            .disabled(session.locked)
    }

    private var selectionCursorHint: String {
        L10n.tr("Use Brush or Area to select the change; Object proposes a selection from a click.")
            + (session.tool == .object ? " " + toolHint(.object) : "")
            + " " + L10n.tr("Use arrow keys to move the selection cursor; hold Shift for smaller steps. Press Return to apply the current tool. Area uses two corners; Brush and Subtract selection apply one mark.")
    }

    @ViewBuilder private var canvasPhase: some View {
        if session.busy {
            RenderWaitingView(phase: session.phase, progress: session.progress)
                .background(Color.fxCanvas.opacity(0.96)).allowsHitTesting(false)
        } else if session.selecting {
            ProgressView(L10n.tr("Finding the object…"))
                .padding(20).background(Color.fxPanel, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var selectionCursorValue: String {
        let point = keyboardSelection.point
        var parts = [toolName(session.tool),
                     L10n.tr("x: \(point.x * 100, specifier: "%.1f")%, y: \(point.y * 100, specifier: "%.1f")%")]
        if keyboardSelection.areaStart != nil {
            parts.append(L10n.tr("Area start set. Move the cursor and activate again to finish the area."))
        }
        return parts.joined(separator: ". ")
    }

    private func moveKeyboardSelection(x: CGFloat, y: CGFloat) {
        guard !session.locked else { return }
        keyboardSelection.move(x: x, y: y)
    }

    private func activateKeyboardSelection(shift: Bool = false) {
        guard !session.locked, !spacePanning,
              !((session.tool == .erase || session.tool == .protect) && session.mask.isEmpty),
              let points = keyboardSelection.activate(isArea: session.tool == .rectangle) else { return }
        if session.tool == .object || session.tool == .protect {
            vm.selectEditObject(at: points[0], shift: shift)
        } else {
            // Area follows the same two-corner path as a drag. Brush/Subtract
            // makes a single mark; freehand drawing remains a pointer gesture.
            session.stroke(points)
        }
    }

    private func keyboardCursor(size: CGSize) -> some View {
        ZStack {
            Circle().stroke(.black, lineWidth: 4)
            Circle().stroke(.white, lineWidth: 2)
            Rectangle().fill(.white).frame(width: 18, height: 2)
            Rectangle().fill(.white).frame(width: 2, height: 18)
        }
        .frame(width: 24, height: 24)
        .position(x: keyboardSelection.point.x * size.width, y: keyboardSelection.point.y * size.height)
    }

    private func pendingStroke(size: CGSize) -> some View {
        Path { path in
            guard let first = stroke.first else { return }
            let start = CGPoint(x: first.x * size.width, y: first.y * size.height)
            if session.tool == .rectangle, let last = stroke.last {
                let end = CGPoint(x: last.x * size.width, y: last.y * size.height)
                path.addRect(CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                                    width: abs(start.x - end.x), height: abs(start.y - end.y)))
            } else {
                path.move(to: start)
                if stroke.count == 1 { path.addLine(to: CGPoint(x: start.x + 0.01, y: start.y)) }
                for p in stroke.dropFirst() { path.addLine(to: CGPoint(x: p.x * size.width, y: p.y * size.height)) }
            }
        }
        .stroke(session.tool == .erase ? Color.white.opacity(0.6) : Color.fxAccent.opacity(0.7),
                style: StrokeStyle(lineWidth: session.tool == .rectangle ? 2 : session.radius * min(size.width, size.height) * 2,
                                   lineCap: .round, lineJoin: .round))
    }
}

// MARK: - Keyboard selection state

/// Cursor movement has no side effects on ImageEditSession or render receipts.
/// Only activate returns a point/rectangle for the existing selection paths.
struct ImageEditorKeyboardSelection {
    private(set) var point = CGPoint(x: 0.5, y: 0.5)
    private(set) var areaStart: CGPoint?
    private(set) var visible = false

    mutating func move(x: CGFloat, y: CGFloat) {
        guard x.isFinite, y.isFinite else { return }
        point = CGPoint(x: min(1, max(0, point.x + x)), y: min(1, max(0, point.y + y)))
        visible = true
    }

    mutating func activate(isArea: Bool) -> [CGPoint]? {
        visible = true
        guard isArea else { areaStart = nil; return [point] }
        if let start = areaStart {
            areaStart = nil
            return [start, point]
        }
        areaStart = point
        return nil
    }

    mutating func cancelArea() { areaStart = nil }
    mutating func pointerBegan() { areaStart = nil; visible = false }
    mutating func reset() { self = Self() }
}
