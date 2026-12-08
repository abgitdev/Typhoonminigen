#!/usr/bin/env python3
"""Compile/run exact editor VM methods with synthetic CPU-only collaborators.

No SwiftPM build, models, preferences, Gallery files, credentials or network.
Real raster, preparation, compositing, session, receipt and gate methods are retained.
The engine and persistence carriers record calls rather than invoking services.
"""
from pathlib import Path
import os
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
vm = (ROOT / "Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift").read_text()
view = (ROOT / "Sources/Typhoonminigen/Views/Generate/ImageEditorView.swift").read_text()
assert "session.modelAvailabilityIssue == nil" in view
for trigger in ["session.replacementTier", "session.mode"]:
    assert f".onChange(of: {trigger})" in view
opening = vm[vm.index("    func openImageEditor(image:"):vm.index("    func openImageEditor(_ generation:")]
assert "refreshImageEditAvailability()" in opening
assert "prepareImageObjectSelection()" in opening
offer = (ROOT / "Sources/Typhoonminigen/Views/Generate/ImageSelectionModelOfferView.swift").read_text()
content = (ROOT / "Sources/Typhoonminigen/Views/ContentView.swift").read_text()
generate = (ROOT / "Sources/Typhoonminigen/Views/Generate/GenerateView.swift").read_text()
assert "ImageEditorView(vm: generateVM, session: session, modelSetup: modelsVM.setup" in content
# A transient Generate tab must not own the editor: changing sidebar tabs during
# a render must keep the independent window and its emergency Stop reachable.
assert ".imageWorkspaceWindow(item: $generateVM.imageEditor" in content
assert ".imageWorkspaceWindow(item: $vm.imageEditor" not in generate
assert "canClose: { generateVM.imageEditor.map { !$0.busy && !$0.selecting } ?? true }" in content
# Open Models keeps the editor session, lands on the edit tier's card and raises the main window;
# the editor re-checks its parts whenever its window becomes key again.
assert 'Button(L10n.tr("Open Models")) { openModels() }' in view and "imageEditor = nil; openModels" not in view
assert "modelsVM.setup.tier = session.replacementTier" in content and "editorModelsRequest += 1" in content
assert "raiseSource: editorModelsRequest" in content
assert "FindModelFolderButton(setup: modelSetup, location: .editor)" in view
assert ".modelFolderSearch(modelSetup, at: .editor)" in view
assert ".modelFolderSearch(modelSetup, at: .region)" in generate
# Generate offers Download only for a part the off-main probe found with no connection at all.
assert "ForEach(vm.editingPartsToDownload, id: \\.self)" in generate and "ForEach(vm.editingPartsMissing" not in generate
# The Region panel offers Find / Download only under the model check's own message.
assert "modelSetup: vm.regionShowsModelIssue ? modelSetup : nil" in generate
# First run: Open Models leads; Find leads only when a connected part is unavailable.
assert "if vm.generationPartUnavailable, let modelSetup {" in generate and "if !vm.generationPartUnavailable {" in generate
# A connected part that moved or whose disk is unplugged is named with its reason: no "isn't on this
# Mac yet" headline and no download list for it; an unplugged disk offers Retry.
canvas_cta = generate[generate.index("        } else if vm.modelMissing || vm.encoderMissing {"):generate.index('Text(L10n.tr("Your image will appear here"))')]
assert canvas_cta.index("vm.generationPartUnavailable\n                             ? vm.generationPartIssue.map(L10n.tr)") < canvas_cta.index("isn't on this Mac yet")
assert "if !vm.missingAssets.isEmpty && !vm.generationPartUnavailable {" in canvas_cta
assert "if vm.generationPartUnavailable && vm.generationPartDiskMissing {" in canvas_cta and 'Button(L10n.tr("Retry"))' in canvas_cta
hint = vm[vm.index("    var qualityDownloadHint: String? {"):vm.index("    func saveResultAs() {")]
assert hint.index("if generationPartUnavailable {") < hint.index("Requires ~"), "the model card offers a download for a moved part"
assert "if case ModelSetupError.missing = error {} else { partUnavailable = true }" in vm
assert "regionModelAvailabilityIssue != nil && regionScopeIssue == regionModelAvailabilityIssue" in vm
app = (ROOT / "Sources/Typhoonminigen/App/TyphoonminigenApp.swift").read_text()
assert "gvm?.refreshRegionAvailability()" in app and "gvm?.refreshImageEditAvailability()" in app
assert "onBecomeKey: { generateVM.refreshImageEditAvailability() }" in content
# Window focus, opening and Models changes never resolve model parts on the main actor.
refresh = vm[vm.index("    func refreshImageEditAvailability() {"):vm.index("    func acceptImageEdit(")]
assert "imageEditAvailability.request" in refresh and "Result { try select(tier, quality) }" in refresh
region = vm[vm.index("    func refreshRegionAvailability() {"):vm.index("    var regionDraftAlgorithm")]
assert "regionAvailability.request" in region and "ModelsLibrary.selection" in region.split("work: {", 1)[1]
assert "ModelsLibrary.resolve(restored, namingFailedPart: true, explainsConnection: true)" in region
assert "_ = try ModelsLibrary.resolve(selection, namingFailedPart: true)" in vm
assert "session.modelAvailabilityChecked && !session.startWaitsForModelCheck && session.modelAvailabilityIssue == nil" in view
assert "if vm.imageEditCheckingVisible {" in view and view.count('Text(L10n.tr("Checking…"))') == 1
assert 'guard regionModelAvailabilityChecked else { return L10n.message("Checking…") }' in vm
# Preview never resolves model parts on the main actor: it awaits the off-main check's selection.
start = vm[vm.index("    func generateImageEdit() {"):vm.index("\n    func ", vm.index("    private func startImageEdit() {"))]
assert "await self?.imageEditAvailability.settled()" in start and "modelSelection: checked.selection" in start
assert "imageEditModelSelection(" not in start and "ModelsLibrary." not in start
workspace = (ROOT / "Sources/Typhoonminigen/Views/DesignSystem/ImageWorkspaceWindow.swift").read_text()
assert "Task { @MainActor in source?.makeKeyAndOrderFront(nil) }" in workspace and "func windowDidBecomeKey(" in workspace
assert "namingFailedPart: true" in vm[vm.index("func refreshRegionAvailability()"):vm.index("var regionDraftAlgorithm")]
assert "ModelsLibrary.selection(tier: $0, quality: $1, namingFailedPart: true, explainsConnection: true)" in vm
assert "editorHeader.padding" in view and 'accessibilityIdentifier("imageEditor.stop")' in view
assert "onReady: { vm.prepareImageObjectSelection() }" in view
# Under the request field one plain hint per mode: write in English and name the things; the Add
# example names what the new object sits on; the example stays English as a placeholder argument.
hint = view[view.index("    private var requestHint: String {"):view.index("    private var modeHint: String {")]
placeholder = view[view.index("    private var promptPlaceholder: String {"):view.index("    private var requestHint: String {")]
for mode in [".replace:", ".add:", ".remove:", ".modify:", ".recolor:"]:
    assert mode in hint and mode in placeholder
