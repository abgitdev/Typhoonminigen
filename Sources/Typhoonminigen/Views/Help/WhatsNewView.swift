import SwiftUI

// "What's new": a one-time sheet after an update. The caller decides when to show it and
// persists lastSeenWhatsNewVersion; this view only renders releases and calls onClose.

struct WhatsNewView: View {
    /// Releases strictly newer than this version are shown; when none qualify
    /// (re-opened from Help right after dismissing), the latest release shows.
    var since: String = "0"
    var onClose: () -> Void = {}

    private struct Highlight: Identifiable {
        let icon: String
        let term: String
        let detail: String
        var id: String { term }
    }

    private struct Release {
        let version: String
        let highlights: [Highlight]
    }

    private static var v2_9: Release { Release(version: "2.9", highlights: [
        Highlight(icon: "globe", term: L10n.tr("12 interface languages"),
                  detail: L10n.tr("Use the app in your preferred language.")),
        Highlight(icon: "paintpalette", term: L10n.tr("New appearance themes"),
                  detail: L10n.tr("Choose a new look for your workspace.")),
        Highlight(icon: "books.vertical.fill", term: L10n.tr("Library"),
                  detail: L10n.tr("Explore hundreds of new recipes across more categories.")),
        Highlight(icon: "rectangle.3.group", term: L10n.tr("Region"),
                  detail: L10n.tr("Arrange up to four subjects in your scene.")),
        Highlight(icon: "paintbrush.pointed", term: L10n.tr("Edit image") + " · " + L10n.tr("Beta"),
                  detail: L10n.tr("Select an area with Brush, Area or Object · click. Then choose Recolor, Material / finish, Replace object, Add object or Remove object. Review the preview before saving.")),
        Highlight(icon: "person.crop.rectangle.stack", term: L10n.tr("Character sheet"),
                  detail: L10n.tr("Create multiple views of the same character in one image.")),
        Highlight(icon: "arrow.up.left.and.arrow.down.right", term: L10n.tr("Custom canvas size"),
                  detail: L10n.tr("Type the width and height to set your own image size.")),
        Highlight(icon: "externaldrive", term: L10n.tr("Models"),
                  detail: L10n.tr("Use compatible models directly from folders you already have.")),
        Highlight(icon: "wrench.and.screwdriver", term: L10n.tr("Fixes & stability"),
                  detail: L10n.tr("Many bug fixes and reliability improvements throughout the app.")),
    ]) }

    private static var v2: Release { Release(version: "2.0", highlights: [
        Highlight(icon: "graduationcap.fill", term: L10n.tr("LoRA Training Studio"),
                  detail: L10n.tr("Train your own LoRA fully on this Mac: build a workshop from your photos (auto-captioned by the local vision model), watch the live loss curve, compare checkpoints against a no-LoRA baseline, and publish the best one straight into your library. Trainings queue and run one after another; a finished run can extend for more steps. Klein 4B trains on a 32 GB Mac — the app is honest when a run wouldn't fit.")),
        Highlight(icon: "books.vertical.fill", term: L10n.tr("A rebuilt, editable Library"),
                  detail: L10n.tr("247 hand-tuned scenes across 19 studios — every card's preview is a real render of that exact recipe, and cards restore their pinned settings (many down to the seed, reproducing the preview). The Library is now yours to shape: hide any built-in card or section (Restore all brings them back), build your own cards in an editor with your own sections, or \u{201C}Save as card\u{201D} straight from Generate — prompt, chips, settings and the on-screen render as the cover.")),
        Highlight(icon: "text.bubble", term: L10n.tr("Captions that work for you"),
                  detail: L10n.tr("Auto-caption jobs queue up with trainings and run unattended — every caption is saved the moment it's ready, so a cancel or quit keeps what's done. Tune the vision model's instruction per workshop with concept-type presets, and fix a whole dataset at once with find & replace (a live \u{201C}affects N of M\u{201D} preview) or append/prepend.")),
        Highlight(icon: "arrow.triangle.branch", term: L10n.tr("Training workflow tools"),
                  detail: L10n.tr("Clone any training as a draft for A/B experiments, save reusable validation prompt sets with per-prompt seeds, keep only the last N checkpoint weights (previews always stay), double a small dataset with mirror augmentation, and publish with an auto-generated model card you can export.")),
        Highlight(icon: "wand.and.rays", term: L10n.tr("LoRA toolbox"),
                  detail: L10n.tr("Bake your sweet-spot strength into a copy so 1.0 means exactly that, merge adapters into one file, give every adapter an identity card (description, default strength, provenance), and import straight from a Hugging Face URL \u{2014} compatibility is checked before the big download. A [trigger] placeholder drops the trigger word exactly where you want it in any prompt.")),
        Highlight(icon: "slider.horizontal.3", term: L10n.tr("Full render control"),
                  detail: L10n.tr("A real 1\u{2013}50 Steps slider, per-tier Quality (quantization) presets, seven aspect-ratio presets, up to 4 reference images, and unlimited LoRA stacking with per-adapter strength, saved defaults and a one-click strength sweep.")),
        Highlight(icon: "arrow.down.circle", term: L10n.tr("Fast, resumable downloads"),
                  detail: L10n.tr("Big files stream as six parallel chunks and survive cancel, quit or a crash — every segment resumes from its exact offset. Queue several downloads, and keep using the rest of the Models tab while one runs.")),
        Highlight(icon: "sparkles", term: L10n.tr("AI insights"),
                  detail: L10n.tr("After a render, ask the local vision model anything about the image, or score how closely it matches your reference (scene + style, 0\u{2013}10). With Enhance prompt on, the gallery shows the exact rewritten prompt the model actually saw.")),
        Highlight(icon: "magnifyingglass", term: L10n.tr("Gallery search & filters"),
                  detail: L10n.tr("Search by prompt, LoRA name or seed; filter by model, adapter or quality. Every LoRA counts its renders and jumps to them pre-filtered, and multi-select upscales run through the queue.")),
        Highlight(icon: "arrow.left.arrow.right", term: L10n.tr("Reference \u{2194} result flip"),
                  detail: L10n.tr("Click the reference thumbnail on a render — on the canvas or in the gallery — to flip between your reference and the result in place: the honest way to check identity.")),
        Highlight(icon: "waveform.path.ecg", term: L10n.tr("Live telemetry everywhere"),
                  detail: L10n.tr("The canvas and queue say what's happening before step 1 and show s/step during the render; every image records its speed and true peak memory. A red status-bar chip warns when swap or free disk run dangerously low.")),
        Highlight(icon: "wrench.and.screwdriver", term: L10n.tr("Repair & clean removal"),
                  detail: L10n.tr("System \u{2192} Repair Library re-adopts recipe-bearing PNGs and prunes dead records without ever deleting an image file. \u{201C}Remove all data\u{201D} now also clears your settings, the Keychain token and the app's private caches — and reports anything it couldn't delete.")),
    ]) }

