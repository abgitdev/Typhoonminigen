import SwiftUI

struct HelpView: View {
    var onShowTutorial: () -> Void = {}
    var onShowWhatsNew: () -> Void = {}

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    SectionTitle(text: L10n.tr("Help"))
                    Spacer()
                    Text(L10n.tr("quick reference")).font(.fxMono(11)).foregroundStyle(Color.fxText3)
                }

                Text(L10n.tr("Typhoonminigen renders images with FLUX.2 Klein entirely on this Mac — and every control explains itself: hover anything for a tooltip."))
                    .font(.fx(12)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding(.top, 8).padding(.bottom, 14)

                HStack(spacing: 10) {
                    Button {
                        onShowTutorial()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "sparkles.rectangle.stack").font(.system(size: 12))
                            Text(L10n.tr("Show the welcome tour again"))
                        }
                    }
                    .buttonStyle(FxSecondaryButtonStyle(height: 32, accentText: true))
                    .help(L10n.tr("Re-watch the welcome tour. Finishing it applies the update-check choice on its last page; skipping changes nothing."))

                    Button {
                        onShowWhatsNew()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "wand.and.sparkles").font(.system(size: 12))
                            Text(L10n.tr("What's new in \(AppVersion.current)"))
                        }
                    }
                    .buttonStyle(FxSecondaryButtonStyle(height: 32, accentText: true))
                    .help(L10n.tr("The changes in this version — the same window that appears once after every update."))
                }

                HelpSection(title: L10n.tr("GETTING STARTED")) {
                    HelpRow(L10n.tr("Klein 4B vs 9B"),
                            L10n.tr("4B is the smaller tier — less disk and RAM; 9B renders finer detail but costs more of both. Install either (or both) in Models."))
                    HelpRow(L10n.tr("Downloading"),
                            L10n.tr("The Models tab handles every download; each component — transformer, text encoder, VAE — is its own row and downloads separately, so start the ones you need and they run one after another. Downloads RESUME where they stopped if interrupted (even after quitting). When a model you need isn't on disk, the canvas lists exactly which parts are missing and how many GB to fetch."))
                    HelpRow(L10n.tr("HF token"),
                            L10n.tr("Only the gated Klein 9B needs a Hugging Face token — it's stored in the macOS Keychain and sent only to huggingface.co to authenticate the gated download (never to anyone else). 4B downloads without an account."))
                    HelpRow(L10n.tr("First render"),
                            L10n.tr("Loads the model into RAM first — expect about a minute before the first image; later renders skip it."))
                    HelpRow(L10n.tr("Removing everything"),
                            L10n.tr("Models and your library live in the app’s data folder and can take up several GB even after you drag the app to the Trash. To reclaim the space, use System → “Remove all data…” before deleting the app. This deletes app data on this Mac, including models the app downloaded or copied into its own data folder, your gallery, LoRAs, training data, presets, private caches, logs and settings. Model files outside app storage, folders you connected yourself and the shared Hugging Face cache (~/.cache/huggingface) are kept. To free space where the app downloaded or copied model files outside its data folder, use Models → “Delete files…” first."))
                }

                HelpSection(title: L10n.tr("GENERATE")) {
                    HelpRow(L10n.tr("Prompt"),
                            L10n.tr("Plain natural language, any language — Klein renders best at 40–70 words."))
                    HelpRow(L10n.tr("Presets & LOOKS"),
                            L10n.tr("Chips that append curated style phrases to your prompt; toggle one off to remove its phrase."))
                    HelpRow(L10n.tr("Aspect chips"),
                            L10n.tr("Every ratio — including portrait 9:16 — targets ~1 megapixel, Klein's sweet spot. Render small, upscale after."))
                    HelpRow(L10n.tr("Quality"),
                            L10n.tr("Picks the quantization, which affects sharpness, RAM and disk use, and render time. Klein 4B has Low / Medium / Better / Best, Klein 9B has Standard / Best. The image-model precision (8-bit qint8 → full bf16) makes the biggest difference. The text-encoder bit depth makes a smaller difference. On 9B both rungs use the full bf16 image model. Standard uses the 4-bit text encoder and Best uses the 8-bit one. Edit photo and Region on 9B use a lighter Compact setting (8-bit image model, 4-bit encoder)."))
                    HelpRow(L10n.tr("Steps"),
                            L10n.tr("How many denoise steps to run (1–50). Klein's sweet spot is 4 — it's step-distilled — so raise it only to chase extra detail, at the cost of time (no model reload). Always starts at 4 on launch."))
                    HelpRow(L10n.tr("Seed"),
                            L10n.tr("The same seed with the same settings reproduces an image exactly. Empty = a new random seed every render."))
                    HelpRow(L10n.tr("Batch"),
                            L10n.tr("The same prompt rendered N times — with a fixed seed the series runs seed, seed+1, …; with an empty Seed field every image gets a fresh random seed."))
                    HelpRow(L10n.tr("Compact workspace"),
                            L10n.tr("In the compact workspace, the prompt stays below the canvas. The model chip, Size & LoRA, Styles, Character sheet, Region, References and More open panels. After a render, AI opens its own panel. Stats opens telemetry. System → Appearance switches themes and the default layout. Small windows always use compact controls."))
                    HelpRow(L10n.tr("Enhance prompt"),
                            L10n.tr("Qwen3 rewrites the prompt with extra descriptive detail before rendering (text-only — ignored when references are attached). The prompt the model actually used is saved and shown in the gallery detail, so the rewrite is no longer a black box."))
                    HelpRow(L10n.tr("Live preview"),
                            L10n.tr("Shows the image while it renders. Choose Off, At ~75% (one clean preview near the end) or Every step (the first steps look noisy). Off is the fastest. Region renders have no live preview."))
                }

                HelpSection(title: L10n.tr("LIBRARY")) {
                    HelpRow(L10n.tr("Studios & scenes"),
                            L10n.tr("Ready-made scene recipes grouped by studio — portrait, product, cinema, interiors, exteriors, food, cars and more. Every card's preview is a real render of that exact recipe, not an illustration."))
                    HelpRow(L10n.tr("Load a scene"),
                            L10n.tr("Tap a card to load its subject and style into Generate — edit the subject, then render or add to the queue. Cards also restore their pinned render settings (model, steps, quality, size); many pin the exact seed, so rendering unchanged reproduces the preview."))
                    HelpRow(L10n.tr("Add to queue"),
                            L10n.tr("The ⊕ on a card queues that scene directly; stack several and Run all from the Queue tab."))
                    HelpRow(L10n.tr("Your own cards"),
                            L10n.tr("\u{201C}New card\u{201D} opens an editor: subject, chips, a note, a cover image and optional pinned settings — filed under any section, or a new one you name. Even faster: \u{201C}Save as card\u{201D} on Generate snapshots the whole form — prompt, chips, model, steps, quality, size, seed — and takes the render on screen as the cover."))
                    HelpRow(L10n.tr("Make it yours"),
                            L10n.tr("The Edit button turns on delete controls: hide any built-in card or whole section — even Delete all. Nothing is destroyed; Restore all brings every built-in back. Your own cards (badged YOURS) can be edited any time, and deleting one is permanent."))
                    HelpRow(L10n.tr("Honest limits"),
                            L10n.tr("Each card carries a note on what the model can't nail, and a panel lists traps to avoid — legible text, logos and brands, real 3D or vector assets."))
                }

                HelpSection(title: L10n.tr("QUEUE")) {
                    HelpRow(L10n.tr("Add to queue"),
                            L10n.tr("Builds a task from the current form without running it — line up many different prompts, then run them together."))
                    HelpRow(L10n.tr("Run all"),
                            L10n.tr("The Queue tab runs every task in order; finished images land in the Gallery."))
                    HelpRow(L10n.tr("Duplicate"),
                            L10n.tr("Copy a task with new random seeds (variants), the same seed, or sequential seeds — the fast way to make one prompt × N seeds."))
                    HelpRow(L10n.tr("Reorder & stop"),
                            L10n.tr("Move a task up / down — or jump it straight to the front with the ⤒ button — and remove any with ✕. Stop finishes the current image and keeps the rest queued — Run all resumes."))
                    HelpRow(L10n.tr("Live progress"),
                            L10n.tr("The running task shows its denoise step (“step X / N”) and an estimated time left; the sidebar Queue gets a live dot while a run is going."))
                }

                HelpSection(title: L10n.tr("REFERENCES (I2I)")) {
                    HelpRow(L10n.tr("Slots"),
                            L10n.tr("Up to 4 reference images; the first one snaps the output size to match."))
                    HelpRow(L10n.tr("Whole scene"),
                            L10n.tr("References guide a new rendering of the whole scene. For a local change, open Edit on the result or Edit image in Gallery."))
                    HelpRow(L10n.tr("Local edits"),
                            L10n.tr("Select an area with Brush, Area or Object · click. Then choose Recolor, Material / finish, Replace object, Add object or Remove object. Review the preview before saving.") + " " + L10n.tr("Save & continue creates a new version; the original stays in Gallery."))
                    HelpRow(L10n.tr("Selection boundaries"),
                            L10n.tr("Object proposes foreground objects from a click. Use Area or Brush for walls and floors. Include the whole object and its shadow when removing or replacing it. Pixels outside the highlighted area stay unchanged; shape, edges and shadows inside it can be distorted, so check the preview before saving."))
                    HelpRow(L10n.tr("Describe with AI"),
                            L10n.tr("A local vision model appends an editable description of the reference to the prompt."))
                    HelpRow(L10n.tr("Flip to compare"),
                            L10n.tr("Click a reference thumbnail on the result — on the canvas or in the gallery detail — to flip between your reference and the render in place, the honest way to check how close it came."))
                }

                HelpSection(title: L10n.tr("AI INSIGHTS")) {
                    HelpRow(L10n.tr("Where"),
                            L10n.tr("After a render, open AI in the compact prompt bar, or the “AI insights” card under the classic Generate controls. It uses the local vision model chosen in Models, the same as Describe with AI — fully local, one job at a time, and disabled while a render or queue is running (Cancel stops it)."))
                    HelpRow(L10n.tr("Ask"),
                            L10n.tr("Type any question about the current image — “what's the lighting?”, “is the text legible?” — and the model answers in place."))
                    HelpRow(L10n.tr("Compare to reference"),
                            L10n.tr("For image-to-image: scores how closely the result matches your first reference on scene and style (0–10), with a short reason for each."))
                }

                HelpSection(title: L10n.tr("LORA")) {
                    HelpRow(L10n.tr("Compatibility"),
                            L10n.tr("Klein-architecture adapters only — 9B = dim 4096, 4B = dim 3072. FLUX.1 / Dev adapters won't load."))
                    HelpRow(L10n.tr("Stacking"),
                            L10n.tr("Add as many compatible adapters as you like, each with its own strength — their effects combine. A sweep button renders the same prompt at rising strengths so you can pick the best, and a pin saves an adapter's default strength."))
                    HelpRow(L10n.tr("Toolbox"),
                            L10n.tr("Bake a chosen strength into a copy, merge several same-tier adapters into one, keep an identity card per adapter, and import a LoRA straight from a Hugging Face URL — its compatibility is checked before the download."))
                    HelpRow(L10n.tr("Trigger words"),
                            L10n.tr("Saved per adapter and appended to the prompt automatically while the LoRA is active. Write [trigger] anywhere in a prompt to drop the word exactly there instead. Each adapter also has a button to copy its trigger word and one to reveal its file in Finder."))
                    HelpRow(L10n.tr("Switching"),
                            L10n.tr("Changing the adapter set or a strength reloads clean model weights first — instant when cached, up to ~1 min from a cold disk."))
                }

                HelpSection(title: L10n.tr("TRAINING (LoRA)")) {
                    HelpRow(L10n.tr("Workshops"),
                            L10n.tr("A workshop holds one concept: 10–50 photos of your subject, a single trigger word and a description. Sidecar .txt captions import automatically; Auto-caption writes the rest with the local vision model. Captions are stored WITHOUT the trigger — the engine adds it at train time (a lint offers to strip it if it sneaks into a caption)."))
                    HelpRow(L10n.tr("Captions"),
                            L10n.tr("Auto-caption batches run through the training queue, and every caption saves the moment it's written — a cancel or quit keeps what's done. The instruction the vision model follows is editable per workshop (with presets per concept type), and bulk find & replace or append/prepend fixes a whole dataset at once."))
                    HelpRow(L10n.tr("Trainings"),
                            L10n.tr("\u{201C}New training\u{201D} freezes the workshop's images and captions into an immutable run — tier, steps, resolution, rank. Its live monitor opens by itself: loss curve, checkpoint markers, Pause / Checkpoint / Stop (a graceful Stop saves a checkpoint first and shows its progress)."))
                    HelpRow(L10n.tr("Memory honesty"),
                            L10n.tr("Training uses planning floors of 22 GiB for Klein 4B and 34 GiB for Klein 9B at 512px with gradient checkpointing. Higher resolution and DOP add estimated overhead; rank, batch size, dataset caching and validation also affect the actual peak. These are estimates, not reserved or measured memory. The app blocks training when its estimate exceeds installed RAM, so 9B training remains blocked on a 32 GiB Mac. Check measured process and MLX usage separately in System."))
                    HelpRow(L10n.tr("Queue"),
                            L10n.tr("While one training runs, others offer \u{201C}Add to queue\u{201D} — they start automatically one after another (still one at a time, memory-safe). Generation cooperates: Run all pressed during a training arms the render queue to fire the moment the trainer is idle."))
                    HelpRow(L10n.tr("Checkpoints & publish"),
                            L10n.tr("A finished training shows a compare matrix — one column per validation prompt, one row per checkpoint, with the engine's no-LoRA baseline pinned on top (if a checkpoint looks like that row, it hasn't learned your subject). Publish the best one into the LoRA library with its trigger set — the final step isn't always the best (it can overfit)."))
                    HelpRow(L10n.tr("Extend"),
                            L10n.tr("A finished training can continue (+250 / +500 / +1000 steps) from its last checkpoint with optimizer momentum intact — the fix for \u{201C}looks undertrained\u{201D}. The total rounds up to the checkpoint grid."))
                    HelpRow(L10n.tr("Trained elsewhere"),
                            L10n.tr("LoRAs trained on a rented GPU (ai-toolkit / kohya) import via the LoRA tab — drop the .safetensors; the trigger and base-model tags are read from its metadata when present, and published LoRAs carry the same tags back out."))
                    HelpRow(L10n.tr("More tools"),
                            L10n.tr("Clone a finished training as a draft to A/B one setting, reuse saved validation-prompt sets, keep only the last N checkpoints (previews always stay), mirror-augment the dataset at forge time, and export a model card with any published adapter."))
                }

                HelpSection(title: L10n.tr("GALLERY & RECIPES")) {
                    HelpRow(L10n.tr("PNG recipe"),
                            L10n.tr("Every generated PNG embeds its recipe — prompt, seed, size, model, LoRA. References aren't embedded; Remix reloads them from their original files while those still exist on disk."))
                    HelpRow(L10n.tr("Remix"),
                            L10n.tr("Loads an image's recipe back into the Generate form."))
                    HelpRow(L10n.tr("Iterations"),
                            L10n.tr("When you've rendered the same prompt several times (different seeds), the detail view labels each one “iteration N / M” so the variants are easy to tell apart."))
                    HelpRow(L10n.tr("Enhanced prompt"),
                            L10n.tr("If “Enhance prompt” was on, the detail view shows the rewritten prompt the model actually used, beneath your original."))
                    HelpRow(L10n.tr("Drop / Import"),
                            L10n.tr("Drop any Typhoonminigen PNG onto the canvas, or choose Import recipe from PNG in the prompt actions menu (⬇ in the classic layout), to restore its recipe — even for an image you deleted."))
                    HelpRow(L10n.tr("Select"),
                            L10n.tr("“Select” in the Gallery toolbar turns on multi-select — Shift-click a range, then delete or export them all at once. Multi-select also offers ×2 / ×4 upscale, which runs as queue tasks."))
                    HelpRow(L10n.tr("Search & filter"),
                            L10n.tr("Search the gallery by prompt, LoRA name or exact seed, and filter by model, adapter or quality — the count updates live, and Select and ‹ › navigation follow the filtered view. Each LoRA also shows how many renders used it."))
                    HelpRow(L10n.tr("Zoom"),
                            L10n.tr("Use the mouse wheel or pinch over a result to zoom in; two-finger scroll moves a zoomed image; double-click to reset."))
                    HelpRow(L10n.tr("Drag out"),
                            L10n.tr("Drag images from the canvas, gallery, or detail view — into Finder, a chat, an editor…"))
                    HelpRow("JPEG",
                            L10n.tr("Re-saving a PNG as JPEG strips the recipe — keep the PNG if you want Remix later."))
                    HelpRow(L10n.tr("Delete"),
                            L10n.tr("Removal is immediate and permanent — there is no Trash."))
                }

                HelpSection(title: L10n.tr("UPSCALE")) {
                    HelpRow("Real-ESRGAN",
                            L10n.tr("×2 or ×4 upscaling saves a new PNG next to the original — the original is untouched."))
                }

                HelpSection(title: L10n.tr("SYSTEM & PRIVACY")) {
                    HelpRow(L10n.tr("Local only"),
                            L10n.tr("Generation runs on this Mac — images and prompts never leave it."))
                    HelpRow(L10n.tr("Network"),
                            L10n.tr("Used only to download models (Hugging Face), the upscaler (GitHub) and — if enabled — an update check (api.github.com), at most once an hour."))
                    HelpRow(L10n.tr("Repair Library"),
                            L10n.tr("System → Repair Library re-syncs the gallery with the Images folder: recipe-bearing PNGs you moved in by hand are re-adopted with full metadata, dead records are pruned, and unreadable strays go to a Quarantine folder — files are never deleted."))
                    HelpRow(L10n.tr("Unload"),
                            L10n.tr("Frees the RAM the model holds; it stays on disk and reloads on the next render."))
                    HelpRow(L10n.tr("Clear caches"),
                            L10n.tr("Removes rebuildable thumbnails — full-size images stay."))
                    HelpRow(L10n.tr("Logs"),
                            L10n.tr("Kept in a local file (plus one rotated backup) you can clear from System."))
                    HelpRow(L10n.tr("Health chip"),
                            L10n.tr("After long marathons a red ⚠ chip can appear in the status bar when swap use or free disk reach risky levels — its tooltip shows the numbers and the fix (finish the current run, then restart the app). It disappears once both recover."))
                }

                HelpSection(title: L10n.tr("SHORTCUTS")) {
                    HelpKeyRow("⌘⏎", L10n.tr("Generate — or add to the queue while a run is busy."))
                    HelpKeyRow(L10n.tr("Esc"), L10n.tr("Stop — the current frame finishes and is kept; pending tasks stay queued (Run all resumes)."))
                }

                HelpSection(title: L10n.tr("ABOUT & SUPPORT")) {
                    HelpLinkRow(L10n.tr("Project"), "github.com/abgitdev/Typhoonminigen",
                                url: "https://github.com/abgitdev/Typhoonminigen")
                    HelpLinkRow(L10n.tr("Support"), "ko-fi.com/abgitdev",
                                url: "https://ko-fi.com/abgitdev")
                    HelpRow(L10n.tr("License"), L10n.tr("Free and open source under the MIT license. Made by abgitdev."))
                    if let url = Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "ThirdPartyNotices") {
                        Link(L10n.tr("Third-party licenses and notices"), destination: url)
                            .font(.fx(12)).foregroundStyle(Color.fxAccent)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fxPageBackground()
    }
}

