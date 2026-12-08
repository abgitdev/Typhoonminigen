<p align="center">
  <img src="docs/screenshots/generate.jpg" width="100%" alt="Typhoonminigen: the Generate tab with a finished Klein 9B render above the prompt bar, and live CPU, GPU, RAM and MLX memory in the status bar">
</p>

<p align="center">
  <a href="https://github.com/abgitdev/Typhoonminigen/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/abgitdev/Typhoonminigen?label=release&labelColor=1b1b1f&color=d8a06e"></a>
  <a href="https://github.com/abgitdev/Typhoonminigen/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/abgitdev/Typhoonminigen/total?label=downloads&labelColor=1b1b1f&color=d8a06e"></a>
  <a href="https://github.com/abgitdev/Typhoonminigen/actions/workflows/build.yml"><img alt="Build status" src="https://img.shields.io/github/actions/workflow/status/abgitdev/Typhoonminigen/build.yml?branch=main&label=build&labelColor=1b1b1f"></a>
  <a href="https://github.com/abgitdev/Typhoonminigen/actions/workflows/build.yml"><img alt="CI status" src="https://img.shields.io/github/actions/workflow/status/abgitdev/Typhoonminigen/build.yml?branch=main&label=CI&labelColor=1b1b1f"></a>
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-2ea44f?labelColor=1b1b1f"></a>
  <img alt="Free, no subscriptions" src="https://img.shields.io/badge/price-free%2C%20no%20subscriptions-2ea44f?labelColor=1b1b1f">
  <img alt="Runs locally, no cloud" src="https://img.shields.io/badge/privacy-runs%20locally%20%C2%B7%20no%20cloud-2ea44f?labelColor=1b1b1f">
</p>
<p align="center">
  <img alt="macOS 14 or newer" src="https://img.shields.io/badge/macOS-14%2B-d1d1d6?labelColor=1b1b1f">
  <img alt="Apple Silicon" src="https://img.shields.io/badge/Apple%20Silicon-arm64-d1d1d6?labelColor=1b1b1f">
  <a href="#tested-setup"><img alt="Tested on a Mac mini M4 with 32 GB" src="https://img.shields.io/badge/tested-Mac%20mini%20M4%20%C2%B7%2032%20GB-6e7681?labelColor=1b1b1f"></a>
  <a href="#12-languages-and-five-themes"><img alt="12 interface languages" src="https://img.shields.io/badge/languages-12-8957e5?labelColor=1b1b1f"></a>
  <a href="#12-languages-and-five-themes"><img alt="5 themes" src="https://img.shields.io/badge/themes-5-8957e5?labelColor=1b1b1f"></a>
  <a href="#generate"><img alt="Two workspaces: full and compact" src="https://img.shields.io/badge/workspace-full%20%C2%B7%20compact-8957e5?labelColor=1b1b1f"></a>
</p>
<p align="center">
  <a href="#library"><img alt="Library: 653 cards in 26 sections" src="https://img.shields.io/badge/Library-653%20cards-d8a06e?labelColor=1b1b1f"></a>
  <a href="#edit-image--beta"><img alt="Edit image: Replace object, Add object, Remove object and Recolor" src="https://img.shields.io/badge/Edit%20image-replace%20%C2%B7%20add%20%C2%B7%20remove%20%C2%B7%20recolor-d8a06e?labelColor=1b1b1f"></a>
  <img alt="Models: FLUX.2 Klein 4B and 9B" src="https://img.shields.io/badge/FLUX.2%20Klein-4B%20%7C%209B-6e7681?labelColor=1b1b1f">
  <img alt="Engine: MLX" src="https://img.shields.io/badge/engine-MLX-6e7681?labelColor=1b1b1f">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-6e7681?labelColor=1b1b1f">
  <a href="#lora-training"><img alt="LoRA training on the Mac" src="https://img.shields.io/badge/LoRA%20training-on%20device-6e7681?labelColor=1b1b1f"></a>
  <img alt="No Python, no server" src="https://img.shields.io/badge/no%20Python-no%20server-6e7681?labelColor=1b1b1f">
  <a href="https://www.virustotal.com/gui/file/65c13fcf74c4fa1394d4f7c65c4eae0602d199721ec9351ad792f2e8689fd5fa"><img alt="VirusTotal: no security vendor flagged the 2.9 DMG" src="https://img.shields.io/badge/VirusTotal-clean-2ea44f?labelColor=1b1b1f"></a>
</p>

<h3 align="center">Typhoonminigen creates and edits images with FLUX.2 Klein on your Apple Silicon Mac, fully local and free.</h3>

<p align="center">
  <a href="https://github.com/abgitdev/Typhoonminigen/releases/latest"><b>Download the DMG</b></a> · <a href="#install">Install</a> · <a href="#what-you-can-do">What you can do</a> · <a href="#whats-new-in-29">What's new</a> · <a href="#build-from-source">Build from source</a>
