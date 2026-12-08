import Foundation

/// App sections shown in the sidebar.
enum AppSection: String, CaseIterable, Identifiable {
    case generate
    case library
    case queue
    case gallery
    case models
    case lora
    case training
    case system
    case help

    var id: String { rawValue }

    var title: String {
        switch self {
        case .generate: return L10n.tr("Generate")
        case .library:  return L10n.tr("Library")
        case .queue:    return L10n.tr("Queue")
        case .gallery:  return L10n.tr("Gallery")
        case .models:   return L10n.tr("Models")
        case .lora:     return "LoRA"
        case .training: return L10n.tr("Training")
        case .system:   return L10n.tr("System")
        case .help:     return L10n.tr("Help")
        }
    }

    var icon: String {
        switch self {
        case .generate: return "wand.and.stars"
        case .library:  return "books.vertical"
        case .queue:    return "list.bullet.rectangle"
        case .gallery:  return "photo.on.rectangle.angled"
        case .models:   return "cube"
        case .lora:     return "point.3.connected.trianglepath.dotted"
        case .training: return "graduationcap"
        case .system:   return "gauge.with.dots.needle.bottom.50percent"
        case .help:     return "questionmark.circle"
        }
    }

    /// Sidebar tooltip — one sentence per section.
    var help: String {
        switch self {
        case .generate: return L10n.tr("Create images from a prompt, references and LoRA adapters")
        case .library:  return L10n.tr("Browse studios and ready-made scenes — one tap loads a look into Generate")
        case .queue:    return L10n.tr("Line up a batch of different prompts and run them one after another")
        case .gallery:  return L10n.tr("Browse, remix and drag out earlier renders")
        case .models:   return L10n.tr("Download or import the Klein models")
        case .lora:     return L10n.tr("Import and manage LoRA adapters")
        case .training: return L10n.tr("Train your own LoRA adapters from a set of images")
        case .system:   return L10n.tr("Appearance, telemetry, maintenance and logs")
        case .help:     return L10n.tr("Cheat sheet for every feature — and the welcome tour")
        }
    }

    /// Sidebar nav grouped into labelled sections, in display order. Every case appears exactly
    /// once — keep these in sync with the cases above.
    static var sidebarGroups: [(title: String, items: [AppSection])] { [
        (L10n.tr("CREATE"),  [.generate, .queue]),
        (L10n.tr("BROWSE"),  [.gallery, .library]),
        (L10n.tr("ASSETS"),  [.models, .lora, .training]),
        (L10n.tr("SYSTEM"),  [.system]),
        (L10n.tr("HELP"),    [.help]),
    ] }
}
