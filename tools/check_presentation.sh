#!/bin/bash
# Isolated presentation checks: explicit temporary defaults/resources, no application startup.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-presentation.XXXXXX")"
trap 'rm -rf "$work"' EXIT
output="${1:-$work/renders}"
mkdir -p "$output" "$work/Fixture.bundle/en.lproj"
cat > "$work/Fixture.bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.typhoon.presentation-fixture</string><key>CFBundleDevelopmentRegion</key><string>en</string></dict></plist>
PLIST
cp Sources/Typhoonminigen/Resources/Localization/en.lproj/Localizable.strings "$work/Fixture.bundle/en.lproj/Localizable.strings"
cp -R Sources/Typhoonminigen/Resources/ImportedPresets "$work/Fixture.bundle/ImportedPresets"
cat >> "$work/Fixture.bundle/en.lproj/Localizable.strings" <<'STRINGS'
"Synthetic greeting {0}" = "Synthetic translated {0}";
"Synthetic broken {0}" = "Wrong {9}";
STRINGS
# Replace a few real display keys so checks exercise translation, not just English fallback.
python3 - "$work/Fixture.bundle/en.lproj/Localizable.strings" <<'PY'
import json
import sys
from pathlib import Path
path = Path(sys.argv[1])
source = path.read_text()
for key in ['contrapposto', 'Cinema & Action', 'Helm in the Typhoon']:
    original = f'{json.dumps(key)} = {json.dumps(key)};'
    translated = f'{json.dumps(key)} = "Synthetic translated label";'
    assert original in source, key
    source = source.replace(original, translated)
path.write_text(source)
PY
# Match Package.swift/the shipped app. The host-default deployment target can select
# different SwiftUI compatibility behavior and hide presentation regressions.
xcrun swiftc -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Localization/L10n.swift \
    Sources/Typhoonminigen/Localization/CatalogDisplayText.swift \
    Sources/Typhoonminigen/Models/PromptPreset.swift \
    Sources/Typhoonminigen/Models/CharacterSheet.swift \
    Sources/Typhoonminigen/Models/ImportedPresetCatalog.swift \
    Sources/Typhoonminigen/Models/RegionComposition.swift \
    Sources/Typhoonminigen/Models/PresetLibrary.swift \
    Sources/Typhoonminigen/App/AppVersion.swift \
    Sources/Typhoonminigen/Models/AppAppearance.swift \
    Sources/Typhoonminigen/Models/GenerationFeedback.swift \
    Sources/Typhoonminigen/Models/AppSection.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Theme.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Atoms.swift \
    Sources/Typhoonminigen/Services/ReferenceSize.swift \
    Sources/Typhoonminigen/Views/DesignSystem/Chrome.swift \
    Sources/Typhoonminigen/Views/Appearance/AppearanceSettingsView.swift \
    Sources/Typhoonminigen/Views/Generate/GenerateComposer.swift \
    Sources/Typhoonminigen/Views/Generate/CompactSettingsPanel.swift \
    Tests/PresentationChecks/PopoverPlacementChecks.swift \
    Tests/PresentationChecks/PresentationChecks.swift \
    -o "$work/checks"
if [[ "${2:-}" == "live-popovers" ]]; then
    # A temporary bundle makes this isolated window addressable by accessibility tools.
    # The EXIT trap removes the entire fixture, including the executable, after closing it.
    app="$work/Typhoon Popover Check.app"
    mkdir -p "$app/Contents/MacOS"
    mv "$work/checks" "$app/Contents/MacOS/PopoverCheck"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>org.typhoon.popover-check</string><key>CFBundleExecutable</key><string>PopoverCheck</string><key>CFBundleName</key><string>Typhoon Popover Check</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>
PLIST
    "$app/Contents/MacOS/PopoverCheck" "$output" "$work/Fixture.bundle" live-popovers
    exit
fi
if [[ "${2:-}" == "popovers" ]]; then
    "$work/checks" "$output" "$work/Fixture.bundle" "$2"
    exit
fi
suite="org.typhoon.presentation-checks.$(uuidgen)"
"$work/checks" "$output" "$work/Fixture.bundle" write-preferences "$suite"
"$work/checks" "$output" "$work/Fixture.bundle" read-preferences "$suite"
"$work/checks" "$output" "$work/Fixture.bundle"
