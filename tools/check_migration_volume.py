"""Check a larger synthetic migration and real write refusals without opening the app."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="typhoon-migration-volume-") as folder:
    work = Path(folder)
    services = root / "Sources/Typhoonminigen/Services"
    sources = [services / (name + ".swift") for name in ["StoredPath", "FileDigest", "DataMigration"]]
    sources += [root / "Sources/Typhoonminigen/Localization/L10n.swift",
                root / "Tests/AuditChecks/LocalizationFixture.swift",
                root / "Tests/AuditChecks/MigrationVolumeChecks.swift"]
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", *map(str, sources), "-o", str(work / "checks")], check=True)
    subprocess.run([str(work / "checks"), str(work / "fixture")], check=True, timeout=180)
