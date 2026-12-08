import Foundation
import CoreGraphics
import CoreML
import CoreVideo

/// Optional, entirely local SAM 2.1 Tiny inference using Apple's Apache-2.0
/// Core ML export. Model installation/verification belongs to Models; this
/// service neither downloads nor persists source images or their embeddings.
final class ImagePromptedSegmentation: @unchecked Sendable {
    static let shared = ImagePromptedSegmentation()
    private let lock = NSLock()
    private var loaded: Models?
    private var preparedDirectory: URL?
    // Separate from the inference mutex: unload must retire work still resolving
    // a component URL, before that work has reached the model-loading lock.
    private let lifecycleLock = NSLock()
    private let unloadLock = NSLock()
    private let preparationGroup = DispatchGroup()
    private var preparationGeneration: UInt64 = 0
    private var unloading = false
    private var preparations: [UUID: Task<Void, Never>] = [:]

    /// Register before lookup begins. The returned handle lets the editor retire
    /// its own work; unload cancels and joins all earlier preparations, including
    /// slow external-volume validation. Completion releases the caller's lease.
    func prepare(resolveDirectory: @escaping @Sendable () throws -> URL,
                 completion: @escaping @Sendable () -> Void = {}) -> Task<Void, Never>? {
        lifecycleLock.lock()
        guard !unloading else {
            lifecycleLock.unlock()
            completion()
            return nil
        }
        let generation = preparationGeneration
        let id = UUID()
        preparationGroup.enter()
        let task = Task.detached(priority: .utility) { [self] in
            defer {
                completion()
                lifecycleLock.withLock { _ = preparations.removeValue(forKey: id) }
                preparationGroup.leave()
            }
            do {
                try checkPreparation(generation)
                let directory = try resolveDirectory()
                try checkPreparation(generation)
                try warmUp(directory: directory, generation: generation)
            } catch { /* Optional preparation keeps the built-in selector available. */ }
        }
        preparations[id] = task
        lifecycleLock.unlock()
        return task
    }

    private func checkPreparation(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard lifecycleLock.withLock({ !unloading && preparationGeneration == generation }) else {
            throw CancellationError()
        }
    }

    private final class Models {
        let directory: URL
        let image: MLModel
        let prompt: MLModel
        let decoder: MLModel
        private let compiledDirectories: [URL]
        init(directory: URL) throws {
            self.directory = directory
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuAndNeuralEngine
            var temporary = [URL]()
            var complete = false
            defer { if !complete { for url in temporary { try? FileManager.default.removeItem(at: url) } } }
            func load(_ name: String) throws -> MLModel {
                let package = directory.appendingPathComponent("SAM2_1Tiny\(name)FLOAT16.mlpackage")
                let compiled = try MLModel.compileModel(at: package)
                temporary.append(compiled)
                return try MLModel(contentsOf: compiled, configuration: configuration)
            }
            image = try load("ImageEncoder")
            prompt = try load("PromptEncoder")
            decoder = try load("MaskDecoder")
            compiledDirectories = temporary
            complete = true
        }
        deinit { for url in compiledDirectories { try? FileManager.default.removeItem(at: url) } }
    }

    /// Editor preparation can amortise optional model compilation/loading before
    /// the first click. No image or user data is supplied to this operation.
    private func warmUp(directory: URL, generation: UInt64) throws {
        try lock.withLock {
            try checkPreparation(generation)
            if preparedDirectory == directory { return }
            // Keep new weights local until preparation is still current after
            // compilation and prediction. Cancelled sessions never publish them.
            let models = try loaded.flatMap { $0.directory == directory ? $0 : nil }
                ?? Models(directory: directory)
            try checkPreparation(generation)
            guard
                  let provider = CGDataProvider(data: Data([UInt8(127), 127, 127, 255]) as CFData),
                  let neutral = CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
                throw ImageEditError.format
            }
            // Core ML prepares prediction graphs lazily for each prompt shape. Warm
            // those with a public neutral pixel, never with retained user data.
            let features = try models.image.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": Self.input(neutral)]))
            _ = try Self.predict(models: models, imageFeatures: features, point: CGPoint(x: 0.5, y: 0.5))
            _ = try Self.predict(models: models, imageFeatures: features, point: CGPoint(x: 0.5, y: 0.5),
                                 additionalPoint: CGPoint(x: 0.5, y: 0.4))
            _ = try Self.predict(models: models, imageFeatures: features, point: CGPoint(x: 0.5, y: 0.5),
                                 box: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
            try checkPreparation(generation)
            loaded = models
            preparedDirectory = directory
        }
    }

