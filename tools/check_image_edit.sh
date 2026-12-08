#!/bin/bash
# Synthetic CPU raster, session and receipt checks; no models, network, preferences or personal images.
set -euo pipefail
cd "$(dirname "$0")/.."
# Core ML outputs can be IOSurface/pixel-buffer backed: read them only through scoped access.
if grep -n '\.dataPointer' Sources/Typhoonminigen/Services/ImagePromptedSegmentation.swift; then
    echo "FAIL ImagePromptedSegmentation reads MLMultiArray.dataPointer" >&2; exit 1
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/typhoon-image-edit.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -O -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Services/ImageEditRaster.swift \
    Sources/Typhoonminigen/Services/ImageEditPhotoLoader.swift \
    Sources/Typhoonminigen/Services/FileDigest.swift \
    Sources/Typhoonminigen/Services/ImageEditPreparation.swift \
    Sources/Typhoonminigen/Services/ImageEditInstructionComposite.swift \
    Sources/Typhoonminigen/Services/ImageEditInstructionVerification.swift \
    Sources/Typhoonminigen/Services/ImageEditLabProfile.swift \
    Sources/Typhoonminigen/Services/ImageEditVariantPolicy.swift \
    Sources/Typhoonminigen/Services/ImageEditEdgeAwareMask.swift \
    Sources/Typhoonminigen/Services/ImageEditPersonMatte.swift \
    Sources/Typhoonminigen/Services/ReferenceSize.swift \
    Sources/Typhoonminigen/Services/ImageObjectSelection.swift \
    Sources/Typhoonminigen/Services/ImagePromptedSegmentation.swift \
    Sources/Typhoonminigen/Services/ImageEditObjectNaming.swift \
    Tests/ImageEditChecks/ImageEditChecks.swift \
    Tests/ImageEditChecks/PhotoImportChecks.swift \
    Tests/ImageEditChecks/EdgeChecks.swift \
    Tests/ImageEditChecks/PreparationChecks.swift \
    Tests/ImageEditChecks/InstructionCompositeChecks.swift \
    Tests/ImageEditChecks/InstructionVerificationChecks.swift \
    Tests/ImageEditChecks/RealRemovalVerificationChecks.swift \
    Tests/ImageEditChecks/VariantPolicyChecks.swift \
    Tests/ImageEditChecks/EdgeAwareMaskChecks.swift \
    Tests/ImageEditChecks/ObjectSelectionChecks.swift \
    Tests/ImageEditChecks/ObjectNamingChecks.swift \
    -o "$work/checks"
"$work/checks" "${TYPHOON_REMOVAL_FIXTURES:-Tests/ImageEditChecks/Fixtures/Removal}"

# The SwiftPM build-tool sandbox cannot launch the Observation macro plugin.
# Exercise an exact temporary copy of the session methods without that UI-only
# macro; the full app build and isolated UI checks cover actual Observation.
sed '/^import Observation$/d;s/@MainActor @Observable final class/@MainActor final class/' \
    Sources/Typhoonminigen/ViewModels/ImageEditSession.swift > "$work/ImageEditSession.swift"
# Quality decisions use the real app mapping and pure engine configuration.
# Remove only cross-module imports when compiling those sources together; no
# MLX runtime or model downloader is linked or called. The encoder registry's
# data types are copied verbatim, stopping before its mutable shared registry.
sed '/^import Flux2Core$/d;/^import FluxTextEncoders$/d' \
    Sources/Typhoonminigen/Models/QualityPreset.swift > "$work/QualityPreset.swift"
awk '/^@MainActor$/ || /^public final class TextEncoderModelRegistry/ { exit } { print }' \
    ../flux-2-swift-mlx-patched/Sources/FluxTextEncoders/Configuration/TextEncoderModelRegistry.swift \
    > "$work/TextEncoderModelRegistryTypes.swift"
xcrun swiftc -O -D IMAGE_EDIT_SESSION_CHECKS \
    -module-cache-path "${TYPHOON_CHECK_MODULE_CACHE:-$work/module-cache}" -target "$(uname -m)-apple-macos14.0" -swift-version 6 -parse-as-library \
    Sources/Typhoonminigen/Services/ImageEditRaster.swift \
    Sources/Typhoonminigen/Services/ImageEditPreparation.swift \
    Sources/Typhoonminigen/Services/ImageEditInstructionComposite.swift \
    Sources/Typhoonminigen/Services/ImageEditInstructionVerification.swift \
    Sources/Typhoonminigen/Services/ImageEditLabProfile.swift \
    Sources/Typhoonminigen/Services/ImageEditVariantPolicy.swift \
    Sources/Typhoonminigen/Services/ImageEditEdgeAwareMask.swift \
    Sources/Typhoonminigen/Services/ImageEditPersonMatte.swift \
    Sources/Typhoonminigen/Services/ReferenceSize.swift \
    "$work/ImageEditSession.swift" \
    Sources/Typhoonminigen/Services/ImageEditModelPolicy.swift \
    "$work/QualityPreset.swift" \
    ../flux-2-swift-mlx-patched/Sources/Flux2Core/Configuration/QuantizationConfig.swift \
    ../flux-2-swift-mlx-patched/Sources/Flux2Core/Configuration/Flux2Config.swift \
    ../flux-2-swift-mlx-patched/Sources/Flux2Core/Configuration/ModelRegistry.swift \
    ../flux-2-swift-mlx-patched/Sources/FluxTextEncoders/Embeddings/KleinConfig.swift \
    ../flux-2-swift-mlx-patched/Sources/FluxTextEncoders/Embeddings/HiddenStatesConfig.swift \
    ../flux-2-swift-mlx-patched/Sources/FluxTextEncoders/Configuration/Qwen3Configuration.swift \
    "$work/TextEncoderModelRegistryTypes.swift" \
    Sources/Typhoonminigen/Models/RegionComposition.swift \
    Sources/Typhoonminigen/Models/GenerationReplay.swift \
    Tests/ImageEditChecks/SessionChecks.swift \
    -o "$work/session-checks"
"$work/session-checks"
