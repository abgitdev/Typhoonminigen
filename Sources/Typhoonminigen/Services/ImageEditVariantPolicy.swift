import Foundation

/// Explicit surface instruction for generated edits.
enum ImageEditRecolorSurface: String, Sendable { case surface, hair }

enum ImageEditVariantPolicy {
    static func recolorSurface(request: String) -> ImageEditRecolorSurface {
        // Inspect the requested surface/action, before preservation clauses.
        // A robe request that says "keep hair unchanged" must remain a robe.
        let normalized = request.lowercased().replacingOccurrences(of: "’", with: "'")
        let action = normalized.components(separatedBy: CharacterSet(charactersIn: ".;\n")).first ?? normalized
        let surface = action.components(separatedBy: "keep ").first?
            .components(separatedBy: "preserve ").first ?? action
        let words = Set(surface.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        return !words.isDisjoint(with: ["hair", "hairstyle", "strands", "locks"]) ? .hair : .surface
    }

    static func removalInstruction(request: String, mask: ImageEditMask) -> String {
        var detail = request.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = detail.last, last.isWhitespace || ".!?;,:…".contains(last) {
            detail.removeLast()
        }
        let action: String
        if detail.isEmpty {
            action = "Remove the foreground object in the \(location(mask)) area of this image"
        } else if detail.lowercased().hasPrefix("remove ") {
            action = detail
        } else {
            action = "Remove \(detail) from the \(location(mask)) area of this image"
        }
        return action + ". Reconstruct the background naturally where the object and its shadow were. Continue the surrounding lines, texture, perspective and lighting. Keep everything else exactly the same. Do not add a replacement object."
    }

    static func recolorInstruction(target: ImageEditRecolorTarget, request: String, mask: ImageEditMask) -> String {
        let detail = request.trimmingCharacters(in: .whitespacesAndNewlines)
        if recolorSurface(request: detail) == .hair {
            return detail + ". Change only the hair in the \(location(mask)) area of this image to \(targetDescription(target)). "
                + "Keep the hairstyle and every strand, flyaway, parting, curl, length and position. Preserve natural hair texture, shaded roots, highlights and the original lighting. "
                + "Keep her face, skin, eyebrows, eyelashes, hands, jewellery, clothing, all other objects and the background exactly unchanged. "
                + "Apply the requested color to the hair itself, including the fine strands; do not leave the original hair color unchanged."
                + " The color belongs only to the hair strands. Preserve the original scene exposure, white balance and background lighting."
        }
        let action = detail.isEmpty ? "Change the surface in the \(location(mask)) area of this image to \(targetDescription(target))."
            : detail + ". Change that surface to \(targetDescription(target))."
        return action + " Apply the color only to that object's material, following its actual outline and fine edges. Preserve the same material, shape, folds, texture, stitching, position and lighting. White fabric must have natural shaded folds and highlights, not flat white paint. Preserve the original scene exposure, white balance and background lighting. Keep every other part of the image exactly unchanged, including faces, hands, skin, hair, clothing, other objects and the background."
    }

    static func materialInstruction(request: String, mask: ImageEditMask) -> String {
        "Change only the surface in the \(location(mask)) area of this image: " + request
            + ". Preserve its shape, folds, position and proportions while rendering the requested material with natural texture and the same lighting. Keep faces, hands, hair, skin, all other objects and the background exactly unchanged."
    }

    static func replacementInstruction(request: String, mask: ImageEditMask) -> String {
        request.trimmingCharacters(in: .whitespacesAndNewlines)
            + ". Apply this requested replacement or transformation to the selected subject in the \(location(mask)) area of this image. The selected subject may be a person, a face or an object: make the requested change visible on that subject. Give the replacement its own natural shape and proportions appropriate to the existing camera framing. It may extend beyond the old silhouette; do not squeeze, crop or stretch it to fit that silhouette. Fully erase the old subject wherever it is no longer covered, reconstructing the surrounding background in the vacated area without old outlines or remnants. Keep the same camera, perspective, subject scale and lighting, with natural contact shadows. Keep unselected subjects and the background exactly unchanged outside the old and new subject outlines."
    }

    static func targetDescription(_ target: ImageEditRecolorTarget) -> String {
        if min(target.red, min(target.green, target.blue)) >= 0.96 { return "white" }
        if max(target.red, max(target.green, target.blue)) <= 0.04 { return "black" }
        let components = [target.red, target.green, target.blue].map {
            Int((min(1, max(0, $0.isFinite ? $0 : 0)) * 255).rounded())
        }
        return String(format: "sRGB color #%02X%02X%02X", components[0], components[1], components[2])
    }

    private static func location(_ mask: ImageEditMask) -> String {
        guard let bounds = mask.pixelBounds, mask.width > 0, mask.height > 0 else { return "middle centre" }
        let x = Double(bounds[0] * 2 + bounds[2]) / Double(mask.width * 2)
        let y = Double(bounds[1] * 2 + bounds[3]) / Double(mask.height * 2)
        let horizontal = x < 0.35 ? "left" : x > 0.65 ? "right" : "centre"
        let vertical = y < 0.35 ? "upper" : y > 0.65 ? "lower" : "middle"
        return vertical + " " + horizontal
    }
}
