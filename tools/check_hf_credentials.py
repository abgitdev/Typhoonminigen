#!/usr/bin/env python3
"""Exercise production credential branches with memory-only platform boundaries."""
from pathlib import Path
import os
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SERVICE = ROOT / "Sources/Typhoonminigen/Services"

def main():
    # The target plugin supplies TMPDIR and a writable compiler cache. Standalone
    # runs keep all generated sources and diagnostics in the ignored local tree.
    parent = None if os.environ.get("TYPHOON_CHECK_MODULE_CACHE") else ROOT / ".local-work/checks"
    if parent is not None:
        parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="credentials-", dir=parent) as temporary:
        work = Path(temporary)
        source = (SERVICE / "HFToken.swift").read_text()
        source = source.replace('AppRuntime.isIsolated ? nil : ProcessInfo.processInfo.environment["HF_TOKEN"]', "nil")
        source = source.replace("UserDefaults.standard", "FakeDefaults.standard")
        for operation in ("Update", "Add", "Delete", "CopyMatching"):
            source = source.replace("SecItem" + operation + "(", "FakeSecItem" + operation + "(")
        assert "ProcessInfo" not in source and "UserDefaults.standard" not in source
        injected = work / "HFTokenInjected.swift"
        injected.write_text(source)
        for name in ("home", "tmp"):
            (work / name).mkdir()
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(work / "home"), "TMPDIR": str(work / "tmp")}
        binary = work / "checks"
        commands = [
            ["/usr/bin/xcrun", "swiftc", "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "module-cache")),
             "-swift-version", "6", "-parse-as-library", str(SERVICE / "HFCredentialResolver.swift"),
             str(injected), str(ROOT / "Tests/HFCredentialMigrationChecks.swift"), "-o", str(binary)],
            [str(binary)],
        ]
        for command in commands:
            result = subprocess.run(command, capture_output=True, text=True, env=env, timeout=120)
            output = (result.stdout + result.stderr).replace(str(ROOT), "<project>").replace(str(Path.home()), "<home>")
            print(output, end="")
            if result.returncode:
                return result.returncode
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