    var hasLoadedModel: Bool {
        lock.withLock { loaded != nil }
    }

    func isReady(directory: URL) -> Bool {
        // An immediate click while preparation is running uses the built-in
        // selector; it must not wait seconds for optional prediction graph compilation.
        guard lock.try() else { return false }
        defer { lock.unlock() }
        return preparedDirectory == directory
    }

    /// Release resident model weights and the temporary compiled packages after
    /// any active prediction finishes. Call off the UI thread when freeing RAM.
    func unload() {
        // Serialize unload callers and keep new preparation admission closed
        // until every retired lookup/compile has settled and resident state clears.
        unloadLock.withLock {
            let retired = lifecycleLock.withLock {
                unloading = true
                preparationGeneration &+= 1
                return Array(preparations.values)
            }
            for task in retired { task.cancel() }
            preparationGroup.wait()
            lock.withLock {
                preparedDirectory = nil
                loaded = nil
            }
            lifecycleLock.withLock { unloading = false }
        }
    }

    /// `wholeObject` selects the broadest confident model proposal containing
    /// the click; the default selects its highest predicted-quality proposal.
    func mask(image: CGImage, point: CGPoint, directory: URL, wholeObject: Bool) throws -> ImageEditMask? {
        try lock.withLock {
            try Task.checkCancellation()
            guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x),
                  (0...1).contains(point.y) else { throw ImageEditError.invalidMask }
            // Readiness and use are checked under the same lock. An unload
            // between the caller's readiness probe and this call stays unloaded.
            guard preparedDirectory == directory, let models = loaded,
                  models.directory == directory else { return nil }
            let imageFeatures = try models.image.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": Self.input(image)]))
            let (masks, scores) = try Self.predict(models: models, imageFeatures: imageFeatures, point: point)
            let scoredPart = try Self.selectCandidate(masks: masks, scores: scores, width: image.width, height: image.height,
                                       point: point, wholeObject: false)
            let part = scoredPart?.mask
            if wholeObject {
                // The outer selector uses the complete Vision component when
                // available. Without one, compare coherent multimasks by area,
                // including broader context; a high-scoring pot/door fragment
                // must not win over the complete object containing the click.
                var whole = try Self.select(masks: masks, scores: scores,
                    width: image.width, height: image.height, point: point,
                    wholeObject: true, minimumScore: 0.2)
                if let initialWhole = whole, let box = Self.contextBox(for: initialWhole) {
                    do {
                        let (contextMasks, contextScores) = try Self.predict(models: models,
                            imageFeatures: imageFeatures, point: point, box: box)
                        let context = try Self.select(masks: contextMasks, scores: contextScores,
                            width: image.width, height: image.height, point: point,
                            wholeObject: true, minimumScore: 0.2)
                        whole = Self.broaderWhole(whole, context)
                    } catch is CancellationError { throw CancellationError() }
                    catch { /* Keep the original whole proposal if the optional prompt fails. */ }
                }
                if let part, let initialWhole = whole {
                    // A box around a vessel can still hide its attached foliage.
                    // Probe a fixed set of surrounding points, keeping the
                    // user's click positive. Only confident, coherent growth
                    // that retains the clicked part and most of the established
                    // whole may replace it. No image labels or target text enter
                    // this policy; all prompts reuse this call's image features.
                    for additionalPoint in Self.wholeProbePoints(part: part, point: point) {
                        do {
                            let (probeMasks, probeScores) = try Self.predict(models: models,
                                imageFeatures: imageFeatures, point: point, additionalPoint: additionalPoint)
                            for k in 0..<probeScores.count {
                                let score = probeScores[k].floatValue
                                guard score.isFinite, score >= 0.8 else { continue }
                                let oneScore = try MLMultiArray(shape: probeScores.shape, dataType: .float32)
                                for i in 0..<probeScores.count { oneScore[i] = i == k ? NSNumber(value: score) : -1 }
                                guard let candidate = try Self.select(masks: probeMasks, scores: oneScore,
                                    width: image.width, height: image.height, point: point,
                                    wholeObject: true, minimumScore: 0.8),
                                    Self.acceptWholeExpansion(part: part, whole: initialWhole, candidate: candidate) else { continue }
                                if candidate.values.filter({ $0 >= 128 }).count > (whole?.values.filter({ $0 >= 128 }).count ?? 0) {
                                    whole = candidate
                                }
                            }
                        } catch is CancellationError { throw CancellationError() }
                        catch { /* A failed optional probe leaves the established whole available. */ }
                    }
                }
                return whole
            }
            if let part,
               let whole = try Self.select(masks: masks, scores: scores, width: image.width, height: image.height,
                   point: point, wholeObject: true, minimumScore: 0.2, connectedWhole: false),
               let surface = try Self.neutralSurface(image: image, part: part, whole: whole, point: point) {
                return surface
            }
            if let scoredPart, let box = Self.contextBox(for: scoredPart.mask, margin: 0) {
                // Re-prompt the same compact contour to reduce point ambiguity.
                // Agreement and bounded area retain the original semantic scope.
                do {
                    let (refinedMasks, refinedScores) = try Self.predict(models: models,
                        imageFeatures: imageFeatures, point: point, box: box)
                    if let refined = try Self.selectCandidate(masks: refinedMasks, scores: refinedScores,
                        width: image.width, height: image.height, point: point, wholeObject: false,
                        minimumScore: max(0.85, scoredPart.score - 0.03)),
                       Self.acceptContourRefinement(part: scoredPart, refined: refined) {
                        return refined.mask
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { /* Keep the original proposal if this optional prompt fails. */ }
            }
            return part
        }
    }

    private static func predict(models: Models, imageFeatures: MLFeatureProvider, point: CGPoint,
                                box: CGRect? = nil, additionalPoint: CGPoint? = nil) throws -> (MLMultiArray, MLMultiArray) {
        let count = box != nil ? 3 : additionalPoint != nil ? 2 : 1
        let points = try MLMultiArray(shape: [1, NSNumber(value: count), 2], dataType: .float32)
        let labels = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let coordinates = [point] + (box.map { [CGPoint(x: $0.minX, y: $0.minY), CGPoint(x: $0.maxX, y: $0.maxY)] }
            ?? additionalPoint.map { [$0] } ?? [])
        for (index, coordinate) in coordinates.enumerated() {
            points[index * 2] = NSNumber(value: min(1023, max(0, Double(coordinate.x) * 1024)))
            points[index * 2 + 1] = NSNumber(value: min(1023, max(0, Double(coordinate.y) * 1024)))
            labels[index] = NSNumber(value: box == nil || index == 0 ? 1 : index + 1)
        }
        try Task.checkCancellation()
        let prompt = try models.prompt.prediction(from: MLDictionaryFeatureProvider(dictionary: ["points": points, "labels": labels]))
        var inputs = [String: MLFeatureValue]()
        for key in ["image_embedding", "feats_s0", "feats_s1"] {
            guard let value = imageFeatures.featureValue(for: key) else { throw ImageEditError.format }
            inputs[key] = value
        }
        for (input, output) in [("sparse_embedding", "sparse_embeddings"), ("dense_embedding", "dense_embeddings")] {
            guard let value = prompt.featureValue(for: output) else { throw ImageEditError.format }
            inputs[input] = value
        }
        try Task.checkCancellation()
        let output = try models.decoder.prediction(from: MLDictionaryFeatureProvider(dictionary: inputs))
        guard let masks = output.featureValue(for: "low_res_masks")?.multiArrayValue,
              let scores = output.featureValue(for: "scores")?.multiArrayValue else { throw ImageEditError.format }
        return (masks, scores)
    }

    /// Keep byte ordering and top-left coordinates explicit; the model expects
    /// an sRGB square resize, not letterboxing, matching its training transform.
    private static func input(_ image: CGImage) throws -> CVPixelBuffer {
        var optional: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 1024, 1024, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true,
             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &optional)
        guard status == kCVReturnSuccess, let buffer = optional else { throw ImageEditError.format }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 1024, height: 1024,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw ImageEditError.format
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
        return buffer
    }