# One English example in one place (the placeholder, never localized); the hint has none.
assert 'case .add: "add a small silver brooch on the sweater"' in placeholder and "L10n" not in placeholder
assert "Example" not in hint
# Remove's example is a bare object name (it keeps the location clause); Recolor names the surface.
assert 'case .remove: "the necklace"' in placeholder and 'case .recolor: session.recolorSubject == .surface ? "the car body" : ""' in placeholder
assert ".accessibilityLabel(requestHint)" in view
assert ".accessibilityHidden(true)   // the field above already carries it as its label" in view
assert "Text(requestHint)" in view and "Naming the object can make removal more reliable." not in view
# One result message in the right tone; the save button's label follows it while what is recorded
# still follows the verifier; advice and diagnostics are never accent- or warning-coloured.
assert view.count("session.resultMessage") == 1 and "result.isWarning ? Color.fxWarning : Color.fxText2" in view
assert 'vm.acceptImageEdit(allowUnverified: candidate.instructionFailure)' in view and view.count('L10n.tr("Save anyway")') == 1
# An edit lives in its window: Save writes one Gallery record through the shared store path and the
# editor says so; Generate never shows the edit's progress, Stop or result as its own render.
accept = vm[vm.index("    func acceptImageEdit("):vm.index("    private func updateProgress(")]
assert accept.count("store.saveWithReceipt(") == 1
# Save & continue is disabled on the very condition acceptImageEdit returns on: a click is never ignored silently.
assert "!session.busy, !imageEditSaveBlocked else { return }" in accept
assert ".disabled(vm.imageEditSaveBlocked)" in view
# Its tooltip names a render or the queue, so it shows only for those, not for a Gallery deletion.
assert ".help((vm.isBusy || vm.queueRunning) && !session.busy" in view
for field in ["resultImage", "lastSavedURL", "lastSavedGenID", "lastSeed", "setLocalizedStatus"]:
    assert field not in accept, f"acceptImageEdit writes Generate's {field}"
