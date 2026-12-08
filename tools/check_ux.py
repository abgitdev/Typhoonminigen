"""Check actual UI/view-model/store states with a CPU engine fixture and explicit isolation."""
import argparse
import pathlib
import os
import json
import re
import uuid
import shlex
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--build-log", required=True, type=pathlib.Path)
parser.add_argument("--run-cpu-ui", action="store_true", help="Run isolated deterministic VM/UI/storage checks after compiling")
parser.add_argument("--interactive", action="store_true", help="Create an interactive marker; use the returned app through CUA")
options = parser.parse_args()
root = pathlib.Path(__file__).resolve().parents[1]
lines = [line for line in options.build_log.read_text().splitlines()
         if "swiftc" in line and "-module-name Typhoonminigen " in line]
if not lines:
    raise SystemExit("Missing compiler configuration")
tokens = shlex.split(lines[-1])
args = []
i = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i < len(tokens):
    if tokens[i] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and i + 1 < len(tokens):
        args += tokens[i:i + 2]
        i += 2
    else:
        i += 1
work_root = root / ".local-work/ux-checks"
work_root.mkdir(parents=True, exist_ok=True)
from contextlib import nullcontext
with nullcontext(tempfile.mkdtemp(prefix="editor-", dir=work_root)) as folder:
    work = pathlib.Path(folder)
    fixture_sources = work / "FixtureSources"
    shutil.copytree(root / "Tests/UXChecks", fixture_sources)
    production = work / "Sources"
    shutil.copytree(root / "Sources/Typhoonminigen", production)
    import hashlib
    (work / "input-hashes.json").write_text(json.dumps({str(p.relative_to(production)): hashlib.sha256(p.read_bytes()).hexdigest() for p in production.rglob("*") if p.is_file()},indent=2))
    training = production / "ViewModels/TrainingViewModel.swift"
    training.write_text(training.read_text() + (fixture_sources / "TrainingHooks.swift").read_text())
    gen = production / "ViewModels/GenerateViewModel.swift"
    original = gen.read_text()
    assert original.count("try ExternalModels.requireGenerationSources(item.request)") == 1
    panel_begin = original.index("        let panel = NSSavePanel()", original.index("    func saveResultAs()"))
    panel_end = original.index("        do {", panel_begin)
    original = original[:panel_begin] + "        guard let url = UXExportDestination.url else { return }\n" + original[panel_end:]
    view = (production / "Views/Generate/GenerateView.swift").read_text()
    save_action = view[view.index("Button { vm.saveResultAs() }"):view.index("Button { vm.pinLastSeed() }")]
    assert ".disabled(vm.savingResult || vm.resultImage == nil)" in save_action
    gen.write_text(original.replace("try ExternalModels.requireGenerationSources(item.request)", "guard AppRuntime.isIsolated else { throw AppRuntime.Failure.invalidContext }") + (fixture_sources / "GenerateHooks.swift").read_text())
    engine = production / "Services/FluxEngine.swift"
    original = engine.read_text()
    # Exercise the production content-hash and fusion-key preparation on tiny files.
    # Only the inference body below is replaced by the CPU image fixture.
    hash_preparation = original[original.index("        var replayLoRAs:"):original.index("        var replay = GenerationReplay(")]
    key_preparation = original[original.index("        var seenPaths = Set<String>()", original.index("        var replayLoRAs:")):original.index("        let loraChanged =")]
    fusion_hook = (fixture_sources / "FusionHooks.swift").read_text().replace("// PRODUCTION_FUSION_PREPARATION", hash_preparation + key_preparation)
    begin = original.index("    ) async throws -> GenerationOutput {", original.index("    func generate("))
    end = original.index("    private func runtimeSnapshot", begin)
    engine.write_text(original[:begin] + "    ) async throws -> GenerationOutput {\n        return try await UXGenerationEngine.generate(req, onDownload: onDownload, onStep: onStep, onCheckpoint: onCheckpoint)\n    }\n\n" + original[end:] + fusion_hook)
    store = production / "Services/GenerationStore.swift"
    store.write_text(store.read_text() + (fixture_sources / "GenerationStoreHooks.swift").read_text())
    for source, hook in [("Views/Library/LibraryView.swift", "LibraryHooks.swift"),
                         ("Views/Help/TutorialView.swift", "TutorialHooks.swift"),
                         ("Views/Help/WhatsNewView.swift", "WhatsNewHooks.swift")]:
        path = production / source
        path.write_text(path.read_text() + (fixture_sources / hook).read_text())
    gallery = production / "Views/Gallery/GalleryView.swift"
    source = gallery.read_text()
    anchors = {
        "Edit image": 'Button(L10n.tr("Edit image")) { dismiss(); onEdit(gen) }',
        "Remix": 'Button(L10n.tr("Remix")) { dismiss(); onRemix(gen) }',
        "Finder": 'Button(L10n.tr("Finder")) { vm.revealInFinder(gen) }',
        "Delete": 'Button { confirmDelete = true } label: {',
        "Close": 'Button(L10n.tr("Close")) { dismiss() }',
    }
    detail_start = source.index("private struct GenerationDetailView")
    for name, anchor in anchors.items():
        start = source.index(anchor, detail_start)
        style = source.index(".buttonStyle(", start)
        end = source.index("\n", style)
        source = source[:end] + '\n                        .background(GalleryActionWidthProbe(name: ' + json.dumps(name) + '))' + source[end:]
    gallery.write_text(source + (fixture_sources / "GalleryHooks.swift").read_text())
    preview_store = production / "Services/CustomRecipeStore.swift"
    text = preview_store.read_text()
    decode_anchor = "let decode = Task.detached(priority: .userInitiated) {"
    assert text.count(decode_anchor) == 1
    preview_store.write_text(text.replace(decode_anchor, decode_anchor + "\n            try PreviewDecodeProbe.shared.checkpoint()"))
    queue_view = (production / "Views/Queue/QueueView.swift").read_text()
    assert "GenerateViewModel.seedDigits(editSeed).flatMap(UInt64.init)" in queue_view
    assert ".disabled(editSeedIsInvalid)" in queue_view and "guard !editSeedIsInvalid else { return }" in queue_view
    # macOS 14+ ignores the activation flag; the deprecated call must not return.
    assert not [p for p in production.rglob("*.swift") if "activate(ignoringOtherApps:" in p.read_text()]
    # Rows render on every progress tick: no file-system call in the list body.
    assert "FileManager" not in queue_view[:queue_view.index("        .task(id: upscaleSourcePaths) {")]
    assert "FileManager" not in queue_view[queue_view.index("    private var upscaleSourcePaths:"):]
    assert "if missingSources.contains(source.path) {" in queue_view
    region_editor = (production / "Views/Generate/RegionCompositionEditor.swift").read_text()
    assert region_editor.count("GenerateViewModel.seedDigits(seedText).flatMap(UInt64.init)") == 2
    assert "guard issue == nil else { return }" in region_editor and ".disabled(issue != nil)" in region_editor
    assert "fitsSheet: Self.fitsSheetCover(recipe)" in (production / "Views/Library/LibraryView.swift").read_text()
    # Model readiness validates the registry (safetensors headers, possibly on a NAS): views may
    # only reach it through the detached helper, never per body evaluation.
    training_service = (production / "Services/TrainingService.swift").read_text()
    readiness = training_service[training_service.index("    static func modelReadiness(tier: ModelTier) async"):]
    assert "await Task.detached(" in readiness.split("\n    }\n", 1)[0]
    assert "private static func baseModelPresent(" in training_service
    assert "private static func validationModelPresent(" in training_service
    # An interrupted run is stored as Paused while nothing runs: its review (compare matrix,
    # publish, reveal) must not wait for a Resume. Live-only UI keys on the active trainer.
    run_view = (production / "Views/Training/RunView.swift").read_text()
    assert "guard let run, !isActive else { matrix = nil; diskStats = nil; return }" in run_view
    assert "if isActive { progressSection(run) }" in run_view and "            if isActive {\n                // Live: compact chips only" in run_view
    comparison = production / "Views/Training/CheckpointCompareView.swift"
    comparison.write_text(comparison.read_text() + (fixture_sources / "CompareHooks.swift").read_text())
    decoder = production / "Services/WorkshopDatasetService.swift"
    original = decoder.read_text()
    signature = "    nonisolated static func thumbnail(at url: URL, maxPixel: Int = 280) async -> NSImage? {"
    assert original.count(signature) == 1
    decoder.write_text(original.replace(signature, signature + '\n        if maxPixel == 1200, url.lastPathComponent == "compare-0-0.png" {\n            await Task.detached { try? await Task.sleep(for: .seconds(1)) }.value\n        }'))
    bundle = work / "Bundle.swift"
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: ProcessInfo.processInfo.environment["TYPHOON_FIXTURE_BUNDLE"]!)! }\n')
    sources = [p for p in production.rglob("*.swift") if p.relative_to(production).as_posix() != "App/TyphoonminigenApp.swift"]
    cmd = ["xcrun", "swiftc", "-j", "4", "-module-cache-path", str(work / "module-cache"), "-swift-version", "6", "-parse-as-library"] + args
    cmd += list(map(str, sources))
    cmd += [str(bundle), str(fixture_sources / "UXChecks.swift")]
    cmd += [str(fixture_sources / "GenerationFixture.swift")]
    cmd += [str(root / "Tests/ExternalModelChecks/ModelTensorFixtures.swift")]
    cmd += [str(fixture_sources / "GenerationRecoveryChecks.swift"), str(fixture_sources / "LiveUIChecks.swift"), str(fixture_sources / "CustomPreviewChecks.swift")]
    products = root / ".build-xcode/Build/Products/Release"
    cmd += [str(path) for path in products.glob("*.o") if path.name != "Typhoonminigen.o"]
    executable = work / ("TyphoonUXChecks" + uuid.uuid4().hex)
    cmd += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(executable)]
    result = subprocess.run(cmd, capture_output=True, text=True)
    (work / "build.log").write_text(result.stdout + result.stderr)
    if result.returncode: print(result.stderr[-7000:]); raise SystemExit(result.returncode)
    (work / "mlx.metallib").symlink_to(next(products.glob("mlx-swift_Cmlx.bundle/**/default.metallib")))
    fixture = work / "fixtures"; fixture.mkdir()
    (fixture / ".isolation-id").write_text(str(uuid.uuid4()))
    (fixture / "Temporary").mkdir()
    print("Fixture prepared", fixture.relative_to(root), flush=True)
    native_temp = pathlib.Path(subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()).resolve() / "TemporaryItems"
    native_temp.mkdir(exist_ok=True)
    native_pattern = "^" + re.escape(str(native_temp / ("NSIRD_" + executable.name + "_"))) + "[^/]+(/|$)"
    library = pathlib.Path.home() / "Library"
    denied = [library / category / name for category in ["Application Support", "Caches", "Logs", "HTTPStorages"]
              for name in ["Typhoonminigen", "Typhoonminigen3", "com.personal.typhoonminigen", "com.personal.typhoonminigen.storage3"]]
    denied += [library / "Keychains", pathlib.Path.home() / ".cache/huggingface"]
    profile = work / "runtime.sb"
    profile.write_text('(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n' +
        '(allow file-write* (subpath ' + json.dumps(str(fixture.resolve())) + ') (literal "/dev/null"))\n' +
        '(allow file-write* (regex ' + json.dumps(native_pattern) + '))\n' +
        ''.join('(deny file-read-data (subpath ' + json.dumps(str(p)) + '))\n' for p in denied) +
        ''.join('(deny file-read-data (regex ' + json.dumps('^' + re.escape(str(library / category)) + '/(Typhoonminigen|com\\.personal\\.typhoonminigen)[^/]*(/|$)') + '))\n'
                for category in ["Application Support", "Caches", "Logs", "HTTPStorages"]) +
        '(deny file-read-data (regex ' + json.dumps('^' + re.escape(str(library / 'Preferences/com.personal.typhoonminigen')) + '.*') + '))\n')
    env = {key: value for key, value in os.environ.items() if not any(part in key.upper() for part in ["TOKEN", "SECRET", "PASSWORD", "API_KEY"])}
    env.update(TYPHOON_ISOLATED="1", TYPHOON_TEST_ROOT=str(fixture.resolve()), TMPDIR=str(fixture / "Temporary") + "/",
               TYPHOON_FIXTURE_BUNDLE=str(next(products.glob("Typhoonminigen_Typhoonminigen.bundle"))), CI_DISABLE_NETWORK_MONITOR="1")
    import plistlib
    app = work / "UX Memory Check.app"; mac = app / "Contents/MacOS"; mac.mkdir(parents=True)
    shutil.copy2(executable, mac / executable.name)
    (mac / "mlx.metallib").symlink_to((work / "mlx.metallib").resolve())
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier":"local.typhoon.ux-check-"+uuid.uuid4().hex,"CFBundleExecutable":"EditorCheckLauncher","CFBundleName":executable.name,"CFBundlePackageType":"APPL","NSHighResolutionCapable":True}))
    launch = "#!/bin/sh\n" + "".join("export "+k+"="+shlex.quote(env[k])+"\n" for k in ["TYPHOON_ISOLATED","TYPHOON_TEST_ROOT","TMPDIR","TYPHOON_FIXTURE_BUNDLE","CI_DISABLE_NETWORK_MONITOR"])
    launch += "cd "+shlex.quote(str(work))+"\nexec /usr/bin/sandbox-exec -f "+shlex.quote(str(profile))+" "+shlex.quote(str(mac/executable.name))+" > "+shlex.quote(str(fixture/"native.log"))+" 2>&1\n"
    (mac / "EditorCheckLauncher").write_text(launch); (mac / "EditorCheckLauncher").chmod(0o755)
    import hashlib
    snapshot = {str(p.relative_to(production)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sources}
    (work / "source-hashes.json").write_text(json.dumps(snapshot,indent=2))
    if options.interactive: (fixture / "interactive").touch()
    print("Isolated app prepared", app.relative_to(root), flush=True)
    if options.run_cpu_ui:
        subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), str(executable)], cwd=work, env=env, check=True)
