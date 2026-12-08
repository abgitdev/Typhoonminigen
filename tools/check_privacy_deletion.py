#!/usr/bin/env python3
"""Exercise production deletion/System actions with synthetic, isolated data; never run a model."""
import argparse
import importlib.util
import io
import tarfile
import hashlib
import difflib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--build-log", type=Path)
parser.add_argument("--source-revision", help="Compile a historical production snapshot with current regression cases")
parser.add_argument("--output-dir", type=Path, help="Ignored local directory for this round's evidence")
parser.add_argument("--case", action="append", dest="cases", help="Run only the named case(s)")
options = parser.parse_args()
root = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("privacy_logs", root / "Tests/AuditChecks/PrivacyLogChecks.py")
privacy_logs = importlib.util.module_from_spec(spec); spec.loader.exec_module(privacy_logs)
privacy_logs.check(root)
if not options.build_log:
    parser.error("--build-log is required for production integration checks")
products = root / ".build-xcode/Build/Products/Release"
lines = [line for line in options.build_log.read_text().splitlines()
         if "swiftc" in line and "-module-name Typhoonminigen " in line]
if not lines:
    raise SystemExit("Missing compiler configuration")
tokens = shlex.split(lines[-1]); flags = []; i = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i < len(tokens):
    if tokens[i] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and i + 1 < len(tokens):
        flags += tokens[i:i + 2]; i += 2
    else:
        i += 1
work_root = (options.output_dir or root / ".local-work/privacy-deletion").resolve()
if not work_root.is_relative_to((root / ".local-work").resolve()):
    raise SystemExit("Evidence directory must be inside this checkout's ignored .local-work")
