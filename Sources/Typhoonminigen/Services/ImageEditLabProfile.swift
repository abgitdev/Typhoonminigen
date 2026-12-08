import Foundation
import CoreGraphics

/// The picker supplies sRGB components for the reference instruction edit.
struct ImageEditRecolorTarget: Sendable, Equatable {
    let red: Double
    let green: Double
    let blue: Double

    static let white = Self(red: 1, green: 1, blue: 1)
}

/// CIELAB D50 conversions. sRGB/Display P3 have a fast exact matrix/TRC path;
/// other RGB ICC profiles use ColorSync rather than assuming sRGB primaries.
struct ImageEditLabProfile {
    let labSpace: CGColorSpace
    let knownP3: Bool?

    init(_ space: CGColorSpace) throws {
        guard let labSpace = CGColorSpace(name: CGColorSpace.genericLab) else { throw ImageEditError.format }
        self.labSpace = labSpace
        if space.name == CGColorSpace.sRGB { knownP3 = false }
        else if space.name == CGColorSpace.displayP3 { knownP3 = true }
        else { knownP3 = nil }
    }

    static func decode(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
    static func labF(_ value: Double) -> Double {
        value > 216.0 / 24389 ? cbrt(value) : (24389.0 / 27 * value + 16) / 116
    }
    static func lab(red: Double, green: Double, blue: Double, p3: Bool) -> (Double, Double, Double) {
        let xyz = xyzD50(decode(red), decode(green), decode(blue), p3: p3)
        let x = labF(xyz.0 / (0.3457 / 0.3585)), y = labF(xyz.1), z = labF(xyz.2 / ((1 - 0.3457 - 0.3585) / 0.3585))
        return (116 * y - 16, 500 * (x - y), 200 * (y - z))
    }
    static func xyzD50(_ r: Double, _ g: Double, _ b: Double, p3: Bool) -> (Double, Double, Double) {
        let x: Double, y: Double, z: Double
        if p3 {
            x = 0.4865709486482162 * r + 0.2656676931690931 * g + 0.1982172852343625 * b
            y = 0.2289745640697488 * r + 0.6917385218365064 * g + 0.0792869140937450 * b
            z = 0.0451133818589026 * g + 1.043944368900976 * b
        } else {
            x = 0.4123907992659595 * r + 0.3575843393838780 * g + 0.1804807884018343 * b
            y = 0.2126390058715104 * r + 0.7151686787677560 * g + 0.0721923153607337 * b
            z = 0.0193308187155918 * r + 0.1191947797946260 * g + 0.9505321522496607 * b
        }
        return (1.0479297925449969 * x + 0.0229468706016097 * y - 0.0501922662892052 * z,
                0.0296278087700558 * x + 0.9904344267538799 * y - 0.0170737990634188 * z,
                -0.0092430406462045 * x + 0.0150551914902982 * y + 0.7518742814281371 * z)
    }
}
