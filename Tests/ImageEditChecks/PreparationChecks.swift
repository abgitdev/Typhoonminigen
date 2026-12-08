import Foundation
import CoreGraphics

extension Checks {
    static func preparationChecks() throws {
        do {
        // Selected canvas edges must use generated interior rather than a
        // decoder's grey strip, without resurrecting original edge subjects.
        let fw = 128, fh = 96
        var frameSelection = ImageEditMask(width: fw, height: fh)
        var frameSource = try ImageEditRaster(image(Array(repeating: [UInt8(25), 115, 175, 255], count: fw * fh).flatMap { $0 }, fw, fh))
        for y in 0..<fh { for x in 32..<64 {
            let p = y * fw + x; frameSelection.values[p] = 255
            frameSource.pixels[p * 4] = 220
        } }
        var frameCandidate = try ImageEditRaster(image(Array(repeating: [UInt8(25), 115, 175, 255], count: fw * fh).flatMap { $0 }, fw, fh))
        for y in 0..<4 { for x in 0..<fw {
            let p = y * fw + x
            for c in 0..<3 { frameCandidate.pixels[p * 4 + c] = 105 }
        } }
        let repairedFrame = try frameCandidate.repairingDecodedBorderStrips(context: frameSource, selection: frameSelection)
        try check(repairedFrame.pixels[32 * 4] == 25 && repairedFrame.pixels[32 * 4 + 1] == 115,
                  "selected decoder border copied the old source subject or retained a grey frame")
        var changedSelectedSource = frameSource
        for p in frameSelection.values.indices where frameSelection.values[p] > 0 {
            for c in 0..<3 { changedSelectedSource.pixels[p * 4 + c] = UInt8(50 + c * 60) }
        }
        try check(try frameCandidate.repairingDecodedBorderStrips(context: changedSelectedSource, selection: frameSelection).pixels == repairedFrame.pixels,
                  "decoder border detection reads selected source-object RGB")
        try check(try frameCandidate.repairingDecodedBorderStrips(context: frameCandidate, selection: frameSelection).pixels == frameCandidate.pixels,
                  "a pre-existing source border was falsely repaired")
        var allSelected = frameSelection; allSelected.values = Array(repeating: 255, count: fw * fh)
        try check(try frameCandidate.repairingDecodedBorderStrips(context: frameSource, selection: allSelected).pixels == frameCandidate.pixels,
                  "border repair fabricated evidence without unselected context")
        // Each canvas edge must use the same detector and generated donor rule.
        for edge in 0..<4 {
            let length = edge < 2 ? fw : fh
            func edgeIndex(_ along: Int, _ depth: Int) -> Int {
                switch edge {
                case 0: return depth * fw + along
                case 1: return (fh - 1 - depth) * fw + along
                case 2: return along * fw + depth
                default: return along * fw + fw - 1 - depth
                }
            }
            var selection = ImageEditMask(width: fw, height: fh)
            var source = try ImageEditRaster(image(Array(repeating: [UInt8(25), 115, 175, 255], count: fw * fh).flatMap { $0 }, fw, fh))
            var candidate = source
            for along in 0..<length {
                if along >= length / 4 && along < length / 2 {
                    for depth in 0..<(edge < 2 ? fh : fw) {
                        let p = edgeIndex(along, depth)
                        selection.values[p] = 255
                        source.pixels[p * 4] = 220
                    }
                }
                for depth in 0..<4 {
                    let p = edgeIndex(along, depth)
                    for c in 0..<3 { candidate.pixels[p * 4 + c] = 105 }
                }
            }
            let repaired = try candidate.repairingDecodedBorderStrips(context: source, selection: selection)
            for along in 0..<length { for depth in 0..<4 {
                let p = edgeIndex(along, depth)
                try check(Array(repaired.pixels[p * 4..<p * 4 + 4]) == [25,115,175,255],
                          "decoder repair differs across top/bottom/left/right or restores selected source")
            } }
            // A real source frame remains a frame when only its interior changes.
            let framedSource = candidate
            var framedCandidate = candidate
            for along in 0..<length { for depth in 4..<(edge < 2 ? fh : fw) {
                let p = edgeIndex(along, depth)
                for c in 0..<3 { framedCandidate.pixels[p * 4 + c] = UInt8(40 + c * 75) }
            } }
            try check(try framedCandidate.repairingDecodedBorderStrips(context: framedSource, selection: selection).pixels == framedCandidate.pixels,
                      "legitimate source frame erased when generated interior color changes")
        }
        // Two adjacent decoded strips must not leave their overlapping corner.
        var cornerSelection = ImageEditMask(width: fw, height: fh)
        let blank = try ImageEditRaster(image(Array(repeating: [UInt8(25), 115, 175, 255], count: fw * fh).flatMap { $0 }, fw, fh))
        var cornerSource = blank
        var boxedCandidate = blank
        for y in 0..<fh { for x in 0..<fw {
            let p = y * fw + x
            if x >= fw - 16 && y < 16 {
                cornerSelection.values[p] = 255
                cornerSource.pixels[p * 4] = 220
            }
            if x < 4 || y < 4 || x >= fw - 4 || y >= fh - 4 {
                for c in 0..<3 { boxedCandidate.pixels[p * 4 + c] = 105 }
            }
        } }
        let repairedBox = try boxedCandidate.repairingDecodedBorderStrips(context: cornerSource, selection: cornerSelection)
        try check(repairedBox.pixels == blank.pixels,
                  "combined decoder strips retain a grey canvas corner or source object")
        for p in cornerSelection.values.indices where cornerSelection.values[p] > 0 {
            for c in 0..<3 { cornerSource.pixels[p * 4 + c] = UInt8(45 + c * 65) }
        }
        try check(try boxedCandidate.repairingDecodedBorderStrips(context: cornerSource, selection: cornerSelection).pixels == repairedBox.pixels,
                  "combined-strip corner repair reads selected source object pixels")
        }
        do {
            // Several independent unselected tiles prove one softened decoder
            // depth. The selected hair tile has no readable source evidence,
            // but its candidate corroborates the same band and sky transition.
            let bw = 384, bh = 192
            let sky: [UInt8] = [30, 115, 175, 255]
            var source = try ImageEditRaster(image(Array(repeating: sky, count: bw * bh).flatMap { $0 }, bw, bh))
            var candidate = source
            var selected = ImageEditMask(width: bw, height: bh)
            let strip: [[UInt8]] = [[105,105,105], [102,106,104], [108,108,106], [109,109,109],
                                   [85,108,122], [65,110,140], [45,113,157]]
            for y in 0..<bh { for x in 0..<bw {
                let p = y * bw + x
                if x >= 128 && x < 192 || x >= 256 && x < 320 {
                    selected.values[p] = 255
                    if x < 192 { for c in 0..<3 { source.pixels[p * 4 + c] = UInt8(200 - c * 40) } }
                }
                if y < strip.count { for c in 0..<3 { candidate.pixels[p * 4 + c] = strip[y][c] } }
                // An isolated pre-existing selected frame has another depth.
                // Matching the global grey color alone must not propagate it.
                if x >= 256 && x < 320 {
                    for c in 0..<3 {
                        let value = y < 2 ? strip[0][c] : sky[c]
                        source.pixels[p * 4 + c] = value; candidate.pixels[p * 4 + c] = value
                    }
                }
                // An unselected legitimate edge with the same soft profile
                // supplies no candidate-only mismatch and must remain exact.
                if x >= 320, y < strip.count {
                    for c in 0..<3 { source.pixels[p * 4 + c] = strip[y][c] }
                }
            } }
            let repaired = try candidate.repairingDecodedBorderStrips(context: source, selection: selected)
            for y in 0..<strip.count { for x in 128..<192 {
                let p = y * bw + x
                try check(Array(repaired.pixels[p * 4..<p * 4 + 4]) == sky,
                          "proven same-edge decoder depth leaves a selected old-hair patch")
            } }
            for y in 0..<strip.count { for x in 256..<bw {
                let p = y * bw + x
                try check(Array(repaired.pixels[p * 4..<p * 4 + 4]) == Array(candidate.pixels[p * 4..<p * 4 + 4]),
                          "decoder consensus propagates into an isolated natural or legitimate source edge")
            } }
            var corruptedSource = source
            for p in selected.values.indices where selected.values[p] > 0 {
                for c in 0..<3 { corruptedSource.pixels[p * 4 + c] = UInt8((p * 31 + c * 43) % 256) }
            }
            try check(try candidate.repairingDecodedBorderStrips(context: corruptedSource, selection: selected).pixels == repaired.pixels,
                      "propagated decoder depth reads selected source RGB")
            var allSelected = selected; allSelected.values = Array(repeating: 255, count: bw * bh)
            try check(try candidate.repairingDecodedBorderStrips(context: source, selection: allSelected).pixels == candidate.pixels,
                      "decoder consensus fabricates evidence for an all-selected canvas")
        }
        let w = 160, h = 128
        var selection = ImageEditMask(width: w, height: h)
        for y in 40..<88 { for x in 40..<112 { selection.values[y * w + x] = 255 } }
        selection.values[64 * w + 39] = 40
        let saved = selection.values
        let protection = ImageEditMask(width: w, height: h)
        let region = selection.removalRegion(softness: 12, protection: protection)
        try check(selection.values == saved, "removal changed the user's selection")
        try check(region.values[64 * w + 19] == 255 && region.values[64 * w + 18] == 0,
                  "removal working margin is not bounded")
        let background = [UInt8(40), 65, 35, 255]
        var bytes = Array(repeating: background, count: w * h).flatMap { $0 }
        for i in selection.values.indices where selection.values[i] > 0 {
            bytes[i * 4] = 230; bytes[i * 4 + 1] = 20; bytes[i * 4 + 2] = 15
        }
        let original = try ImageEditRaster(image(bytes, w, h))
        var guarded = protection
        for y in 24..<100 { for x in 108..<128 { guarded.values[y * w + x] = 1 } }
        let protectedRegion = selection.removalRegion(softness: 32, protection: guarded)
        for i in guarded.values.indices where guarded.values[i] > 0 {
            try check(protectedRegion.values[i] == 0, "removal mask overwrote protected pixels")
        }
        for i in selection.values.indices where selection.values[i] > 0 && guarded.values[i] == 0 {
            try check(protectedRegion.values[i] == 255,
                      "protected-adjacent or maximum-softness removal retains an object rim")
        }
        // Subtracted pixels are already zero in the working region. A full-strength
        // removal core must never grant permission to bring them back.
        var subtractedRegion = protectedRegion
        subtractedRegion.values[64 * w + 64] = 0
        for softness in [0, 1, 12, 24, 32] {
            let working = selection.removalRegion(softness: softness, protection: protection)
            for i in selection.values.indices where selection.values[i] > 0 {
                try check(working.values[i] == 255, "removal core is not full strength")
            }
        }
        try check(protection.removalRegion(softness: 12, protection: protection).isEmpty,
                  "removal made an empty selection editable")
        var large = ImageEditMask(width: 1024, height: 320)
        for y in 140..<180 { for x in 200..<800 { large.values[y * large.width + x] = 255 } }
        let largeRegion = large.removalRegion(softness: 12,
            protection: ImageEditMask(width: large.width, height: large.height))
        try check(largeRegion.values[160 * large.width + 164] == 255 &&
                  largeRegion.values[160 * large.width + 163] == 0,
                  "large removal omits its bounded contact-shadow clearance")
        try check(largeRegion.values[280 * large.width + 500] == 0,
                  "removal invented an unselected shadow region")
        var huge = ImageEditMask(width: 1536, height: 320)
        for y in 140..<180 { for x in 256..<1280 { huge.values[y * huge.width + x] = 255 } }
        let hugeRegion = huge.removalRegion(softness: 32,
            protection: ImageEditMask(width: huge.width, height: huge.height))
        try check(hugeRegion.values[160 * huge.width + 194] == 255 &&
                  hugeRegion.values[160 * huge.width + 193] == 0,
                  "removal does not use its size-aware bounded clearance")
        // Distant shadows still require painting; only the bounded contact-shadow
        // clearance is automatic and visible in the working selection.
        var withShadow = large
        for y in 220..<260 { for x in 500..<700 { withShadow.values[y * large.width + x] = 255 } }
        let explicitShadowRegion = withShadow.removalRegion(softness: 12,
            protection: ImageEditMask(width: large.width, height: large.height))
        try check(explicitShadowRegion.values[240 * large.width + 600] == 255,
                  "explicit shadow selection was omitted or blended back into removal")
        try check(explicitShadowRegion.values[300 * large.width + 600] == 0,
                  "manual shadow enlarged the margin beyond contour blending")
        var edge = selection
        for y in 0..<h { edge.values[y * w] = 255 }
        let edgeCommit = edge.removalRegion(softness: 12, protection: protection)
        try check(edgeCommit.values[0] == 255, "removal retained source at image frame")

        // An erased object must not survive in the reference conditioning,
        // regardless of its colour, alpha, or partially painted mask coverage.
        let sanitized = try original.removalReference(mask: region)
        var different = original
        for i in region.values.indices where region.values[i] > 0 {
            different.pixels[i * 4] = 0
            different.pixels[i * 4 + 1] = 255
            different.pixels[i * 4 + 2] = 240
            different.pixels[i * 4 + 3] = 50
        }
        try check(try different.removalReference(mask: region).pixels == sanitized.pixels,
                  "removed source object still influences reference pixels")
        for i in region.values.indices {
            let actual = Array(sanitized.pixels[i * 4..<i * 4 + 4])
            try check(actual == (region.values[i] > 0 ? background : Array(original.pixels[i * 4..<i * 4 + 4])),
                      "background preparation leaks object or changes unselected context")
        }
        // Protection and subtraction remain exact, even inside a surrounding hole.
        let protectedReference = try original.removalReference(mask: subtractedRegion)
        for i in subtractedRegion.values.indices where subtractedRegion.values[i] == 0 {
            try check(Array(protectedReference.pixels[i * 4..<i * 4 + 4]) == Array(original.pixels[i * 4..<i * 4 + 4]),
                      "reference preparation changed protected or excluded pixels")
        }
        for (rw, rh) in [(1, 17), (17, 1), (321, 203)] {
            let flat = try ImageEditRaster(image(Array(repeating: background, count: rw * rh).flatMap { $0 }, rw, rh))
            var holes = ImageEditMask(width: rw, height: rh)
            for i in holes.values.indices where i % 3 != 0 { holes.values[i] = 1 }
            let prepared = try flat.removalReference(mask: holes)
            try check(prepared.pixels == flat.pixels, "thin, frame-edge or disconnected removal changes flat background")
        }
        let fullReference = try ImageEditPreparedContext(source: original, generationMask: selection,
            operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
        try check(fullReference.crop.x == 0 && fullReference.crop.y == 0 &&
                  fullReference.crop.width == w && fullReference.crop.height == h &&
                  fullReference.reference.pixels == original.letterboxedInstructionReference(canvasWidth: fullReference.renderWidth,
                      canvasHeight: fullReference.renderHeight).raster.pixels,
                  "native instruction editing does not preserve full-image reference")
        let boxedSource = try ImageEditRaster(image(Array(repeating: UInt8(255), count: 128 * 96 * 4), 128, 96))
        let boxed = try boxedSource.letterboxedInstructionReference(canvasWidth: 768, canvasHeight: 512)
        try check(boxed.contentBounds == [42, 0, 683, 512] &&
                  boxed.raster.width * boxed.raster.height == 768 * 512,
                  "instruction reference does not aspect-fit complete source into the 9B canvas")
        // Decode/unpadding reads the exact viewport, then compositor restores
        // native geometry. Sentinel padding must never enter the edited pixels.
        var padded = fullReference.reference
        if let bounds = fullReference.instructionContentBounds {
            for y in 0..<padded.height { for x in 0..<padded.width {
                let p = (y * padded.width + x) * 4
                let inside = x >= bounds[0] && x < bounds[0] + bounds[2] && y >= bounds[1] && y < bounds[1] + bounds[3]
                padded.pixels[p] = inside ? 91 : 233
                padded.pixels[p + 1] = inside ? 74 : 7
                padded.pixels[p + 2] = inside ? 55 : 201
                padded.pixels[p + 3] = 255
            } }
            let unpadded = try ImageEditRaster(fullReference.instructionViewportCandidate(padded.image()).image)
            try check(unpadded.width == bounds[2] && unpadded.height == bounds[3], "instruction unpadding loses viewport bounds")
            for p in 0..<(unpadded.width * unpadded.height) {
                try check(unpadded.pixels[p * 4] == 91, "instruction unpadding copies stretched edge padding")
            }
            let normal = try ImageEditRaster(fullReference.instructionViewportCandidate(boxed.raster.image()).image)
            let scaleX = Double(boxed.raster.width) / Double(fullReference.renderWidth)
            try check(abs(Double(normal.width) - Double(bounds[2]) * scaleX) <= 1,
                      "instruction unpadding ignores actual engine image size")
            let native = try fullReference.compositingCandidate(padded.image())
            try check(native.width == fullReference.crop.width && native.height == fullReference.crop.height,
                      "mapped instruction crop is not returned at native composite geometry")
        } else { throw NSError(domain: "instruction viewport missing", code: 1) }
        // A translated portrait can otherwise admit the original bottom
        // letterbox after registration. Selected-edge RGB is not evidence for
        // either the translation or the generated interior boundary donor.
        do {
            let pw = 416, ph = 624
            var portraitBytes = [UInt8](repeating: 255, count: pw * ph * 4)
            for y in 0..<ph { for x in 0..<pw {
                let p = (y * pw + x) * 4
                portraitBytes[p] = UInt8(30 + (x * 11 + y * 5) % 125)
                portraitBytes[p + 1] = UInt8(30 + (x * 3 + y * 13) % 125)
                portraitBytes[p + 2] = UInt8(30 + (x * 5 + y * 7) % 125)
            } }
            let portrait = try ImageEditRaster(image(portraitBytes, pw, ph))
            var edgeSelection = ImageEditMask(width: pw, height: ph)
            for y in (ph - 24)..<ph { for x in 96..<320 { edgeSelection.values[y * pw + x] = 255 } }
            let context = try ImageEditPreparedContext(source: portrait, generationMask: edgeSelection,
                operation: .modify, maximumArea: 1_032_192, maskedFallback: false)
            let bounds = context.instructionContentBounds!
            try check(bounds == [0, 8, 800, 1200], "portrait shifted-letterbox fixture lost native decoder geometry")
            var translated = context.reference
            let dx = 9, dy = 7
            for y in 0..<translated.height { for x in 0..<translated.width {
                let p = (y * translated.width + x) * 4
                let inside = x >= bounds[0] && x < bounds[0] + bounds[2]
                    && y >= bounds[1] && y < bounds[1] + bounds[3]
                if inside {
                    let sx = max(0, min(translated.width - 1, x - dx))
                    let sy = max(0, min(translated.height - 1, y - dy))
                    for c in 0..<4 { translated.pixels[p + c] = context.reference.pixels[(sy * translated.width + sx) * 4 + c] }
                } else {
                    translated.pixels[p] = 233; translated.pixels[p + 1] = 7
                    translated.pixels[p + 2] = 201; translated.pixels[p + 3] = 255
                }
            } }
            let mapped = try context.instructionViewportCandidate(translated.image())
            try check(mapped.translationX == Double(dx) && mapped.translationY == Double(dy),
                      "shifted letterbox fixture lacks independently detected registration")
            let raster = try ImageEditRaster(mapped.image)
            for p in 0..<(raster.width * raster.height) {
                try check(raster.pixels[p * 4] != 233, "registered selected-edge candidate contains recorded letterbox padding")
            }
            let lastRows = (raster.height - 8)..<raster.height
            let rowSignatures = lastRows.map { y in
                Data(raster.pixels[(y * raster.width + 100) * 4..<(y * raster.width + 700) * 4])
            }
            try check(Set(rowSignatures).count >= 7,
                "registered selected bottom edge repeats one generated donor row")
            let columnSignatures = ((raster.width - 10)..<raster.width).map { x in
                Data((100..<1100).flatMap { y in Array(raster.pixels[(y * raster.width + x) * 4..<(y * raster.width + x) * 4 + 4]) })
            }
            try check(Set(columnSignatures).count >= 9,
                "registered right edge repeats one generated donor column")
            var changedSource = portrait
            for p in edgeSelection.values.indices where edgeSelection.values[p] > 0 {
                for c in 0..<3 { changedSource.pixels[p * 4 + c] = UInt8((p * 31 + c * 47) % 256) }
            }
            let changedContext = try ImageEditPreparedContext(source: changedSource, generationMask: edgeSelection,
                operation: .modify, maximumArea: 1_032_192, maskedFallback: false)
            let changed = try changedContext.instructionViewportCandidate(translated.image())
            try check(changed.translationX == mapped.translationX && changed.translationY == mapped.translationY
                && ImageEditRaster(changed.image).pixels == raster.pixels,
                "registered selected-edge padding clamp reads original selected object RGB")
        }
        // Independent asymmetric RGBA fiducials prove source top/bottom/left/
        // right orientation through CGContext resizing and CGImage unpadding.
        let fw = 70, fh = 42
        let corners: [[UInt8]] = [[230, 12, 18, 255], [26, 210, 47, 255],
                                 [28, 49, 228, 255], [231, 219, 35, 255]]
        var fiducialBytes = [UInt8](repeating: 255, count: fw * fh * 4)
        for y in 0..<fh { for x in 0..<fw {
            let rgb = corners[(y < fh / 2 ? 0 : 2) + (x < fw / 2 ? 0 : 1)]
            for c in 0..<4 { fiducialBytes[(y * fw + x) * 4 + c] = rgb[c] }
        } }
        let fiducial = try ImageEditRaster(image(fiducialBytes, fw, fh))
        var fiducialMask = ImageEditMask(width: fw, height: fh)
        fiducialMask.values[(fh / 2) * fw + fw / 2] = 255
        let fiducialContext = try ImageEditPreparedContext(source: fiducial,
            generationMask: fiducialMask, operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
        for scale in [1, 2] {
            let canvas = try fiducial.letterboxedInstructionReference(
                canvasWidth: fiducialContext.renderWidth / scale,
                canvasHeight: fiducialContext.renderHeight / scale)
            let unpadded = try ImageEditRaster(fiducialContext.compositingCandidate(canvas.raster.image()))
            for (index, point) in [(0, (0.2, 0.2)), (1, (0.8, 0.2)), (2, (0.2, 0.8)), (3, (0.8, 0.8))] {
                let x = Int(Double(unpadded.width) * point.0), y = Int(Double(unpadded.height) * point.1)
                for c in 0..<4 {
                    try check(abs(Int(unpadded.pixels[(y * unpadded.width + x) * 4 + c]) - Int(corners[index][c])) <= 1,
                              "letterbox/unpadding inverts asymmetric fiducial geometry/channel order")
                }
            }
        }
        var full = ImageEditMask(width: w, height: h)
        full.values = Array(repeating: 255, count: w * h)
        do { _ = try original.removalReference(mask: full); throw NSError(domain: "full selection accepted without background", code: 1) }
        catch ImageEditError.invalidMask {}
        print("PASS: removal reference excludes selected source, preserves context/protection, handles thin and edge selections")

        // A small subject should receive the working pixels, without losing
        // any selected component or moving a left-hand edit to its neighbour.
        for bounds in [(40, 220, 240, 400), (1100, 40, 1300, 100), (0, 700, 30, 735)] {
            var area = ImageEditMask(width: 1312, height: 736)
            for y in bounds.1..<bounds.3 { for x in bounds.0..<bounds.2 { area.values[y * area.width + x] = 255 } }
            try check(area.pixelBounds == [bounds.0, bounds.1, bounds.2 - bounds.0, bounds.3 - bounds.1],
                      "recorded selection bounds differ from painted pixels")
            let focused = try ImageEditCrop(mask: area)
            try check(focused.width * focused.height < area.width * area.height / 2,
                      "focused edit still spends the budget on unrelated context")
            try check(focused.x <= bounds.0 && focused.y <= bounds.1
                && focused.x + focused.width >= bounds.2 && focused.y + focused.height >= bounds.3,
                "focused crop clips a selected edge")
            let size = focused.renderSize(maxArea: 768 * 512)
            try check(size.width * size.height <= 768 * 512, "focused edit bypasses the 9B budget")
            let scene = try ImageEditRaster(image(Array(repeating: [UInt8(40), 65, 35, 255], count: area.width * area.height).flatMap { $0 }, area.width, area.height))
            let painted = try scene.composite(image(Array(repeating: [UInt8(230), 20, 15, 255], count: 64 * 64).flatMap { $0 }, 64, 64), mask: area, crop: focused)
            for i in area.values.indices {
                try check(painted.pixels[i * 4] == (area.values[i] > 0 ? 230 : 40),
                          "focused compositing moves/leaks the selection")
            }
            let prompt = ImageEditAddition.instruction("a red car", mask: area, crop: focused)
            try check(prompt.contains("a red car") && prompt.contains("separate from any existing subject"),
                      "Add loses user intent or asks to replace the existing subject")
        }
        // Add object instructions must not introduce a human/portrait prior.
        // A positive human request keeps its exact wording ("two women").
        do {
            var selection = ImageEditMask(width: 100, height: 100)
            for y in 70..<90 { for x in 70..<90 { selection.values[y * 100 + x] = 255 } }
            var canvas = ImageEditMask(width: 100, height: 100)
            canvas.values = Array(repeating: 255, count: 10_000)
            let full = try ImageEditCrop(mask: canvas)
            let expectedHuman = "Add a new, additional subject in the lower right area of this image: two women"
                + ". The new subject must be separate from any existing subject. Keep existing objects unchanged."
                + " Match the existing camera framing, perspective, subject scale and soft lighting. People beside an existing person must have comparable head size and the same portrait framing."
                + " Continue the background naturally around the new subject with integrated contact shadows. Do not render a miniature, pasted cut-out, outline, frame or border."
            try check(ImageEditAddition.instruction("two women", mask: selection, crop: full) == expectedHuman,
                      "positive human Add changed the exact framing instruction")
            for request in ["A small pale ceramic bowl on the stone tabletop, with a soft contact shadow.",
                            "a bowl with no people", "no people; add a bowl", "not a woman, a small bowl",
                            "a bowl beside the existing man", "a bowl; preserve existing people",
                            "a bowl to the right of the existing man", "a bowl for the existing person",
                            "a bowl between existing people"] {
                let instruction = ImageEditAddition.instruction(request, mask: selection, crop: full)
                try check(instruction.contains(request) && instruction.contains("camera framing, perspective, subject scale and soft lighting"),
                          "object Add lost the request or generic camera/perspective/lighting guidance")
                try check(!instruction.contains("People beside an existing person") && !instruction.contains("comparable head size")
                          && !instruction.contains("same portrait framing"),
                          "object or negated-human Add introduced new people/head-size/portrait guidance")
            }
            for request in ["add a person beside the existing vase", "a woman to the right"] {
                let human = ImageEditAddition.instruction(request, mask: selection, crop: full)
                try check(human == expectedHuman.replacingOccurrences(of: "two women", with: request),
                          "positive person Add changed the exact existing matching-scale portrait instruction")
            }
        }
        print("PASS: focused edit coverage, left/right edges, exact outside pixels and bounded resolution")

        func crop(_ width: Int, _ height: Int) throws -> ImageEditCrop {
            var all = ImageEditMask(width: width, height: height)
            all.values = Array(repeating: 255, count: width * height)
            return try ImageEditCrop(mask: all)
        }
        for (width, height) in [(1024, 768), (1312, 736)] {
            let size = try crop(width, height).renderSize()
            try check(size.width * size.height >= Int(Double(1024 * 1024) * 0.94),
                      "edit crop wastes the near-one-megapixel working budget")
        }
        let measuredLarger = try crop(1100, 1100).renderSize(maxArea: 1_250_000)
        try check(measuredLarger.width * measuredLarger.height > 1024 * 1024 &&
            measuredLarger.width * measuredLarger.height <= 1_250_000,
            "higher measured edit budget is silently capped to the old 1MP canvas")
        for (width, height) in [(120, 160), (4000, 4000), (2048, 256), (256, 2048), (1312, 736)] {
            for area in [1024 * 1024, ReferenceSize.lowRAMMaxArea] {
                let size = try crop(width, height).renderSize(maxArea: area)
                try check(size.width * size.height <= area, "edit exceeds model/RAM area budget")
                try check(size.width >= 512 && size.height >= 512 && size.width <= 1536 && size.height <= 1536,
                          "unsafe edit sides")
                try check(size.width % 32 == 0 && size.height % 32 == 0, "edit breaks pixel-row alignment")
            }
        }

        // The production prefill, geometry and safe canvas are reusable without
        // models. No mask component is lost to the focused context window.
        let prepared = try ImageEditPreparedContext(source: original, generationMask: region,
            operation: .remove, maximumArea: 1024 * 1024, maskedFallback: true)
        let altered = try ImageEditPreparedContext(source: different, generationMask: region,
            operation: .remove, maximumArea: 1024 * 1024, maskedFallback: true)
        try check(prepared.reference.pixels == altered.reference.pixels,
                  "production preparation lets the removed object's pixels influence conditioning")
        try check(prepared.renderWidth * prepared.renderHeight >= Int(Double(1024 * 1024) * 0.94),
                  "small production edit is rendered below its useful detail budget")
        let replacementRegion = selection.replacementInstructionRegion(softness: 12, protection: guarded)
        for i in selection.values.indices {
            if selection.values[i] > 0 && guarded.values[i] == 0 {
                try check(replacementRegion.values[i] == 255,
                          "replacement retains original subject pixels at its boundary")
            }
            if guarded.values[i] > 0 {
                try check(replacementRegion.values[i] == 0, "replacement overwrites protection")
            }
        }
        let replacement = try ImageEditPreparedContext(source: original, generationMask: replacementRegion,
            operation: .replace, maximumArea: 768 * 512, maskedFallback: true)
        try check(replacement.reference.pixels == original.cropped(to: replacement.crop).pixels,
                  "replacement loses the existing source's composition and identity conditioning")
        try check(replacement.renderWidth * replacement.renderHeight <= 768 * 512,
                  "preparation bypasses the measured 9B memory cap")
        try check(replacement.localMask.pixelBounds != nil, "preparation loses replacement selection")
        // Match the engine's actual resize + threshold + packed-centre sampling,
        // independently of the pooling implementation. Tiny disconnected edits
        // in a downsampled photograph must still receive full denoising.
        var tiny = ImageEditMask(width: 2048, height: 1024)
        let points = [(3, 2), (901, 447), (2039, 1018)]
        for (x, y) in points { tiny.values[y * tiny.width + x] = 1 }
        let conservative = tiny.denoisingCoverage(renderWidth: 1024, renderHeight: 768)
        let maskContext = CGContext(data: nil, width: 1024, height: 768,
            bitsPerComponent: 8, bytesPerRow: 1024, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        maskContext.interpolationQuality = .high
        maskContext.draw(try conservative.image(), in: CGRect(x: 0, y: 0, width: 1024, height: 768))
        let resized = maskContext.makeImage()!
        let maskData = resized.dataProvider!.data!
        let maskBytes = CFDataGetBytePtr(maskData)!
        for (x, y) in points {
            let gx = Int((Double(x) + 0.5) / 2048 * 64), gy = Int((Double(y) + 0.5) / 1024 * 48)
            for sy in (gy * 16 + 7)...(gy * 16 + 8) {
                for sx in (gx * 16 + 7)...(gx * 16 + 8) {
                    try check(maskBytes[sy * resized.bytesPerRow + sx] >= 128,
                              "downsampled disconnected selection disappears on the engine's packed mask grid")
                }
            }
        }
        try check(tiny.values.filter { $0 > 0 }.count == 3,
                  "denoising coverage changes the original visible selection")
        try instructionGeometrySharpnessChecks()
        print("PASS: per-operation preparation, visible shadow clearance and caller-supplied model budget")
    }

    static func instructionRegistrationEdgeChecks() throws {
        // Both axes and signs use actual half-open recorded viewport centres.
        // Non-grid scales deliberately leave fractional endpoints, and corner
        // membership is the product of these independently monotone axes.
        for (origin, length, scale) in [(0, 992, 1.0), (10, 1196, 1.0),
            (8, 1200, 1.0), (8, 1200, 0.983), (10, 1196, 1.017)] {
            let count = Int((Double(length) * scale).rounded())
            let originalFirst = max(0, Int(ceil(Double(origin) * scale - 0.5)))
            let originalLast = Int(ceil(Double(origin + length) * scale - 0.5)) - 1
            for shift in [-16.0, -9, -7, -2, 0, 2, 7, 9, 16] {
                let first = max(originalFirst, Int(ceil(Double(origin) * scale - 0.5 + shift)))
                let last = min(originalLast, Int(ceil(Double(origin + length) * scale - 0.5 + shift)) - 1)
                var positions = [Double]()
                for i in 0..<count {
                    let u = (Double(origin) + (Double(i) + 0.5) * Double(length) / Double(count)) * scale - 0.5
                    let q = ImageEditPreparedContext.instructionRegisteredSample(u, translation: shift,
                        originalFirst: originalFirst, originalLast: originalLast, first: first, last: last)
                    try check(q >= Double(first) && q <= Double(last), "edge registration samples recorded padding")
                    if let prior = positions.last {
                        try check(q >= prior, "edge registration reverses source geometry")
                    }
                    let distance = shift > 0 ? Double(originalLast) - u : u - Double(originalFirst)
                    let legacy = min(Double(last), max(Double(first), u + shift))
                    if shift == 0 || distance >= min(64, max(16, abs(shift) * 4)) {
                        try check(q == legacy, "edge taper moves accepted interior or no-shift geometry")
                    }
                    positions.append(q)
                }
                if shift != 0 {
                    let clipped = shift > 0 ? Array(positions.suffix(8)) : Array(positions.prefix(8))
                    try check(Set(clipped).count >= 7, "edge registration stretches one donor into repeated rows")
                    let opposite = shift > 0 ? positions.first! : positions.last!
                    let u = shift > 0 ? (Double(origin) + 0.5 * Double(length) / Double(count)) * scale - 0.5 :
                        (Double(origin) + (Double(count) - 0.5) * Double(length) / Double(count)) * scale - 0.5
                    try check(opposite == min(Double(last), max(Double(first), u + shift)),
                        "positive translation reintroduces the opposite decoder prefix")
                }
            }
        }
        // Unsupported tiny viewports fall back to a plain bounded clamp, not a fold.
        try check(ImageEditPreparedContext.instructionRegisteredSample(30, translation: 16,
            originalFirst: 0, originalLast: 31, first: 16, last: 31) == 31,
            "small viewport fabricated an edge registration warp")
    }

    static func instructionGeometrySharpnessChecks() throws {
        try instructionRegistrationEdgeChecks()
        // Every required aspect plus odd sizes. Deliberately non-grid decoded
        // dimensions exercise centre membership independently of preparation.
        let aspects = [(1024, 1024), (832, 1248), (1248, 832), (768, 1024),
            (720, 1280), (1280, 720), (833, 1249), (1001, 667)]
        let rgb: [UInt8] = [91, 74, 55, 255]
        for (w, h) in aspects {
            let source = try ImageEditRaster(image(Array(repeating: rgb, count: w * h).flatMap { $0 }, w, h))
            var all = ImageEditMask(width: w, height: h)
            all.values = Array(repeating: 255, count: w * h)
            let prepared = try ImageEditPreparedContext(source: source, generationMask: all,
                operation: .modify, maximumArea: 768 * 512, maskedFallback: false)
            let bounds = prepared.instructionContentBounds!
            let aw = prepared.renderWidth - 17, ah = prepared.renderHeight - 13
            let sx = Double(aw) / Double(prepared.renderWidth), sy = Double(ah) / Double(prepared.renderHeight)
            var pixels = [UInt8](repeating: 233, count: aw * ah * 4)
            for y in 0..<ah { for x in 0..<aw {
                let inContent = Double(x) + 0.5 >= Double(bounds[0]) * sx &&
                    Double(x) + 0.5 < Double(bounds[0] + bounds[2]) * sx &&
                    Double(y) + 0.5 >= Double(bounds[1]) * sy &&
                    Double(y) + 0.5 < Double(bounds[1] + bounds[3]) * sy
                if inContent { for c in 0..<4 { pixels[(y * aw + x) * 4 + c] = rgb[c] } }
            } }
            let mapped = try ImageEditRaster(prepared.fullFrameCandidate(image(pixels, aw, ah), source: source))
            try check(mapped.width == w && mapped.height == h && mapped.pixels == source.pixels,
                "viewport adds right/bottom/other padding strip at \(w)x\(h)")
            var local = ImageEditMask(width: w, height: h)
            for y in (h / 3)..<(h / 3 + 32) { for x in (w / 3)..<(w / 3 + 32) { local.values[y * w + x] = 255 } }
            let recolored = try source.instructionComposite(image(Array(repeating: [UInt8(150), 20, 30, 255],
                count: aw * ah).flatMap { $0 }, aw, ah), selection: local,
                protection: ImageEditMask(width: w, height: h), operation: .modify)
            for y in 0..<h { for x in 0..<w where x == 0 || y == 0 || x == w - 1 || y == h - 1 {
                let p = (y * w + x) * 4
                try check(Array(recolored.raster.pixels[p..<p + 4]) == Array(source.pixels[p..<p + 4]),
                    "local composite changes border row/column at \(w)x\(h)")
            } }
        }
        // A native small selection receives its own crop/context budget. Neither
        // a removal prefill nor unrelated full-frame downsampling affects it.
        let w = 1400, h = 1100
        var scene = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let p = (y * w + x) * 4, v = UInt8((x + y) % 2 == 0 ? 30 : 220)
            for c in 0..<3 { scene[p + c] = v }
        } }
        let source = try ImageEditRaster(image(scene, w, h))
        var selected = ImageEditMask(width: w, height: h)
        for y in 440..<520 { for x in 520..<640 { selected.values[y * w + x] = 255 } }
        let native = try ImageEditPreparedContext(source: source, generationMask: selected,
            operation: .remove, maximumArea: 1024 * 1024, maskedFallback: false)
        let content = native.instructionContentBounds!
        try check(native.crop.width * native.crop.height < 512 * 512 && content[2] >= native.crop.width &&
            content[3] >= native.crop.height, "small instruction edit loses native resolution/context")
        let flat = try ImageEditRaster(image(Array(repeating: [UInt8(100), 100, 100, 255],
            count: w * h).flatMap { $0 }, w, h))
        var pointSelection = ImageEditMask(width: w, height: h)
        pointSelection.values[(h / 2) * w + w / 2] = 255
        let framed = try ImageEditPreparedContext(source: flat, generationMask: pointSelection,
            operation: .modify, maximumArea: 1024 * 1024, maskedFallback: false)
        try check(framed.crop == ImageEditCrop.instructionContext(
            mask: pointSelection, maximumArea: 1024 * 1024, operation: .modify),
            "native instruction and prompt helpers choose different conditioning coordinates")
        let drift = image(Array(repeating: [UInt8(142), 142, 142, 255],
            count: framed.renderWidth * framed.renderHeight).flatMap { $0 }, framed.renderWidth, framed.renderHeight)
        let driftMapped = try framed.fullFrameCandidate(drift, source: flat)
        let noFrame = try flat.instructionComposite(driftMapped, selection: pointSelection,
            protection: ImageEditMask(width: w, height: h), operation: .modify)
        let cropRight = framed.crop.x + framed.crop.width - 1, cropBottom = framed.crop.y + framed.crop.height - 1
        for y in framed.crop.y..<(framed.crop.y + framed.crop.height) {
            for x in [framed.crop.x, cropRight] {
                let p = y * w + x
                try check(noFrame.mask.values[p] == 0 && noFrame.raster.pixels[p * 4] == 100,
                    "candidate drift creates a sharp vertical conditioning-crop frame inside selection support")
            }
        }
        for x in framed.crop.x..<(framed.crop.x + framed.crop.width) {
            for y in [framed.crop.y, cropBottom] {
                let p = y * w + x
                try check(noFrame.mask.values[p] == 0 && noFrame.raster.pixels[p * 4] == 100,
                    "candidate drift creates a sharp horizontal conditioning-crop frame inside selection support")
            }
        }
        let generated = try ImageEditRaster(image(Array(repeating: [UInt8(90), 70, 55, 255],
            count: 128 * 128).flatMap { $0 }, 128, 128))
        let expanded = try generated.instructionResampled(width: w, height: h, sharpeningMask: selected)
        let edited = try source.instructionComposite(expanded.image(), selection: selected,
            protection: ImageEditMask(width: w, height: h), operation: .remove, allowToneCorrection: false)
        for p in edited.mask.values.indices where edited.mask.values[p] == 0 {
            try check(Array(edited.raster.pixels[p * 4..<p * 4 + 4]) == Array(scene[p * 4..<p * 4 + 4]),
                "upsampled edit blurs original high-frequency exterior")
        }
        // Cubic range clamping avoids overshoot; sharpening cannot recreate the
        // source checkerboard/erased object and only affects the supplied matte.
        try check(expanded.pixels[(470 * w + 580) * 4] == 90 &&
            edited.raster.pixels[(470 * w + 580) * 4] == 90, "detail transfer resurrects removed source content")
        var edgePixels = [UInt8]()
        for _ in 0..<4 { for x in 0..<4 {
            edgePixels += [UInt8(x < 2 ? 40 : 200), 80, 120, 255]
        } }
        let edge = try ImageEditRaster(image(edgePixels, 4, 4))
        var sharpenedMask = ImageEditMask(width: 8, height: 8)
        for y in 2..<6 { for x in 2..<6 { sharpenedMask.values[y * 8 + x] = 255 } }
        let unsharpened = try edge.instructionResampled(width: 8, height: 8,
            sharpeningMask: ImageEditMask(width: 8, height: 8))
        let sharp = try edge.instructionResampled(width: 8, height: 8, sharpeningMask: sharpenedMask)
        try check(sharp.pixels != unsharpened.pixels, "bounded crop reconstruction omits requested inside-matte sharpening")
        for p in sharpenedMask.values.indices {
            if sharpenedMask.values[p] == 0 {
                try check(Array(sharp.pixels[p * 4..<p * 4 + 4]) == Array(unsharpened.pixels[p * 4..<p * 4 + 4]),
                    "crop sharpening changes pixels outside its supplied matte")
            }
            try check(abs(Int(sharp.pixels[p * 4]) - Int(unsharpened.pixels[p * 4])) <= 6 &&
                unsharpened.pixels[p * 4] >= 40 && unsharpened.pixels[p * 4] <= 200 &&
                sharp.pixels[p * 4 + 3] == 255, "cubic/sharpening rings beyond bounded samples or changes alpha")
        }
        print("PASS: 8 aspect/odd viewports and exact border rows/columns; native selection crop; sharp exterior and source-independent upscale")
    }
}
