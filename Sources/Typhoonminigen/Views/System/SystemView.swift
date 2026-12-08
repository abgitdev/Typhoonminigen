import SwiftUI

struct SystemView: View {
    @Bindable var vm: SystemViewModel
    let stats: SessionStats

    @State private var updateCheckEnabled = UpdateService.isEnabled
    @State private var confirmRemoveAll = false

    private let columns = [GridItem(.adaptive(minimum: 190), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                AppearanceSettingsView(appearance: .shared)
                LanguageSettingsView(preferences: L10n.preferences)

                let s = vm.telemetry.snapshot
                LazyVGrid(columns: columns, spacing: 12) {
                    SysStat(icon: "cpu", name: "CPU",
                            big: "\(Int(s.cpuPercent.rounded()))%",
                            sub: L10n.tr("\(s.cpuCoreCount) cores"),
                            spark: vm.telemetry.cpuHistory, sparkColor: .fxAccent)
                        .help(L10n.tr("Processor load right now — the sparkline shows recent history."))
                    SysStat(icon: "memorychip", name: L10n.tr("App memory"),
                            big: s.appFootprintBytes > 0 ? ByteFormat.memory(s.appFootprintBytes, locale: L10n.locale) : L10n.tr("Unavailable"),
                            sub: L10n.tr("\(ByteFormat.memory(s.systemTotalBytes, locale: L10n.locale)) installed"),
                            spark: vm.telemetry.appMemHistory, sparkColor: .fxOk,
                            meter: Meter.fraction(Double(s.appFootprintBytes), Double(s.systemTotalBytes)), meterOk: true)
                        .help(L10n.tr("Measured process footprint, including model tensors and other app memory. Installed RAM is shared with macOS and other apps; it is not free memory."))
                    SysStat(icon: "cpu.fill", name: "GPU",
                            big: s.gpuName,
                            sub: s.gpuCoreCount > 0 ? L10n.tr("\(s.gpuCoreCount) cores · Metal") : "Metal",
                            spark: vm.telemetry.gpuHistory, sparkColor: .fxAccent,
                            liveDot: true)
                        .help(L10n.tr("The Apple GPU that renders images via Metal — utilization history in the sparkline."))
                    SysStat(icon: "bolt.fill", name: L10n.tr("MLX active"),
                            big: ByteFormat.memory(s.mlxActiveBytes, locale: L10n.locale),
                            sub: L10n.tr("peak \(ByteFormat.memory(s.mlxPeakBytes, locale: L10n.locale)) · cache \(ByteFormat.memory(s.mlxCacheBytes, locale: L10n.locale))"),
                            spark: vm.telemetry.mlxHistory, sparkColor: .fxAccent)
                        .help(L10n.tr("MLX tensor allocations, not the whole app. Cache is a reusable pool. Peak is the MLX high-water mark since its last reset, not this image's peak. These values overlap with process memory; do not add them together."))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.tr("Memory measurements")).font(.fx(13, weight: .semibold))
                    Text(L10n.tr("System swap: \(ByteFormat.memory(s.swapUsedBytes, locale: L10n.locale)). Swap belongs to the whole Mac, not just this app."))
                    Text(L10n.tr("Model recommendations and training budgets are estimates. Actual usage depends on resolution, references, precision, LoRA rank, batch size, dataset and validation. A reusable cache alone does not indicate a leak."))
                }
                .font(.fx(12)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: false, vertical: true).fxCard(padding: 14)

                SysStat(icon: "externaldrive", name: L10n.tr("Disk free"),
                        big: ByteFormat.string(s.diskFreeBytes, locale: L10n.locale),
                        sub: L10n.tr("of \(ByteFormat.string(s.diskTotalBytes, locale: L10n.locale))"),
                        meter: Meter.fraction(Double(s.diskTotalBytes - s.diskFreeBytes), Double(s.diskTotalBytes)),
                        meterOk: false)
                    .help(L10n.tr("Free disk space — Klein 4B needs ~8 GB on disk, Klein 9B ~26 GB."))

                maintenance
                updateCheckRow
                logsPanel
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fxPageBackground()
        .task { vm.onAppear() }
    }

