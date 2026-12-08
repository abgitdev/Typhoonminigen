# External model sources

Models → **Find my models in a folder…** scans a model folder or a parent folder, lists the
compatible parts it found for Klein 4B, Klein 9B, the shared VAE and the add-ons, and connects
the selected ones where they are (or copies them into app storage when you ask). The result
names, per model card, what is ready to generate and edit and what is still needed. Under
**Prepare your model**, each part (image model, text encoder, VAE) shows its source menu and,
while it is available, **Choose folder…** for a part kept in a different location; connecting
one source keeps the others. **Advanced · precision & model files** lists every source with its
menu and **Locate original…**. The source menus list already connected alternatives by folder name and
precision. Selecting an alternative also selects its actual precision, without changing the
other component's precision. The disk or network share must already be mounted in Finder. No
server credentials are stored by Typhoonminigen, and the app does not mount shares. Downloads
are saved directly to the folder chosen for them, which can be on another disk or a mounted share.

The supported import formats are Klein 4B int8/BF16 transformer, Klein 9B transformer,
Klein 4B/9B Base for LoRA training, shared VAE, Qwen3 4B/8B MLX 4/8-bit, Qwen3.5 Vision **0.8B, 2B and 9B** MLX 4-bit plus **4B** MLX 4/8-bit, and Qwen3.8 Vision **27B** MLX 4-bit.
Base and distilled weights, and each encoder quantization, retain separate connections.
This does not add arbitrary checkpoints, GGUF, or additional model architectures.
Klein 4B uses Qwen3 4B; Klein 9B uses Qwen3 8B. Qwen3.5 is a separate architecture used
for image descriptions. Full-precision Qwen source folders must be converted to supported MLX
weights before connecting them. Klein transformers, their VAE and Qwen3 encoders must match
the supported loader's complete tensor names, shapes, types and quantization layout. Config
dimensions, required shards and their index are checked together. Unknown architectures,
missing/extra tensors and unsupported quantization schemes are rejected before loading.
The listed Qwen3.5 vision variants also require matching text/vision configuration and the complete
MLX tensor schema. Structural checks establish file compatibility, not response quality or measured RAM use.

Models → Image understanding selects one vision model for Describe, Ask, Compare and workshop
captions. Use for image understanding applies that choice independently of the image model.
Existing 4B preferences remain valid. New operations resolve the chosen source without implicit
downloads or fallback to another size. Prepare missing files by downloading them in Models or
with **Find my models in a folder…**.
FLUX is unloaded under an exclusive claim before vision work begins, and the VLM is unloaded afterward.
Memory guidance is a conservative device recommendation assuming that separation; it is not a measured
peak or guaranteed minimum. Image dimensions, context and other apps change actual memory use.
The added sizes have structural and application-routing checks; inference quality and memory profiling
remain unmeasured. The current integration supports still-image tasks, not video, audio or tool calling.

Connections are stored in a versioned `external-models.json` beside the local Models folder.
Records contain macOS bookmarks, volume identity, last location, and a manifest of required
files. They are private runtime data, excluded from Git. Loading resolves sources directly;
new connections do not create directory symlinks. Existing symlink imports are adopted
without removing offline links. An offline legacy link without a manifest requires Locate
once to establish its source identity.

External models remain listed while disconnected. Mount/unmount, opening Models
and Retry refresh the catalogue. Bookmark resolution avoids mounting volumes or showing
system dialogs. A matching volume UUID and relative path provide an additional reconnect
route. Locate allows the original folder to be selected if the mount identity changes or
a bookmark cannot resolve. It verifies the saved manifest before replacing the connection.
Remove connection keeps the original files. New renders use the current selection; queued renders retain their exact artifact IDs. A model change also changes the resident pipeline cache identity.

Before loading, required JSON/tokenizer files, indexed shards and safetensors headers are
checked. Tensor offsets, shapes, data lengths and bounded header sizes reject truncated or
malformed files. Saved file lengths and JSON/header hashes reject changed layouts. These
checks ignore the converter's auxiliary `conversion.json` report, which is not loaded by the
engine. Existing saved manifests retain their identity so adding that report or relocating
unchanged weights does not invalidate queued renders. Model and tokenizer changes still fail.
These checks do not checksum every tensor payload or certify model quality. A complete file with
same-length payload corruption can require a separate checksum or a fresh source copy.

## Model descriptions and profiles

Each connected source shows its role, architecture, safetensors layout, stored precision and
validation level. **Verify source** streams full file checksums. Known fingerprints identify
the repository and revision; an unknown but compatible source remains explicitly local.
Folder names and converter reports do not establish provenance. Verification is a snapshot
of the files at that time. Later size or modification-time changes invalidate it; Locate
requires matching full checksums before reusing a verified identity. This is not continuous
integrity monitoring or a guarantee against changes that also preserve filesystem metadata.

