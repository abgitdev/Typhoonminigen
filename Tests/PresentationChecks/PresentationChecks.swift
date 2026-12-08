import AppKit
import SwiftUI
import Observation

// This executable links only the presentation sources listed in check_presentation.sh.
// It has no app delegate, AppPaths, model engine, stores, keychain or startup cleanup.
@MainActor enum Fixtures {
    static let suite = CommandLine.arguments.count > 4 ? CommandLine.arguments[4]
        : "org.typhoon.presentation-checks.\(UUID().uuidString)"
    static let defaults: UserDefaults = {
        if Bundle.main.bundleIdentifier == suite { return .standard }
        guard let store = UserDefaults(suiteName: suite) else {
            preconditionFailure("Could not open fixture preferences.")
        }
        return store
    }()
    static let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
}

extension AppAppearance {
    static let shared = AppAppearance(defaults: Fixtures.defaults)
}

extension Bundle {
    static let module = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[2]))!
}

// Chrome's optional diagnostics are deliberately in-memory/no-op here.
enum AppLog { static func info(_ value: String) {} }

// Codable boundary substitutes: the catalogue only needs stable enum values.
// No engine module or model loading is linked into these presentation checks.
struct Generation: Codable, Hashable, Sendable {}
enum ModelTier: String, Codable, Sendable { case klein4B, klein9B }
enum QualityPreset: String, Codable, Sendable { case low, medium, better, best, standard, compact }

private final class ChangeFlag: @unchecked Sendable { var changed = false }

@main struct PresentationChecks {
    @MainActor static func main() throws {
        // Two separate process launches verify the disk-backed preference boundary.
        if CommandLine.arguments.count > 3, CommandLine.arguments[3] == "write-preferences" {
            let prefs = AppAppearance(defaults: Fixtures.defaults)
            prefs.theme = .glass
            prefs.compactWorkspace = false
            precondition(Fixtures.defaults.synchronize())
            return
        }
        defer { Fixtures.defaults.removePersistentDomain(forName: Fixtures.suite) }
        if CommandLine.arguments.count > 3, CommandLine.arguments[3] == "read-preferences" {
            let prefs = AppAppearance(defaults: Fixtures.defaults)
            precondition(prefs.theme == .glass && !prefs.compactWorkspace)
            print("PASS: appearance preferences restored in a separate process")
            return
        }
        try FileManager.default.createDirectory(at: Fixtures.output, withIntermediateDirectories: true)
        if CommandLine.arguments.count > 3, ["popovers", "live-popovers"].contains(CommandLine.arguments[3]) {
            do {
                try PopoverPlacementChecks.run(interactive: CommandLine.arguments[3] == "live-popovers")
            } catch {
                print("FAIL: \(error)")
                exit(1)
            }
            return
        }
        let prefs = AppAppearance(defaults: Fixtures.defaults)
        precondition(prefs.theme == .amber && prefs.compactWorkspace)
        for theme in AppTheme.allCases {
            prefs.theme = theme
            precondition(AppAppearance(defaults: Fixtures.defaults).theme == theme)
        }
        prefs.compactWorkspace = false
        precondition(!AppAppearance(defaults: Fixtures.defaults).compactWorkspace)
        Fixtures.defaults.set("future-theme", forKey: AppAppearance.themeKey)
        precondition(AppAppearance(defaults: Fixtures.defaults).theme == .amber)
        let observed = ChangeFlag()
        withObservationTracking { _ = Color.fxBg } onChange: { observed.changed = true }
        AppAppearance.shared.theme = .porcelain
        precondition(observed.changed, "Theme token must invalidate existing views")
        precondition(WorkspaceLayout.compactSidebar(width: 860))
        precondition(!WorkspaceLayout.compactSidebar(width: 1400))
        precondition(WorkspaceLayout.compactGenerate(width: 798, preferred: false))
        precondition(!WorkspaceLayout.compactGenerate(width: 1100, preferred: false))
        precondition(WorkspaceLayout.compactGenerate(width: 1500, preferred: true))

        // Values must never be recursively substituted or become lookup keys.
        let payload = "{0} [trigger:2] 雨の街 Привет 100% %@"
        precondition(L10n.tr("Value: \(payload)") == "Value: " + payload)
        precondition(L10n.tr("Literal {0}, percent 100%") == "Literal {0}, percent 100%")
        precondition(L10n.render("{1} / {0}", arguments: ["first", "second"]) == "second / first")
        precondition(L10n.render("{7}", arguments: [payload]) == nil)
        precondition(L10n.render("missing argument", arguments: [payload]) == nil)
        precondition(L10n.tr("Number: \(1.25, specifier: "%.2f")").contains("1"))
        // The fixture bundle really translates; a malformed translation falls back.
        precondition(L10n.tr("Synthetic greeting \("sample")") == "Synthetic translated sample")
        precondition(L10n.tr("Synthetic broken \(payload)") == "Synthetic broken " + payload)
        try checkCatalogIsolation(payload: payload)
        print("PASS: persisted themes/layout, unknown preference fallback, live observation, safe localization lookup/interpolation")

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        checkQueueFeedback()
        try checkPanelSizing()
        try PopoverPlacementChecks.run(interactive: false)
        for theme in AppTheme.allCases {
            AppAppearance.shared.theme = theme
            for size in [CGSize(width: 860, height: 600), CGSize(width: 1440, height: 900)] {
                try snapshot(CheckWorkspace(system: false, size: size), name: "\(theme.rawValue)-generate-\(Int(size.width))", size: size)
                try snapshot(CheckWorkspace(system: true, size: size), name: "\(theme.rawValue)-system-\(Int(size.width))", size: size)
            }
        }
        precondition(!FxSurface.usesGlass(theme: .aurora, reduceTransparency: true))
        precondition(FxSurface.usesGlass(theme: .aurora, reduceTransparency: false))
        precondition(!FxSurface.usesGlass(theme: .porcelain, reduceTransparency: false))
        precondition(FxSurface.usesGlass(theme: .glass, reduceTransparency: false))
        precondition(!FxSurface.usesGlass(theme: .glass, reduceTransparency: true))
        print("PASS: rendered 20 theme fixtures at 860×600 and 1440×900; opaque accessibility fallback decision verified")
    }