    private var header: some View {
        FxFlowLayout(spacing: 10) {
            SectionTitle(text: L10n.tr("System"))
            Text("\(vm.telemetry.snapshot.gpuName) · \(osVersion)")
                .font(.fx(12)).foregroundStyle(Color.fxText3)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                HStack(spacing: 7) {
                    FxDot(tone: .ok)
                    Text(L10n.tr("uptime \(stats.uptimeString(now: ctx.date)) · generations \(stats.generationCount)"))
                }
                .font(.fxMono(11)).foregroundStyle(Color.fxText3)
            }
            .help(L10n.tr("This session only — time since launch and renders completed. Resets when the app quits."))
        }
    }

    private var maintenance: some View {
        FxFlowLayout(spacing: 10) {
            Text(L10n.tr("MAINTENANCE")).font(.fx(11, weight: .semibold)).tracking(0.5).foregroundStyle(Color.fxText3)
            Button(L10n.tr("Unload model")) { vm.freeMemory() }.buttonStyle(FxSecondaryButtonStyle(height: 32))
                .help(L10n.tr("Free the model from RAM — it stays on disk and reloads on the next render (~50 s extra)."))
            Button(L10n.tr("Clear cache")) { vm.clearCaches() }.buttonStyle(FxSecondaryButtonStyle(height: 32))
                .help(L10n.tr("Delete current and older versions' app-owned caches and gallery thumbnails, then free the MLX buffer pool."))
            Button(L10n.tr("Clear logs")) { vm.clearLogs() }.buttonStyle(FxSecondaryButtonStyle(height: 32))
                .help(L10n.tr("Empty current and older versions' app logs, including rotated files and the Logs panel."))
            Button(L10n.tr("Repair library")) { vm.repairLibrary() }.buttonStyle(FxSecondaryButtonStyle(height: 32))
                .help(L10n.tr("Sync the gallery with the Images folder: files you moved in by hand are re-adopted with their full recipe (from the PNG itself), records whose file was deleted in Finder are removed, and unreadable strays go to a Quarantine folder — nothing is ever deleted."))
            Button(L10n.tr("Remove all data…")) { confirmRemoveAll = true }
                .buttonStyle(FxSecondaryButtonStyle(height: 32, accentText: true))
                .help(L10n.tr("Delete current and older local libraries, migration archives, private caches, logs, settings and credential. External model originals and exported copies outside app storage are kept."))
                .confirmationDialog(L10n.tr("Remove all models & data?"), isPresented: $confirmRemoveAll, titleVisibility: .visible) {
                    Button(L10n.tr("Remove everything"), role: .destructive) { vm.removeAllData() }
                    Button(L10n.tr("Cancel"), role: .cancel) {}
                } message: {
                    Text(L10n.tr("Permanently deletes current and older local libraries, models, gallery images, LoRAs, presets, training data, migration archives and staging copies, private caches, logs, settings and credential — no Trash. Close other copies of Typhoonminigen first. The clipboard is also cleared. External model originals, shared caches and exported copies outside app storage are kept. The app itself stays installed."))
                }
        }
        .padding(.top, 2)
        .overlay(alignment: .bottomLeading) {
            if let msg = vm.lastAction {
                Text(msg.text).font(.fx(11))
                    .foregroundStyle(msg.isError ? Color.fxDanger : Color.fxText3)
                    .offset(y: 20)
            }
        }
    }

    // .padding(.top, 14) keeps clear of the maintenance lastAction message (overlay, y+20).
    private var updateCheckRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                updateCheckEnabled.toggle()
                UpdateService.setEnabled(updateCheckEnabled)
            } label: {
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(updateCheckEnabled ? Color.fxAccent : Color.fxInset)
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(updateCheckEnabled ? Color.fxAccent : Color.fxBorderStrong, lineWidth: 1))
                        .overlay {
                            if updateCheckEnabled {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(Color.fxOnAccent)
                            }
                        }
                        .frame(width: 16, height: 16)
                    Text(L10n.tr("Check for updates on launch"))
                        .font(.fx(12.5)).foregroundColor(.fxText2)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.tr("Off by default. When on, the app asks GitHub on launch (at most once an hour) whether a newer release exists; a found update shows as a pill in the header. No account, no tracking — turn it off any time."))
            Text(L10n.tr("Asks api.github.com for the latest release on launch — nothing else is sent, at most once an hour."))
                .font(.fx(11)).foregroundStyle(Color.fxText3)
                .padding(.leading, 25)
        }
        .padding(.top, 14)
    }

    private var logsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FxDot(tone: .amber, size: 7)
                Text(L10n.tr("Logs")).font(.fx(11)).foregroundStyle(Color.fxText3)
                Spacer()
                Text(L10n.tr("last \(min(vm.logLines.count, 12))")).font(.fxMono(11)).foregroundStyle(Color.fxText3)
            }
            .help(L10n.tr("Up to 12 entries from this session, newest first. “Clear logs” above also empties the log file."))
            if vm.logLines.isEmpty {
                Text(L10n.tr("No logs yet.")).font(.fxMono(11)).foregroundStyle(Color.fxText3)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    // A snapshot taken when the screen opens, not a live feed: no "now" marker.
                    ForEach(Array(vm.logLines.prefix(12).enumerated()), id: \.offset) { _, line in
                        HStack(spacing: 8) {
                            Text(line)
                                .font(.fxMono(11))
                                .foregroundStyle(logColor(line))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 12).padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.fxLogBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        .padding(.top, 14)
    }

    private func logColor(_ line: String) -> Color {
        if line.localizedCaseInsensitiveContains("error") || line.localizedCaseInsensitiveContains("failed") { return .fxDanger }
        if line.localizedCaseInsensitiveContains("done") { return .fxOk }
        return .fxText2
    }

    private var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let names = [26: "Tahoe", 15: "Sequoia", 14: "Sonoma"]
        let base = v.minorVersion > 0 ? L10n.tr("macOS \(v.majorVersion).\(v.minorVersion)") : L10n.tr("macOS \(v.majorVersion)")
        if let name = names[v.majorVersion] { return "\(base) \(name)" }
        return base
    }
}

private struct SysStat: View {
    let icon: String
    let name: String
    let big: String
    let sub: String
    var spark: [Double]? = nil
    var sparkColor: Color = .fxAccent
    var meter: Double? = nil
    var meterOk: Bool = false
    var liveDot: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 13)).foregroundStyle(Color.fxText3)
                Text(name).font(.fx(11.5)).foregroundStyle(Color.fxText3).lineLimit(1)
                Spacer(minLength: 0)
                if liveDot { FxDot(tone: .ok, size: 7) }
            }
            Text(big).font(.fxMono(21, weight: .bold)).foregroundStyle(Color.fxText)
                .lineLimit(1).minimumScaleFactor(0.6)
            if let spark { Sparkline(data: spark, color: sparkColor).frame(height: 28) }
            if let meter { Meter(value: meter, ok: meterOk) }
            Spacer(minLength: 4)
            Text(sub).font(.fxMono(11)).foregroundStyle(Color.fxText3).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 13).padding(.horizontal, 14)
        .background(Color.fxPanel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 10, x: 0, y: 6)
    }
}
