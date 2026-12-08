import Foundation
import SwiftUI
import AppKit
import FluxTextEncoders

// Every state file belongs to the explicit fixture root. No app startup, GPU,
// real account, real model folder or UserDefaults.standard is exercised.
enum AppPaths {
    static var appSupport: URL { URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath() }
    static var models: URL { appSupport.appendingPathComponent("managed") }
}
extension Bundle { static var module: Bundle { .main } }
extension ExternalModelStore {
    static let shared = ExternalModelStore(modelsRoot: AppPaths.models,
        index: AppPaths.appSupport.appendingPathComponent("sources.json"), forbiddenRoots: [],
        resolveBookmark: { _ in throw ExternalModelError.unavailable })
}
enum DescribeService {
    static var variant: VisionModelCatalog.Option { VisionModelCatalog.option(for: .qwenVLM35)! }
    static func setPreferred(_ component: ImportableComponent) {}
}
@MainActor @Observable final class ModelsViewModel {
    let setup = ModelSetupController()
    var hfToken = ""
    var tokenSaved = false
    var lastAction: ActionMessage?
    func persistToken() {}
}
extension AppAppearance { static let shared = AppAppearance(defaults: ModelProfileChecks.defaults) }

@main struct ModelProfileChecks {
    static let suite = "org.typhoon.model-profile-checks.\(UUID().uuidString)"
    @MainActor static let defaults: UserDefaults = {
        if Bundle.main.bundleIdentifier == suite { return .standard }
        guard let store = UserDefaults(suiteName: suite) else {
            preconditionFailure("Could not open fixture preferences.")
        }
        return store
    }()
    static func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw NSError(domain: "ModelProfileChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    static func record(_ component: ImportableComponent, id: String,
                       kind: ModelSourceProvenance.Kind? = nil, preferred: Bool = true) -> ExternalModelStore.Record {
        var result = ExternalModelStore.Record(component: component, source: AppPaths.appSupport.appendingPathComponent(id),
            bookmark: nil, volumeID: nil, volumeRelativePath: nil,
            manifest: [.init(name: "fixture.safetensors", size: 1, digest: id)], protectedPaths: [])
        result.artifactID = id; result.preferred = preferred
        if let kind {
            result.provenance = ModelSourceProvenance(repo: "fixture/" + id, revision: "fixture-revision",
                label: kind == .standard ? "Standard encoder" : "ponpoke uncensored encoder", kind: kind,
                conversion: nil, verifiedAt: Date(timeIntervalSince1970: 0))
        }
        return result
    }

