"""Exercise real app stores and view models using synthetic data and explicit isolation."""
import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--build-log", required=True, type=Path)
options = parser.parse_args()
root = Path(__file__).resolve().parents[1]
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
work_root = root / ".local-work/architecture-checks"
work_root.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="app-", dir=work_root) as folder:
    work = Path(folder)
    sources = work / "Sources"
    shutil.copytree(root / "Sources/Typhoonminigen", sources)
    # Same-file test adapter can deliver events to the private production handler.
    # No production method is replaced or loosened for the test.
    vm = work / "TrainingViewModel.swift"
    vm.write_text((sources / "ViewModels/TrainingViewModel.swift").read_text() + """
extension TrainingViewModel {
    func fixtureArm(_ run: TrainingRun, session: UUID) {
        activeRunID = run.id; activeRun = run; runSessionID = session
    }
    func fixtureDeliver(_ event: TrainingService.RunEvent, runID: UUID, session: UUID) {
        acceptRunEvent(event, runID: runID, sessionID: session)
    }
    var fixtureStep: Int { activeRun?.runtime.currentStep ?? -1 }
}
""")
    bundle = work / "Bundle.swift"
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: ProcessInfo.processInfo.environment["TYPHOON_FIXTURE_BUNDLE"]!)! }\n')
    files = [p for p in sources.rglob("*.swift") if p.relative_to(sources).as_posix() not in
             ["App/TyphoonminigenApp.swift", "ViewModels/TrainingViewModel.swift"]]
    command = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library"] + flags
    command += list(map(str, files + [vm, bundle, root / "Tests/AuditChecks/AppArchitectureChecks.swift"]))
    command += [str(p) for p in products.glob("*.o") if p.name != "Typhoonminigen.o"]
    command += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(work / "checks")]
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    (work_root / "build.log").write_text(result.stdout)
    if result.returncode:
        print(result.stdout[-14000:]); raise SystemExit(result.returncode)
    fixture = work / "fixtures"; fixture.mkdir()
    (fixture / ".isolation-id").write_text(str(uuid.uuid4()))
    env = {key: value for key, value in os.environ.items() if not any(part in key.upper() for part in ["TOKEN", "SECRET", "PASSWORD", "API_KEY"])}
    env.update(TYPHOON_ISOLATED="1", TYPHOON_TEST_ROOT=str(fixture.resolve()),
               TYPHOON_FIXTURE_BUNDLE=str(next(products.glob("Typhoonminigen_Typhoonminigen.bundle"))),
               HF_TOKEN="synthetic-environment-override", CI_DISABLE_NETWORK_MONITOR="1")
    (work / "mlx.metallib").symlink_to(next(products.glob("mlx-swift_Cmlx.bundle/**/default.metallib")))
    result = subprocess.run([str(work / "checks")], cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=120)
    (work_root / "run.log").write_text(result.stdout)
    print(result.stdout[-12000:])
    raise SystemExit(result.returncode)
