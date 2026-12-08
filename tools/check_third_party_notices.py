#!/usr/bin/env python3
"""Verify notice bytes, package pins, linked-module coverage and optional .app payload.

No network requests, model loading, account state or user library access.
"""
from __future__ import annotations
import argparse
import hashlib
import html
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Sources/Typhoonminigen/Resources/ThirdPartyNotices"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit("NOTICE CHECK FAILED: " + message)


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def contained(root: Path, name: str) -> Path:
    path = Path(name)
    require(not path.is_absolute() and ".." not in path.parts, "invalid notice path")
    result = (root / path).resolve()
    require(result.is_relative_to(root.resolve()), "notice path escapes its directory")
    return result


def extract(source: Path, mode: str) -> bytes:
    data = source.read_bytes()
    if mode == "block-comment":
        return data.split(b"*/", 1)[0] + b"*/\n"
    if mode == "before-pragma":
        return data.split(b"#pragma once", 1)[0]
    require(mode == "file", "unknown notice extraction")
    return data


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, help="Verify a built .app without launching it")
    parser.add_argument("--derived-data", type=Path, help="Also compare checkouts and the real app link file list")
    parser.add_argument("--configuration", default="Release")
    parser.add_argument("--engine", type=Path, default=ROOT.parent / "flux-2-swift-mlx-patched")
    parser.add_argument("--notice-dir", type=Path, default=SOURCE, help=argparse.SUPPRESS)
    parser.add_argument("--source-root", type=Path, default=ROOT, help=argparse.SUPPRESS)
    args = parser.parse_args()
    source_root = args.source_root.resolve()
    directory = args.notice_dir.resolve()
    manifest = json.loads((directory / "manifest.json").read_text())
    require(manifest["schema_version"] == 1, "unsupported manifest schema")
    pins = {pin["identity"]: pin for pin in json.loads((source_root / "Package.resolved").read_text())["pins"]}
    required_files = {"index.html", "manifest.json"}
    known_objects: set[str] = set()
    described_packages: set[str] = set()
    index = (directory / "index.html").read_text()
    require(digest(index.encode()) == manifest["index_sha256"], "notice viewer differs from its manifest")
    optional_models = manifest.get("optional_models", [])
    sam = next((model for model in optional_models if model["id"] == "sam21-tiny"), None)
    require(sam is not None, "SAM 2.1 Tiny optional-model notices are missing")
    require(sam["license"] == "Apache-2.0" and not sam.get("objects"), "SAM terms or separate model inventory changed")
    catalog = (source_root / "Sources/Typhoonminigen/Models/ModelSegmentationCatalog.swift").read_text()
    install = (source_root / "Sources/Typhoonminigen/Services/ModelInstallService.swift").read_text()
    document = (source_root / "THIRD_PARTY_LICENSES.md").read_text()
    require('static let revision = "' + sam["revision"] + '"' in catalog, "SAM model notice revision differs from the download pin")
    require("SAM 2.1 Tiny" in document and sam["revision"] in document and "Apache-2.0" in document,
            "designated notice document omits pinned SAM attribution")
    required_model_notices = {"models/sam21-tiny-README.md", "models/sam2-LICENSE.txt", "models/sam21-tiny-NOTICE.txt"}
    require({notice["file"] for notice in sam["notices"]} == required_model_notices, "SAM model card, full license or attribution missing")
    require('path: "README.md", size: 1508' in catalog
            and "4c08ea911cf81e7f14f0017d18530b7b2c3360604618754849ee985473575c17" in catalog
            and "files: ModelSegmentationCatalog.downloadFiles" in install,
            "SAM download omits the pinned original model card")
    require("ModelSegmentationCatalog.installNotices(at: staging)" in install
            and "ModelSegmentationCatalog.installNotices(at: final)" in install,
            "SAM install or resumed install omits offline notice material")
    require(digest(contained(directory, "models/sam21-tiny-README.md").read_bytes())
            == "4c08ea911cf81e7f14f0017d18530b7b2c3360604618754849ee985473575c17",
            "offline SAM model card differs from the pinned download")
    require('id="optional-models"' in index, "viewer lacks a separate optional model section")
    for component in manifest["components"] + optional_models:
        require(component["notices"], "component has no notice text: " + component["id"])
        known_objects.update(component.get("objects", []))
        identity = component.get("package_identity")
        if identity:
            described_packages.add(identity)
            require(identity in pins, "unknown package: " + identity)
            require(pins[identity]["state"]["revision"] == component["revision"], "package revision changed: " + identity)
            require(pins[identity]["state"]["version"] == component["version"], "package version changed: " + identity)
        for notice in component["notices"]:
            required_files.add(notice["file"])
            path = contained(directory, notice["file"])
            require(path.is_file(), "missing " + notice["file"])
            data = path.read_bytes()
            require(data and digest(data) == notice["sha256"], "changed " + notice["file"])
            require(html.escape(data.decode()) in index, "viewer omits " + notice["file"])
            checkout = notice.get("source_checkout")
            if checkout == "app":
                source = contained(source_root, notice["source_path"])
            elif checkout == "engine" and args.engine.is_dir():
                source = contained(args.engine, notice["source_path"])
            elif args.derived_data and checkout:
                source = contained(args.derived_data / "SourcePackages/checkouts" / checkout, notice["source_path"])
            else:
                continue
            require(source.is_file(), "missing source notice for " + component["id"])
            require(extract(source, notice["extraction"]) == data, "source notice changed: " + component["id"])
    excluded = set(manifest["not_linked_resolved_packages"])
    require(set(pins) == described_packages | excluded, "resolved package inventory changed")
    require(not described_packages & excluded, "ambiguous package inventory")
    actual = {str(path.relative_to(directory)) for path in directory.rglob("*") if path.is_file()}
    require(actual == required_files, "resource file inventory differs from manifest")
    if args.derived_data:
        lists = list((args.derived_data / "Build/Intermediates.noindex/Typhoonminigen.build" / args.configuration).rglob("Typhoonminigen.LinkFileList"))
        require(len(lists) == 1, "expected exactly one application link file list")
        linked = set(re.findall(r"/Products/[^/\s]+/([^\s]+\.o)", lists[0].read_text()))
        require(linked == known_objects, "linked dependency modules changed: " + ", ".join(sorted(linked ^ known_objects)))
        for identity in described_packages:
            component = next(c for c in manifest["components"] if c.get("package_identity") == identity)
            checkout = component["notices"][0]["source_checkout"]
            path = args.derived_data / "SourcePackages/checkouts" / checkout
            head = subprocess.check_output(["git", "-C", str(path), "rev-parse", "HEAD"], text=True).strip()
            require(head == component["revision"], "checkout revision changed: " + identity)
    if args.bundle:
        matches = list(args.bundle.glob("Contents/Resources/**/ThirdPartyNotices/manifest.json"))
        require(len(matches) == 1, "app must contain exactly one third-party notice directory")
        bundled = matches[0].parent
        found = {str(path.relative_to(bundled)) for path in bundled.rglob("*") if path.is_file()}
        require(found == required_files, "bundled notice inventory differs")
        for name in required_files:
            require(contained(bundled, name).read_bytes() == contained(directory, name).read_bytes(), "bundled notice differs: " + name)
        weights = [p for p in args.bundle.rglob("*") if p.suffix.lower() in {".safetensors", ".gguf", ".onnx", ".pth", ".pt"}]
        require(not weights, "model weights unexpectedly bundled; distribution scope must be reviewed")
    print(f"PASS: {len(manifest['components'])} software components, {len(optional_models)} optional model, {len(required_files) - 2} license/NOTICE files, pins and resource bytes")
    if args.derived_data:
        print(f"PASS: {len(known_objects)} actual linked dependency modules and pinned checkout notices")
    if args.bundle:
        print("PASS: final app notice viewer and exact resource payload; no model weights bundled")


if __name__ == "__main__":
    main()
