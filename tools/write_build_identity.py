#!/usr/bin/env python3
"""Fingerprint the actual compilation inputs; no machine paths, logs or personal data."""
from pathlib import Path
import hashlib
import json
import argparse

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check", action="store_true")
options = parser.parse_args()

root = Path(__file__).resolve().parents[1]
output = root / "Sources/Typhoonminigen/Resources/BuildIdentity.json"

def digest(base, directory):
    paths = sorted(p for p in (base / directory).rglob("*") if p.is_file() and p != output)
    paths += [base / "Package.swift"]
    value = hashlib.sha256()
    for path in paths:
        value.update(str(path.relative_to(base)).encode() + b"\0")
        value.update(hashlib.sha256(path.read_bytes()).digest())
    return "sha256:" + value.hexdigest()

data = json.dumps({"schema": 1, "app": digest(root, "Sources"),
                   "engine": digest(root.parent / "flux-2-swift-mlx-patched", "Sources")}, indent=2) + "\n"
if not output.exists() or output.read_text() != data:
    if options.check:
        raise SystemExit("Build identities are stale. Run tools/write_build_identity.py before building.")
    output.write_text(data)
print("Build source identities prepared")
