import SwiftUI
import AppKit

/// Root window: custom titlebar + sidebar + detail + bottom telemetry status bar.
struct ContentView: View {
    @Bindable var generateVM: GenerateViewModel
    @Bindable var galleryVM: GalleryViewModel
    @Bindable var modelsVM: ModelsViewModel
    @Bindable var loraVM: LoRAViewModel
    @Bindable var trainingVM: TrainingViewModel
    @Bindable var systemVM: SystemViewModel
    @Bindable var telemetry: TelemetryService
    @Bindable var sessionStats: SessionStats

    @State private var section: AppSection = .generate
    @AppStorage("sidebarVisible", store: AppRuntime.defaults) private var sidebarVisible = true
    @AppStorage("railVisible", store: AppRuntime.defaults) private var railVisible = true   // Generate telemetry column: shown on first launch; the title-bar toggle hides it and the choice persists
    @State private var showTutorial = false
    @State private var editorModelsRequest = 0
    @State private var showWhatsNew = false
    @State private var whatsNewSince = "0"   // captured BEFORE marking the version seen
    @State private var updateAvailable: UpdateService.UpdateInfo?
    // Live telemetry runs only while this window is visible in the active app.
    @State private var windowVisible = false
    @State private var appActive = NSApplication.shared.isActive

    // UserDefaults keys used from several places below — named once so a typo can't silently
    // fork the tutorial/What's-New state into two keys.
    private static let lastSeenWhatsNewVersionKey = "lastSeenWhatsNewVersion"
    private static let hasSeenTutorialKey = "hasSeenTutorial"

