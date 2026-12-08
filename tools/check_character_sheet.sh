#!/bin/bash
# Pure Foundation checks; no model, preference or personal library access.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-character-sheet.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Models/CharacterSheet.swift \
    Sources/Typhoonminigen/Services/CharacterSheetPrompt.swift \
    Tests/CharacterSheetChecks/CharacterSheetChecks.swift \
    -o "$work/checks"
"$work/checks"
