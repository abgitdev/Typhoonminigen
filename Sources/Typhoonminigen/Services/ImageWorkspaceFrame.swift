import Foundation
import CoreGraphics

/// Screen-relative geometry, independent of AppKit and of the preferences domain.
enum ImageWorkspaceFrame {
    static func fitted(_ frame: CGRect?, screens: [CGRect], preferred: CGRect) -> CGRect {
        let candidate = frame.flatMap { value -> CGRect? in
            guard [value.minX, value.minY, value.width, value.height].allSatisfy(\.isFinite),
                  value.width > 0, value.height > 0 else { return nil }
            return value
        }
        let screen = candidate.flatMap { value in
            screens.max { a, b in area(a.intersection(value)) < area(b.intersection(value)) }
                .flatMap { area($0.intersection(value)) > 0 ? $0 : nil }
        } ?? preferred
        let width = min(screen.width, max(min(560, screen.width), candidate?.width ?? min(1180, screen.width * 0.9)))
        let height = min(screen.height, max(min(480, screen.height), candidate?.height ?? min(920, screen.height * 0.9)))
        let x = candidate?.minX ?? screen.midX - width / 2
        let y = candidate?.minY ?? screen.midY - height / 2
        return CGRect(x: min(max(x, screen.minX), screen.maxX - width),
                      y: min(max(y, screen.minY), screen.maxY - height), width: width, height: height)
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull || rect.isEmpty ? 0 : rect.width * rect.height
    }

    static func read(key: String, defaults: UserDefaults) -> CGRect? {
        guard let values = defaults.array(forKey: key) as? [Double], values.count == 4,
              values.allSatisfy(\.isFinite), values[2] > 0, values[3] > 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    static func write(_ frame: CGRect, key: String, defaults: UserDefaults) {
        guard [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite),
              frame.width > 0, frame.height > 0 else { return }
        defaults.set([Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)], forKey: key)
    }
}
