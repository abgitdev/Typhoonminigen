import Foundation
import CoreGraphics

extension Checks {
    static func edgeAwareMaskChecks() throws {
        let width = 544, height = 96
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var mask = ImageEditMask(width: width, height: height)
        var protection = mask
        // The opaque selection stops one black pixel before the true garment.
        // Two mixed edge pixels then cover its antialias transition into stone.
        for y in 0..<height { for x in 0..<width {
            let p = y * width + x
            let shade: UInt8 = x < 120 ? 176 : x < 423 ? 4 : x == 423 ? 42 : x == 424 ? 110 : 176
            for c in 0..<3 { bytes[p * 4 + c] = shade }
            if y >= 12 && y < 84 && x >= 121 && x <= 421 { mask.values[p] = 255 }
        } }
        protection.values[48 * width + 422] = 255
        for y in 40..<44 { for x in 270..<274 { protection.values[y * width + x] = 255 } }
        let source = try ImageEditRaster(image(bytes, width, height))
        let refined = try mask.edgeAwareRecolorMask(source: source, protection: protection)
        try check(refined.values[36 * width + 422] >= 230,
                  "edge refinement left a black opaque garment fringe")
        try check(refined.values[36 * width + 423] > 128,
                  "edge refinement missed antialiased dark fabric")
        try check(refined.values[36 * width + 428] == 0,
                  "edge refinement escaped its bounded shown support")
        try check(refined.values[36 * width + 300] == 255,
                  "guided feather flattened opaque garment coverage")
        try check(refined.values.contains(where: { $0 > 0 && $0 < 255 }),
                  "edge-aware matte has no soft transition")
        let repeated = try mask.edgeAwareRecolorMask(source: source, protection: protection)
        try check(repeated.values == refined.values, "mask refinement depends on hidden random state")
        for p in protection.values.indices where protection.values[p] > 0 {
            try check(refined.values[p] == 0, "guided refinement refilled protected/manual exclusions")
        }
        // The shape crosses two 256-pixel tiles; an opaque interior stays exact
        // at their seam, rather than receiving different local feather weights.
        for x in 252...262 { try check(refined.values[48 * width + x] == 255, "guided tiles have a visible interior seam") }
        var generated = source
        for p in 0..<(width * height) { for c in 0..<3 { generated.pixels[p * 4 + c] = 225 } }
        let composite = try source.composite(generated.image(), mask: refined)
        let decoded = try ImageEditRaster(png(composite.image()))
        for p in refined.values.indices {
            try check(decoded.pixels[p * 4 + 3] == source.pixels[p * 4 + 3], "refined recolor composite changed alpha")
            if refined.values[p] == 0 {
                try check(Array(decoded.pixels[p * 4..<p * 4 + 4]) == Array(source.pixels[p * 4..<p * 4 + 4]),
                          "refined zero-mask pixels changed after PNG")
            }
        }
        let zeroRadius = try mask.edgeAwareRecolorMask(source: source, protection: protection, radius: 0)
        for p in mask.values.indices {
            try check(zeroRadius.values[p] == (protection.values[p] > 0 ? 0 : mask.values[p]),
                      "zero-radius refinement changed selection support")
        }
        var malformed = protection; malformed.values = []
        do {
            _ = try mask.edgeAwareRecolorMask(source: source, protection: malformed)
            throw NSError(domain: "malformed protection accepted by guided mask", code: 1)
        } catch ImageEditError.invalidMask {}
        var thin = ImageEditMask(width: width, height: height)
        thin.values[36 * width + 300] = 1
        thin.values[48 * width + 330] = 80
        let tiny = try thin.edgeAwareRecolorMask(source: source, protection: ImageEditMask(width: width, height: height))
        try check(tiny.values[36 * width + 300] >= 1 && tiny.values[48 * width + 330] >= 80,
                  "fractional/disjoint paint lost permission without an interior matte seed")
        try personMatteChecks()
    }

    static func personMatteChecks() throws {
        let w = 96, h = 64
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        var selection = ImageEditMask(width: w, height: h), person = selection, protected = selection
        for y in 0..<h { for x in 0..<w {
            let p = y * w + x
            for c in 0..<3 { bytes[p * 4 + c] = x <= 61 ? 80 : 220 }
            if x >= 20 && x <= 52 && y >= 10 && y <= 50 { selection.values[p] = 255 }
            if x >= 16 && x <= 60 { person.values[p] = 255 }
            if x == 61 { person.values[p] = 128 }
            if x == 62 { person.values[p] = 24 }
        } }
        protected.values[30 * w + 58] = 255
        person.values[25 * w + 42] = 0
        bytes[(31 * w + 58) * 4 + 3] = 0
        let source = try ImageEditRaster(image(bytes, w, h))
        var painted = selection
        painted.values[25 * w + 52] = 80
        painted.values[30 * w + 58] = 120
        painted.values[31 * w + 58] = 120
        let result = try selection.personRefinedSupport(source: source, protection: protected,
            support: painted, person: person, hair: true)
        // A person outline also contains skin/clothing. It cannot identify the
        // unselected neighbouring pixels as hair or increase strand opacity.
        for p in painted.values.indices where protected.values[p] == 0 && source.pixels[p * 4 + 3] > 0 {
            try check(result.values[p] == painted.values[p],
                "person outline grew the hair footprint or increased selected strand opacity")
        }
        try check(result.values[25 * w + 60] == 0 && result.values[25 * w + 61] == 0
            && result.values[25 * w + 65] == 0,
            "person silhouette invented semantic hair outside the selected part")
        try check(result.values[30 * w + 58] == 0 && result.values[31 * w + 58] == 0,
            "person matte refilled protection or transparent pixels")
        let support = selection.instructionBlend(protection: protected, operation: .modify)
        let garment = try selection.personRefinedSupport(source: source, protection: protected,
            support: support, person: person, hair: false)
        try check(support.values[25 * w + 70] > 0 && garment.values[25 * w + 70] == 0,
            "garment support retained a background halo beyond the person")
        try check(garment.values[25 * w + 42] == 255,
            "person segmentation revoked an explicitly selected garment pixel")
        var unrelated = person
        unrelated.values = person.values.map { $0 == 0 ? 255 : 0 }
        let unchanged = try selection.personRefinedSupport(source: source, protection: protected,
            support: support, person: unrelated, hair: false)
        try check(unchanged.values == support.values, "unrelated person changed another object's permission")
    }
}