    /// Testable without loading weights. Logits are interpolated before
    /// thresholding so thin boundaries do not acquire block-shaped contours.
    static func select(masks: MLMultiArray, scores: MLMultiArray, width: Int, height: Int,
                       point: CGPoint, wholeObject: Bool, minimumScore: Float = 0.5,
                       connectedWhole: Bool = true) throws -> ImageEditMask? {
        try selectCandidate(masks: masks, scores: scores, width: width, height: height,
                            point: point, wholeObject: wholeObject, minimumScore: minimumScore,
                            connectedWhole: connectedWhole)?.mask
    }

    struct ScoredMask {
        let mask: ImageEditMask
        let score: Float
    }

    static func wholeProbePoints(part: ImageEditMask, point: CGPoint) -> [CGPoint] {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x),
              (0...1).contains(point.y), let bounds = part.pixelBounds else { return [] }
        let side = Double(max(bounds[2], bounds[3]))
        var points = [CGPoint]()
        for radius in [0.5, 1.25, 2.5] {
            for (dx, dy) in [(1.0, 0.0), (0.0, 1.0), (-1.0, 0.0), (0.0, -1.0)] {
                let x = min(Double(part.width - 1), max(0, (point.x * Double(part.width) + side * radius * dx).rounded()))
                let y = min(Double(part.height - 1), max(0, (point.y * Double(part.height) + side * radius * dy).rounded()))
                let probe = CGPoint(x: x / Double(part.width), y: y / Double(part.height))
                if probe != point && !points.contains(probe) { points.append(probe) }
            }
        }
        return points
    }

    /// A supplementary positive is evidence only if the learned result keeps
    /// the original confident part and most of the existing whole. The fixed
    /// area ceiling prevents an exterior probe from selecting the scene.
    static func acceptWholeExpansion(part: ImageEditMask, whole: ImageEditMask,
                                     candidate: ImageEditMask) -> Bool {
        guard part.width == whole.width, part.height == whole.height,
              candidate.width == whole.width, candidate.height == whole.height,
              part.values.count == whole.values.count, candidate.values.count == whole.values.count else { return false }
        var partArea = 0, wholeArea = 0, candidateArea = 0, partOverlap = 0, wholeOverlap = 0
        for p in whole.values.indices {
            let inPart = part.values[p] >= 128, inWhole = whole.values[p] >= 128, inCandidate = candidate.values[p] >= 128
            if inPart { partArea += 1 }
            if inWhole { wholeArea += 1 }
            if inCandidate { candidateArea += 1 }
            if inPart && inCandidate { partOverlap += 1 }
            if inWhole && inCandidate { wholeOverlap += 1 }
        }
        return partArea > 0 && wholeArea > 0 && candidateArea > wholeArea && candidateArea <= wholeArea * 4
            && partOverlap * 100 >= partArea * 95 && wholeOverlap * 5 >= wholeArea * 4
    }

    /// Candidates already contain the click and have been reduced to its
    /// connected component. Context may enlarge a whole, never shrink it.
    static func broaderWhole(_ original: ImageEditMask?, _ candidate: ImageEditMask?) -> ImageEditMask? {
        guard let original else { return candidate }
        guard let candidate, candidate.width == original.width,
              candidate.height == original.height,
              candidate.values.count == original.values.count else { return original }
        let area = original.values.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        let candidateArea = candidate.values.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
        // A broader prompt must retain the original component. Otherwise it
        // can jump to a neighbouring object that happens to touch the click.
        let overlap = original.values.indices.reduce(0) {
            $0 + (original.values[$1] >= 128 && candidate.values[$1] >= 128 ? 1 : 0)
        }
        return candidateArea > area && overlap * 100 >= area * 95 ? candidate : original
    }

    static func selectCandidate(masks: MLMultiArray, scores: MLMultiArray, width: Int, height: Int,
                                point: CGPoint, wholeObject: Bool, minimumScore: Float = 0.5,
                                connectedWhole: Bool = true) throws -> ScoredMask? {
        try ImageEditRaster.validateSize(width: width, height: height)
        guard masks.shape.count == 4, masks.shape[0].intValue == 1,
              masks.shape[1].intValue > 0, masks.shape[1].intValue <= 16,
              masks.shape[2].intValue > 0, masks.shape[3].intValue > 0,
              masks.shape[2].intValue <= 1024, masks.shape[3].intValue <= 1024,
              scores.count == masks.shape[1].intValue,
              point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else {
            throw ImageEditError.invalidMask
        }
        let w = masks.shape[3].intValue, h = masks.shape[2].intValue
        let sx = min(width - 1, Int(point.x * Double(width))), sy = min(height - 1, Int(point.y * Double(height)))
        let fx = max(0, min(Double(w - 1), (Double(sx) + 0.5) * Double(w) / Double(width) - 0.5))
        let fy = max(0, min(Double(h - 1), (Double(sy) + 0.5) * Double(h) / Double(height) - 0.5))
        let x0 = Int(fx), y0 = Int(fy), x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1)
        let tx = Float(fx - Double(x0)), ty = Float(fy - Double(y0))
        let strides = masks.strides.map(\.intValue)
        // Scoped storage access: Core ML outputs may be backed by a pixel buffer or IOSurface,
        // which the legacy `dataPointer` reads without locking. One access per mask.
        func mask<Scalar>(_ k: Int, _ type: Scalar.Type, _ float: (Scalar) -> Float) throws -> [Float] {
            try masks.withUnsafeBytes { raw in
                let last = k * strides[1] + (h - 1) * strides[2] + (w - 1) * strides[3]
                guard strides.allSatisfy({ $0 >= 0 }), let base = raw.baseAddress,
                      last < raw.count / MemoryLayout<Scalar>.stride else { throw ImageEditError.invalidMask }
                let buffer = base.assumingMemoryBound(to: Scalar.self)
                var values = [Float](repeating: 0, count: w * h)
                for y in 0..<h { for x in 0..<w {
                    values[y * w + x] = float(buffer[k * strides[1] + y * strides[2] + x * strides[3]])
                } }
                return values
            }
        }
        var chosen: [Float]?, chosenScore = -Float.infinity, chosenArea = -1
        var chosenWhole: ImageEditMask?
        for k in 0..<scores.count {
            let score = scores[k].floatValue
            guard score.isFinite, score >= minimumScore else { continue }
            let values: [Float]
            switch masks.dataType {
            case .float16: values = try mask(k, Float16.self) { Float($0) }
            case .float32: values = try mask(k, Float.self) { $0 }
            case .double: values = try mask(k, Double.self) { Float($0) }
            default: throw ImageEditError.invalidMask
            }
            guard values.allSatisfy(\.isFinite) else { throw ImageEditError.invalidMask }
            let area = values.reduce(0) { $0 + ($1 > 0 ? 1 : 0) }
            let top = values[y0 * w + x0] * (1 - tx) + values[y0 * w + x1] * tx
            let bottom = values[y1 * w + x0] * (1 - tx) + values[y1 * w + x1] * tx
            guard top * (1 - ty) + bottom * ty > 0, area > 0 else { continue }
            if wholeObject && connectedWhole {
                let raster = try Self.rasterMask(values: values, w: w, h: h, width: width, height: height)
                guard let coherent = try ImageObjectSelection.componentProposal(mask: raster,
                    otherInstances: ImageEditMask(width: width, height: height), point: point)?.mask else { continue }
                let coherentArea = coherent.values.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
                if coherentArea > chosenArea {
                    chosenWhole = coherent; chosenScore = score; chosenArea = coherentArea
                }
                continue
            }
            if chosen == nil || (wholeObject ? area > chosenArea : score > chosenScore) {
                chosen = values; chosenScore = score; chosenArea = area
            }
        }
        if let chosenWhole { return ScoredMask(mask: chosenWhole, score: chosenScore) }
        guard let values = chosen else { return nil }
        return ScoredMask(mask: try rasterMask(values: values, w: w, h: h, width: width, height: height),
                          score: chosenScore)
    }

    private static func rasterMask(values: [Float], w: Int, h: Int, width: Int, height: Int) throws -> ImageEditMask {
        var result = ImageEditMask(width: width, height: height)
        for y in 0..<height {
            if y % 64 == 0 { try Task.checkCancellation() }
            let fy = max(0, min(Double(h - 1), (Double(y) + 0.5) * Double(h) / Double(height) - 0.5))
            let y0 = Int(fy), y1 = min(h - 1, y0 + 1), ty = Float(fy - Double(y0))
            for x in 0..<width {
                let fx = max(0, min(Double(w - 1), (Double(x) + 0.5) * Double(w) / Double(width) - 0.5))
                let x0 = Int(fx), x1 = min(w - 1, x0 + 1), tx = Float(fx - Double(x0))
                let top = values[y0 * w + x0] * (1 - tx) + values[y0 * w + x1] * tx
                let bottom = values[y1 * w + x0] * (1 - tx) + values[y1 * w + x1] * tx
                result.values[y * width + x] = top * (1 - ty) + bottom * ty > 0 ? 255 : 0
            }
        }
        return result
    }

    static func contextBox(for mask: ImageEditMask, margin: Double = 0.5) -> CGRect? {
        guard margin.isFinite, (0...1).contains(margin), let b = mask.pixelBounds else { return nil }
        let left = max(0, Double(b[0]) - Double(b[2]) * margin)
        let top = max(0, Double(b[1]) - Double(b[3]) * margin)
        let right = min(Double(mask.width), Double(b[0]) + Double(b[2]) * (1 + margin))
        let bottom = min(Double(mask.height), Double(b[1]) + Double(b[3]) * (1 + margin))
        return CGRect(x: left / Double(mask.width), y: top / Double(mask.height),
                      width: (right - left) / Double(mask.width), height: (bottom - top) / Double(mask.height))
    }

    static func acceptContourRefinement(part: ScoredMask, refined: ScoredMask) -> Bool {
        guard part.score.isFinite, refined.score.isFinite,
              refined.score >= max(0.85, part.score - 0.03),
              part.mask.width == refined.mask.width, part.mask.height == refined.mask.height,
              part.mask.values.count == refined.mask.values.count else { return false }
        var originalArea = 0, refinedArea = 0, intersection = 0, union = 0
        for p in part.mask.values.indices {
            let original = part.mask.values[p] >= 128, candidate = refined.mask.values[p] >= 128
            if original { originalArea += 1 }
            if candidate { refinedArea += 1 }
            if original && candidate { intersection += 1 }
            if original || candidate { union += 1 }
        }
        return originalArea > 0 && refinedArea * 5 >= originalArea * 4
            && refinedArea * 4 <= originalArea * 5 && intersection * 5 >= union * 4
    }

}

