import Foundation

/// Optional on a recipe/request: absence preserves the ordinary generation path.
struct CharacterSheetSettings: Codable, Hashable, Sendable {
    var layout: CharacterSheetLayout = .identityThree
}

/// Character studies and identity sheets are prompt layouts, not spatial masks.
enum CharacterSheetLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    case frontSideTwo = "front-side-2"
    case identityThree = "identity-3"
    case identityFour = "identity-4"
    case turnaroundFive = "turnaround-5"
    case studiesTen = "studies-10"
    case storyboardNine = "storyboard-9"

    var id: String { rawValue }
    var panelCount: Int { panels.count }

    var recommendedSize: (width: Int, height: Int) {
        switch self {
        case .frontSideTwo: (1024, 1024)
        case .identityThree: (1152, 768)
        case .identityFour: (1536, 768)
        case .turnaroundFive: (1280, 768)
        case .studiesTen: (1152, 768)
        case .storyboardNine: (960, 960)
        }
    }

    /// Normalized schematic used only to explain the requested layout in the UI.
    /// FLUX receives prose from CharacterSheetPrompt, not these rectangles.
    var panels: [CharacterSheetPanelSpec] {
        switch self {
        case .frontSideTwo:
            return Self.grid(columns: 2, rows: 1, shots: [
                "full-body front view", "full-body left profile"
            ])
        case .identityThree:
            return [
                .init(index: 0, x: 0, y: 0, width: 0.25, height: 1, shot: "full-body front view"),
                .init(index: 1, x: 0.25, y: 0, width: 0.25, height: 1, shot: "full-body back view"),
                .init(index: 2, x: 0.5, y: 0, width: 0.5, height: 1, shot: "frontal head-and-shoulders portrait")
            ]
        case .identityFour:
            return Self.grid(columns: 4, rows: 1, shots: [
                "full-body front view", "full-body left profile", "full-body back view",
                "frontal head-and-shoulders portrait"
            ])
        case .turnaroundFive:
            return Self.grid(columns: 5, rows: 1, shots: [
                "full-body front view", "full-body three-quarter left view",
                "full-body left profile", "full-body back view", "full-body three-quarter right view"
            ])
        case .studiesTen:
            return Self.grid(columns: 5, rows: 2, shots: [
                "head left profile", "head three-quarter left view", "head front view",
                "head three-quarter right view", "head right profile",
                "full-body front view", "full-body three-quarter left view",
                "full-body left profile", "full-body back view", "full-body three-quarter right view"
            ])
        case .storyboardNine:
            return Self.grid(columns: 3, rows: 3, shots: [
                "extreme wide establishing shot", "full-body wide shot", "waist-up medium shot",
                "chest-up medium close-up", "frontal face close-up", "extreme close-up of the eyes",
                "costume and equipment detail", "over-the-shoulder view", "high overhead view"
            ])
        }
    }

    private static func grid(columns: Int, rows: Int, shots: [String]) -> [CharacterSheetPanelSpec] {
        shots.enumerated().map { index, shot in
            CharacterSheetPanelSpec(index: index,
                                    x: Double(index % columns) / Double(columns),
                                    y: Double(index / columns) / Double(rows),
                                    width: 1 / Double(columns), height: 1 / Double(rows), shot: shot)
        }
    }
}

struct CharacterSheetPanelSpec: Identifiable, Hashable, Sendable {
    let index: Int
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let shot: String
    var id: Int { index }
}

/// Short, editable starting descriptions. The user's prompt remains the source
/// of identity; applying a layout never truncates or replaces that description.
struct CharacterSheetStarter: Identifiable, Sendable {
    let id: String
    let subject: String

    static let all: [Self] = [
        .init(id: "studio", subject: "One fictional adult woman with an oval face, gray-blue eyes and dark-brown hair tied in a low bun. She wears a plain charcoal crew-neck shirt, straight blue jeans and white sneakers. Natural photographic skin texture, neutral expression, soft studio light."),
        .init(id: "scientist", subject: "One fictional adult field scientist with a round face, brown eyes and short curly black hair. She wears an orange utility jacket, navy trousers, gray boots and a teal backpack. Realistic proportions, neutral expression, clean natural light."),
        .init(id: "ranger", subject: "One fictional adult fantasy ranger with a long face, green eyes and shoulder-length auburn hair. He wears a dark-green cloak, a brown leather tunic, dark trousers and brown boots. Detailed game concept art, restrained colors, soft daylight."),
        .init(id: "robot", subject: "One friendly compact robot with a rounded blue torso, two circular orange eyes, white arms and legs, black hands and a small yellow backpack. The same simple joints and proportions throughout. Clean stylized 3D character design, soft studio light.")
    ]
}
