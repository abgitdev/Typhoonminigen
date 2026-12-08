"""Exercise exact character-related GenerateVM/card-editor methods with in-memory collaborators.

This does not instantiate the full app/VM, model engine, settings or personal library.
SceneRecipe/GenerationRequest declarations and the selected methods are copied verbatim
from the current production files; only unrelated dependencies are substituted.
"""
import pathlib
import platform
import subprocess
import tempfile
import os

root = pathlib.Path(__file__).resolve().parents[1]
src = root / "Sources/Typhoonminigen"

def declaration(text, marker):
    start = text.index(marker)
    brace = text.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return text[start:end]

vm = (src / "ViewModels/GenerateViewModel.swift").read_text()
engine = (src / "Services/FluxEngine.swift").read_text()
presets = (src / "Models/PresetLibrary.swift").read_text()
editor = (src / "Views/Library/CardEditorView.swift").read_text()
model_types = "\n\n".join([
    declaration(engine, "struct GenerationRequest:"),
    declaration(presets, "struct SceneRecipe:"),
    declaration(presets, "extension SceneRecipe {"),
    declaration((src / "Models/PromptPreset.swift").read_text(), "enum PresetBadge:"),
    declaration(vm, "enum TriggerPlaceholder"),
    declaration(editor, "struct AspectChoice:"),
])
methods = "\n\n".join(declaration(vm, marker) for marker in [
    "private func buildRequest(seed:", "func updateTask(_ id:",
    "func enqueueScene(", "private func normalizedPresetIDs(", "static func aspectSize(", "func clampedSizeForRAM(",
    "func loadScene(_ recipe:", "private func queueLabel(_ req:",
    "func draftCardFromCurrentState()", "static func seedDigits(", "var seedValue: UInt64? {",
    "private func applyRecipeSize(", "func aspectIsActive(",
])
editor_methods = "\n\n".join(declaration(editor, marker) for marker in [
    "private var previewPrompt:", "private var aspectChoices:", "private func build()",
])
generate_view = (src / "Views/Generate/GenerateView.swift").read_text()
region_methods = "\n\n".join(declaration(vm, marker) for marker in [
    "private struct RegionEntrySettings", "var regionDraftIsUntouched:", "var hasRegionDraftContent:", "var regionChipLabel:", "var generateLabel:",
    "func beginRegionEditing()", "func endRegionEditing()", "func setRegionEnabled(",
    "private func restoreEmptyRegionSettings()", "func regionDraftDidChange()", "private func restoreRegions(",
    "private func useStoredQuality()", "func endRegionEditingForTermination()", "private func useRecipeFallbackQuality()",
    "func applyRegionCanvasSize(", "private func snapSize(toReference", "private func restorePreReferenceSize()",
    "var width: Int = 1024", "var height: Int = 1024", "var steps: Int = 4", "var quality: QualityPreset = .medium",
    "var upsamplePrompt = false", "var livePreview = false", "var previewEveryStep = false",
    "var tier: ModelTier = .klein9B",
])
dimension_methods = "\n\n".join(declaration(generate_view, marker) for marker in [
    "private func syncDimensionText()", "private func commitDimensions()",
])
# Verify the important production call sites remain connected to this tested path.
assert "characterSheetOverride: recipe.characterSheet" in declaration(vm, "func enqueueScene(")
assert "gen.characterSheetSubject ?? gen.prompt" in vm
assert "characterSheetSubject ?? recipe.prompt" in vm
assert "request.characterSheetSubject" in (src / "Services/GenerationStore.swift").read_text()
assert "_characterSheet = State(initialValue: draft.characterSheet)" in editor
editor_picker = declaration(editor, "private var characterSheetField:")
assert "get: { characterSheet?.layout }" in editor_picker
assert "set: { characterSheet = $0.map { CharacterSheetSettings(layout: $0) } }" in editor_picker
assert "CharacterSheetLayout?.none" in editor_picker and "CharacterSheetLayout.allCases" in editor_picker
assert "ForEach(aspectChoices, id:" in declaration(editor, "private var pinnedSettings:")
assert "Label(vm.regionChipLabel," in generate_view and generate_view.count("vm.generateLabel") == 2
assert "if !regionPresented { vm.beginRegionEditing() }" in generate_view
assert "vm.endRegionEditing()" in generate_view[generate_view.index(".onChange(of: regionPresented)"):]
assert "restoreRegions(recipe.regionComposition)" in declaration(vm, "func loadScene(")
# Every way the Region controls stop being shown ends an untouched visit through the one VM rule.
assert ".onDisappear { commitDimensions(); vm.endRegionEditing() }" in generate_view
termination = declaration((src / "App/TyphoonminigenApp.swift").read_text(), "appDelegate.prepareForTermination = {")
assert termination.index("session.generateVM.endRegionEditingForTermination()") < termination.index("beginShutdown()")
# Quit persists the restored settings without queueing model-state work.
assert "isTerminating = true\n        endRegionEditing()" in declaration(vm, "func endRegionEditingForTermination()")
quality_observer = declaration(vm, "var quality: QualityPreset = .medium")
assert quality_observer.index("guard !isTerminating else { return }") < quality_observer.index("await syncModelState()")
remix = declaration(vm, "func applyRecipe(_ gen: Generation")
assert remix.index("endRegionEditing()") < remix.index("This archive is missing a saved reference.")
scene = declaration(vm, "func loadScene(")
assert "restoreEmptyRegionSettings()" not in remix + scene and "endRegionEditing()" in scene
assert 'if matchingDraft { endRegionEditing(); prompt = ""; restoreRegions(nil) }' in vm
# The main actor picks a rung from the stored Models preference; only the off-main model-state
# probe asks the model store whether it is prepared.
probe = declaration(vm, "func syncModelState() async {")
assert "ModelsLibrary.preparedQuality(" in probe and "ModelsLibrary.preparedQuality(" not in vm.replace(probe, "")
# Both recipe paths without a usable rung use the tested fallback; the launch rung is remembered.
assert vm.count("useRecipeFallbackQuality()") == 3
assert "lastOrdinaryQuality[tier] = quality   // init assignments do not run the observer" in vm

