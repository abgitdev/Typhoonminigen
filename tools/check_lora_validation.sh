#!/bin/bash
# Metadata-only validation; never loads model tensors or touches the user library.
set -euo pipefail
cd "$(dirname "$0")/.."
engine_root="${1:-../flux-2-swift-mlx-patched}"
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-lora-checks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -swift-version 6 -parse-as-library \
    "$engine_root/Sources/Flux2Core/LoRA/LoRAValidation.swift" \
    Tests/LoRAChecks/LoRAValidationChecks.swift -o "$work/checks"
"$work/checks"
