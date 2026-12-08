import Foundation
import CoreGraphics

@main struct WindowFrameChecks {
    static func main() {
        let primary = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let secondary = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let saved = CGRect(x: -1800, y: 100, width: 1180, height: 850)
        precondition(ImageWorkspaceFrame.fitted(saved, screens: [primary, secondary], preferred: primary) == saved)
        let unplugged = ImageWorkspaceFrame.fitted(saved, screens: [primary], preferred: primary)
        precondition(primary.contains(unplugged), "Unplugged displays must not strand the editor")
        let small = CGRect(x: 0, y: 0, width: 540, height: 420)
        let fitted = ImageWorkspaceFrame.fitted(CGRect(x: 100, y: 100, width: 2000, height: 2000), screens: [small], preferred: small)
        precondition(fitted == small, "Tiny screens must retain all window edges")
        let initial = ImageWorkspaceFrame.fitted(nil, screens: [primary], preferred: primary)
        precondition(primary.contains(initial) && initial.width > 1000 && initial.height > 700)
        let invalid = ImageWorkspaceFrame.fitted(CGRect(x: CGFloat.nan, y: 0, width: -1, height: 0), screens: [primary], preferred: primary)
        precondition(invalid == initial)
        let name = "org.typhoon.window-frame-checks." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: name) else { fatalError("Synthetic preferences unavailable") }
        defer { defaults.removePersistentDomain(forName: name) }
        let key = "synthetic.frame"
        precondition(ImageWorkspaceFrame.read(key: key, defaults: defaults) == nil)
        ImageWorkspaceFrame.write(saved, key: key, defaults: defaults)
        precondition(ImageWorkspaceFrame.read(key: key, defaults: defaults) == saved)
        guard let reopened = UserDefaults(suiteName: name) else { fatalError("Synthetic preferences unavailable") }
        precondition(ImageWorkspaceFrame.read(key: key, defaults: reopened) == saved, "Reopening must restore both origin and size")
        defaults.set([1.0, 2.0, -1.0, 9.0], forKey: key)
        precondition(ImageWorkspaceFrame.read(key: key, defaults: defaults) == nil)
        defaults.set([1.0, 2.0], forKey: key)
        precondition(ImageWorkspaceFrame.read(key: key, defaults: defaults) == nil)
        print("PASS window frame persistence, moved display, unplugged display, small screen, invalid preferences")
    }
}