</p>

<p align="center">
  <img src="docs/screenshots/tour.gif" width="100%" alt="A short tour of Typhoonminigen: choosing the model and size, browsing the prompt Library, the Models screen and the themes, then generating a living-room picture locally from a long prompt.">
</p>

## A native image generator that stays on your Mac

Typhoonminigen is a native macOS app for **FLUX.2 Klein**. It runs fully on-device on Apple
Silicon through **MLX**: no Python, no ComfyUI, no local server. Type a prompt in **any
language**, press Generate, get an image. Reference images (image-to-image), LoRA adapters, an
on-device **LoRA Training Studio**, a **653-card Library**, local **Edit image · Beta** and a
gallery where every image carries its own reproducible recipe.

- **Everything runs locally.** The app keeps no analytics and writes nothing to the macOS
  unified log.
- **Your images and data stay on this Mac.** Full-resolution renders (each with its recipe
  embedded), the gallery index, thumbnails and logs use the app-owned locations described in
  [Storage and testing](docs/STORAGE_AND_TESTING.md); the **System** tab has their cleanup
  controls.
- **The network is used only for what you ask.** Model downloads come from Hugging Face. Your
  Hugging Face token is stored in the macOS **Keychain** and sent only to huggingface.co to
  authenticate gated downloads. **Check for updates on launch** in **System** is off until you
  turn it on; it then asks api.github.com for the latest release, at most once an hour, and
  sends nothing else.

> Not affiliated with SCB 10X's "Typhoon" LLMs or any other Typhoon-named project. "FLUX" is a
> trademark of Black Forest Labs; this is an independent client for it.

## Install

