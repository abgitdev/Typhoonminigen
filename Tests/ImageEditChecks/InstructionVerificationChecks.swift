import CoreGraphics
import Foundation

extension Checks {
    /// One message per preview, by priority; only a defect or an unchanged area is a warning with
    /// "Save anyway".
    static func resultMessageChecks() throws {
        typealias M = ImageEditResultMessage
        // The object spilled outside and the area also changed little: the spill wins.
        try check(M.classify(boundaryRisk: true, issue: .unchangedObject, nearlyUnchanged: false) == .outsideSelection,
                  "a spill outside the selection was not the message")
        try check(M.classify(boundaryRisk: true, issue: .passed, nearlyUnchanged: false) == .outsideSelection, "spill on a pass")
        try check(M.classify(boundaryRisk: true, issue: nil, nearlyUnchanged: nil) == .outsideSelection, "spill in Add")
        // A thin object replaced or removed changes few samples.
        try check(M.classify(boundaryRisk: false, issue: .unchangedObject, nearlyUnchanged: false) == .unconfirmed,
                  "a small change was shown as a failure")
        try check(M.classify(boundaryRisk: false, issue: .unchangedObject, nearlyUnchanged: true) == .nothingChanged,
                  "an untouched area was not reported as unchanged")
        // Kept outlines and too little visible area: no defect found.
        try check(M.classify(boundaryRisk: false, issue: .retainedObjectStructure, nearlyUnchanged: false) == .unconfirmed
                  && M.classify(boundaryRisk: false, issue: .insufficientEvidence, nearlyUnchanged: true) == .unconfirmed,
                  "kept outlines or sparse evidence were shown as a failure")
        for issue in [ImageEditInstructionVerificationIssue.passed, .notApplicable] {
            try check(M.classify(boundaryRisk: false, issue: issue, nearlyUnchanged: false) == .verified, "a verified edit showed a message")
        }
        try check(M.classify(boundaryRisk: false, issue: nil, nearlyUnchanged: nil) == .verified, "Add without a spill showed a message")
        // Tone and button: warning + Save anyway only for a spill or an unchanged area; the calm state saves normally.
        let noEvidence = ImageEditInstructionVerificationMetrics(sampledPixels: 0, meanRGBDifference: 0,
            originalMatchFraction: 0, changedFraction: 0, retainedStructureFraction: 0, structureSampleCount: 0,
            largestUnchangedRegionFraction: 0, silhouetteRetainedFraction: 0, silhouetteGradientCorrelation: 0,
            silhouetteSampleCount: 0)
        try check(!noEvidence.isNearlyUnchanged, "metrics without any sample read as certainly unchanged")
        try check(M.outsideSelection.isWarning && M.nothingChanged.isWarning
                  && !M.unconfirmed.isWarning && !M.verified.isWarning, "wrong tone or button for a state")
        print("PASS: edit result message: one message by priority, warning only for a spill or an unchanged area")
    }

