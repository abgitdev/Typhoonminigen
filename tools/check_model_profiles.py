"""Compile the actual Models UI and run isolated profile checks without GUI or ML."""
import argparse
import pathlib
import shlex
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--build-log", required=True, type=pathlib.Path)
parser.add_argument("--render", action="store_true", help="Render synthetic Models profiles offscreen in all themes.")
options = parser.parse_args()
root = pathlib.Path(__file__).resolve().parents[1]
products = root / ".build-xcode/Build/Products/Release"
lines = [line for line in options.build_log.read_text().splitlines()
         if "swiftc" in line and "-module-name Typhoonminigen " in line]
if not lines:
    raise SystemExit("Missing compiler configuration")
tokens = shlex.split(lines[-1])
args = []
i = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [str(pathlib.Path(t).resolve()) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i < len(tokens):
    if tokens[i] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and i + 1 < len(tokens):
        args += tokens[i:i + 2]
        i += 2
    else:
        i += 1
sources = [
    "Localization/L10n.swift", "Services/ByteFormat.swift", "Models/ActionMessage.swift",
    "Models/ModelTier.swift", "Models/QualityPreset.swift", "Models/ModelBundleSelection.swift",
    "Models/ModelArtifactDetails.swift", "Models/ModelGenerationProfile.swift", "Models/ModelGenerationProfile+Catalog.swift", "Models/ModelSetupCatalog.swift",
    "Services/ModelSourceCatalog.swift", "Models/ModelSegmentationCatalog.swift","Models/VisionModelCatalog.swift", "Services/ModelImportService.swift", "Services/ExternalModelStore.swift",
    "Services/ExternalModelValidation.swift", "Services/SingleFileMaterializer.swift", "Services/ResumableDownloader.swift", "Services/ModelInstallService.swift",
    "ViewModels/ModelSetupController.swift", "Models/AppAppearance.swift", "App/AppVersion.swift",
    "Views/DesignSystem/Theme.swift", "Views/DesignSystem/Atoms.swift", "Views/Models/ModelsView.swift",
    "Services/ReferenceSize.swift",
]
# The tensor schema validator is a pure file checker with no GPU initialization.
sources += [str(path.relative_to(root / "Sources/Typhoonminigen"))
            for path in (root / "Sources/Typhoonminigen/Services").glob("ModelTensorCompatibility.swift")]
work_root = root / ".local-work/model-profiles"
work_root.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="checks-", dir=work_root) as folder:
    work = pathlib.Path(folder)
    sources += ["Services/StoredPath.swift", "Services/AppOperationGate.swift", "Services/AppRuntime.swift", "Services/PreservedJSON.swift", "Services/FileDigest.swift"]
    sources = list(dict.fromkeys(sources))
    cmd = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-D", "MODEL_SETUP_CHECKS"] + args
    cmd += [str(root / "Sources/Typhoonminigen" / source) for source in sources]
    cmd += [str(root / "Tests/ModelSetupChecks/ModelProfileChecks.swift")]
    cmd += [str(root / "Tests/ExternalModelChecks/ModelTensorFixtures.swift")]
    cmd += [str(path) for path in products.glob("*.o") if path.name != "Typhoonminigen.o"]
    cmd += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(work / "checks")]
    subprocess.run(cmd, check=True)
    subprocess.run([str(work / "checks"), str(work / "fixtures")]
                   + ([str(work_root / "renders")] if options.render else []), check=True)
