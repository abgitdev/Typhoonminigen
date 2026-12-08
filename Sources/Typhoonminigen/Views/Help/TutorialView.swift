import SwiftUI

// First-launch tutorial: a skippable multi-page tour shown as a sheet. The caller persists
// hasSeenTutorial; this view only calls onClose. Update opt-in is written only by "Start creating".

struct TutorialView: View {
    var onClose: () -> Void

    init(onClose: @escaping () -> Void = {}) {
        self.onClose = onClose
    }

    @State private var pageIndex = 0
    // Mirrors the stored choice when one exists, so replaying the tour can't silently
    // re-enable a setting the user disabled. On first run it starts unchecked — update checks
    // are genuinely opt-in, so "Start creating" must not enable them without an explicit tick.
    // "Start creating" is the only writer; "Skip tour" never touches it.
    @State private var autoUpdate = AppRuntime.defaults.object(forKey: UpdateService.enabledKey) == nil ? false : UpdateService.isEnabled

    private struct Row: Identifiable {
        let term: String
        let detail: String
        var id: String { term }
    }

    private struct Page {
        let icon: String
        let title: String
        let intro: String
        let rows: [Row]
    }

    private static var pages: [Page] { [
        Page(
            icon: "sparkles",
            title: L10n.tr("Welcome to Typhoonminigen"),
            intro: L10n.tr("Images are generated with FLUX.2 Klein entirely on this Mac — no cloud, no account, no subscription."),
            rows: [
                Row(term: L10n.tr("This tour"), detail: L10n.tr("A few short pages with the essentials — about a minute.")),
                Row(term: L10n.tr("Skippable"), detail: L10n.tr("Skip now and re-open it any time from the Help tab.")),
                Row(term: L10n.tr("Get started"), detail: L10n.tr("Download a model in the Models tab, then describe an image in Generate.")),
            ]),
        Page(
            icon: "square.stack.3d.up",
            title: L10n.tr("Pick your model"),
            intro: L10n.tr("Two sizes of the same model — both download in the Models tab."),
            rows: [
                Row(term: "Klein 4B", detail: L10n.tr("Light — about 8 GB on disk, runs fine on 16 GB Macs.")),
                Row(term: "Klein 9B", detail: L10n.tr("Best quality — about 26 GB on disk; the license is gated, so it needs a free Hugging Face token.")),
                Row(term: L10n.tr("Download"), detail: L10n.tr("Start it in the Models tab and watch the progress there.")),
                Row(term: L10n.tr("First render"), detail: L10n.tr("Also loads the model into memory — expect roughly an extra minute.")),
            ]),
        Page(
            icon: "wand.and.stars",
            title: L10n.tr("Generate"),
            intro: L10n.tr("Describe the image in plain language — any language works."),
            rows: [
                Row(term: L10n.tr("Prompt"), detail: L10n.tr("40–70 words is the sweet spot: subject, scene, light, mood.")),
                Row(term: L10n.tr("Presets & LOOKS"), detail: L10n.tr("Chips append proven phrases to your prompt; LOOKS bundle several at once.")),
                Row(term: L10n.tr("Aspect chips"), detail: L10n.tr("Seven ratios from 1:1 to 9:16 — all stay near Klein's ~1 MP sweet spot; upscale ×2/×4 afterwards.")),
                Row(term: L10n.tr("Seed"), detail: L10n.tr("The same seed with the same settings reproduces an image exactly.")),
                Row(term: L10n.tr("Batch"), detail: L10n.tr("Renders several variants — a fixed seed runs seed, seed+1, …; an empty seed gives each image a fresh random one.")),
                Row(term: L10n.tr("Tidy up"), detail: L10n.tr("Open settings from the compact prompt bar below the canvas with the model chip, Size & LoRA, Styles, Character sheet, Region, References and More. AI appears after a render.")),
                Row(term: L10n.tr("Hide the side panels"), detail: L10n.tr("Hide navigation from the title bar; open Stats for telemetry. System → Appearance offers themes and a classic layout for larger windows.")),
            ]),
        Page(
            icon: "books.vertical",
            title: L10n.tr("Library — ready-made scenes"),
            intro: L10n.tr("Don't feel like writing a prompt? Pick a ready scene and make it yours."),
            rows: [
                Row(term: L10n.tr("Studios"), detail: L10n.tr("Browse scenes by category — portrait, product, cinema, interiors, exteriors, food, cars and more.")),
                Row(term: L10n.tr("Preview & load"), detail: L10n.tr("Each card's preview is a real render of that recipe; tap it to load the scene into Generate — swap in your subject, or render unchanged to reproduce it.")),
                Row(term: L10n.tr("Add to queue"), detail: L10n.tr("The ⊕ on a card lines the scene up in the queue — stack several, then Run all.")),
                Row(term: L10n.tr("Make it yours"), detail: L10n.tr("Hide any card or section (Restore all undoes it), build your own cards — or press “Save as card” on Generate to turn the current form and render into one.")),
                Row(term: L10n.tr("Honest notes"), detail: L10n.tr("Each card says what Klein can't nail, and a panel lists what to avoid — legible text, logos, real 3D files.")),
            ]),
        Page(
            icon: "list.bullet.rectangle",
            title: L10n.tr("Queue a batch of tasks"),
            intro: L10n.tr("Line up many different prompts and let them render one after another."),
            rows: [
                Row(term: L10n.tr("Add to queue"), detail: L10n.tr("On Generate, set up a prompt and press “Add to queue” — repeat with different prompts to build a list.")),
                Row(term: L10n.tr("Run all"), detail: L10n.tr("Open the Queue tab and press Run all; images render in order and land in the Gallery.")),
                Row(term: L10n.tr("Duplicate"), detail: L10n.tr("Copy a task with new random seeds (different variants), the same seed, or sequential seeds.")),
                Row(term: L10n.tr("Reorder & stop"), detail: L10n.tr("Move tasks up or down, or remove them; Stop finishes the current image and keeps the rest queued.")),
            ]),
        Page(
            icon: "photo.on.rectangle.angled",
            title: L10n.tr("References & LoRA"),
            intro: L10n.tr("Guide the result with images, not just words."),
            rows: [
                Row(term: L10n.tr("References"), detail: L10n.tr("Drop up to 4 images — Klein keeps faces and composition while your prompt drives the scene.")),
                Row(term: L10n.tr("Edit image"), detail: L10n.tr("References guide a new rendering of the whole scene. For a local change, open Edit on the result or Edit image in Gallery.")),
                Row(term: L10n.tr("Describe with AI"), detail: L10n.tr("Turns a reference into editable prompt text.")),
                Row(term: "LoRA", detail: L10n.tr("Adapters add styles or characters — stack as many as you like, each with its own strength; trigger words append automatically.")),
            ]),
        Page(
            icon: "paintbrush.pointed",
            title: L10n.tr("Edit a photo (Beta)"),
            intro: L10n.tr("Change one part of a photo while keeping the rest."),
            rows: [
                Row(term: L10n.tr("Open Edit"), detail: L10n.tr("Choose Edit on a result, or open a photo in the editor.")),
                Row(term: L10n.tr("Select"), detail: L10n.tr("Use Brush or Area to select the change; Object proposes a selection from a click.")),
                Row(term: L10n.tr("Describe the change"), detail: L10n.tr("Choose Recolor, Replace, Add, Remove or Material / finish (Modify). Describe the change; Remove names the object automatically, and you can correct it.")),
                Row(term: L10n.tr("Recolor"), detail: L10n.tr("Select with Brush or Area and choose a color. FLUX.2 generates the recolor. Review the preview before saving.")),
                Row(term: L10n.tr("Better object selection"), detail: L10n.tr("An optional download improves object selection with a click.")),
            ]),
        Page(
            icon: "rectangle.3.group",
            title: L10n.tr("Region"),
            intro: L10n.tr("Place subjects in your scene with up to four regions."),
            rows: [
                Row(term: L10n.tr("Describe the scene"), detail: L10n.tr("Write the overall scene in the main prompt, then open Region.")),
                Row(term: L10n.tr("Draw regions"), detail: L10n.tr("Draw up to four rectangles where you want your subjects.")),
                Row(term: L10n.tr("Describe each subject"), detail: L10n.tr("Give each rectangle a short description of its object.")),
                Row(term: L10n.tr("Placement"), detail: L10n.tr("Generate and check the result. Regions guide placement; exact positions may vary.")),
            ]),
        Page(
            icon: "graduationcap",
            title: L10n.tr("Train your own LoRA"),
            intro: L10n.tr("Teach Klein your subject or style from your own photos — fully on this Mac."),
            rows: [
                Row(term: L10n.tr("Workshop"), detail: L10n.tr("Collect 10–50 photos, pick a single trigger word, and caption them — Auto-caption writes captions with the local vision model.")),
                Row(term: L10n.tr("Training"), detail: L10n.tr("Pick steps and resolution, then watch the live loss curve and checkpoints. Klein 4B trains on a 32 GB Mac; 9B needs 48 GB+.")),
                Row(term: L10n.tr("Publish"), detail: L10n.tr("Compare checkpoints side by side against a no-LoRA baseline and publish the best one straight into your LoRA library, trigger included.")),
                Row(term: L10n.tr("Queue"), detail: L10n.tr("Line up several trainings — they run one after another, and queued renders fire the moment training ends.")),
            ]),
        Page(
            icon: "photo.stack",
            title: L10n.tr("Your images remember everything"),
            intro: L10n.tr("Every image you make carries its own recipe."),
            rows: [
                Row(term: L10n.tr("PNG recipe"), detail: L10n.tr("Prompt, seed, size, model and LoRA are embedded in every PNG.")),
                Row(term: L10n.tr("Remix"), detail: L10n.tr("Any gallery image loads its full recipe back into the form.")),
                Row(term: L10n.tr("References"), detail: L10n.tr("Gallery Remix and Library cards keep private reference copies so recipes still work after the originals move.")),
                Row(term: L10n.tr("Restore a recipe"), detail: L10n.tr("Drop a Typhoonminigen PNG on the canvas, or choose Import recipe from PNG in the prompt actions menu — even for an image you deleted.")),
                Row(term: L10n.tr("Zoom & select"), detail: L10n.tr("Mouse wheel or pinch zooms the result and two-finger scroll moves it (double-click resets); in the Gallery, “Select” deletes or exports many images at once.")),
                Row(term: L10n.tr("Drag out"), detail: L10n.tr("Drag images straight to Finder, chats, or editors.")),
                Row(term: L10n.tr("Careful"), detail: L10n.tr("Re-saving as JPEG strips the recipe, and deleting here is permanent — no Trash.")),
            ]),
        Page(
            icon: "lock.shield",
            title: L10n.tr("Private by design"),
            intro: L10n.tr("Everything runs locally — prompts and images never leave this Mac."),
            rows: [
                Row(term: L10n.tr("No accounts"), detail: L10n.tr("No sign-in, no telemetry, no cloud rendering.")),
                Row(term: L10n.tr("Network"), detail: L10n.tr("Used only to download models and the upscaler.")),
                Row(term: L10n.tr("Your call"), detail: L10n.tr("The one optional network feature is below — it stays off unless you leave it checked.")),
            ]),
    ] }