    static func instructionVerificationChecks() throws {
        try resultMessageChecks()
        let w = 173, h = 127
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        var background = bytes
        var selection = ImageEditMask(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let p = y * w + x
            for c in 0..<3 {
                let value = UInt8(170 + (x + y * 2 + c * 3) % 27)
                bytes[p * 4 + c] = value; background[p * 4 + c] = value
            }
            if (38..<83).contains(x) && (23..<108).contains(y) {
                selection.values[p] = 255
                for c in 0..<3 { bytes[p * 4 + c] = UInt8(25 + (x * 7 + y * 11 + c * 2) % 51) }
            }
        } }
        let original = try ImageEditRaster(image(bytes, w, h))
        let protection = ImageEditMask(width: w, height: h)
        func verification(_ candidate: [UInt8], operation: ImageEditOperation = .remove,
                          mask: ImageEditMask? = nil, protect: ImageEditMask? = nil) throws -> ImageEditInstructionVerificationResult {
            try original.instructionVerification(candidate: image(candidate, w, h),
                selection: mask ?? selection, protection: protect ?? protection, operation: operation)
        }
        // "Nothing changed" only when it is certain: under the unchanged floor and with almost no
        // sample over the change threshold. A thin object that changed inside a broad selection
        // averages under the floor too but changes many samples: calm line.
        func message(_ source: [UInt8], _ candidate: [UInt8], _ op: ImageEditOperation, _ name: String,
                     expect: ImageEditResultMessage) throws {
            let result = try ImageEditRaster(image(source, w, h)).instructionVerification(candidate: image(candidate, w, h),
                selection: selection, protection: protection, operation: op)
            let shown = ImageEditResultMessage.classify(boundaryRisk: false, issue: result.issue,
                                                        nearlyUnchanged: result.metrics.isNearlyUnchanged)
            print("NOTE result message \(name) (\(op)): issue \(result.issue.rawValue), mean \(result.metrics.meanRGBDifference), changedFraction \(result.metrics.changedFraction) -> \(shown)")
            try check(shown == expect, "\(name) showed \(shown), expected \(expect)")
        }
        func block(_ base: [UInt8], columns: Range<Int>, rows: Range<Int>, _ value: (Int, Int) -> [UInt8]) -> [UInt8] {
            var out = base
            for y in rows { for x in columns { let rgb = value(x, y); for c in 0..<3 { out[(y * w + x) * 4 + c] = rgb[c] } } }
            return out
        }
        for op in [ImageEditOperation.remove, .replace] {
            try message(bytes, bytes, op, "bit-identical area", expect: .nothingChanged)
            let faint = block(bytes, columns: 38..<83, rows: 23..<108) { x, y in
                (0..<3).map { c in bytes[(y * w + x) * 4 + c] &+ 15 } }
            try message(bytes, faint, op, "faint uniform shift +15", expect: .nothingChanged)
            // Over the unchanged floor although no sample crosses the per-sample threshold: calm.
            let shifted = block(bytes, columns: 38..<83, rows: 23..<108) { x, y in
                (0..<3).map { c in bytes[(y * w + x) * 4 + c] &+ 20 } }
            try message(bytes, shifted, op, "uniform shift +20", expect: .unconfirmed)
            // A 6-column stripe (13 % of the selection), gold to blue.
            let gold = block(bytes, columns: 58..<64, rows: 23..<108) { _, _ in [200, 160, 60] }
            let blue = block(bytes, columns: 58..<64, rows: 23..<108) { _, _ in [40, 60, 180] }
            try message(gold, blue, op, "13 % stripe gold to blue", expect: .unconfirmed)
            // An object covering about 5 % of the selection, about 100 per channel brighter.
            let object = block(bytes, columns: 55..<64, rows: 50..<71) { x, y in
                (0..<3).map { c in bytes[(y * w + x) * 4 + c] &+ 100 } }
            try message(bytes, object, op, "5 % object +100", expect: .unconfirmed)
            // An object covering about 3 % removed (about 70 per channel).
            let present = block(bytes, columns: 60..<66, rows: 40..<59) { x, y in
                (0..<3).map { c in bytes[(y * w + x) * 4 + c] &+ 70 } }
            try message(present, bytes, op, "3 % object removed", expect: .unconfirmed)
            var thin = bytes
            for y in 23..<108 { for x in 58..<64 { for c in 0..<3 { thin[(y * w + x) * 4 + c] = 235 } } }
            try message(bytes, thin, op, "13 % near-white stripe", expect: .unconfirmed)
        }
        for op in [ImageEditOperation.remove, .replace] {
            let identity = try verification(bytes, operation: op)
            try check(!identity.accepted && identity.issue == .unchangedObject &&
                identity.metrics.originalMatchFraction == 1 && identity.metrics.largestUnchangedRegionFraction == 1,
                "unchanged object passes instruction verification")
            let changed = try verification(background, operation: op)
            try check(changed.accepted && changed.metrics.changedFraction > 0.9,
                "complete remove/replace rejected by verification")
        }
        // A localized change cannot excuse the unchanged remainder of an object.
        var partial = bytes
        for y in 23..<36 { for x in 38..<83 { for c in 0..<3 {
            partial[(y * w + x) * 4 + c] = background[(y * w + x) * 4 + c]
        } } }
        let halfHead = try verification(partial)
        try check(!halfHead.accepted && halfHead.metrics.largestUnchangedRegionFraction > 0.7,
            "partial top-of-object erasure accepted")

