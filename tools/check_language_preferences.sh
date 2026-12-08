#!/bin/bash
# Actual lookup and preference code; explicit file-backed defaults and synthetic bundles.
# No application startup, user library, Keychain, network or model execution.
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-language-checks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Fixture.bundle"
python3 - "$work/Fixture.bundle" <<'PY'
import json, plistlib, sys
from pathlib import Path
bundle = Path(sys.argv[1])
(bundle / 'Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'org.typhoon.language-fixture', 'CFBundleDevelopmentRegion': 'en'}))
for code in ['en','es','de','it','fr','uk','hi','ru','ko','zh-Hans','ja','pt-BR']:
    strings = {'Synthetic greeting {0}': code + ':{0}',
               'Synthetic number {0}': code + ':{0}',
               'Synthetic catalogue label': 'catalogue:' + code,
               'Synthetic literal {{0}}': code + ':{{0}}',
               'Synthetic broken {0}': 'English fallback:{0}' if code == 'en' else 'Wrong {9}'}
    if code == 'en': strings['Synthetic missing {0}'] = 'English only:{0}'
    folder = bundle / (code.lower() + '.lproj'); folder.mkdir()
    (folder / 'Localizable.strings').write_text('\n'.join(
        json.dumps(k,ensure_ascii=False)+' = '+json.dumps(v,ensure_ascii=False)+';'
        for k,v in strings.items())+'\n')
PY
xcrun swiftc -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" \
    Sources/Typhoonminigen/Localization/L10n.swift \
    Sources/Typhoonminigen/Services/AppRuntime.swift \
    Sources/Typhoonminigen/Services/StoredPath.swift \
    Sources/Typhoonminigen/Services/ByteFormat.swift \
    Sources/Typhoonminigen/Models/ActionMessage.swift \
    Sources/Typhoonminigen/Models/GenerationFeedback.swift \
    Tests/LocalizationChecks/LanguagePreferenceChecks.swift -o "$work/checks"
"$work/checks" "$work/Fixture.bundle" "$work/preferences.plist" write
"$work/checks" "$work/Fixture.bundle" "$work/preferences.plist" read
"$work/checks" "$work/Fixture.bundle" "$work/preferences.plist" checks
