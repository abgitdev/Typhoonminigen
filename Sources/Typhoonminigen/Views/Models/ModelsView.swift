import SwiftUI
import AppKit

struct ModelsView: View {
    @Bindable var vm: ModelsViewModel
    var onUse: (() -> Void)? = nil
    var body: some View {
        ModelSetupContent(setup: vm.setup, token: $vm.hfToken, tokenSaved: vm.tokenSaved,
                          saveToken: {
                              vm.persistToken()
                              vm.setup.message = vm.lastAction?.text
                              vm.setup.isError = vm.lastAction?.isError ?? false
                          })
            .task { vm.setup.refresh() }
            .onChange(of: vm.setup.useCount) { _, _ in onUse?() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in vm.setup.refresh() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in vm.setup.refresh() }
    }
}

/// Kept separate from account/engine startup so the real screen can be exercised with isolated stores.
struct ModelSetupContent: View {
    @Bindable var setup: ModelSetupController
    @Binding var token: String
    var tokenSaved: Bool
    var saveToken: () -> Void
    @State var showsAdvanced = false
    @State private var removing: ModelArtifactStatus?
    @State private var deletingFiles = false
    @State private var forgettingAbsent = false
    @State private var profileName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle(text: L10n.tr("Models"))
                        Text(L10n.tr("Choose a model. We prepare only the files it needs."))
                            .font(.fx(12)).foregroundStyle(Color.fxText2)
                    }
                    Spacer()
                    Button { setup.refresh() } label: { Image(systemName: "arrow.clockwise") }
                        .help(L10n.tr("Check connected models again"))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 235), spacing: 12)], spacing: 12) {
                    family(.klein4B, title: "Klein 4B", detail: L10n.tr("Everyday images · lower memory use"), memory: L10n.tr("From 8 GB RAM"))
                    family(.klein9B, title: "Klein 9B", detail: L10n.tr("More detail · larger model"), memory: L10n.tr("32 GB Mac recommended"))
                }
                if let message = setup.message {
                    Label(message, systemImage: setup.isError ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.fx(12)).foregroundStyle(setup.isError ? Color.fxDanger : Color.fxOk)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if setup.needsDownloadFolder {
                        Button(L10n.tr("Choose folder…")) { setup.chooseDestination() }
                    }
                    if let kept = setup.keptDownloads, kept.message == message {
                        Button(L10n.tr("Show in Finder")) { setup.showKeptDownloads() }
                    }
                }
                preparation
                optionalFeatures
                advanced
                if !setup.visibleJobs.isEmpty { downloads }
            }
            .padding(20).frame(maxWidth: 980, alignment: .leading).frame(maxWidth: .infinity)
        }
        .foregroundStyle(Color.fxText).fxPageBackground()
        .modelFolderSearch(setup, at: .models)
        .confirmationDialog(removalTitle, isPresented: Binding(get: { forgettingAbsent || removing != nil || setup.discardConfirmation != nil },
            set: { if !$0 { forgettingAbsent = false; removing = nil; setup.discardConfirmation = nil } }), titleVisibility: .visible) {
            if let confirmation = setup.discardConfirmation {
                if confirmation.keepsFiles {
                    Button(L10n.tr("Remove from list")) { setup.discard(confirmation); setup.discardConfirmation = nil }
                } else {
                    Button(L10n.tr("Discard download"), role: .destructive) {
                        setup.discard(confirmation); setup.discardConfirmation = nil
                    }
                }
            } else if forgettingAbsent {
                Button(L10n.tr("Remove from list")) { setup.forgetAbsentConnections(); forgettingAbsent = false }
            } else if let source = removing {
                if deletingFiles {
                    Button(L10n.tr("Delete files"), role: .destructive) { setup.deleteFiles(source); removing = nil }
                } else {
                    Button(L10n.tr("Remove connection"), role: .destructive) { setup.forget(source); removing = nil }
                }
            }
            Button(L10n.tr("Cancel"), role: .cancel) { forgettingAbsent = false; removing = nil; setup.discardConfirmation = nil }
        } message: {
            if let confirmation = setup.discardConfirmation {
                if confirmation.checkIncomplete {
                    Text(L10n.tr("The download will be removed from the list. Its files may stay on the disk."))
                } else if confirmation.keepsFiles {
                    Text(L10n.tr("The download will be removed from the list. Its files (\(bytes(confirmation.keptBytes))) stay on the disk."))
                } else {
                    let job = confirmation.job
                    Text(L10n.tr("The partial files for \(job.component.displayName) (up to \(bytes(job.totalBytes))) will be permanently deleted. You can start the download again later."))
                }
            } else if let source = removing, deletingFiles {
                Text(L10n.tr("The app-downloaded or copied files for \(source.record.component.displayName) (\(bytes(setup.ownedBytes(for: source)))) will be permanently deleted. This cannot be undone. Queued renders that use this model will not run."))
            } else if forgettingAbsent {
                Text(L10n.tr("No files will be deleted."))
            } else {
                Text(L10n.tr("Original files are kept. Queued renders that use this source will need it reconnected."))
            }
        }
    }

    private var removalTitle: String {
        if setup.discardConfirmation != nil { return L10n.tr("Discard this download?") }
        if deletingFiles { return L10n.tr("Delete this model's files?") }
        // The count sits in parentheses so the sentence needs no plural form in any language.
        if forgettingAbsent { return L10n.tr("Remove connections to folders that no longer exist (\(setup.absentConnectionIDs.count))?") }
        return L10n.tr("Remove this connection?")
    }

    private func family(_ tier: ModelTier, title: String, detail: String, memory: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { setup.tier = tier } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(title).font(.fx(18, weight: .semibold))
                        Spacer()
                        Image(systemName: setup.tier == tier ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(setup.tier == tier ? Color.fxAccent : Color.fxText3)
                    }
                    Text(detail).font(.fx(12)).foregroundStyle(Color.fxText2)
                    HStack {
                        Text(setup.status(for: tier)).font(.fx(11, weight: .semibold))
                        Spacer()
                        Text(memory).font(.fx(10)).foregroundStyle(Color.fxText3)
                    }
                    if tier == .klein9B { Text(L10n.tr("Non-commercial license")).font(.fx(10)).foregroundStyle(Color.fxText3) }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(setup.tier == tier ? .isSelected : [])
            // Edit advice only on a card that can generate; the page's one Find button is in
            // Prepare your model.
            if setup.loaded, !setup.checking, setup.generationMissing(for: tier).isEmpty {
                let parts = setup.editingMissing(for: tier)
                if !parts.isEmpty {
                    Text(ModelSetupCatalog.editingNeedsText(parts))
                        .font(.fx(11)).foregroundStyle(Color.fxWarning).fixedSize(horizontal: false, vertical: true)
                    ForEach(parts, id: \.self) { part in
                        if setup.canDownloadPart(part) { ModelPartDownloadButton(setup: setup, part: part) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 100, alignment: .top)
        .fxCard(padding: 16)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(setup.tier == tier ? Color.fxAccent : Color.clear, lineWidth: 1.5))
    }

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.tr("Prepare your model")).font(.fx(15, weight: .semibold))
                Spacer()
            }
            FindModelFolderButton(setup: setup, location: .models)
            profiles
            ForEach(setup.generationComponents, id: \.self) { component in componentChoice(component) }
            if !setup.missing.isEmpty && setup.loaded && !setup.checking { destination }
            ForEach(setup.unavailable.filter { !setup.generationComponents.contains($0.record.component) }) { source in
                VStack(alignment: .leading, spacing: 6) {
                    Label(source.record.component.displayName, systemImage: "externaldrive.badge.exclamationmark")
                        .font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxDanger)
                    sourceRecovery(source)
                }
            }
            if setup.needsToken && setup.loaded && !setup.checking {
                tokenEditor
                ForEach(setup.gatedDownloads, id: \.self) { component in
                    Link(L10n.tr("Review access for \(component.displayName)"), destination: URL(string: "https://huggingface.co/" + component.repo)!)
                        .font(.fx(11))
                }
            }
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(setup.checking || !setup.loaded ? L10n.tr("Checking files…") : !setup.unavailable.isEmpty ? L10n.tr("Reconnect the unavailable components") : setup.missing.isEmpty ? setup.status(for: setup.tier) : L10n.tr("About \(bytes(setup.missingBytes)) to download"))
                        .font(.fx(13, weight: .semibold))
                    Text(L10n.tr("Existing files and shared components are reused."))
                        .font(.fx(11)).foregroundStyle(Color.fxText3)
                }
                Spacer(minLength: 12)
                if setup.ready || setup.missing.isEmpty {
                    Button(L10n.tr("Use this model")) { setup.useModel() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!setup.ready || setup.importing || setup.scanning || setup.removingFiles || setup.verifyingSourceID != nil)
                }
                if !setup.missing.isEmpty {
                    Button(setup.preparing ? L10n.tr("Preparing…") : L10n.tr("Download missing files")) { setup.downloadMissing() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!setup.loaded || setup.checking || setup.preparing || setup.importing || setup.scanning || setup.destination == nil || !setup.unavailable.isEmpty || setup.missing.allSatisfy { component in setup.visibleJobs.contains { $0.component == component } })
                }
            }
        }.fxCard(padding: 18)
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L10n.tr("Model profile"), selection: Binding(get: { setup.selectedProfileID }, set: { setup.selectProfile($0) })) {
                Text(L10n.tr("Custom selection")).tag("")
                ForEach(setup.availableProfiles) { profile in Text(profile.name).tag(profile.id) }
            }.disabled(setup.busy)
            if setup.selected(setup.generationComponents[1])?.record.provenance?.kind == .uncensored {
                Label(L10n.tr("Experimental · ponpoke uncensored text encoder"), systemImage: "flask")
                    .font(.fx(11, weight: .semibold)).foregroundStyle(Color.fxWarning)
                Text(L10n.tr("Uses ponpoke’s modified Qwen3 text encoder with the selected image model and VAE."))
                    .font(.fx(11)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
            }
            if setup.builtInProfiles.isEmpty {
                Text(L10n.tr("Verify the text encoder’s source to show Standard or ponpoke profiles."))
                    .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(L10n.tr("Save this setup as a profile")) {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        TextField(L10n.tr("Profile name"), text: $profileName).textFieldStyle(.roundedBorder)
                        Button(L10n.tr("Save profile")) {
                            setup.saveProfile(named: profileName)
                            if !setup.isError { profileName = "" }
                        }.disabled(setup.busy || setup.currentBundle == nil || profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profileName.count > 80)
                    }
                    if setup.profiles.contains(where: { $0.id == setup.selectedProfileID }) {
                        Button(L10n.tr("Remove saved profile")) { setup.removeProfile(setup.selectedProfileID) }
                            .disabled(setup.busy)
                    }
                    Text(L10n.tr("Removing a profile keeps all model files and connections."))
                        .font(.fx(10)).foregroundStyle(Color.fxText3)
                }.padding(.top, 6)
            }.font(.fx(11))
        }
    }

    private func componentChoice(_ component: ImportableComponent) -> some View {
        let current = setup.selected(component)
        let options = setup.alternatives(for: component)
        return VStack(alignment: .leading, spacing: 7) {
            Divider()
            HStack {
                Text(component.roleTitle).font(.fx(12, weight: .semibold))
                Spacer()
                Label(setup.checking || !setup.loaded ? L10n.tr("Checking…") : current == nil ? L10n.tr("Not connected") : current!.available ? L10n.tr("Connected") : L10n.tr("Unavailable"),
                      systemImage: setup.checking || !setup.loaded ? "clock" : current?.available == true ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.fx(10)).foregroundStyle(current?.available == true ? Color.fxOk : Color.fxWarning)
            }
            Text(current?.record.details?.architecture ?? component.displayName).font(.fx(11)).foregroundStyle(Color.fxText2)
            if !options.isEmpty {
                Picker(component.roleTitle, selection: Binding(get: { current?.id ?? "" }, set: { setup.selectSource($0) })) {
                    if current == nil { Text(L10n.tr("Choose a connected source")).tag("") }
                    ForEach(options) { source in
                        Text(source.record.source.lastPathComponent + " · " + (source.record.details?.storedPrecision ?? source.record.component.precision)
                             + (source.pickerDescription.map { " · " + $0 } ?? "")).tag(source.id)
                    }
                }.labelsHidden().disabled(setup.busy)
            }
            if let current {
                if let provenance = current.record.provenance {
                    Text(provenance.label).font(.fx(11, weight: .medium)).foregroundStyle(Color.fxText2)
                }
                Text(current.record.source.path).font(.fxMono(10)).foregroundStyle(Color.fxText3)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if !current.available { sourceRecovery(current) }
            }
            HStack {
                if let current, current.available {
                    Button { setup.chooseSource(for: component) } label: { Label(L10n.tr("Choose folder…"), systemImage: "folder") }
                        .accessibilityLabel(L10n.tr("Choose folder for \(component.roleTitle)"))
                        .disabled(setup.busy)
                }
                if let current, current.available {
                    Button(setup.verifyingSourceID == current.id ? L10n.tr("Verifying source…") : L10n.tr("Verify source")) { setup.verifySource(current) }
                        .disabled(setup.busy)
                }
            }
        }
    }

    private var destination: some View { ModelDownloadDestination(setup: setup) }

    @ViewBuilder private func sourceRecovery(_ source: ModelArtifactStatus) -> some View {
        Text(source.pickerDescription ?? L10n.tr("Reconnect this source."))
            .font(.fx(11)).foregroundStyle(Color.fxDanger).fixedSize(horizontal: false, vertical: true)
        if case .disk = source.connectionProblem {
            Button(L10n.tr("Retry")) { setup.refresh() }.disabled(setup.busy)
        } else if source.connectionProblem != .pendingDeletion {
            HStack(spacing: 10) {
                FindModelFolderButton(setup: setup, location: .models)
                // The folder is gone: downloading the part again is the other way back.
                if setup.canReplacePart(source.record.component) {
                    ModelPartDownloadButton(setup: setup, part: source.record.component)
                }
            }
        }
    }

    private var optionalFeatures: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("Add only what you need")).font(.fx(13, weight: .semibold))
            Toggle(L10n.tr("Image understanding · Describe, Ask, Compare & captions"), isOn: $setup.includeDescribe)
            if setup.includeDescribe {
                VStack(alignment: .leading, spacing: 12) {
                    Picker(L10n.tr("Vision model"), selection: Binding(get: { setup.visionComponent }, set: { setup.chooseVision($0) })) {
                        ForEach(VisionModelCatalog.all) { option in
                            Text(option.name).tag(option.component).disabled(!setup.visionFits(option))
                        }
                    }.disabled(setup.busy)
                    Text(L10n.tr("One independent model for image descriptions, questions, reference comparisons and workshop captions. Shared by both Klein sizes."))
                        .font(.fx(11)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        Label(L10n.tr("Download: \(bytes(setup.visionOption.downloadBytes))"), systemImage: "internaldrive")
                        Label(L10n.tr("Suggested Mac memory: \(setup.visionOption.recommendedMemoryGB) GB"), systemImage: "memorychip")
                    }.font(.fx(11)).foregroundStyle(Color.fxText2)
                    if !setup.visionFits(setup.visionOption) {
                        Text(L10n.tr("Estimated ~\(setup.visionOption.estimatedMemoryGB) GiB exceeds \(setup.installedMemoryGB) GiB installed RAM"))
                            .font(.fx(11)).foregroundStyle(Color.fxDanger).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(L10n.tr("Memory guidance is an estimate, not a measured peak. Image size, context and other apps affect usage. The image-generation model is unloaded before vision work."))
                        .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
                    Text(L10n.tr("File compatibility checked. Quality and runtime memory for the added sizes have not been measured."))
                        .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
                    componentChoice(setup.visionComponent)
                    HStack {
                        if setup.visionReady {
                            Button(L10n.tr("Use for image understanding")) { setup.useVisionModel() }
                                .disabled(setup.busy || !setup.visionFits(setup.visionOption))
                            if setup.activeVisionComponent == setup.visionComponent {
                                Label(L10n.tr("Active"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(Color.fxOk).font(.fx(11))
                            }
                        } else if setup.selected(setup.visionComponent) == nil {
                            Button(L10n.tr("Download this vision model")) { setup.downloadVisionModel() }
                                .disabled(!setup.loaded || setup.busy || setup.destination == nil || setup.visibleJobs.contains { $0.component == setup.visionComponent }
                                          || !setup.visionFits(setup.visionOption))
                        }
                        Spacer()
                        Link(L10n.tr("Model & license"), destination: URL(string: "https://huggingface.co/" + setup.visionOption.repoID)!)
                            .font(.fx(11))
                    }
                }.padding(.top, 4)
            }
            Toggle(L10n.tr("Object selection · parts and surfaces"), isOn: $setup.includeObjectSelection)
            if setup.includeObjectSelection {
                Text(L10n.tr("Optional local selection model. Apple Vision remains available when this model is not installed."))
                    .font(.fx(11)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
                Label(L10n.tr("Download: \(bytes(ImportableComponent.sam21Tiny.estimatedBytes))"), systemImage: "internaldrive")
                    .font(.fx(11)).foregroundStyle(Color.fxText2)
                componentChoice(.sam21Tiny)
                HStack {
                    if setup.selected(.sam21Tiny)?.available == true {
                        Label(L10n.tr("Ready"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color.fxOk).font(.fx(11))
                    } else if setup.selected(.sam21Tiny) == nil {
                        Button(L10n.tr("Download object selection model")) { setup.downloadObjectSelectionModel() }
                            .disabled(!setup.loaded || setup.busy || setup.visibleJobs.contains { $0.component == .sam21Tiny })
                    }
                    Spacer()
                    Link(L10n.tr("Model & license"), destination: URL(string: "https://huggingface.co/" + ModelSegmentationCatalog.repo)!)
                        .font(.fx(11))
                }
            }
            Toggle(L10n.tr("Train a LoRA"), isOn: $setup.includeTraining)
            if setup.includeTraining {
                Text(setup.tier == .klein4B ? L10n.tr("Adds the 4B base model and its text encoder. Training needs a 32 GB Mac.") : L10n.tr("Adds the 9B base model and its text encoder. Training needs 48 GB RAM or more."))
                    .font(.fx(11)).foregroundStyle(Color.fxText2).fixedSize(horizontal: false, vertical: true)
            }
        }.font(.fx(12)).frame(maxWidth: .infinity, alignment: .leading).fxCard(padding: 16)
    }

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showsAdvanced) {
            VStack(alignment: .leading, spacing: 14) {
                Picker(L10n.tr("Precision"), selection: Binding(get: { setup.quality }, set: { setup.pickQuality($0) })) {
                    ForEach(setup.tier.qualityPresets) { quality in
                        Text(setup.tier.qualitySummary(for: quality)).tag(quality)
                    }
                }.padding(.top, 10)
                Text(L10n.tr("The selected precision and source are used exactly. Changing them affects new renders; queued renders keep their saved choice."))
                    .font(.fx(11)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
                ForEach(setup.components + setup.extraEditingParts.filter { !setup.components.contains($0) }, id: \.self) { component in sourceRow(component) }
                if !setup.absentConnectionIDs.isEmpty {
                    Button(L10n.tr("Remove connections to folders that no longer exist (\(setup.absentConnectionIDs.count))")) {
                        deletingFiles = false
                        forgettingAbsent = true
                    }.disabled(setup.busy)
                }
                DisclosureGroup(L10n.tr("Hugging Face access")) { tokenEditor.padding(.top, 8) }
            }
        } label: {
            Label(L10n.tr("Advanced · precision & model files"), systemImage: "slider.horizontal.3").font(.fx(12, weight: .medium))
        }.fxCard(padding: 16)
        .onChange(of: showsAdvanced, initial: true) { _, shown in setup.countsAbsentConnections = shown }
        .onDisappear { setup.countsAbsentConnections = false }
    }

    private func sourceRow(_ component: ImportableComponent) -> some View {
        let options = setup.pickerSources.filter { $0.record.component == component }
        let current = setup.selected(component)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(component.displayName).font(.fx(12, weight: .semibold))
                Spacer()
                Text(current == nil ? L10n.tr("Missing") : current!.available ? L10n.tr("Connected") : L10n.tr("Unavailable"))
                    .font(.fx(10)).foregroundStyle(current?.available == true ? Color.fxOk : Color.fxText3)
            }
            if !options.isEmpty {
                Picker(L10n.tr("Source"), selection: Binding(get: { current?.id ?? "" }, set: { setup.selectSource($0) })) {
                    if current == nil { Text(L10n.tr("Choose source")).tag("") }
                    ForEach(options) { source in
                        Text(source.record.source.path + (source.pickerDescription.map { " · " + $0 } ?? "")).tag(source.id)
                    }
                }.labelsHidden().disabled(setup.busy)
            }
            HStack {
                if let details = current?.record.details {
                    Text(details.storedPrecision + " · " + details.format).font(.fxMono(10)).foregroundStyle(Color.fxText3)
                } else if current == nil {
                    Text(component.precision + (component == .sam21Tiny ? " · mlpackage" : " · safetensors"))
                        .font(.fxMono(10)).foregroundStyle(Color.fxText3)
                }
                Spacer()
                if let current, let sourceURL = sourceURL(current.record) {
                    Link(L10n.tr("Model & license"), destination: sourceURL).font(.fx(10))
                } else if current == nil {
                    Link(L10n.tr("Download model & license"), destination: URL(string: "https://huggingface.co/" + component.repo)!).font(.fx(10))
                } else {
                    Text(L10n.tr("Local model · see its README for source and license")).font(.fx(10)).foregroundStyle(Color.fxText3)
                }
                if let current {
                    Button(L10n.tr("Locate original…")) { setup.locate(current) }.font(.fx(10))
                        .disabled(setup.busy || current.record.pendingDeletion != nil)
                    sourceRemovalActions(current)
                }
            }
            if let current {
                if let details = current.record.details {
                    Text(L10n.tr("Architecture: \(details.architecture)"))
                        .font(.fxMono(10)).foregroundStyle(Color.fxText2).textSelection(.enabled)
                    Text(details.verificationSummary).font(.fx(10)).foregroundStyle(Color.fxText3)
                } else {
                    Text(L10n.tr("Architecture and tensor compatibility have not been verified for this connection."))
                        .font(.fx(10)).foregroundStyle(Color.fxText3)
                }
                if let provenance = current.record.provenance {
                    Text(L10n.tr("Verified source: \(provenance.repo)"))
                        .font(.fxMono(10)).foregroundStyle(Color.fxText2).textSelection(.enabled)
                    if let conversion = provenance.conversion {
                        Text(L10n.tr("Conversion: \(conversion)"))
                            .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
                    }
                } else if let origin = current.record.origin {
                    Text(L10n.tr("Recorded source: \(origin)"))
                        .font(.fxMono(10)).foregroundStyle(Color.fxText3).textSelection(.enabled)
                }
                Text(current.record.provenance != nil ? L10n.tr("Source matched by full file checksums")
                     : current.record.verifiedSHA256?.isEmpty == false ? L10n.tr("File checksums recorded · source not verified")
                     : L10n.tr("Local files: structure and completeness checked"))
                    .font(.fx(10)).foregroundStyle(Color.fxText3)
                Text(L10n.tr("Artifact: \(current.id)"))
                    .font(.fxMono(9)).foregroundStyle(Color.fxText3).textSelection(.enabled)
            }
            if let current, let refusal = setup.locateRefusal, refusal.sourceID == current.id {
                Text(L10n.tr("That folder holds a different model."))
                    .font(.fx(11)).foregroundStyle(Color.fxDanger).fixedSize(horizontal: false, vertical: true)
                if refusal.replacement != nil {
                    Button(L10n.tr("Connect it as a new source")) { setup.connectReplacementSource() }
                        .font(.fx(10)).disabled(setup.busy)
                }
            }
            if let current, !current.available { sourceRecovery(current) }
            ForEach(setup.artifacts.filter {
                $0.record.component == component && $0.record.pendingDeletion != nil && $0.id != current?.id
            }) { source in
                HStack {
                    Text(source.record.source.path).font(.fxMono(9)).foregroundStyle(Color.fxText3)
                    Spacer()
                    sourceRemovalActions(source)
                }
            }
            if let revision = current?.record.provenance?.revision ?? current?.record.revision {
                Text(L10n.tr("Revision: \(revision)")).font(.fxMono(9)).foregroundStyle(Color.fxText3).textSelection(.enabled)
            }
            Divider()
        }
    }

    @ViewBuilder private func sourceRemovalActions(_ source: ModelArtifactStatus) -> some View {
        if source.record.owned == true {
            Button(L10n.tr("Delete files…")) { deletingFiles = true; removing = source }
                .font(.fx(10)).disabled(setup.removingFiles)
        }
        if setup.canRemoveConnection(source) {
            Button(L10n.tr("Remove connection…")) { deletingFiles = false; removing = source }
                .font(.fx(10)).disabled(setup.removingFiles)
        }
    }

    private func sourceURL(_ record: ExternalModelStore.Record) -> URL? {
        guard let repo = record.provenance?.repo ?? record.origin else { return nil }
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }) else { return nil }
        return URL(string: "https://huggingface.co/" + repo)
    }

    private var tokenEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField(L10n.tr("Hugging Face Read token"), text: $token).textFieldStyle(.roundedBorder)
                Button(L10n.tr("Save"), action: saveToken)
                if tokenSaved { Image(systemName: "checkmark.shield").foregroundStyle(Color.fxOk).help(L10n.tr("Saved in Keychain")) }
            }
            Text(L10n.tr("Read access is enough. The token is stored in Keychain and sent to Hugging Face when downloading gated models."))
                .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var downloads: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.tr("Downloads")).font(.fx(14, weight: .semibold))
            Text(L10n.tr("Closing the app keeps partial files. Resume here after reopening."))
                .font(.fx(11)).foregroundStyle(Color.fxText3)
            ForEach(setup.visibleJobs) { job in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(job.component.displayName).font(.fx(12, weight: .medium))
                        Spacer()
                        Text(bytes(job.totalBytes)).font(.fxMono(10))
                        if job.state == .queued || setup.activeJobID == job.id {
                            Button(L10n.tr("Pause")) { setup.pause(job) }
                        } else {
                            Button(L10n.tr("Resume")) { setup.resume(job) }.disabled(job.pendingDiscard != nil || setup.removingFiles)
                            Button(L10n.tr("Choose folder…")) { setup.locateDownload(job) }.disabled(setup.removingFiles)
                            if job.canDiscard {
                                Button(L10n.tr("Discard…")) { setup.requestDiscard(job) }.disabled(setup.removingFiles)
                            }
                        }
                    }
                    ProgressView(value: job.progress).tint(Color.fxAccent)
                    Text(job.message ?? (job.state == .queued ? L10n.tr("Queued") : L10n.tr("Paused")))
                        .font(.fx(10)).foregroundStyle(job.state == .failed ? Color.fxDanger : Color.fxText3).fixedSize(horizontal: false, vertical: true)
                    Text(job.destination.url.path).font(.fxMono(9)).foregroundStyle(Color.fxText3).lineLimit(2)
                }
                Divider()
            }
        }.fxCard(padding: 16)
    }

    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .decimal) }
}


