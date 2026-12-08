import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Editor sheet for a user's own Library card. Builds a full `SceneRecipe` — title, studio,
/// subject, chip set (over the same catalog as Generate, honoring single/multi + conflicts),
/// optional pinned tier/steps/aspect — with a live prompt preview. `onSave` receives the finished
/// recipe (its id is preserved from the draft, so editing updates in place).
struct CardEditorView: View {
    let draft: SceneRecipe
    let onSave: (SceneRecipe) -> Void
    let onCancel: () -> Void
    let describeFrom: URL?
    let onDescribe: (@MainActor (URL) async throws -> String)?
    let describeAutomatically: Bool

    @State private var title: String
    @State private var studio: String
    @State private var subject: String
    @State private var characterSheet: CharacterSheetSettings?
    @State private var note: String
    @State private var chips: Set<String>
    @State private var tier: ModelTier?
    @State private var pinSteps: Bool
    @State private var steps: Int
    @State private var aspect: AspectChoice
    @State private var previewImage: NSImage?
    private struct Preview: Identifiable {
        let id = UUID()
        let image: CGImage
    }
    @State private var expandedPreview: Preview?
    @State private var previewLoading = false
    @State private var previewRequestID = UUID()
    @State private var saving = false
    // Preview edits are staged and only committed to disk on Save — so Cancel is a true no-op and an
    // aborted edit never destroys the card's existing preview.
    @State private var pendingPreviewURL: URL?
    @State private var pendingRemove = false
    @State private var studios = CustomStudioStore.shared   // observe so a new section appears
    @State private var showingNewSection = false
    @State private var newSectionName = ""
    // Sections created via the inline "New section" field this session — Cancel must undo them
    // (the store persists immediately so the picker can select them, but the sheet promises
    // staged edits: an aborted edit must not leave a stray empty section behind).
    @State private var createdSectionIDs: [String] = []
    // "Use last render" availability, resolved once per sheet: `latestGalleryImageURL()` reads and
    // parses the whole gallery JSON, too costly for every body pass (every keystroke in any field).
    @State private var latestRenderURL: URL? = nil
    @State private var storageError: L10n.Message?
    @State private var describing = false
    @State private var describeError: L10n.Message?
    @State private var describeTask: Task<Void, Never>?

    init(draft: SceneRecipe, previewFrom: URL? = nil, describeFrom: URL? = nil,
         onDescribe: (@MainActor (URL) async throws -> String)? = nil, describeAutomatically: Bool = false,
         onSave: @escaping (SceneRecipe) -> Void, onCancel: @escaping () -> Void) {
        self.draft = draft
        self.onSave = onSave
        self.onCancel = onCancel
        self.describeFrom = describeFrom ?? previewFrom
        self.onDescribe = onDescribe
        self.describeAutomatically = describeAutomatically
        _title   = State(initialValue: draft.title)
        _studio  = State(initialValue: draft.studio)
        _subject = State(initialValue: draft.subjectExample)
        _characterSheet = State(initialValue: draft.characterSheet)
        _note    = State(initialValue: draft.note)
        _chips   = State(initialValue: Set(draft.chipIDs))
        _tier    = State(initialValue: draft.tier)
        _pinSteps = State(initialValue: draft.steps != nil)
        _steps   = State(initialValue: draft.steps ?? 18)
        _aspect  = State(initialValue: AspectChoice(draft.aspectW, draft.aspectH))
        _previewImage = State(initialValue: nil)
        _pendingPreviewURL = State(initialValue: previewFrom)
    }

