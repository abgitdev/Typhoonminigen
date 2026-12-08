import Foundation
import MLX

final class CaptureMarker { let value = MLXArray.ones([4096]) }
@main struct CheckpointLifetimeChecks {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw NSError(domain: message,code: 1) }
        print("PASS " + message)
    }
    static func main() {
        setbuf(stdout, nil)
        do { try run() } catch { print("FAIL \(error)"); exit(1) }
    }
    static func run() throws {
        var wrapped: (([MLXArray]) -> [MLXArray])?
        weak var weakMarker: CaptureMarker?
        do {
            let marker = CaptureMarker(); weakMarker = marker
            wrapped = checkpoint { [marker] arrays in [arrays[0] + marker.value] }
        }
        try require(weakMarker != nil, "checkpoint wrapper owns its capture while alive")
        var copy = wrapped
        wrapped = nil
        try require(weakMarker != nil, "copied wrapper preserves capture")
        for _ in 0..<2 {
            let result = copy!([MLXArray.ones([4096])])[0]
            try require(MLX.sum(result).item(Float.self) == 8192, "checkpoint wrapper can be called repeatedly")
        }
        copy = nil
        Memory.clearCache()
        try require(weakMarker == nil, "last wrapper release frees C closure and Swift capture")
        let x = MLXArray([Float(1),2,3])
        let derivative = grad { value in MLX.sum(checkpoint { $0 * $0 }(value)) }
        try require(MLX.max(MLX.abs(derivative(x) - 2*x)).item(Float.self) < 1e-6, "checkpoint gradient survives wrapper scope")
        let output = checkpoint { $0 * $0 }(x)
        try require(MLX.sum(output).item(Float.self) == 14, "deferred forward survives wrapper release")
    }
}