    private static func checkQueueFeedback() {
        // The same feedback value survives all mutations; no preformatted count can linger.
        let feedback = GenerationFeedback.queued
        precondition(feedback.text(pendingCount: 2) == "Added to queue — 2 tasks waiting")
        precondition(feedback.text(pendingCount: 1) == "Added to queue — 1 task waiting")
        precondition(feedback.text(pendingCount: 0).isEmpty)
        precondition(feedback.text(pendingCount: 3) == "Added to queue — 3 tasks waiting")
        let render = GenerationFeedback.message("Rendering…")
        precondition(render.text(pendingCount: 0) == "Rendering…")
        precondition(render.text(pendingCount: 3) == "Rendering…")
        print("PASS: queue feedback follows 2→1→0 and duplication; unrelated render status stays intact")
    }

    @MainActor private static func checkPanelSizing() throws {
        let state = PanelFixtureState()
        AppAppearance.shared.theme = .amber
        let panel = PanelSizingFixture(state: state)
            .preferredColorScheme(.dark)
        let host = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        // Measure the REAL popover component through AppKit, including subsequent resizes.
        for (content, limit, expected) in [(120.0, 520.0, 185.0), (420, 520, 485),
                                           (900, 520, 520), (900, 260, 260), (65, 260, 130)] {
            state.height = content
            state.limit = limit
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            host.layoutSubtreeIfNeeded()
            let measured = host.fittingSize
            precondition(abs(measured.height - expected) < 2,
                         "Panel fitting failed: \(content)/\(limit) -> \(measured.height), expected \(expected)")
            precondition(abs(measured.width - 390) < 1)
        }
        state.height = 120
        state.limit = 520
        try snapshot(PanelSizingFixture(state: state), name: "panel-short", size: CGSize(width: 390, height: 185))
        state.height = 900
        try snapshot(PanelSizingFixture(state: state), name: "panel-scroll", size: CGSize(width: 390, height: 520))
        print("PASS: actual chip panel fits short content, caps long content, grows/shrinks and respects a small window")
    }

    private static func checkCatalogIsolation(payload: String) throws {
        let chip = PromptPresets.all.first { $0.id == "pose.contrapposto" }!
        precondition(chip.displayLabel == "Synthetic translated label")
        precondition(chip.label == "contrapposto")
        precondition(chip.phrase == "standing in a contrapposto pose, weight shifted onto one leg")
        precondition(PromptPresets.category(for: chip.id) == .pose)
        let custom = PromptPreset(id: "custom.fixture", label: chip.label, phrase: payload)
        precondition(custom.displayLabel == chip.label && custom.phrase == payload)

        let studio = PromptPresetLibrary.studios.first { $0.id == "cinema" }!
        precondition(studio.displayTitle == "Synthetic translated label" && studio.title == "Cinema & Action")
        let userStudio = LibraryStudio(id: "custom.studio", title: studio.title, badge: .green, icon: "film", priority: .top)
        precondition(userStudio.displayTitle == studio.title)

        let recipe = PromptPresetLibrary.recipes.first { $0.id == "rcp.cinema.typhoon-helm" }!
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(recipe)
        precondition(recipe.displayTitle == "Synthetic translated label" && recipe.title == "Helm in the Typhoon")
        _ = recipe.displayNote
        let after = try encoder.encode(recipe)
        precondition(before == after, "Display translation must not change exported recipes")
        let userRecipe = SceneRecipe(id: "custom.recipe", studio: studio.id, title: recipe.title,
                                     subjectExample: payload, chipIDs: [custom.id], note: recipe.title,
                                     badge: .green, featured: false)
        precondition(userRecipe.displayTitle == recipe.title && userRecipe.displayNote == recipe.title)
        precondition(userRecipe.subjectExample == payload && userRecipe.chipIDs == ["custom.fixture"])
        print("PASS: real catalogue display translation preserves prompts, IDs, custom names and exported recipe bytes")
    }

