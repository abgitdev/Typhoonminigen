"""Launch the complete built UI with synthetic data, fake credentials and OS write/network confinement."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--seconds", type=int, default=180)
parser.add_argument("--fixture", type=Path, help="Reuse an explicitly marked fixture under this checkout's .local-work")
parser.add_argument("--migration-ui", action="store_true", help="Seed an empty legacy library and exercise the startup migration notice")
parser.add_argument("--rollback-fixture", action="store_true", help="Exercise rollback of the explicitly reused fixture")
options = parser.parse_args()
if not 1 <= options.seconds <= 600:
    raise SystemExit("Choose 1–600 seconds")
if options.rollback_fixture and not options.fixture:
    raise SystemExit("Rollback needs an explicitly selected test fixture")
root = Path(__file__).resolve().parents[1]
products = root / ".build-xcode/Build/Products/Release"
identity = uuid.uuid4()
work = root / ".local-work/isolated-app" / identity.hex
work.mkdir(parents=True)
if options.fixture:
    fixture = options.fixture.resolve()
    assert str(fixture).startswith(str(root / ".local-work") + "/")
    uuid.UUID((fixture / ".isolation-id").read_text().strip())
else:
    fixture = work / "data"; fixture.mkdir()
    (fixture / ".isolation-id").write_text(str(identity))
    (fixture / "Temporary").mkdir()
    (fixture / "preferences.plist").write_bytes(plistlib.dumps({}))
if options.migration_ui:
    legacy = fixture / "Library/Application Support/Typhoonminigen"
    legacy.mkdir(parents=True, exist_ok=True)
    if not (legacy / "generations.json").exists(): (legacy / "generations.json").write_text("[]")
app = work / "Typhoon Isolated Check.app"
process_name = "TyphoonFixture" + identity.hex
binary = app / "Contents/MacOS" / process_name
binary.parent.mkdir(parents=True)
shutil.copy2(products / "Typhoonminigen", binary)
resources = app / "Contents/Resources"; resources.mkdir()
for bundle in products.glob("*.bundle"):
    shutil.copytree(bundle, resources / bundle.name)
compatibility = app / "Contents/lib"
compatibility.mkdir()
# The isolated copy needs the same compiler compatibility runtime as the preview.
with (work / "runtime-copy.log").open("w") as log:
    subprocess.run(["xcrun", "swift-stdlib-tool", "--copy", "--scan-executable", str(binary),
                    "--platform", "macosx", "--destination", str(compatibility)],
                   stdout=log, stderr=log, check=True)
original = compatibility / "libswiftCompatibilitySpan.dylib.original"
if original.exists() and not (compatibility / "libswiftCompatibilitySpan.dylib").exists():
    original.rename(compatibility / "libswiftCompatibilitySpan.dylib")
(app / "Contents/Info.plist").write_bytes(plistlib.dumps({
    "CFBundleIdentifier": "org.typhoon.isolated." + identity.hex,
    "CFBundleExecutable": process_name, "CFBundleName": process_name,
    "CFBundleDisplayName": "Typhoon Isolated Check",
    "CFBundlePackageType": "APPL", "NSHighResolutionCapable": True,
    "CFBundleDevelopmentRegion": "en",
    "CFBundleLocalizations": sorted(p.stem for p in
        (root / "Sources/Typhoonminigen/Resources/Localization").glob("*.lproj") if p.is_dir()),
}))
profile = work / "isolation.sb"
library = Path.home() / "Library"
denied = [library / "Application Support/Typhoonminigen", library / "Application Support/Typhoonminigen3",
          library / "Keychains", Path.home() / ".cache/huggingface"]
native_temp = Path(subprocess.check_output(["getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()).resolve() / "TemporaryItems"
native_temp.mkdir(exist_ok=True)
# Foundation ignores TMPDIR for replacement-directory writes on macOS. Its process-name
# prefix is unique to this disposable executable, so no other app's temporary files qualify.
native_pattern = "^" + re.escape(str(native_temp / ("NSIRD_" + process_name + "_"))) + "[^/]+(/|$)"
profile.write_text('(version 1)\n(allow default)\n(deny network*)\n(deny file-write*)\n' +
    '(allow file-write* (subpath ' + json.dumps(str(fixture.resolve())) + ') (literal "/dev/null"))\n' +
    '(allow file-write* (regex ' + json.dumps(native_pattern) + '))\n' +
    ''.join('(deny file-read-data (subpath ' + json.dumps(str(p)) + '))\n' for p in denied))
env = {key: value for key, value in os.environ.items() if not any(part in key.upper() for part in ["TOKEN", "SECRET", "PASSWORD", "API_KEY"])}
env.update(TYPHOON_ISOLATED="1", TYPHOON_TEST_ROOT=str(fixture.resolve()),
           TMPDIR=str(fixture / "Temporary") + "/", CI_DISABLE_NETWORK_MONITOR="1")
if options.migration_ui: env["TYPHOON_ISOLATED_MIGRATION_UI"] = "1"
with (work / "launch.log").open("w") as log:
    subprocess.run(["codesign", "--force", "--deep", "--sign", "-", str(app)], stdout=log, stderr=log, check=True)
    # Prove the profile cannot write outside the declared fixture, before starting the UI.
    probe = subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), "/usr/bin/touch", str(work / "forbidden-write")], stdout=log, stderr=log)
    assert probe.returncode != 0 and not (work / "forbidden-write").exists()
    command = ["/usr/bin/sandbox-exec", "-f", str(profile), str(binary)]
    if options.rollback_fixture: command.append("--rollback-library")
    process = subprocess.Popen(command, env=env, stdout=log, stderr=log)
    (work / "launch.json").write_text(json.dumps({"pid": process.pid, "app": str(app), "fixture": str(fixture), "seconds": options.seconds}, indent=2))
    print("ISOLATED_APP: " + str(app), flush=True)
    print("FIXTURE: " + str(fixture), flush=True)
    try:
        try:
            code = process.wait(timeout=options.seconds)
            if code != 0: raise SystemExit("Isolated UI failed; see its private launch.log")
        except subprocess.TimeoutExpired:
            process.terminate(); process.wait(timeout=10)
        marker = fixture / "Library/Application Support/Typhoonminigen3/storage-format.json"
        if options.rollback_fixture:
            assert not marker.exists() and list(marker.parent.parent.glob("Typhoonminigen3.archive-*/storage-format.json")), "Rollback did not preserve its archive"
        else:
            assert marker.exists(), "Isolated app did not reach startup"
        print("Isolated UI stopped; data and diagnostics retained, temporary app removed.")
    finally:
        if process.poll() is None: process.kill(); process.wait()
        shutil.rmtree(app)
        for replacement in native_temp.glob("NSIRD_" + process_name + "_*"):
            if replacement.is_dir() and not replacement.is_symlink(): shutil.rmtree(replacement)
