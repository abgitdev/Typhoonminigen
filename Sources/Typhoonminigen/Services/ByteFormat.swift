import Foundation

/// Human-readable byte sizes (e.g. "17.58 GB", "67.6 MB", "2 KB", "0 B").
/// We format manually instead of ByteCountFormatter because the latter emits the literal
/// "Zero KB" at 0 and varies its precision/units by locale.
enum ByteFormat {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    static func string(_ bytes: Int64) -> String {
        string(bytes, locale: Locale(identifier: "en_US_POSIX"))
    }

    static func string(_ bytes: Int64, locale: Locale) -> String {
        if bytes <= 0 { return "0 B" }
        let (value, idx) = scaled(bytes)
        // Precision: B/KB → whole; MB → 1 decimal; GB+ → 2 decimals.
        let decimals = idx <= 1 ? 0 : (idx == 2 ? 1 : 2)
        var s = String(format: "%.\(decimals)f", locale: locale, value)
        let separator = locale.decimalSeparator ?? "."
        if s.contains(separator) {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(separator) { s.removeLast() }
        }
        return "\(s) \(units[idx])"
    }

    /// Stored UI outcomes adopt a later language's decimal separator as well.
    static func message(_ bytes: Int64) -> L10n.Message {
        let (value, idx) = scaled(bytes)
        return .byteSize(value: value, decimals: idx <= 1 ? 0 : (idx == 2 ? 1 : 2), unit: units[idx])
    }

    private static func scaled(_ bytes: Int64) -> (Double, Int) {
        var value = Double(max(0, bytes)), idx = 0
        while value >= 1024 && idx < units.count - 1 { value /= 1024; idx += 1 }
        return (value, idx)
    }

    /// RAM metrics are binary quantities. Keep the legacy disk formatter unchanged.
    static func memory(_ bytes: Int64, locale: Locale) -> String {
        string(bytes, locale: locale).replacingOccurrences(of: "KB", with: "KiB")
            .replacingOccurrences(of: "MB", with: "MiB")
            .replacingOccurrences(of: "GB", with: "GiB")
            .replacingOccurrences(of: "TB", with: "TiB")
    }
    static func memory(_ bytes: Int, locale: Locale) -> String { memory(Int64(bytes), locale: locale) }
}

/// Single source for "how much RAM does this Mac have" — the number every gate
/// (9B training block, generation-area cap) and every label shows. A scattered
/// `1_073_741_824` literal is how a gate and its explanatory text drift apart.
enum SystemRAM {
    static let bytesPerGiB: Int64 = 1_073_741_824
    /// Installed physical RAM in whole GiB.
    static var installedGB: Int { Int(ProcessInfo.processInfo.physicalMemory / UInt64(bytesPerGiB)) }
}
