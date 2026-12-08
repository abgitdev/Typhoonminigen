#!/usr/bin/env python3
"""Exercise the exact telemetry sampling lifecycle and check that the window drives it;
check that idle states run no repeating animation.

No app launch, models, preferences or GPU. The system probes are a CPU-only stub; the
production start/stop/setSampling methods are compiled verbatim.
"""
from pathlib import Path
import os
import platform
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "Sources/Typhoonminigen"
service = (SOURCE / "Services/TelemetryService.swift").read_text()
sampling = service[service.index("    /// Idempotent — safe to call"):service.index("    private func pushHistory(")]
assert "func setSampling(_ visible: Bool)" in sampling
# Only a visible window in the active app samples; nothing starts the loop unconditionally.
content = (SOURCE / "Views/ContentView.swift").read_text()
assert "telemetry.start()" not in content
assert ".background(RenderWindowVisibility { windowVisible = $0; appActive = NSApplication.shared.isActive })" in content
assert ".onAppear { appActive = NSApplication.shared.isActive }" in content
# The first sample of a start or resume is taken off the main thread.
assert "TelemetryService.collect(" not in sampling[:sampling.index("loop = Task {")]
assert "NSApplication.didBecomeActiveNotification" in content and "NSApplication.didResignActiveNotification" in content
assert ".onChange(of: windowVisible && appActive) { _, shown in telemetry.setSampling(shown) }" in content
# Samples re-render telemetry leaves, not the Generate screen or the whole sidebar.
generate = (SOURCE / "Views/Generate/GenerateView.swift").read_text()
assert "telemetry.snapshot" not in generate and "TelemetryReader(telemetry: telemetry)" in generate
assert "telemetry.snapshot" not in content[content.index("private func sidebarTail("):content.index("private func tailText(")]
atoms = (SOURCE / "Views/DesignSystem/Atoms.swift").read_text()
assert ".drawingGroup(" not in atoms[atoms.index("struct Sparkline:"):atoms.index("struct Ring:")]
# A breathing dot redraws every frame: only work in progress may use it, never an idle state.
system = (SOURCE / "Views/System/SystemView.swift").read_text()
assert "live:" not in system
# The Logs panel is a snapshot taken on appear; it must not label a line as live.
assert 'L10n.tr("now")' not in system
assert "FxDot(tone: vm.isModelLoaded ? .ok : .idle)" in generate and "live: vm.isModelLoaded" not in generate
harness = (ROOT / "Tests/UXChecks/TelemetrySamplingChecks.swift").read_text()
assert harness.count("// PRODUCTION_SAMPLING") == 1
# The toggle and the rail read the same layout rules: the toggle's predicate and the rail's own test.
appearance = (SOURCE / "Models/AppAppearance.swift").read_text()
layout = appearance[appearance.index("enum WorkspaceLayout {"):]
layout = layout[:layout.index("\n}\n") + 3]
rail_fits = content[content.index("    static func railFits("):]
rail_fits = rail_fits[:rail_fits.index("\n    }\n") + 7]
assert "if railVisible && WorkspaceLayout.inlineTelemetry(width: availableWidth) {" in generate
assert "WorkspaceLayout.compactGenerate(width: viewport.size.width," in generate
assert "if section == .generate && railFits {" in content
assert ".frame(width: compact ? 62 : 206)" in (SOURCE / "Views/DesignSystem/Chrome.swift").read_text()
harness = harness.replace("// PRODUCTION_WORKSPACE_LAYOUT", layout).replace("    // PRODUCTION_RAIL_FITS", rail_fits)
with tempfile.TemporaryDirectory(prefix="typhoon-telemetry-sampling-") as folder:
    work = Path(folder)
    checks = work / "Checks.swift"
    checks.write_text(harness.replace("// PRODUCTION_SAMPLING", sampling))
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library",
                    "-target", f"{platform.machine()}-apple-macos14.0", "-module-cache-path",
                    os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "cache")),
                    str(SOURCE / "Models/TelemetrySnapshot.swift"), str(checks), "-o", str(work / "checks")],
                   check=True, cwd=ROOT)
    subprocess.run([str(work / "checks")], check=True, cwd=ROOT, timeout=60)
