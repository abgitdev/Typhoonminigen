import SwiftUI

/// Task scheduler: a list of queued generations, each its own prompt + settings. Build it
/// up on the Generate screen with "Add to queue", duplicate tasks (new / same / sequential seeds),
/// reorder, then "Run all". Shares GenerateViewModel's queue with the Generate screen.
struct QueueView: View {
    @Bindable var vm: GenerateViewModel
    var goToGenerate: () -> Void = {}

    // Inline edit of a pending task: which card is open and its working buffers.
    @State private var editingRegion: GenerateViewModel.QueueItem?
    @State private var editingID: UUID?
    @State private var editPrompt = ""
    @State private var editW = 1024
    @State private var editH = 1024
    @State private var editWidthText = ""
    @State private var editHeightText = ""
    @State private var editSeed = ""
    @State private var editSteps = ""
    @State private var editQuality: QualityPreset = .medium
    // Upscale sources that are gone, checked off the main thread when the queue changes:
    // a slow or unplugged volume must not block every redraw of the list.
    @State private var missingSources: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let error = vm.errorMessage {
                Text(error).font(.fx(12)).foregroundStyle(Color.fxDanger).padding(12)
            }
            Rectangle().fill(Color.fxBorder).frame(height: 1)
            if vm.queue.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(Array(vm.queue.enumerated()), id: \.element.id) { idx, item in
                            taskCard(item, index: idx)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .fxPageBackground()
        .id(vm.privacyRevision)
        .imageWorkspaceWindow(item: $editingRegion, title: L10n.tr("Regions"), autosaveName: "queueRegion.windowFrame") { item in
            if let composition = item.request.regionComposition {
                RegionCompositionEditor(prompt: item.request.prompt, composition: composition, seed: item.request.seed,
                    onSave: { prompt, composition, seed in
                        if vm.updateRegionTask(item.id, prompt: prompt, composition: composition, seed: seed) { editingRegion = nil }
                    }, onCancel: { editingRegion = nil })
            }
        }
        .onChange(of: vm.privacyRevision) { _, _ in editingRegion = nil; editingID = nil }
        // Don't let the inline editor linger on a task that started rendering or left the
        // queue — otherwise the open edit silently reverts to the running card and the edits vanish.
        .onChange(of: vm.currentItemID) { _, _ in clearEditIfGone() }
        .onChange(of: vm.queue.map(\.id)) { _, _ in clearEditIfGone() }
        .task(id: upscaleSourcePaths) {
            let paths = upscaleSourcePaths
            let missing = await Task.detached(priority: .utility) {
                Set(paths.filter { !FileManager.default.fileExists(atPath: $0) })
            }.value
            guard !Task.isCancelled else { return }
            missingSources = missing
        }
    }

    private var upscaleSourcePaths: [String] {
        vm.queue.compactMap { item in
            if case .upscale(let source, _) = item.kind { return source.path }
            return nil
        }
    }