    private var isLastPage: Bool { pageIndex == Self.pages.count - 1 }

    var body: some View {
        VStack(spacing: 0) {
            pageView(Self.pages[pageIndex])
                .id(pageIndex)
                .transition(.opacity)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            bottomBar
        }
        .padding(24)
        .frame(width: 680)
        .frame(minHeight: 540)
        .fxPageBackground()
        .animation(.easeInOut(duration: 0.22), value: pageIndex)
    }

    // MARK: Page content

    private func pageView(_ page: Page) -> some View {
        VStack(spacing: 14) {
            Image(systemName: page.icon)
                .font(.system(size: 44))
                .foregroundStyle(Color.fxAccent)
                .frame(height: 60)
                .padding(.top, 26)
            Text(page.title)
                .font(.fx(20, weight: .bold))
                .foregroundStyle(Color.fxText)
            Text(page.intro)
                .font(.fx(13))
                .foregroundStyle(Color.fxText2)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480)
            VStack(alignment: .leading, spacing: 11) {
                ForEach(page.rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(row.term)
                            .font(.fx(12.5, weight: .semibold))
                            .foregroundStyle(Color.fxAccent)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 130, alignment: .trailing)
                        Text(row.detail)
                            .font(.fx(12.5))
                            .foregroundStyle(Color.fxText2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: 540)
            .padding(.top, 12)
            if isLastPage {
                updateCheckbox
                    .frame(maxWidth: 540)
                    .padding(.top, 16)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var updateCheckbox: some View {
        Button { autoUpdate.toggle() } label: {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(autoUpdate ? Color.fxAccent : Color.fxInset)
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(autoUpdate ? Color.fxAccent : Color.fxBorderStrong, lineWidth: 1))
                    .overlay {
                        if autoUpdate {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color.fxOnAccent)
                        }
                    }
                    .frame(width: 16, height: 16)
                (Text(L10n.tr("Check for updates automatically ")).foregroundColor(.fxText2)
                 + Text(L10n.tr("— asks api.github.com on launch (at most once an hour), nothing else is sent")).foregroundColor(.fxText3))
                    .font(.fx(12.5))
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.tr("At most once an hour the app asks api.github.com for the newest release and shows a banner if there is one. No prompts, images, or identifiers are sent. Applied only when you press Start creating — Skip tour leaves update checks unchanged."))
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        ZStack {
            HStack(spacing: 10) {
                Button(L10n.tr("Skip tour")) { onClose() }
                    .buttonStyle(FxGhostButtonStyle(height: 30))
                    .keyboardShortcut(.cancelAction)
                    .help(L10n.tr("Close the tour without changing any settings — automatic update checks are left unchanged (Esc). Re-open the tour any time from the Help tab."))
                Spacer()
                Button(L10n.tr("Back")) { pageIndex = max(0, pageIndex - 1) }
                    .buttonStyle(FxSecondaryButtonStyle(height: 30))
                    .opacity(pageIndex == 0 ? 0 : 1)
                    .disabled(pageIndex == 0)
                    .help(L10n.tr("Previous page"))
                if isLastPage {
                    Button(L10n.tr("Start creating")) {
                        UpdateService.setEnabled(autoUpdate)
                        onClose()
                    }
                    .buttonStyle(FxPrimaryButtonStyle(height: 30))
                    .keyboardShortcut(.defaultAction)
                    .help(L10n.tr("Finish the tour — applies the update-check choice above, then closes (Return)"))
                } else {
                    Button(L10n.tr("Next")) { pageIndex = min(Self.pages.count - 1, pageIndex + 1) }
                        .buttonStyle(FxPrimaryButtonStyle(height: 30))
                        .keyboardShortcut(.defaultAction)
                        .help(L10n.tr("Next page (Return)"))
                }
            }
            pageDots
        }
        .padding(.top, 16)
    }

    private var pageDots: some View {
        HStack(spacing: 4) {
            ForEach(0..<Self.pages.count, id: \.self) { i in
                Button { pageIndex = i } label: {
                    Circle()
                        .fill(i == pageIndex ? Color.fxAccent : Color.fxText3)
                        .frame(width: 6, height: 6)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("Go to page \(i + 1) of \(Self.pages.count)"))
            }
        }
    }
}
