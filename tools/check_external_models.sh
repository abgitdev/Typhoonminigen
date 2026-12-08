#!/bin/bash
# Pure file fixtures. No production app, ML models, preferences, network or Keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-external-checks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Localization/L10n.swift \
    Sources/Typhoonminigen/Services/ByteFormat.swift \
    Sources/Typhoonminigen/Services/StoredPath.swift \
    Sources/Typhoonminigen/Services/PreservedJSON.swift \
    Sources/Typhoonminigen/Services/AppOperationGate.swift \
    Sources/Typhoonminigen/Models/ModelBundleSelection.swift \
    Sources/Typhoonminigen/Models/ModelArtifactDetails.swift \
    Sources/Typhoonminigen/Models/ModelGenerationProfile.swift \
    Sources/Typhoonminigen/Services/ModelSourceCatalog.swift \
    Sources/Typhoonminigen/Services/ModelTensorCompatibility.swift \
    Tests/ExternalModelChecks/ModelTensorFixtures.swift \
    Tests/ExternalModelChecks/ModelTensorCompatibilityChecks.swift \
    Tests/ExternalModelChecks/ModelProvenanceChecks.swift \
    Sources/Typhoonminigen/Models/ModelSegmentationCatalog.swift \
    Sources/Typhoonminigen/Models/VisionModelCatalog.swift \
    Sources/Typhoonminigen/Services/ModelImportService.swift \
    Sources/Typhoonminigen/Services/ExternalModelStore.swift \
    Sources/Typhoonminigen/Services/ExternalModelValidation.swift \
    Sources/Typhoonminigen/Services/SingleFileMaterializer.swift \
    Tests/ExternalModelChecks/ExternalModelChecks.swift -o "$work/checks"
# Clear cache must also drop the in-memory model-folder manifests.
grep -q 'ExternalModelValidation.evictCachedManifests()' Sources/Typhoonminigen/Services/MaintenanceService.swift \
    || { echo "FAIL: Clear cache does not evict cached model manifests"; exit 1; }
mkdir -p "$work/fixtures"
if [[ "${1:-}" == "--inspect" ]]; then
    "$work/checks" "$work/fixtures" inspect "$2"
    exit
fi
if [[ "${1:-}" == "--schema-only" ]]; then
    "$work/checks" "$work/fixtures" --schema-only
    exit
fi
"$work/checks" "$work/fixtures"
if [[ "${1:-}" == "--volume" ]]; then
    # Only our synthetic image is mounted/ejected; never an existing user volume.
    mount_a="$work/mount-a"
    mount_b="$work/mount-b"
    mkdir -p "$mount_a" "$mount_b" "$work/volume-fixtures"
    cleanup() {
        hdiutil detach "$mount_a" >/dev/null 2>&1 || true
        hdiutil detach "$mount_b" >/dev/null 2>&1 || true
        rm -rf "$work"
    }
    trap cleanup EXIT
    hdiutil create -size 64m -type SPARSE -fs APFS -volname TyphoonFixture "$work/fixture.sparseimage" >/dev/null
    hdiutil attach -nobrowse -noautoopen -mountpoint "$mount_a" "$work/fixture.sparseimage" >/dev/null
    "$work/checks" "$work/volume-fixtures" volume-connect "$mount_a"
    hdiutil detach "$mount_a" >/dev/null
    "$work/checks" "$work/volume-fixtures" volume-offline
    hdiutil attach -nobrowse -noautoopen -mountpoint "$mount_b" "$work/fixture.sparseimage" >/dev/null
    "$work/checks" "$work/volume-fixtures" volume-reconnected "$mount_b"
fi
