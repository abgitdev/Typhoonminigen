import Foundation
import CoreGraphics
import Darwin

// Unrelated application data carriers. Session state, masks, recolor routing and naming
// crop preparation use the selected unmodified production snapshot.
enum L10n {
    typealias Message = String
    static func tr(_ text: String) -> String { text }
    static func errorMessage(_ error: Error) -> String { error.localizedDescription }
}
enum ModelTier: String {
    case klein4B, klein9B
    var defaultSteps: Int { 4 }   // Klein's distilled default; the session offers it and twice it
}
enum QualityPreset { case compact, better }
struct GenerationRequest { let tier: ModelTier }
struct ModelRuntimeSnapshot {}
struct GenerationReplay {}
struct Generation { let id: UUID; let imageFileName: String }

final class MaskWorkProbe: @unchecked Sendable {
    static let shared = MaskWorkProbe()
    struct Event { let label: String; let onMain: Bool }
    private let lock = NSLock()
    private var events: [Event] = []
    func reset() { lock.withLock { events = [] } }
    func isOnMainThread() -> Bool { Thread.isMainThread }
    func record(_ label: String) { lock.withLock { events.append(Event(label: label, onMain: Thread.isMainThread)) } }
    var snapshot: [Event] { lock.withLock { events } }
}

struct BehaviorFailure: Error, CustomStringConvertible {
    let description: String
}

enum NamingHandoffProbe {
    static func inspect(_ image: CGImage) throws -> [ImageEditObjectNaming.Classification] {
        let expectedRow = image.width * 4
        let bytes = image.dataProvider?.data.map { CFDataGetLength($0) } ?? 0
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bytesPerRow == expectedRow, bytes >= expectedRow * image.height,
              image.colorSpace?.name == CGColorSpace.sRGB else {
            throw BehaviorFailure(description: "actual Vision handoff is not tightly backed sRGB; size=\(image.width)x\(image.height), row=\(image.bytesPerRow), requiredRow=\(expectedRow), backing=\(bytes)")
        }
        return [.init(identifier: "cat", confidence: 0.99)]
    }
}

enum PersonMatteProbe {
    static func inspect(_ source: ImageEditRaster) -> ImageEditMask {
        var mask = ImageEditMask(width: source.width, height: source.height)
        mask.values = [UInt8](repeating: 255, count: mask.values.count)
        return mask
    }
}

