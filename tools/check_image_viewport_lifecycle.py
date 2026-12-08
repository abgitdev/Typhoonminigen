#!/usr/bin/env python3
"""Run the exact viewport teardown and Generate monitor with CPU-only event sentinels.

No NSApplication, NSWindow, SwiftUI host, app preferences, model or GPU is used.
The native event/observer boundary is replaced with in-memory counters; the
production input state and uninstall method are compiled verbatim.
"""
from pathlib import Path
import os
import platform
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
def declaration(source, marker):
    start = source.index(marker)
    brace = source.index("{", start)
    depth, end = 1, brace + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]

source = (root / "Sources/Typhoonminigen/Views/Shared/ZoomableImageViewport.swift").read_text()
method = declaration(source, "        func uninstall() {")
assert "static func dismantleNSView(_ view: EventView, coordinator: ()) { view.uninstall() }" in source
# The Generate canvas monitor routes every event through the tested scope decision and
# is owned by a view that removes it on dismantle.
generate = (root / "Sources/Typhoonminigen/Views/Generate/GenerateView.swift").read_text()
assert generate.count("NSEvent.addLocalMonitorForEvents") == 1
monitor = declaration(generate, "final class MonitorView: NSView")
assert "onZoom: zoomResult, onPan: panResult" in generate
assert "static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.uninstall() }" in generate
assert "ImageViewportScrollAction.magnify(by: event.magnification)" in source and "ImageViewportScrollAction.route(" in source
# Every shared viewport pans with the middle button through the tested input state.
assert ".otherMouseDown, .otherMouseDragged, .otherMouseUp]" in source
assert source.index("guard event.buttonNumber == 2 else { return event }") < source.index("self.input.beginMiddleDrag(at: point)") \
    < source.index("guard let delta = self.input.dragMiddle(to: point) else { return event }") \
    < source.index("return self.input.endMiddleDrag() ? nil : event")
# At fit Generate's result does not move, and every route back to fit also clears the pan.
pan = declaration(generate, "private func panResult(by delta: CGSize)")
assert "resultZoom == 1" not in pan and "CanvasResultPan.clamped(" in pan
assert "CanvasResultPan.clamped(" in declaration(generate, "private func zoomResult(by magnification: CGFloat")
assert generate.count("resultZoom = 1") == generate.count("resultZoom = 1; resultPan = .zero") == 4
harness = (root / "Tests/ImageEditChecks/ViewportLifecycleChecks.swift").read_text()
assert harness.count("// PRODUCTION_UNINSTALL") == 1
assert harness.count("// PRODUCTION_GENERATE_MONITOR") == 1
with tempfile.TemporaryDirectory(prefix="typhoon-viewport-lifecycle-") as directory:
    work = Path(directory)
    fixture = work / "Checks.swift"
    fixture.write_text(harness.replace("// PRODUCTION_UNINSTALL", method)
                        .replace("// PRODUCTION_GENERATE_MONITOR", monitor))
    subprocess.run(["xcrun", "swiftc", "-O", "-swift-version", "6", "-parse-as-library",
        "-module-cache-path", os.environ.get("TYPHOON_CHECK_MODULE_CACHE", str(work / "cache")),
        "-target", f"{platform.machine()}-apple-macos14.0",
        str(root / "Sources/Typhoonminigen/Views/Shared/ImageViewportInput.swift"),
        str(fixture), "-o", str(work / "checks")], check=True)
    subprocess.run([str(work / "checks")], check=True, timeout=30)