The catalog includes standard Qwen3 4B/8B MLX 4/8-bit encoders and two verified MLX 4-bit
conversions of [ponpoke's 4B encoder](https://huggingface.co/ponpoke/flux2-klein-4b-uncensored-text-encoder)
and [ponpoke's 9B encoder](https://huggingface.co/ponpoke/flux2-klein-9b-uncensored-text-encoder).
The latter are experimental **text-encoder replacements**, used with the selected Klein
transformer and VAE. They are not complete diffusion models. The catalog records the source
revision separately from the local conversion format. These entries do not add GGUF loading
or promise the behavior described by the model author's “uncensored” label.

After verification, **Model profile** offers the matching Standard or ponpoke encoder.
Switching these built-in choices preserves the selected image model and VAE. **Save this setup
as a profile** records a named snapshot of all three artifacts and their precision. An unavailable
or changed member prevents the entire profile switch; no partial replacement or download occurs.
Removing a saved profile does not remove model files. Existing queues keep their earlier snapshots.

New gallery records receive a model snapshot returned by the generation engine. **Model files
used** separates stored precision from effective loading precision: for example, the pinned
BFL loader converts BF16 transformer weights to F16, or quantizes them to native MLX when
requested. Encoder quantization comes from its checked config/tensors. Older images without
this evidence explicitly show that loaded precision was not recorded.

The engine's optional resolver hooks distinguish managed models from unavailable external
models: the latter throw before any download/cache fallback. The app's download/delete
paths also respect source ownership. Cache cleanup excludes connected sources and resolved
HF snapshot blob dependencies; a damaged registry blocks cleanup conservatively. Old source
files under app-owned data/temporary folders require relocation to a stable external folder.

Filesystem loss after validation can still produce a read error during loading. A failed
generation discards the pipeline before retry. The app cannot guarantee recovery from an
OS-level failure in a memory-mapped file on an abruptly disconnected filesystem.

## Download plans and migration

The two family cards show readiness of the selected transformer, text encoder and VAE:
**Ready** when the model can generate and edit images, **Ready to generate** when Edit image
still needs a part, which the card names.
Alternatives are choices in the source menus; technical precision settings remain in Advanced. Describe and training add their
own dependencies only when selected. Gated repositories link to their individual access pages;
a Read token is sufficient and stays in Keychain, outside the job journal.

Downloads pin a repository revision and its complete file manifest before transfer. Staging
and partial files are on the destination volume. Full SHA-256 (LFS) or Git blob hashes are checked
before an atomic rename and source registration. Pause keeps partial files; an interrupted
active job restores paused. Locate accepts only a folder containing that job's ownership marker.
Capacity is checked for the whole new plan, then again before each job. A disconnected volume
is not replaced with a directory on the system disk.

The version 2 source registry retains the old IDs/bookmarks and backs up version 1 before its
first write. Existing managed folders are adopted in place. Multiple sources of the same format
receive separate identities. Imported files receive structural validation; a local import is
not attributed to an official repository or claimed to have passed a full payload checksum.
The local gallery record stores the exact model references. PNG exports retain the portable
settings recipe, but do not export local model identities, paths or bookmarks.

Removing a connection preserves the payload. The setup screen does not offer automatic deletion
of shared model files. System cleanup protects external originals and their linked dependencies;
explicit Remove all data can still erase owned internal models. External downloads remain on
the chosen volume. Read errors after disconnecting a memory-mapped model cannot be made safe by
preflight alone; keep its storage connected during use.

## Verification

- `python3 tools/check_model_setup.py --build-log <saved-build-log>` checks exact source selection, migration, queue recovery, checksums, range delegates, real installer finalization and the SwiftUI screen with isolated fixtures. Add `--live` for interactive UI checks.
- `tools/check_external_models.sh` runs isolated file and registry checks.
- `python3 tools/check_model_profiles.py --build-log <saved-build-log>` checks named profiles,
  exact bundle switching, legacy state and failure atomicity without running ML.
- `tools/check_external_models.sh --volume` additionally creates its own temporary APFS
  image, unmounts it, checks offline state in a new process, and remounts it at another path.
- `tools/check_external_models.sh --inspect <folder>` checks recognized components in a
  supplied folder without copying weights, saving connections, or loading models.
- After an Xcode Release build into `.build-xcode`, run
  `python3 tools/check_external_engine.py --build-log <saved-build-log>` to exercise the
  actual VAE/Qwen loader resolver paths with sparse synthetic files. This loads no ML models.

All fixture images, mounts and test executables are temporary. Actual SMB/NFS behaviour,
server authentication and full generation with large external weights need testing against
the intended storage and models. No live user library is used by these checks.
