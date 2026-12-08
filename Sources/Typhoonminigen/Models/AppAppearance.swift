import Foundation
import Observation
import SwiftUI

/// Stable preference values, independent of translated display names.
enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case amber, storm, porcelain, aurora, glass
    var id: String { rawValue }

    var title: String {
        switch self {
        case .amber: L10n.tr("Amber")
        case .storm: L10n.tr("Storm")
        case .porcelain: L10n.tr("Porcelain")
        case .aurora: L10n.tr("Aurora")
        case .glass: L10n.tr("Glass")
        }
    }

    var summary: String {
        switch self {
        case .amber: L10n.tr("The original warm, dark Typhoon workspace.")
        case .storm: L10n.tr("Deep ocean surfaces with a cool seafoam accent.")
        case .porcelain: L10n.tr("Warm ivory surfaces, graphite text and a copper accent.")
        case .aurora: L10n.tr("Translucent plum surfaces with soft rose and teal light.")
        case .glass: L10n.tr("Cool silver, blue accents and floating glass controls. Native Liquid Glass on macOS Tahoe; frosted surfaces on earlier macOS.")
        }
    }

    var icon: String {
        switch self {
        case .amber: "moon.stars.fill"
        case .storm: "cloud.rain.fill"
        case .porcelain: "sun.haze.fill"
        case .aurora: "sparkles"
        case .glass: "square.stack.3d.up"
        }
    }
    var colorScheme: ColorScheme { self == .porcelain || self == .glass ? .light : .dark }
}

/// One observable owner for presentation only. Reading a token in a view body tracks
/// the selection, so a theme change never needs `.id(theme)` or resets editor state.
@MainActor @Observable
final class AppAppearance {
    static let themeKey = "appearance.theme"
    static let compactKey = "appearance.compactWorkspace"
    @ObservationIgnored private let defaults: UserDefaults

    var theme: AppTheme {
        didSet { defaults.set(theme.rawValue, forKey: Self.themeKey) }
    }
    var compactWorkspace: Bool {
        didSet { defaults.set(compactWorkspace, forKey: Self.compactKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        theme = defaults.string(forKey: Self.themeKey).flatMap(AppTheme.init(rawValue:)) ?? .amber
        compactWorkspace = defaults.object(forKey: Self.compactKey) as? Bool ?? true
    }
}

/// Pure layout decisions also used by the presentation checks.
enum WorkspaceLayout {
    static let minimumWidth: CGFloat = 860
    static let minimumHeight: CGFloat = 600
    static func compactSidebar(width: CGFloat) -> Bool { width < 1120 }
    static func compactGenerate(width: CGFloat, preferred: Bool) -> Bool { preferred || width < 960 }
    static func inlineTelemetry(width: CGFloat) -> Bool { width >= 1260 }
}