with tempfile.TemporaryDirectory(prefix="typhoon-character-integration-") as temp:
    folder = pathlib.Path(temp)
    (folder / "Production.swift").write_text("import Foundation\n" + model_types)
    harness = (root / "Tests/CharacterSheetChecks/CharacterIntegrationChecks.swift").read_text()
    assert "// PRODUCTION_METHODS" in harness
    assert "// PRODUCTION_EDITOR_METHODS" in harness
    harness = harness.replace("// PRODUCTION_ADMISSION", declaration(engine, "nonisolated static func admittedRequest("))
    harness = harness.replace("// PRODUCTION_REGION_DRAFT", region_methods)
    (folder / "Checks.swift").write_text(harness.replace("// PRODUCTION_METHODS", methods)
                                        .replace("// PRODUCTION_EDITOR_METHODS", editor_methods)
                                        .replace("// PRODUCTION_DIMENSION_METHODS", dimension_methods))
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(folder / "module-cache")), "-target", f"{platform.machine()}-apple-macos14.0", "-swift-version", "6", "-parse-as-library",
                    str(src / "Models/RegionComposition.swift"), str(src / "Models/CharacterSheet.swift"),
                    str(src / "Models/Generation.swift"), str(src / "Models/GenerationReplay.swift"), str(src / "Services/ReferenceSize.swift"), str(src / "Services/CharacterSheetPrompt.swift"),
                    str(src / "Services/ImageEditModelPolicy.swift"),
                    str(folder / "Production.swift"), str(folder / "Checks.swift"), "-o", str(folder / "checks")], check=True)
    subprocess.run([str(folder / "checks")], check=True, timeout=30)