extension ImagePromptedSegmentation {
    /// A bright neutral surface may be split into several semantic parts (for
    /// example a painted shell interrupted by joints). Continue its seed colour
    /// within the model's broader subject only when it explains almost all of
    /// the confident part and adds substantial matching surface. Dark/chromatic
    /// seeds keep the learned proposal; matching hair and clothing can otherwise
    /// connect across unrelated parts of a person.
    static func neutralSurface(image: CGImage, part: ImageEditMask, whole: ImageEditMask,
                               point: CGPoint) throws -> ImageEditMask? {
        let w = image.width, h = image.height
        guard part.width == w, part.height == h, whole.width == w, whole.height == h,
              part.values.count == w * h, whole.values.count == w * h,
              point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else {
            throw ImageEditError.invalidMask
        }
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageEditError.format }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let normalized = context.makeImage() else { throw ImageEditError.format }
        let raster = try ImageEditRaster(normalized)
        let weights = [0.054488685, 0.244201342, 0.402619947, 0.244201342, 0.054488685]
        func lab(_ x: Int, _ y: Int) -> SIMD3<Double> {
            var rgb = SIMD3<Double>.zero
            for dy in -2...2 { for dx in -2...2 {
                let p = (min(h - 1, max(0, y + dy)) * w + min(w - 1, max(0, x + dx))) * 4
                rgb += SIMD3(Double(raster.pixels[p]), Double(raster.pixels[p + 1]), Double(raster.pixels[p + 2]))
                    * (weights[dy + 2] * weights[dx + 2])
            } }
            let r = ImageEditLabProfile.decode(rgb.x.rounded() / 255)
            let g = ImageEditLabProfile.decode(rgb.y.rounded() / 255)
            let b = ImageEditLabProfile.decode(rgb.z.rounded() / 255)
            let x = ImageEditLabProfile.labF((0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047)
            let y = ImageEditLabProfile.labF(0.2126729 * r + 0.7151522 * g + 0.072175 * b)
            let z = ImageEditLabProfile.labF((0.0193339 * r + 0.119192 * g + 0.9503041 * b) / 1.08883)
            return SIMD3(116 * y - 16, 500 * (x - y), 200 * (y - z))
        }
        let sx = min(w - 1, Int(point.x * Double(w))), sy = min(h - 1, Int(point.y * Double(h)))
        var channels = [[Double](), [Double](), [Double]()]
        for y in max(0, sy - 2)...min(h - 1, sy + 2) { for x in max(0, sx - 2)...min(w - 1, sx + 2) {
            let color = lab(x, y)
            for c in 0..<3 { channels[c].append(color[c]) }
        } }
        let seed = SIMD3(channels[0].sorted()[channels[0].count / 2], channels[1].sorted()[channels[1].count / 2],
                         channels[2].sorted()[channels[2].count / 2])
        guard seed.x > 70, hypot(seed.y, seed.z) < 8 else { return nil }
        var candidate = ImageEditMask(width: w, height: h)
        for y in 0..<h {
            if y % 32 == 0 { try Task.checkCancellation() }
            for x in 0..<w where whole.values[y * w + x] >= 128 && raster.pixels[(y * w + x) * 4 + 3] > 0 {
                let delta = (lab(x, y) - seed) * SIMD3(0.7, 1, 1)
                if delta.x * delta.x + delta.y * delta.y + delta.z * delta.z <= 225 { candidate.values[y * w + x] = 255 }
            }
        }
        // Keep material islands separated by joints, but discard tiny speckles.
        var visited = [Bool](repeating: false, count: w * h)
        var queue = [Int](); let minimum = max(9, w * h / 10_000)
        for seedPixel in candidate.values.indices where candidate.values[seedPixel] > 0 && !visited[seedPixel] {
            queue.removeAll(keepingCapacity: true); queue.append(seedPixel); visited[seedPixel] = true
            var cursor = 0
            while cursor < queue.count {
                let p = queue[cursor]; cursor += 1
                let x = p % w, y = p / w
                for q in [x > 0 ? p - 1 : -1, x + 1 < w ? p + 1 : -1,
                          y > 0 ? p - w : -1, y + 1 < h ? p + w : -1]
                    where q >= 0 && !visited[q] && candidate.values[q] > 0 {
                    visited[q] = true; queue.append(q)
                }
            }
            if queue.count <= minimum { for p in queue { candidate.values[p] = 0 } }
        }
        var partArea = 0, area = 0, overlap = 0
        for p in candidate.values.indices {
            if part.values[p] >= 128 { partArea += 1 }
            if candidate.values[p] >= 128 {
                area += 1
                if part.values[p] >= 128 { overlap += 1 }
            }
        }
        return partArea > 0 && area * 2 > partArea * 3 && overlap * 100 >= partArea * 85 ? candidate : nil
    }
}
