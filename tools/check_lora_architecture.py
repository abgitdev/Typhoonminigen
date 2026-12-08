"""Check actual LoRA alias algebra and publication recovery with tiny synthetic adapters."""
import argparse
from pathlib import Path
import shlex
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--build-log", required=True, type=Path)
options = parser.parse_args()
root = Path(__file__).resolve().parents[1]
products = root / ".build-xcode/Build/Products/Release"


def method(source, declaration):
    start = source.index(declaration)
    depth, end = 0, source.index("{", start)
    while True:
        depth += {"{": 1, "}": -1}.get(source[end], 0)
        end += 1
        if depth == 0:
            return source[start:end]


view_model = (root / "Sources/Typhoonminigen/ViewModels/LoRAViewModel.swift").read_text()
# A URL import consumes its download; repository/file bookkeeping must not stay behind,
# and a refused import removes the downloaded file before the staging sweep.
remote = method(view_model, "func downloadRemote()")
assert "retainTransferState: false" in remote, "LoRA URL import keeps download bookkeeping"
refused = remote.split("} catch {", 1)[1].split("throw error", 1)[0]
assert "removeItem(at: importURL)" in refused and "removeItem(at: fileURL)" in refused \
    and "sweepURLImportStaging()" in refused, "refused LoRA URL import leaves the downloaded file in staging"
# Staged names are digests; failures sweep; launch drops old readable folders.
assert "privateNames: true" in remote and "ResumableDownloader.privateStagingName(" in remote, \
    "LoRA URL import stages under readable repository/file names"
assert remote.rsplit("} catch {", 1)[1].split("guard run == urlRun", 1)[0].count("sweepURLImportStaging()") == 1, \
    "a failed LoRA URL import does not sweep its emptied staging folder"
sweep = method(view_model, "nonisolated static func sweepURLImportStaging()")
assert "AppOperationGate.shared.beginOperation()" in sweep \
    and sweep.index("AppOperationGate.shared.beginOperation()") < sweep.index("sweepPrivateStaging("), \
    "URL-import staging sweep runs outside the operation gate (races Remove all data, outlives Quit)"
maintenance = (root / "Sources/Typhoonminigen/Services/MaintenanceService.swift").read_text()
staging_block = maintenance.split('let staging = AppPaths.loras.appendingPathComponent(".url-import"', 1)[1].split("if freed > 0", 1)[0]
assert "removeItem(at: staging)" not in staging_block and "rmdir(staging.path)" in staging_block \
    and "rmdir(dir.path)" in staging_block, "launch sweep removes 'empty' URL-import folders recursively"
print("PASS: URL-import sweeps run under the operation gate and remove empty folders with rmdir")
app = (root / "Sources/Typhoonminigen/App/TyphoonminigenApp.swift").read_text()
assert "LoRAViewModel.sweepURLImportStaging()" in method(app, "func applicationDataDidBecomeReady()"), \
    "launch does not sweep URL-import staging"
print("PASS: LoRA URL import requests no retained transfer state and cleans up a refused import")
# The import enforces the repository's published SHA-256 of the chosen file.
assert "expectedSHA256: expectedSHA256" in remote and "remote?.sha256" in remote, \
    "LoRA URL import ignores the published SHA-256"
print("PASS: LoRA URL import passes the published SHA-256 to the downloader")
# Export package replaces an existing destination through the Trash, never removeItem.
export = method(view_model, "func exportPackage(_ item: LoRAItem)")
assert "removeItem(at: dest)" not in export and "trashItem(at: dest" in export, \
    "Export package permanently deletes an existing destination folder"
print("PASS: Export package moves a replaced destination to the Trash")
tokens = shlex.split(next(line for line in options.build_log.read_text().splitlines()
                         if "swiftc" in line and "-module-name Typhoonminigen " in line))
flags = []; i = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [str(Path(t).resolve()) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while i < len(tokens):
    if tokens[i] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and i + 1 < len(tokens):
        flags += tokens[i:i + 2]; i += 2
    else: i += 1
with tempfile.TemporaryDirectory(prefix="typhoon-lora-architecture-") as folder:
    work = Path(folder)
    source = root / "Sources/Typhoonminigen"
    files = [source / name for name in ["Models/LoRAItem.swift", "Services/SafetensorsInspector.swift", "Services/LoRAStore.swift", "Services/StoredPath.swift", "Services/PreservedJSON.swift", "Services/AppOperationGate.swift", "Services/SingleFileMaterializer.swift"]]
    files += [root / "Tests/AuditChecks/LoRAArchitectureChecks.swift"]
    command = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library"] + flags + list(map(str, files))
    command += [str(p) for p in products.glob("*.o") if p.name != "Typhoonminigen.o"]
    command += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(work / "checks")]
    subprocess.run(command, check=True)
    (work / "mlx.metallib").symlink_to(next(products.glob("mlx-swift_Cmlx.bundle/**/default.metallib")))
    subprocess.run([str(work / "checks"), str(work / "fixtures")], cwd=work, check=True, timeout=60)
