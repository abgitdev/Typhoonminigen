#!/usr/bin/env python3
"""Check native own-bundle defaults without reading or writing the user's preference values."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import uuid
import json
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
DOMAIN = "com.personal.typhoonminigen"

def static_checks():
    runtime = (ROOT / "Sources/Typhoonminigen/Services/AppRuntime.swift").read_text()
    factory = runtime[runtime.index("private static func nativeDefaults("):runtime.index("/// The legacy domain")]
    assert factory.index("if Bundle.main.bundleIdentifier == domain { return .standard }") < factory.index("UserDefaults(suiteName: domain)")
    assert runtime.count("UserDefaults(suiteName: domain)") == 1
    for base in [ROOT / "Sources", ROOT / "Tests"]:
        for path in base.rglob("*.swift"):
            source = path.read_text()
            assert not re.search(r'UserDefaults\s*\(\s*suiteName:\s*"' + re.escape(DOMAIN) + r'"\s*\)', source), "Own-bundle suite constructor forbidden"
            assert not re.search(r'UserDefaults\s*\(\s*suiteName:[^\n]*\)\s*!', source), "Force-unwrapped defaults suite forbidden"
    print("PASS no own-bundle suite constructor or force-unwrapped defaults suite")

def check_native():
    parent = None if os.environ.get("TYPHOON_CHECK_MODULE_CACHE") else ROOT / ".local-work/checks"
    if parent is not None:
        parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="native-preferences-", dir=parent) as temporary:
        work = Path(temporary)
        env = {k: v for k, v in os.environ.items() if not k.startswith("TYPHOON_")
               and not any(part in k.upper() for part in ("TOKEN", "PASSWORD", "SECRET", "API_KEY"))}
        for mode, bundle_id in [("legacy", DOMAIN), ("current", DOMAIN + ".storage3")]:
            info = work / (mode + ".plist")
            info.write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle_id, "CFBundleName": "NativePreferencesReadOnly"}))
            executable = work / (mode + "-checks")
            command = ["xcrun", "swiftc", "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "cache")),
                       "-swift-version", "6", "-parse-as-library", str(ROOT / "Sources/Typhoonminigen/Services/AppRuntime.swift"),
                       str(ROOT / "Tests/AuditChecks/NativePreferencesReadOnlyChecks.swift"),
                       "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", str(info),
                       "-o", str(executable)]
            for args in [command, [str(executable), mode]]:
                result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=120)
                output = (result.stdout + result.stderr).replace(str(ROOT), "<project>").replace(str(Path.home()), "<home>")
                if result.returncode:
                    print(output)
                    raise SystemExit(result.returncode)
                if args[0] == str(executable):
                    print(result.stdout, end="")


def check_launched_lifecycle(build_log):
    lines = [line for line in build_log.read_text().splitlines()
             if "swiftc" in line and "-module-name Typhoonminigen " in line]
    if not lines:
        raise SystemExit("Missing compiler configuration")
    tokens = shlex.split(lines[-1]); flags = []; index = 0
    # Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
    tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
    while index < len(tokens):
        if tokens[index] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and index + 1 < len(tokens):
            flags += tokens[index:index + 2]; index += 2
        else:
            index += 1
    parent = ROOT / ".local-work/native-preferences-checks"
    parent.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="lifecycle-", dir=parent))
    sources = work / "Sources/Typhoonminigen"
    shutil.copytree(ROOT / "Sources/Typhoonminigen", sources)
    runtime = sources / "Services/AppRuntime.swift"
    original = runtime.read_text()
    # Force only the private app copy through native preferences. All file paths
    # remain confined to the launcher fixture; no real account boundary is used.
    modified = original.replace("try Context.resolve(ProcessInfo.processInfo.environment)", "Context(root: nil, identifier: nil)")
    modified = modified.replace('"com.personal.typhoonminigen.storage3"', "NativePreferencesFixture.currentDomain")
    modified = modified.replace('"com.personal.typhoonminigen"', "NativePreferencesFixture.legacyDomain")
    modified = modified.replace('?? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]', '?? NativePreferencesFixture.root.appendingPathComponent("Library")')
    modified = modified.replace('?? FileManager.default.temporaryDirectory', '?? NativePreferencesFixture.root.appendingPathComponent("Temporary")')
    assert modified != original
    runtime.write_text(modified)
    credential = sources / "Services/HFToken.swift"
    modified = credential.read_text().replace('"com.personal.typhoonminigen"', 'NativePreferencesFixture.legacyDomain')
    modified = modified.replace('AppRuntime.isIsolated ? nil : ProcessInfo.processInfo.environment["HF_TOKEN"]', 'nil')
    for operation in ("Update", "Add", "Delete", "CopyMatching"):
        modified = modified.replace("SecItem" + operation + "(", "FakeSecItem" + operation + "(")
    credential.write_text(modified)
    (work / "source-boundaries.json").write_text(json.dumps({
        "native_preferences": True, "native_keychain": False, "real_app_domains_accessed": False,
        "file_locations": "explicit launcher fixture", "production_maintenance": True}, indent=2))
    bundle = work / "Bundle.swift"
    bundle.write_text('import Foundation\nextension Bundle { static let module = Bundle(url: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Typhoonminigen_Typhoonminigen.bundle"))! }\n')
    products = ROOT / ".build-xcode/Build/Products/Release"
    fixture_products = work / ".build-xcode/Build/Products/Release"
    fixture_products.mkdir(parents=True)
    for product in products.glob("*.bundle"):
        (fixture_products / product.name).symlink_to(product.resolve())
    files = [p for p in sources.rglob("*.swift") if p.relative_to(sources).as_posix() != "App/TyphoonminigenApp.swift"]
    command = ["xcrun", "swiftc", "-j", "4", "-module-cache-path", str(work / "cache"), "-swift-version", "6", "-parse-as-library"] + flags
    command += list(map(str, files + [bundle, ROOT / "Tests/AuditChecks/NativePreferencesLifecycleChecks.swift"]))
    command += [str(p) for p in products.glob("*.o") if p.name != "Typhoonminigen.o"]
    command += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate", "-framework", "MetalPerformanceShaders", "-o", str(fixture_products / "Typhoonminigen")]
    result = subprocess.run(command, capture_output=True, text=True, timeout=360)
    (work / "build.log").write_text(result.stdout + result.stderr)
    if result.returncode:
        print((result.stdout + result.stderr)[-9000:].replace(str(ROOT), "<project>").replace(str(Path.home()), "<home>"))
        raise SystemExit(result.returncode)
    launcher = (ROOT / "tools/launch_isolated_app.py").read_text()
    # Retain the existing app packaging, unique identity, deny rules and child join.
    # Relaunch the SAME disposable app to verify persisted removal across processes.
    marker = '    process = subprocess.Popen(command, env=env, stdout=log, stderr=log)'
    assert launcher.count(marker) == 1
    launcher = launcher.replace(marker, '    env["TYPHOON_NATIVE_PREFERENCES_PHASE"] = "lifecycle"\n' + marker)
    start = launcher.index('        marker = fixture / "Library/Application Support/Typhoonminigen3/storage-format.json"')
    end = launcher.index('        print("Isolated UI stopped;', start)
    launcher = launcher[:start] + '''        assert code == 0, "Native preferences app failed"
        env["TYPHOON_NATIVE_PREFERENCES_PHASE"] = "relaunch"
        process = subprocess.Popen(command, env=env, stdout=log, stderr=log)
        assert process.wait(timeout=30) == 0, "Native preferences relaunch failed"
        assert (fixture / "native-defaults-passed").is_file(), "Native lifecycle checks did not complete"
''' + launcher[end:]
    # This non-isolated preferences test must not read the user's real app domains.
    at = 'env = {key: value for key, value in os.environ.items()'
    assert at in launcher
    launcher = launcher.replace(at, '''with profile.open("a") as extra:
    for original_domain in ["com.personal.typhoonminigen", "com.personal.typhoonminigen.storage3"]:
        extra.write('(deny file-read-data (regex ' + json.dumps('^' + re.escape(str(library / "Preferences" / original_domain)) + '.*') + '))\\n')
''' + at)
    scripts = work / "tools"; scripts.mkdir()
    (scripts / "launch_isolated_app.py").write_text(launcher)
    env = {k: v for k, v in os.environ.items() if not any(part in k.upper() for part in ("TOKEN", "PASSWORD", "SECRET", "API_KEY"))}
    result = subprocess.run(["python3", str(scripts / "launch_isolated_app.py"), "--seconds", "120"],
                            capture_output=True, text=True, env=env, timeout=170)
    (work / "launcher.log").write_text(result.stdout + result.stderr)
    # removePersistentDomain may leave an empty plist. These exact, newly generated
    # fixture domains are never reused; remove their empty on-disk residue too.
    for metadata in (work / ".local-work/isolated-app").glob("*/launch.json"):
        identity = uuid.UUID(hex=metadata.parent.name).hex
        domain = "org.typhoon.isolated." + identity
        for name in (domain, domain + ".storage3"):
            # Invalidate the daemon's test-domain cache before removing its empty
            # plist; unlink alone can be undone by a delayed CFPreferences write.
            subprocess.run(["/usr/bin/defaults", "delete", name], capture_output=True, timeout=10)
            preference = Path.home() / "Library/Preferences" / (name + ".plist")
            if preference.exists():
                preference.unlink()
    launch_logs = list((work / ".local-work/isolated-app").glob("*/launch.log"))
    for log in launch_logs:
        for line in log.read_text(errors="replace").splitlines():
            if line.startswith(("PASS ", "FAIL ")):
                print(line)
    if result.returncode:
        raise SystemExit("Native preferences app check failed; private diagnostics retained")
    print("PASS disposable app lifecycle and relaunch exited; only test-owned domains used")

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build-log", type=Path, help="Also launch the production credential/maintenance lifecycle with native throwaway preferences")
    options = parser.parse_args()
    static_checks()
    check_native()
    if options.build_log:
        check_launched_lifecycle(options.build_log)
