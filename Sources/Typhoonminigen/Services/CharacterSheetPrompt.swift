import Foundation

enum CharacterSheetPrompt {
    /// Apply exactly once to the ordinary subject/style prompt, with Enhance off.
    /// The native FLUX pipeline has no per-panel conditioning in this mode.
    static func build(subject: String, settings: CharacterSheetSettings) -> String {
        let layout: String
        switch settings.layout {
        case .frontSideTwo:
            layout = "Character reference diptych with exactly two equal vertical panels in one horizontal row. Left panel: full-body front view facing the camera. Right panel: full-body left profile facing fully left, nose pointing to the left edge, viewed directly from the side rather than at a three-quarter angle. Keep the two full-body views at the same scale with feet aligned."
        case .identityThree:
            layout = "Character identity triptych with exactly three vertical panels in one row. The right half of the image is one large frontal head-and-shoulders portrait. The left half is split into two equal narrow full-body panels: leftmost front view facing the camera, middle back view facing away. The portrait panel is twice as wide as either full-body panel."
        case .identityFour:
            layout = "Character identity sheet with exactly four equal vertical panels in one horizontal row. From left to right: full-body front view facing the camera; full-body left profile facing fully left, nose pointing to the left edge, viewed directly from the side rather than at a three-quarter angle; full-body back view facing directly away; frontal head-and-shoulders portrait facing the camera. Keep the first three full-body views at the same scale with feet aligned. The fourth panel is a close portrait, not another full-body view."
        case .turnaroundFive:
            layout = "Character turnaround sheet with exactly five equal vertical panels in one horizontal row. From left to right, all full-body: front view facing the camera; front three-quarter view rotated 45 degrees toward the left edge, both eyes visible; left profile facing fully left, nose pointing to the left edge; back view facing directly away; front three-quarter view rotated 45 degrees toward the right edge, both eyes visible. The last panel shows the front of the character, with the face visible."
        case .studiesTen:
            layout = "Character reference sheet with exactly ten panels in a two-row, five-column grid. Top row, left to right, head studies: left profile with nose pointing to the left edge; front three-quarter turned 45 degrees toward the left edge, both eyes visible; front facing the camera; front three-quarter turned 45 degrees toward the right edge, both eyes visible; right profile with nose pointing to the right edge. Bottom row, left to right, full-body: front; front three-quarter turned toward the left edge; left profile facing fully left; back facing directly away; front three-quarter turned toward the right edge. The last body panel shows the front of the character, with the face visible."
        case .storyboardNine:
            layout = "Cinematic character storyboard with exactly nine equal panels in a three-by-three grid. Read left to right, top to bottom. Top row: extreme wide establishing shot, full-body wide shot, waist-up medium shot. Middle row: chest-up medium close-up, frontal face close-up, extreme close-up of the eyes. Bottom row: costume and equipment detail, over-the-shoulder view, high overhead view."
        }
        let backdrop = settings.layout == .storyboardNine
            ? "Use one coherent setting, lighting direction and color grade across the sequence."
            : "Use a plain off-white studio background and identical soft lighting in every panel. Show the entire body, including feet, in each full-body panel."
        return [
            layout,
            "All panels depict the same single character with the same face, hair, body proportions, outfit, accessories and colors. Keep the identity consistent; only the requested view or framing changes.",
            "Character: \(subject.trimmingCharacters(in: .whitespacesAndNewlines))",
            backdrop,
            "Separate panels with thin clean gutters. No text, titles, captions, numbers, logos or watermarks."
        ].joined(separator: "\n")
    }
}
