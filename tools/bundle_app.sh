#!/bin/bash
# Build Typhoonminigen and assemble a runnable .app bundle.
#
#   tools/bundle_app.sh [Debug|Release] [/path/to/Typhoonminigen.app]
#
# Defaults: Release → .build-xcode/Typhoonminigen.app inside this checkout, ad-hoc signed.
# The destination must end in .app and may only be absent or a Typhoonminigen app bundle;
# anything else is refused, never deleted. The new bundle is assembled beside it first.
# Set SIGN_IDENTITY to sign with a real identity instead of ad-hoc (every ad-hoc
# re-sign changes the binary's identity, so the Keychain re-prompts for the HF
# token after rebuilds; a stable identity stops that).
#
# Requires Xcode with the Metal Toolchain: plain `swift build` cannot compile
# MLX's Metal shaders (no metallib → "Failed to load the default metallib" at
# runtime) — only xcodebuild can.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="${1:-Release}"
DERIVED="$ROOT/.build-xcode"
APP="${2:-$DERIVED/Typhoonminigen.app}"
PRODUCTS="$DERIVED/Build/Products/$CONFIG"
BUNDLE_ID="com.personal.typhoonminigen"

# The destination is replaced wholesale: accept only an app-bundle path, before the long build.
while [[ "$APP" == */ && "$APP" != "/" ]]; do APP="${APP%/}"; done
if [[ "$APP" != *.app || "$(basename "$APP")" == ".app" ]]; then
    echo "error: the destination must be a path ending in .app: $APP" >&2; exit 2
fi
if [[ -L "$APP" ]]; then
    echo "error: the destination is a symbolic link; it is left unchanged: $APP" >&2; exit 2
fi

# True when the destination is absent or a directory holding this app's Info.plist.
owned_destination() {
    [[ ! -e "$APP" && ! -L "$APP" ]] && return 0
    [[ -d "$APP" && ! -L "$APP" ]] || return 1
    python3 - "$APP" "$BUNDLE_ID" <<'PY'
import pathlib, plistlib, sys
app, identifier = pathlib.Path(sys.argv[1]), sys.argv[2]
try:
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
except Exception:
    sys.exit(1)
sys.exit(0 if info.get("CFBundleIdentifier") == identifier and info.get("CFBundleExecutable") == "Typhoonminigen" else 1)
PY
}

