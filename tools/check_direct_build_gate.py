#!/usr/bin/env python3
"""Run real direct Xcode against a copied fuse fault; never load ML dependencies.

Separate from preflight to avoid recursive builds. CI invokes this after the normal
application build. --output-dir retains private diagnostics when explicitly requested.
"""
from pathlib import Path
import argparse
import json
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--output-dir", type=Path)
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
package = json.loads(subprocess.check_output(["swift", "package", "dump-package"], cwd=root, text=True))
app = next(target for target in package["targets"] if target["name"] == "Typhoonminigen")
assert {"plugin": ["TyphoonBuildSafety", None]} in app.get("pluginUsages", []), "Application target lost its mandatory plugin"
plugin = next(target for target in package["targets"] if target["name"] == "TyphoonBuildSafety")
assert "buildTool" in plugin["pluginCapability"], "Safety plugin must be a build tool"

with tempfile.TemporaryDirectory(prefix="typhoon-direct-gate-") as temporary:
    work = Path(temporary)
    for name in [
        "Plugins/TyphoonBuildSafety/Plugin.swift", "tools/run_target_preflight.sh",
        "tools/check_build_preflight.sh", "tools/check_mistral_fuses.sh",
        "Sources/Typhoonminigen/Models/ModelTier.swift",
        "Sources/Typhoonminigen/Services/FluxEngine.swift",
        "Sources/Typhoonminigen/ViewModels/GenerateViewModel.swift",
    ]:
        destination = work / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, destination)
    tier = work / "Sources/Typhoonminigen/Models/ModelTier.swift"
    text = tier.read_text()
    assert "    case klein4B\n" in text
    tier.write_text(text.replace("    case klein4B\n", "    case klein4B\n    case dev\n", 1))
    (work / "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "TyphoonGateFixture", platforms: [.macOS(.v14)], targets: [
    .executableTarget(name: "TyphoonGateFixture", path: "Sources/Fixture", plugins: [.plugin(name: "TyphoonBuildSafety")]),
    .plugin(name: "TyphoonBuildSafety", capability: .buildTool(), path: "Plugins/TyphoonBuildSafety")
])
''')
    main = work / "Sources/Fixture/main.swift"
    main.parent.mkdir()
    main.write_text('print("Fixture must never compile with a broken fuse")\n')
    command = ["xcodebuild", "-scheme", "TyphoonGateFixture", "-destination", "platform=macOS",
               "-configuration", "Release", "-derivedDataPath", str(work / "derived"),
               "-disableAutomaticPackageResolution", "build"]
    result = subprocess.run(command, cwd=work, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
    objects = list((work / "derived").rglob("main.o"))
    outcome = {"exitCode": result.returncode, "pluginExecuted": "Apply build tool plug-in" in result.stdout,
               "fuseRejected": "FUSES BROKEN" in result.stdout, "targetObjects": len(objects)}
    if args.output_dir:
        args.output_dir.mkdir(parents=True, exist_ok=False)
        (args.output_dir / "xcodebuild.log").write_text(result.stdout)
        (args.output_dir / "result.json").write_text(json.dumps(outcome, indent=2) + "\n")
    assert result.returncode != 0 and outcome["pluginExecuted"] and outcome["fuseRejected"], "Direct build did not reject the copied fuse fault through the plugin"
    assert not objects, "Target compiled despite a failed mandatory preflight"
print("PASS: actual direct Xcode build rejects broken Mistral fuse through the mandatory target plugin before target compilation")
