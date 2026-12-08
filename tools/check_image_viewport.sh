#!/bin/bash
# Pure coordinate checks; never launches an app, model or GPU job.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-image-viewport.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -target "$(uname -m)-apple-macos14.0" -O -swift-version 6 -parse-as-library \
  Sources/Typhoonminigen/Views/Shared/ImageViewportTransform.swift \
  Sources/Typhoonminigen/Views/Shared/ImageViewportInput.swift \
  Tests/ImageEditChecks/ViewportMappingChecks.swift -o "$work/checks"
"$work/checks"
python3 tools/check_image_viewport_lifecycle.py
