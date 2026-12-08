import Foundation

@main
enum CharacterSheetChecks {
    static func main() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let counts: [CharacterSheetLayout: Int] = [
            .frontSideTwo: 2, .identityThree: 3, .identityFour: 4,
            .turnaroundFive: 5, .studiesTen: 10, .storyboardNine: 9
        ]
        for layout in CharacterSheetLayout.allCases {
            let settings = CharacterSheetSettings(layout: layout)
            let saved = try encoder.encode(settings)
            try require(try decoder.decode(CharacterSheetSettings.self, from: saved) == settings, "Settings roundtrip")
            try require(layout.panelCount == counts[layout], "Requested panel count")
            try require(Set(layout.panels.map(\.id)).count == layout.panelCount, "Stable panel identities")
            let area = layout.panels.reduce(0.0) { $0 + $1.width * $1.height }
            try require(abs(area - 1) < 0.000001, "Schematic covers whole sheet")
            for panel in layout.panels {
                try require(panel.x >= 0 && panel.y >= 0 && panel.width > 0 && panel.height > 0,
                            "Positive normalized panel")
                try require(panel.x + panel.width <= 1.000001 && panel.y + panel.height <= 1.000001,
                            "Panel stays within sheet")
                for other in layout.panels where other.index > panel.index {
                    let overlapWidth = min(panel.x + panel.width, other.x + other.width) - max(panel.x, other.x)
                    let overlapHeight = min(panel.y + panel.height, other.y + other.height) - max(panel.y, other.y)
                    try require(overlapWidth <= 0.000001 || overlapHeight <= 0.000001, "Panels do not overlap")
                }
            }
            let size = layout.recommendedSize
            try require(size.width % 32 == 0 && size.height % 32 == 0, "Engine-aligned recommended dimensions")
        }

        // Raw IDs are persisted by recipes/queue/gallery; changing these would break old data.
        let known = Data(#"{"layout":"identity-3"}"#.utf8)
        try require(try decoder.decode(CharacterSheetSettings.self, from: known).layout == .identityThree,
                    "Known persisted layout identity")
        do {
            _ = try decoder.decode(CharacterSheetSettings.self, from: Data(#"{"layout":"unknown-future-layout"}"#.utf8))
            throw CheckFailure(message: "Unknown layouts must not silently select another view")
        } catch is DecodingError { }

        let identity = CharacterSheetLayout.identityThree.panels
        try require(identity[0].width == 0.25 && identity[1].width == 0.25 && identity[2].width == 0.5,
                    "Portrait occupies half the identity sheet")
        let studies = CharacterSheetLayout.studiesTen.panels
        try require(studies.prefix(5).allSatisfy { $0.y == 0 && $0.shot.hasPrefix("head") }, "Heads stay on upper row")
        try require(studies.suffix(5).allSatisfy { $0.y == 0.5 && $0.shot.hasPrefix("full-body") }, "Body views stay on lower row")

        // User descriptions may be multilingual, quoted or long. Do not inherit
        // the source project's 38-word truncation or remove quoted identity details.
        let subject = "Аня, персонаж с нашивкой «海»; \"blue eyes\", " + Array(repeating: "distinctive detail", count: 60).joined(separator: "; ")
        for layout in CharacterSheetLayout.allCases {
            let settings = CharacterSheetSettings(layout: layout)
            let prompt = CharacterSheetPrompt.build(subject: "  \(subject)\n", settings: settings)
            try require(prompt.contains("Character: \(subject)\n"), "Whole multilingual identity survives")
            try require(prompt.components(separatedBy: subject).count == 2, "Identity included once without token multiplication")
            try require(prompt == CharacterSheetPrompt.build(subject: subject, settings: settings), "Deterministic whitespace normalization")
            try require(!prompt.contains("bbox"), "Do not imply native spatial conditioning")
            try require(prompt.contains("same face, hair, body proportions, outfit"), "Identity and costume instruction retained")
            try require(prompt.contains("No text, titles, captions, numbers"), "No unsolicited sheet lettering")
        }
        for starter in CharacterSheetStarter.all {
            for layout in CharacterSheetLayout.allCases {
                let prompt = CharacterSheetPrompt.build(subject: starter.subject, settings: .init(layout: layout))
                try require(prompt.split(whereSeparator: \.isWhitespace).count < 280, "Examples stay concise; real tokenizer checked by ML harness")
            }
        }
        print("PASS Character sheet: \(counts.count) persisted layouts, non-overlapping schematics, multilingual identity preservation, \(CharacterSheetStarter.all.count * counts.count) concise starter/layout combinations")
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw CheckFailure(message: message) }
    }

    private struct CheckFailure: Error { let message: String }
}
