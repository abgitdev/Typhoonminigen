"""Check gallery model receipts using actual persistence and a synthetic CPU image."""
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
work_root = root / ".local-work/model-profiles"
work_root.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="receipts-", dir=work_root) as folder:
    work = pathlib.Path(folder)
    production = work / "Sources"
    shutil.copytree(root / "Sources/Typhoonminigen", production)
    bundle = work / "Bundle.swift"
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(path: ProcessInfo.processInfo.environment["TYPHOON_FIXTURE_BUNDLE"]!)! }\n')
    sources = [p for p in production.rglob("*.swift") if p.relative_to(production).as_posix() != "App/TyphoonminigenApp.swift"]
    cmd = ["xcrun", "swiftc", "-module-cache-path", str(work / "module-cache"), "-swift-version", "6", "-parse-as-library"] + args
    cmd += list(map(str, sources))
    cmd += [str(bundle), str(root / "Tests/ModelSetupChecks/GenerationReceiptChecks.swift")]
    products = root / ".build-xcode/Build/Products/Release"
    cmd += [str(path) for path in products.glob("*.o") if path.name != "Typhoonminigen.o"]
    executable = work / ("TyphoonReceipts" + uuid.uuid4().hex)
    cmd += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(executable)]
    subprocess.run(cmd, check=True)
    fixture = work / "fixtures"; fixture.mkdir()
    (fixture / ".isolation-id").write_text(str(uuid.uuid4()))
    (fixture / "Temporary").mkdir()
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
    subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), str(executable)], cwd=work, env=env, check=True)