private struct HelpSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.fx(11, weight: .semibold)).tracking(0.5).foregroundStyle(Color.fxText3)
                .padding(.bottom, 2)
            content
        }
        .padding(.top, 22)
    }
}

private struct HelpRow: View {
    let term: String
    let detail: String

    init(_ term: String, _ detail: String) {
        self.term = term
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(term)
                .font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxText)
                .frame(width: 130, alignment: .leading)
            Text(detail)
                .font(.fx(12)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                .frame(maxWidth: 620, alignment: .leading)
        }
    }
}

private struct HelpKeyRow: View {
    let keys: String
    let detail: String

    init(_ keys: String, _ detail: String) {
        self.keys = keys
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(keys)
                .font(.fxMono(12)).foregroundStyle(Color.fxText)
                .frame(width: 130, alignment: .leading)
            Text(detail)
                .font(.fx(12)).foregroundStyle(Color.fxText3)
                .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                .frame(maxWidth: 620, alignment: .leading)
        }
    }
}

/// Same left/right layout as HelpRow, but the right side is a link (accent colour,
/// underlined on hover) that opens `url` in the browser.
private struct HelpLinkRow: View {
    let term: String
    let linkText: String
    let url: String
    @Environment(\.openURL) private var openURL
    @State private var hover = false

    init(_ term: String, _ linkText: String, url: String) {
        self.term = term
        self.linkText = linkText
        self.url = url
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(term)
                .font(.fx(12, weight: .semibold)).foregroundStyle(Color.fxText)
                .frame(width: 130, alignment: .leading)
            Button {
                if let u = URL(string: url) { openURL(u) }
            } label: {
                Text(linkText)
                    .font(.fx(12)).foregroundStyle(Color.fxAccent)
                    .underline(hover)
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
        }
    }
}
