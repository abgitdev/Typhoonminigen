# Storage format and isolated checks

Storage format 3 is independent of the application's marketing version. The executable uses
`Library/Application Support/Typhoonminigen3`, corresponding private cache/log folders and the
`com.personal.typhoonminigen.storage3` preferences domain. An existing `Typhoonminigen` library
is offered for migration before stores are opened. Close older application copies first.

Migration inventories original bytes, clones files on APFS where possible, otherwise copies
them, validates a staging tree, and commits by renaming that tree. Original files are retained.
External model links keep their external targets. Internal path fields are rebound to the new
root; prompt text is not rewritten. Unknown JSON fields are retained during supported record
mutations. An unknown storage version or invalid known index stops startup without replacing it.
Missing referenced artifacts are recorded in the local migration manifest's warnings. Historical
input hashes are not invented for legacy records. Pending old-format transactions must be
recovered with their originating version before migration.

Available linked workshop and frozen-dataset files become independent copies in staging.
Broken dataset links are retained as migration exceptions and cannot silently count as restored
historical inputs. A startup notice identifies unavailable files; the full list remains in the
local migration manifest.

One writer process owns each library. A second process refuses startup while the first holds
the operating-system lease; a crash releases it. The lease is outside the removable data tree.
Individual stores also reload under their index locks. Training record revisions reject stale
whole-record saves; field mutations merge with the current record. Run callbacks and persisted
runtime snapshots carry a session identity and sequence number. Engine cleanup finishes before
its owner token is released.

Training deletion uses a durable journal for its folders and indexes. Before the commit marker,
recovery restores the previous records and files; after it, recovery finishes cleanup. LoRA
publication similarly retains recoverable snapshots until weights, metadata and the model card
agree. Recovery can be repeated. These checks exercise process interruption; they do not claim
that every storage device survives sudden power loss identically.

## Rollback

Quit the running application, then run its executable with `--rollback-library`:

```sh
"/path/to/Typhoonminigen.app/Contents/MacOS/Typhoonminigen" --rollback-library
```

The same writer lease protects rollback. The complete new library, including results created
after migration, is renamed to a sibling archive. The original library and original settings
remain available to the older application. This version's settings remain in its separate
preferences domain; credentials are not exported. A rolled-back migration does not silently
restart. Archives are retained for explicit recovery; this is not a conversion of new records
into the older schema. Keep the previous application version and its library until you have
confirmed that the new version works with your data.

“Remove all data” clears current and legacy app-owned libraries and settings, app-created
migration staging and rollback archives, app-owned caches/logs, and the stored Hugging Face
credential. A reset marker outside the removed tree prevents re-import on relaunch. Failed
cleanup is reported rather than treated as complete. External sources and shared download
caches remain protected. Independent exports and dataset copies outside app-owned storage
are not removal targets; keep a separate backup there if it must survive full removal.

## Input identity and downloads

New frozen datasets include streaming SHA-256 identities for files and captions. Training
verifies them before use and records parameters, actual selected model descriptors, loaded and
skipped filenames, resume checkpoint identity, resume mode, and application/engine source
fingerprints. Published model cards copy those receipts and distinguish the original adapter
hash from the published file hash after metadata changes. Removing the run keeps the card.
Legacy observations are labelled as later observations. These identities describe inputs;
they do not promise identical pixels, RNG state or numerical results on every runtime.

Download storage is keyed by repository, resolved immutable revision, relative path and expected
length. Resume additionally requires a strong ETag and valid coverage. Without one, the current
file restarts; unidentified legacy partials remain untouched. Sequential resume credits only
bytes synchronized before its saved offset. Every chunk checks its response range and ETag.
Completed-file receipts include a SHA-256 hash; installation separately checks published source
checksums. An existing staging file may be reused when its expected source checksum verifies.

## Checks

`tools/build_app.sh` runs mandatory safeguards, generates source fingerprints and builds without
launching the app. Direct Xcode builds require current fingerprints; run
`python3 tools/write_build_identity.py` after source edits. The target plugin rejects stale ones.

```sh
python3 tools/check_architecture.py
python3 tools/check_migration_volume.py
python3 tools/check_vision_service.py
python3 tools/check_app_architecture.py --build-log /path/to/release-build.log
python3 tools/check_model_setup.py --build-log /path/to/release-build.log
python3 tools/check_lora_architecture.py --build-log /path/to/release-build.log
python3 tools/launch_isolated_app.py --seconds 180
```

The integration runners use synthetic images and tiny adapters, never user datasets or base
model inference. The UI launcher creates a temporary app identity and explicitly marked data
root, uses file-backed preferences and a fake credential store, disables model/network/child
execution, and applies an OS sandbox restricting writes to the fixture plus Foundation's
uniquely named replacement directories for that disposable executable, and denying network and
reads of production libraries/Keychain. A write probe verifies confinement before launch.
The temporary app is removed afterward; fixtures and diagnostic evidence stay in ignored
`.local-work/`. Do not copy real tokens, account settings, images or model directories into it.
Setting `HOME` alone is not a supported isolation method.

To exercise first-launch consent, add `--migration-ui`. The launcher seeds an empty synthetic
legacy library. Close the app after accepting its notice, then pass the printed fixture path
with `--fixture /path/to/fixture --rollback-fixture` to check the rollback completion dialog.
Both paths run the same production startup coordinator after AppKit's event loop is ready.
No data-owning view or store is opened before the writer lease and migration succeed.

The synthetic checks do not replace testing of NAS behavior, older operating systems,
full-size training, or visual quality. Those require their own explicit test environments.