    // Newest first, starting at the 1.0 public release. Add one entry per release describing
    // only what is new to the user.
    private static var releases: [Release] { [v2_9, v2] + [
        Release(version: "1.0", highlights: [
            Highlight(icon: "bolt.fill", term: L10n.tr("Local image generation"),
                      detail: L10n.tr("Typhoonminigen runs the FLUX.2 Klein model entirely on your Mac \u{2014} no cloud, no account, nothing leaves the machine. Write a prompt in any language and create images fully offline.")),
            Highlight(icon: "cpu", term: L10n.tr("Two model sizes"),
                      detail: L10n.tr("Klein 4B is light and fast; Klein 9B is the quality tier. The app suggests the right one for your Mac's memory, and you can switch any time.")),
            Highlight(icon: "books.vertical", term: L10n.tr("A Library of ready-made scenes"),
                      detail: L10n.tr("Pick a studio \u{2014} Cinema, Portrait, Product, Interiors, Food, Auto, Nature, Anime and more \u{2014} tap a scene, drop in your own subject and generate. Each card is honest about what the model can and can't do.")),
            Highlight(icon: "photo.on.rectangle.angled", term: L10n.tr("References, LoRA & a recipe in every image"),
                      detail: L10n.tr("Guide a render with up to three reference images, load your own LoRA adapters, and queue a whole batch. Every saved PNG carries its full recipe \u{2014} drop one back in to remix it.")),
            Highlight(icon: "lock.shield", term: L10n.tr("Private by design"),
                      detail: L10n.tr("Your prompts, images and settings stay on your Mac and are erasable at any time. The only time the app goes online is to download the model weights once.")),
        ]),
    ] }

    private var shownReleases: [Release] {
        // Drift guard: a version bump without a matching release entry would show stale notes
        // under the new version header. Fires in Debug builds only.
        assert(Self.releases.first?.version == AppVersion.current,
               "WhatsNewView.releases is missing an entry for \(AppVersion.current)")
        let newer = Self.releases.filter { UpdateService.isNewer(remote: $0.version, local: since) }
        if newer.isEmpty, let latest = Self.releases.first { return [latest] }
        return newer
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "wand.and.sparkles")
                .font(.system(size: 40))
                .foregroundStyle(Color.fxAccent)
                .frame(height: 54)
                .padding(.top, 20)
            Text(L10n.tr("What's new"))
                .font(.fx(20, weight: .bold))
                .foregroundStyle(Color.fxText)
                .padding(.top, 10)
            Text(L10n.tr("Typhoonminigen \(AppVersion.current)"))
                .font(.fxMono(11.5))
                .foregroundStyle(Color.fxText3)
                .padding(.top, 4)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(shownReleases, id: \.version) { release in
                        VStack(alignment: .leading, spacing: 11) {
                            Text(L10n.tr("VERSION \(release.version)"))
                                .font(.fx(11, weight: .semibold))
                                .tracking(0.5)
                                .foregroundStyle(Color.fxText3)
                            ForEach(release.highlights) { item in
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Image(systemName: item.icon)
                                        .font(.system(size: 13))
                                        .foregroundStyle(Color.fxAccent)
                                        .frame(width: 22)
                                    Text(item.term)
                                        .font(.fx(12.5, weight: .semibold))
                                        .foregroundStyle(Color.fxText)
                                        .frame(width: 150, alignment: .leading)
                                    Text(item.detail)
                                        .font(.fx(12.5))
                                        .foregroundStyle(Color.fxText2)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }

            Button(L10n.tr("Got it")) { onClose() }
                .buttonStyle(FxPrimaryButtonStyle(height: 30))
                .keyboardShortcut(.defaultAction)
                .help(L10n.tr("Close — this window won't show again until the next update (Return)"))
                .padding(.top, 8)
        }
        .padding(24)
        .frame(width: 680)
        .frame(minHeight: 440)
        .fxPageBackground()
        .onExitCommand { onClose() }
    }
}