    @MainActor static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error.localizedDescription)"); exit(1) }
    }

    @MainActor static func run() async throws {
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = AppPaths.appSupport
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let transformer = record(.transformer4BBF16, id: "image-4b")
        let vae = record(.vae, id: "vae")
        let standard = record(.qwen4B4bit, id: "standard-4b", kind: .standard)
        let alternate = record(.qwen4B4bit, id: "alternate-4b", kind: .uncensored, preferred: false)
        let eight = record(.qwen4B, id: "eight-4b", kind: .standard)
        let deceptive = record(.qwen4B4bit, id: "ponpoke-uncensored-by-folder-name", preferred: false)
        let otherFamily = record(.qwen8B4bit, id: "alternate-9b", kind: .uncensored)
        let available = ModelGenerationProfile.builtIns(tier: .klein4B, quality: .better, transformer: transformer,
            vae: vae, encoders: [standard, alternate, eight, deceptive, otherFamily])
        try require(available.count == 3, "unknown/family-mismatched source became a named profile")
        try require(available.allSatisfy { $0.bundle.transformer.id == transformer.id && $0.bundle.vae.id == vae.id },
                    "encoder profile substituted image model or VAE")
        try require(available.first { $0.bundle.encoder.id == alternate.id }?.quality == .better,
                    "alternate encoder changed transformer precision")
        try require(available.first { $0.bundle.encoder.id == eight.id }?.quality == .best,
                    "eight-bit encoder did not select its actual precision")
        let nine = ModelGenerationProfile.builtIns(tier: .klein9B, quality: .standard,
            transformer: record(.transformer9B, id: "image-9b"), vae: vae, encoders: [alternate, otherFamily])
        try require(nine.count == 1 && nine[0].bundle.encoder.id == otherFamily.id && nine[0].quality == .standard,
                    "9B profile selected the wrong encoder family")

        let journalURL = root.appendingPathComponent("settings.json")
        let journal = ModelSetupStateStore(url: journalURL)
        try Data("{\"version\":1,\"qualities\":{\"klein4B\":\"better\"},\"jobs\":[]}".utf8).write(to: journalURL)
        try require(try journal.read().profiles == nil, "old state failed optional profile migration")
        let setup = ModelSetupController(sources: .shared, preferences: journal)
        setup.loaded = true; setup.qualities = ["klein4B": "better"]
        setup.artifacts = [transformer, vae, standard, alternate, eight, deceptive, otherFamily].map {
            ModelArtifactStatus(record: $0, available: true, problem: nil)
        }
        setup.saveProfile(named: "  My 4B setup  ")
        try require(setup.profiles.count == 1 && setup.profiles[0].name == "My 4B setup", "named profile not saved")
        let saved = setup.profiles[0]
        try require(setup.selectedProfileID == saved.id, "current saved setup not recognized")
        try require(try ModelSetupStateStore(url: journalURL).read().profiles?.first == saved,
                    "profile exact artifact references lost on restart")
        setup.saveProfile(named: "my 4b setup")
        try require(setup.profiles.count == 1 && setup.isError, "duplicate profile silently overwrote saved choice")

        var enrichedStandard = standard
        enrichedStandard.details = ModelArtifactDetails(architecture: "Qwen3", format: "safetensors",
            storedPrecision: "MLX affine 4-bit", tensorCount: 398, tensorSchemaVerified: true)
        enrichedStandard.origin = "fixture/standard-4b"
        let enriched = ModelBundleSelection(transformer: ModelArtifactReference(transformer),
            encoder: ModelArtifactReference(enrichedStandard), vae: ModelArtifactReference(vae))
        try require(saved.matches(tier: .klein4B, quality: .better, bundle: enriched),
                    "source description enrichment changed saved identity")
        let alternateBundle = ModelBundleSelection(transformer: ModelArtifactReference(transformer),
            encoder: ModelArtifactReference(alternate), vae: ModelArtifactReference(vae))
        try require(!saved.matches(tier: .klein4B, quality: .better, bundle: alternateBundle),
                    "different encoder mislabeled as saved setup")
        try require(!saved.matches(tier: .klein4B, quality: .best, bundle: enriched),
                    "different runtime precision mislabeled as saved setup")

        // An unavailable saved profile must fail without changing any persisted
        // choice or precision. These records intentionally have no model payload.
        let encodedRecords = try JSONEncoder().encode([transformer, vae, standard, alternate, eight, deceptive, otherFamily])
        let object = try JSONSerialization.jsonObject(with: encodedRecords)
        let index = root.appendingPathComponent("sources.json")
        try JSONSerialization.data(withJSONObject: ["version": 2, "records": object]).write(to: index)
        let before = try Data(contentsOf: index)
        setup.selectProfile(saved.id)
        try require(setup.isError && setup.quality == .better && (try Data(contentsOf: index)) == before,
                    "failed profile selection changed state")
        setup.removeProfile(saved.id)
        try require(setup.profiles.isEmpty && (try journal.read().profiles?.isEmpty) == true,
                    "profile removal was not persisted")
        try require(try Data(contentsOf: index) == before, "removing profile changed artifact connections")
        print("PASS: named 4B/9B profiles, verified provenance only, exact encoder/transformer/VAE, precision, old state migration, save/restart, duplicate protection, metadata enrichment, unavailable atomic selection, profile-only removal")
        try await selectedProfilesWithTensorFixtures()
        if CommandLine.arguments.count > 2 { try await renderProfiles(to: URL(fileURLWithPath: CommandLine.arguments[2])) }
    }

    @MainActor static func settle(_ setup: ModelSetupController) async throws {
        for _ in 0..<500 {
            if setup.loaded && !setup.checking { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(false, "profile controller refresh did not finish")
    }

    @MainActor static func selectedProfilesWithTensorFixtures() async throws {
        for tier in ModelTier.allCases {
            let root = AppPaths.appSupport.appendingPathComponent("actual-" + tier.rawValue)
            let store = ExternalModelStore(modelsRoot: root.appendingPathComponent("managed"),
                index: root.appendingPathComponent("registry.json"), forbiddenRoots: [],
                resolveBookmark: { _ in throw ExternalModelError.unavailable })
            let journal = ModelSetupStateStore(url: root.appendingPathComponent("preferences.json"))
            let initialQuality: QualityPreset = tier == .klein4B ? .better : .standard
            let components = ModelSetupCatalog.generation(tier, initialQuality)
            var initial: [ExternalModelStore.Record] = []
            for (index, component) in components.enumerated() {
                let source = root.appendingPathComponent("component-\(index)")
                try ModelTensorFixtures.write(at: source, component: component)
                initial.append(try store.registerArtifact(component, source: source))
            }
            let otherURL = root.appendingPathComponent("alternative-encoder")
            try ModelTensorFixtures.write(at: otherURL, component: components[1])
            let other = try store.registerArtifact(components[1], source: otherURL)
            let eightComponent: ImportableComponent = tier == .klein4B ? .qwen4B : .qwen8B
            let eightURL = root.appendingPathComponent("eight-bit-encoder")
            try ModelTensorFixtures.write(at: eightURL, component: eightComponent)
            let eight = try store.registerArtifact(eightComponent, source: eightURL)
            try journal.update { $0.qualities = [tier.rawValue: initialQuality.rawValue] }
            let setup = ModelSetupController(sources: store, preferences: journal)
            setup.tier = tier; setup.refresh(); try await settle(setup)
            try require(setup.ready, "tensor fixture bundle not ready")
            let queued = try ModelsLibrary.selection(tier: tier, quality: initialQuality, store: store)
            setup.saveProfile(named: "Standard fixture setup")
            let standardProfile = setup.profiles[0]
            setup.selectSource(other.id); try await settle(setup)
            setup.saveProfile(named: "Alternate fixture setup")
            let alternateProfile = setup.profiles[1]
            setup.selectSource(eight.id); try await settle(setup)
            try require(setup.quality == .best, "8-bit source not reflected in precision")
            setup.saveProfile(named: "Eight-bit fixture setup")
            let eightProfile = setup.profiles[2]
            setup.selectProfile(standardProfile.id); try await settle(setup)
            try require(setup.ready && setup.quality == initialQuality && setup.currentBundle?.encoder.id == initial[1].id,
                        "saved standard profile failed to restore exact 4-bit encoder")
            setup.selectProfile(alternateProfile.id); try await settle(setup)
            try require(setup.ready && setup.currentBundle?.encoder.id == other.id
                        && setup.currentBundle?.transformer.id == initial[0].id && setup.currentBundle?.vae.id == initial[2].id,
                        "saved alternate profile changed shared transformer/VAE")
            let resolvedQueued = try ModelsLibrary.resolve(queued, store: store)
            try require(resolvedQueued.textEncoder.path == initial[1].source.path, "profile switch changed queued encoder identity")
            let restarted = ModelSetupController(sources: store, preferences: journal)
            restarted.tier = tier; restarted.refresh(); try await settle(restarted)
            try require(restarted.profiles.count == 3 && restarted.selectedProfileID == alternateProfile.id
                        && restarted.quality == initialQuality && restarted.ready, "restart lost selected profile")

            // Fail on the second member after the transformer passes validation.
            // The previous preferred encoder must remain untouched.
            restarted.selectProfile(standardProfile.id); try await settle(restarted)
            let offline = otherURL.appendingPathExtension("offline")
            try FileManager.default.moveItem(at: otherURL, to: offline)
            restarted.selectProfile(alternateProfile.id)
            try require(restarted.isError && (try store.preferredArtifact(components[1])?.id) == initial[1].id
                        && restarted.quality == initialQuality, "partial profile selection changed preferred encoder")
            try FileManager.default.moveItem(at: offline, to: otherURL)

            // Journal failure occurs before preferred sources are changed. Use a
            // directory in place of the fixture state file to force a real I/O error.
            let journalURL = root.appendingPathComponent("preferences.json")
            let journalBackup = root.appendingPathComponent("preferences-backup.json")
            let registryURL = root.appendingPathComponent("registry.json")
            let registryBeforeFailure = try Data(contentsOf: registryURL)
            try FileManager.default.moveItem(at: journalURL, to: journalBackup)
            try FileManager.default.createDirectory(at: journalURL, withIntermediateDirectories: false)
            restarted.selectProfile(eightProfile.id)
            try require(restarted.isError && restarted.message != nil && !restarted.checking
                        && restarted.quality == initialQuality && restarted.currentBundle?.encoder.id == initial[1].id,
                        "profile journal failure was hidden or changed the visible bundle")
            try require(try Data(contentsOf: registryURL) == registryBeforeFailure,
                        "profile journal failure changed preferred artifact connections")
            try FileManager.default.removeItem(at: journalURL)
            try FileManager.default.moveItem(at: journalBackup, to: journalURL)
            try require(try journal.read().qualities[tier.rawValue] == initialQuality.rawValue,
                        "profile journal failure lost the previous precision on disk")

            // A later registry validation error rolls back the already-saved
            // new precision before surfacing the selection failure.
            let eightOffline = eightURL.appendingPathExtension("offline")
            try FileManager.default.moveItem(at: eightURL, to: eightOffline)
            restarted.selectProfile(eightProfile.id)
            try require(restarted.isError && restarted.quality == initialQuality
                        && (try journal.read().qualities[tier.rawValue]) == initialQuality.rawValue
                        && (try store.preferredArtifact(components[1])?.id) == initial[1].id,
                        "failed profile source selection left the new precision persisted")
            try FileManager.default.moveItem(at: eightOffline, to: eightURL)
        }
        print("PASS: actual 4B/9B controller profile selection, strict sparse tensors, alternate encoder only, precision restore, queued identity, restart, source failure atomicity, journal failure preserves bundle and persisted precision rollback")
    }

    @MainActor static func renderProfiles(to output: URL) async throws {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let setup = ModelSetupController(sources: .shared, preferences: ModelSetupStateStore(url: AppPaths.appSupport.appendingPathComponent("render-only.json")))
        setup.loaded = true; setup.qualities = ["klein4B": "better"]
        var transformer = record(.transformer4BBF16, id: "Klein-4B-image-model")
        var vae = record(.vae, id: "Shared-VAE")
        var standard = record(.qwen4B4bit, id: "Qwen3-4B-MLX-4bit", kind: .standard)
        var experimental = record(.qwen4B4bit, id: "Alternative-text-encoder", kind: .uncensored, preferred: false)
        transformer.details = ModelArtifactDetails(architecture: "FLUX.2 Klein 4B", format: "safetensors / BFL", storedPrecision: "BF16", tensorCount: 209, tensorSchemaVerified: true)
        vae.details = ModelArtifactDetails(architecture: "AutoencoderKLFlux2", format: "safetensors / Diffusers", storedPrecision: "BF16", tensorCount: 253, tensorSchemaVerified: true)
        let encoderDetails = ModelArtifactDetails(architecture: "Qwen3 4B", format: "safetensors / MLX", storedPrecision: "MLX affine 4-bit · group 64", tensorCount: 906, tensorSchemaVerified: true)
        standard.details = encoderDetails; experimental.details = encoderDetails
        // Presentation-only source descriptions, never persisted to the registry.
        standard.source = URL(fileURLWithPath: "/Fixture Models/Standard text encoder")
        experimental.source = URL(fileURLWithPath: "/Fixture Models/Experimental text encoder")
        transformer.source = URL(fileURLWithPath: "/Fixture Models/Klein 4B")
        vae.source = URL(fileURLWithPath: "/Fixture Models/Shared VAE")
        for theme in AppTheme.allCases {
            AppAppearance.shared.theme = theme
            for state in ["standard", "experimental"] {
                standard.preferred = state == "standard"; experimental.preferred = state == "experimental"
                setup.artifacts = [transformer, standard, experimental, vae].map { ModelArtifactStatus(record: $0, available: true, problem: nil) }
                setup.profiles = state == "experimental" ? [ModelGenerationProfile(id: "long-fixture-profile",
                    name: "Portrait illustrations — my carefully selected experimental encoder profile",
                    tier: .klein4B, quality: .better, bundle: setup.currentBundle!)] : []
                for size in [NSSize(width: 860, height: 600), NSSize(width: 1440, height: 900)] {
                    let view = ModelSetupContent(setup: setup, token: .constant(""), tokenSaved: false, saveToken: {}, showsAdvanced: true)
                        .frame(width: size.width, height: size.height).preferredColorScheme(theme.colorScheme).tint(Color.fxAccent)
                    let host = NSHostingView(rootView: view)
                    host.frame = NSRect(origin: .zero, size: size)
                    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: theme.colorScheme == .dark ? .darkAqua : .aqua)
                    window.contentView = host; host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(100))
                    let name = "profile-\(theme.rawValue)-\(state)-\(Int(size.width))x\(Int(size.height))"
                    try save(host, to: output.appendingPathComponent(name + ".png"))
                    if size.width == 1440, let scroll = scrollView(in: host) {
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: 830))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        try await Task.sleep(for: .milliseconds(50))
                        try save(host, to: output.appendingPathComponent(name + "-details.png"))
                    }
                    window.orderOut(nil)
                }
            }
        }
        print("PASS: offscreen Models profile matrix in all themes, standard/experimental, long saved name, 860x600 and 1440x900, expanded details")
    }

    @MainActor private static func save(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw ExternalModelError.incomplete }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw ExternalModelError.incomplete }
        try png.write(to: path)
    }

    @MainActor private static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews { if let scroll = scrollView(in: child) { return scroll } }
        return nil
    }
}
