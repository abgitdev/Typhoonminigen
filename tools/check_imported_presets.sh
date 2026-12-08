#!/bin/bash
# Library catalog, previews, persistence and UI checks without a model engine.
# Every writable path/default suite is owned by this fixture; no app startup runs.
# Optional arguments: output directory, native-preview SHA256 baseline JSON, --cpu-only,
# explicit historical-reference corpus JSON.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-presets.XXXXXX")"
trap 'rm -rf "$work"' EXIT
output="${1:-$work/renders}"
mkdir -p "$output" "$work/Fixture.bundle/en.lproj"
cat > "$work/Fixture.bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.typhoon.preset-fixture</string><key>CFBundleDevelopmentRegion</key><string>en</string></dict></plist>
PLIST
ln -s "$PWD/Sources/Typhoonminigen/Resources/ImportedPresets" "$work/Fixture.bundle/ImportedPresets"
ln -s "$PWD/Sources/Typhoonminigen/Resources/ScenePreviews" "$work/Fixture.bundle/ScenePreviews"
cp Sources/Typhoonminigen/Resources/Localization/en.lproj/Localizable.strings "$work/Fixture.bundle/en.lproj/Localizable.strings"
# Only substitute the singleton's dependency. The visibility/store/catalog methods
# below are otherwise the production source, compiled with in-memory custom stores.
python3 - "$work/LibraryVisibilityStore.swift" <<'PY'
import sys
from pathlib import Path
s=Path('Sources/Typhoonminigen/Services/LibraryVisibilityStore.swift').read_text()
assert s.count('static let shared = LibraryVisibilityStore()') == 1
s=s.replace('static let shared = LibraryVisibilityStore()', 'static let shared = LibraryVisibilityStore(defaults: Fixtures.defaults)')
Path(sys.argv[1]).write_text(s)
PY
xcrun swiftc -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/App/AppVersion.swift \
    Sources/Typhoonminigen/Services/StoredPath.swift \
    Sources/Typhoonminigen/Services/StoredJSON.swift \
    Sources/Typhoonminigen/Services/PreservedJSON.swift \
    Sources/Typhoonminigen/Services/AppOperationGate.swift \
    Sources/Typhoonminigen/Localization/L10n.swift \
    Sources/Typhoonminigen/Localization/CatalogDisplayText.swift \
    Sources/Typhoonminigen/Models/PromptPreset.swift \
    Sources/Typhoonminigen/Models/CharacterSheet.swift \
    Sources/Typhoonminigen/Services/CharacterSheetPrompt.swift \
    Sources/Typhoonminigen/Models/RegionComposition.swift \
    Sources/Typhoonminigen/Models/PresetLibrary.swift \
    Sources/Typhoonminigen/Models/ImportedPresetCatalog.swift \
    Sources/Typhoonminigen/Models/AppAppearance.swift \
    Sources/Typhoonminigen/Models/AppSection.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Theme.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Atoms.swift \
    Sources/Typhoonminigen/Services/ReferenceSize.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Chrome.swift \
    Sources/Typhoonminigen/Views/Library/LibraryView.swift \
    "$work/LibraryVisibilityStore.swift" \
    Tests/PresetImportChecks/PresetImportChecks.swift \
    -o "$work/checks"
"$work/checks" "$output" "$work/Fixture.bundle" "$work" "${2:-}" "${3:-}" "${4:-}"
