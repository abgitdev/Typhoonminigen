# Library catalog

The Library combines native scene recipes with curated cards in the same category
sections. Every card uses the ordinary Generate and queue paths. There is one
search across sections; cards have no source-app grouping or attribution UI.

Curated cards use the selected FLUX.2 Klein model at four steps and guidance one.
Their prompts, seeds and aspect ratios are retained. Output pixel dimensions
follow the app's FLUX sizing. Character cards also retain the selected layout.
JPEG previews have a 320-pixel long side. Prompts guide the result but do not
guarantee lettering, placement, anatomy or matching identity.

The catalog (format version 3) contains sections and cards with neutral `library.`
IDs and direct preview filenames. Historical gallery recipe IDs safely resolve
as unknown recipes. Existing saved prompt and generation settings remain
available for replay, and hidden-card records retain unknown IDs until restored.
No identifier compatibility table or repository metadata is bundled.
The MIT copyright and permission notice remains in the catalog resources.

`bash tools/check_imported_presets.sh` checks the production catalog, malformed
documents, recipe roundtrips, previews, unknown references, hidden-card
persistence, custom-card retention and Library layouts. Its paths and defaults
are isolated fixtures. Supply `--cpu-only` as the third argument to skip UI
snapshots. The optional second argument is an explicit native-preview SHA-256
baseline; the check does not look for one anywhere else. An optional fourth
argument supplies a corpus of historical card references, kept outside the
repository, for unknown lookup and hidden-state persistence checks, including
concurrent writers and failed transactions. Catalog validation does not
establish image quality.

Seven native cards, listed in `Tests/PresetImportChecks/OwnerRenderedCards.json`,
pin Klein 9B, quality, steps, seed and a 16:9 aspect (1312×736 on supported
hardware). Their prompts contain no appended chips. To verify the actual Generate
form and its queued request against that manifest after a Release build, run:

```sh
python3 tools/check_owner_rendered_cards.py \
  --build-log .local-work/build-logs/<successful-Release-log>.log \
  --output-dir .local-work/owner-card-checks
```

The check compiles the unchanged production sources and loads all seven cards
from both prior model tiers, with stale prompt chips deliberately selected.
It verifies the exact UTF-8 prompt, dimensions, seed, steps, quality, model,
quantization and guidance, plus the absence of references, LoRAs and prompt
rewriting in the request. It uses isolated fixture storage with access to real
app data and the network denied; no model is loaded or image generated. `--manifest` can
point directly at a supplied manifest for an independent comparison.
