#!/bin/bash
# Mandatory fast checks shared by CI, build-only and application packaging.
# No models, ML inference, downloads, app launch, Keychain or personal library.
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
mode="${1:-}"
if [[ "$mode" != "" && "$mode" != "--target" ]]; then
    echo 'Usage: check_build_preflight.sh [--target]' >&2
    exit 2
fi

# The target sandbox lacks OS Vision image-buffer services. The wrapper runs
# real CPU Vision; target checks the same materialized handoff without execution.
if [[ "$mode" == "--target" ]]; then
    export TYPHOON_PREFLIGHT_CONTEXT=target-plugin
else
    unset TYPHOON_PREFLIGHT_CONTEXT
fi

# A shared hosted runner is a slow virtual machine without the graphics services of a real Mac,
# and the runtime suites below depend on those services and on the order of asynchronous work.
# The workflow marks such a runner; those suites then run where a release is built, through this
# script without the mark.
hosted_runner=0
if [[ -f "$project_root/.hosted-runner" ]]; then hosted_runner=1; fi

echo "▸ Mistral safety guards"
bash "$project_root/tools/check_mistral_fuses.sh"
python3 "$project_root/tools/check_loader_lifecycle.py"
python3 "$project_root/tools/check_build_gates.py"
python3 "$project_root/tools/check_release_privacy.py" --self-test
python3 "$project_root/tools/check_audit_inputs.py"
python3 "$project_root/tools/check_typed_sizes.py"
python3 "$project_root/tools/check_reference_conditioning.py" --static-only
python3 "$project_root/tools/check_hf_credentials.py"
python3 "$project_root/tools/check_native_preferences.py"
python3 "$project_root/tools/check_termination.py"
if [[ "$mode" == "--target" ]]; then
    # Xcode forbids signalling child processes; wrappers/CI run the native join cases.
    python3 "$project_root/tools/check_process_lifecycle.py" --guard-only
else
    python3 "$project_root/tools/check_process_lifecycle.py"
fi
python3 "$project_root/tools/check_architecture.py"
python3 "$project_root/tools/check_vision_service.py"
bash "$project_root/tools/check_lora_validation.sh"
python3 "$project_root/tools/check_training_dop.py" --static-only
python3 "$project_root/tools/check_training_ownership.py"
if [[ "$mode" == "--target" ]]; then
    python3 "$project_root/tools/write_build_identity.py" --check
    # Native bookmarks/volume services are unavailable in Xcode's plugin sandbox.
    # Run every tensor/schema fixture here; wrappers and CI also run native store tests.
    bash "$project_root/tools/check_external_models.sh" --schema-only
else
    bash "$project_root/tools/check_external_models.sh"
fi
bash "$project_root/tools/check_character_sheet.sh"
bash "$project_root/tools/check_image_viewport.sh"
if [[ "$mode" != "--target" ]]; then
    # Exercise native frame persistence outside the build plugin sandbox.
    bash "$project_root/tools/check_image_workspace.sh"
fi
bash "$project_root/tools/check_image_edit.sh"
if [[ "$hosted_runner" -eq 0 ]]; then
    python3 "$project_root/tools/check_image_edit_integration.py"
    python3 "$project_root/tools/check_render_cancellation.py"
    python3 "$project_root/tools/check_editor_lifecycle_regressions.py"
    python3 "$project_root/tools/check_mask_responsiveness.py"
    python3 "$project_root/tools/check_sam_lifecycle.py"
    python3 "$project_root/tools/check_storage_review.py"
    python3 "$project_root/tools/check_character_integration.py"
else
    echo "▸ Hosted runner: the runtime suites that need a real Mac run where a release is built"
fi
python3 "$project_root/tools/check_ui_contrast.py"
python3 "$project_root/tools/extract_localizations.py" --check
python3 "$project_root/tools/check_localizations.py"
bash "$project_root/tools/check_language_preferences.sh"
python3 "$project_root/tools/check_third_party_notices.py"
echo "✓ Build preflight passed"
