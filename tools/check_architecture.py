"""CPU checks for storage isolation, recovery, provenance and model-output parsing."""
from pathlib import Path
import os
import subprocess
import tempfile
import time

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="typhoon-architecture-") as folder:
    work = Path(folder)
    source = root / "Sources/Typhoonminigen"
    files = [source / "Services" / (name + ".swift") for name in
             ["AppRuntime", "StoredPath", "PreservedJSON", "DataMigration", "StorageTransaction", "FileDigest"]]
    files += [source / "Localization/L10n.swift",
              root / "Tests/AuditChecks/LocalizationFixture.swift",
              source / "Models/Training/TrainingProvenance.swift",
              root.parent / "flux-2-swift-mlx-patched/Sources/FluxTextEncoders/ComparisonResponseParser.swift",
              root / "Tests/AuditChecks/ArchitectureChecks.swift"]
    command = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library"]
    if os.environ.get("TYPHOON_CHECK_MODULE_CACHE"):
        command += ["-module-cache-path", os.environ["TYPHOON_CHECK_MODULE_CACHE"]]
    subprocess.run(command + list(map(str, files)) + ["-o", str(work / "checks")], check=True)
    def run(name, *args, code=0):
        result = subprocess.run([str(work / "checks"), str(work / name), *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30)
        if result.returncode != code:
            raise RuntimeError(result.stdout[-5000:] or f"Unexpected exit {result.returncode}")
        if result.stdout: print(result.stdout.strip())
    run("pure")
    for phase in ["journal", "copied", "prepared", "committed-root"]:
        run("m-" + phase, "migration-crash", phase, code=93)
        run("m-" + phase, "migration-recover")
        run("m-" + phase, "migration-recover")
    for phase in ["journal", "files-staged", "index-written", "committed"]:
        run("t-" + phase, "transaction-crash", phase, code=93)
        run("t-" + phase, "transaction-recover", phase)
        run("t-" + phase, "transaction-recover", phase)
    owner = subprocess.Popen([str(work / "checks"), str(work / "lock"), "lock"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        for _ in range(100):
            if (work / "lock/ready").exists(): break
            time.sleep(.02)
        else: raise RuntimeError("First writer did not acquire lock")
        contender = subprocess.run([str(work / "checks"), str(work / "lock"), "try-lock"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        assert contender.returncode == 42, "Second process acquired the writer lease or failed unexpectedly"
    finally:
        (work / "lock/exit-owner").touch()
        owner.wait(timeout=35)
    run("lock", "try-lock")
    print("PASS: process-death recovery at 8 persistence boundaries; second writer refused; killed owner's lock released")
