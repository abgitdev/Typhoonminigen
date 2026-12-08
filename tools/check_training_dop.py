#!/usr/bin/env python3
"""Check DOP teacher/base equality on random tiny CPU tensors against the selected build.

Uses existing compiler configuration and linked dependencies; never resolves packages,
loads model files, starts the application, or reads a user's training data.
"""
import argparse
from pathlib import Path
import os
import json
import shlex
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--static-only", action="store_true",
                    help="Check source integration without requiring existing build artifacts")
parser.add_argument("--build-log", type=Path)
parser.add_argument("--derived-data", type=Path)
parser.add_argument("--configuration", choices=["Debug", "Release"], default="Release")
options = parser.parse_args()
root = Path(__file__).resolve().parents[1]
engine = root.parent / "flux-2-swift-mlx-patched"
source = (engine / "Sources/Flux2Core/Training/Model/LoRALinear.swift").read_text()
for required in [
    "private var scaleBeforeDOP: Float?",
    "if scaleBeforeDOP == nil { scaleBeforeDOP = loraScale }",
    "loraScale = scaleBeforeDOP ?? originalLoraScale",
    "scaleBeforeDOP = nil",
    "modules().compactMap { $0 as? LoRAInjectedLinear }",
    "for lora in injectedLoRALinears { lora.loraScale = scale }",
    "for lora in injectedLoRALinears { lora.disableForDOP() }",
    "for lora in injectedLoRALinears { lora.restoreAfterDOP() }",
]:
    assert required in source, "DOP scale integration is missing: " + required
assert (root / "patches/0014-dop-adapter-scale-preservation.patch").is_file()
assert (root / "Tests/LoRAChecks/LoRADOPChecks.swift").is_file()
if options.static_only:
    print("PASS: DOP scale integration guard (source only; numerical regression runs separately)")
    raise SystemExit(0)
if options.build_log is None:
    parser.error("--build-log is required for the numerical regression")
products = ((options.derived_data or root / ".build-xcode") / "Build/Products" / options.configuration).resolve()
lines = [line for line in options.build_log.read_text().splitlines()
         if "swiftc" in line and "-module-name Typhoonminigen " in line]
if not lines:
    raise SystemExit("Missing application compiler configuration in the selected build log")
tokens = shlex.split(lines[-1])
flags = []
index = 0
# Xcode logs a versioned SDK alias (MacOSX27.2.sdk) that swiftc cannot import Accelerate from.
tokens = [os.path.realpath(t) if option == "-sdk" else t for option, t in zip([""] + tokens, tokens)]
while index < len(tokens):
    if tokens[index] in ["-I", "-F", "-sdk", "-target", "-Xcc"] and index + 1 < len(tokens):
        flags += tokens[index:index + 2]
        index += 2
    else:
        index += 1
objects = sorted(path for path in products.glob("*.o") if path.name != "Typhoonminigen.o")
if not (products / "Flux2Core.o").is_file():
    raise SystemExit("Selected build has no Flux2Core object; build the application first")
with tempfile.TemporaryDirectory(prefix="typhoon-training-dop-") as directory:
    # macOS commonly returns /var/... while Seatbelt matches /private/var/....
    # Bind both TMPDIR and the sole writable sandbox root to the canonical path.
    work = Path(directory).resolve()
    binary = work / "checks"
    command = ["xcrun", "swiftc", "-module-cache-path", str(work / "module-cache"),
               "-swift-version", "6", "-parse-as-library", "-O"] + flags
    command += [str(root / "Tests/LoRAChecks/LoRADOPChecks.swift"), *map(str, objects)]
    command += ["-lc++", "-lsqlite3", "-framework", "Metal", "-framework", "Accelerate",
                "-framework", "MetalPerformanceShaders", "-o", str(binary)]
    subprocess.run(command, check=True)
    # MLX may initialize Metal even with the fixture's CPU default device.
    (work / "mlx.metallib").symlink_to(next(products.glob("mlx-swift_Cmlx.bundle/**/default.metallib")))
    # MLX may compile CPU kernels in TMPDIR. Keep these writes in the fixture.
    scratch = work / "runtime"
    scratch.mkdir()
    profile = work / "runtime.sb"
    profile.write_text('(version 1)\n(allow default)\n(deny network*)\n'
                       '(deny file-write*)\n(allow file-write* (literal "/dev/null") '
                       '(subpath ' + json.dumps(str(scratch)) + '))\n')
    subprocess.run(["/usr/bin/sandbox-exec", "-f", str(profile), str(binary)],
                   cwd=work, env=dict(os.environ, TMPDIR=str(scratch) + "/"),
                   check=True, timeout=60)