        // Global tone change is nuisance evidence, not successful removal.
        var globalTone = bytes
        for p in 0..<(w * h) { for c in 0..<3 { globalTone[p * 4 + c] = bytes[p * 4 + c] + 10 } }
        let tone = try verification(globalTone)
        try check(!tone.accepted && tone.metrics.originalMatchFraction == 1,
            "global model tone shift counts as removal")
        // Even after a large recolor, the original object's internal structure
        // remains. The edge check must reject it when RGB change alone would pass.
        var recolored = bytes
        for p in selection.values.indices where selection.values[p] > 0 {
            for c in 0..<3 { recolored[p * 4 + c] += 75 }
        }
        let retained = try verification(recolored)
        try check(!retained.accepted && retained.issue == .retainedObjectStructure &&
            retained.metrics.originalMatchFraction < 0.1 && retained.metrics.retainedStructureFraction > 0.95,
            "recolored original object passes removal structure check")
        try check(try verification(recolored, operation: .replace).issue == .retainedObjectStructure && verification(recolored, operation: .replace).accepted,
            "recolored original object passes replacement structure check")

        // An opaque image can contain a visually transparent retained object.
        // Every selected RGB changes, and its fine gradients fall below the
        // a plain magnitude threshold, while its silhouette remains recognisable.
        // Keep this fixture synthetic: no saved photographs or private paths.
        let gw = 257, gh = 219
        var figure = [UInt8](repeating: 255, count: gw * gh * 4), scene = figure
        var figureMask = ImageEditMask(width: gw, height: gh)
        func limb(_ x: Double, _ y: Double, _ ax: Double, _ ay: Double,
                  _ bx: Double, _ by: Double, _ radius: Double) -> Bool {
            let dx = bx - ax, dy = by - ay
            let t = max(0, min(1, ((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy)))
            let ex = x - ax - t * dx, ey = y - ay - t * dy
            return ex * ex + ey * ey < radius * radius
        }
        for y in 0..<gh { for x in 0..<gw {
            let p = y * gw + x, xx = Double(x), yy = Double(y)
            let head = pow((xx - 121) / 14, 2) + pow((yy - 42) / 17, 2) < 1
            let torso = (105..<139).contains(x) && (58..<128).contains(y)
            let selected = head || torso || limb(xx, yy, 111, 70, 86, 20, 7)
                || limb(xx, yy, 132, 70, 157, 18, 7) || limb(xx, yy, 117, 126, 99, 192, 10)
                || limb(xx, yy, 131, 127, 164, 158, 10) || limb(xx, yy, 163, 158, 145, 197, 10)
            if selected { figureMask.values[p] = 255 }
            for c in 0..<3 {
                let background = UInt8(177 + (x + y) / 33 + c * 4)
                scene[p * 4 + c] = background
                figure[p * 4 + c] = selected ? UInt8(22 + (x * 7 + y * 11) % 47 + c * 5) : background
            }
        } }
        let figureRaster = try ImageEditRaster(image(figure, gw, gh))
        let figureProtection = ImageEditMask(width: gw, height: gh)
        for opacity in [0.18, 0.30, 0.40] {
            var ghost = scene
            for p in figureMask.values.indices {
                let x = p % gw, y = p / gw
                for c in 0..<3 {
                    // A bright crop rectangle must not hide the ghost evidence.
                    let glow = (65..<180).contains(x) && (8..<207).contains(y) ? 18.0 : 0
                    ghost[p * 4 + c] = UInt8(min(255, (Double(scene[p * 4 + c]) * (1 - opacity)
                        + Double(figure[p * 4 + c]) * opacity + glow).rounded()))
                }
            }
            // Model smoothing and a one-pixel placement shift retain the large
            // form but weaken/change its fine texture even further.
            var smoothed = ghost
            for y in 1..<(gh - 1) { for x in 2..<(gw - 1) { for c in 0..<3 {
                var sum = 0
                for yy in (y - 1)...(y + 1) { for xx in (x - 2)...x { sum += Int(ghost[(yy * gw + xx) * 4 + c]) } }
                smoothed[(y * gw + x) * 4 + c] = UInt8(sum / 9)
            } } }
            let ghostImage = image(smoothed, gw, gh)
            let ghostCheck = try figureRaster.instructionVerification(candidate: ghostImage,
                selection: figureMask, protection: figureProtection, operation: .remove)
            try check(!ghostCheck.accepted && ghostCheck.issue == .retainedObjectStructure
                && ghostCheck.metrics.originalMatchFraction < 0.1 && ghostCheck.metrics.changedFraction > 0.9
                && ghostCheck.metrics.retainedStructureFraction < 0.45
                && ghostCheck.metrics.silhouetteRetainedFraction > 0.5
                && ghostCheck.metrics.silhouetteGradientCorrelation > 0.55,
                "smoothed translucent figure with tone rectangle accepted as removal")
            try check(ImageEditInstructionVerificationPolicy.next(after: .initial, verification: ghostCheck) == .retry
                && ImageEditInstructionVerificationPolicy.next(after: .retry, verification: ghostCheck) == .maskedFallback,
                "retained ghost does not enter retry/fallback policy")
            let ghostFinal = try figureRaster.instructionComposite(ghostImage, selection: figureMask,
                protection: figureProtection, operation: .remove)
            try check(try figureRaster.instructionVerification(candidate: ghostFinal.raster.image(),
                selection: figureMask, protection: figureProtection, operation: .remove).issue == .retainedObjectStructure,
                "composited ghost bypasses final verification")
        }
        let cleanFigureRemoval = try figureRaster.instructionVerification(candidate: image(scene, gw, gh),
            selection: figureMask, protection: figureProtection, operation: .remove)
        try check(cleanFigureRemoval.accepted && cleanFigureRemoval.metrics.silhouetteRetainedFraction == 0,
            "silhouette verifier rejects complete figure removal")
        var oneLeg = scene
        for y in 140..<197 { for x in 75..<121 where figureMask.values[y * gw + x] > 0 {
            for c in 0..<3 { oneLeg[(y * gw + x) * 4 + c] = figure[(y * gw + x) * 4 + c] }
        } }
        let retainedLeg = try figureRaster.instructionVerification(candidate: image(oneLeg, gw, gh),
            selection: figureMask, protection: figureProtection, operation: .remove)
        try check(!retainedLeg.accepted && retainedLeg.issue == .retainedObjectStructure
            && retainedLeg.metrics.originalMatchFraction < 0.25
            && retainedLeg.metrics.retainedStructureFraction < 0.55
            && retainedLeg.metrics.silhouetteRetainedFraction < 0.50,
            "one surviving limb hidden by whole-selection averages passes removal")

        // Protection and alpha do not count as unchanged object evidence.
        var protect = protection
        for y in 40..<65 { for x in 48..<63 { protect.values[y * w + x] = 1 } }
        var protectedCandidate = background
        for p in protect.values.indices where protect.values[p] > 0 {
            for c in 0..<3 { protectedCandidate[p * 4 + c] = bytes[p * 4 + c] }
        }
        try check(try verification(protectedCandidate, protect: protect).accepted,
            "explicit protection counted as an unremoved object")
        let composite = try original.instructionComposite(image(background, w, h),
            selection: selection, protection: protect, operation: .remove)
        try check(try original.instructionVerification(candidate: composite.raster.image(),
            selection: selection, protection: protect, operation: .remove).accepted,
            "final composite was not independently verified")

        // A tone-shifted exterior can make a weak candidate appear changed.
        // Restoring the original exterior removes that nuisance offset, so the
        // actual final has to be checked independently and trigger the retry.
        var flatSource = bytes, weakCandidate = bytes
        for p in selection.values.indices {
            for c in 0..<3 {
                let texture = UInt8((p % w + p / w) % 5)
                flatSource[p * 4 + c] = selection.values[p] > 0 ? 40 : 180 + texture
                weakCandidate[p * 4 + c] = selection.values[p] > 0 ? 55 : 164 + texture
            }
        }
        let flatRaster = try ImageEditRaster(image(flatSource, w, h))
        let weakImage = image(weakCandidate, w, h)
        let candidateOnly = try flatRaster.instructionVerification(candidate: weakImage,
            selection: selection, protection: protection, operation: .replace)
        let weakFinal = try flatRaster.instructionComposite(weakImage, selection: selection,
            protection: protection, operation: .replace)
        let actualFinal = try flatRaster.instructionVerification(candidate: weakFinal.raster.image(),
            selection: selection, protection: protection, operation: .replace)
        try check(candidateOnly.accepted && !actualFinal.accepted &&
            ImageEditInstructionVerificationPolicy.next(after: .initial, verification: actualFinal) == .retry,
            "candidate success bypasses failed actual final verification")

        // A small selected object far from the frame centre must remain visible
        // to the bounded crop; a full-frame downsample would lose it completely.
        let lw = 1920, lh = 1080
        var large = [UInt8](repeating: 255, count: lw * lh * 4)
        var smallMask = ImageEditMask(width: lw, height: lh)
        for y in 801..<810 { for x in 1741..<1750 {
            let p = y * lw + x
            smallMask.values[p] = 255
            for c in 0..<3 { large[p * 4 + c] = 20 }
        } }
        let largeRaster = try ImageEditRaster(image(large, lw, lh))
        let removedSmall = image([UInt8](repeating: 255, count: lw * lh * 4), lw, lh)
        let tiny = try largeRaster.instructionVerification(candidate: removedSmall,
            selection: smallMask, protection: ImageEditMask(width: lw, height: lh), operation: .remove)
        try check(tiny.accepted && tiny.metrics.sampledPixels == 81 && tiny.metrics.meanRGBDifference == 235,
            "off-centre tiny object lost or crop mirrored in large image")

        // Downsampled evidence must be independent of arbitrary protected RGB
        // on both sides, including interpolation around the protection border.
        let pw = 720, ph = 540
        var protectedSource = [UInt8](repeating: 255, count: pw * ph * 4)
        var changedProtectedSource = protectedSource
        var protectedGenerated = protectedSource, changedProtectedGenerated = protectedSource
        var protectedMask = ImageEditMask(width: pw, height: ph)
        var protectedArea = ImageEditMask(width: pw, height: ph)
        for y in 0..<ph { for x in 0..<pw {
            let p = y * pw + x
            let selected = (141..<612).contains(x) && (93..<449).contains(y)
            let protected = (283..<348).contains(x) && (194..<269).contains(y)
            if selected { protectedMask.values[p] = 255 }
            if protected { protectedArea.values[p] = 255 }
            for c in 0..<3 {
                let originalValue = UInt8(selected ? 20 + (x * 3 + y * 7 + c * 2) % 45 : 182)
                protectedSource[p * 4 + c] = originalValue
                changedProtectedSource[p * 4 + c] = protected ? 255 : originalValue
                protectedGenerated[p * 4 + c] = protected ? 0 : 182
                changedProtectedGenerated[p * 4 + c] = protected ? 255 : 182
            }
        } }
        let protectedRaster = try ImageEditRaster(image(protectedSource, pw, ph))
        let changedProtectedRaster = try ImageEditRaster(image(changedProtectedSource, pw, ph))
        let protectedProof = try protectedRaster.instructionVerification(candidate: image(protectedGenerated, pw, ph),
            selection: protectedMask, protection: protectedArea, operation: .remove)
        let changedProtectedProof = try changedProtectedRaster.instructionVerification(candidate: image(changedProtectedGenerated, pw, ph),
            selection: protectedMask, protection: protectedArea, operation: .remove)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        try check(try encoder.encode(protectedProof) == encoder.encode(changedProtectedProof),
            "downsampled verification reads protected RGB through interpolation")
        var transparentSource = protectedSource, alternateTransparentSource = changedProtectedSource
        var transparentGenerated = protectedGenerated
        for p in protectedArea.values.indices where protectedArea.values[p] > 0 {
            transparentSource[p * 4 + 3] = 0; alternateTransparentSource[p * 4 + 3] = 0
            transparentGenerated[p * 4 + 3] = 0
        }
        let alphaSource = try ImageEditRaster(image(transparentSource, pw, ph))
        let alternateAlphaSource = try ImageEditRaster(image(alternateTransparentSource, pw, ph))
        let noProtection = ImageEditMask(width: pw, height: ph)
        let invisibleRGB = try alphaSource.instructionVerification(candidate: image(transparentGenerated, pw, ph),
            selection: protectedMask, protection: noProtection, operation: .remove)
        let alternateInvisibleRGB = try alternateAlphaSource.instructionVerification(candidate: image(changedProtectedGenerated, pw, ph),
            selection: protectedMask, protection: noProtection, operation: .remove)
        try check(try encoder.encode(invisibleRGB) == encoder.encode(alternateInvisibleRGB),
            "transparent source RGB or excluded candidate alpha affects verification")
        // Transparent source RGB is immaterial; missing generated coverage is
        // insufficient evidence, even when its RGB differs from the object.
        var transparent = bytes
        for p in selection.values.indices where selection.values[p] > 0 { transparent[p * 4 + 3] = 0 }
        try check(try verification(transparent).issue == .insufficientEvidence,
            "transparent candidate incorrectly certifies object removal")
        let p3Source = try ImageEditRaster(image(bytes, w, h, 32, nil,
            CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), CGColorSpace(name: CGColorSpace.displayP3)!))
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(try p3Source.image(), in: CGRect(x: 0, y: 0, width: w, height: h))
        let profileEquivalent = try p3Source.instructionVerification(candidate: context.makeImage()!,
            selection: selection, protection: protection, operation: .remove)
        try check(!profileEquivalent.accepted && profileEquivalent.metrics.originalMatchFraction > 0.99,
            "color-profile conversion mistaken for successful removal")

