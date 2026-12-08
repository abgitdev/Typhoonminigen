import CoreGraphics
import Foundation

extension Checks {
    static func instructionCompositeChecks() throws {
        try instructionCompositeRegressionChecks()
        try instructionBoundaryWarningChecks()
        try instructionSourceObjectChecks()
        try instructionReplaceFallbackCoverageChecks()
        let w = 180, h = 140
        var sourceBytes = [UInt8](repeating: 255, count: w * h * 4)
        var editedBytes = sourceBytes
        for y in 0..<h { for x in 0..<w {
            let p = y * w + x
            let texture = UInt8(170 + ((x * 13 + y * 7) % 63))
            sourceBytes[p * 4] = 20; sourceBytes[p * 4 + 1] = 18; sourceBytes[p * 4 + 2] = 16
            sourceBytes[p * 4 + 3] = UInt8((p * 17) % 256)
            for c in 0..<3 { editedBytes[p * 4 + c] = texture }
        } }
        let source = try ImageEditRaster(image(sourceBytes, w, h))
        let candidate = image(editedBytes, w, h)
        var selection = ImageEditMask(width: w, height: h)
        for y in 42..<88 { for x in 62..<108 { selection.values[y * w + x] = 1 } }
        var protection = ImageEditMask(width: w, height: h)
        for y in 58..<65 { for x in 76..<90 { protection.values[y * w + x] = 255 } }
        for operation in [ImageEditOperation.modify, .replace, .remove, .add] {
            let result = try source.instructionComposite(candidate, selection: selection,
                protection: protection, operation: operation, softness: 0)
            let decoded = try ImageEditRaster(png(result.raster.image()))
            for p in selection.values.indices {
                try check(decoded.pixels[p * 4 + 3] == sourceBytes[p * 4 + 3], "instruction composite changes source alpha")
                if protection.values[p] > 0 || result.mask.values[p] == 0 {
                    try check(Array(decoded.pixels[p * 4..<p * 4 + 4]) == Array(sourceBytes[p * 4..<p * 4 + 4]),
                        "instruction composite changes protection/exterior RGBA")
                } else if selection.values[p] > 0 {
                    try check(Array(decoded.pixels[p * 4..<p * 4 + 3]) == Array(editedBytes[p * 4..<p * 4 + 3]),
                        "instruction composite loses candidate brightness, folds or selected core")
                }
            }
            if operation != .remove {
                let permitted = selection.instructionBlend(protection: protection, operation: operation, softness: 0)
                try check(zip(result.mask.values, permitted.values).allSatisfy { $0 >= $1 },
                    "final instruction alpha removes displayed support")
            }
            try check(result.diagnostics.toneCorrectionRGB == [0, 0, 0], "material/recolor unexpectedly tone matched")
            try check(result.diagnostics.dilationPixels == 12 && result.diagnostics.featherPixels == 16,
                "instruction diagnostics differ from the shared displayed support")
        }
        var big = ImageEditMask(width: 1024, height: 768)
        big.values[384 * big.width + 512] = 1
        let generous = big.instructionBlend(protection: ImageEditMask(width: big.width, height: big.height),
            operation: .remove, softness: 0)
        try check(generous.values[384 * big.width + 534] == 255 && generous.values[384 * big.width + 560] > 0 &&
                  generous.values[384 * big.width + 572] == 0, "instruction support does not scale with short image side")
        var all = selection
        all.values = Array(repeating: 255, count: w * h)
        try check(all.instructionBlend(protection: ImageEditMask(width: w, height: h), operation: .remove).values == all.values,
            "full-frame instruction edit creates an artificial image-edge feather")

        // A thin, adjacent original outline must disappear even when it reaches
        // outside the regular 12px core; distant edits remain untouched.
        var background = [UInt8](repeating: 100, count: w * h * 4)
        for p in 0..<(w * h) { background[p * 4 + 3] = 255 }
        var outline = background
        for y in 63..<67 { for x in 108..<129 { for c in 0..<3 { outline[(y * w + x) * 4 + c] = 10 } } }
        for y in 10..<14 { for x in 10..<14 { for c in 0..<3 { outline[(y * w + x) * 4 + c] = 10 } } }
        let outlineSource = try ImageEditRaster(image(outline, w, h))
        let removed = try outlineSource.instructionComposite(image(background, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .remove)
        try check(removed.diagnostics.adjacentChangedPixels > 0, "removal misses connected adjacent source outline")
        for y in 63..<67 { for x in 108..<129 {
            try check(removed.raster.pixels[(y * w + x) * 4] == 100, "removal blends connected dark outline back into result")
        } }
        try check(removed.raster.pixels[(11 * w + 11) * 4] == 10, "removal changed distant unselected object")
        try check(removed.mask.values[66 * w + 170] == 0, "connected removal growth escaped bounded support")
        var uniformShift = background
        for p in 0..<(w * h) { for c in 0..<3 { uniformShift[p * 4 + c] = 106 } }
        let flatSource = try ImageEditRaster(image(background, w, h))
        let corrected = try flatSource.instructionComposite(image(uniformShift, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .remove)
        try check(corrected.diagnostics.toneCorrectionRGB == [-6, -6, -6] && corrected.raster.pixels == background,
            "measured coherent removal tone shift was not gently corrected")
        let unchangedTone = try flatSource.instructionComposite(image(uniformShift, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .modify)
        try check(unchangedTone.diagnostics.toneCorrectionRGB == [0, 0, 0] &&
            unchangedTone.raster.pixels[(65 * w + 80) * 4] == 106, "recolor/replace wrongly inherits removal tone correction")
        var oldSubject = background, varyingTone = background
        for p in 0..<(w * h) {
            for c in 0..<3 {
                if selection.values[p] > 0 { oldSubject[p * 4 + c] = 20 }
                varyingTone[p * 4 + c] = UInt8(108 + (p / w) / 3)
            }
        }
        let toneSource = try ImageEditRaster(image(oldSubject, w, h))
        let spatialTone = try toneSource.instructionComposite(image(varyingTone, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .remove)
        for p in selection.values.indices where selection.values[p] > 0 {
            try check(abs(Int(spatialTone.raster.pixels[p * 4]) - 100) <= 3,
                "varying model context tone becomes a removal-shaped brightness patch")
        }
        var changedOldSubject = oldSubject
        for p in selection.values.indices where selection.values[p] > 0 {
            for c in 0..<3 { changedOldSubject[p * 4 + c] = UInt8(40 + c * 19) }
        }
        let independentTone = try ImageEditRaster(image(changedOldSubject, w, h)).instructionComposite(
            image(varyingTone, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .remove)
        for p in selection.values.indices where selection.values[p] > 0 {
            try check(Array(spatialTone.raster.pixels[p * 4..<p * 4 + 3]) ==
                Array(independentTone.raster.pixels[p * 4..<p * 4 + 3]),
                "removal tone field reads selected source-object RGB")
        }
        var faintLight = background
        for p in selection.values.indices where selection.values[p] > 0 {
            for c in 0..<3 { faintLight[p * 4 + c] = 110 }
        }
        for y in 60..<72 { for x in 78..<93 {
            faintLight[(y * w + x) * 4] = 190
            faintLight[(y * w + x) * 4 + 1] = 40
            faintLight[(y * w + x) * 4 + 2] = 35
        } }
        for operation in [ImageEditOperation.replace, .add] {
            let cleanLight = try flatSource.instructionComposite(image(faintLight, w, h), selection: selection,
                protection: ImageEditMask(width: w, height: h), operation: operation)
            try check(cleanLight.mask.values[50 * w + 70] == 255 && cleanLight.raster.pixels[(50 * w + 70) * 4] == 100,
                "selected low-amplitude backdrop light disc enters add/replacement")
            try check(cleanLight.raster.pixels[(65 * w + 85) * 4] == 190,
                "backdrop drift guard clips strongly changed new foreground")
        }
        var oldSleeve = background, narrowSleeve = background
        for y in 42..<88 { for x in 62..<111 {
            for c in 0..<3 { oldSleeve[(y * w + x) * 4 + c] = x >= 108 ? 30 : 235 }
            if x < 105 {
                narrowSleeve[(y * w + x) * 4] = 30
                narrowSleeve[(y * w + x) * 4 + 1] = 170
                narrowSleeve[(y * w + x) * 4 + 2] = 50
            }
        } }
        let oldSleeveSource = try ImageEditRaster(image(oldSleeve, w, h))
        let sleeve = try oldSleeveSource.instructionComposite(image(narrowSleeve, w, h), selection: selection,
            protection: ImageEditMask(width: w, height: h), operation: .replace)
        try check(sleeve.raster.pixels[(65 * w + 110) * 4] == 100 && sleeve.mask.values[65 * w + 110] == 255,
            "narrower replacement leaves the connected old dark sleeve outline")
        try check(!sleeve.boundaryRisk,
            "erased source contour mistakes unchanged backdrop for an overflowing replacement")

        // A background-only correction removes a changed candidate backdrop
        // from the former object's selected area and outward band. The new
        // coloured handle extends beyond the core into the feather: it must
        // remain complete, while protection and the maximum support still win.
        let hw = 220, hh = 160
        var texturedBackground = [UInt8](repeating: 255, count: hw * hh * 4)
        for y in 0..<hh { for x in 0..<hw {
            let p = y * hw + x, value = UInt8(96 + (x + y * 3) % 9)
            for c in 0..<3 { texturedBackground[p * 4 + c] = value }
        } }
        var formerObject = texturedBackground, haloCandidate = texturedBackground
        var haloSelection = ImageEditMask(width: hw, height: hh)
        for y in 60..<100 { for x in 80..<120 {
            let p = y * hw + x; haloSelection.values[p] = 255
            for c in 0..<3 { formerObject[p * 4 + c] = 190 }
        } }
        for p in 0..<(hw * hh) { for c in 0..<3 { haloCandidate[p * 4 + c] += 12 } }
        let handleRGB: [UInt8] = [20, 50, 220]
        for y in 68..<78 { for x in 90..<178 { for c in 0..<3 { haloCandidate[(y * hw + x) * 4 + c] = handleRGB[c] } } }
        for y in 39..<42 { for x in 69..<72 {
            haloCandidate[(y * hw + x) * 4] = 230; haloCandidate[(y * hw + x) * 4 + 1] = 15; haloCandidate[(y * hw + x) * 4 + 2] = 15
        } }
        for y in 43..<46 { for x in 151..<154 {
            for c in 0..<3 { haloCandidate[(y * hw + x) * 4 + c] = handleRGB[c] }
        } }
        for y in 93..<96 { for x in 151..<154 {
            for c in 0..<3 { haloCandidate[(y * hw + x) * 4 + c] += 6 }
        } }
        var handleProtection = ImageEditMask(width: hw, height: hh)
        handleProtection.values[73 * hw + 130] = 1
        handleProtection.values[73 * hw + 153] = 1
        let haloSource = try ImageEditRaster(image(formerObject, hw, hh))
        for operation in [ImageEditOperation.replace, .add, .modify] {
            let operationSource = try operation == .add ? ImageEditRaster(image(texturedBackground, hw, hh)) : haloSource
            let noHalo = try operationSource.instructionComposite(image(haloCandidate, hw, hh), selection: haloSelection,
                protection: handleProtection, operation: operation)
            try check(noHalo.diagnostics.backgroundCorrectionRGB == [-12, -12, -12] &&
                noHalo.diagnostics.haloSuppressedPixels > 0, "candidate background glow is imported into the outward band")
            let cleared = 63 * hw + 83
            try check(Array(noHalo.raster.pixels[cleared * 4..<cleared * 4 + 3]) ==
                Array(texturedBackground[cleared * 4..<cleared * 4 + 3]), "former object keeps a bright background-shaped patch")
            for x in 122..<144 where x != 130 {
                let p = 73 * hw + x
                try check(Array(noHalo.raster.pixels[p * 4..<p * 4 + 3]) == handleRGB,
                    "difference-aware feather truncates a connected replacement handle")
            }
            for p in noHalo.mask.values.indices where handleProtection.values[p] > 0 || noHalo.mask.values[p] == 0 {
                try check(Array(noHalo.raster.pixels[p * 4..<p * 4 + 4]) == Array(operationSource.pixels[p * 4..<p * 4 + 4]),
                    "background correction changes exterior/protected RGBA")
            }
            try check(noHalo.mask.values[73 * hw + 178] == 0, "candidate object escapes bounded selection support")
            let foreign = 40 * hw + 70
            try check(Array(noHalo.raster.pixels[foreign * 4..<foreign * 4 + 4]) ==
                Array(operationSource.pixels[foreign * 4..<foreign * 4 + 4]),
                "unattached foreign candidate object enters outward matte")
            if operation == .add {
                let nearForeground = 73 * hw + 155
                try check(noHalo.mask.values[nearForeground] == 255 &&
                    Array(noHalo.raster.pixels[nearForeground * 4..<nearForeground * 4 + 3]) == handleRGB,
                    "connected Add foreground is clipped inside the already declared maximum support")
                try check(noHalo.mask.values[44 * hw + 152] == 0 && noHalo.mask.values[94 * hw + 152] == 0,
                    "Add adjacent support admits an isolated foreground island or weak tone drift")
                var alphaSource = operationSource
                alphaSource.pixels[nearForeground * 4 + 3] = 127
                let alphaAdded = try alphaSource.instructionComposite(image(haloCandidate, hw, hh), selection: haloSelection,
                    protection: handleProtection, operation: .add)
                try check(alphaAdded.raster.pixels[nearForeground * 4 + 3] == 127 &&
                    Array(alphaAdded.raster.pixels[nearForeground * 4..<nearForeground * 4 + 3]) == handleRGB,
                    "connected Add support changes source alpha or new foreground RGB")
            }
        }

        // A coherent larger studio cast must not make an Add rectangle around
        // the new people. Only paired unselected backdrop samples authorize
        // this correction; selected foreground, protection and alpha stay exact.
        do {
            var studio = [UInt8](repeating: 255, count: hw * hh * 4)
            let backdrop = [56, 117, 166], cast = [21, 30, 21]
            for y in 0..<hh { for x in 0..<hw {
                let p = y * hw + x, noise = (x + 3 * y) % 5 - 2
                for c in 0..<3 { studio[p * 4 + c] = UInt8(backdrop[c] + noise) }
            } }
            var studioSelection = ImageEditMask(width: hw, height: hh)
            var studioProtection = ImageEditMask(width: hw, height: hh)
            for y in 24..<hh { for x in 120..<hw { studioSelection.values[y * hw + x] = 255 } }
            for y in 0..<hh { for x in 0..<hw where y < 16 || x >= 35 && x < 90 && y >= 40 {
                studioProtection.values[y * hw + x] = 255
                if y >= 40 { for c in 0..<3 { studio[(y * hw + x) * 4 + c] = UInt8(180 + c * 10) } }
            } }
            var studioCandidate = studio
            for p in 0..<(hw * hh) where studioProtection.values[p] == 0 {
                for c in 0..<3 { studioCandidate[p * 4 + c] += UInt8(cast[c]) }
            }
            let subject: [UInt8] = [220, 50, 40]
            for y in 70..<hh { for x in 140..<190 {
                for c in 0..<3 { studioCandidate[(y * hw + x) * 4 + c] = subject[c] }
            } }
            let studioSource = try ImageEditRaster(image(studio, hw, hh))
            let added = try studioSource.instructionComposite(image(studioCandidate, hw, hh),
                selection: studioSelection, protection: studioProtection, operation: .add)
            try check(added.diagnostics.backgroundCorrectionRGB == [-21, -30, -21],
                      "coherent larger Add backdrop offset lacks paired exterior matching")
            for point in [(130, 40), (205, 90), (125, 150)] {
                let p = point.1 * hw + point.0
                try check(Array(added.raster.pixels[p * 4..<p * 4 + 4]) == Array(studio[p * 4..<p * 4 + 4]),
                          "Add imports a selected studio backdrop rectangle")
            }
            let foreground = 100 * hw + 160
            try check(Array(added.raster.pixels[foreground * 4..<foreground * 4 + 3]) == subject,
                      "larger Add backdrop match changes selected new foreground RGB")
            for p in added.mask.values.indices {
                try check(added.raster.pixels[p * 4 + 3] == studio[p * 4 + 3], "Add background match changes source alpha")
                if added.mask.values[p] == 0 || studioProtection.values[p] > 0 {
                    try check(Array(added.raster.pixels[p * 4..<p * 4 + 4]) == Array(studio[p * 4..<p * 4 + 4]),
                              "larger Add match changes protected or exterior RGBA")
                }
            }
            var corruptedStudio = studioSource
            for p in studioSelection.values.indices where studioSelection.values[p] > 0 {
                for c in 0..<3 { corruptedStudio.pixels[p * 4 + c] = UInt8((p * 31 + c * 47) % 256) }
            }
            let independent = try corruptedStudio.instructionComposite(image(studioCandidate, hw, hh),
                selection: studioSelection, protection: studioProtection, operation: .add)
            try check(independent.diagnostics.backgroundCorrectionRGB == added.diagnostics.backgroundCorrectionRGB
                && Array(independent.raster.pixels[foreground * 4..<foreground * 4 + 3]) == subject,
                "larger Add matching reads selected source object RGB")
            let replaced = try studioSource.instructionComposite(image(studioCandidate, hw, hh),
                selection: studioSelection, protection: studioProtection, operation: .replace)
            try check(replaced.diagnostics.backgroundCorrectionRGB == [0, 0, 0],
                      "Add backdrop allowance weakens the ordinary replacement bound")
            var inconsistent = studioCandidate
            for y in 0..<hh { for x in 0..<hw where studioProtection.values[y * hw + x] == 0
                && studioSelection.values[y * hw + x] == 0 {
                let p = y * hw + x
                inconsistent[p * 4 + 1] = UInt8(Int(studio[p * 4 + 1]) + 25 + (x + 3 * y) % 32)
            } }
            let refused = try studioSource.instructionComposite(image(inconsistent, hw, hh),
                selection: studioSelection, protection: studioProtection, operation: .add)
            try check(refused.diagnostics.backgroundCorrectionRGB == [0, 0, 0],
                      "incoherent larger Add backdrop residual is falsely matched")
        }

        do {
            // A large new subject occupies the entire near context ring. The
            // wider read-only ring proves a perfectly flat blue backdrop with
            // a coherent offset; neutral dark hair then closes within the
            // existing maximum write support, while blue shadows still fade.
            let bw = 512, bh = 384, blue: [UInt8] = [55,115,165,255], hair: [UInt8] = [10,12,15]
            var studio = try ImageEditRaster(image(Array(repeating: blue, count: bw * bh).flatMap { $0 }, bw, bh))
            var selected = ImageEditMask(width: bw, height: bh), protected = selected
            for y in 48..<bh { for x in 280..<bw { selected.values[y * bw + x] = 255 } }
            for y in 0..<48 { for x in 0..<bw { protected.values[y * bw + x] = 255 } }
            for y in 80..<bh { for x in 80..<180 { protected.values[y * bw + x] = 255 } }
            let foreground = 180 * bw + 247, alphaForeground = 185 * bw + 247, protectedForeground = 180 * bw + 246
            protected.values[protectedForeground] = 255; studio.pixels[alphaForeground * 4 + 3] = 127
            var candidate = studio
            for p in 0..<(bw * bh) {
                for c in 0..<3 { candidate.pixels[p * 4 + c] += [UInt8(8),12,6][c] }
                candidate.pixels[p * 4 + 3] = 255
            }
            for y in 80..<320 { for x in 245..<320 {
                for c in 0..<3 { candidate.pixels[(y * bw + x) * 4 + c] = hair[c] }
            } }
            for y in 338..<341 { for x in 245..<248 {
                for c in 0..<3 { candidate.pixels[(y * bw + x) * 4 + c] = hair[c] }
            } }
            for y in 360..<380 { for x in 245..<300 {
                for c in 0..<3 { candidate.pixels[(y * bw + x) * 4 + c] = blue[c] - 40 }
            } }
            for y in 351..<359 { for x in 245..<300 {
                for c in 0..<3 { candidate.pixels[(y * bw + x) * 4 + c] = UInt8((Double(blue[c]) * 0.55).rounded()) }
            } }
            let added = try studio.instructionComposite(candidate.image(), selection: selected, protection: protected, operation: .add)
            try check(added.diagnostics.backgroundCorrectionRGB == [-8,-12,-6],
                      "Add fails a coherent flat wider backdrop when the near ring is occluded")
            try check(added.mask.values[foreground] == 255 &&
                Array(added.raster.pixels[foreground * 4..<foreground * 4 + 3]) == hair,
                "connected neutral dark Add foreground fades against a proven colored backdrop")
            try check(added.raster.pixels[alphaForeground * 4 + 3] == 127 &&
                Array(added.raster.pixels[alphaForeground * 4..<alphaForeground * 4 + 3]) == hair,
                "neutral Add foreground changes source alpha or candidate RGB")
            try check(added.mask.values[339 * bw + 246] == 0,
                      "wider backdrop proof admits isolated neutral dark noise")
            try check(added.mask.values[370 * bw + 255] < 255 && added.mask.values[370 * bw + 246] == 0,
                      "neutral dark Add promotion makes a same-chroma diffuse blue shadow opaque")
            try check(added.mask.values[354 * bw + 255] < 255 && added.mask.values[354 * bw + 246] == 0,
                      "neutral dark Add promotion mistakes a multiplicative blue shadow for neutral hair")
            for p in added.mask.values.indices {
                try check(added.raster.pixels[p * 4 + 3] == studio.pixels[p * 4 + 3], "wider Add proof changes source alpha")
                if protected.values[p] > 0 || added.mask.values[p] == 0 {
                    try check(Array(added.raster.pixels[p * 4..<p * 4 + 4]) == Array(studio.pixels[p * 4..<p * 4 + 4]),
                              "wider Add proof changes protected or exterior RGBA")
                }
            }
            var inconsistent = candidate
            for y in 0..<bh { for x in 0..<bw where selected.values[y * bw + x] == 0 && protected.values[y * bw + x] == 0 {
                let p = y * bw + x
                if candidate.pixels[p * 4] != hair[0] {
                    inconsistent.pixels[p * 4 + 1] = UInt8(115 + (x + 3 * y) % 32)
                }
            } }
            let refused = try studio.instructionComposite(inconsistent.image(), selection: selected, protection: protected, operation: .add)
            try check(refused.diagnostics.backgroundCorrectionRGB == [0,0,0],
                      "flat wider Add backdrop accepts incoherent paired residuals")
        }

        // Complex scenery gives no single backdrop median. A rectangle-shaped
        // red tint remains background even when connected to the recolored
        // garment; replacement uses the same conservative unknown-matte rule.
        var scenery = [UInt8](repeating: 255, count: hw * hh * 4)
        for y in 0..<hh { for x in 0..<hw {
            let p = y * hw + x
            scenery[p * 4] = UInt8(40 + (x * 11 + y * 3) % 160)
            scenery[p * 4 + 1] = UInt8(45 + (x * 7 + y * 9) % 140)
            scenery[p * 4 + 2] = UInt8(35 + (x * 3 + y * 13) % 150)
        } }
        var tintedScenery = scenery
        for y in 35..<125 { for x in 55..<155 {
            let p = y * hw + x
            tintedScenery[p * 4] = UInt8(min(255, Int(scenery[p * 4]) + 65))
            tintedScenery[p * 4 + 1] = UInt8(max(0, Int(scenery[p * 4 + 1]) - 30))
        } }
        for p in haloSelection.values.indices where haloSelection.values[p] > 0 {
            for c in 0..<3 { tintedScenery[p * 4 + c] = handleRGB[c] }
        }
        let complexSource = try ImageEditRaster(image(scenery, hw, hh))
        for operation in [ImageEditOperation.modify, .replace] {
            let bounded = try complexSource.instructionComposite(image(tintedScenery, hw, hh), selection: haloSelection,
                protection: handleProtection, operation: operation)
            try check(bounded.diagnostics.backgroundMatchedPixels == 0 && bounded.diagnostics.haloSuppressedPixels > 0,
                "complex-scene tint wrongly treated as a measured background")
            for y in 0..<hh { for x in 0..<hw {
                let p = y * hw + x
                if x < 78 || x > 121 || y < 58 || y > 101 || handleProtection.values[p] > 0 {
                    try check(Array(bounded.raster.pixels[p * 4..<p * 4 + 4]) == Array(scenery[p * 4..<p * 4 + 4]),
                        "connected smooth tint field escapes bounded object matte")
                }
                try check(bounded.raster.pixels[p * 4 + 3] == scenery[p * 4 + 3], "bounded object matte changes source alpha")
            } }
        }
        var flatTint = background
        for p in 0..<(w * h) {
            flatTint[p * 4] = 170; flatTint[p * 4 + 1] = 70; flatTint[p * 4 + 2] = 50
        }
        for operation in [ImageEditOperation.modify, .replace] {
            let uniform = try flatSource.instructionComposite(image(flatTint, w, h), selection: selection,
                protection: ImageEditMask(width: w, height: h), operation: operation)
            for p in uniform.mask.values.indices where selection.values[p] == 0 {
                try check(Array(uniform.raster.pixels[p * 4..<p * 4 + 4]) ==
                    Array(background[p * 4..<p * 4 + 4]), "uniform tint field is mistaken for a connected foreground")
            }
        }

        // Protected, unchanged hair/skin can attest a real garment boundary
        // without granting any permission to rewrite those protected pixels.
        var collarSource = background, collarCandidate = background
        for p in 0..<(w * h) { for c in 0..<3 { collarSource[p * 4 + c] = 160; collarCandidate[p * 4 + c] = 160 } }
        var collarProtection = ImageEditMask(width: w, height: h)
        for p in collarProtection.values.indices where selection.values[p] == 0 { collarProtection.values[p] = 255 }
        for y in 42..<88 { for x in 62..<108 {
            for c in 0..<3 { collarSource[(y * w + x) * 4 + c] = 20; collarCandidate[(y * w + x) * 4 + c] = 230 }
        } }
        for y in 63..<67 { for x in 108..<113 {
            let p = y * w + x; collarProtection.values[p] = 0
            for c in 0..<3 { collarSource[p * 4 + c] = 20; collarCandidate[p * 4 + c] = 230 }
        } }
        for c in 0..<3 {
            collarSource[(65 * w + 112) * 4 + c] = 70
            collarCandidate[(65 * w + 112) * 4 + c] = 255
        }
        let collar = try ImageEditRaster(image(collarSource, w, h)).instructionComposite(image(collarCandidate, w, h),
            selection: selection, protection: collarProtection, operation: .modify)
        for y in 63..<67 { for x in 108..<113 {
            try check(collar.raster.pixels[(y * w + x) * 4] == (x == 112 && y == 65 ? 255 : 230),
                "unchanged protected hair/skin cannot attest the adjacent true garment contour")
        } }
        for p in collarProtection.values.indices where collarProtection.values[p] > 0 {
            try check(Array(collar.raster.pixels[p * 4..<p * 4 + 4]) == Array(collarSource[p * 4..<p * 4 + 4]),
                "protected backdrop contour evidence changes its donor RGBA")
        }

        // A mismatched fill on a provably repeated background can continue the
        // source texture. The old object/other protected object never supplies
        // a donor. A matching candidate does not invoke texture reconstruction.
        let tw = 360, th = 260
        var periodic = [UInt8](repeating: 255, count: tw * th * 4)
        for y in 0..<th { for x in 0..<tw {
            for c in 0..<3 { periodic[(y * tw + x) * 4 + c] = UInt8(96 + (x + 3 * y) % 9) }
        } }
        var oldTextureObject = periodic, wrongTexture = periodic
        var textureSelection = ImageEditMask(width: tw, height: th)
        for y in 95..<130 { for x in 210..<250 {
            let p = y * tw + x; textureSelection.values[p] = 255
            for c in 0..<3 { oldTextureObject[p * 4 + c] = 20 }
        } }
        for p in 0..<(tw * th) { for c in 0..<3 { wrongTexture[p * 4 + c] += 38 } }
        var otherObject = ImageEditMask(width: tw, height: th)
        for y in 175..<200 { for x in 60..<95 {
            let p = y * tw + x; otherObject.values[p] = 1
            for c in 0..<3 { oldTextureObject[p * 4 + c] = 230 }
        } }
        let textureSource = try ImageEditRaster(image(oldTextureObject, tw, th))
        let continued = try textureSource.instructionComposite(image(wrongTexture, tw, th), selection: textureSelection,
            protection: otherObject, operation: .remove)
        try check(continued.diagnostics.textureMatchedPixels > 0 && continued.diagnostics.textureMatchMeanAbsoluteDifference <= 1.75,
            "strong repeated background texture is not matched")
        for p in textureSelection.values.indices where textureSelection.values[p] > 0 {
            for c in 0..<3 { try check(continued.raster.pixels[p * 4 + c] == periodic[p * 4 + c], "texture donor changes phase or restores old object") }
        }
        for p in otherObject.values.indices where otherObject.values[p] > 0 {
            try check(Array(continued.raster.pixels[p * 4..<p * 4 + 4]) == Array(oldTextureObject[p * 4..<p * 4 + 4]),
                "texture continuation changes protected other object")
        }
        let matchingTexture = try textureSource.instructionComposite(image(periodic, tw, th), selection: textureSelection,
            protection: otherObject, operation: .remove)
        try check(matchingTexture.diagnostics.textureMatchedPixels == 0, "matching removal background is unnecessarily reconstructed")

        // Exact geometry and real model translation are separate. Identity
        // candidates keep every viewport byte; only strong unmasked evidence
        // permits a small correction. Selected-source RGB cannot influence it.
        let fw = 173, fh = 109
        var pattern = [UInt8](repeating: 255, count: fw * fh * 4)
        for y in 0..<fh { for x in 0..<fw {
            let p = (y * fw + x) * 4
            pattern[p] = UInt8((x * 11 + y * 5) % 225)
            pattern[p + 1] = UInt8((x * 3 + y * 13) % 230)
            pattern[p + 2] = UInt8((x * 5 + y * 7) % 235)
        } }
        let geometrySource = try ImageEditRaster(image(pattern, fw, fh))
        var geometryMask = ImageEditMask(width: fw, height: fh)
        for y in 40..<70 { for x in 60..<100 { geometryMask.values[y * fw + x] = 255 } }
        let prepared = try ImageEditPreparedContext(source: geometrySource, generationMask: geometryMask,
            operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
        let identity = try prepared.instructionViewportCandidate(prepared.reference.image())
        let bounds = prepared.instructionContentBounds!
        let expected = try prepared.reference.image().cropping(to: CGRect(x: bounds[0], y: bounds[1], width: bounds[2], height: bounds[3]))!
        try check(try ImageEditRaster(identity.image).pixels == ImageEditRaster(expected).pixels &&
            identity.translationX == 0 && identity.translationY == 0 && identity.exteriorMeanAbsoluteDifferenceAfter == 0,
            "identity viewport is not pixel exact")
        var translated = prepared.reference
        let dx = 6, dy = 5
        for y in 0..<translated.height { for x in 0..<translated.width {
            let sx = max(0, min(translated.width - 1, x - dx)), sy = max(0, min(translated.height - 1, y - dy))
            for c in 0..<4 { translated.pixels[(y * translated.width + x) * 4 + c] = prepared.reference.pixels[(sy * translated.width + sx) * 4 + c] }
        } }
        let registered = try prepared.instructionViewportCandidate(translated.image())
        try check(registered.translationX == Double(dx) && registered.translationY == Double(dy) &&
            registered.exteriorMeanAbsoluteDifferenceAfter == 0 && registered.exteriorMeanAbsoluteDifferenceBefore > 10,
            "bounded registration fails independently translated unmasked fiducials")
        var corrupt = geometrySource
        for p in geometryMask.values.indices where geometryMask.values[p] > 0 {
            for c in 0..<3 { corrupt.pixels[p * 4 + c] = UInt8((p * 43 + c * 31) % 256) }
        }
        let corruptPrepared = try ImageEditPreparedContext(source: corrupt, generationMask: geometryMask,
            operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
        let corruptRegistration = try corruptPrepared.instructionViewportCandidate(translated.image())
        try check(corruptRegistration.translationX == registered.translationX && corruptRegistration.translationY == registered.translationY,
            "registration reads selected source content")
        // Independently snap the decoded canvas to dimensions that do not
        // divide the conditioning canvas. Sentinel padding at fractional
        // viewport edges must never enter any output corner or channel.
        let constant = try ImageEditRaster(image(Array(repeating: [UInt8(91), 74, 55, 255], count: fw * fh).flatMap { $0 }, fw, fh))
        let constantPreparation = try ImageEditPreparedContext(source: constant, generationMask: geometryMask,
            operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
        let cb = constantPreparation.instructionContentBounds!
        let aw = constantPreparation.renderWidth - 17, ah = constantPreparation.renderHeight - 13
        let asx = Double(aw) / Double(constantPreparation.renderWidth)
        let asy = Double(ah) / Double(constantPreparation.renderHeight)
        var actual = [UInt8](repeating: 233, count: aw * ah * 4)
        for y in Int(ceil(Double(cb[1]) * asy - 0.5))..<Int(ceil(Double(cb[1] + cb[3]) * asy - 0.5)) {
            for x in Int(ceil(Double(cb[0]) * asx - 0.5))..<Int(ceil(Double(cb[0] + cb[2]) * asx - 0.5)) {
                for c in 0..<4 { actual[(y * aw + x) * 4 + c] = [UInt8(91), 74, 55, 255][c] }
            }
        }
        let fractional = try ImageEditRaster(constantPreparation.compositingCandidate(image(actual, aw, ah)))
        for p in 0..<(fractional.width * fractional.height) {
            try check(Array(fractional.pixels[p * 4..<p * 4 + 4]) == [91, 74, 55, 255],
                "fractional actual-engine viewport leaks padding into unboxed candidate")
        }
        // A strand matte remains soft and local; it never becomes a broad,
        // opaque garment dilation, and source alpha/protection remain exact.
        var hairMatte = ImageEditMask(width: w, height: h)
        hairMatte.values[50 * w + 70] = 64
        hairMatte.values[51 * w + 70] = 255
        hairMatte.values[60 * w + 80] = 128
        // Even a supplied matte can contain a selected transparent pixel.
        // Preserve its hidden RGB exactly and retain fractional edit coverage
        // independently of a visible source pixel's own partial alpha.
        let hiddenPixel = 52 * w + 70, translucentPixel = 53 * w + 70
        hairMatte.values[hiddenPixel] = 192
        hairMatte.values[translucentPixel] = 80
        var hairSource = source
        for (pixel, alpha) in [(hiddenPixel, UInt8(0)), (translucentPixel, UInt8(93))] {
            for c in 0..<3 { hairSource.pixels[pixel * 4 + c] = [UInt8(37), 81, 123][c] }
            hairSource.pixels[pixel * 4 + 3] = alpha
        }
        let hair = try hairSource.instructionComposite(candidate, selection: selection,
            protection: protection, operation: .modify, recolorMatte: hairMatte)
        try check(hair.mask.values[50 * w + 70] == 64 && hair.mask.values[51 * w + 70] == 255 &&
            hair.mask.values[60 * w + 80] == 0 && hair.mask.values[hiddenPixel] == 0
            && hair.mask.values[translucentPixel] == 80 && hair.diagnostics.dilationPixels == 0,
            "hair strand coverage is binarized, dilated or ignores protection")
        for p in hair.mask.values.indices where hair.mask.values[p] == 0 {
            try check(Array(hair.raster.pixels[p * 4..<p * 4 + 4]) == Array(hairSource.pixels[p * 4..<p * 4 + 4]),
                "hair recolor loses exact skin/background/source alpha")
        }
        for p in hair.mask.values.indices {
            try check(hair.raster.pixels[p * 4 + 3] == hairSource.pixels[p * 4 + 3],
                "hair instruction composite changes source image alpha")
        }
        for c in 0..<3 {
            let expected = UInt8((Double(hairSource.pixels[translucentPixel * 4 + c]) * (1 - 80.0 / 255)
                + Double(editedBytes[translucentPixel * 4 + c]) * (80.0 / 255)).rounded())
            try check(hair.raster.pixels[translucentPixel * 4 + c] == expected,
                "hair instruction composite confuses fractional selection with source image alpha")
        }
        do { _ = try source.instructionComposite(candidate, selection: ImageEditMask(width: w, height: h),
            protection: protection, operation: .modify); throw NSError(domain: "empty instruction mask accepted", code: 1) }
        catch ImageEditError.emptyMask {}
        print("PASS: instruction alpha composite preserves folds/core/handles, rejects background halos, continues verified texture, preserves protection/exterior/alpha, scaled support, connected outlines, measured tone and exact registered viewport")
    }

    /// Material treats the explicit garment selection as its complete domain.
    /// Filling an unselected sleeve by RGB continuation would also admit
    /// similarly coloured trousers in a photograph, so full sleeve coverage
    /// must come from the visible selection. These checks keep full-garment
    /// coverage and the Replace shape allowance while requiring exact
    /// protection even when adjacent garments have equal RGB.
    static func instructionSourceObjectChecks() throws {
        let w = 240, h = 192
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        var selection = ImageEditMask(width: w, height: h)
        let pink: [UInt8] = [225, 90, 150]
        for p in 0..<(w * h) { for c in 0..<3 { bytes[p * 4 + c] = 65 } }
        for y in 40..<104 { for x in 60..<145 {
            let p = y * w + x
            let fabric = UInt8(218 + (y % 7))
            for c in 0..<3 { bytes[p * 4 + c] = fabric }
            selection.values[p] = 255
        } }
        // The visible selection covers the entire white sleeve.
        // Grey pants touch its lower edge; skin touches its upper edge.
        for y in 104..<150 { for x in 60..<145 {
            for c in 0..<3 { bytes[(y * w + x) * 4 + c] = UInt8(125 + y % 7) }
        } }
        for y in 28..<40 { for x in 75..<110 {
            let p = (y * w + x) * 4
            bytes[p] = 224; bytes[p + 1] = 166; bytes[p + 2] = 139
        } }
        var candidate = bytes
        for y in 28..<150 { for x in 60..<145 {
            for c in 0..<3 { candidate[(y * w + x) * 4 + c] = pink[c] }
        } }
        var protection = ImageEditMask(width: w, height: h)
        protection.values[72 * w + 140] = 255
        let source = try ImageEditRaster(image(bytes, w, h))
        let restricted = try source.instructionComposite(image(candidate, w, h), selection: selection,
            protection: protection, operation: .modify, restrictToSourceObject: true)
        for p in selection.values.indices {
            let x = p % w, y = p / w
            if protection.values[p] > 0 || y < 40 || y >= 104 || x < 60 || x >= 145 {
                try check(Array(restricted.raster.pixels[p * 4..<p * 4 + 4]) == Array(bytes[p * 4..<p * 4 + 4]),
                    "material candidate crossed an original garment/skin/background boundary")
            } else {
                try check(Array(restricted.raster.pixels[p * 4..<p * 4 + 3]) == pink,
                    "Material left part of the explicitly selected white sleeve unchanged")
            }
        }
        let pants = 106 * w + 90
        try check(restricted.mask.values[pants] == 0 && restricted.raster.pixels[pants * 4] == bytes[pants * 4],
            "source-object gate left adjacent pants in the opaque support")
        let preview = try selection.instructionSourceObjectBlend(source: source, protection: protection)
        try check(preview.values == restricted.mask.values,
            "source-object preview and final alpha differ")
        try check(restricted.diagnostics.dilationPixels == 0 && restricted.diagnostics.featherPixels == 0,
            "Material diagnostics claim growth beyond its explicit selected coverage")
        // A gradual 45-level same-fabric fold is retained, while a touching
        // similar-grey neighbour separated by a 25-level edge is refused.
        var shaded = bytes
        for y in 40..<104 { for x in 125..<145 {
            let value = UInt8(220 - (x - 125) * 2)
            for c in 0..<3 { shaded[(y * w + x) * 4 + c] = value }
        } }
        for y in 104..<150 { for x in 60..<125 {
            for c in 0..<3 { shaded[(y * w + x) * 4 + c] = 193 }
        } }
        let shadedSource = try ImageEditRaster(image(shaded, w, h))
        let shadedResult = try shadedSource.instructionComposite(image(candidate, w, h), selection: selection,
            protection: protection, operation: .modify, restrictToSourceObject: true)
        for (x, y) in [(139, 70), (142, 81)] {
            try check(Array(shadedResult.raster.pixels[(y * w + x) * 4..<(y * w + x) * 4 + 3]) == pink,
                "Material lost selected gradual same-fabric shading")
        }
        try check(shadedResult.mask.values[pants] == 0 && shadedResult.raster.pixels[pants * 4] == 193,
            "material continuation crossed the edge of a similarly coloured neighbour")
        // Deliberately adversarial low-contrast seam: an RGB continuation with
        // <=14 local and <=56 seed tolerance would cross this shirt/trouser boundary.
        var touching = bytes
        for y in 104..<150 { for x in 60..<145 {
            for c in 0..<3 { touching[(y * w + x) * 4 + c] = 222 }
        } }
        let touchingSource = try ImageEditRaster(image(touching, w, h))
        var partial = selection
        for y in 40..<104 { for x in 125..<145 { partial.values[y * w + x] = 0 } }
        // A supplied soft edge is coverage, not an opaque seed to dilate.
        let softPixel = 70 * w + 124
        partial.values[softPixel] = 96
        let partialResult = try touchingSource.instructionComposite(image(candidate, w, h), selection: partial,
            protection: protection, operation: .modify, restrictToSourceObject: true)
        let partialPreview = try partial.instructionSourceObjectBlend(source: touchingSource,
            protection: protection)
        try check(partialPreview.values == partialResult.mask.values,
            "Material preview and final mask differ for a partial soft selection")
        for p in partial.values.indices {
            if partial.values[p] == 0 || protection.values[p] > 0 {
                try check(partialResult.mask.values[p] == 0
                    && Array(partialResult.raster.pixels[p * 4..<p * 4 + 4]) == Array(touching[p * 4..<p * 4 + 4]),
                    "Material expands explicit selection into same-colour sleeve, trousers, skin or background")
            } else {
                try check(partialResult.mask.values[p] == partial.values[p],
                    "Material replaces partial selection alpha with opaque coverage")
                let alpha = Double(partial.values[p]) / 255
                for c in 0..<3 {
                    let expected = UInt8((Double(touching[p * 4 + c]) * (1 - alpha) + Double(pink[c]) * alpha).rounded())
                    try check(partialResult.raster.pixels[p * 4 + c] == expected,
                        "Material does not honor the exact selected soft coverage")
                }
            }
        }
        var transparentSource = touchingSource
        for p in partial.values.indices { transparentSource.pixels[p * 4 + 3] = UInt8((p * 17) % 256) }
        let transparentResult = try transparentSource.instructionComposite(image(candidate, w, h), selection: partial,
            protection: protection, operation: .modify, restrictToSourceObject: true)
        for p in partial.values.indices {
            try check(transparentResult.raster.pixels[p * 4 + 3] == transparentSource.pixels[p * 4 + 3],
                "Material alters the original image alpha")
            if partial.values[p] == 0 || protection.values[p] > 0 || transparentSource.pixels[p * 4 + 3] == 0 {
                try check(transparentResult.mask.values[p] == 0
                    && Array(transparentResult.raster.pixels[p * 4..<p * 4 + 4]) == Array(transparentSource.pixels[p * 4..<p * 4 + 4]),
                    "Material changes exterior, protected or transparent source RGBA")
            }
        }
        // Replace must retain a different silhouette while erasing the source
        // silhouette where the generated background is now visible. The
        // Material source gate must never constrain replacement geometry.
        var replacement = bytes
        for y in 40..<104 { for x in 60..<145 {
            for c in 0..<3 { replacement[(y * w + x) * 4 + c] = 65 }
        } }
        for y in 55..<126 { for x in 82..<150 {
            for c in 0..<3 { replacement[(y * w + x) * 4 + c] = pink[c] }
        } }
        let changedShape = try source.instructionComposite(image(replacement, w, h), selection: selection,
            protection: protection, operation: .replace, restrictToSourceObject: true)
        for (x, y) in [(70, 50), (70, 98)] {
            try check(changedShape.raster.pixels[(y * w + x) * 4] == 65,
                "Replace retained an old extremity outside the replacement outline")
        }
        for (x, y) in [(139, 80), (100, 120)] {
            try check(Array(changedShape.raster.pixels[(y * w + x) * 4..<(y * w + x) * 4 + 3]) == pink,
                "Replace squeezed its new shape into the original source-object silhouette")
        }
        print("PASS: explicit Material coverage, zero same-colour pants/skin/background spill, preserved soft alpha, replacement shape union")
    }

    static func instructionReplaceFallbackCoverageChecks() throws {
        let w = 256, h = 192
        var selection = ImageEditMask(width: w, height: h)
        for y in 60..<100 { for x in 80..<120 { selection.values[y * w + x] = 255 } }
        var protection = ImageEditMask(width: w, height: h)
        for y in 68..<73 { for x in 141..<146 { protection.values[y * w + x] = 255 } }
        let bound = selection.instructionContextSupport(operation: .replace)
        var maximumContinuation = selection
        maximumContinuation.values = [UInt8](repeating: 255, count: w * h)
        for softness in [0, 12, 32] {
            let fallback = selection.replacementInstructionRegion(softness: softness, protection: protection)
            let permitted = selection.instructionBlend(protection: protection, operation: .replace,
                softness: softness, continuation: maximumContinuation)
            for p in selection.values.indices {
                try check(permitted.values[p] == 0 || fallback.values[p] == 255,
                    "masked Replace denoising clips geometry permitted by the final compositor")
                try check(fallback.values[p] == 0 || bound.values[p] > 0,
                    "masked Replace denoising exceeds the bounded context support")
                try check(protection.values[p] == 0 || fallback.values[p] == 0,
                    "masked Replace denoising crosses explicit protection")
            }
        }
        let extendedLeg = 82 * w + 159
        let fallback = selection.replacementInstructionRegion(softness: 12, protection: protection)
        try check(fallback.values[extendedLeg] == 255,
            "Replace fallback still confines new anatomy to the small old-object dilation")
        print("PASS: masked Replace covers bounded new geometry and respects protection")
    }

    /// These regression fixtures deliberately use detailed scenery, where a
    /// single backdrop colour cannot establish the replacement silhouette.
    /// They guard against truncating the new object or punching a matching
    /// patch out of its interior after an opaque support was displayed there.
    static func instructionCompositeRegressionChecks() throws {
        let w = 256, h = 192
        var scenery = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let p = (y * w + x) * 4
            scenery[p] = UInt8(40 + (x * 17 + y * 7) % 160)
            scenery[p + 1] = UInt8(35 + (x * 11 + y * 19) % 165)
            scenery[p + 2] = UInt8(45 + (x * 23 + y * 5) % 150)
        } }
        var selection = ImageEditMask(width: w, height: h)
        let protection = ImageEditMask(width: w, height: h)
        for y in 56..<112 { for x in 76..<128 { selection.values[y * w + x] = 255 } }
        let object: [UInt8] = [18, 46, 225]
        var sourceBytes = scenery, candidate = scenery
        for y in 68..<100 { for x in 88..<164 {
            for c in 0..<3 { candidate[(y * w + x) * 4 + c] = object[c] }
        } }
        // This low-difference patch is enclosed by the same generated blue
        // surface. A per-pixel difference threshold would restore a hole here.
        for y in 80..<85 { for x in 104..<109 {
            for c in 0..<3 { sourceBytes[(y * w + x) * 4 + c] = object[c] + 4 }
        } }
        // The continuation itself can enclose a low-difference region beyond
        // the raw selection; it needs the same uninterrupted candidate alpha.
        for y in 79..<86 { for x in 143..<149 {
            for c in 0..<3 { sourceBytes[(y * w + x) * 4 + c] = object[c] + 4 }
        } }
        // A coherent surface may also contain a weak-difference strip that
        // touches its silhouette. Exterior flood-fill alone must not restore
        // this original-colour strip through the new object. Its 12px width
        // deliberately exceeds a small morphological closing radius.
        for y in 68..<100 { for x in 116..<128 {
            for c in 0..<3 { sourceBytes[(y * w + x) * 4 + c] = object[c] + 4 }
        } }
        let source = try ImageEditRaster(image(sourceBytes, w, h))
        var failures = [String]()
        func regression(_ condition: Bool, _ name: String, _ detail: String) {
            print("\(condition ? "PASS" : "FAIL"): composite context \(name): \(detail)")
            if !condition { failures.append(name) }
        }
        for operation in [ImageEditOperation.replace, .modify, .add] {
            let result = try source.instructionComposite(image(candidate, w, h), selection: selection,
                protection: protection, operation: operation)
            let baseline = selection.instructionBlend(protection: protection, operation: operation)
            let missing = zip(baseline.values, result.mask.values).filter { $0 == 255 && $1 < 255 }.count
            regression(missing == 0, "displayed-support-\(operation.rawValue)",
                "opaque displayed pixels reduced by final alpha: \(missing)")
            let beyondRawEdge = 84 * w + 139
            regression(result.mask.values[beyondRawEdge] == 255 &&
                Array(result.raster.pixels[beyondRawEdge * 4..<beyondRawEdge * 4 + 3]) == object,
                "raw-edge-truncation-\(operation.rawValue)",
                "new object 12 px beyond raw selection has alpha \(result.mask.values[beyondRawEdge])")
            let grownObject = 84 * w + 159
            regression(result.mask.values[grownObject] == 255 &&
                Array(result.raster.pixels[grownObject * 4..<grownObject * 4 + 3]) == object,
                "bounded-growth-\(operation.rawValue)",
                "connected object beyond the original feather has alpha \(result.mask.values[grownObject])")
            let containedRisk = result.boundaryRisk
            regression(!containedRisk, "contained-object-warning-\(operation.rawValue)",
                "object that fits bounded growth does not warn: \(containedRisk)")
            let hole = 82 * w + 106
            regression(result.mask.values[hole] == 255 &&
                Array(result.raster.pixels[hole * 4..<hole * 4 + 3]) == object,
                "coherent-object-hole-\(operation.rawValue)",
                "enclosed low-difference surface has alpha \(result.mask.values[hole])")
            let outerHole = 82 * w + 146
            regression(result.mask.values[outerHole] == 255 &&
                Array(result.raster.pixels[outerHole * 4..<outerHole * 4 + 3]) == object,
                "continuation-hole-\(operation.rawValue)",
                "enclosed continuation surface has alpha \(result.mask.values[outerHole])")
            var objectDifferences = 0
            for y in 68..<100 { for x in 88..<164 {
                let p = y * w + x
                if result.mask.values[p] != 255 ||
                    Array(result.raster.pixels[p * 4..<p * 4 + 3]) != object { objectDifferences += 1 }
            } }
            regression(objectDifferences == 0, "coherent-object-strips-\(operation.rawValue)",
                "coherent generated surface differs at \(objectDifferences) pixels")
            var exteriorExact = true, alphaExact = true
            for p in result.mask.values.indices {
                alphaExact = alphaExact && result.raster.pixels[p * 4 + 3] == source.pixels[p * 4 + 3]
                if result.mask.values[p] == 0 {
                    exteriorExact = exteriorExact && Array(result.raster.pixels[p * 4..<p * 4 + 4]) ==
                        Array(source.pixels[p * 4..<p * 4 + 4])
                }
            }
            regression(exteriorExact && alphaExact, "exterior-preservation-\(operation.rawValue)",
                "zero-support RGBA and source alpha remain byte-identical")
            // Recompute the preview independently through the shared support
            // function, using only the attested continuation returned by the
            // compositor. The UI must display exactly this final alpha.
            let previewSupport = selection.instructionBlend(protection: protection,
                operation: operation, continuation: result.continuationMask)
            let preview = try ImageEditRaster(previewSupport.displayImage())
            let previewDifference = result.mask.values.indices.filter {
                preview.pixels[$0 * 4 + 3] != result.mask.values[$0]
            }.count
            regression(previewDifference == 0, "preview-final-\(operation.rawValue)",
                "displayed preview alpha differs at \(previewDifference) pixels")
        }

        var staircase = ImageEditMask(width: w, height: h)
        var stairCandidate = scenery
        for y in 58..<116 { for x in 70..<(106 + (y - 58) / 6 * 3) {
            staircase.values[y * w + x] = 255
            for c in 0..<3 { stairCandidate[(y * w + x) * 4 + c] = object[c] }
        } }
        let stairSource = try ImageEditRaster(image(scenery, w, h))
        let stairs = try stairSource.instructionComposite(image(stairCandidate, w, h), selection: staircase,
            protection: protection, operation: .replace)
        var maximumStep = 0
        for y in 0..<h { for x in 0..<w {
            let p = y * w + x, a = Int(stairs.mask.values[p])
            if x + 1 < w { maximumStep = max(maximumStep, abs(a - Int(stairs.mask.values[p + 1]))) }
            if y + 1 < h { maximumStep = max(maximumStep, abs(a - Int(stairs.mask.values[p + w]))) }
        } }
        regression(maximumStep <= 64 && stairs.mask.values.contains { $0 > 0 && $0 < 255 },
            "full-resolution-feather", "maximum horizontal/vertical alpha step: \(maximumStep)")

        var longObject = scenery
        for y in 76..<92 { for x in 100..<232 {
            for c in 0..<3 { longObject[(y * w + x) * 4 + c] = object[c] }
        } }
        for operation in [ImageEditOperation.replace, .add] {
            let bounded = try stairSource.instructionComposite(image(longObject, w, h), selection: selection,
                protection: protection, operation: operation)
            let boundaryRisk = bounded.boundaryRisk
            regression(boundaryRisk && bounded.mask.values[84 * w + 224] == 0,
                "bounded-continuation-warning-\(operation.rawValue)",
                "long connected object warns without escaping the bounded support: \(boundaryRisk)")
        }
        // The bounded support can cover every pixel of a small image, leaving
        // no far-ring samples. Erased old foreground must still not become a
        // seed that floods the matching backdrop or admits an unrelated island.
        let smallSide = 128
        var smallSource = [UInt8](repeating: 255, count: smallSide * smallSide * 4)
        for p in 0..<(smallSide * smallSide) {
            for c in 0..<3 { smallSource[p * 4 + c] = 100 }
        }
        var smallCandidate = smallSource
        var smallSelection = ImageEditMask(width: smallSide, height: smallSide)
        for y in 40..<88 { for x in 40..<88 {
            let p = y * smallSide + x; smallSelection.values[p] = 255
            for c in 0..<3 { smallSource[p * 4 + c] = 200 }
        } }
        for y in 48..<80 { for x in 48..<80 {
            for c in 0..<3 { smallCandidate[(y * smallSide + x) * 4 + c] = object[c] }
        } }
        for y in 62..<66 { for x in 104..<108 {
            smallCandidate[(y * smallSide + x) * 4] = 230
            smallCandidate[(y * smallSide + x) * 4 + 1] = 20
            smallCandidate[(y * smallSide + x) * 4 + 2] = 30
        } }
        let small = try ImageEditRaster(image(smallSource, smallSide, smallSide)).instructionComposite(
            image(smallCandidate, smallSide, smallSide), selection: smallSelection,
            protection: ImageEditMask(width: smallSide, height: smallSide), operation: .replace)
        let smallRisk = small.boundaryRisk
        let foreignPixel = (64 * smallSide + 106) * 4
        regression(!smallRisk && Array(small.raster.pixels[foreignPixel..<foreignPixel + 4]) ==
            Array(smallSource[foreignPixel..<foreignPixel + 4]),
            "small-frame-contained-object", "no far-ring context: risk=\(smallRisk), foreign RGB=\(Array(small.raster.pixels[foreignPixel..<foreignPixel + 3]))")
        try check(failures.isEmpty, "composite context regressions: " + failures.joined(separator: ", "))
    }

    /// A connected overflow is not necessarily a visible cut. Warning
    /// evidence must survive the actual final feather over a meaningful arc.
    static func instructionBoundaryWarningChecks() throws {
        let w = 256, h = 192
        var pixels = [UInt8](repeating: 100, count: w * h * 4)
        for p in 0..<(w * h) { pixels[p * 4 + 3] = 255 }
        let source = try ImageEditRaster(image(pixels, w, h))
        var selection = ImageEditMask(width: w, height: h)
        for y in 56..<112 { for x in 76..<128 { selection.values[y * w + x] = 255 } }
        let protection = ImageEditMask(width: w, height: h)
        var failures = [String]()
        func verify(_ candidate: [UInt8], expected: Bool, _ name: String, on raster: ImageEditRaster? = nil) throws {
            let result = try (raster ?? source).instructionComposite(image(candidate, w, h), selection: selection,
                protection: protection, operation: .replace)
            let passed = result.boundaryRisk == expected
            print("\(passed ? "PASS" : "FAIL"): boundary \(name): warning=\(result.boundaryRisk), expected=\(expected)")
            if !passed { failures.append(name) }
        }
        let blue: [UInt8] = [20, 45, 220]
        var weak = pixels
        for y in 72..<96 { for x in 100..<232 {
            let rgb = x < 150 ? blue : [UInt8](repeating: 136, count: 3)
            for c in 0..<3 { weak[(y * w + x) * 4 + c] = rgb[c] }
        } }
        try verify(weak, expected: false, "weak-connected-overflow")
        var speck = weak
        for y in 80..<83 { for x in 174..<179 {
            for c in 0..<3 { speck[(y * w + x) * 4 + c] = blue[c] }
        } }
        try verify(speck, expected: false, "isolated-strong-texture")
        var naturalEnd = pixels
        for y in 72..<96 { for x in 100..<170 {
            for c in 0..<3 { naturalEnd[(y * w + x) * 4 + c] = blue[c] }
        } }
        try verify(naturalEnd, expected: false, "natural-end-inside-feather")
        var truncated = pixels
        for y in 72..<96 { for x in 100..<232 {
            for c in 0..<3 { truncated[(y * w + x) * 4 + c] = blue[c] }
        } }
        try verify(truncated, expected: true, "strong-long-capped-surface")
        // A low-contrast overflow cannot borrow one strong speck to turn a
        // large number of unconnected edge samples into a warning.
        var scattered = weak
        for y in stride(from: 72, to: 96, by: 4) {
            for c in 0..<3 { scattered[(y * w + 176) * 4 + c] = blue[c] }
        }
        try verify(scattered, expected: false, "disconnected-edge-specks")
        var highlightSource = pixels, shiftedHighlight = weak
        for y in 72..<96 {
            for c in 0..<3 {
                highlightSource[(y * w + 174) * 4 + c] = 220
                shiftedHighlight[(y * w + 175) * 4 + c] = 220
            }
        }
        try verify(shiftedHighlight, expected: false, "shifted-highlight-texture",
            on: ImageEditRaster(image(highlightSource, w, h)))
        try check(failures.isEmpty, "boundary warnings: " + failures.joined(separator: ", "))
    }

}