    var body: some View {
        GeometryReader { viewport in
            VStack(spacing: 0) {
                FxTitleBar(section: section.title, sidebarVisible: $sidebarVisible,
                           compact: WorkspaceLayout.compactSidebar(width: viewport.size.width)) {
                    titleBarTrailing(wide: viewport.size.width >= 1500,
                                     railFits: Self.railFits(windowWidth: viewport.size.width, sidebarVisible: sidebarVisible,
                                                             compactWorkspace: AppAppearance.shared.compactWorkspace))
                }

                HStack(spacing: 0) {
                    if sidebarVisible {
                        FxSidebar(section: $section, compact: WorkspaceLayout.compactSidebar(width: viewport.size.width), tail: sidebarTail)
                            .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .fxPageBackground()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                FxStatusBar(version: AppVersion.current) { statusTrailing }
            }
        }
        .fxPageBackground()
        // Read the activation state whenever visibility is reported: an activation posted before
        // this view subscribed must not leave sampling off until the next switch.
        .background(RenderWindowVisibility { windowVisible = $0; appActive = NSApplication.shared.isActive })
        .onAppear { appActive = NSApplication.shared.isActive }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in appActive = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in appActive = false }
        .onChange(of: windowVisible && appActive) { _, shown in telemetry.setSampling(shown) }
        .task {
            galleryVM.reload()
            loraVM.reload()
            if !AppRuntime.defaults.bool(forKey: Self.hasSeenTutorialKey) {
                showTutorial = true
                // Fresh install: the tour already covers everything — nothing is "new".
                AppRuntime.defaults.set(AppVersion.current, forKey: Self.lastSeenWhatsNewVersionKey)
            } else if AppRuntime.defaults.string(forKey: Self.lastSeenWhatsNewVersionKey) != AppVersion.current {
                whatsNewSince = AppRuntime.defaults.string(forKey: Self.lastSeenWhatsNewVersionKey) ?? "0"
                showWhatsNew = true
                // Mark seen as soon as it is shown, so quitting before dismissing the sheet
                // does not re-show "What's new" on every launch.
                AppRuntime.defaults.set(AppVersion.current, forKey: Self.lastSeenWhatsNewVersionKey)
            }
            if let info = await UpdateService.checkIfDue() {
                updateAvailable = info
            }
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewView(since: whatsNewSince, onClose: { showWhatsNew = false })
        }
        .sheet(isPresented: $showTutorial, onDismiss: {
            AppRuntime.defaults.set(true, forKey: Self.hasSeenTutorialKey)
            // The tutorial checkbox may have just opted in to update checks; the
            // service's own guards make this a no-op when it didn't.
            Task {
                if let info = await UpdateService.checkIfDue() {
                    updateAvailable = info
                }
            }
        }) {
            TutorialView(onClose: { showTutorial = false })
        }
        // Keep the editor and its Stop control alive when the main window
        // changes sidebar tabs. Its session owns selection/history independently.
        // Open Models leaves the editor open behind the main window, on the card of the tier the
        // edit uses (Precision and sources stay as they are); returning re-checks its parts.
        .imageWorkspaceWindow(item: $generateVM.imageEditor, title: L10n.tr("Edit image"),
                              autosaveName: "imageEditor.windowFrame",
                              canClose: { generateVM.imageEditor.map { !$0.busy && !$0.selecting } ?? true },
                              raiseSource: editorModelsRequest,
                              onBecomeKey: { generateVM.refreshImageEditAvailability() }) { session in
            ImageEditorView(vm: generateVM, session: session, modelSetup: modelsVM.setup,
                            openModels: {
                                modelsVM.setup.tier = session.replacementTier
                                section = .models
                                editorModelsRequest += 1
                            })
        }
        .onChange(of: generateVM.lastSavedURL) { _, _ in galleryVM.reload() }
        // The queue path toggles lastSavedURL nil→URL→nil within one MainActor run, so the
        // canvas-only signal above never fires per queued image; a monotonic counter does.
        .onChange(of: generateVM.savedImageCount) { _, _ in galleryVM.reload() }
        // The header chip is the app's only chrome-level model indicator — re-sync it
        // from the engine on tab switches so Models/System unloads can't leave it stale.
        .onChange(of: section) { _, _ in Task { await generateVM.syncModelState() } }
    }

    // MARK: Title bar trailing group: update pill, live progress, model chip, rail toggle
    /// The Generate rail's own test (GenerateView.classicWorkspace), on the width the detail
    /// area gets beside the sidebar, so the toggle shows exactly when the rail can.
    static func railFits(windowWidth: CGFloat, sidebarVisible: Bool, compactWorkspace: Bool) -> Bool {
        let sidebar: CGFloat = sidebarVisible ? (WorkspaceLayout.compactSidebar(width: windowWidth) ? 62 : 206) : 0
        let detail = windowWidth - sidebar
        return !WorkspaceLayout.compactGenerate(width: detail, preferred: compactWorkspace)
            && WorkspaceLayout.inlineTelemetry(width: detail)
    }

    @ViewBuilder private func titleBarTrailing(wide: Bool, railFits: Bool) -> some View {
        if let update = updateAvailable {
            FxUpdatePill(version: update.version) {
                NSWorkspace.shared.open(update.url)
            }
            .contextMenu {
                Button(L10n.tr("Skip this version")) {
                    UpdateService.dismiss(version: update.version)
                    updateAvailable = nil
                }
            }
        }
        if generateVM.isBusy && wide {
            HStack(spacing: 6) {
                FxDot(tone: .amber, live: true, size: 7)
                Text(busyLine).font(.fxMono(11)).foregroundStyle(Color.fxHdrMuted)
            }
            .padding(.trailing, 4)
            .help(L10n.tr("Live render progress — the time left is an estimate based on completed steps."))
        }
        FxModelChip(name: generateVM.tier.shortName, state: generateVM.modelStateText)
            .help(GenerateViewModel.modelStateHelp)
        // The telemetry rail exists only on the Generate screen, so its toggle is shown only there.
        if section == .generate && railFits {
            FxPanelToggle(icon: "sidebar.right", active: railVisible, help: L10n.tr("Show or hide the telemetry side panel.")) {
                withAnimation(.easeInOut(duration: 0.18)) { railVisible.toggle() }
            }
        }
    }

    private var busyLine: String {
        let pct = Int((generateVM.progress * 100).rounded())
        if let eta = generateVM.etaSeconds, eta > 1 {
            let m = Int(eta / 60)
            return m >= 1 ? L10n.tr("rendering · \(pct)% · ~\(m + 1) min left")
                          : L10n.tr("rendering · \(pct)% · \(Int(eta))s left")
        }
        return generateVM.progress > 0 ? L10n.tr("rendering · \(pct)%") : (generateVM.renderPhase ?? L10n.tr("warming up…"))
    }

    @ViewBuilder private var detail: some View {
        switch section {
        case .generate: GenerateView(vm: generateVM, telemetry: telemetry, railVisible: railVisible,
                                     openModels: { section = .models },
                                     modelSetup: modelsVM.setup,
                                     openQueue: { section = .queue })
        case .library:  LibraryView(vm: generateVM, goToGenerate: { section = .generate },
                                    openQueue: { section = .queue })
        case .queue:    QueueView(vm: generateVM, goToGenerate: { section = .generate })
        case .gallery:  GalleryView(vm: galleryVM, onRemix: { gen in
                            Task { await generateVM.applyRecipe(gen) }
                            section = .generate
                        }, onEdit: { gen in
                            generateVM.openImageEditor(gen)
                            section = .generate
                        }, onDescribe: { try await generateVM.describeForArchive(imageURL: $0) },
                           onQueueUpscales: { urls, factor in
                            generateVM.enqueueUpscales(urls, factor: factor)
                            section = .queue   // show the tasks lining up / running
                        })
        case .models:   ModelsView(vm: modelsVM, onUse: { section = .generate })
        case .lora:     LoRAView(vm: loraVM, galleryVM: galleryVM,
                                 onShowRenders: { name in
                                     galleryVM.clearFilters()
                                     galleryVM.filterLoRA = name
                                     section = .gallery
                                 })
        case .training: TrainingView(vm: trainingVM)
        case .system:   SystemView(vm: systemVM, stats: sessionStats)
        case .help:     HelpView(onShowTutorial: { showTutorial = true },
                                 onShowWhatsNew: { whatsNewSince = AppVersion.current; showWhatsNew = true })   // show only the current release, not the whole changelog
        }
    }

    // MARK: Sidebar trailing accessories
    private func sidebarTail(_ s: AppSection) -> AnyView? {
        switch s {
        case .generate:
            // Activity indicator only: an idle dot would carry no information.
            return generateVM.isBusy ? AnyView(FxDot(tone: .amber, live: true)) : nil
        case .queue:
            let n = generateVM.queue.count
            if generateVM.queueRunning {
                return AnyView(HStack(spacing: 5) { FxDot(tone: .amber, live: true); tailText("\(n)") })
            }
            return n > 0 ? AnyView(tailText("\(n)")) : nil
        case .gallery:
            let n = galleryVM.generations.count
            return n > 0 ? AnyView(tailText("\(n)")) : nil
        case .training:
            // A live dot while a training or a caption batch runs (plus any queued count);
            // otherwise just the queued count. A caption batch can run for a long time with the
            // workshop editor closed, so it needs a live indicator here too.
            let queued = trainingVM.queue.count
            if trainingVM.activeRunID != nil || trainingVM.captioning {
                return AnyView(HStack(spacing: 5) {
                    FxDot(tone: .amber, live: true)
                    if queued > 0 { tailText("\(queued)") }
                })
            }
            return queued > 0 ? AnyView(tailText("\(queued)")) : nil
        case .system:
            // Read inside the leaf, so a telemetry sample doesn't re-render the whole sidebar.
            return AnyView(TelemetryReader(telemetry: telemetry) { s in tailText("\(Int(s.cpuPercent.rounded()))%") })
        default:
            return nil
        }
    }
    private func tailText(_ t: String) -> some View {
        Text(t).font(.fxMono(10)).foregroundStyle(Color.fxText3)
    }

    // MARK: Bottom status bar telemetry (same on every view)
    @ViewBuilder private var statusTrailing: some View {
        let s = telemetry.snapshot
        if let warn = telemetry.healthWarning {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                Text(warn)
            }
            .font(.fxMono(11)).lineLimit(1)
            .foregroundStyle(Color.fxDanger)
            .help(L10n.tr("Memory is spilling into swap and the swap file is eating the disk — left unchecked, swap can fill the disk and freeze the machine. Finish or stop the current task, then quit and relaunch the app to release the memory."))
        }
        FxStat(label: "CPU", value: "\(Int(s.cpuPercent.rounded()))%")
            .help(L10n.tr("Live CPU load."))
        FxStat(label: "GPU", value: "\(Int(s.gpuPercent.rounded()))%")
            .help(L10n.tr("Live GPU utilization."))
        FxStat(label: "RAM", value: ramPair(s))
            .help(L10n.tr("Memory in use across the whole Mac / total installed — not just this app."))
        FxStat(label: "MLX", value: ByteFormat.memory(s.mlxActiveBytes, locale: L10n.locale), accent: true)
            .help(L10n.tr("Active MLX tensors: model weights and working buffers. This overlaps with process memory; it is not an additional amount to add to RAM usage."))
    }

    /// "9.3 / 32 GiB" — drops the used-side unit when both sides share it.
    private func ramPair(_ s: TelemetrySnapshot) -> String {
        let used = ByteFormat.memory(s.systemUsedBytes, locale: L10n.locale)
        let total = ByteFormat.memory(s.systemTotalBytes, locale: L10n.locale)
        if let unit = total.split(separator: " ").last, used.hasSuffix(" \(unit)") {
            return "\(used.dropLast(unit.count + 1)) / \(total)"
        }
        return "\(used) / \(total)"
    }
}