    /// Drop an open inline edit if its task is no longer a pending, non-running queue item.
    private func clearEditIfGone() {
        if let item = editingRegion, !vm.queue.contains(where: { $0.id == item.id && $0.id != vm.currentItemID }) { editingRegion = nil }
        if let e = editingID, !vm.queue.contains(where: { $0.id == e && $0.id != vm.currentItemID }) {
            editingID = nil
            editPrompt = ""; editSeed = ""
            editW = 1024; editH = 1024; editSteps = ""
            editWidthText = ""; editHeightText = ""
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.tr("Queue")).font(.fx(16, weight: .bold)).foregroundStyle(Color.fxText)
                Text(headerSubtitle).font(.fx(11.5)).foregroundStyle(Color.fxText3)
            }
            Spacer()
            if vm.queueRunning {
                Button(vm.runStopLabel) { vm.cancel() }
                    .disabled(vm.isStopRequested)
                    .buttonStyle(FxGhostButtonStyle(height: 30, accentText: true))
                    .help(vm.isRenderingRegion
                          ? L10n.tr("Stops at the next safe step. The current Region task and pending tasks stay queued.")
                          : L10n.tr("The current image can't be interrupted — it finishes, then the queue stops; pending tasks are kept (Run all to resume)."))
                    .accessibilityIdentifier("queue.stop")
            } else if vm.queueArmedAfterTraining {
                HStack(spacing: 7) {
                    FxDot(tone: .amber, live: true, size: 7)
                    Text(L10n.tr("Waiting for the training to finish — starts automatically"))
                        .font(.fxMono(11)).foregroundStyle(Color.fxText2)
                }
                Button(L10n.tr("Cancel")) { vm.disarmAfterTraining() }
                    .buttonStyle(FxGhostButtonStyle(height: 30))
                    .help(L10n.tr("Disarm — the queue stays as it is and won't auto-start."))
            } else if !vm.queue.isEmpty {
                Button { vm.clearQueue() } label: { Text(L10n.tr("Clear")) }
                    .buttonStyle(FxGhostButtonStyle(height: 30))
                    .help(L10n.tr("Remove all pending tasks."))
                Button { vm.runAll() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill").font(.system(size: 12))
                        Text(L10n.tr("Run all (\(vm.queue.count))"))
                    }
                }
                .buttonStyle(FxPrimaryButtonStyle(height: 34, fullWidth: false))
                .help(L10n.tr("Generate every task, one after another."))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private var headerSubtitle: String {
        if vm.queueRunning {
            return L10n.tr("Running · image \(min(vm.queueDone + 1, max(vm.queueTotal, 1))) of \(max(vm.queueTotal, 1))")
        }
        if vm.queueArmedAfterTraining {
            return (vm.queue.count == 1
                ? L10n.tr("\(vm.queue.count) task armed — runs after the training")
                : L10n.tr("\(vm.queue.count) tasks armed — runs after the training"))
        }
        if vm.queue.isEmpty { return L10n.tr("No tasks yet") }
        return (vm.queue.count == 1
            ? L10n.tr("\(vm.queue.count) task ready")
            : L10n.tr("\(vm.queue.count) tasks ready"))
    }

    // MARK: Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 40)).foregroundStyle(Color.fxText3.opacity(0.6))
            Text(L10n.tr("Your task list is empty"))
                .font(.fx(15, weight: .semibold)).foregroundStyle(Color.fxText2)
            Text(L10n.tr("On the Generate screen, set up a prompt and press “Add to queue”. Line up several with different prompts, then run them all here.\n\nDuplicate a task to make the same prompt with new seeds."))
                .font(.fx(12.5)).foregroundStyle(Color.fxText3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420).fixedSize(horizontal: false, vertical: true)
            Button { goToGenerate() } label: {
                HStack(spacing: 7) { Image(systemName: "wand.and.stars"); Text(L10n.tr("Go to Generate")) }
            }
            .buttonStyle(FxPrimaryButtonStyle(height: 34, fullWidth: false))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    // MARK: Task card

    @ViewBuilder
    private func taskCard(_ item: GenerateViewModel.QueueItem, index: Int) -> some View {
        if editingID == item.id && item.id != vm.currentItemID {
            editCard(item, index: index)
        } else {
            displayCard(item, index: index)
        }
    }

