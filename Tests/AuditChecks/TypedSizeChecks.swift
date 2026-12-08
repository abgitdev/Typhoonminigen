import Foundation

// Only portable Region validation is linked; no preferences, UI, engine or app paths.
enum L10n { static func tr(_ text: String) -> String { text } }

@MainActor enum AppRuntime {
    static let defaults = MemoryDefaults()
    final class MemoryDefaults {
        var values: [String: Int] = [:]
        func set(_ value: Int, forKey key: String) { values[key] = value }
    }
}
@MainActor final class SizeObserverHarness {
    struct RegionEntrySettings { var size: (width: Int, height: Int)? }
    private static let draftWidthKey = "width"
    private static let draftHeightKey = "height"
    var preReferenceSize: (width: Int, height: Int)?
    var preRegionSettings: RegionEntrySettings?
    // PRODUCTION_SIZE_OBSERVERS
}

final class FieldCommitHarness {
    final class TextBuffer { var wrappedValue = "1000" }
    let draftText = TextBuffer()
    var value = 1024, grain = ReferenceSize.grain
    var draftBase: Int? = 1024
    func apply() { commit() }
    // PRODUCTION_FIELD_COMMIT
}

@main enum TypedSizeChecks {
    @MainActor static func main() throws {
        let form = SizeObserverHarness()
        form.width = Int.max; form.height = Int.min
        precondition(form.width == 1536 && form.height == 512)
        precondition(AppRuntime.defaults.values == ["width": 1536, "height": 512])
        form.width = 1000; form.height = 1008
        precondition(form.width == 1008 && form.height == 1008)
        form.preReferenceSize = (1024, 1024)
        form.height = 17
        precondition(form.height == 512 && AppRuntime.defaults.values["height"] == 1008,
                     "reference draft skipped size validation or overwrote saved user size")
        form.preRegionSettings = .init(size: (1280, 1008))
        form.width = 1000
        precondition(form.preRegionSettings?.size != nil, "An unchanged snapped dimension must remain eligible for rollback")
        form.height = 640
        precondition(form.preRegionSettings?.size == nil, "An explicit dimension change must cancel size rollback")
        let field = FieldCommitHarness()
        field.apply()
        precondition(field.value == 1008 && field.draftText.wrappedValue == "1008")
        field.draftText.wrappedValue = "garbage"
        field.apply()
        precondition(field.value == 1008 && field.draftText.wrappedValue == "1008")
        field.draftText.wrappedValue = "1536"
        field.value = 1152 // external aspect update before the onChange notification
        field.apply()
        precondition(field.value == 1152 && field.draftText.wrappedValue == "1152",
                     "blur restored a stale dimension over an external aspect/recipe update")
        precondition(ReferenceSize.grain == 16)
        let cases: [(String, Int)] = [
            ("1280", 1280), ("1008", 1008), ("1000", 1008), ("999", 992),
            ("  +1000\n", 1008), ("0", 512), ("-1000", 512), ("511", 512),
            ("1537", 1536), (String(Int.max), 1536), (String(Int.min), 512),
            (String(repeating: "9", count: 200), 1536),
            ("-" + String(repeating: "9", count: 200), 512),
            ("١٠٠٨", 1008), ("１００８", 1008),
            ("abc", 1152), ("", 1152), (" \n", 1152), ("1a000", 1152),
            ("1000px", 1152), ("1.000", 1152), ("1,000", 1152), ("--1000", 1152),
            ("+", 1152), ("-", 1152), ("9e999", 1152),
        ]
        for (text, expected) in cases {
            precondition(ReferenceSize.committed(text, previous: 1152) == expected,
                         "typed dimension commit failed: \(text)")
        }
        precondition(ReferenceSize.committed("1008", previous: 1024, grain: 32) == 1024,
                     "Region dimensions must round to its own grid")
        for value in -32...1600 {
            let size = ReferenceSize.snap(value)
            precondition(ReferenceSize.isValidSide(size))
            if (512...1536).contains(value) { precondition(abs(size - value) <= 8) }
        }
        let native = ReferenceSize.capped(width: 1280, height: 1008, maxArea: ReferenceSize.standardMaxArea)
        precondition(native.width == 1280 && native.height == 1008)
        for w in stride(from: 512, through: 1536, by: 16) {
            for h in stride(from: 512, through: 1536, by: 16) {
                for limit in [512 * 512, 768 * 512, ReferenceSize.lowRAMMaxArea, ReferenceSize.standardMaxArea] {
                    let size = ReferenceSize.capped(width: w, height: h, maxArea: limit)
                    precondition(ReferenceSize.isValidSide(size.width) && ReferenceSize.isValidSide(size.height)
                                 && size.width * size.height <= limit)
                    if w * h <= limit { precondition(size.width == w && size.height == h) }
                }
            }
        }
        precondition(!RegionCanvasPreset.supports(width: 1024, height: 1008),
                     "ordinary /16 input bypassed Region's engine rule")
        precondition(!RegionCanvasPreset.supports(width: 1280, height: 1024),
                     "typed Region input bypassed its 1 MP cap")
        precondition(RegionCanvasPreset.supports(width: 1024, height: 992))
        print("PASS: typed dimensions (1280×1008, nearest /16, bounds, garbage/empty rollback, overflow, localized digits), 16900 cap cases and separate Region admission")
    }
}
