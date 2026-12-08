#!/bin/bash
# SwiftPM/Xcode build-tool plugin entry point. Writable artifacts are confined to
# the explicitly supplied plugin directory; source, dependencies and pins are read-only.
set -euo pipefail
# Xcode plugin commands do not inherit the caller's PATH. Use system build tools.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
project_root="$1"
work_root="$2"
case "$work_root" in /*) ;; *) echo 'Plugin work directory must be absolute' >&2; exit 1 ;; esac
if [[ "$work_root" == "$project_root" || "$work_root" == "$project_root/Sources"* ]]; then
    echo 'Plugin work directory must not overlap sources' >&2
    exit 1
fi
mkdir -p "$work_root/Temporary" "$work_root/Generated" "$work_root/ModuleCache"
export TMPDIR="$work_root/Temporary/"
export PYTHONDONTWRITEBYTECODE=1
export TYPHOON_CHECK_MODULE_CACHE="$work_root/ModuleCache"
rm -f "$work_root/Generated/TyphoonBuildSafetyPassed.swift"
bash "$project_root/tools/check_build_preflight.sh" --target
# Generated Swift ties successful preflight to the executable target's compilation.
printf '%s\n' '// Generated only after mandatory build safety checks pass.' \
    'private enum TyphoonBuildSafetyPassed {}' > "$work_root/Generated/TyphoonBuildSafetyPassed.swift"
