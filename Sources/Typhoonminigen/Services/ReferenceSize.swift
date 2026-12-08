import Foundation

/// Converts a reference image's pixel size into a SAFE generation size.
///
/// Keeps the reference's aspect ratio but normalizes the OUTPUT to Klein's native training
/// area (~1024² ≈ 1.05 MP): beyond ~1 MP the 4-step distilled model starts producing
/// anatomy mutations (extra fingers, warped limbs — observed at 1536×1040), and below
/// it detail is wasted. Reference-derived formats stay within 512–1536 on the existing /32
/// preset grid. Manually entered generation dimensions use the engine's /16 latent grid.
/// Pure functions so checks can test them in isolation. The engine must never receive raw photo
/// dimensions: output latents scale quadratically and the engine's own size guard is dead
/// code — a native 12 MP iPhone photo would swap-freeze a 32 GB Mac.
enum ReferenceSize {
    static let minSide = 512
    static let maxSide = 1536
    static let targetArea = 1024 * 1024   // Klein's quality sweet spot
    /// Flux2Core LatentUtils.validateDimensions: VAE downsampling (8) × patch size (2).
    /// RGB display stride is handled separately by FluxEngine.displayNormalized (RGBA).
    static let grain = 16
    /// Preserve existing aspect/reference formats and the separately bounded local-edit grid.
    static let presetGrain = 32

    /// RAM-based generation-AREA cap, shared by the VM clamp and the engine's hard floor
    /// (FluxEngine), so the two cannot silently diverge:
    /// on <16 GB the GPU aborts (mlx check_error → SIGABRT) above ~0.8 MP; everyone else
    /// is bounded by Klein's 1536² maximum.
    static let lowRAMThresholdGB = 16
    static let lowRAMMaxArea = 820_000
    static let standardMaxArea = 1536 * 1536   // 2_359_296
    static func maxArea(forInstalledGB gb: Int) -> Int {
        gb < lowRAMThresholdGB ? lowRAMMaxArea : standardMaxArea
    }

    /// Round to the nearest grid point (ties upward), clamped to [minSide, maxSide].
    static func snap(_ v: Int, grain: Int = ReferenceSize.grain) -> Int {
        let bounded = min(maxSide, max(minSide, v))
        return ((bounded + grain / 2) / grain) * grain
    }

    /// Floor to the grid — area caps must never round upward.
    static func snapDown(_ v: Int, grain: Int = ReferenceSize.grain) -> Int {
        let bounded = min(maxSide, max(minSide, v))
        return (bounded / grain) * grain
    }

    static func isValidSide(_ value: Int) -> Bool {
        (minSide...maxSide).contains(value) && value.isMultiple(of: grain)
    }

    /// Commit the entire integer text, never salvage digits from malformed input.
    /// Saturating accumulation lets arbitrarily large integers clamp without overflowing.
    static func committed(_ text: String, previous: Int, grain: Int = ReferenceSize.grain) -> Int {
        var digits = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        var negative = false
        if digits.first == "-" || digits.first == "+" {
            negative = digits.removeFirst() == "-"
        }
        guard !digits.isEmpty else { return snap(previous, grain: grain) }
        var magnitude = 0
        for character in digits {
            guard let digit = character.wholeNumberValue, (0...9).contains(digit) else { return snap(previous, grain: grain) }
            magnitude = min(maxSide + 1, magnitude * 10 + digit)
        }
        return snap(negative ? -magnitude : magnitude, grain: grain)
    }

    /// Shared form/request/engine cap. Also respects the minimum side at extreme aspects.
    static func capped(width: Int, height: Int, maxArea: Int,
                       grain: Int = ReferenceSize.grain) -> (width: Int, height: Int) {
        var w = snap(width, grain: grain), h = snap(height, grain: grain)
        let limit = max(minSide * minSide, maxArea)
        if w * h > limit {
            let scale = (Double(limit) / Double(w * h)).squareRoot()
            w = snapDown(Int(Double(w) * scale), grain: grain)
            h = snapDown(Int(Double(h) * scale), grain: grain)
            while w * h > limit {
                if w >= h && w > minSide { w -= grain }
                else if h > minSide { h -= grain }
                else { break }
            }
        }
        return (w, h)
    }

    /// nil only for degenerate (non-positive) input.
    static func snapped(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        var w = Double(width), h = Double(height)
        // Normalize to the target AREA (up or down), keeping the aspect ratio…
        let areaScale = (Double(targetArea) / (w * h)).squareRoot()
        w *= areaScale
        h *= areaScale
        // …cap the long side (extreme panoramas)…
        let down = min(1.0, Double(maxSide) / max(w, h))
        w *= down
        h *= down
        // …and raise the short side to the floor. The cap wins over the ratio for
        // extreme aspects (an 8:1 panorama becomes 1536×512 — bounded beats faithful).
        let up = max(1.0, Double(minSide) / min(w, h))
        w = min(Double(maxSide), w * up)
        h = min(Double(maxSide), h * up)
        let rw = snap(Int(w.rounded()), grain: presetGrain)
        let rh = snap(Int(h.rounded()), grain: presetGrain)
        return (rw, rh)
    }
}