    private var isNew: Bool { !CustomRecipeStore.shared.items.contains { $0.id == draft.id } }
    private var canSave: Bool {
        !saving && !describing && !previewLoading && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (draft.regionComposition == nil || (try? draft.regionComposition?.effectivePrompts(globalPrompt: subject)) != nil)
    }
    private var previewPrompt: String {
        if let composition = draft.regionComposition {
            return (try? composition.effectiveGlobalPrompt(globalPrompt: subject)) ?? subject
        }
        let suffix = PresetCatalog.suffix(for: chips, ignoringHidden: true)
        let s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let composed = s.isEmpty ? suffix : (suffix.isEmpty ? s : "\(s), \(suffix)")
        return characterSheet.map { CharacterSheetPrompt.build(subject: composed, settings: $0) } ?? composed
    }
    /// Keep a saved custom ratio selectable without rounding or replacing its pin.
    private var aspectChoices: [AspectChoice] {
        AspectChoice.all.contains(aspect) ? AspectChoice.all : AspectChoice.all + [aspect]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isNew ? L10n.tr("New card") : L10n.tr("Edit card")).font(.fx(15, weight: .bold)).foregroundStyle(Color.fxText)
                Spacer()
                Button { cancel() } label: { Image(systemName: "xmark").fxDialogIcon() }.buttonStyle(.plain)
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
            .background(Color.fxInset)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field(L10n.tr("Title")) {
                        TextField(L10n.tr("e.g. Rainy neon alley"), text: $title).textFieldStyle(.plain).fxInputBox()
                    }
                    field(L10n.tr("Section")) { sectionPicker }
                    field(L10n.tr("Subject")) {
                        TextEditor(text: $subject)
                            .font(.fx(12)).foregroundStyle(Color.fxText)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 60, maxHeight: 90).fxInputBox()
                            .disabled(describing)
                    }
                    if onDescribe != nil, describeFrom != nil {
                        HStack(spacing: 8) {
                            Button { describe() } label: {
                                Label(L10n.tr("Describe with AI"), systemImage: "sparkles")
                            }
                            .buttonStyle(FxGhostButtonStyle(height: 28))
                            .disabled(describing)
                            if describing { ProgressView().controlSize(.small) }
                            Text(L10n.tr("Writes an editable description on this Mac."))
                                .font(.fx(10)).foregroundStyle(Color.fxText3)
                        }
                        if let describeError {
                            Text(L10n.tr(describeError)).font(.fx(11)).foregroundStyle(Color.fxDanger)
                        }
                    }
                    if draft.managedReferenceIDs?.isEmpty == false {
                        Label(L10n.tr("References are kept privately with this card."), systemImage: "photo.on.rectangle.angled")
                            .font(.fx(10.5)).foregroundStyle(Color.fxAccent)
                    }
                    if let composition = draft.regionComposition {
                        field(L10n.tr("Region")) {
                            Text("\(composition.regions.count)").font(.fx(12))
                            ForEach(composition.regions) { region in
                                Text(region.prompt).font(.fx(11)).foregroundStyle(Color.fxText2)
                            }
                        }
                    } else {
                        characterSheetField
                    }
                    field(L10n.tr("Note (optional)")) {
                        TextField(L10n.tr("A short honesty/usage note shown on the card"), text: $note)
                            .textFieldStyle(.plain).fxInputBox()
                    }
                    previewField
                    if draft.regionComposition == nil { chipPicker }
                    pinnedSettings.disabled(draft.regionComposition != nil)
                    field(L10n.tr("Prompt preview")) {
                        Text(previewPrompt.isEmpty ? L10n.tr("Type a subject and pick chips…") : previewPrompt)
                            .font(.fx(11.5)).foregroundStyle(previewPrompt.isEmpty ? Color.fxText3 : Color.fxText2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fxInputBox()
                    }
                }
                .padding(18)
            }

            if let storageError {
                Text(L10n.tr(storageError)).font(.fx(11)).foregroundStyle(Color.fxDanger)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18)
            }
            HStack {
                Spacer()
                Button { cancel() } label: { Text(L10n.tr("Cancel")) }.buttonStyle(FxGhostButtonStyle(height: 30))
                Button { commitAndSave() } label: { Text(isNew ? L10n.tr("Create card") : L10n.tr("Save")) }
                    .buttonStyle(FxPrimaryButtonStyle(height: 30, fullWidth: false))
                    .disabled(!canSave)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Color.fxInset)
        }
        .frame(width: 560, height: FxSheetSize.height(660))
        .fxPageBackground()
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .task(id: previewRequestID) { await loadPreview() }
        .task { if describeAutomatically { describe() } }
        .onDisappear { describeTask?.cancel() }
        .task { latestRenderURL = CustomRecipeStore.latestGalleryImageURL() }   // once per sheet, not per keystroke
        .imageWorkspaceWindow(item: $expandedPreview, title: L10n.tr("Preview reference"),
                              autosaveName: "cardPreview.windowFrame") { preview in
            VStack(spacing: 12) {
                ZoomableImageViewport(imageSize: CGSize(width: preview.image.width, height: preview.image.height)) { size in
                    Image(decorative: preview.image, scale: 1).resizable().interpolation(.high)
                        .frame(width: size.width, height: size.height)
                }
                HStack {
                    Text(title).lineLimit(1)
                    Spacer()
                    Button(L10n.tr("Close")) { expandedPreview = nil }.keyboardShortcut(.cancelAction)
                }
            }.padding(16).background(Color.fxBg).foregroundStyle(Color.fxText)
        }
        .onChange(of: previewRequestID) { _, _ in expandedPreview = nil }
    }

    private var characterSheetField: some View {
        field(L10n.tr("Character sheet")) {
            Picker(L10n.tr("Layout"), selection: Binding(
                get: { characterSheet?.layout },
                set: { characterSheet = $0.map { CharacterSheetSettings(layout: $0) } }
            )) {
                Text(L10n.tr("Off")).tag(CharacterSheetLayout?.none)
                ForEach(CharacterSheetLayout.allCases) { layout in
                    Text(layout.localizedTitle).tag(CharacterSheetLayout?.some(layout))
                }
            }
            .labelsHidden().pickerStyle(.menu).tint(Color.fxAccent)
            .accessibilityIdentifier("cardEditor.characterSheet")
            if characterSheet != nil {
                Text(L10n.tr("Describe one character in Subject. The prompt preview includes the selected layout."))
                    .font(.fx(10.5)).foregroundStyle(Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.tr("Layouts guide composition. Panel counts, angles and character identity can vary in the result."))
                    .font(.fx(10)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Section (built-in + custom studios + "New section")
    @ViewBuilder private var sectionPicker: some View {
        if showingNewSection {
            HStack(spacing: 8) {
                TextField(L10n.tr("New section name"), text: $newSectionName).textFieldStyle(.plain).fxInputBox()
                Button {
                    let t = newSectionName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty {
                        guard let id = studios.add(title: t) else { storageError = studios.lastErrorMessage; return }
                        studio = id
                        createdSectionIDs.append(studio)   // remembered so Cancel can undo it
                    }
                    newSectionName = ""; showingNewSection = false
                } label: { Text(L10n.tr("Add")) }
                .buttonStyle(FxGhostButtonStyle(height: 30))
                .disabled(newSectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button { showingNewSection = false; newSectionName = "" } label: {
                    Image(systemName: "xmark").font(.system(size: 11)).foregroundStyle(Color.fxText3)
                }.buttonStyle(.plain)
            }
        } else {
            HStack(spacing: 8) {
                Picker("", selection: $studio) {
                    ForEach(PromptPresetLibrary.studios) { s in Text(s.displayTitle).tag(s.id) }
                    ForEach(studios.items) { s in Text(s.title).tag(s.id) }
                }
                .labelsHidden().pickerStyle(.menu).tint(Color.fxAccent)
                Button { showingNewSection = true } label: {
                    HStack(spacing: 4) { Image(systemName: "plus").font(.system(size: 10)); Text(L10n.tr("New section")) }
                }.buttonStyle(FxGhostButtonStyle(height: 30))
            }
        }
    }

    // MARK: Preview image
    private var previewField: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(L10n.tr("Preview image (optional)"))
            HStack(spacing: 12) {
                // Match the card cover, including every panel of a character sheet.
                Button {
                    if let image = previewImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        expandedPreview = Preview(image: image)
                    }
                } label: {
                    Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .frame(width: 64, height: 64)
                    .overlay {
                        if let previewImage {
                            Image(nsImage: previewImage).resizable().aspectRatio(contentMode: characterSheet == nil ? .fill : .fit)
                        } else {
                            Color.fxText3.opacity(0.10).overlay {
                                Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(Color.fxText3.opacity(0.5))
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if previewImage != nil {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                .padding(4).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                                .padding(3)
                        }
                    }
                }
                .buttonStyle(.plain).disabled(previewImage == nil)
                .accessibilityLabel(L10n.tr("Preview reference"))
                .accessibilityIdentifier("cardEditor.preview")
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Button { useLastRender() } label: { Text(L10n.tr("Use last render")) }
                            .buttonStyle(FxGhostButtonStyle(height: 26))
                            .disabled(latestRenderURL == nil)   // resolved once in .task, not re-parsed per body pass
                            .help(L10n.tr("Use your most recent Gallery render as this card's picture."))
                        Button { chooseImage() } label: { Text(L10n.tr("Choose file…")) }
                            .buttonStyle(FxGhostButtonStyle(height: 26))
                            .help(L10n.tr("Pick any image file."))
                    }
                    if previewImage != nil {
                        Button { removePreview() } label: {
                            Text(L10n.tr("Remove")).font(.fx(11)).foregroundStyle(Color.fxDanger)
                        }.buttonStyle(.plain)
                    }
                    Text(L10n.tr("The picture is applied when you press Save (shrunk to a small ~320px thumbnail). On Generate, “Save as card” grabs the render on screen automatically."))
                        .font(.fx(9.5)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = L10n.tr("Use as preview")
        if panel.runModal() == .OK, let url = panel.url {
            pendingPreviewURL = url          // stage — written to disk only on Save
            pendingRemove = false
            previewImage = nil
            previewRequestID = UUID()
        }
    }

    /// Stage the most recent gallery render as the preview — reliable, no file dialog.
    private func useLastRender() {
        guard let url = latestRenderURL else { return }
        pendingPreviewURL = url
        pendingRemove = false
        previewImage = nil
        previewRequestID = UUID()
    }

    private func removePreview() {
        pendingPreviewURL = nil
        pendingRemove = true                 // stage — deleted from disk only on Save
        previewImage = nil
        previewRequestID = UUID()
    }

    private var previewSourceURL: URL? {
        pendingRemove ? nil : (pendingPreviewURL ?? AppPaths.customRecipePreview(for: draft.id))
    }

    private func loadPreview() async {
        guard let source = previewSourceURL else { previewImage = nil; previewLoading = false; storageError = nil; return }
        let requestID = previewRequestID
        previewLoading = true
        defer { if previewRequestID == requestID { previewLoading = false } }
        do {
            let data = try await CustomRecipeStore.previewData(from: source)
            guard !Task.isCancelled, previewRequestID == requestID else { return }
            previewImage = NSImage(data: data)
            storageError = nil
        } catch {
            guard !Task.isCancelled, previewRequestID == requestID else { return }
            previewImage = nil
            if pendingPreviewURL != nil { storageError = L10n.errorMessage(error) }
        }
    }

    /// Commit any staged preview change to disk, then hand the recipe back.
    private func commitAndSave() {
        guard canSave else { return }
        saving = true
        let recipe = build(), preview = pendingPreviewURL, remove = pendingRemove
        let save = CustomRecipeStore.shared.save(recipe, previewFrom: preview, removePreview: remove)
        Task { @MainActor in
            defer { saving = false }
            guard await save.value else {
                storageError = CustomRecipeStore.shared.lastErrorMessage
                return
            }
            storageError = nil
            onSave(recipe)
        }
    }

    // MARK: Chip picker
    private var chipPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            fieldLabel(L10n.tr("Chips"))
            ForEach(PromptPresetGroup.allCases) { group in
                ForEach(group.categories) { category in
                    let presets = PresetCatalog.presets(for: category)
                    if !presets.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(category.title.uppercased())
                                .font(.fx(9, weight: .semibold)).tracking(0.5).foregroundStyle(Color.fxText3)
                            FxFlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(presets) { p in chipToggle(p, category) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func chipToggle(_ p: PromptPreset, _ category: PromptPresetCategory) -> some View {
        let on = chips.contains(p.id)
        return Button { toggle(p.id, category) } label: {
            Text(p.displayLabel)
                .font(.fx(11, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Color.fxText : Color.fxText2)
                .fxChip(accent: on, padV: 4, padH: 9)
        }
        .buttonStyle(.plain)
        .help(p.phrase)
    }

    private func toggle(_ id: String, _ category: PromptPresetCategory) {
        if chips.contains(id) { chips.remove(id); return }
        if !category.allowsMultiple {
            // Subtract over the UNfiltered pool: a preserved-but-hidden sibling must be replaced
            // too, or a single-select category ends up carrying two chips at once.
            chips.subtract(fullPool(for: category).map(\.id))   // single-select: replace sibling
        }
        if let conf = PromptPresets.conflicts[id] { chips.subtract(conf) }   // drop physical contradictions
        chips.insert(id)
    }

    // MARK: Pinned settings
    /// "pins seed N · quality X" — seed/quality ride through from the draft ("Save as card"
    /// captures them off the Generate form) with no editor controls, so surface WHAT is pinned;
    /// an invisible pin the user can't see or clear would be worse than none.
    private var pinnedInvisibles: String? {
        var parts: [String] = []
        if let s = draft.seed { parts.append(L10n.tr("seed \(s)")) }
        if let q = draft.quality { parts.append(L10n.tr("quality \(q.label)")) }
        return parts.isEmpty ? nil : L10n.tr("Also pins ") + parts.joined(separator: " · ") + L10n.tr(" (captured from the render this card was saved from).")
    }

    private var pinnedSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            fieldLabel(L10n.tr("Reproduce exactly (optional)"))
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("Model")).font(.fx(9, weight: .semibold)).foregroundStyle(Color.fxText3)
                    Picker("", selection: $tier) {
                        Text(L10n.tr("Auto")).tag(ModelTier?.none)
                        Text("Klein 4B").tag(ModelTier?.some(.klein4B))
                        Text("Klein 9B").tag(ModelTier?.some(.klein9B))
                    }.labelsHidden().pickerStyle(.menu).tint(Color.fxAccent).frame(width: 120)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("Aspect")).font(.fx(9, weight: .semibold)).foregroundStyle(Color.fxText3)
                    Picker("", selection: $aspect) {
                        ForEach(aspectChoices, id: \.self) { a in Text(a.label).tag(a) }
                    }.labelsHidden().pickerStyle(.menu).tint(Color.fxAccent).frame(width: 110)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $pinSteps) {
                        Text((pinSteps
                            ? L10n.tr("Steps \(steps)")
                            : L10n.tr("Steps auto"))).font(.fx(10)).foregroundStyle(Color.fxText2)
                    }.toggleStyle(.switch).tint(Color.fxAccent)
                    if pinSteps {
                        Stepper("", value: $steps, in: 1...50).labelsHidden()
                    }
                }
                Spacer()
            }
            .fxInputBox()
            if let pinned = pinnedInvisibles {
                Text(pinned).font(.fx(9.5)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Cancel — for a brand-new card, drop any preview jpg we wrote so it doesn't orphan on disk.
    /// Sections created via the inline "New section" field are undone too (only while still
    /// empty — cards can't be filed into them from this sheet, but never delete user content).
    private func cancel() {
        guard !saving else { return }
        describeTask?.cancel()
        do { if isNew { try CustomRecipeStore.removePreview(for: draft.id) } }
        catch { storageError = L10n.errorMessage(error); return }
        for id in createdSectionIDs where CustomRecipeStore.shared.recipes(in: id).isEmpty {
            guard studios.remove(id) else { storageError = studios.lastErrorMessage; return }
        }
        onCancel()
    }

    /// The UNfiltered chip pool for one category — built-ins INCLUDING globally-hidden ones,
    /// plus the user's custom chips. `build()` must resolve the card's existing chips against
    /// this pool: a card may legitimately carry a chip its author later hid in Generate
    /// (loadScene/enqueueScene deliberately apply it via `suffix(ignoringHidden:)`), and
    /// resolving against the hidden-filtered `PresetCatalog.presets` would silently strip such
    /// chips from the card on every edit. The PICKER keeps using the filtered pool — hidden
    /// chips stay unofferable for NEW picks; only preservation ignores hiding.
    private func fullPool(for category: PromptPresetCategory) -> [PromptPreset] {
        PromptPresets.presets(for: category) + CustomPresetStore.shared.chips(for: category)
    }

    private func build() -> SceneRecipe {
        if let composition = draft.regionComposition {
            return SceneRecipe(id: draft.id, studio: studio,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines), subjectExample: subject,
                chipIDs: [], note: note.trimmingCharacters(in: .whitespacesAndNewlines), badge: .green, featured: false,
                tier: draft.tier, steps: draft.steps, quality: draft.quality,
                aspectW: draft.aspectW, aspectH: draft.aspectH, seed: draft.seed,
                characterSheet: nil, regionComposition: composition,
                managedReferenceIDs: draft.managedReferenceIDs, archivedGeneration: draft.archivedGeneration)
        }
        return SceneRecipe(
            id: draft.id, studio: studio,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            subjectExample: subject.trimmingCharacters(in: .whitespacesAndNewlines),
            // keep chips in a stable, catalog-defined order (matches how prompts assemble);
            // fullPool (not the hidden-filtered catalog) so preserved hidden chips survive a re-save
            chipIDs: PromptPresetCategory.appendOrder.flatMap { cat in
                fullPool(for: cat).map(\.id).filter { chips.contains($0) }
            },
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            badge: .green, featured: false,
            // seed/quality have no editor controls, but "Save as card" captures them off the
            // Generate form precisely so loading the card reproduces what was on screen —
            // hard-coding nil here would silently un-pin both on every save/edit.
            tier: tier, steps: pinSteps ? steps : nil, quality: draft.quality,
            aspectW: aspect.w, aspectH: aspect.h, seed: draft.seed,
            characterSheet: characterSheet,
            managedReferenceIDs: draft.managedReferenceIDs, archivedGeneration: draft.archivedGeneration)
    }

    private func describe() {
        guard !describing, let describeFrom, let onDescribe else { return }
        describing = true
        describeError = nil
        describeTask = Task { @MainActor in
            defer { describing = false; describeTask = nil }
            do {
                let text = try await onDescribe(describeFrom)
                try Task.checkCancellation()
                subject = text
            } catch is CancellationError {
                // Closing the editor discards the description along with its other staged edits.
            } catch {
                describeError = L10n.errorMessage(error)
            }
        }
    }

    // MARK: Helpers
    private func field<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { fieldLabel(label); content() }
    }
    private func fieldLabel(_ s: String) -> some View {
        Text(s.uppercased()).font(.fx(9.5, weight: .semibold)).tracking(0.6).foregroundStyle(Color.fxText3)
    }
}

/// A named aspect option for the editor (Auto = don't pin).
struct AspectChoice: Hashable {
    let w: Int?
    let h: Int?
    var label: String { (w == nil || h == nil) ? L10n.tr("Auto") : "\(w!):\(h!)" }
    init(_ w: Int?, _ h: Int?) {
        if let w, let h, w > 0, h > 0 { self.w = w; self.h = h } else { self.w = nil; self.h = nil }
    }
    // Must cover BOTH pin sources: the form's aspect chips (which include 4:3) and the
    // built-in recipes' pins (which include 4:5) — a card pinned to a ratio missing here
    // opens the Picker with an invalid selection and one menu touch loses the pin forever.
    static let all: [AspectChoice] = [
        AspectChoice(nil, nil), AspectChoice(1, 1), AspectChoice(4, 5), AspectChoice(4, 3),
        AspectChoice(3, 2), AspectChoice(16, 9), AspectChoice(9, 16), AspectChoice(2, 3),
        AspectChoice(3, 4), AspectChoice(5, 3),
    ]
}

private extension View {
    /// Consistent boxed input look for the editor.
    func fxInputBox() -> some View {
        self.padding(.vertical, 8).padding(.horizontal, 10)
            .background(Color.fxBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
    }
    func fxDialogIcon() -> some View {
        self.font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.fxText3)
            .frame(width: 24, height: 24).background(Circle().fill(Color.fxHover))
    }
}