    private func displayCard(_ item: GenerateViewModel.QueueItem, index: Int) -> some View {
        let isRunning = item.id == vm.currentItemID
        let isUpscale: Bool = { if case .upscale = item.kind { return true } else { return false } }()
        return HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(isRunning ? Color.fxAccent : Color.fxInset).frame(width: 26, height: 26)
                if isRunning {
                    Image(systemName: "bolt.fill").font(.system(size: 11)).foregroundStyle(Color.fxOnAccent)
                } else if isUpscale {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 10)).foregroundStyle(Color.fxText2)
                } else {
                    Text("\(index + 1)").font(.fxMono(11)).foregroundStyle(Color.fxText2)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                if case .upscale(let source, let factor) = item.kind {
                    Text(L10n.tr("Upscale ×\(factor) — \(source.lastPathComponent)"))
                        .font(.fx(12.5)).foregroundStyle(Color.fxText)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        chip("Real-ESRGAN")
                        chip("×\(factor)")
                        if missingSources.contains(source.path) {
                            chip(L10n.tr("source missing")).foregroundStyle(Color.fxDanger)
                        }
                    }
                } else {
                    Text(item.request.prompt.isEmpty ? L10n.tr("(empty prompt)") : item.request.prompt)
                        .font(.fx(12.5)).foregroundStyle(Color.fxText)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        chip(item.request.tier.shortName)
                        if item.request.regionComposition != nil { chip(L10n.tr("Region")) }
                        if let q = item.request.quality, let label = QualityPreset(rawValue: q)?.label { chip(label) }
                        chip("\(item.request.width)×\(item.request.height)")
                        chip(L10n.tr("\(item.request.steps) steps"))
                        chip(seedText(item.request.seed))
                        if !item.request.loras.isEmpty { chip(L10n.tr("LoRA ×\(item.request.loras.count)")) }
                        if !item.referenceImages.isEmpty { chip(L10n.tr("ref ×\(item.referenceImages.count)")) }
                    }
                }
            }
            Spacer(minLength: 4)
            if isRunning {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(isUpscale ? L10n.tr("upscaling…") : (vm.currentStep == 0 ? (vm.renderPhase ?? L10n.tr("rendering…")) : L10n.tr("rendering…")))
                        .font(.fxMono(10.5)).foregroundStyle(Color.fxAccent)
                        .lineLimit(1).frame(maxWidth: 220, alignment: .trailing)
                    if !isUpscale, vm.renderSteps > 0, vm.currentStep > 0 {
                        Text(L10n.tr("step \(vm.currentStep) / \(vm.renderSteps)")
                             + (vm.lastStepSeconds.map { L10n.tr(" · \($0, specifier: "%.1f") s/step") } ?? ""))
                            .font(.fxMono(10.5)).foregroundStyle(Color.fxText2)
                    }
                    if !isUpscale, let eta = vm.etaSeconds, eta > 0 {
                        Text(GenerateView.etaHuman(eta)).font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                    }
                }
            } else {
                actions(item, index: index)
            }
        }
        .padding(12)
        .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(isRunning ? Color.fxAccent.opacity(0.6) : Color.fxBorder, lineWidth: 1))
    }

    private func actions(_ item: GenerateViewModel.QueueItem, index: Int) -> some View {
        HStack(spacing: 8) {
            Button { vm.moveTaskToTop(item.id) } label: { Image(systemName: "chevron.up.to.line") }
                .disabled(index == 0 || vm.queue[index - 1].id == vm.currentItemID)
                .help(L10n.tr("Move to top"))
            Button { vm.moveTask(item.id, up: true) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0 || vm.queue[index - 1].id == vm.currentItemID)
                .help(L10n.tr("Move up"))
            Button { vm.moveTask(item.id, up: false) } label: { Image(systemName: "chevron.down") }
                .disabled(index == vm.queue.count - 1)
                .help(L10n.tr("Move down"))
            if item.kind == .generation {
                Button { if item.request.regionComposition != nil { editingRegion = item } else { beginEdit(item) } } label: { Image(systemName: "pencil") }
                    .help(L10n.tr("Edit this task's prompt, size and seed"))
                Menu {
                    Button(L10n.tr("Duplicate (new seed)")) { vm.duplicateTask(item.id, count: 1, seedMode: .newRandom) }
                    Button(L10n.tr("Duplicate ×3 (new seeds)")) { vm.duplicateTask(item.id, count: 3, seedMode: .newRandom) }
                    Button(L10n.tr("Duplicate ×5 (new seeds)")) { vm.duplicateTask(item.id, count: 5, seedMode: .newRandom) }
                    Button(L10n.tr("Duplicate ×10 (new seeds)")) { vm.duplicateTask(item.id, count: 10, seedMode: .newRandom) }
                    Divider()
                    Button(L10n.tr("Duplicate (same seed)")) { vm.duplicateTask(item.id, count: 1, seedMode: .same) }
                    Button(L10n.tr("Duplicate ×5 (sequential seeds)")) { vm.duplicateTask(item.id, count: 5, seedMode: .sequential) }
                } label: {
                    Image(systemName: "plus.square.on.square")
                }
                .menuStyle(.borderlessButton)
                .frame(width: 30)
                .help(L10n.tr("Duplicate this task — new random seeds give different variants of the same prompt."))
            }
            Button { vm.removeQueued(item.id) } label: { Image(systemName: "xmark") }
                .help(L10n.tr("Remove this task"))
        }
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .foregroundStyle(Color.fxText3)
    }

    // MARK: Inline edit

    private func beginEdit(_ item: GenerateViewModel.QueueItem) {
        editPrompt = item.request.prompt
        editW = ReferenceSize.snap(item.request.width)
        editH = ReferenceSize.snap(item.request.height)
        editWidthText = String(editW)
        editHeightText = String(editH)
        editSeed = item.request.seed.map(String.init) ?? ""
        editSteps = String(item.request.steps)
        editQuality = QualityPreset(rawValue: item.request.quality ?? "") ?? item.request.tier.defaultQuality
        editingID = item.id
    }

    private var editSeedIsInvalid: Bool {
        !editSeed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            GenerateViewModel.seedDigits(editSeed).flatMap(UInt64.init) == nil
    }

    private func saveEdit(_ item: GenerateViewModel.QueueItem) {
        // Save may be clicked while a dimension still owns keyboard focus.
        editW = ReferenceSize.committed(editWidthText, previous: editW)
        editH = ReferenceSize.committed(editHeightText, previous: editH)
        editWidthText = String(editW); editHeightText = String(editH)
        guard !editSeedIsInvalid else { return }
        let seed = GenerateViewModel.seedDigits(editSeed).flatMap(UInt64.init)
        let steps = Int(editSteps.filter(\.isNumber)) ?? item.request.steps
        vm.updateTask(item.id, prompt: editPrompt, width: editW, height: editH, seed: seed, steps: steps, quality: editQuality)
        editingID = nil
    }

    private func editCard(_ item: GenerateViewModel.QueueItem, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("Editing task \(index + 1)"))
                .font(.fx(11, weight: .semibold)).foregroundStyle(Color.fxText3)
            TextField(L10n.tr("Prompt"), text: $editPrompt, axis: .vertical)
                .textFieldStyle(.plain).font(.fx(12.5)).foregroundStyle(Color.fxText)
                .lineLimit(1...4)
                .padding(8)
                .background(Color.fxBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
            HStack(spacing: 8) {
                dimensionEditField(L10n.tr("Width"), value: $editW, text: $editWidthText)
                dimensionEditField(L10n.tr("Height"), value: $editH, text: $editHeightText)
                editField(L10n.tr("Steps"), text: $editSteps, width: 56)
                qualityEditMenu(item)
                editField(L10n.tr("Seed"), text: $editSeed, width: 120, placeholder: L10n.tr("random"))
                Spacer(minLength: 8)
                Button(L10n.tr("Cancel")) { editingID = nil }
                    .buttonStyle(FxGhostButtonStyle(height: 28))
                Button(L10n.tr("Save")) { saveEdit(item) }
                    .buttonStyle(FxPrimaryButtonStyle(height: 28, fullWidth: false))
                    .disabled(editSeedIsInvalid)
            }
            if editSeedIsInvalid { Text(L10n.tr("Invalid seed")).font(.fx(10.5)).foregroundStyle(Color.fxDanger) }
        }
        .padding(12)
        .background(Color.fxInset, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.fxAccent.opacity(0.6), lineWidth: 1))
    }

    private func editField(_ label: String, text: Binding<String>, width: CGFloat, placeholder: String = "") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.fxMono(9)).foregroundStyle(Color.fxText3)
            TextField(placeholder, text: text)
                .accessibilityLabel(label)
                .textFieldStyle(.plain).font(.fxMono(11)).foregroundStyle(Color.fxText)
                .padding(.vertical, 5).padding(.horizontal, 8)
                .frame(width: width)
                .background(Color.fxBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        }
    }

    private func dimensionEditField(_ label: String, value: Binding<Int>, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.fxMono(9)).foregroundStyle(Color.fxText3)
            FxDimensionField(label: label, value: value, text: text)
                .padding(.vertical, 5).padding(.horizontal, 8)
                .frame(width: 80)
                .background(Color.fxBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        }
    }

    private func qualityEditMenu(_ item: GenerateViewModel.QueueItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(L10n.tr("Quality")).font(.fxMono(9)).foregroundStyle(Color.fxText3)
            Menu {
                ForEach(item.request.tier.qualityPresets) { q in
                    Button {
                        editQuality = q
                    } label: {
                        if editQuality == q { Label(q.label, systemImage: "checkmark") } else { Text(q.label) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(editQuality.label).font(.fxMono(11)).foregroundStyle(Color.fxText)
                    Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(Color.fxText3)
                }
                .padding(.vertical, 5).padding(.horizontal, 8)
                .background(Color.fxBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
        }
    }

    private func chip(_ s: String) -> some View {
        Text(s).font(.fxMono(10)).foregroundStyle(Color.fxText3)
            .padding(.vertical, 2).padding(.horizontal, 7)
            .background(Color.fxBg, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.fxBorder, lineWidth: 1))
    }

    private func seedText(_ seed: UInt64?) -> String {
        guard let s = seed else { return L10n.tr("random") }
        let str = String(s)
        return str.count > 8 ? L10n.tr("seed \(str.prefix(6))…") : L10n.tr("seed \(str)")
    }
}
