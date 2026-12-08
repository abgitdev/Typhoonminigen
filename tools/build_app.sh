#!/bin/bash
# Build through all mandatory safeguards, without launching or packaging the app.
# Usage: tools/build_app.sh [Debug|Release] [derived-data-directory] [xcodebuild arguments...]
# Diagnostic output stays in the ignored .local-work/build-logs directory.
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
build_config="${1:-Release}"
derived_data="${2:-$project_root/.build-xcode}"
if [[ $# -gt 0 ]]; then shift; fi
if [[ $# -gt 0 ]]; then shift; fi
case "$build_config" in Debug|Release) ;; *) echo "error: configuration must be Debug or Release" >&2; exit 2 ;; esac
# The selected path/configuration are also used by the post-build inventory check.
# Extra arguments may set ordinary build settings; they may not override these roots.
for argument in "$@"; do
    case "$argument" in
        -derivedDataPath|-configuration|-scheme|-project|-workspace)
            echo "error: pass configuration and derived data as the first two arguments" >&2; exit 2 ;;
    esac
done
# Test sessions can opt into runtime exclusion on the host. Public builds may
# compile while the app is open; Xcode's plugin sandbox cannot execute ps.
check_runtime_idle() {
    [[ "${TYPHOON_REQUIRE_IDLE_RUNTIME:-0}" == "1" ]] || return 0
    python3 - <<'PY_RUNTIME'
import pathlib, subprocess
for line in subprocess.check_output(["ps", "-axo", "comm="], text=True).splitlines():
    command = line.strip()
    if pathlib.Path(command).name in {"Typhoonminigen", "TyphoonRuntime", "typhoon-runtime"} or "/isolated-runtime/" in command:
        raise SystemExit("Refusing compilation while an application/runtime is active; retry after it stops.")
PY_RUNTIME
}
check_runtime_idle
"$project_root/tools/check_build_preflight.sh"
python3 "$project_root/tools/write_build_identity.py"
log_directory="$project_root/.local-work/build-logs"
mkdir -p "$log_directory"
build_log="$log_directory/$(date -u +%Y%m%d-%H%M%S)-$$-$build_config.log"
echo "▸ Building $build_config; diagnostic log: $build_log"
# C/C++ dependency assertions embed __FILE__ even in stripped Release binaries.
# Remap those source locations before compilation; stripping debug symbols is insufficient.
derived_absolute="$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).resolve())' "$derived_data")"
build_home="${HOME:-$(python3 -c 'from pathlib import Path; print(Path.home())')}"
privacy_flags='$(inherited)'
privacy_flags+=" -ffile-prefix-map=\"$build_home=/build-home\""
privacy_flags+=" -ffile-prefix-map=\"$(dirname "$project_root")=/src\""
privacy_flags+=" -ffile-prefix-map=\"$project_root=/src/app\""
privacy_flags+=" -ffile-prefix-map=\"$derived_absolute=/build\""
check_runtime_idle
xcodebuild -scheme Typhoonminigen -destination 'platform=macOS' \
    -configuration "$build_config" -derivedDataPath "$derived_data" \
    -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution \
    "OTHER_CFLAGS=$privacy_flags" "OTHER_CPLUSPLUSFLAGS=$privacy_flags" "$@" build \
    2>&1 | tee "$build_log" | tail -n 20
python3 "$project_root/tools/check_third_party_notices.py" \
    --derived-data "$derived_data" --configuration "$build_config"
echo "✓ Build and linked-component checks passed"
