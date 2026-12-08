import AppKit
import SwiftUI
import Observation

@MainActor enum Fixtures {
    static let suite = "org.typhoon.card-editor-checks.\(UUID().uuidString)"
    static let defaults: UserDefaults = {
        if Bundle.main.bundleIdentifier == suite { return .standard }
        guard let store = UserDefaults(suiteName: suite) else {
            preconditionFailure("Could not open fixture preferences.")
        }
        return store
    }()
    static let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    static let scratch = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
}
extension AppAppearance { static let shared = AppAppearance(defaults: Fixtures.defaults) }
@MainActor enum AppRuntime { static let defaults = Fixtures.defaults }
enum L10n { static let locale = Locale(identifier: "en"); typealias Message = String; static func tr(_ value: String) -> String { value }; static func errorMessage(_ error: any Error) -> String { error.localizedDescription } }
enum AppVersion { static let build = "fixture" }
struct Generation: Hashable, Sendable, Codable {}
enum ModelTier: String, Codable, Sendable { case klein4B, klein9B }
enum QualityPreset: String, Codable, Sendable {
    case standard
    var label: String { "Standard" }
}
extension PromptPreset { var displayLabel: String { label } }
extension LibraryStudio { var displayTitle: String { title } }
enum PromptPresetLibrary {
    static let studios = [LibraryStudio(id: "fixture-section", title: "Synthetic section", badge: .green, icon: "square", priority: .top)]
    static let newBundles: [PresetBundle] = []
    static let newConflictPairs: [(String, String)] = []
    static func newChips(for category: PromptPresetCategory) -> [PromptPreset] { [] }
    static func rebuildChips(for category: PromptPresetCategory) -> [PromptPreset] { [] }
}
enum PresetCatalog {
    static func presets(for category: PromptPresetCategory) -> [PromptPreset] {
        category == .lighting ? [.init(id: "fixture.soft-light", label: "Synthetic soft light", phrase: "soft studio lighting")] : []
    }
    static func suffix(for ids: Set<String>, ignoringHidden: Bool) -> String {
        ids.contains("fixture.soft-light") ? "soft studio lighting" : ""
    }
}
@MainActor enum AppPaths {
    static func customRecipePreview(for id: String) -> URL {
        precondition(id.hasPrefix("fixture-"))
        return Fixtures.scratch.appendingPathComponent(id + ".jpg")
    }
}
@MainActor @Observable final class CustomStudioStore {
    static let shared = CustomStudioStore()
    var items: [LibraryStudio] = []
    var lastError: String?
    var lastErrorMessage: L10n.Message? { lastError }
    func add(title: String) -> String? { preconditionFailure("No store mutations expected") }
    func remove(_ id: String) -> Bool { preconditionFailure("No store mutations expected") }
}
@MainActor final class CustomPresetStore {
    static let shared = CustomPresetStore()
    func chips(for category: PromptPresetCategory) -> [PromptPreset] { PresetCatalog.presets(for: category) }
}
@MainActor @Observable final class CustomRecipeStore {
    static let shared = CustomRecipeStore()
    var items: [SceneRecipe] = []
    var lastError: String?
    var lastErrorMessage: L10n.Message? { lastError }
    func save(_ recipe: SceneRecipe, previewFrom: URL?, removePreview: Bool) -> Task<Bool, Never> {
        preconditionFailure("No store mutations expected")
    }
    func recipes(in studio: String) -> [SceneRecipe] { [] }
    static func previewData(from url: URL) async throws -> Data { throw CocoaError(.fileReadNoSuchFile) }
    static func latestGalleryImageURL() -> URL? { nil }
    static func removePreview(for id: String) throws { preconditionFailure("No preview removal expected") }
}

@main enum CardEditorUIChecks {
    @MainActor static func main() throws {
        defer { Fixtures.defaults.removePersistentDomain(forName: Fixtures.suite) }
        NSApplication.shared.setActivationPolicy(.accessory)
        let cases: [(String, CharacterSheetLayout?, Int, Int)] = [
            ("off", nil, 1, 1), ("identity", .identityThree, 3, 2),
            ("front-side", .frontSideTwo, 1, 1), ("identity-four", .identityFour, 2, 1),
            ("studies", .studiesTen, 5, 3), ("custom-aspect", .turnaroundFive, 6, 5)
        ]
        for theme in [AppTheme.amber, .porcelain] {
            AppAppearance.shared.theme = theme
            for (name, layout, w, h) in cases {
                let recipe = SceneRecipe(id: "fixture-\(name)", studio: "fixture-section", title: "Synthetic character card",
                    subjectExample: "One fictional adult scientist with short dark hair, brown eyes, an orange utility jacket, navy trousers and gray boots.",
                    chipIDs: ["fixture.soft-light"], note: "Synthetic card — isolated UI fixture", badge: .green, featured: false,
                    tier: .klein4B, steps: 4, quality: .standard, aspectW: w, aspectH: h, seed: 314,
                    characterSheet: layout.map { CharacterSheetSettings(layout: $0) })
                CustomRecipeStore.shared.items = [recipe]
                let view = CardEditorView(draft: recipe,
                    onSave: { _ in preconditionFailure("Rendering must not save") },
                    onCancel: { preconditionFailure("Rendering must not cancel") })
                try snapshot(view, name: "\(theme.rawValue)-\(name)")
            }
        }
        print("PASS CardEditor: actual view, \(cases.count * 6) dark/light captures; fixed header/footer while scrolling; isolated paths and stores")
    }

    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor static func snapshot<V: View>(_ view: V, name: String) throws {
        let size = CGSize(width: 560, height: FxSheetSize.height(660))
        let host = NSHostingView(rootView: view.preferredColorScheme(AppAppearance.shared.theme.colorScheme))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: AppAppearance.shared.theme.colorScheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        guard let scroll = descendants(host).compactMap({ $0 as? NSScrollView })
            .filter({ ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 50 })
            .max(by: { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) }),
              let document = scroll.documentView else { fatalError("Expected scrollable editor body") }
        let maximumY = max(0, document.bounds.height - scroll.contentView.bounds.height)
        var firstChrome: Data?
        var firstPixels: Data?
        for (phase, offset) in [("top", CGFloat.zero), ("middle", maximumY / 2), ("bottom", maximumY)] {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("No bitmap") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let raw = bitmap.bitmapData, let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("No pixels") }
            let bytes = Data(bytes: raw, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
            let bandSize = bitmap.bytesPerRow * max(1, bitmap.pixelsHigh / 24)
            let chrome = Data(bytes.prefix(bandSize)) + Data(bytes.suffix(bandSize))
            if let firstChrome { precondition(chrome == firstChrome, "Header/footer moved or changed while scrolling") }
            else { firstChrome = chrome; firstPixels = bytes }
            if phase == "bottom" { precondition(bytes != firstPixels, "Body did not scroll") }
            try png.write(to: Fixtures.output.appendingPathComponent("\(name)-\(phase).png"))
        }
    }
}