extension View {
    @MainActor func modelFolderSearch(_ setup: ModelSetupController?, at location: ModelSetupController.SearchLocation) -> some View {
        sheet(isPresented: Binding(get: { setup?.searchLocation == location && setup?.showsImport == true },
                                   set: { if !$0, setup?.searchLocation == location { setup?.showsImport = false } })) {
            if let setup { ModelFolderSearchSheet(setup: setup) }
        }
        .onDisappear { setup?.closeFolderSearch(at: location) }
    }
}

struct FindModelFolderButton: View {
    let setup: ModelSetupController
    let location: ModelSetupController.SearchLocation

    var body: some View {
        Button(L10n.tr("Find my models in a folder…")) { setup.chooseSource(location: location) }
            .disabled(setup.scanning || setup.importing || setup.showsImport || setup.removingFiles || setup.verifyingSourceID != nil)
    }
}

struct ModelPartDownloadButton: View {
    let setup: ModelSetupController
    let part: ImportableComponent

    var body: some View {
        Button(ModelSetupCatalog.downloadTitle(part)) { setup.downloadPart(part) }
            .disabled(setup.preparing || setup.importing || setup.scanning || setup.removingFiles)
            .help(part.displayName)
    }
}

private struct ModelDownloadDestination: View {
    let setup: ModelSetupController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.tr("Save downloads to")).font(.fx(12, weight: .semibold))
            HStack {
                Button { setup.chooseDestination(systemDisk: true) } label: { Label(L10n.tr("This Mac"), systemImage: "desktopcomputer") }
                Button { setup.chooseDestination() } label: { Label(L10n.tr("Choose folder…"), systemImage: "externaldrive") }
            }
            Text(setup.destination?.url.path ?? L10n.tr("Choose this Mac, an external disk, or a network folder."))
                .font(.fxMono(11)).foregroundStyle(Color.fxText2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text(L10n.tr("Mount network storage in Finder first. Files are downloaded directly to the chosen folder."))
                .font(.fx(10)).foregroundStyle(Color.fxText3).fixedSize(horizontal: false, vertical: true)
        }
    }

}