work_root.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="integration-", dir=work_root) as folder:
    work = Path(folder)
    source_hashes = {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
                     for folder in [root / "Sources", root / "Tests/AuditChecks"] for p in folder.rglob("*") if p.is_file()}
    source_hashes["tools/check_privacy_deletion.py"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    (work_root / "tested-source-hashes.json").write_text(json.dumps(source_hashes, indent=2, sort_keys=True) + "\n")
    sources = work / "Sources"
    if options.source_revision:
        archive = subprocess.check_output(["git", "archive", options.source_revision, "Sources/Typhoonminigen"], cwd=root)
        snapshot = work / "snapshot"
        with tarfile.open(fileobj=io.BytesIO(archive)) as historical:
            historical.extractall(snapshot)
        shutil.copytree(snapshot / "Sources/Typhoonminigen", sources)
    else:
        shutil.copytree(root / "Sources/Typhoonminigen", sources)
    if options.source_revision:
        historical_hashes = {"Sources/Typhoonminigen/" + str(p.relative_to(sources)): hashlib.sha256(p.read_bytes()).hexdigest()
                             for p in sources.rglob("*") if p.is_file()}
        (work_root / "historical-source-hashes.json").write_text(json.dumps({"revision": options.source_revision, "hashes": historical_hashes}, indent=2, sort_keys=True) + "\n")
    # Access only the task handle to await the actual production Gallery methods.
    # The methods under test are neither replaced nor loosened.
    vm = sources / "ViewModels/GalleryViewModel.swift"
    vm.write_text(vm.read_text() + """
extension GalleryViewModel {
    func fixtureWaitForReload() async { await reloadTask?.value }
}
""")
    generate = sources / "ViewModels/GenerateViewModel.swift"
    generate.write_text(generate.read_text() + """
extension GenerateViewModel {
    func fixtureRecordDescriptionSource(_ url: URL) { describedReferencePaths.insert(url.path) }
    func fixtureSavedGeneration(_ id: UUID, item: QueueItem) { rememberSavedGeneration(id, formRevision: item.formRevision) }
}
""")
    # Pause only at an epoch snapshot; an actual Gallery.reload runs before publication.
    marker = "        let epoch = GenerationThumbnailCache.epoch()\n"
    text = vm.read_text()
    assert text.count(marker) == 1, "Thumbnail reload fixture boundary changed"
    vm.write_text(text.replace(marker, marker + '''        if ProcessInfo.processInfo.environment["TYPHOON_TEST_THUMBNAIL_RELOAD_RACE"] == "1" {
            await ThumbnailReloadFixture.shared.pause()
        }
'''))
    # Controlled schedule: remove the source immediately after the real PNG write,
    # before the unchanged production existence check. Disabled for every other case.
    cache = sources / "Services/GenerationThumbnailCache.swift"
    marker = "        let url = try ImageSaver.savePNG(image, into: AppPaths.thumbnails, name: gen.imageFileName)\n"
    text = cache.read_text()
    assert text.count(marker) == 1, "Thumbnail race fixture boundary changed"
    cache.write_text(text.replace(marker, marker + '''        if ProcessInfo.processInfo.environment["TYPHOON_TEST_THUMBNAIL_RACE"] == "1" {
            try fm.removeItem(at: gen.imageURL)
        }
'''))
    # Keep short-seed precision assertions independent of the wall-clock second/minute:
    # a timestamp containing 42 legitimately matches the deletion seed 42.
    logger = sources / "Services/AppLog.swift"
    marker = "Self.timeFormatter.string(from: Date())"
    text = logger.read_text()
    assert text.count(marker) == 1, "Log fixture clock boundary changed"
    logger.write_text(text.replace(marker, "Self.timeFormatter.string(from: Date(timeIntervalSince1970: 946684861))") + """
// Fixture-only entry point for pre-fix legacy logs; production logging accepts literals only.
extension AppLog {
    static func fixtureLegacyInfo(_ message: String) { shared.write("INFO", message) }
}
""")
    adapters = []
    for relative in ["ViewModels/GalleryViewModel.swift", "ViewModels/GenerateViewModel.swift", "Services/GenerationThumbnailCache.swift", "Services/AppLog.swift"]:
        adapters.extend(difflib.unified_diff((root / "Sources/Typhoonminigen" / relative).read_text().splitlines(True),
                         (sources / relative).read_text().splitlines(True), fromfile=relative, tofile="test-copy/" + relative))
    (work_root / "snapshot-adapters.patch").write_text("".join(adapters))
    bundle = work / "Bundle.swift"
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: ProcessInfo.processInfo.environment["TYPHOON_FIXTURE_BUNDLE"]!)! }\n')
    files = [p for p in sources.rglob("*.swift") if p.relative_to(sources).as_posix() != "App/TyphoonminigenApp.swift"]
    harness = work / "PrivacyDeletionChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/PrivacyDeletionChecks.swift", harness)
    precision = work / "PrivacyPrecisionChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/PrivacyPrecisionChecks.swift", precision)
    parent_edits = work / "ParentEditPrivacyChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/ParentEditPrivacyChecks.swift", parent_edits)
    private_assets = work / "PrivateAssetDeletionChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/PrivateAssetDeletionChecks.swift", private_assets)
    reference_recipes = work / "ReferenceRecipePrivacyChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/ReferenceRecipePrivacyChecks.swift", reference_recipes)
    library_storage = work / "LibraryStorageChecks.swift"
    shutil.copy2(root / "Tests/AuditChecks/LibraryStorageChecks.swift", library_storage)
    executable = work / ("TyphoonPrivacy" + uuid.uuid4().hex)
    command = ["xcrun", "swiftc", "-module-cache-path", str(work / "module-cache"), "-swift-version", "6", "-parse-as-library"] + flags
    command += list(map(str, files + [bundle, harness, precision, parent_edits, private_assets, reference_recipes, library_storage]))
    command += [str(p) for p in products.glob("*.o") if p.name != "Typhoonminigen.o"]
    command += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(executable)]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (work_root / "integration-build.log").write_text(result.stdout)
    if result.returncode:
        print(result.stdout[-12000:]); raise SystemExit(result.returncode)
    native_temp = Path(subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()).resolve() / "TemporaryItems"
    native_temp.mkdir(exist_ok=True)
    native_pattern = "^" + re.escape(str(native_temp / ("NSIRD_" + executable.name + "_"))) + "[^/]+(/|$)"
    env = {key: value for key, value in os.environ.items() if not any(part in key.upper() for part in ["TOKEN", "SECRET", "PASSWORD", "API_KEY"])}
    env.update(TYPHOON_ISOLATED="1", TYPHOON_FIXTURE_BUNDLE=str(next(products.glob("Typhoonminigen_Typhoonminigen.bundle"))),
               CI_DISABLE_NETWORK_MONITOR="1")
    (work / "mlx.metallib").symlink_to(next(products.glob("mlx-swift_Cmlx.bundle/**/default.metallib")))
    results = []
    (work_root / "integration-results.json").write_text("[]\n")
    cases = ["managedReferenceSaveFailure", "managedReferenceCardSaveFailure", "managedReferenceGallery", "managedReferenceCard", "managedReferenceCardFirst", "managedReferenceCardReplicas", "managedReferenceRemoveAllData",
             "privateLoRALogs", "privateCardLogs", "privateLoRASidecars", "privateLoRAUnreadableBackup", "privateLoRAUnsafeBackup",
             "parentEditDelete", "parentEditAlias", "parentEditWriteFailure", "parentEditCrashBeforeWrite", "parentEditCrashAfterWrite",
             "galleryThumbnailReloadRace", "galleryDisplay", "delete", "deleteSelected", "deleteAll", "canvasDelete", "derivedCaptionDelete", "pendingRecipeDrop", "aliasReceiptDelete",
             "clearLogs", "clearCaches", "removeAllData", "removeAllDataCold", "startupOrphans", "cleanupFailure", "thumbnailPostWriteRace",
             "migrationRecoveryCopied", "migrationRecoveryPrepared", "removeAllDataLegacyOnly", "removeAllDataLinkedRoot", "removeAllDataLinkedFolders", "removeAllDataLinkDeep", "removeAllDataLinkInside", "removeAllDataLinkFirstLevel", "removeAllDataLinkDangling", "removeAllDataLinkMany", "removeAllDataUnreadable", "recoveryAliasReload", "recoveryAliasRepair",
             "precisionLogs", "precisionUnrelated", "precisionCoincidentSeed", "precisionExact", "precisionContains", "precisionEnhanced", "precisionEffective", "precisionTypedReceipt", "precisionHistoricalPrompt", "precisionWoman", "precisionRemix", "precisionReuseSeed", "precisionGeneratedForm", "precisionCaptionQueue",
             "libraryRepairQuarantine", "libraryReferenceStrays", "libraryDeleteDuringQuit",
             "libraryLargeClipboard", "libraryClearCacheFailure", "libraryCardCatalogUntouched",
             "libraryGalleryDeleteAtQuit", "libraryCanvasDeleteAtQuit"]
    if options.cases:
        assert all(case in cases for case in options.cases), "Unknown privacy fixture case"
        cases = options.cases
    for case in cases:
        fixture = work / case; fixture.mkdir()
        (fixture / ".isolation-id").write_text(str(uuid.uuid4()))
        (fixture / "Temporary").mkdir()
        profile = work / (case + ".sb")
        library = Path.home() / "Library"
        denied = [library / category / name for category in ["Application Support", "Caches", "Logs", "HTTPStorages"]
                  for name in ["Typhoonminigen", "Typhoonminigen3", "com.personal.typhoonminigen", "com.personal.typhoonminigen.storage3"]]
        denied += [library / "Keychains", Path.home() / ".cache/huggingface"]
        profile.write_text('(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n' +
            '(allow file-write* (subpath ' + json.dumps(str(fixture.resolve())) + ') (literal "/dev/null"))\n' +
            '(allow file-write* (regex ' + json.dumps(native_pattern) + '))\n' +
            ''.join('(deny file-read-data (subpath ' + json.dumps(str(p)) + '))\n' for p in denied) +
            ''.join('(deny file-read-data (regex ' + json.dumps('^' + re.escape(str(library / category)) + '/(Typhoonminigen|com\\.personal\\.typhoonminigen)[^/]*(/|$)') + '))\n'
                for category in ["Application Support", "Caches", "Logs", "HTTPStorages"]) +
        '(deny file-read-data (regex ' + json.dumps('^' + re.escape(str(library / 'Preferences/com.personal.typhoonminigen')) + '.*') + '))\n')
        env.update(TYPHOON_TEST_ROOT=str(fixture.resolve()), TMPDIR=str(fixture / "Temporary") + "/")
        phases = ["galleryDisplaySave", "galleryDisplayRestart"] if case == "galleryDisplay" else [case]
        if case.startswith("parentEdit"):
            phases = [case, "parentEditRecover"]
        phase_output = []
        for phase in phases:
            result = subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), str(executable), phase], cwd=work, env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=90)
            phase_output.append(result.stdout)
            if phase in ("parentEditCrashBeforeWrite", "parentEditCrashAfterWrite"):
                if result.returncode != 73:
                    # A missed crash boundary must not become a false PASS.
                    result.returncode = result.returncode or 1
                    break
                continue
            if result.returncode:
                break
        result.stdout = "".join(phase_output)
        (work_root / ("integration-" + case + ".log")).write_text(result.stdout)
        if result.returncode:
            results.append({"case": case, "result": "FAIL", "exit_code": result.returncode})
            (work_root / "integration-results.json").write_text(json.dumps(results, indent=2) + "\n")
            shutil.copytree(fixture, work_root / ("failed-fixture-" + case + "-" + uuid.uuid4().hex), symlinks=True)
            print(result.stdout[-10000:]); raise SystemExit(result.returncode)
        print(result.stdout.strip())
        results.append({"case": case, "result": "PASS"})
        (work_root / "integration-results.json").write_text(json.dumps(results, indent=2) + "\n")
    # macOS protects enumeration of TemporaryItems even from the parent runner. Do
    # not use glob as evidence of absence: it silently returns no matches on EPERM.
    # Only this executable's unique NSIRD prefix is writable outside the fixture;
    # its native scratch is explicitly outside the verified byte-scan scope.
    (work_root / "integration-results.json").write_text(json.dumps(results, indent=2) + "\n")
    print("PASS: all isolated production privacy integration cases")
