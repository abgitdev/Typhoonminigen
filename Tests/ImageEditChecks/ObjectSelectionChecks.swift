import Foundation
import CoreGraphics
import CoreML

extension Checks {
    /// Exercises the exact component policy used after native Vision inference.
    /// These masks are synthetic and carry no assertion about semantic detection.
    static func objectSelectionChecks() throws {
        let width = 24, height = 14
        var labelled = ImageEditMask(width: width, height: height)
        for y in 3..<10 {
            for x in 2..<7 { labelled.values[y * width + x] = 255 }
            for x in 15..<21 { labelled.values[y * width + x] = 255 }
        }
        labelled.values[5 * width + 1] = 64
        for x in 7..<15 { labelled.values[6 * width + x] = 80 }
        // A soft disconnected island must not expand the clicked component.
        labelled.values[12 * width + 12] = 30
        var neighbours = ImageEditMask(width: width, height: height)
        neighbours.values[2 * width + 22] = 91
        let original = labelled.values, originalNeighbours = neighbours.values
        guard let selected = try ImageObjectSelection.componentProposal(mask: labelled,
            otherInstances: neighbours, point: CGPoint(x: 3.5 / Double(width), y: 5.5 / Double(height))) else {
            throw NSError(domain: "clicked confident component was not selected", code: 1)
        }
        try check(selected.mask.values[5 * width + 3] == 255
                  && selected.mask.values[5 * width + 1] == 64,
                  "clicked component lost its confidence core or native soft contour")
        try check(selected.mask.values[5 * width + 17] == 0
                  && selected.automaticProtection.values[5 * width + 17] == 255,
                  "a second confidence component was joined by a weak bridge")
        try check(selected.mask.values[12 * width + 12] == 0
                  && selected.automaticProtection.values[12 * width + 12] == 30
                  && selected.automaticProtection.values[2 * width + 22] == 91,
                  "discarded islands or other Vision instances lost automatic protection")
        try check(selected.ambiguous, "discarded components were not reported by the proposal")
        try check(labelled.values == original && neighbours.values == originalNeighbours,
                  "selection proposal mutated its Vision inputs")
        for i in labelled.values.indices {
            try check(selected.mask.values[i] == 0 || selected.mask.values[i] == labelled.values[i],
                      "component policy invented mask coverage")
        }

        // A valid large object that touches the frame must remain selectable;
        // bounding-box size is not evidence that it is a merged subject.
        var large = ImageEditMask(width: 64, height: 48)
        for y in 0..<46 { for x in 0..<62 { large.values[y * 64 + x] = 255 } }
        let emptyLarge = ImageEditMask(width: 64, height: 48)
        let largeProposal = try ImageObjectSelection.componentProposal(mask: large,
            otherInstances: emptyLarge, point: CGPoint(x: 0.4, y: 0.4))
        try check(largeProposal?.mask.values == large.values
                  && largeProposal?.automaticProtection.isEmpty == true
                  && largeProposal?.ambiguous == false,
                  "valid large/frame-touching object was rejected by an arbitrary area policy")

        var diagonal = ImageEditMask(width: 5, height: 5)
        for n in 0..<5 { diagonal.values[n * 5 + n] = 255 }
        let diagonalProposal = try ImageObjectSelection.componentProposal(mask: diagonal,
            otherInstances: ImageEditMask(width: 5, height: 5), point: CGPoint(x: 1, y: 1))
        try check(diagonalProposal?.mask.values == diagonal.values,
                  "diagonal confidence contour was split or bottom-right coordinates changed")
        // Touching high-confidence subjects remain one component. A CPU contour
        // policy cannot truthfully promise semantic separation in this case.
        var touching = labelled
        for x in 7..<15 { touching.values[6 * width + x] = 255 }
        touching.values[12 * width + 12] = 0
        let touchingProposal = try ImageObjectSelection.componentProposal(mask: touching,
            otherInstances: neighbours, point: CGPoint(x: 3.5 / Double(width), y: 5.5 / Double(height)))
        try check(touchingProposal?.mask.values[5 * width + 17] == 255
                  && touchingProposal?.ambiguous == false,
                  "touching confidence component falsely claimed semantic separation")
        let weakClick = try ImageObjectSelection.componentProposal(mask: labelled,
            otherInstances: neighbours, point: CGPoint(x: 1.5 / Double(width), y: 5.5 / Double(height)))
        try check(weakClick == nil, "weak fringe click was accepted as a confidence core")
        for point in [CGPoint(x: .nan, y: 0.5), CGPoint(x: 0.5, y: .infinity),
                      CGPoint(x: -0.01, y: 0.5), CGPoint(x: 0.5, y: 1.01)] {
            do {
                _ = try ImageObjectSelection.componentProposal(mask: labelled, otherInstances: neighbours, point: point)
                throw NSError(domain: "invalid selection point accepted", code: 1)
            } catch ImageEditError.invalidMask {}
        }
        do {
            _ = try ImageObjectSelection.componentProposal(mask: labelled,
                otherInstances: ImageEditMask(width: width + 1, height: height), point: CGPoint(x: 0.2, y: 0.4))
            throw NSError(domain: "mismatched neighbour protection accepted", code: 1)
        } catch ImageEditError.invalidMask {}
        var malformed = labelled
        malformed.values.removeLast()
        do {
            _ = try ImageObjectSelection.componentProposal(mask: malformed, otherInstances: neighbours,
                point: CGPoint(x: 0.2, y: 0.4))
            throw NSError(domain: "malformed Vision coverage accepted", code: 1)
        } catch ImageEditError.invalidMask {}

        // Two surfaces share one foreground instance. The clicked blue fabric
        // includes gradual shading, but does not grow into skin or a second,
        // disconnected blue object. No semantic labels are passed to the code.
        let rw = 80, rh = 60
        var bytes = [UInt8](repeating: 255, count: rw * rh * 4)
        var domain = ImageEditMask(width: rw, height: rh)
        for y in 0..<rh { for x in 0..<rw {
            let p = y * rw + x
            let rgb: [UInt8]
            if (8..<35).contains(x) && (8..<52).contains(y) {
                rgb = [30, UInt8(60 + y / 3), UInt8(110 + y / 3)]
            } else if (55..<72).contains(x) && (8..<52).contains(y) {
                rgb = [30, 70, 120]
            } else { rgb = [220, 165, 140] }
            for c in 0..<3 { bytes[p * 4 + c] = rgb[c] }
            domain.values[p] = 255
        } }
        let localSource = try ImageEditRaster(image(bytes, rw, rh))
        let click = CGPoint(x: 0.25, y: 0.5)
        guard let part = try ImageObjectSelection.localRegion(source: localSource, domain: domain, point: click) else {
            throw NSError(domain: "local surface selection missing", code: 1)
        }
        try check(part.values[30 * rw + 20] == 255 && part.values[12 * rw + 20] == 255
                  && part.values[48 * rw + 20] == 255,
                  "local seed did not retain shaded fabric")
        try check(part.values[30 * rw + 42] == 0 && part.values[30 * rw + 64] == 0,
                  "local growth crossed skin or selected a disconnected matching neighbour")
        var clippedDomain = domain
        for y in 0..<rh { for x in 26..<rw { clippedDomain.values[y * rw + x] = 0 } }
        let clipped = try ImageObjectSelection.localRegion(source: localSource, domain: clippedDomain, point: click)
        try check(clipped?.values[30 * rw + 30] == 0 && clipped?.values[30 * rw + 20] == 255,
                  "local growth escaped the clicked Vision instance")
        var transparent = bytes
        transparent[(30 * rw + 20) * 4 + 3] = 0
        let transparentProposal = try ImageObjectSelection.localRegion(
            source: ImageEditRaster(image(transparent, rw, rh)), domain: domain, point: click)
        try check(transparentProposal == nil, "transparent click invented an object")
        for point in [CGPoint(x: .nan, y: 0.5), CGPoint(x: -0.1, y: 0.5), CGPoint(x: 0.5, y: 1.1)] {
            do {
                _ = try ImageObjectSelection.localRegion(source: localSource, domain: domain, point: point)
                throw NSError(domain: "invalid local click accepted", code: 1)
            } catch ImageEditError.invalidMask {}
        }
        do {
            _ = try ImageObjectSelection.localRegion(source: localSource, domain: labelled, point: click)
            throw NSError(domain: "mismatched local domain accepted", code: 1)
        } catch ImageEditError.invalidMask {}

        // A skin-coloured hole surrounded by dark hair must remain unselected;
        // unconditional binary hole filling would wrongly include the face.
        var ring = [UInt8](repeating: 255, count: rw * rh * 4)
        for y in 0..<rh { for x in 0..<rw {
            let p = (y * rw + x) * 4
            let inside = (10..<70).contains(x) && (6..<54).contains(y)
            let hole = (27..<53).contains(x) && (20..<40).contains(y)
            let rgb: [UInt8] = inside && !hole ? [25, 18, 15] : [225, 170, 145]
            for c in 0..<3 { ring[p + c] = rgb[c] }
        } }
        let hair = try ImageObjectSelection.localRegion(source: ImageEditRaster(image(ring, rw, rh)),
            domain: domain, point: CGPoint(x: 0.2, y: 0.5))
        try check(hair?.values[30 * rw + 15] == 255 && hair?.values[30 * rw + 40] == 0,
                  "surface refinement filled a face-shaped colour boundary")

        // Native model-output policy is independent of model installation. A
        // high-scoring neighbour must never displace the clicked proposal;
        // repeating the click chooses the broader containing alternative.
        let logits = try MLMultiArray(shape: [1, 3, 8, 12], dataType: .float32)
        let scores = try MLMultiArray(shape: [1, 3], dataType: .float32)
        for i in 0..<logits.count { logits[i] = -4 }
        scores[0] = 0.9; scores[1] = 0.8; scores[2] = 0.99
        for y in 1..<7 { for x in 1..<8 { logits[[0, 1, y, x] as [NSNumber]] = 4 } }
        for y in 2..<6 { for x in 2..<5 { logits[[0, 0, y, x] as [NSNumber]] = 4 } }
        for y in 1..<7 { for x in 9..<12 { logits[[0, 2, y, x] as [NSNumber]] = 4 } }
        let modelClick = CGPoint(x: 3.5 / 12, y: 3.5 / 8)
        let modelPart = try ImagePromptedSegmentation.select(masks: logits, scores: scores,
            width: 24, height: 16, point: modelClick, wholeObject: false)
        let modelWhole = try ImagePromptedSegmentation.select(masks: logits, scores: scores,
            width: 24, height: 16, point: modelClick, wholeObject: true)
        try check(modelPart?.values[7 * 24 + 7] == 255 && modelPart?.values[7 * 24 + 13] == 0
                  && modelPart?.values[7 * 24 + 21] == 0,
                  "prompt mask score/coordinate policy chose the wrong object")
        try check(modelWhole?.values[7 * 24 + 13] == 255 && modelWhole?.values[7 * 24 + 21] == 0,
                  "whole-object toggle failed to grow or included an unrelated neighbour")
        // Neural Engine outputs arrive as float16 with padded rows; reading them through the
        // scoped buffer must give the same choice as the float32 copy.
        let half = try MLMultiArray(shape: [1, 3, 8, 12], dataType: .float16)
        let padded = try MLMultiArray(shape: [1, 3, 8, 16], dataType: .float16)
        let rowPadded = try MLMultiArray(dataPointer: padded.dataPointer, shape: [1, 3, 8, 12], dataType: .float16,
                                         strides: [384, 128, 16, 1])
        for k in 0..<3 { for y in 0..<8 { for x in 0..<12 {
            let index = [0, k, y, x] as [NSNumber]
            half[index] = logits[index]; rowPadded[index] = logits[index]
        } } }
        for halfMasks in [half, rowPadded] {
            let halfPart = try ImagePromptedSegmentation.select(masks: halfMasks, scores: scores,
                width: 24, height: 16, point: modelClick, wholeObject: false)
            try check(halfPart?.values == modelPart?.values, "float16 or row-padded model output changed the selection")
        }
        // A disconnected island cannot make a tiny clicked fragment rank as
        // the largest whole. Candidate 2 has more total pixels but no larger
        // connected component at the click.
        for y in 0..<8 { for x in 0..<12 {
            logits[[0, 2, y, x] as [NSNumber]] = x >= 6 || (x == 3 && y == 3) ? 4 : -4
        } }
        let coherentWhole = try ImagePromptedSegmentation.select(masks: logits, scores: scores,
            width: 24, height: 16, point: modelClick, wholeObject: true)
        try check(coherentWhole?.values == modelWhole?.values,
                  "disconnected model islands displaced the complete clicked component")

        // Exercise the production routing with deterministic Vision/model
        // outputs: an installed model must never replace the old whole with a
        // small fragment, alter its native soft edge, or lose protection.
        let routingImage = image([UInt8](repeating: 255, count: width * height * 4), width, height)
        var modelCalls = 0
        let routed = try ImageObjectSelection.resolvedProposal(image: routingImage,
            point: CGPoint(x: 0.2, y: 0.4), wholeObject: true, instance: selected) {
                modelCalls += 1
                return ImageEditMask(width: width, height: height)
            }
        try check(modelCalls == 0 && routed?.mask.values == selected.mask.values
                  && routed?.automaticProtection.values == selected.automaticProtection.values
                  && routed?.ambiguous == selected.ambiguous,
                  "whole selection shrank the legacy component or invoked the optional model")
        _ = try ImageObjectSelection.resolvedProposal(image: routingImage,
            point: CGPoint(x: 0.2, y: 0.4), wholeObject: false, instance: selected) {
                modelCalls += 1
                return selected.mask
            }
        try check(modelCalls == 1, "whole-object fix bypassed learned first-click selection")
        let withoutVision = try ImageObjectSelection.resolvedProposal(image: routingImage,
            point: CGPoint(x: 0.2, y: 0.4), wholeObject: true, instance: nil) {
                modelCalls += 1
                return selected.mask
            }
        try check(modelCalls == 2 && withoutVision?.mask.isEmpty == false,
                  "Vision absence disabled learned whole-object selection")
        let offline = try ImageObjectSelection.resolvedProposal(image: routingImage,
            point: CGPoint(x: 0.2, y: 0.4), wholeObject: false, instance: selected) {
                throw ImageEditError.format
            }
        try check(offline?.mask.isEmpty == false,
                  "unavailable optional model disabled the built-in selection fallback")
        do {
            _ = try ImageObjectSelection.resolvedProposal(image: routingImage,
                point: CGPoint(x: 0.2, y: 0.4), wholeObject: false, instance: selected) {
                    throw CancellationError()
                }
            throw NSError(domain: "selection swallowed model cancellation", code: 1)
        } catch is CancellationError {}
        for i in 0..<scores.count { scores[i] = 0.1 }
        try check(try ImagePromptedSegmentation.select(masks: logits, scores: scores, width: 24, height: 16,
            point: modelClick, wholeObject: false) == nil, "unconfident learned mask prevented Vision fallback")
        do {
            _ = try ImagePromptedSegmentation.select(masks: logits, scores: scores, width: 24, height: 16,
                point: CGPoint(x: .nan, y: 0.5), wholeObject: false)
            throw NSError(domain: "nonfinite model click accepted", code: 1)
        } catch ImageEditError.invalidMask {}

        // Context expands a whole by coverage, while first-click contour
        // refinement below keeps the confident fragment's semantic scope.
        func scored(_ pixels: [Int], _ score: Float, width: Int = 20, height: Int = 10)
            -> ImagePromptedSegmentation.ScoredMask {
            var mask = ImageEditMask(width: width, height: height)
            for pixel in pixels { mask.values[pixel] = 255 }
            return .init(mask: mask, score: score)
        }
        let fragment = scored(Array(40..<60), 0.7)
        let improved = scored(Array(30..<70), 0.8)
        try check(ImagePromptedSegmentation.broaderWhole(improved.mask, fragment.mask)?.values == improved.mask.values
                  && ImagePromptedSegmentation.broaderWhole(fragment.mask, improved.mask)?.values == improved.mask.values
                  && ImagePromptedSegmentation.broaderWhole(fragment.mask, scored(Array(100..<180), 0.99).mask)?.values == fragment.mask.values
                  && ImagePromptedSegmentation.broaderWhole(nil, improved.mask)?.values == improved.mask.values,
                  "whole context shrank, jumped to a neighbour, or dropped its only candidate")
        try check(ImagePromptedSegmentation.acceptWholeExpansion(part: fragment.mask, whole: improved.mask,
                      candidate: scored(Array(20..<80), 0.9).mask)
                  && ImagePromptedSegmentation.acceptWholeExpansion(part: fragment.mask, whole: improved.mask,
                      candidate: scored(Array(35..<80), 0.9).mask),
                  "coherent whole expansion could not retain a part while correcting uncertain fringe")
        for invalid in [fragment.mask, scored(Array(100..<180), 0.99).mask,
                        scored(Array(0..<55), 0.99).mask, scored(Array(40..<100), 0.99).mask,
                        scored(Array(0..<200), 0.99).mask,
                        scored(Array(20..<80), 0.99, width: 10, height: 20).mask] {
            try check(!ImagePromptedSegmentation.acceptWholeExpansion(part: fragment.mask,
                      whole: improved.mask, candidate: invalid),
                      "whole probe accepted shrink, neighbour, lost part/whole coverage, scene growth or wrong dimensions")
        }
        try check(!ImagePromptedSegmentation.acceptWholeExpansion(part: scored([], 0.9).mask,
                      whole: improved.mask, candidate: scored(Array(20..<80), 0.9).mask),
                  "empty clicked part permitted unanchored whole expansion")

        var probePart = ImageEditMask(width: 100, height: 100)
        for y in 45..<55 { for x in 45..<55 { probePart.values[y * 100 + x] = 255 } }
        let probeOrigin = CGPoint(x: 0.5, y: 0.5)
        let probes = ImagePromptedSegmentation.wholeProbePoints(part: probePart, point: probeOrigin)
        try check(probes.count == 12 && probes.contains(CGPoint(x: 0.5, y: 0.25))
                  && probes.allSatisfy { $0 != probeOrigin && (($0.x == 0.5) != ($0.y == 0.5)) },
                  "whole probes changed their bounded cardinal geometry or duplicated the original click")
        let clampedProbes = ImagePromptedSegmentation.wholeProbePoints(part: probePart, point: .zero)
        try check(clampedProbes.count <= 12 && clampedProbes.allSatisfy {
            (0..<1).contains($0.x) && (0..<1).contains($0.y) && $0 != .zero
        } && ImagePromptedSegmentation.wholeProbePoints(part: probePart, point: CGPoint(x: CGFloat.nan, y: 0)).isEmpty
          && ImagePromptedSegmentation.wholeProbePoints(part: scored([], 0.9).mask, point: probeOrigin).isEmpty,
                  "whole probes escaped the raster or accepted empty/nonfinite input")

        var interiorBox = ImageEditMask(width: 20, height: 10)
        for y in 4..<6 { for x in 8..<12 { interiorBox.values[y * 20 + x] = 255 } }
        guard let box = ImagePromptedSegmentation.contextBox(for: interiorBox) else {
            throw NSError(domain: "context box missing", code: 1)
        }
        try check(abs(box.minX - 0.3) < 0.000001 && abs(box.minY - 0.3) < 0.000001
                  && abs(box.maxX - 0.7) < 0.000001 && abs(box.maxY - 0.7) < 0.000001,
                  "context box did not double fragment bounds in normalized top-left coordinates")
        var edgeBox = ImageEditMask(width: 20, height: 10)
        for y in 0..<10 { for x in 0..<20 { edgeBox.values[y * 20 + x] = 255 } }
        try check(ImagePromptedSegmentation.contextBox(for: edgeBox) == CGRect(x: 0, y: 0, width: 1, height: 1)
                  && ImagePromptedSegmentation.contextBox(for: ImageEditMask(width: 20, height: 10)) == nil,
                  "context box escaped the image or invented bounds for an empty mask")
        guard let tightBox = ImagePromptedSegmentation.contextBox(for: interiorBox, margin: 0) else {
            throw NSError(domain: "tight contextual box missing", code: 1)
        }
        try check(abs(tightBox.minX - 0.4) < 0.000001 && abs(tightBox.minY - 0.4) < 0.000001
                  && abs(tightBox.maxX - 0.6) < 0.000001 && abs(tightBox.maxY - 0.6) < 0.000001,
                  "tight box changed the original contour bounds")
        for invalidMargin in [Double.nan, .infinity, -0.01, 1.01] {
            try check(ImagePromptedSegmentation.contextBox(for: interiorBox, margin: invalidMargin) == nil,
                      "invalid contextual box margin accepted")
        }

        // A tighter prompt may make small boundary corrections, but it must not
        // trade a confident part for another object or a much larger subject.
        let confidentFragment = scored(Array(40..<60), 0.9)
        for accepted in [scored(Array(41..<61), 0.875), scored(Array(40..<56), 0.9),
                         scored(Array(40..<65), 0.9)] {
            try check(ImagePromptedSegmentation.acceptContourRefinement(part: confidentFragment, refined: accepted),
                      "compatible confident contour correction was rejected")
        }
        for rejected in [scored(Array(40..<60), 0.86), scored(Array(40..<60), .nan),
                         scored(Array(40..<55), 0.99), scored(Array(40..<66), 0.99),
                         scored(Array(43..<63), 0.99), scored(Array(100..<120), 0.99),
                         scored(Array(40..<60), 0.99, width: 10, height: 20)] {
            try check(!ImagePromptedSegmentation.acceptContourRefinement(part: confidentFragment, refined: rejected),
                      "contour refinement lost confidence, scope, agreement or shape")
        }
        try check(!ImagePromptedSegmentation.acceptContourRefinement(part: fragment,
                      refined: scored(Array(40..<60), 0.84))
                  && ImagePromptedSegmentation.acceptContourRefinement(part: fragment,
                      refined: scored(Array(40..<60), 0.85))
                  && !ImagePromptedSegmentation.acceptContourRefinement(part: scored([], 0.9),
                      refined: confidentFragment), "contour confidence floor or empty-mask rejection changed")

        let wrongRank = try MLMultiArray(shape: [3, 8, 12], dataType: .float32)
        let wrongScores = try MLMultiArray(shape: [1, 2], dataType: .float32)
        for (badMasks, badScores) in [(wrongRank, scores), (logits, wrongScores)] {
            do {
                _ = try ImagePromptedSegmentation.selectCandidate(masks: badMasks, scores: badScores,
                    width: 24, height: 16, point: modelClick, wholeObject: false)
                throw NSError(domain: "malformed contextual model outputs accepted", code: 1)
            } catch ImageEditError.invalidMask {}
        }

        // A bright neutral material continues across dark joints within the
        // model's subject. Coloured neighbours, dark apertures and matching
        // paint outside that subject remain excluded.
        let nw = 120, nh = 80
        var neutral = [UInt8](repeating: 255, count: nw * nh * 4)
        var neutralPart = ImageEditMask(width: nw, height: nh), neutralWhole = neutralPart
        for y in 0..<nh { for x in 0..<nw {
            let p = y * nw + x
            let first = (10..<40).contains(x) && (10..<70).contains(y)
            let second = (60..<100).contains(x) && (10..<70).contains(y)
            let outside = x >= 112
            let hole = (72..<86).contains(x) && (30..<45).contains(y)
            let rgb: [UInt8] = hole ? [15, 15, 15] : first || second || outside ? [215, 215, 215] : [25, 120, 50]
            for c in 0..<3 { neutral[p * 4 + c] = rgb[c] }
            if first { neutralPart.values[p] = 255 }
            if (10..<105).contains(x) && (10..<70).contains(y) { neutralWhole.values[p] = 255 }
        } }
        let continued = try ImagePromptedSegmentation.neutralSurface(image: image(neutral, nw, nh),
            part: neutralPart, whole: neutralWhole, point: CGPoint(x: 0.2, y: 0.5))
        try check(continued?.values[20 * nw + 80] == 255 && continued?.values[35 * nw + 79] == 0
                  && continued?.values[35 * nw + 50] == 0 && continued?.values[35 * nw + 115] == 0,
                  "neutral surface continuation lost a matching island or crossed material/model boundaries")
        let unchangedPart = neutralPart.values, unchangedWhole = neutralWhole.values
        _ = try ImagePromptedSegmentation.neutralSurface(image: image(neutral, nw, nh),
            part: neutralPart, whole: neutralWhole, point: CGPoint(x: 0.42, y: 0.5))
        try check(neutralPart.values == unchangedPart && neutralWhole.values == unchangedWhole,
                  "surface continuation mutated its semantic proposals")
    }

}