    @MainActor private static func snapshot<V: View>(_ view: V, name: String, size: CGSize) throws {
        let hosting = NSHostingView(rootView: view.preferredColorScheme(AppAppearance.shared.theme.colorScheme)
            .tint(Color.fxAccent))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.frame = CGRect(origin: .zero, size: size)
        window.orderBack(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        hosting.layoutSubtreeIfNeeded()
        guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { fatalError("No bitmap") }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("No PNG") }
        try data.write(to: Fixtures.output.appendingPathComponent(name + ".png"))
        window.orderOut(nil)
        window.contentView = nil
    }
}

@MainActor @Observable private final class PanelFixtureState {
    var height: CGFloat = 120
    var limit: CGFloat = 520
}

private struct PanelSizingFixture: View {
    let state: PanelFixtureState
    var body: some View {
        CompactSettingsPanel(title: "Panel fixture", icon: "slider.horizontal.3", width: 390,
                             maxHeight: state.limit, close: {}) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Synthetic settings").font(.fx(13, weight: .semibold))
                Text("The panel follows its content.").font(.fx(12))
                Spacer(minLength: 0)
                Text("End of content").font(.fxMono(11))
            }
            .padding(12).frame(height: state.height)
            .foregroundStyle(Color.fxText)
            .fxCard(padding: 0, shadow: false)
        }
    }
}

private struct CheckWorkspace: View {
    let system: Bool
    let size: CGSize
    @State private var section: AppSection = .generate
    @State private var sidebarVisible = true
    @State private var prompt = "A small observatory above the clouds, warm morning light."

    var body: some View {
        VStack(spacing: 0) {
            FxTitleBar(section: system ? L10n.tr("System") : L10n.tr("Generate"), sidebarVisible: $sidebarVisible,
                       compact: WorkspaceLayout.compactSidebar(width: size.width)) {
                FxModelChip(name: "Klein 4B", state: L10n.tr("on disk"))
            }
            HStack(spacing: 0) {
                FxSidebar(section: system ? .constant(.system) : $section, compact: WorkspaceLayout.compactSidebar(width: size.width), tail: { _ in nil })
                if system {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            SectionTitle(text: L10n.tr("System"))
                            AppearanceSettingsView(appearance: .shared)
                            Text(L10n.tr("Presentation fixture — synthetic data"))
                                .font(.fx(12)).foregroundStyle(Color.fxText2)
                        }.padding(18)
                    }
                } else {
                    VStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 14).fill(Color.fxCanvas)
                            VStack(spacing: 10) {
                                Image(systemName: "photo.on.rectangle.angled").font(.system(size: 42))
                                Text(L10n.tr("Your image will appear here")).font(.fx(13))
                            }.foregroundStyle(Color.fxText3)
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        GenerateComposer(prompt: $prompt, generateTitle: L10n.tr("Generate"), canGenerate: true,
                                         onGenerate: {}, onQueue: {}, onSaveCard: {}, onImport: {}, onOpenQueue: {}) {
                            ScrollView(.horizontal) {
                                HStack(spacing: 6) {
                                    ForEach(["Klein 4B", "Size & LoRA", "Styles", "References", "More", "Stats"], id: \.self) { label in
                                        Button(label) {}.buttonStyle(FxSecondaryButtonStyle(height: 28))
                                    }
                                }
                            }.scrollIndicators(.hidden)
                        } metadata: {
                            HStack {
                                Text("1024 × 1024 · 4 steps")
                                Spacer()
                                Text("≈ 13 words")
                            }.font(.fxMono(10.5)).foregroundStyle(Color.fxText3)
                        }
                    }.padding(12)
                }
            }
            FxStatusBar(version: "Preview") {
                FxStat(label: "CPU", value: "4%")
                FxStat(label: "RAM", value: "8 / 32 GB")
                FxStat(label: "MLX", value: "0 MB", accent: true)
            }
        }
        .fxPageBackground()
        .frame(width: size.width, height: size.height)
    }
}