1. Download `Typhoonminigen-2.9.dmg` from the
   [Releases page](https://github.com/abgitdev/Typhoonminigen/releases/latest) and open it.
2. Drag **Typhoonminigen** to **Applications**.
3. Open Typhoonminigen from your Applications folder; see [First launch](#first-launch).

To check the download, run `shasum -a 256 ~/Downloads/Typhoonminigen-2.9.dmg` in Terminal. It
should print the SHA-256 given in the release notes.

**Updating from 2.0:** quit 2.0 first. On first launch, 2.9 offers to copy your existing library
into its new storage; your original library is kept in place for rollback, and external models
stay where they are. Gallery deletions in 2.9 also remove the matching images from the original
library. Details: [Storage and testing](docs/STORAGE_AND_TESTING.md).

### First launch

The release is **ad-hoc signed**, without an Apple Developer ID signature or notarization, so
macOS may block the first launch of a downloaded copy. If it does and you trust this copy, open
**System Settings › Privacy & Security**, find the Typhoonminigen message and click
**Open Anyway**, then confirm **Open**. This is needed once: it saves an exception for this app.
See [Apple's opening instructions](https://support.apple.com/en-us/102445). A locally
[built copy](#build-from-source) does not require removing a quarantine flag from a downloaded
application.

### Your first model

Model weights are not bundled. Prepare them in **Models** before generation, image
understanding or training:

1. Choose **Klein 4B** or **Klein 9B**. On first launch the app selects **Klein 4B** below 32 GB
   and **Klein 9B** from 32 GB.
2. Under **Save downloads to**, choose **This Mac** or **Choose folder…**, then press
   **Download missing files**. Or choose **Find my models in a folder…** to use compatible
   weights you already have, where they are.
3. When the download or connection finishes, click **Use this model** so Generate uses exactly
   the model and precision you prepared.

| Tier | Params | Text encoder | License | Download |
|---|---|---|---|---|
| **Klein 4B** (default) | 4B | Qwen3-4B | Apache-2.0 | Tokenless — choose **This Mac** or **Choose folder…** under **Save downloads to**, then press **Download missing files** |
| **Klein 9B** | 9B | Qwen3-8B | FLUX.2 Klein \[Non-Commercial] License | Gated — needs a free HF token + license acceptance |

For the gated **Klein 9B**, create a free **Read** token at
[huggingface.co/settings/tokens](https://huggingface.co/settings/tokens), accept the Klein 9B
license (the app links you straight to it), and paste the token into the app's **Models** tab.
Klein 4B needs no token. You accept each model's license under your own Hugging Face account.

## What you can do

### Generate

<p align="center">
  <img src="docs/screenshots/generate-workspace.jpg" width="100%" alt="The full Generate workspace: Model, Prompt, Aspect, Steps, Seed, LoRA, Presets, Character sheet, Region and References on the left, the empty canvas in the middle, and the live GENERATION, CPU, GPU, RAM, MLX MEMORY and STORAGE meters on the right">
</p>

The full workspace keeps every setting in a panel on the left and live telemetry on the right:
**GENERATION**, **CPU**, **GPU**, **RAM**, **MLX MEMORY** and **STORAGE**. You get it when
**Compact Generate workspace** in **System** is off; small windows always use the compact layout.

- **Text-to-image** in any language. The Qwen3 encoder understands **prompts in any language
  natively**; no translation needed.
- **Image-to-image** with up to 4 reference images, optionally described for you by an
  on-device vision model (Qwen3.5 Vision 0.8B, 2B, 4B or 9B, or Qwen3.8 27B Uncensored MLX
  4-bit; choose and prepare it separately in Models).
- **Steps and guidance.** Both tiers share one VAE. Guidance is fixed at **1.0** (the distilled
  Klein tiers are CFG-free); steps default to Klein's distilled sweet spot of **4** and are
  adjustable in the app.
- **The compact workspace** keeps the canvas large: **Size & LoRA**, **Styles**,
  **Character sheet**, **Region**, **References**, **More**, **Stats** and **AI** each open their
  own panel above the prompt bar.
- **Prompt presets:** curated, BFL-ordered phrase chips (camera, lighting, look…) plus your own.
- **Character sheets:** compose multiple views of the same character in one image.
- **Custom canvas size:** type your own width and height.
- **Queue & batch:** render a series; you're notified when a long run finishes.
- **Live system telemetry:** CPU / GPU / RAM / MLX memory / disk.

Klein is a 4-step distilled model on a pinned engine: no negative prompts, sampler/CFG choice,
outpainting or ControlNet. Ordinary image-to-image regenerates the whole scene from references.

### Edit image · Beta

<p align="center">
  <img src="docs/screenshots/edit-image.jpg" width="100%" alt="Edit image · Beta: a living room in the editor, with the Brush tool, Material / finish selected and the edit model Klein 9B · 8-bit">
</p>

**Edit image** opens in its own window from **Edit** on a result or **Edit image** in Gallery.
Select an area with **Brush**, **Area** or **Object · click**, then choose **Recolor**,
**Material / finish**, **Replace object**, **Add object** or **Remove object**. Edit image
applies a local selection and preserves the original pixels outside it. Review the preview
before saving; **Save & continue** creates a new version, and the original stays in Gallery.

<p align="center">
  <img src="docs/screenshots/edit-image.gif" width="100%" alt="Edit image in action: the painting above the fireplace is selected, 'replace the painting' is typed, and after the local render a portrait takes its place.">
</p>

<p align="center">
  <img src="docs/screenshots/edit-image-add.gif" width="49%" alt="Add object: the sofa is selected, 'add a dog on the sofa' is typed, and undo/redo compares the sofa without and with the dog.">
  <img src="docs/screenshots/edit-image-remove.gif" width="49%" alt="Remove object: the vase of flowers on the coffee table is selected and removed, and undo/redo compares the table with and without it.">
</p>

- **Remove object:** select the complete object and its shadow; the optional text names the
  object to remove, for example “the cat”. When the text is empty, on-device Apple Vision
  identifies the selection crop offline and suggests a name in the editor; use **Edit name** to
  correct it. If no confident name is found, removal uses the generic selection description.
  The instruction route uses the original image as context; the selection guides the editable
  area but does not guarantee that the object disappears. Removal can fail: retry or adjust the
  selection if needed.
- **Add object** uses a focused context window and asks for an additional subject, preserving
  existing objects outside the selection.
- **Preview** can show the actual selection; preview and Gallery show the rendered edit
  resolution, which can be lower than the saved image dimensions. Generative colour changes can
  still alter details inside the selection.
- **Object selection** proposes a part or surface at the click. Click the same spot again to
  switch between part and whole object; Shift-click starts with the whole object. Brush and Area
  remain available for corrections. Whole-object selection preserves the complete clicked Vision
  component, including its original edge.
- **Better object selection — Download 80 MB** in the editor uses the same download queue as
  **Models → Object selection**, with progress and pause/resume; **Not now** keeps the built-in
  selector available. The optional model is Apple's
  [SAM 2.1 Tiny Core ML model](https://huggingface.co/apple/coreml-sam2.1-tiny) (Apache-2.0).
  After download, the open editor prepares it in the background; selection runs offline using
  Swift and Apple frameworks and checks the proposed contour again within its bounds. When Vision
  finds no object, the model compares coherent whole proposals and a bounded set of surrounding
  prompts to include attached parts such as foliage. The whole proposal can cover a larger
  foreground subject than the requested part; the first click remains useful for surfaces.
  Built-in Vision and colour/edge selection remain available while the model loads or when its
  files are unavailable. Proposals can still miss parts or include unwanted pixels: inspect the
  highlight before editing. No Python runtime is installed or called.

Edit image has its own memory and model requirements; see [Requirements](#requirements).

### Region

Region uses the selected FLUX.2 Klein model, with a shared image canvas and spatial attention
guidance for up to four objects. Open **Region** after **Character sheet**, describe the scene
and optional background, then draw or move each object's rectangle and enter its description.

<p align="center">
  <img src="docs/screenshots/region.jpg" width="100%" alt="Region: the editor with Use regions on, Klein 4B, the canvas size 1:1 · 1024 × 1024, a background field, the Draw and Move tools, one region rectangle on the canvas with its Left, Top, Right and Bottom (%) fields and prompt field, and Generate with regions in the prompt bar">
</p>

- **Canvas size** in the Region editor gives square, landscape or portrait output, or swaps its
  width and height. The seven presets match the ordinary approximately 1 MP formats (1024×1024,
  1152×864, 1248×832, 1312×736 and their portrait counterparts), fit the Region pixel limit and
  keep all region coordinates relative to the canvas. The local renderer aligns dimensions to
  32 pixels; BFL supports a wider resolution range. The same formats work in **Size & LoRA**
  while Region is enabled, and queued Region tasks can change canvas size in their editor.
- **Limits:** text-to-image with Klein 4B or Klein 9B Compact, up to 20 steps and 1,048,576
  pixels. Opening the Region editor enables the mode, fits oversized canvases to that local
  limit and turns off Enhance and previews. References, LoRA and Character sheet must be cleared
  before generation.
- **On and off:** if you close the panel without changing the starter area, Region switches off
  and your earlier settings return; once you have edited the regions, Region stays enabled across
  generation and queue capture until explicitly switched off. The Generate button states whether
  regions will be used.
- **Recipes:** new compositions describe all subjects together once and keep each object's local
  description separate. Saved older recipes retain their original behavior; choose
  **Use updated Region** in the editor to update a recipe's generation behavior while keeping its
  text and areas. Queue tasks, cards and PNG recipes retain their captured composition
  independently of later form edits. The Region model menu selects Klein 4B or 9B, and queued
  requests retain the selected model. The editor can be moved and resized; any object can be
  deleted.

Rectangles guide placement; they do not guarantee exact object boundaries, depth or overlap. The
model can place part of an object outside its rectangle. No separate image model or service is
used.

### Library

<p align="center">
  <img src="docs/screenshots/library.jpg" width="100%" alt="Library: 653 cards in 26 sections, here Interiors & Spaces with 82 cards">
</p>

**653 cards across 26 sections:** 303 native recipes and 350 imported catalog cards, each with a
bundled preview. One tap loads a card into Generate with its pinned settings. Hide cards, edit
your own, or create new ones, and save the current form and render as a card with
**Save as card**. See [Library catalog](docs/IMPORTED_PRESETS.md).

### Models

<p align="center">
  <img src="docs/screenshots/models.jpg" width="100%" alt="Models: Klein 4B ready, with its image model, text encoder and VAE connected">
</p>

Choose Klein 4B or 9B; its card shows **Ready** when it can generate and edit images
(**Ready to generate** while Edit image still needs a part). Under **Prepare your model**,
download the missing files or connect weights you already have with
**Find my models in a folder…**, then click **Use this model**. Model files can stay on an
external drive — connect them with **Find my models in a folder…** or download straight to it
via **Choose folder…** under **Save downloads to** — and an NVMe SSD in a Thunderbolt 4
enclosure works very well.

<p align="center">
  <img src="docs/screenshots/models-shared.jpg" width="100%" alt="Models: Klein 9B's parts, the optional add-ons and the expanded Advanced · precision & model files section">
</p>

**Add only what you need:** image understanding (Describe, Ask, Compare and captions) with your
choice of vision model, object selection and LoRA training. **Advanced · precision & model
files** sets the precision and shows each part's exact source, here for Klein 9B. The app
downloads only missing components, reuses shared files and resumes interrupted downloads;
**Delete files…** removes model files it downloaded or copied, and **Unload model** in System
gives the RAM back. See [External model sources](docs/EXTERNAL_MODELS.md).

### LoRA Training

<p align="center">
  <img src="docs/screenshots/training.jpg" width="100%" alt="LoRA Training: no workshops yet, with New Workshop at the top right">
</p>

Train your own LoRA fully on this Mac: photos in, auto-captions, live loss curve, checkpoint
comparison, publish to your library. No cloud, no Python. **LoRA adapters** import from
`.safetensors` (or straight from a Hugging Face URL), with an automatic tier compatibility check,
per-adapter trigger words, and any number fused at once.

### Gallery and recipes

Every image keeps its full recipe **inside the PNG**: open a result to copy the prompt, upscale
it, or **Remix** the exact settings — seed, size, steps, LoRA and all. Drop a PNG back on the
canvas to restore its settings, or drag any image straight out to Finder. Gallery Remix and
Library cards keep private reference copies so recipes still work after the originals move.
Search by prompt, LoRA or seed, and filter by model or quality. **Upscale** ×2/×4 runs through
Real-ESRGAN.

### System

<p align="center">
  <img src="docs/screenshots/system.jpg" width="100%" alt="System: the Amber theme, interface language, telemetry and maintenance">
</p>

Appearance themes, interface language, live CPU / app memory / GPU / MLX / disk, one-click
maintenance (**Unload model**, **Clear cache**, **Clear logs**, **Repair library**) and a
complete **Remove all data…**.

## 12 languages and five themes

The interface is translated into 12 languages, and you can switch without restarting:

> English · Español · Deutsch · Italiano · Français · Українська · हिन्दी · Русский · 한국어 ·
> 简体中文 · 日本語 · Português (Brasil)

**System → Appearance** offers five themes: the original **Amber**, plus **Storm**,
**Porcelain**, **Aurora** and **Glass**.

<p align="center">
  <img src="docs/screenshots/themes.jpg" width="100%" alt="System in the Storm, Porcelain, Aurora and Glass themes">
</p>

## Tested setup

| | |
|---|---|
| Mac | Mac mini with Apple M4 and 32 GB of unified memory |
| macOS | macOS 27.2 |
| Models | FLUX.2 Klein 4B and Klein 9B |

The pictures and recordings on this page come from that Mac.

Not tested: Macs with 8, 16 or 24 GB of memory, other Apple Silicon models, and macOS 14 to 26.
The memory defaults and warnings under [Requirements](#requirements) are the app's own
estimates; they were not measured on those Macs.

## Requirements

- **Apple Silicon Mac** (M1 or newer). Intel Macs are not supported (MLX is Apple-Silicon only).
- **macOS 14 (Sonoma) or newer.**
- **RAM:** usage depends on model precision, image size, references and other running apps.
  On first launch the app selects **Klein 4B** below 32 GB and **Klein 9B** from 32 GB.
  These defaults and memory warnings do not guarantee a safe peak or prevent swapping;
  ordinary 9B generation can use swap even on a 32 GB Mac.
  - **LoRA training:** the app refuses Start, Resume and Extend when its planning estimate
    exceeds installed RAM. Klein 9B training is blocked on 32 GB. Passing the estimate is
    not a measured memory guarantee for the selected resolution, rank, dataset or validation.
  - **Edit image (Beta):** Klein 4B edits require at least **24 GB**, the **BF16 4B
    transformer** (Better/Best setup), and the Qwen3-4B 4-bit encoder (Better). The default
    int8 4B transformer cannot run generative edits. Klein 9B edits require at least **32 GB**
    and **Compact** (8-bit image model, **Qwen3-8B 4-bit encoder**), with a measured render-area
    cap of **1,032,192 pixels (about 1 MP)**. Region 9B also uses Compact. These requirements
    are separate from ordinary generation.
  - **Below 16 GB:** output area is capped at 820,000 pixels (about 896 × 896 for square
    images). This reduces allocations but does not establish reliable 8 GB operation.
- **Disk:** ~6 GB for Klein 4B at its default precision (~12 GB at Best; Edit image on 4B adds
  the ~8 GB BF16 image model), ~23–27 GB for Klein 9B depending on precision.
- **A Hugging Face account** with a free Read token for the gated Klein 9B.

## Known limits

- **Klein is a 4-step distilled model:** no negative prompts, sampler/CFG choice, outpainting or
  ControlNet.
- **Edit image is Beta.** Removal can fail; review every edit before saving.
- **Region placement is approximate:** an object's outline can extend beyond its rectangle.
- **Memory guidance is an estimate,** not a measured peak; see [Requirements](#requirements).
- **Klein 9B is non-commercial** under the FLUX.2 Klein license.
- **The app is ad-hoc signed and not notarized**; see [First launch](#first-launch).

### Uninstalling

Models and your library can take up several GB, and **dragging the app to the Trash does not
remove them** (macOS can't clean up after a trashed app). Model files can live in the app's
data folder or in any folder you chose for downloads or connected yourself. To reclaim the
space, first open **Models → “Advanced · precision & model files”** and use **“Delete files…”**
on each part the app downloaded or copied outside its data folder. That list shows the parts of
the selected model, precision and add-ons, so switch them to reach the others. Then open
**System → “Remove all data…”** *before* deleting the app: it deletes app data on this Mac,
including models the app downloaded or copied into its own data folder, your gallery, LoRAs,
training data, presets, private caches, logs and settings, and legacy libraries and
app-created migration/rollback copies. Model files outside app storage, folders you connected
yourself and the shared Hugging Face cache (`~/.cache/huggingface`) are kept. Cleanup failures
are reported. Then drag the app to the Trash.

## Build from source

Requires **Xcode 27** (built and checked with Xcode 27.2) with the **Metal Toolchain**
(`xcodebuild -downloadComponent MetalToolchain`, one-time, ~688 MB).

> Use `tools/build_app.sh` or `tools/bundle_app.sh`. Both invoke `xcodebuild` after the mandatory
> safety and regression checks. Plain `swift build` cannot compile MLX's Metal shaders.

The engine is temporarily a **local fork**: upstream
[`flux-2-swift-mlx`](https://github.com/VincentGourbin/flux-2-swift-mlx) `v2.4.0` plus the patches
vendored in [`patches/`](patches), applied in order. They cover:

- **Rendering correctness** — the RoPE cache is keyed on the complete position layout (a render whose
  size transposes the previous one, with or without reference images, no longer collapses into
  bands); reference VAE downsampling alignment; Region attention.
- **Editing** — masked Klein image editing with independent source conditioning and source
  initialization at the scheduled noise level.
- **Models and loading** — read-only external model resolution, explicit model paths, eager native
  weight loading from network volumes, transactional loader and credential fixes, quantized-loader
  lifetime fixes, text-encoder loading off the main thread.
- **Training** — DOP caption and adapter-scale preservation, training-state recovery, cache-coherent
  LoRA resume, progress notices, final checkpoints, released post-training validation, encoder
  ownership cleanup, strict LoRA validation.
- **Cancellation and shutdown** — Stop and Quit are honoured during model loading and in every
  generation and edit step; checkpoint closures are released.
- **Privacy and robustness** — the engine writes no prompt, caption, file name or path to standard
  output; vision preprocessing stays finite for extreme image shapes; bitmap buffers stay valid for
  the whole draw.

`Package.swift` expects it as a sibling checkout named `flux-2-swift-mlx-patched`; once upstream
ships the fixes, the plain URL pin comes back and this step goes away.

```bash
git clone https://github.com/abgitdev/Typhoonminigen.git

# Engine fork: clone upstream v2.4.0 NEXT TO the app checkout, apply the vendored patches (in order)
git clone --branch v2.4.0 --depth 1 https://github.com/VincentGourbin/flux-2-swift-mlx.git flux-2-swift-mlx-patched
for p in Typhoonminigen/patches/*.patch; do git -C flux-2-swift-mlx-patched apply "../$p"; done

cd Typhoonminigen
tools/bundle_app.sh Release          # builds + assembles .build-xcode/Typhoonminigen.app
# Or build the executable/resources without assembling an .app:
tools/build_app.sh Release .build-xcode
```

The scripts always run the Mistral fuse checks,
loader lifecycle and input regressions, LoRA/model schema checks, character recipe checks,
localization verification and dependency-notice validation. These preflight checks use synthetic
data and do not load models or open the application. Run `tools/check_build_preflight.sh` to
execute only that suite. Diagnostic build logs stay in the ignored `.local-work/build-logs/`.
The post-build check compares the notice inventory with actual linked modules; packaging also
checks the notices inside the final app and verifies its signature. The executable target's
build-tool plugin also runs mandatory Mistral guards and the loader, input, LoRA, complete model
schema, character, localization and notice regressions in direct Xcode and SwiftPM builds.
Compiler caches and synthetic fixtures use the plugin's build directory. Native bookmark and
model-store runtime checks need macOS services that Xcode's plugin sandbox blocks, so the
explicit target mode runs their complete schema portion; the wrappers and packaging always run
the full native suite outside that sandbox. A failed check never falls back to a smaller suite.
The GitHub workflow is a direct Xcode build on a shared hosted runner: it runs the plug-in's
checks except the runtime suites that need a real Mac's graphics services and timing, which
run on the Mac that builds a release.

The first build compiles MLX (including Metal shaders) from source — that part is slow. The
dependency `mlx-swift` is pinned to `0.30.6`, the version the vendored engine patches target.

See [storage, migration, rollback and isolated checks](docs/STORAGE_AND_TESTING.md) before
testing a new data format against an existing library.

## Documentation

- [External model sources](docs/EXTERNAL_MODELS.md): Find my models in a folder…, supported
  formats, connections, downloads and their checks.
- [Library catalog](docs/IMPORTED_PRESETS.md): native and imported cards, previews and the
  catalog checks.
- [Localization](docs/LOCALIZATION.md): the 12 interface languages, adding translations and
  their checks.
- [Storage and testing](docs/STORAGE_AND_TESTING.md): the storage format, migration from 2.0,
  rollback, Remove all data and the isolated checks.
- [Third-party licenses](THIRD_PARTY_LICENSES.md): the open-source components and model
  licenses.

## Changelog

### What's new in 2.9

- **12 interface languages:** use the app in your preferred language and switch without restarting.
- **New appearance themes:** choose Storm, Porcelain, Aurora or Glass alongside the original Amber.
- **406 new Library cards:** the Library grew from 247 scenes in 2.0 to 653 cards in 26
  sections, and every card comes with its own preview.
- **Region:** arrange up to four subjects with spatial regions on one canvas.
- **Edit image · Beta:** select, recolor, replace, add, remove or modify part of a picture or photo,
  in its own window.
- **Character sheets:** compose multiple views of the same character in one image.
- **Custom canvas size:** type your own width and height.
- **Simpler Models screen:** choose Klein 4B or 9B, download only the files it still needs, then
  click **Use this model**. Image understanding, object selection and LoRA training are optional
  add-ons; precision lives under **Advanced · precision & model files**.
- **Existing model folders:** in Models, **Find my models in a folder…** connects compatible
  weights you already have, where they are; **Delete files…** frees the space of model files
  the app downloaded or copied.
- **Fixes and stability:** many improvements across generation, saving, training and model setup.

### 2.0 — 57 new features

Version 2.0 was the biggest release at the time: **57 new features** across seven areas, plus an
engine-level render fix and **150+ smaller fixes** from two full audits of the codebase.

#### LoRA Training Studio — train on your Mac (16)

- **Workshops** — collect 10–50 photos of one concept, pick a trigger word, edit captions per
  image; sidecar `.txt` captions import automatically.
- **Auto-caption** with the local vision model — runs through the training queue, every caption
  saved the moment it's written.
- **Editable captioning instruction** per workshop, with presets per concept type (person, pet,
  object, style).
- **Bulk caption tools** — find & replace with a live “affects N of M” preview, append/prepend.
- **Trigger-in-caption lint** with a one-click fix (the engine adds the trigger at train time).
- **Training forge** — tier, steps, resolution, rank, checkpoint cadence, regularization; live
  readiness gates (weights on disk? RAM fits?); the dataset is frozen immutably per run.
- **Dataset insight** — a live “each of your N images is seen ~X×” line with sourced advice bands
  while you pick the step count.
- **Live training monitor** — loss curve (raw + smoothed), checkpoint markers, Pause, mid-run
  Checkpoint, and a graceful Stop that saves a checkpoint first.
- **Training queue** — line up several trainings; they run one after another, and renders queued
  during a training fire the moment the trainer goes idle.
- **Checkpoint compare matrix** — validation prompts × checkpoints, with the engine's no-LoRA
  baseline pinned on top; a lightbox scrubs one prompt through training time on the same seed.
- **Publish** the best checkpoint straight into your LoRA library — trigger word set, with an
  auto-generated, exportable model card.
- **Extend a finished training** (+250/+500/+1000 steps) from its last checkpoint with optimizer
  momentum intact — the fix for “looks undertrained”.
- **Clone any training** as a draft to A/B a single setting.
- **Reusable validation prompt sets**, with an optional pinned seed per prompt.
- **Rolling checkpoint retention** (keep the last N weight sets — previews always stay) and
  **mirror augmentation** to double a small dataset at forge time.
- **Training memory preflight** — refuses runs whose planning estimate exceeds installed RAM.
  The estimate does not guarantee the actual peak or prevent memory pressure during a run.

#### LoRA library (10)

- **Unlimited stacking** (was 2) — add any number of compatible adapters, each with its own strength.
- **Strength sweep** — one click queues the same prompt + seed at 0.6 → 1.1 to find the sweet spot.
- **Pin a default strength** per adapter — pre-selected on every future add.
- **Bake a strength into a copy** — so 1.0 of the new file means exactly your 0.8.
- **Merge** several same-tier adapters into one `.safetensors`.
- **Identity cards** — description, default strength, provenance and date for every adapter.
- **Import from a Hugging Face URL** — compatibility is checked against the file header *before*
  the big download starts.
- **Metadata round-trip** — trigger and base-model tags are read from ai-toolkit/kohya metadata on
  import and written back on publish, so adapters stay portable.
- **Copy-trigger and reveal-in-Finder** buttons on every adapter row.
- **`[trigger]` placeholder** — drop the active LoRA's trigger word exactly where you want it in a prompt.

#### Generate (10)

- **Real steps slider** (1–50) — Klein's distilled sweet spot of 4 stays the default; raise it to
  chase detail, no model reload.
- **Quality presets** — pick the quantization per tier: Klein 4B Low/Medium/Better/Best,
  Klein 9B Standard/Best (with an honest note when two rungs render identically).
- **Seven aspect-ratio presets**, all at Klein's ~1 MP sweet spot.
- **Up to 4 reference images** (was 3).
- **Enhance-prompt reveal** — the exact rewritten prompt the model saw is saved with the image and
  shown in the gallery. No more black box.
- **AI insights: Ask** — ask the local vision model anything about your render.
- **AI insights: Compare** — score how closely the result matches your reference (scene + style, 0–10).
- **Reference ⇄ result flip** — click the reference thumbnail on a render to flip between them in
  place; the honest identity check.
- **Save as card** — snapshot the whole form (prompt, chips, model, steps, quality, size, seed)
  plus the on-screen render into your own Library card.
- **Live render telemetry** — the canvas says what's happening before step 1 and shows s/step
  during the render. New results record timing and the highest sampled process memory footprint;
  brief peaks between samples can be missed.

#### Library (5)

- **Rebuilt from scratch: 247 ready scenes across 19 studios** in 2.0 (653 cards in 26 sections
  since 2.9) — cinema, portrait, product,
  interiors, exteriors, food, automotive, anime, game concept art and more.
- **Every card's preview is a real render of that exact recipe** — not an illustration.
- **Cards restore their pinned settings** (model, steps, quality, size — many pin the exact seed,
  so rendering unchanged reproduces the preview).
- **Fully editable** — hide any built-in card or whole studio, Delete all, Restore all; nothing is
  ever destroyed.
- **Your own cards and sections** — build cards in an editor with cover, chips and pinned
  settings, or save one straight from Generate.

#### Models & downloads (6)

- **Two model families: Klein 4B and 9B** — download the files or use existing ones with
  **Find my models in a folder…**. Precision and individual sources live under Advanced;
  Describe and LoRA training are optional.
- **Choose where downloads go** — this Mac, an external disk, or a network folder mounted in
  Finder. Only missing components are queued, and shared files are reused.
- **Persistent, resumable downloads** — partial files stay on the chosen volume. Interrupted
  jobs reopen paused; Resume verifies pinned revisions and full file checksums before installation.
- **Connect existing weights without copying** — scan a parent folder, review the detected
  components, and connect them together. Copying is an explicit alternative.
- **Exact model selection** — the chosen encoder precision and source reach the loader. Render
  queue items and local gallery recipes retain their model identities. Offline sources remain
  saved and offer Retry / Locate; unused alternatives do not block the selected model.
- **Explicit optional models** — Describe and training use prepared files; they no longer begin
  hidden model downloads. See [model setup and storage](docs/EXTERNAL_MODELS.md).

#### Gallery & Queue (7)

- **Search & filters** — search by prompt, LoRA name or exact seed; filter by model, adapter or
  quality, with a live count.
- **Per-LoRA render counts** — every adapter shows how many renders used it; click through to the
  pre-filtered gallery.
- **Batch upscale** — multi-select ×2/×4 runs through the queue with per-task error isolation.
- **“Iteration N / M” labels** when a prompt has several seed variants.
- **Queue: move-to-top**, plus a live “step X / N” and ETA on the running task.
- **Grouped sidebar** with a live activity dot on Queue while a run is going.
- **Large ‹ › arrows** in the gallery detail view.

#### System & safety (3)

- **Health chip** — a red status-bar warning when swap or free disk reach risky levels, with
  recovery advice; disappears when both recover.
- **Repair Library** — re-syncs the gallery with the Images folder: recipe-bearing PNGs are
  re-adopted with full metadata, dead records pruned, unreadable strays quarantined — files are
  never deleted.
- **“Remove all data”** — clears current and legacy app-owned data, retained migration copies,
  settings and the Keychain token, and reports cleanup failures. Shared download caches and
  external originals remain protected.

#### Under the hood

- **Engine fix (vendored patch):** renders no longer collapse into repeated bands when a size
  transposes the previous one (portrait right after landscape) — a RoPE-cache collision fixed at
  the source.
- **150+ fixes and hardening changes** from two full adversarial audits — download auth hygiene,
  queue-handoff races, training-state edge cases, atomic writes, honest error surfacing.

## Credits

Built on [`flux-2-swift-mlx`](https://github.com/VincentGourbin/flux-2-swift-mlx) (the FLUX.2 MLX
engine) and [`mlx-swift`](https://github.com/ml-explore/mlx-swift). Models by
[Black Forest Labs](https://blackforestlabs.ai) (FLUX.2 Klein) and the Qwen team (text encoders);
upscaling by [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN).

## License

App code: **[MIT](LICENSE)**. Third-party components and model licenses:
**[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**. Klein 4B is Apache-2.0 (commercial use OK);
**Klein 9B is non-commercial** under the FLUX.2 Klein license — using it is between you and Black
Forest Labs. The app is free; if it is useful to you, you can support it on Ko-fi — entirely
optional.

<p align="center">
  <a href="https://ko-fi.com/abgitdev"><img alt="Ko-fi" src="https://img.shields.io/badge/Ko--fi-abgitdev-ff5e5b?logo=ko-fi&logoColor=white&labelColor=1b1b1f"></a>
</p>