private struct ModelFolderSearchSheet: View {
    @Bindable var setup: ModelSetupController
    /// Measured heights of the two scrolling lists. A scroll view inside a sheet has no height
    /// of its own, so each list is given its content's height up to a cap and scrolls beyond it.
    @State private var foundListHeight: CGFloat = 220
    @State private var problemListHeight: CGFloat = 60

    var body: some View {
        Group {
            if setup.importTarget != nil { singlePart }
            else { folderSearch }
        }
        .interactiveDismissDisabled(setup.scanning || setup.importing)
    }

    private var folderSearch: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("Find my models in a folder")).font(.fx(18, weight: .semibold))
            if setup.scanning {
                ProgressView(L10n.tr("Checking files…"))
                Button(L10n.tr("Cancel scan")) { setup.cancelScan() }.keyboardShortcut(.cancelAction)
            } else if setup.importing {
                ProgressView(setup.cancellingConnection ? L10n.tr("Stopping…") : L10n.tr("Connecting model folders…"))
                Button(L10n.tr("Cancel")) { setup.cancelConnectingModels() }
                    .keyboardShortcut(.cancelAction).disabled(setup.cancellingConnection)
            } else if let result = setup.connectionResult {
                ForEach(Array(result.enumerated()), id: \.offset) { _, line in
                    Text(line).fixedSize(horizontal: false, vertical: true)
                }
                if !setup.connectionProblems.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(setup.connectionProblems.enumerated()), id: \.offset) { _, problem in
                                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(Color.fxWarning)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { problemListHeight = $0 }
                    }.frame(height: min(problemListHeight, 165))
                }
                Button(L10n.tr("Done")) { setup.showsImport = false }.keyboardShortcut(.defaultAction)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        foundGroup("Klein 4B", items: setup.scanResults.filter { family($0) == .klein4B })
                        foundGroup("Klein 9B", items: setup.scanResults.filter { family($0) == .klein9B })
                        foundGroup(ImportableComponent.vae.displayName, items: setup.scanResults.filter { $0.component == .vae })
                        foundGroup(L10n.tr("Add-ons"), items: setup.scanResults.filter { family($0) == nil && $0.component != .vae })
                        if setup.scanResults.isEmpty {
                            ForEach(Array(setup.scanNotes.enumerated()), id: \.offset) { _, note in Text(note) }
                        } else {
                            DisclosureGroup(L10n.tr("Details")) {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(setup.scanResults) { found in
                                        Toggle(isOn: Binding(get: { setup.selectedImports.contains(found.id) }, set: { enabled in
                                            if enabled { setup.selectedImports.insert(found.id) }
                                            else { setup.selectedImports.remove(found.id) }
                                        })) {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(found.component.displayName)
                                                Text(found.sourceURL.path).font(.fxMono(10)).foregroundStyle(Color.fxText3)
                                            }
                                        }
                                    }
                                    ForEach(Array(setup.scanNotes.enumerated()), id: \.offset) { _, note in
                                        Label(note, systemImage: "info.circle").font(.fx(11))
                                    }
                                    Toggle(L10n.tr("Copy selected files into app storage"), isOn: $setup.copyImported)
                                }.padding(.top, 6)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { foundListHeight = $0 }
                }.frame(height: min(foundListHeight, 385))
                if !setup.scanResults.isEmpty, !setup.copyImported {
                    Text(L10n.tr("Files stay where they are. Keep the disk or network share connected while using them."))
                        .font(.fx(11)).foregroundStyle(Color.fxText3)
                }
                HStack {
                    Button(L10n.tr("Cancel")) { setup.showsImport = false }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if !setup.scanResults.isEmpty {
                        Button(setup.copyImported ? L10n.tr("Copy & connect") : L10n.tr("Connect models")) { setup.confirmImport() }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                            .disabled(setup.selectedImports.isEmpty)
                    }
                }
            }
        }.padding(24).frame(width: 630, alignment: .leading).foregroundStyle(Color.fxText).background(Color.fxBg)
    }

    private func family(_ item: FoundComponent) -> ModelTier? {
        switch item.component {
        case .transformer4B, .transformer4BBF16, .transformer4BBase, .qwen4B, .qwen4B4bit: return .klein4B
        case .transformer9B, .transformer9BBase, .qwen8B, .qwen8B4bit: return .klein9B
        default: return nil
        }
    }

    @ViewBuilder private func foundGroup(_ title: String, items: [FoundComponent]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.fx(13, weight: .semibold))
                ForEach(items) { item in
                    Text(item.component.displayName + " · " + item.sourceURL.lastPathComponent)
                        .font(.fx(13)).foregroundStyle(Color.fxText2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var singlePart: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.tr("Connect compatible weights")).font(.fx(18, weight: .semibold))
            if let target = setup.importTarget {
                Text(L10n.tr("Choose one source for \(target.roleTitle). The other connected components will be kept."))
                    .font(.fx(12)).foregroundStyle(Color.fxText2)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(setup.scanResults) { found in
                        Toggle(isOn: Binding(get: { setup.selectedImports.contains(found.id) }, set: { enabled in
                            if enabled {
                                for other in setup.scanResults where setup.importTarget != nil || other.component == found.component { setup.selectedImports.remove(other.id) }
                                setup.selectedImports.insert(found.id)
                            } else { setup.selectedImports.remove(found.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(found.component.displayName).font(.fx(12, weight: .medium))
                                Text(found.sourceURL.path).font(.fxMono(10)).foregroundStyle(Color.fxText3).textSelection(.enabled)
                            }
                        }
                    }
                    ForEach(Array(setup.scanNotes.enumerated()), id: \.offset) { _, note in
                        Label(note, systemImage: "info.circle").font(.fx(11)).foregroundStyle(Color.fxText3)
                    }
                }
            }.frame(minHeight: 120, maxHeight: 340)
            Toggle(L10n.tr("Copy selected files to my download folder"), isOn: $setup.copyImported).font(.fx(12))
            if setup.copyImported { ModelDownloadDestination(setup: setup) }
            else { Text(L10n.tr("Files stay where they are. Keep the disk or network share connected while using them.")).font(.fx(11)).foregroundStyle(Color.fxText3) }
            HStack {
                Button(L10n.tr("Cancel")) { setup.showsImport = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(setup.copyImported ? L10n.tr("Copy & connect") : L10n.tr("Connect selected")) { setup.confirmImport() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(setup.selectedImports.isEmpty || (setup.copyImported && setup.destination == nil))
            }
        }.padding(24).frame(width: 630).foregroundStyle(Color.fxText).background(Color.fxBg)
    }

}
