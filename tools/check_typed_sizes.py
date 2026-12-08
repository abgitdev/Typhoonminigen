#!/usr/bin/env python3
"""Check typed dimension validation and its Generate/Queue/engine wiring without launching the app."""
from pathlib import Path
import os
import platform
import subprocess
import tempfile

def declaration(text, marker):
    start = text.index(marker)
    brace = text.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return text[start:end]

root = Path(__file__).resolve().parents[1]
source = root / "Sources/Typhoonminigen"
atoms = (source / "Views/DesignSystem/Atoms.swift").read_text()
field = atoms[atoms.index("struct FxDimensionField:"):atoms.index("struct FxStepper:")]
assert "ReferenceSize.committed(" in field
assert ".onSubmit { commit() }" in field and ".onChange(of: focused)" in field
assert ".accessibilityLabel(label)" in field and "draftText.wrappedValue = String(value)" in field
generate = (source / "Views/Generate/GenerateView.swift").read_text()
assert generate.count("editableDimension: true, grain: vm.regionEnabled ? 32 : ReferenceSize.grain") == 2
assert "onGenerate: generateFromForm, onQueue: queueFromForm" in generate
for method, action in [("generateFromForm", "vm.generate()"), ("queueFromForm", "vm.addTaskToQueue()"),
                       ("saveCardFromForm", "saveCardDraft = vm.draftCardFromCurrentState()")]:
    body = declaration(generate, f"private func {method}()")
    assert body.index("commitDimensions()") < body.index(action)
queue = (source / "Views/Queue/QueueView.swift").read_text()
assert "FxDimensionField(label: label, value: value, text: text)" in queue
assert "ReferenceSize.committed(editWidthText, previous: editW)" in queue
assert "ReferenceSize.committed(editHeightText, previous: editH)" in queue
assert "editW.filter" not in queue and "editH.filter" not in queue
engine = (source / "Services/FluxEngine.swift").read_text()
assert "ReferenceSize.capped(width: req.width, height: req.height," in engine
assert "req.width / 32" not in engine and "req.height / 32" not in engine
assert "Self.displayNormalized(" in engine
with tempfile.TemporaryDirectory(prefix="typhoon-typed-sizes-") as temporary:
    folder = Path(temporary)
    vm = (source / "ViewModels/GenerateViewModel.swift").read_text()
    observers = "\n".join(declaration(vm, f"var {axis}: Int = 1024") for axis in ["width", "height"])
    tests = (root / "Tests/AuditChecks/TypedSizeChecks.swift").read_text()
    (folder / "Checks.swift").write_text(tests.replace("// PRODUCTION_SIZE_OBSERVERS", observers)
                                        .replace("// PRODUCTION_FIELD_COMMIT", declaration(field, "private func commit()")))
    subprocess.run([
        "xcrun", "swiftc", "-module-cache-path",
        os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(folder / "module-cache")),
        "-target", f"{platform.machine()}-apple-macos14.0", "-swift-version", "6", "-parse-as-library",
        str(source / "Services/ReferenceSize.swift"), str(source / "Models/RegionComposition.swift"),
        str(folder / "Checks.swift"), "-o", str(folder / "checks"),
    ], check=True)
    subprocess.run([str(folder / "checks")], check=True, timeout=30)
print("PASS: shared field Return/blur, Generate/Queue/card capture commits focused drafts, accessibility and engine /16 wiring")
