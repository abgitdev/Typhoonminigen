import SwiftUI
import AppKit

struct GalleryView: View {
    @Bindable var vm: GalleryViewModel
    /// Remix: ContentView loads the record's recipe into the Generate form and switches tabs.
    var onRemix: (Generation) -> Void = { _ in }
    var onEdit: (Generation) -> Void = { _ in }
    var onDescribe: (@MainActor (URL) async throws -> String)? = nil
    /// Batch upscale: ContentView enqueues the URLs on the shared queue and shows the Queue tab.
    var onQueueUpscales: ([URL], Int) -> Void = { _, _ in }
    @State private var confirmDeleteAll = false
    @State private var confirmDeleteSelected = false

    /// Thumbnail min width drives the adaptive column count — smaller = more per row.
    /// ~140 px gives about four per row on a typical window; ~90 px fills a 27″/4K row with ~8–10.
    @AppStorage("galleryThumbMinWidth", store: AppRuntime.defaults) private var thumbMinWidth: Double = 140
    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: thumbMinWidth, maximum: 280), spacing: 14)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                SectionTitle(text: L10n.tr("Gallery"))
                Text(L10n.tr("\(vm.generations.count) images"))
                    .font(.fxMono(11)).foregroundStyle(Color.fxText2)
                    .fxChip(padV: 4, padH: 10)
                if !vm.generations.isEmpty && !vm.selectionMode {
                    HStack(spacing: 7) {
                        Image(systemName: "square.grid.3x3").font(.system(size: 11)).foregroundStyle(Color.fxText3)
                        Slider(value: $thumbMinWidth, in: 90...240, step: 10)
                            .frame(width: 110).tint(.fxAccent)
                    }
                    .help(L10n.tr("Thumbnail size — drag left for more images per row (denser grid), right for larger thumbnails."))
                }
                Spacer()
                if vm.selectionMode {
                    Text(L10n.tr("\(vm.selectedIDs.count) selected"))
                        .font(.fxMono(11)).foregroundStyle(Color.fxAccent)
                    Button(L10n.tr("Select all")) { vm.selectAll() }
                        .buttonStyle(FxGhostButtonStyle(height: 30, accentText: false))
                    Button { vm.exportSelected() } label: {
                        HStack(spacing: 6) { Image(systemName: "square.and.arrow.up").font(.system(size: 12)); Text(L10n.tr("Export")) }
                    }
                    .buttonStyle(FxGhostButtonStyle(height: 30, accentText: false))
                    .disabled(vm.selectedIDs.isEmpty).opacity(vm.selectedIDs.isEmpty ? 0.45 : 1)
                    .help(L10n.tr("Copy the selected images to a folder you choose."))
                    Menu {
                        Button(L10n.tr("Upscale ×2")) { queueSelectedUpscales(factor: 2) }
                        Button(L10n.tr("Upscale ×4")) { queueSelectedUpscales(factor: 4) }
                    } label: {
                        HStack(spacing: 6) { Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11)); Text(L10n.tr("Upscale")) }
                            .font(.fx(12)).foregroundStyle(Color.fxText2)
                            .padding(.vertical, 6).padding(.horizontal, 10)
                    }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                    .fixedSize()
                    .disabled(vm.selectedIDs.isEmpty).opacity(vm.selectedIDs.isEmpty ? 0.45 : 1)
                    .help(L10n.tr("Queue a Real-ESRGAN upscale for every selected image — they run one after another on the Queue tab (each saves a _xN copy next to the original)."))
                    Button { confirmDeleteSelected = true } label: {
                        HStack(spacing: 6) { Image(systemName: "trash").font(.system(size: 12)); Text(L10n.tr("Delete")) }
                    }
                    .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
                    .disabled(vm.selectedIDs.isEmpty || UpscaleService.isBusy).opacity(vm.selectedIDs.isEmpty ? 0.45 : 1)
                    .help(L10n.tr("Delete the selected images — permanent, no Trash."))
                    .confirmationDialog(
                        (vm.selectedIDs.count == 1
                            ? L10n.tr("Delete \(vm.selectedIDs.count) image?")
                            : L10n.tr("Delete \(vm.selectedIDs.count) images?")),
                        isPresented: $confirmDeleteSelected, titleVisibility: .visible
                    ) {
                        Button(L10n.tr("Delete"), role: .destructive) { vm.deleteSelected() }
                        Button(L10n.tr("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L10n.tr("Removed from disk immediately and permanently (no Trash), together with their ×2/×4 upscales."))
                    }
                    Button(L10n.tr("Done")) { vm.exitSelectionMode() }
                        .buttonStyle(FxGhostButtonStyle(height: 30, accentText: true))
                } else {
                    Button { vm.enterSelectionMode() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle").font(.system(size: 12))
                            Text(L10n.tr("Select"))
                        }
                    }
                    .buttonStyle(FxGhostButtonStyle(height: 30, accentText: false))
                    .disabled(vm.generations.isEmpty).opacity(vm.generations.isEmpty ? 0.45 : 1)
                    .help(L10n.tr("Pick several images to export or delete together. Tip: you can also Shift-click or ⌘-click a photo directly."))
                    Button(L10n.tr("Open folder")) { vm.revealFolder() }
                        .buttonStyle(FxGhostButtonStyle(height: 30, accentText: false))
                        .help(L10n.tr("Open the output folder in Finder: \(AppPaths.images.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))"))
                    Button { confirmDeleteAll = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "trash").font(.system(size: 12))
                            Text(L10n.tr("Delete all"))
                        }
                    }
                    .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
                    .disabled(vm.generations.isEmpty || UpscaleService.isBusy)
                    .opacity(vm.generations.isEmpty ? 0.45 : 1)
                    .help(L10n.tr("Delete every image in the gallery — permanent, no Trash (asks for confirmation first)"))
                    .confirmationDialog(
                        L10n.tr("Delete all \(vm.generations.count) images?"),
                        isPresented: $confirmDeleteAll, titleVisibility: .visible
                    ) {
                        Button(L10n.tr("Delete all"), role: .destructive) { vm.deleteAll() }
                        Button(L10n.tr("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L10n.tr("Files are removed from disk immediately and permanently — they do not go to the Trash. Upscaled ×2/×4 copies are swept too."))
                    }
                }
            }
            .padding(.bottom, vm.selectionMode ? 8 : 16)

            // In-mode instruction — the multi-select interaction is not discoverable on its own.
            if vm.selectionMode {
                Text(L10n.tr("Click images to select them. Shift-click to select a range."))
                    .font(.fx(11)).foregroundStyle(Color.fxText3)
                    .padding(.bottom, 12)
            }

            // Action-time refusal from the VM (e.g. delete blocked while an upscale is writing
            // into the gallery) — the buttons' .disabled(UpscaleService.isBusy) is cosmetic and
            // can go stale mid-batch, so the VM's gate needs a visible voice here.
            if let err = vm.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 10))
                    Text(err)
                }
                .font(.fx(11)).foregroundStyle(Color.fxDanger)
                .padding(.bottom, 12)
            }

            // ONE visible evaluation per body pass — it's a full filter scan of the store.
            // The filter bar's "N of M" readout shares it too.
            let shown = vm.visible

            if !vm.generations.isEmpty { filterBar(shownCount: shown.count).padding(.bottom, 12) }

            if vm.generations.isEmpty {
                emptyState
            } else if shown.isEmpty {
                noMatches
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(shown) { gen in
                            // Selection state is passed in PRECOMPUTED: a cell reading
                            // vm.selectedIDs itself would observation-invalidate every visible cell
                            // on each click (one toggle would re-render the whole grid).
                            GalleryCell(gen: gen, vm: vm,
                                        selectionMode: vm.selectionMode,
                                        isSelected: vm.selectionMode && vm.selectedIDs.contains(gen.id),
                                        onRemix: onRemix)
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .fxPageBackground()
        .task { vm.reload() }
        .imageWorkspaceWindow(item: $vm.selected, title: L10n.tr("Gallery"), autosaveName: "galleryDetail.windowFrame") { gen in
            GenerationDetailView(gen: gen, vm: vm, onRemix: onRemix, onEdit: onEdit, onDescribe: onDescribe)
                .id(vm.privacyRevision)
        }
    }

    /// Hand the selected images to the shared queue as upscale tasks (grid order preserved).
    private func queueSelectedUpscales(factor: Int) {
        let urls = vm.visible.filter { vm.selectedIDs.contains($0.id) }.map(\.imageURL)
        guard !urls.isEmpty else { return }
        vm.exitSelectionMode()
        onQueueUpscales(urls, factor)
    }

    // MARK: Search & filters

    /// `shownCount` = vm.visible.count from the body's single evaluation — do NOT re-read
    /// vm.visible here (that would be a second full filter scan per body pass).
    private func filterBar(shownCount: Int) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Color.fxText3)
                TextField(L10n.tr("Search prompt, LoRA or seed…"), text: $vm.searchText)
                    .id(vm.privacyRevision)
                    .textFieldStyle(.plain).font(.fx(12)).foregroundStyle(Color.fxText)
                if !vm.searchText.isEmpty {
                    Button { vm.searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Color.fxText3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 6).padding(.horizontal, 10).fxInsetField()
            .frame(maxWidth: 280)

            if vm.tiersPresent.count > 1 {
                filterMenu(label: L10n.tr("Model"),
                           value: vm.filterTier.flatMap { ModelTier(rawValue: $0)?.shortName ?? $0 },
                           options: vm.tiersPresent.map { ($0, ModelTier(rawValue: $0)?.shortName ?? $0) },
                           selection: $vm.filterTier)
            }
            if !vm.lorasPresent.isEmpty {
                filterMenu(label: "LoRA",
                           value: vm.filterLoRA,
                           options: vm.lorasPresent.map { ($0, $0) },
                           selection: $vm.filterLoRA)
            }
            if vm.qualitiesPresent.count > 1 {
                filterMenu(label: L10n.tr("Quality"),
                           value: vm.filterQuality.flatMap { QualityPreset(rawValue: $0)?.label ?? $0 },
                           options: vm.qualitiesPresent.map { ($0, QualityPreset(rawValue: $0)?.label ?? $0) },
                           selection: $vm.filterQuality)
            }
            if vm.hasActiveFilters {
                Text(L10n.tr("\(shownCount) of \(vm.generations.count)"))
                    .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                Button(L10n.tr("Clear")) { vm.clearFilters() }
                    .buttonStyle(FxGhostButtonStyle(height: 26, accentText: true))
            }
            Spacer()
        }
    }

    /// One filter chip-menu: "Label · value ⌄" with an "All" reset entry.
    private func filterMenu(label: String, value: String?,
                            options: [(raw: String, display: String)],
                            selection: Binding<String?>) -> some View {
        Menu {
            Button(L10n.tr("All")) { selection.wrappedValue = nil }
            Divider()
            ForEach(options, id: \.raw) { opt in
                Button(opt.display) { selection.wrappedValue = opt.raw }
            }
        } label: {
            HStack(spacing: 5) {
                Text(label).font(.fx(11)).foregroundStyle(Color.fxText3)
                Text(value ?? L10n.tr("All")).font(.fxMono(11)).foregroundStyle(value == nil ? Color.fxText2 : Color.fxAccent)
                    .lineLimit(1).frame(maxWidth: 160)
                Image(systemName: "chevron.down").font(.system(size: 8)).foregroundStyle(Color.fxText3)
            }
            .padding(.vertical, 5).padding(.horizontal, 9)
            .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .fixedSize()
    }

    private var noMatches: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 32)).foregroundStyle(Color.fxText3.opacity(0.7))
            Text(L10n.tr("No matches")).font(.fx(14, weight: .semibold)).foregroundStyle(Color.fxText2)
            Text((vm.generations.count == 1
                ? L10n.tr("Nothing fits the current search/filters — \(vm.generations.count) image total.")
                : L10n.tr("Nothing fits the current search/filters — \(vm.generations.count) images total.")))
                .font(.fx(12)).foregroundStyle(Color.fxText3)
            Button(L10n.tr("Clear filters")) { vm.clearFilters() }
                .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 40)).foregroundStyle(Color.fxText3.opacity(0.7))
            Text(L10n.tr("Nothing yet")).font(.fx(14, weight: .semibold)).foregroundStyle(Color.fxText2)
            Text(L10n.tr("Generate your first image on the Generate tab."))
                .font(.fx(12)).foregroundStyle(Color.fxText3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// File-drag provider — hands other apps the PNG itself (recipe chunk included).
private func dragProvider(for gen: Generation) -> NSItemProvider {
    guard FileManager.default.fileExists(atPath: gen.imageURL.path),
          let provider = NSItemProvider(contentsOf: gen.imageURL) else { return NSItemProvider() }
    provider.suggestedName = gen.imageFileName
    return provider
}

private struct GalleryCell: View {
    let gen: Generation
    @Bindable var vm: GalleryViewModel
    /// Selection state arrives PRECOMPUTED from the grid loop — the cell's body must not read
    /// vm.selectedIDs / vm.selectionMode (observation would invalidate ALL visible cells per
    /// click). vm is still used for actions (toggle/delete/thumbnail), which don't observe.
    let selectionMode: Bool
    let isSelected: Bool
    var onRemix: (Generation) -> Void
    @State private var thumb: NSImage?
    @State private var loadFailed = false
    @State private var hover = false
    @State private var confirmDelete = false

    var body: some View {
        Button {
            let mods = NSEvent.modifierFlags
            if vm.selectionMode {
                vm.toggleSelection(gen, shift: mods.contains(.shift))
            } else if mods.contains(.shift) || mods.contains(.command) {
                // Modifier-click outside selection mode jumps straight into multi-select,
                // so the user doesn't have to find "Select" first.
                vm.beginSelection(with: gen)
            } else {
                vm.selected = gen
            }
        } label: {
            // A fixed SQUARE cell with the image as a clipped overlay — the image never
            // participates in layout, so wide/tall thumbs can't push past the grid slot
            // and overlap neighboring cells.
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let thumb {
                        Image(nsImage: thumb).resizable().scaledToFill()
                    } else if loadFailed {
                        // PNG missing or undecodable — a clear broken state, not an eternal spinner.
                        Color.fxInset.overlay(
                            VStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle")
                                Text(L10n.tr("missing")).font(.fxMono(9))
                            }
                            .foregroundStyle(Color.fxText2)
                        )
                    } else {
                        Color.fxInset.overlay(ProgressView().controlSize(.small))
                    }
                }
                .overlay(alignment: .bottom) {
                    if hover {
                        HStack(spacing: 6) {
                            FxDot(tone: .ok, size: 7)
                            Text(gen.replay?.localEdit?.isDeterministicRecolor == true
                                 ? L10n.tr("Local recolour · texture preserved") + " · \(gen.width)×\(gen.height)"
                                 : L10n.tr("seed \(shortSeed(gen.seed)) · \(gen.width)×\(gen.height) · \(metaTail(gen))"))
                                .font(.fxMono(9.5)).foregroundStyle(Color.fxText2).lineLimit(1)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.fxPanel.opacity(0.94))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
                .overlay {
                    if selectionMode {
                        ZStack(alignment: .topTrailing) {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isSelected ? Color.fxAccent.opacity(0.14) : Color.black.opacity(0.05))
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(isSelected ? Color.fxAccent : Color.clear, lineWidth: 2.5)
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(isSelected ? Color.fxAccent : Color.white.opacity(0.85))
                                .background(Circle().fill(Color.black.opacity(0.4)))
                                .padding(7)
                        }
                    }
                }
                .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 6)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(gen.displayPrompt)
        .onDrag { dragProvider(for: gen) }
        .task(id: gen.id) {
            let image = await vm.thumbnail(for: gen)
            guard !Task.isCancelled, vm.generations.contains(where: { $0.id == gen.id }) else { return }
            thumb = image
            loadFailed = image == nil
        }
        .onDisappear { thumb = nil }
        .contextMenu {
            Button(L10n.tr("Remix in Generate")) { onRemix(gen) }
            Button(L10n.tr("Reveal in Finder")) { vm.revealInFinder(gen) }
            // Block delete while an upscale runs: its finished _x2/_x4 output would otherwise
            // resurrect a "deleted" image as an un-indexed orphan after the delete sweep. isBusy
            // (not isRunning) also covers the one-time upscaler download phase.
            Button(L10n.tr("Delete"), role: .destructive) { confirmDelete = true }
                .disabled(UpscaleService.isBusy)
        }
        .confirmationDialog(
            L10n.tr("Delete this image?"),
            isPresented: $confirmDelete, titleVisibility: .visible
        ) {
            Button(L10n.tr("Delete"), role: .destructive) { vm.delete(gen) }
            Button(L10n.tr("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.tr("Removed from disk immediately and permanently (no Trash), together with its ×2/×4 upscales."))
        }
    }

    private func shortSeed(_ seed: UInt64) -> String {
        let s = String(seed)
        guard s.count > 10 else { return s }
        return "\(s.prefix(4))…\(s.suffix(5))"
    }

    /// Tail of the hover meta — generation DURATION ("how long") when we have it, else "X ago".
    private func metaTail(_ gen: Generation) -> String {
        if let d = gen.durationSeconds { return durationText(d) }
        return L10n.tr("\(relTime(gen.createdAt)) ago")
    }

    private func durationText(_ s: Double) -> String {
        if s < 60 { return "\(Int(s.rounded()))s" }
        return L10n.tr("\(Int(s) / 60)m \(Int(s) % 60)s")
    }

    /// Compact time-ago, e.g. "12s" / "4m" / "3h" / "5d".
    private func relTime(_ date: Date) -> String {
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 60 { return "\(max(0, secs))s" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        return "\(secs / 86400)d"
    }
}

private struct GenerationDetailView: View {
    let gen: Generation
    @Bindable var vm: GalleryViewModel
    var onRemix: (Generation) -> Void
    var onEdit: (Generation) -> Void
    var onDescribe: (@MainActor (URL) async throws -> String)?
    private struct ArchiveDraft: Identifiable {
        let recipe: SceneRecipe
        let previewURL: URL
        let describeAutomatically: Bool
        var id: String { recipe.id }
    }
    @State private var archiveDraft: ArchiveDraft?
    private func dismiss() { vm.selected = nil }
    /// The Gallery item whose upscale this window started. Results and status are keyed by
    /// item, so a completion never lands on another image selected meanwhile.
    @State private var upscalingID: Generation.ID? = nil
    @State private var upscalingScale = 2
    /// Also covers a run that continues after this window was closed and opened again.
    private var upscaleState: UpscaleItemState {
        let slot = UpscaleService.activity
        return .of(item: gen.imageURL, requestedScale: upscalingID == gen.id ? upscalingScale : nil,
                   slot: slot.input.map { ($0, slot.scale, slot.status) })
    }
    private var isUpscaling: Bool { if case .working = upscaleState { true } else { false } }
    /// Neutral until the service reports its first phase: on first use that is the download.
    private var upscaleStatus: String? {
        guard case .working(_, let status) = upscaleState else { return nil }
        return status ?? L10n.tr("Upscaling…")
    }
    /// How the last run of this image ended, also for a window opened while it ran.
    private var upscaleOutcome: String? {
        switch UpscaleService.activity.result(for: gen.imageURL) {
        case .success(let output): L10n.tr("Saved: \(output.lastPathComponent)")
        case .failure(let error): L10n.tr("Upscale failed: \(L10n.error(error))")
        case nil: nil
        }
    }
    @State private var upscaleMessage: (id: Generation.ID, text: String)? = nil
    /// The item's ×2/×4 sidecar (the largest on disk), and whether it is shown instead of the original.
    @State private var upscaled: (id: Generation.ID, scale: Int, url: URL)? = nil
    @State private var showUpscaled = false
    @State private var upscaledImage: NSImage? = nil
    @State private var confirmDelete = false
    // Decoded ONCE per sheet — calling `vm.image(for:)` in body would re-read the full-resolution
    // PNG on every body re-evaluation (each status message / hover change).
    @State private var fullImage: NSImage? = nil
    // Decode came back nil (PNG missing/undecodable) — a definitive broken state mirroring the
    // grid cell's, instead of the placeholder spinner spinning forever over a nil that will
    // never resolve.
    @State private var fullImageMissing = false
    // Flip-compare: index into referenceImagePaths currently shown instead of the result.
    @State private var flippedRef: Int? = nil
    @State private var flippedRefImage: NSImage? = nil
    // Keep expansion when the height-limited layout switches into its scroll view.
    @State private var modelFilesExpanded = false

    private var createdLine: String {
        let when = L10n.date(gen.createdAt, date: .abbreviated, time: .shortened)
        var line = L10n.tr("Created \(when)")
        if let d = gen.durationSeconds {
            let dur = d < 60 ? "\(Int(d.rounded()))s" : L10n.tr("\(Int(d) / 60)m \(Int(d) % 60)s")
            line += L10n.tr(" · generated in \(dur)")
        }
        if let sps = gen.secondsPerStep { line += L10n.tr(" · \(sps, specifier: "%.1f") s/step") }
        if let peak = gen.peakRAMGB { line += L10n.tr(" · sampled app peak \(peak, specifier: "%.1f") GiB") }
        return line
    }

    /// "Klein 4B · Best · seed … · 1024×1024 · 15 steps · g1.0" — Quality shown when recorded
    /// (older records have none). Built as a plain String so the optional Quality can be omitted.
    private func detailLine(_ gen: Generation) -> String {
        if gen.replay?.localEdit?.isDeterministicRecolor == true {
            return L10n.tr("Local recolour · texture preserved") + " · \(gen.width)×\(gen.height)"
        }
        var parts = [ModelTier(rawValue: gen.modelTier)?.shortName ?? gen.modelTier]
        if let q = gen.quality, let label = QualityPreset(rawValue: q)?.label { parts.append(label) }
        parts.append(L10n.tr("seed \(gen.seed)"))
        parts.append("\(gen.width)×\(gen.height)")
        parts.append(L10n.tr("\(gen.steps) steps"))
        parts.append("g\(L10n.number(gen.guidance, specifier: "%.1f"))")
        if let iter = iterationLabel(gen) { parts.append(iter) }
        return parts.joined(separator: " · ")
    }

    /// "iteration 2/5" when this exact prompt has several renders (variations by seed), else nil.
    /// Position is by creation order (oldest = 1) among same-prompt records in the gallery.
    private func iterationLabel(_ gen: Generation) -> String? {
        let siblings = vm.generations.filter { $0.prompt == gen.prompt }
        guard siblings.count > 1 else { return nil }
        let ordered = siblings.sorted { $0.createdAt < $1.createdAt }
        guard let idx = ordered.firstIndex(where: { $0.id == gen.id }) else { return nil }
        return L10n.tr("iteration \(idx + 1)/\(ordered.count)")
    }

    /// Large chevron overlaid on the image edge — pages prev/next.
    /// Hidden at the ends (and while an upscale runs). The bottom ‹ › + arrow keys still work too.
    @ViewBuilder private func sideNavArrow(isNext: Bool) -> some View {
        if (isNext ? vm.canSelectNext : vm.canSelectPrevious) && !isUpscaling {
            Button { isNext ? vm.selectNext() : vm.selectPrevious() } label: {
                Image(systemName: isNext ? "chevron.right" : "chevron.left")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.black.opacity(0.45), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(10)
            .help(isNext ? L10n.tr("Next image (→)") : L10n.tr("Previous image (←)"))
        }
    }

    // Long prompts (e.g. pasted VLM descriptions) would grow past the sheet and paint
    // over the metadata and buttons, so they are capped in a scrollable box.
    // Short prompts keep the plain compact layout.
    @ViewBuilder private var promptBlock: some View {
        if let edit = gen.replay?.localEdit {
            Text(edit.isDeterministicRecolor ? L10n.tr("Local recolour · texture preserved") : L10n.tr("Local edit · surrounding pixels preserved"))
                .font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxAccent)
            if !edit.isDeterministicRecolor, let width = edit.renderWidth, let height = edit.renderHeight {
                Text(L10n.tr("Rendered edit") + ": \(width) × \(height)")
                    .font(.fxMono(10)).foregroundStyle(Color.fxText2)
            }
        }
        if gen.replay?.localEdit?.isDeterministicRecolor != true {
        if gen.displayPrompt.count > 360 {
            ScrollView {
                Text(gen.displayPrompt).font(.fx(13)).foregroundStyle(Color.fxText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(height: 150)
            .fxInsetField(radius: 8)
        } else {
            Text(gen.displayPrompt).font(.fx(13)).foregroundStyle(Color.fxText).textSelection(.enabled)
        }
        Button {
            GenerationPrivacy.pasteboard.clearContents()
            GenerationPrivacy.pasteboard.setString(gen.displayPrompt, forType: .string)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "doc.on.doc").font(.system(size: 10))
                Text(L10n.tr("Copy prompt")).font(.fx(11))
            }
        }
        .buttonStyle(FxGhostButtonStyle(height: 22))
        .help(L10n.tr("Copy the full prompt to the clipboard"))
        if let enhanced = gen.displayEnhancedPrompt, !enhanced.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles").font(.system(size: 10)).foregroundStyle(Color.fxAccent)
                    Text(L10n.tr("Enhanced prompt — what the model actually saw"))
                        .font(.fx(10.5, weight: .semibold)).foregroundStyle(Color.fxAccent)
                }
                Text(enhanced).font(.fx(12)).foregroundStyle(Color.fxText2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(Color.fxAccentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        }
    }

    var body: some View {
        GalleryDetailLayout {
            GeometryReader { geometry in
            let wide = geometry.size.width >= 850
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                              : AnyLayout(VStackLayout(spacing: 12))
            layout {
                // The viewport fills the workspace; metadata scrolls independently.
                // While a flip is pending (reference still decoding) fall through to the placeholder —
                // showing the RESULT under a highlighted "showing reference" chip lies for a beat.
                if let img = (flippedRef != nil ? flippedRefImage : (shownUpscale != nil ? upscaledImage : fullImage)) {
                    ZoomableImageViewport(imageSize: img.viewportPixelSize) { size in
                        Image(nsImage: img).resizable().interpolation(.high)
                            .frame(width: size.width, height: size.height)
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id("\(gen.id)-\(flippedRef ?? -1)-\(shownUpscale != nil)")
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(alignment: .leading) { sideNavArrow(isNext: false) }
                        .overlay(alignment: .trailing) { sideNavArrow(isNext: true) }
                        .overlay(alignment: .bottomLeading) { refFlipStrip }
                        .overlay(alignment: .bottomTrailing) { upscaleToggle }
                        .overlay(alignment: .bottomTrailing) { upscaleWorking }
                } else if fullImageMissing && flippedRef == nil {
                    // File missing on disk — mirrors the grid cell's broken state (a Finder-deleted
                    // PNG opened from a stale record). Repair Library on the System tab prunes these.
                    Color.fxInset
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(
                            VStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 24))
                                Text(L10n.tr("Image file missing")).font(.fx(12, weight: .semibold))
                                Text(L10n.tr("The PNG was moved or deleted outside the app — System → Repair Library cleans up such records."))
                                    .font(.fx(10.5)).multilineTextAlignment(.center).frame(maxWidth: 340)
                            }
                            .foregroundStyle(Color.fxText2)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(alignment: .leading) { sideNavArrow(isNext: false) }
                        .overlay(alignment: .trailing) { sideNavArrow(isNext: true) }
                        .overlay(alignment: .bottomTrailing) { upscaleWorking }
                } else {
                    Color.fxInset
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(ProgressView().controlSize(.small))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(alignment: .bottomTrailing) { upscaleWorking }
                }
                ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    promptBlock
                    // A plain String, not Text number interpolation: locale grouping commas would stop
                    // the Seed field parsing the seed back. Selectable so the seed can be copied for a
                    // re-run. The stored tier rawValue is prettified ("klein4B" → "Klein 4B"); unknown
                    // legacy strings display as-is.
                    Text(detailLine(gen))
                        .font(.fxMono(11)).foregroundStyle(Color.fxText3)
                        .textSelection(.enabled)
                    Text(createdLine).font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                    if let selected = gen.modelSelection {
                        DisclosureGroup(L10n.tr("Model files used"), isExpanded: $modelFilesExpanded) {
                            GalleryModelFilesView(selection: selected, runtime: gen.modelRuntime)
                                .padding(.top, 7)
                        }
                        .font(.fx(11, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !gen.loraSummary.isEmpty {
                        Text(L10n.tr("LoRA: \(gen.loraSummary.joined(separator: "  +  "))"))
                            .font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                            .textSelection(.enabled)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if gen.managedReferenceIDs?.isEmpty == false {
                        Label(L10n.tr("References"), systemImage: "photo.on.rectangle.angled")
                            .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                    } else if !gen.referenceNames.isEmpty {
                        Text((gen.referenceNames.count > 1
                            ? L10n.tr("References: \(gen.referenceNames.joined(separator: ", "))")
                            : L10n.tr("Reference: \(gen.referenceNames.joined(separator: ", "))")))
                            .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
                .frame(width: wide ? 320 : nil)
                .frame(maxHeight: wide ? .infinity : 180)
            }
            }
        } footer: {
            VStack(spacing: 8) {
                FxFlowLayout(spacing: 8, lineSpacing: 8) {
                    HStack(spacing: 8) {
                        // ‹ position › — the sheet is item-bound, so stepping the selection flips
                        // it in place (arrow keys work too).
                        Button { vm.selectPrevious() } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(FxSecondaryButtonStyle(height: 30))
                            .keyboardShortcut(.leftArrow, modifiers: [])
                            .disabled(!vm.canSelectPrevious || isUpscaling)
                            .help(L10n.tr("Previous image (←)"))
                        if let pos = vm.positionText(of: gen) {
                            Text(pos).font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                        }
                        Button { vm.selectNext() } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(FxSecondaryButtonStyle(height: 30))
                            .keyboardShortcut(.rightArrow, modifiers: [])
                            .disabled(!vm.canSelectNext || isUpscaling)
                            .help(L10n.tr("Next image (→)"))
                    }
                    Button(L10n.tr("Edit image")) { dismiss(); onEdit(gen) }
                        .buttonStyle(FxSecondaryButtonStyle(height: 30))
                    Button(L10n.tr("Remix")) { dismiss(); onRemix(gen) }
                        .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
                        .disabled(isUpscaling)
                        .help(L10n.tr("Load this image's full recipe — prompt, seed, size, model, LoRA, references — back into the Generate form, replacing the current settings"))
                    if gen.replay?.localEdit == nil {
                        Button(L10n.tr("Save as card")) { prepareArchive(describe: false) }
                            .buttonStyle(FxSecondaryButtonStyle(height: 30))
                            .disabled(isUpscaling)
                        if onDescribe != nil {
                            Button(L10n.tr("Describe with AI")) { prepareArchive(describe: true) }
                                .buttonStyle(FxSecondaryButtonStyle(height: 30))
                                .disabled(isUpscaling)
                        }
                    }
                    // Short labels — the buttons must fit the sheet without truncating into
                    // "Upscale…/Upscalin…"; the live "Upscaling ×N…" status shows on the picture instead.
                    Text(L10n.tr("Drag image"))
                        .font(.fx(11)).padding(8)
                        .onDrag {
                            if let i = flippedRef, referenceURLs.indices.contains(i), let url = referenceURLs[i],
                               let provider = NSItemProvider(contentsOf: url) { return provider }
                            return dragProvider(for: gen)
                        }
                        .help(L10n.tr("Drag the image out — into Finder, a chat, an editor… The PNG carries the full recipe; drop it back on the canvas later to restore it"))
                    Button(L10n.tr("Finder")) { vm.revealInFinder(gen) }
                        .buttonStyle(FxSecondaryButtonStyle(height: 30))
                        .help(L10n.tr("Reveal this PNG in Finder"))
                    Button { upscale(scale: 2) } label: { upscaleButtonLabel(scale: 2) }
                        .buttonStyle(FxSecondaryButtonStyle(height: 30))
                        .disabled(upscalingID != nil || upscaleState != .idle || UpscaleService.isBusy)
                        .help(L10n.tr("Upscale ×2 with Real-ESRGAN — saves a separate <name>_x2.png next to the original (kept). First use downloads the upscaler (~50 MB, one time)"))
                    Button { upscale(scale: 4) } label: { upscaleButtonLabel(scale: 4) }
                        .buttonStyle(FxSecondaryButtonStyle(height: 30))
                        .disabled(upscalingID != nil || upscaleState != .idle || UpscaleService.isBusy)
                        .help(L10n.tr("Upscale ×4 with Real-ESRGAN — saves a separate <name>_x4.png next to the original (kept). First use downloads the upscaler (~50 MB, one time)"))
                    Button { confirmDelete = true } label: {
                        HStack(spacing: 6) { Image(systemName: "trash"); Text(L10n.tr("Delete")) }
                    }
                    .buttonStyle(FxSecondaryButtonStyle(height: 30, accentText: true))
                    // Don't delete while THIS image's upscale (or the one-time upscaler download) is in
                    // flight — the _x2/_x4 output would land after the sweep and orphan on disk.
                    .disabled(isUpscaling || UpscaleService.isBusy)
                    .help(L10n.tr("Delete this image from disk — permanent, no Trash; its ×2/×4 upscales go too (asks for confirmation)"))
                    .confirmationDialog(
                        L10n.tr("Delete this image?"),
                        isPresented: $confirmDelete, titleVisibility: .visible
                    ) {
                        Button(L10n.tr("Delete"), role: .destructive) { vm.delete(gen); dismiss() }
                        Button(L10n.tr("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L10n.tr("Removed from disk immediately and permanently (no Trash), together with its ×2/×4 upscales."))
                    }
                    Button(L10n.tr("Close")) { dismiss() }
                        .buttonStyle(FxPrimaryButtonStyle(height: 30))
                        .keyboardShortcut(.cancelAction)
                        .help(L10n.tr("Close (Esc)"))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let msg = upscaleMessage, msg.id == gen.id {
                    Text(msg.text).font(.fx(11)).foregroundStyle(Color.fxText3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if !isUpscaling, let outcome = upscaleOutcome {
                    Text(outcome).font(.fx(11)).foregroundStyle(Color.fxText3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .sheet(item: $archiveDraft) { archive in
            CardEditorView(draft: archive.recipe, previewFrom: archive.previewURL,
                           describeFrom: archive.previewURL, onDescribe: onDescribe,
                           describeAutomatically: archive.describeAutomatically) { _ in
                archiveDraft = nil
            } onCancel: { archiveDraft = nil }
        }
        .onChange(of: upscaleStatus) { _, status in
            if let status { AccessibilityNotification.Announcement(status).post() }
        }
        // A run that ended while this window was closed: offer its result like a fresh one.
        .onChange(of: isUpscaling) { _, working in
            guard !working else { return }
            let item = gen.id, source = gen.imageURL
            Task {
                let sidecar = await Task.detached(priority: .utility) { Self.upscaleSidecar(of: source) }.value
                guard vm.selected?.id == item, upscaled?.id != item, let sidecar else { return }
                upscaled = (item, sidecar.scale, sidecar.url)
            }
        }
        // Synchronous per-record reset (same transaction as the ‹ › step) — an async .task
        // reset would paint the PREVIOUS record's reference/result for a frame under the NEW
        // record's metadata. onChange doesn't fire on first presentation; initial state is nil anyway.
        .onChange(of: gen.id) {
            upscaleMessage = nil
            fullImage = nil
            fullImageMissing = false   // the neighbour may exist even if this one didn't
            flippedRef = nil
            flippedRefImage = nil
            upscaled = nil
            showUpscaled = false
            upscaledImage = nil
        }
        .task(id: gen.id) {
            let img = await vm.image(for: gen)
            // ‹ › may have moved on while this decoded — a stale result must not paint the
            // WRONG image under the new record's metadata.
            guard !Task.isCancelled, vm.generations.contains(where: { $0.id == gen.id }) else { return }
            fullImage = img
            fullImageMissing = (img == nil)   // nil never resolves — show broken, not an eternal spinner
            let source = gen.imageURL
            let sidecar = await Task.detached(priority: .utility) { Self.upscaleSidecar(of: source) }.value
            guard !Task.isCancelled, upscaled?.id != gen.id else { return }   // a fresh result wins
            upscaled = sidecar.map { (gen.id, $0.scale, $0.url) }
        }
        .task(id: shownUpscale) {
            upscaledImage = nil
            guard let url = shownUpscale else { return }
            let img = await Task.detached(priority: .userInitiated) { NSImage(contentsOf: url) }.value
            guard !Task.isCancelled, url == shownUpscale else { return }
            upscaledImage = img
            if img == nil { showUpscaled = false }   // removed meanwhile: back to the original
        }
        .onDisappear {
            fullImage = nil
            flippedRefImage = nil
            upscaleMessage = nil
            upscaledImage = nil
        }
        .task(id: flippedRef) {
            flippedRefImage = nil   // an A→B flip must not show A's image under B's highlight
            guard let i = flippedRef, referenceURLs.indices.contains(i), let url = referenceURLs[i] else { return }
            let img = await Task.detached(priority: .userInitiated) { NSImage(contentsOf: url) }.value
            guard !Task.isCancelled else { return }
            flippedRefImage = img
            if img == nil { upscaleMessage = (gen.id, L10n.tr("Reference not found — the file was moved or deleted.")) ; flippedRef = nil }
        }
    }

    private func prepareArchive(describe: Bool) {
        let recipe = SceneRecipe(id: CustomRecipeStore.newID(),
            studio: PromptPresetLibrary.studios.first?.id ?? "cinema", title: "",
            subjectExample: gen.characterSheetSubject ?? (gen.regionComposition == nil
                ? (gen.replay?.effectivePrompt ?? gen.enhancedPrompt ?? gen.prompt)
                : (gen.replay?.rawPrompt ?? gen.prompt)),
            chipIDs: [], note: "", badge: .green, featured: false,
            tier: ModelTier(rawValue: gen.modelTier), steps: gen.steps,
            quality: gen.quality.flatMap(QualityPreset.init(rawValue:)),
            aspectW: gen.width, aspectH: gen.height, seed: gen.seed,
            characterSheet: gen.characterSheet, regionComposition: gen.regionComposition,
            managedReferenceIDs: gen.managedReferenceIDs, archivedGeneration: gen)
        archiveDraft = ArchiveDraft(recipe: recipe, previewURL: gen.imageURL, describeAutomatically: describe)
    }

    private var referenceURLs: [URL?] {
        if let ids = gen.managedReferenceIDs, !ids.isEmpty {
            return ids.map { try? ManagedReferenceStore.url(for: $0) }
        }
        let paths = gen.referenceImagePaths ?? gen.referenceImagePath.map { [$0] } ?? []
        return paths.map { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    }

    /// Flip-compare strip on the detail image: one thumb per recorded I2I reference — click to
    /// show the reference IN PLACE of the result, click again to return. Managed references
    /// survive source moves; legacy paths still report a missing file instead of flipping.
    @ViewBuilder private var refFlipStrip: some View {
        if referenceURLs.contains(where: { $0 != nil }) {
            HStack(spacing: 6) {
                // Keep the recorded ordinal: pathless references still occupy an identity
                // slot in the replay, but have no file to display or drag here.
                ForEach(Array(referenceURLs.enumerated()).filter { $0.element != nil }, id: \.offset) { i, url in
                    Button {
                        flippedRef = (flippedRef == i) ? nil : i
                    } label: {
                        RefThumb(url: url!)
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(flippedRef == i ? Color.fxAccent : Color.white.opacity(0.35),
                                              lineWidth: flippedRef == i ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("Flip between this reference and the result in place — judge whether the fine identity survived."))
                }
                if flippedRef != nil {
                    Text(L10n.tr("showing reference"))
                        .font(.fxMono(9.5)).foregroundStyle(Color.fxText)
                        .fxChip(padV: 3, padH: 8)
                }
            }
            .padding(8)
        }
    }

    /// Small reference thumbnail loaded off-main (paths can point outside the app's folders).
    private struct RefThumb: View {
        let url: URL
        @State private var image: NSImage?
        var body: some View {
            Rectangle().fill(Color.fxInset)
                .frame(width: 36, height: 36)
                .overlay {
                    if let image { Image(nsImage: image).resizable().scaledToFill() }
                    else { Image(systemName: "photo").font(.system(size: 10)).foregroundStyle(Color.fxText3) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .task(id: url) { image = await WorkshopDatasetService.thumbnail(at: url, maxPixel: 96) }
        }
    }

    /// The upscale sidecar shown in the viewport, or nil while the original is shown.
    private var shownUpscale: URL? {
        guard showUpscaled, let upscaled, upscaled.id == gen.id else { return nil }
        return upscaled.url
    }

    /// The pressed ×2/×4 button shows its run, not only a greyed-out state.
    @ViewBuilder private func upscaleButtonLabel(scale: Int) -> some View {
        if case .working(scale, _) = upscaleState {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: "×\(scale)")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(upscaleStatus ?? "")
        } else {
            Text(verbatim: "×\(scale)")
        }
    }

    /// This item's run and its current phase, in the corner where the finished ×2/×4 toggle
    /// appears; shown in every state of the picture area, also over a flipped reference.
    @ViewBuilder private var upscaleWorking: some View {
        if let status = upscaleStatus {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(status).font(.fx(12, weight: .medium)).lineLimit(2)
            }
            .foregroundStyle(Color.white)
            .padding(.vertical, 7).padding(.horizontal, 12)
            .background(Color.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
            .environment(\.colorScheme, .dark)   // a light spinner on the dark capsule in both themes
            .padding(10)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    /// Original ⇄ upscale toggle on the viewport, shown when this item has a ×2/×4 sidecar.
    @ViewBuilder private var upscaleToggle: some View {
        if upscaleStatus == nil, let upscaled, upscaled.id == gen.id, flippedRef == nil {
            Button { showUpscaled.toggle() } label: {
                Text("×\(upscaled.scale)")
                    .font(.fxMono(11, weight: .semibold))
                    .foregroundStyle(showUpscaled ? Color.fxOnAccent : Color.white)
                    .padding(.vertical, 5).padding(.horizontal, 10)
                    .background(showUpscaled ? Color.fxAccent : Color.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.25), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(10)
            .accessibilityLabel(upscaled.scale == 4 ? L10n.tr("Upscale ×4") : L10n.tr("Upscale ×2"))
            .accessibilityAddTraits(showUpscaled ? .isSelected : [])
            .help(L10n.tr("Upscaled ×\(upscaled.scale) — saved next to the original (\(upscaled.url.lastPathComponent))"))
        }
    }

    /// The largest `<name>_x4.png` / `<name>_x2.png` written by UpscaleService next to `image`.
    /// File IO — call OFF the main actor.
    nonisolated static func upscaleSidecar(of image: URL) -> (scale: Int, url: URL)? {
        let stem = image.deletingPathExtension().lastPathComponent
        let folder = image.deletingLastPathComponent()
        for scale in [4, 2] {
            if let url = try? StoredPath.child("\(stem)_x\(scale).png", in: folder),
               FileManager.default.fileExists(atPath: url.path) { return (scale, url) }
        }
        return nil
    }

    private func upscale(scale: Int) {
        // `gen` is this view value's item; the window's CURRENT item is vm.selected.
        let started = gen.id
        let input = gen.imageURL
        upscalingID = started
        upscalingScale = scale
        upscaleMessage = nil
        Task { @MainActor in
            do {
                // The phases show on the picture through UpscaleService.activity.
                let out = try await UpscaleService.upscale(input, scale: scale, onStatus: { _ in })
                // No auto-reveal in Finder — see GenerateViewModel.upscaleResult (focus steal).
                upscaleMessage = (started, L10n.tr("Saved: \(out.lastPathComponent)"))
                // Show the result in place, but only on its own item; another item selected
                // meanwhile finds the sidecar when it is shown again.
                if vm.selected?.id == started {
                    upscaled = (started, scale, out)
                    showUpscaled = true
                }
                AppLog.info("Upscaled")
            } catch {
                upscaleMessage = (started, L10n.tr("Upscale failed: \(L10n.error(error))"))
                AppLog.error("Upscale failed (1 item)")
            }
            upscalingID = nil
        }
    }
}
