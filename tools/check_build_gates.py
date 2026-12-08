#!/usr/bin/env python3
"""Prove a broken Mistral fuse stops both supported build routes before Xcode.

Only a temporary copy is modified. The actual app and engine are never launched.
"""
from pathlib import Path
import os
import json
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="typhoon-build-gate-") as temporary:
    work = Path(temporary)
    for name in [
        "tools/build_app.sh", "tools/bundle_app.sh", "tools/check_build_preflight.sh",
        "tools/check_mistral_fuses.sh", "Sources/Typhoonminigen/Models/ModelTier.swift",
        "Sources/Typhoonminigen/Services/FluxEngine.swift",
        "Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift",
        "Sources/Typhoonminigen/App/AppVersion.swift",
    ]:
        destination = work / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, destination)
    tier = work / "Sources/Typhoonminigen/Models/ModelTier.swift"
    text = tier.read_text()
    assert "    case klein4B\n" in text
    tier.write_text(text.replace("    case klein4B\n", "    case klein4B\n    case dev\n", 1))
    fake_bin = work / "fake-bin"
    fake_bin.mkdir()
    marker = work / "xcode-invoked"
    shim = fake_bin / "xcodebuild"
    shim.write_text('#!/bin/sh\ntouch "$TYPHOON_GATE_SENTINEL"\nexit 0\n')
    shim.chmod(0o755)
    # This fixture controls the host process inventory as well as Xcode. The
    # real ps executable is forbidden when this check itself runs in a target
    # sandbox, and no real application/compiler is launched by these wrappers.
    process_shim = fake_bin / "ps"
    process_shim.write_text('#!/bin/sh\nif [ -n "${TYPHOON_PS_SENTINEL:-}" ]; then touch "$TYPHOON_PS_SENTINEL"; fi\nif [ "${TYPHOON_GATE_ACTIVE_RUNTIME:-}" = "1" ]; then printf "/synthetic/TyphoonRuntime\\n"; fi\n')
    process_shim.chmod(0o755)
    environment = dict(os.environ, PATH=str(fake_bin) + os.pathsep + os.environ["PATH"],
                       TYPHOON_GATE_SENTINEL=str(marker))
    environment.pop("TYPHOON_REQUIRE_IDLE_RUNTIME", None)
    app = work / "Existing.app"
    app.mkdir()
    sentinel = app / "preserve"
    sentinel.write_bytes(b"Existing application fixture")
    for tool, arguments in [
        ("build_app.sh", ["Release", str(work / "derived")]),
        ("bundle_app.sh", ["Release", str(app)]),
    ]:
        result = subprocess.run([str(work / "tools" / tool), *arguments], cwd=work,
                                env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, timeout=30)
        assert result.returncode != 0, tool + " accepted a broken Mistral fuse"
        assert "FUSES BROKEN" in result.stdout, tool + " failed for an unrelated reason: " + result.stdout
        assert not marker.exists(), tool + " invoked Xcode before rejecting the broken fuse"
        assert sentinel.read_bytes() == b"Existing application fixture", tool + " changed the existing app"
    # Capture the real wrapper's build arguments after a successful fixture preflight.
    # No package resolution or real application compilation occurs in this branch.
    (work / "tools/check_build_preflight.sh").write_text("#!/bin/bash\nexit 0\n")
    for helper in ["write_build_identity.py", "check_third_party_notices.py"]:
        (work / "tools" / helper).write_text("pass\n")
    shim.write_text('#!/usr/bin/env python3\nimport json, os, pathlib, sys\npathlib.Path(os.environ["TYPHOON_GATE_SENTINEL"]).write_text(json.dumps(sys.argv[1:]))\n')
    derived = work / "derived data"
    result = subprocess.run([str(work / "tools/build_app.sh"), "Release", str(derived)],
                            cwd=work, env=environment, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, "Successful wrapper fixture failed: " + result.stdout + result.stderr
    arguments = json.loads(marker.read_text())
    assert "-onlyUsePackageVersionsFromResolvedFile" in arguments
    assert "-disableAutomaticPackageResolution" in arguments
    for setting in ["OTHER_CFLAGS=", "OTHER_CPLUSPLUSFLAGS="]:
        flags = shlex.split(next(value[len(setting):] for value in arguments if value.startswith(setting)))
        assert "-ffile-prefix-map=" + str(derived.resolve()) + "=/build" in flags
        assert "-ffile-prefix-map=" + str(work) + "=/src/app" in flags
        assert "-ffile-prefix-map=" + str(Path.home()) + "=/build-home" in flags
    marker.unlink()
    for setting in [None, "0", "1"]:
        runtime_environment = dict(environment, TYPHOON_GATE_ACTIVE_RUNTIME="1")
        if setting is not None:
            runtime_environment["TYPHOON_REQUIRE_IDLE_RUNTIME"] = setting
        busy = subprocess.run([str(work / "tools/build_app.sh"), "Release", str(derived)],
                              cwd=work, env=runtime_environment,
                              capture_output=True, text=True, timeout=30)
        if setting == "1":
            assert busy.returncode != 0 and "Refusing compilation" in busy.stdout + busy.stderr
            assert not marker.exists(), "Opt-in active runtime guard reached Xcode"
        else:
            assert busy.returncode == 0, "Public build blocked an active runtime without opt-in: " + busy.stdout + busy.stderr
            assert marker.exists(), "Public build did not reach Xcode without runtime-guard opt-in"
            marker.unlink()
    idle = subprocess.run([str(work / "tools/build_app.sh"), "Release", str(derived)],
                          cwd=work, env=dict(environment, TYPHOON_REQUIRE_IDLE_RUNTIME="1"),
                          capture_output=True, text=True, timeout=30)
    assert idle.returncode == 0 and marker.exists(), "Opt-in runtime guard rejected an idle host"
    # Packaging replaces its destination, so it must refuse anything but an
    # absent path or a Typhoonminigen app bundle, and must default inside this checkout.
    pgrep = fake_bin / "pgrep"
    pgrep.write_text("#!/bin/sh\nexit 1\n")  # no running application in this fixture
    pgrep.chmod(0o755)
    home = work / "home"
    (home / "Desktop").mkdir(parents=True)
    bundle_environment = dict(environment, HOME=str(home))
    protected = work / "Applications"
    protected.mkdir()
    (protected / "keep").write_bytes(b"user data")
    folder_app = work / "Folder.app"
    folder_app.mkdir()
    (folder_app / "keep").write_bytes(b"user data")
    linked_app = work / "Linked.app"
    linked_app.symlink_to(protected)
    plain = work / "notes.txt"
    plain.write_bytes(b"user data")
    for destination, expected, builds in [(protected, "must be a path ending in .app", False),
                                          (plain, "must be a path ending in .app", False),
                                          (work, "must be a path ending in .app", False),
                                          (linked_app, "symbolic link", False),
                                          (folder_app, "is not a Typhoonminigen app bundle", True)]:
        marker.unlink(missing_ok=True)
        result = subprocess.run([str(work / "tools/bundle_app.sh"), "Release", str(destination)], cwd=work,
                                env=bundle_environment, capture_output=True, text=True, timeout=30)
        assert result.returncode != 0 and expected in result.stderr, (
            "bundle_app.sh accepted an unsafe destination " + str(destination) + ": " + result.stdout + result.stderr)
        assert marker.exists() == builds, "bundle_app.sh destination refusal happened at the wrong time"
        assert (protected / "keep").read_bytes() == b"user data" and (folder_app / "keep").read_bytes() == b"user data" \
            and plain.read_bytes() == b"user data" and linked_app.is_symlink(), "bundle_app.sh deleted a refused destination"
    # The default destination lives in the checkout's build folder; a failed assembly leaves
    # neither a partial bundle there nor anything on the Desktop.
    result = subprocess.run([str(work / "tools/bundle_app.sh"), "Release"], cwd=work,
                            env=bundle_environment, capture_output=True, text=True, timeout=30)
    assert result.returncode != 0, "fixture without build products packaged an app"
    assert not any((home / "Desktop").iterdir()), "bundle_app.sh wrote to the Desktop"
    leftovers = [p.name for p in (work / ".build-xcode").iterdir()] if (work / ".build-xcode").exists() else []
    assert "▸ assembling " + str(work / ".build-xcode/Typhoonminigen.app") in result.stdout and not leftovers, \
        "default packaging left a partial bundle or staging folder: " + str(leftovers) + result.stdout + result.stderr
    pgrep.unlink()
    # Exercise the actual mandatory helpers too: an unconditional guard here
    # would still block the public wrapper even if its own check were disabled.
    # Stop at the fake compiler, so no native compilation or app launch occurs.
    compiler = fake_bin / "xcrun"
    compiler.write_text('#!/bin/sh\ntouch "$TYPHOON_GATE_SENTINEL"\nexit 73\n')
    compiler.chmod(0o755)
    inventory_marker = work / "ps-invoked"
    for helper in ["check_mask_responsiveness.py", "check_editor_lifecycle_regressions.py",
                   "check_storage_review.py", "check_sam_lifecycle.py"]:
        for setting, context, active in [(None, None, "1"), ("0", None, "1"),
                                          ("1", None, "1"), ("1", None, "0"),
                                          ("1", "target-plugin", "1")]:
            marker.unlink(missing_ok=True)
            inventory_marker.unlink(missing_ok=True)
            helper_environment = dict(environment, TYPHOON_GATE_ACTIVE_RUNTIME=active,
                                      TYPHOON_PS_SENTINEL=str(inventory_marker))
            helper_environment.pop("TYPHOON_PREFLIGHT_CONTEXT", None)
            if setting is not None:
                helper_environment["TYPHOON_REQUIRE_IDLE_RUNTIME"] = setting
            if context is not None:
                helper_environment["TYPHOON_PREFLIGHT_CONTEXT"] = context
            result = subprocess.run([sys.executable, str(root / "tools" / helper)], cwd=root,
                                    env=helper_environment, capture_output=True, text=True, timeout=30)
            blocked = setting == "1" and context is None and active == "1"
            assert inventory_marker.exists() == (setting == "1" and context is None), (
                helper + " ran process inventory without host opt-in, or omitted an opted-in check")
            assert result.returncode != 0, helper + " unexpectedly bypassed the compiler-stop fixture"
            assert marker.exists() != blocked, (
                helper + " did not honor runtime-guard opt-in/context: " + str((setting, context, active))
                + "\n" + result.stdout + result.stderr)
print("PASS: host runtime exclusion is opt-in; default/disabled builds allow active apps and opted-in builds require idle runtime")
print("PASS: all four mandatory native helpers allow public busy builds, enforce opt-in idle policy, and avoid target-sandbox ps")
print("PASS: build-only and bundle routes reject a broken Mistral fuse before Xcode or bundle mutation")
print("PASS: bundle_app.sh refuses non-.app, symlinked and foreign destinations without deleting them; default stays in .build-xcode")
# The assembled Info.plist declares an application package.
script = (root / "tools/bundle_app.sh").read_text()
template = script.split('cat > "$APP/Contents/Info.plist" <<PLIST\n', 1)[1].split("\nPLIST\n", 1)[0]
info = plistlib.loads(template.replace("$VERSION", "1.0").replace("$BUILD", "1").encode())
assert info.get("CFBundlePackageType") == "APPL" and info.get("CFBundleInfoDictionaryVersion") == "6.0", \
    "bundle Info.plist lacks CFBundlePackageType/CFBundleInfoDictionaryVersion"
print("PASS: bundle Info.plist declares APPL package type and dictionary version 6.0")
print("PASS: wrapper preserves pinned versions and maps diagnostic paths, including spaced derived paths")