        var onePixel = selection
        onePixel.values = [UInt8](repeating: 0, count: w * h); onePixel.values[50 * w + 50] = 255
        try check(try verification(background, mask: onePixel).issue == .insufficientEvidence,
            "insufficient selected image evidence incorrectly certified")
        try check(try verification(bytes, operation: .modify).issue == .notApplicable,
            "recolor/material incorrectly uses object-removal verifier")
        do {
            _ = try verification(background, mask: ImageEditMask(width: w - 1, height: h))
            throw NSError(domain: "malformed verifier mask accepted", code: 1)
        } catch ImageEditError.invalidMask {}

        let insufficient = try verification(background, mask: onePixel)
        try check(ImageEditInstructionVerificationPolicy.next(after: .initial, verification: insufficient) == nil,
                  "insufficient evidence must stop for selection adjustment")
        let failed = try verification(bytes), passed = try verification(background)
        try check(ImageEditInstructionVerificationPolicy.next(after: .initial, verification: failed) == .retry &&
            ImageEditInstructionVerificationPolicy.next(after: .retry, verification: failed) == .maskedFallback &&
            ImageEditInstructionVerificationPolicy.next(after: .maskedFallback, verification: failed) == nil,
            "automatic instruction attempt policy is not bounded to three")
        for attempt in [ImageEditInstructionAttempt.initial, .retry, .maskedFallback] {
            try check(ImageEditInstructionVerificationPolicy.next(after: attempt, verification: passed) == nil,
                "successful edit unnecessarily retried")
        }
        for seed in [UInt64(0), 42, UInt64.max - 1, UInt64.max] {
            let seeds = [ImageEditInstructionAttempt.initial, .retry, .maskedFallback].map {
                ImageEditInstructionVerificationPolicy.seed(for: $0, initialSeed: seed)
            }
            try check(seeds[0] == seed && Set(seeds).count == 3, "retry seed repeated or overflowed")
        }
        let retry = ImageEditInstructionVerificationPolicy.strongerInstruction(operation: .remove,
            request: "Remove the selected object.")
        try check(retry.hasPrefix("Remove the selected object.") && retry.contains("ENTIRE") && retry.contains("absent"),
            "stronger removal instruction lost its target or completion requirement")
        let replacement = ImageEditInstructionVerificationPolicy.strongerInstruction(operation: .replace,
            request: "Replace the selected vase with a pitcher.")
        try check(replacement.contains("pitcher") && replacement.contains("Do not merely recolor"),
            "stronger replacement instruction lost replacement target")
        try check(replacement.contains("beyond the original silhouette")
                  && replacement.contains("Reconstruct background exposed")
                  && replacement.contains("outside the old and new outlines")
                  && !replacement.contains("every unselected"),
            "replacement retry contradicts the natural-shape permission with a silhouette lock")
        let serialized = try JSONEncoder().encode(failed)
        try check(try JSONDecoder().decode(ImageEditInstructionVerificationResult.self, from: serialized).issue == .unchangedObject,
            "aggregate verifier report cannot roundtrip")
        print("PASS: remove/replace verification rejects unchanged, partial, recolored and smoothed translucent retained objects; checks final image, protection, global drift, small crops and bounded retry/fallback policy")
    }
}