# Single-sourced version — bump it in AppVersion.swift only.
# VERSION = marketing (CFBundleShortVersionString); BUILD = build number (CFBundleVersion).
VERSION="$(sed -n 's/.*static let current = "\([^"]*\)".*/\1/p' \
    "$ROOT/Sources/Typhoonminigen/App/AppVersion.swift")"
[ -n "$VERSION" ] || { echo "error: couldn't read the version from AppVersion.swift" >&2; exit 1; }
BUILD="$(sed -n 's/.*static let build = "\([^"]*\)".*/\1/p' \
    "$ROOT/Sources/Typhoonminigen/App/AppVersion.swift")"
[ -n "$BUILD" ] || { echo "error: couldn't read the build number from AppVersion.swift" >&2; exit 1; }

# The same mandatory preflight and post-build inventory checks run in CI and build-only use.
echo "▸ building Typhoonminigen $VERSION (build $BUILD, $CONFIG)…"
# The linked product keeps its symbols here; the packaged copy below drops only the debug entries.
"$ROOT/tools/build_app.sh" "$CONFIG" "$DERIVED" \
    STRIP_INSTALLED_PRODUCT=NO COPY_PHASE_STRIP=NO STRIP_SWIFT_SYMBOLS=NO

# Check immediately before replacing the bundle, after the potentially long build.
# A running process must keep its existing executable and resources intact.
for attempt in {0..30}; do
    if pgrep -x Typhoonminigen >/dev/null; then
        if [[ "$attempt" -eq 30 ]]; then
            echo "error: Typhoonminigen is still running after 15 minutes; bundle unchanged" >&2
            exit 1
        fi
        echo "▸ Typhoonminigen is running; waiting 30 seconds before packaging…"
        sleep 30
    else
        pgrep_status=$?
        [[ "$pgrep_status" -eq 1 ]] || { echo "error: could not check running applications; bundle unchanged" >&2; exit 1; }
        break
    fi
done

if ! owned_destination; then
    echo "error: $APP exists and is not a Typhoonminigen app bundle; it is left unchanged" >&2; exit 1
fi
FINAL="$APP"
mkdir -p "$(dirname "$FINAL")"
STAGE="$(mktemp -d "$(dirname "$FINAL")/.Typhoonminigen-bundle.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Typhoonminigen.app"
echo "▸ assembling $FINAL"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$PRODUCTS/Typhoonminigen" "$APP/Contents/MacOS/"
# Ship the program with its function names: crash reports stay readable, and a program stripped of
# every name is what malware scanners' heuristics distrust. The debug entries go, because they
# record the build machine's folders; the packaged-files check below proves none is left.
strip -S "$APP/Contents/MacOS/Typhoonminigen"
# ALL dependency resource bundles, not just MLX's metallib: swift-transformers'
# Hub.bundle holds fallback tokenizer configs it force-unwraps (Bundle.module) when a
# downloaded model lacks tokenizer_class — shipping without it is a latent crash.
cp -R "$PRODUCTS"/*.bundle "$APP/Contents/Resources/"
cp "$ROOT/tools/Typhoonminigen.icns" "$APP/Contents/Resources/"
# SwiftPM's executable looks in @executable_path/../lib. Include compatibility
# runtimes required by this compiler so the packaged app works outside DerivedData.
mkdir -p "$APP/Contents/lib"
xcrun swift-stdlib-tool --copy --scan-executable "$APP/Contents/MacOS/Typhoonminigen" \
    --platform macosx --destination "$APP/Contents/lib"
# Some Xcode toolchains copy the resolved source symlink with its .original suffix.
# Keep the install name requested by the linked executable.
if [[ -f "$APP/Contents/lib/libswiftCompatibilitySpan.dylib.original" && \
      ! -f "$APP/Contents/lib/libswiftCompatibilitySpan.dylib" ]]; then
    mv "$APP/Contents/lib/libswiftCompatibilitySpan.dylib.original" \
       "$APP/Contents/lib/libswiftCompatibilitySpan.dylib"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>Typhoonminigen</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleIconFile</key>
	<string>Typhoonminigen</string>
	<key>CFBundleIdentifier</key>
	<string>com.personal.typhoonminigen</string>
	<key>CFBundleName</key>
	<string>Typhoonminigen</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>$BUILD</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

# Declare the complete language inventory on the outer app as well as its SwiftPM
# resource bundle. Keep packaging tied to the catalogs that actually ship.
python3 - "$ROOT" "$APP" <<'PY'
from pathlib import Path
import plistlib
import sys
root, app = map(Path, sys.argv[1:])
path = app / "Contents/Info.plist"
info = plistlib.loads(path.read_bytes())
info["CFBundleDevelopmentRegion"] = "en"
info["CFBundleLocalizations"] = sorted(p.stem for p in
    (root / "Sources/Typhoonminigen/Resources/Localization").glob("*.lproj") if p.is_dir())
path.write_bytes(plistlib.dumps(info))
PY

python3 "$ROOT/tools/check_third_party_notices.py" --bundle "$APP" \
    --derived-data "$DERIVED" --configuration "$CONFIG"

if [[ "$CONFIG" == "Release" ]]; then
    python3 "$ROOT/tools/check_release_privacy.py" --bundle "$APP"
fi

echo "▸ signing (${SIGN_IDENTITY:-ad-hoc})"
codesign --force --deep --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --deep --strict "$APP"

# Replace only a complete, signed bundle, and only one this script recognises.
NEW="$APP"; APP="$FINAL"
if ! owned_destination; then
    echo "error: $APP changed during packaging and is not a Typhoonminigen app bundle; it is left unchanged" >&2; exit 1
fi
if [[ -e "$APP" ]]; then rm -rf "$APP"; fi
mv "$NEW" "$APP"

echo "✓ done: $APP  (v$VERSION build $BUILD, $CONFIG)"