@main enum MaskResponsivenessChecks {
    @MainActor static func main() async {
        let action = CommandLine.arguments[1]
        do {
            if action.hasPrefix("naming-") { try naming(action) }
            else if action == "person-cache" { try await personCache() }
            else { try await mask(action) }
            print("PASS: \(action)")
        } catch {
            print("FAIL: \(action): \(error)")
            exit(1)
        }
    }
    @MainActor static func personCache() async throws {
        let session = try ImageEditSession(image: image(width: 192, height: 128), generationID: nil, sourceName: nil)
        let selection = selected(width: 192, height: 128, rect: CGRect(x: 50, y: 35, width: 60, height: 55))
        MaskWorkProbe.shared.reset()
        session.changeSelection(selection)
        await session.waitForMaskRefresh()
        guard session.personMatte != nil else { throw BehaviorFailure(description: "person matte was not published") }
        var changed = selection
        changed.values[40 * 192 + 49] = 255
        session.changeSelection(changed)
        await session.waitForMaskRefresh()
        let count = MaskWorkProbe.shared.snapshot.filter { $0.label == "person-inference" }.count
        guard count == 1 else { throw BehaviorFailure(description: "same-source brush change repeated person inference \(count) times") }
        session.cancelMaskRefresh()
        guard session.personMatte == nil else { throw BehaviorFailure(description: "cancel/reset retained person source cache") }
        session.changeSelection(selection)
        await session.waitForMaskRefresh()
        guard MaskWorkProbe.shared.snapshot.filter({ $0.label == "person-inference" }).count == 2 else {
            throw BehaviorFailure(description: "new source identity reused stale person matte")
        }
        session.cancelMaskRefresh()
    }
    static func image(width: Int, height: Int, row: Int? = nil) -> CGImage {
        let stride = row ?? width * 4
        var bytes = [UInt8](repeating: 0, count: stride * height)
        for y in 0..<height { for x in 0..<width {
            let p = y * stride + x * 4
            bytes[p] = UInt8(25 + x % 20); bytes[p + 1] = UInt8(30 + y % 20)
            bytes[p + 2] = 35; bytes[p + 3] = 255
        } }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)!
    }
    static func selected(width: Int, height: Int, rect: CGRect) -> ImageEditMask {
        var mask = ImageEditMask(width: width, height: height)
        for y in Int(rect.minY)..<Int(rect.maxY) { for x in Int(rect.minX)..<Int(rect.maxX) {
            mask.values[y * width + x] = 255
        } }
        return mask
    }
    @MainActor static func waitForWork(_ session: ImageEditSession) async throws {
        for _ in 0..<200 {
            let events = MaskWorkProbe.shared.snapshot.filter { $0.label != "setter-return" }
            if !events.isEmpty, events.filter({ $0.label.hasSuffix("-done") }).count * 2 == events.count,
               !session.effectiveMask.isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw BehaviorFailure(description: "production mask derivation did not finish")
    }
    @MainActor static func mask(_ action: String) async throws {
        guard MaskWorkProbe.shared.isOnMainThread() else { throw BehaviorFailure(description: "fixture must start on the main thread") }
        let session = try ImageEditSession(image: image(width: 192, height: 128), generationID: nil, sourceName: nil)
        let selection = selected(width: 192, height: 128, rect: CGRect(x: 50, y: 35, width: 60, height: 55))
        if action != "selection" {
            session.mode = .recolor
            session.changeSelection(selection)
            try await waitForWork(session)
            // The real support publication has happened by this MainActor continuation.
        }
        let previousMask = session.effectiveMask.values
        let previousGeneration = session.generationMask.values
        let previousImage = session.maskImage
        MaskWorkProbe.shared.reset()
        switch action {
        case "selection": session.changeSelection(selection)
        case "recolor-prompt": session.prompt = "change the material"
        case "recolor-picker": session.recolorTarget = .init(red: 0.95, green: 0.85, blue: 0.70)
        default: throw BehaviorFailure(description: "unknown fixture")
        }
        MaskWorkProbe.shared.record("setter-return")
        await session.waitForMaskRefresh()
        let events = MaskWorkProbe.shared.snapshot
        let work = events.filter { $0.label != "setter-return" }
        let order = events.map { $0.label + ($0.onMain ? "@main" : "@worker") }.joined(separator: ", ")
        guard !session.masksPending, !session.effectiveMask.isEmpty else {
            throw BehaviorFailure(description: "production mask derivation did not publish usable support")
        }
        if action == "recolor-picker" {
            guard work.isEmpty, session.effectiveMask.values == previousMask,
                  session.generationMask.values == previousGeneration, session.maskImage === previousImage else {
                throw BehaviorFailure(description: "color picker performed mask/analysis work or rebuilt support: " + order)
            }
        } else if action == "selection", work.isEmpty {
            throw BehaviorFailure(description: "selection did not exercise production mask work")
        }
        guard events.first?.label == "setter-return", work.allSatisfy({ !$0.onMain }) else {
            throw BehaviorFailure(description: "interactive setter runs mask work on the main thread: " + order)
        }
        print("BEHAVIOR: " + order)
    }
    static func naming(_ action: String) throws {
        let width = 127, height = 111
        // A padded original makes crop stride retention observable without calling Vision.
        let original = image(width: width, height: height, row: 544)
        let rect: CGRect
        switch action {
        case "naming-bottom": rect = CGRect(x: 47, y: 103, width: 12, height: 8)
        case "naming-right": rect = CGRect(x: 119, y: 43, width: 8, height: 12)
        default: rect = CGRect(x: 119, y: 103, width: 8, height: 8)
        }
        let mask = selected(width: width, height: height, rect: rect)
        let result = try ImageEditObjectNaming.identify(image: original, selection: mask)
        guard result?.name == "cat" else { throw BehaviorFailure(description: "actual identify path did not reach the Vision boundary") }
    }
}
