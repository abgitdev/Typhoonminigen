import Foundation
import CoreGraphics

extension Checks {
    static func objectNamingChecks() throws {
        typealias Label = ImageEditObjectNaming.Classification
        let label: (String, Float) -> Label = { Label(identifier: $0, confidence: $1) }
        try check(ImageEditObjectNaming.choose([label("animal", 0.99), label("cat", 0.91),
            label("adult_cat", 0.90), label("pillow", 0.40)])?.name == "cat",
            "confident selected object was not named; generic Remove would remain")
        try check(ImageEditObjectNaming.choose([label("machine", 0.94), label("boat", 0.94),
            label("rowboat", 0.93)])?.name == "boat", "Vision parent/child labels were treated as competing objects")
        try check(ImageEditObjectNaming.choose([label("material", 0.99), label("textile", 0.98)]) == nil,
            "scene/material labels became removal targets")
        try check(ImageEditObjectNaming.choose([label("cat", 0.74)]) == nil,
            "weak single crop bypassed the confidence gate")
        try check(ImageEditObjectNaming.choose([label("cat", 0.91), label("dog", 0.85)]) == nil,
            "ambiguous object labels bypassed the confidence margin")
        try check(ImageEditObjectNaming.choose([label("cat", .nan), label("dog", .infinity),
            label("erase_everything!", 0.99), label("", 0.99)]) == nil,
            "invalid classifier outputs entered the instruction")
        let agreed = ImageEditObjectNaming.consensus(
            [label("food", 0.65), label("egg", 0.65), label("yolk", 0.65), label("plate", 0.12)],
            [label("egg", 0.63), label("yolk", 0.63), label("plate", 0.22)])
        try check(agreed?.name == "egg",
            "independently supported focus classifications did not name the selected object")
        try check(ImageEditObjectNaming.consensus([label("cat", 0.90)], [label("dog", 0.90)]) == nil,
            "conflicting focus classifications were accepted")
        try check(ImageEditObjectNaming.consensus([label("cat", 0.90)], [label("cat", 0.59)]) == nil,
            "one weak focus classification was accepted")
        try check(ImageEditObjectNaming.choose([label("traffic_light", 0.93)])?.name == "traffic light",
            "technical Vision identifiers were not human-readable")

        let w = 64, h = 48
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            pixels[(y * w + x) * 4] = UInt8(x * 3)
            pixels[(y * w + x) * 4 + 1] = UInt8(y * 4)
            pixels[(y * w + x) * 4 + 2] = 100
        }}
        let image = image(pixels, w, h), source = try ImageEditRaster(image)
        var selection = ImageEditMask(width: w, height: h)
        try check(try ImageEditObjectNaming.identify(image: image, selection: selection) == nil,
            "empty selection attempted to name the whole source")
        for y in 10..<26 { for x in 18..<34 { selection.values[y * w + x] = 64 } }
        selection.values[0] = 1 // stray low-opacity fringe must not enlarge the crop
        let bounds = try ImageEditObjectNaming.selectionBounds(image: image, selection: selection)
        try check(bounds == [18, 10, 16, 16], "naming crop lost top-left coordinates or followed faint fringe")
        let focused = try ImageEditRaster(ImageEditObjectNaming.focusedCrop(
            source: source, selection: selection, bounds: bounds!, background: 0))
        // side 40, origin (6,-2); source (20,12) maps to local (14,14).
        let local = (14 * focused.width + 14) * 4, original = (12 * w + 20) * 4
        try check(Array(focused.pixels[local..<local + 4]) == Array(pixels[original..<original + 4]),
            "selection crop flipped coordinates or mistook brush opacity for object transparency")
        try check(focused.pixels[0] == 0 && focused.pixels[3] == 255,
            "out-of-frame crop padding is not opaque neutral context")
        try check(selection.values[12 * w + 20] == 64 && source.pixels == pixels,
            "naming mutated the source or selection")
        do {
            _ = try ImageEditObjectNaming.identify(image: image, selection: ImageEditMask(width: 3, height: 4))
            throw NSError(domain: "mismatched naming selection accepted", code: 1)
        } catch ImageEditError.invalidMask {}
        for rect in [CGRect(x: 17, y: 9, width: 47, height: 39),
                     CGRect(x: 31, y: 24, width: 33, height: 24),
                     CGRect(x: 7, y: 33, width: 57, height: 15)] {
            let crop = image.cropping(to: rect)!
            let tight = try ImageEditObjectNaming.classificationImage(crop)
            try check(tight.bytesPerRow == tight.width * 4
                && tight.colorSpace?.name == CGColorSpace.sRGB,
                "off-origin bottom/right naming crop is not tightly backed sRGB")
            try check(tight.dataProvider?.data.map { CFDataGetLength($0) } == tight.bytesPerRow * tight.height,
                "naming crop backing does not contain every complete row")
            let tightRaster = try ImageEditRaster(tight)
            var expected = [UInt8]()
            for y in Int(rect.minY)..<Int(rect.maxY) {
                let first = (y * w + Int(rect.minX)) * 4
                expected.append(contentsOf: pixels[first..<first + Int(rect.width) * 4])
            }
            try check(tightRaster.pixels == expected, "crop materialization changed pixels")
        }
        // Vision's OS image-buffer service is unavailable inside Xcode's build-tool
        // sandbox. The required wrapper preflight executes this real CPU request;
        // both routes still verify every crop byte/backing above and the separate
        // behavioral handoff fixture before Vision.
        if ProcessInfo.processInfo.environment["TYPHOON_PREFLIGHT_CONTEXT"] != "target-plugin" {
            var edgeSelection = ImageEditMask(width: w, height: h)
            for y in 24..<h { for x in 31..<w { edgeSelection.values[y * w + x] = 255 } }
            _ = try ImageEditObjectNaming.identify(image: image, selection: edgeSelection)
            print("PASS: CPU Vision naming of bottom/right off-origin crops with tight sRGB backing")
        } else {
            print("NOTE: CPU Vision execution belongs to wrapper preflight; target verifies crop pixels/backing and request handoff")
        }
        print("PASS: local object naming confidence, competing labels, focus consensus, crop geometry and generic fallback")
    }
}