assert "} else if vm.isBusy && !vm.editorRendering {" in generate
assert generate.count('L10n.tr("Edit image is working in its own window.")') == 2
assert "private var generateRendering: Bool { vm.isBusy && !vm.editorRendering }" in generate
rail = generate[generate.index("    private var genRailCard: some View {"):generate.index("    /// \"~40 s left\" under 90 s")]
assert "vm.isBusy" not in rail, "the Generation card shows the editor's render"
assert "if session.current.savedToGallery {" in view and 'Text(L10n.tr("Saved to Gallery"))' in view
# The step count is a contained parameter: memory caps, canvas preparation, compositing, the
# verifier and the retry rule never read it; only the request carries the user's choice.
for name in ["ImageEditModelPolicy.swift", "ImageEditPreparation.swift",
             "ImageEditInstructionComposite.swift", "ImageEditInstructionVerification.swift"]:
    assert "steps" not in (ROOT / "Sources/Typhoonminigen/Services" / name).read_text().lower(), name
assert "steps: session.editSteps, guidance: editTier.defaultGuidance" in vm
assert 'Picker(L10n.tr("Steps"), selection: $session.editSteps)' in view and "Text(precisionNote)" in view
assert "Color.fxAccent" not in view[view.index("            if let error = session.error"):view.index("    private func renderDiagnosticDescription(")]
assert "verificationMessage" not in view
# With a preview on screen: the result message plus exactly one advice line (next to the buttons);
# the tools hint and the static note step aside, so no sentence is shown or read twice.
assert "guard session.candidate == nil else { return nil }" in view
assert "Review this preview before saving" not in view and "if !result.isWarning {" in view
assert "if session.candidate == nil {\n                Text(session.mode == .remove" in view
assert "setup.downloadObjectSelectionModelFromEditor()" in offer
assert "dismissed = true" in offer and "!dismissed" in offer
assert "setup.objectSelectionDownload" in offer and "ProgressView(value:" in offer
assert "if available { onReady() }" in offer
start = vm.index("    func selectEditObject(at point:")
end = vm.index("    private func updateProgress(", start)
methods = vm[start:end]
methods += opening
progress_end = vm.index("\n}\n\n// MARK:", end)
methods += vm[end:progress_end]
memory_start = vm.index("    func freeMemory() {")
methods += "\n" + vm[memory_start:vm.index("\n    // MARK: Local image edits", memory_start)]
assert methods.count("func generateImageEdit()") == 1
assert methods.count("func selectEditObject(at point:") == 1
assert "shift: selectionShift" in view and "shift: press.modifiers.contains(.shift)" in view
assert "previewTextureRecolor" not in methods and "textureRecolored" not in methods
assert methods.count("func acceptImageEdit(allowUnverified:") == 1
session = (ROOT / "Sources/Typhoonminigen/ViewModels/ImageEditSession.swift").read_text()
session = session.replace("import Observation\n", "")
assert session.count("@MainActor @Observable final class") == 1
session = session.replace("@MainActor @Observable final class", "@MainActor final class")
fixture = (ROOT / "Tests/ImageEditChecks/ViewModelIntegrationChecks.swift").read_text()
assert fixture.count("// PRODUCTION_EDIT_METHODS") == 1
fixture = fixture.replace("// PRODUCTION_EDIT_METHODS", methods)
properties_start = vm.index("    var imageEditor: ImageEditSession?")
properties_end = vm.index("    private var editorOperationID: UUID?", properties_start) + len("    private var editorOperationID: UUID?")
fixture = fixture.replace("// PRODUCTION_EDITOR_PROPERTIES", vm[properties_start:properties_end])
region_start = vm.index("    var regionEnabled = false")
region_end = vm.index("    var regionDraftAlgorithm", region_start)
assert fixture.count("// PRODUCTION_REGION_MODEL_PROBE") == 1
fixture = fixture.replace("// PRODUCTION_REGION_MODEL_PROBE", vm[region_start:region_end])
sync_start = vm.index("    func syncModelState() async {")
sync_end = vm.index("\n    }\n", sync_start) + len("\n    }\n")
assert fixture.count("// PRODUCTION_SYNC_MODEL_STATE") == 1
fixture = fixture.replace("// PRODUCTION_SYNC_MODEL_STATE", vm[sync_start:sync_end])
idle_start = vm.index("    private func scheduleIdleUnload() {")
idle_end = vm.index("\n    }\n", idle_start) + len("\n    }\n")
assert fixture.count("// PRODUCTION_IDLE_UNLOAD") == 1
fixture = fixture.replace("// PRODUCTION_IDLE_UNLOAD", vm[idle_start:idle_end])
kept_start = vm.index("    private func releaseSelectionModelKeptForEditor() {")
kept_end = vm.index("\n    }\n", kept_start) + len("\n    }\n")
fixture = fixture.replace("// PRODUCTION_RELEASE_KEPT_SELECTION", vm[kept_start:kept_end])
editor_property = vm[vm.index("    var imageEditor: ImageEditSession? = nil {"):vm.index("    private var editorOpenID = UUID()")]
assert "if imageEditor == nil { releaseSelectionModelKeptForEditor() }" in editor_property
system = (ROOT / "Sources/Typhoonminigen/ViewModels/SystemViewModel.swift").read_text()
system_start = system.index("    func freeMemory() {")
fixture = fixture.replace("// PRODUCTION_SYSTEM_FREE_MEMORY", system[system_start:system.index("\n    /// Remove current", system_start)])
removal = system[system.index("    func removeAllData() {"):]
assert removal.index("ImagePromptedSegmentation.shared.unload()") < removal.index("MaintenanceService.removeAllData()")
sources = [
    "Services/ImageEditRaster.swift", "Services/ImageEditPreparation.swift",
    "Services/ImageEditLabProfile.swift",
    "Services/ImageEditInstructionComposite.swift",
    "Services/ImageEditInstructionVerification.swift",
    "Services/ImageEditVariantPolicy.swift", "Services/ImageEditEdgeAwareMask.swift", "Services/ImageEditPersonMatte.swift",
    "Services/ImageEditModelPolicy.swift", "Services/ReferenceSize.swift", "Services/ModelAvailabilityProbe.swift",
    "Services/ImageEditObjectNaming.swift",
    "Services/FileDigest.swift", "Services/AppOperationGate.swift",
    "Models/RegionComposition.swift", "Models/GenerationReplay.swift",
]
with tempfile.TemporaryDirectory(prefix="typhoon-edit-integration-") as folder:
    work = Path(folder)
    (work / "ImageEditSession.swift").write_text(session)
    (work / "ViewModelIntegrationChecks.swift").write_text(fixture)
    command = ["xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library",
               "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "cache")),
               "-target", f"{platform.machine()}-apple-macos14.0"]
    command += [str(ROOT / "Sources/Typhoonminigen" / name) for name in sources]
    command += [str(work / "ImageEditSession.swift"), str(work / "ViewModelIntegrationChecks.swift"),
                "-o", str(work / "checks")]
    result = subprocess.run(command, cwd=ROOT)
    if result.returncode:
        raise SystemExit(result.returncode)
    result = subprocess.run([str(work / "checks")], cwd=ROOT)
    if result.returncode:
        raise SystemExit(result.returncode)
print("PASS: exact production VM edit methods; isolated engine/store carriers; Observation macro excluded")
