import Foundation

/// Edit admission and calibrated canvas limits. The requested model family
/// never falls back.
enum ImageEditModelPolicy {
    // Native process peaks plus OS/margin; canvases never exceed observed tests.
    static let nineBMeasuredCaps: [Int: Int] = [8: 0, 12: 0, 16: 0, 24: 0, 32: 1032192, 48: 1032192, 64: 1032192, 96: 1032192, 128: 1032192, 192: 1032192]
    static let fourBMeasuredCaps: [Int: Int] = [8: 0, 12: 0, 16: 0, 24: 425984, 32: 1224704, 48: 1224704, 64: 1224704, 96: 1224704, 128: 1224704, 192: 1224704]

    static func canEditNineB(installedGB: Int) -> Bool {
        installedGB >= 32 && measuredArea(in: nineBMeasuredCaps, installedGB: installedGB) >= 512 * 512
    }

    /// The editor starts on the app's model when this Mac's memory admits editing with it;
    /// otherwise on the source's model, or 4B for a photo. That second tier is the fallback when
    /// the first one's parts do not resolve, and is offered only if memory admits it too.
    static func openingTiers(appTier: ModelTier, sourceTier: ModelTier?, installedLimit: Int,
                             installedGB: Int) -> (preferred: ModelTier, fallback: ModelTier?) {
        func admitted(_ tier: ModelTier) -> Bool {
            (tier == .klein4B || canEditNineB(installedGB: installedGB))
                && maximumArea(for: tier, installedLimit: installedLimit, installedGB: installedGB) >= 512 * 512
        }
        let sourceDefault = sourceTier ?? .klein4B
        guard appTier != sourceDefault, admitted(appTier) else { return (sourceDefault, nil) }
        return (appTier, admitted(sourceDefault) ? sourceDefault : nil)
    }

    static func maximumArea(for tier: ModelTier, installedLimit: Int,
                            installedGB: Int = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)),
                            maskedGeneration: Bool = false) -> Int {
        let caps = tier == .klein9B ? nineBMeasuredCaps : fourBMeasuredCaps
        let observedArea = min(installedLimit, measuredArea(in: caps, installedGB: installedGB))
        // Masked source latents need their own cap inside the shared-reference
        // range, since the engine caps only ordinary references above 1024².
        return maskedGeneration ? min(observedArea, ReferenceSize.targetArea) : observedArea
    }

    /// Smaller RAM uses the next lower tested budget. More RAM never authorizes
    /// an untested larger canvas; a fresh sweep is required for a larger cap.
    static func measuredArea(in caps: [Int: Int], installedGB: Int) -> Int {
        guard let level = caps.keys.filter({ $0 <= installedGB }).max() else { return 0 }
        return caps[level] ?? 0
    }

    /// Recheck after the engine's minimum-side and /32 normalization.
    static func cappedCanvas(width: Int, height: Int, maximumArea: Int) -> (width: Int, height: Int)? {
        guard (512...1536).contains(width), (512...1536).contains(height),
              width.isMultiple(of: 32), height.isMultiple(of: 32),
              maximumArea >= 512 * 512 else { return nil }
        var w = width, h = height
        while w * h > maximumArea {
            if w >= h && w > 512 { w -= 32 }
            else if h > 512 { h -= 32 }
            else { return nil }
        }
        return (w, h)
    }
}
