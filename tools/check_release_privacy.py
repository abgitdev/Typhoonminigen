#!/usr/bin/env python3
"""Reject build-machine home paths in a distributable application bundle."""
import argparse
import importlib.util
import sys
from pathlib import Path
import os
import subprocess
import tempfile

USER_ROOT = b"/" + b"Users" + b"/"


def scan(bundle):
    files = [path for path in bundle.rglob("*") if path.is_file()]
    if not files:
        raise ValueError("No application files found")
    rejected = sum(USER_ROOT in path.read_bytes() for path in files)
    if rejected:
        raise ValueError(f"Build-machine paths remain in {rejected} packaged file(s)")
    return len(files)


def check_logging(root):
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("privacy_logs", root / "Tests/AuditChecks/PrivacyLogChecks.py")
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)
    gate.check(root)


def self_test():
    # Verify the actual C/C++ macro used by dependency diagnostics. Swift's
    # debug-prefix mapping does not rewrite runtime #filePath literals.
    parent = None
    if not os.environ.get("TYPHOON_CHECK_MODULE_CACHE"):
        parent = Path(__file__).resolve().parents[1] / ".local-work/checks"
        parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="release privacy ", dir=parent) as temporary:
        work = Path(temporary).resolve()
        source = work / "probe.cpp"
        source.write_text('extern "C" int puts(const char *);\nint main() { puts(__FILE__); }\n')
        executable = work / "probe"
        result = subprocess.run(["xcrun", "clang++", "-ffile-prefix-map=" + str(work) + "=/src",
                                 str(source), "-o", str(executable)], capture_output=True)
        if result.returncode:
            raise ValueError("Compiler prefix-map fixture failed")
        result = subprocess.run([str(executable)], capture_output=True, check=True)
        if result.stdout.strip() != b"/src/probe.cpp":
            raise ValueError("Compiler did not remap its diagnostic file macro")
        bundle = work / "Fixture.app"
        bundle.mkdir()
        fixture = bundle / "binary"
        fixture.write_bytes(b"safe diagnostic /src/dependency/file.cpp")
        assert scan(bundle) == 1
        fixture.write_bytes(b"diagnostic " + USER_ROOT + b"synthetic-owner/source.cpp")
        try:
            scan(bundle)
        except ValueError:
            pass
        else:
            raise ValueError("Packaged path detector missed the fixture")
    print("PASS compiler diagnostic prefix mapping and packaged path detector")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if not options.bundle and not options.self_test:
        parser.error("Choose --bundle or --self-test")
    try:
        check_logging(Path(__file__).resolve().parents[1])
        if options.self_test:
            self_test()
        if options.bundle:
            print(f"PASS {scan(options.bundle)} packaged files contain no absolute user-home paths")
    except (OSError, subprocess.SubprocessError):
        raise SystemExit("RELEASE PRIVACY CHECK FAILED: could not complete the package check")
    except (ValueError, AssertionError) as error:
        raise SystemExit("RELEASE PRIVACY CHECK FAILED: " + str(error))
