import Foundation
import CoreGraphics

extension Checks {
    static func variantPolicyChecks() throws {
        var removalMask = ImageEditMask(width: 100, height: 100)
        for y in 70..<90 { for x in 10..<30 { removalMask.values[y * 100 + x] = 255 } }
        let reconstruction = ". Reconstruct the background naturally where the object and its shadow were. Continue the surrounding lines, texture, perspective and lighting. Keep everything else exactly the same. Do not add a replacement object."
        let removalCases = [
            ("", "Remove the foreground object in the lower left area of this image"),
            ("the cat", "Remove the cat from the lower left area of this image"),
            ("Remove the cat", "Remove the cat"),
            ("the cat.", "Remove the cat from the lower left area of this image"),
            ("  rEmOvE the cat... \n", "rEmOvE the cat"),
            (" \n", "Remove the foreground object in the lower left area of this image")
        ]
        var removalFailures: [String] = []
        for (request, action) in removalCases {
            let instruction = ImageEditVariantPolicy.removalInstruction(request: request, mask: removalMask)
            if instruction != action + reconstruction || instruction.contains(". .") {
                removalFailures.append(String(reflecting: request))
            }
        }
        try check(removalFailures.isEmpty,
                  "removal instructions differ from exact expected actions: \(removalFailures.joined(separator: ", "))")
        var selection = ImageEditMask(width: 320, height: 224)
        for y in 8..<216 { for x in 8..<312 { selection.values[y * 320 + x] = 255 } }
        let pale = ImageEditRecolorTarget(red: 0.65, green: 0.73, blue: 0.82)
        for target in [ImageEditRecolorTarget(red: 0, green: 0, blue: 0),
                       ImageEditRecolorTarget(red: 0.65, green: 0.12, blue: 0.05),
                       ImageEditRecolorTarget(red: 0.22, green: 0.11, blue: 0.06), pale] {
            let hairPrompt = ImageEditVariantPolicy.recolorInstruction(target: target,
                request: "Change her hair color", mask: selection)
            try check(hairPrompt.contains("Keep the hairstyle and every strand")
                      && hairPrompt.contains(ImageEditVariantPolicy.targetDescription(target))
                      && hairPrompt.contains("eyebrows, eyelashes")
                      && !hairPrompt.contains("hands, hair, skin"),
                      "hair instruction contradicts the requested recolor or loses facial protection")
        }
        try check(ImageEditVariantPolicy.recolorSurface(request: "her HAIR") == .hair
                  && ImageEditVariantPolicy.recolorSurface(request: "Change her hairstyle to black. Keep her face unchanged.") == .hair
                  && ImageEditVariantPolicy.recolorSurface(request: "Change the robe to red. Keep hair and skin unchanged.") == .surface
                  && ImageEditVariantPolicy.recolorSurface(request: "Change the robe to red, keep hair unchanged") == .surface,
                  "surface routing mistakes preservation clauses for the selected material")
        let editPrompt = ImageEditVariantPolicy.recolorInstruction(target: .white, request: "", mask: selection)
        try check(editPrompt.contains("white") && editPrompt.contains("folds") && editPrompt.contains("hands"),
                  "instruction route omitted selected target/texture/protected anatomy")
        try check(ImageEditVariantPolicy.targetDescription(ImageEditRecolorTarget(red: 1, green: 0, blue: 0)) == "sRGB color #FF0000",
                  "generative target instruction lost exact picker color")
        let faceChange = ImageEditVariantPolicy.replacementInstruction(request: "make the selected adult face older", mask: selection)
        try check(faceChange.hasPrefix("make the selected adult face older.")
                  && !faceChange.contains("with make") && faceChange.contains("unselected subjects"),
                  "replacement treats an imperative as a replacement noun or protects the selected person")
        let replacement = ImageEditVariantPolicy.replacementInstruction(request: "a green vase", mask: selection)
        try check(replacement.contains("a green vase") && replacement.contains("contact shadows")
                  && replacement.contains("background exactly unchanged"),
                  "replacement instruction lost target or surrounding-scene constraints")
        try check(replacement.contains("own natural shape and proportions appropriate to the existing camera framing")
                  && replacement.contains("beyond the old silhouette")
                  && replacement.contains("Fully erase the old subject")
                  && replacement.contains("reconstructing the surrounding background"),
                  "replacement prompt squeezed the new object or retained the old silhouette")
    }
}
