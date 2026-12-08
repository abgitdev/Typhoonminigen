import Foundation
import CryptoKit
import Flux2Core
import MLX
import MLXNN
import MLXRandom

/// Random tiny tensors only. Exercises the same teacher evaluation order as SimpleLoRATrainer.
@main struct LoRADOPChecks {
    static func require(_ value: Bool, _ message: String) throws {
        if !value { throw NSError(domain: "LoRA DOP: " + message, code: 1) }
    }
    static func delta(_ a: MLXArray, _ b: MLXArray) -> Float {
        precondition(a.shape == b.shape)
        return zip(a.asType(.float32).asArray(Float.self), b.asType(.float32).asArray(Float.self))
            .map { abs($0-$1) }.max() ?? 0
    }
    static func digest(_ model: Flux2Transformer2DModel) -> String {
        var hash = SHA256()
        for (name, value) in model.parameters().flattened().sorted(by: { $0.0 < $1.0 }) {
            hash.update(data: Data(name.utf8)); hash.update(data: value.asData(access: .copy).data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func main() throws {
        // Use CPU operations with random tiny tensors; linked MLX may still initialize Metal.
        Device.setDefault(device: Device(.cpu))
        try Device.withDefaultDevice(.cpu) {
            try Stream.withNewDefaultStream(device: .cpu) { try runChecks() }
        }
    }
    static func runChecks() throws {
        try require(Device.defaultDevice() == .cpu, "CPU fixture device")
        var caseCount = 0
        for checkpointing in [false, true] {
            for attentionOnly in [false, true] {
                MLXRandom.seed(20261001)
                let model = Flux2Transformer2DModel(config: .init(
                    inChannels: 128, outChannels: 128, numLayers: 2, numSingleLayers: 1,
                    attentionHeadDim: 16, numAttentionHeads: 2, jointAttentionDim: 16,
                    guidanceEmbeds: false, axesDimsRope: [4, 4, 4, 4]))
                model.gradientCheckpointing = checkpointing
                let hidden = MLXArray((0..<512).map { sin(Float($0) * 0.071) }).reshaped([1, 4, 128])
                let text = MLXArray((0..<128).map { cos(Float($0) * 0.097) }).reshaped([1, 8, 16])
                let sigma = MLXArray([Float(0.73)])
                let imageIDs = generateImagePositionIDs(height: 2, width: 2)
                let textIDs = generateTextPositionIDs(length: 8).asType(.int32)
                func forward() -> MLXArray {
                    let output = model(hiddenStates: hidden, encoderHiddenStates: text,
                        timestep: sigma, imgIds: imageIDs, txtIds: textIDs)
                    eval(output)
                    precondition(output.shape == [1, 4, 128])
                    precondition(output.asType(.float32).asArray(Float.self).allSatisfy(\.isFinite))
                    return output
                }
                let base = forward(), baseDigest = digest(model)
                model.disableLoRA(); model.disableLoRA()
                try require(delta(forward(), base) == 0, "no-adapter disable changed inference")
                model.restoreLoRAScales(); model.setAllLoRAScales(0)
                try require(digest(model) == baseDigest && delta(forward(), base) == 0,
                            "no-adapter scale operations changed the base")
                model.applyLoRA(rank: 2, alpha: 2, targetBlocks: attentionOnly ? .attentionOnly : .all)
                model.freeze(recursive: true); model.unfreezeLoRAParameters()
                let adapters = model.namedModules().compactMap { name, module -> (String, LoRAInjectedLinear)? in
                    guard let lora = module as? LoRAInjectedLinear else { return nil }
                    return (name, lora)
                }.sorted { $0.0 < $1.0 }
                try require(adapters.count == (attentionOnly ? 18 : 26), "actual injected adapter traversal")
                try require(Set(adapters.map { ObjectIdentifier($0.1) }).count == adapters.count,
                            "module traversal duplicated an adapter")
                try require(model.trainableParameters().flattened().count == adapters.count * 2,
                            "scale snapshots must not add trainable parameters")
                try require(delta(forward(), base) == 0, "zero-B initialization changed inference")
                var selections: [(String, (String) -> Bool)] = [
                    ("zero B", { _ in false }),
                    ("attention only", { $0.contains(".attn.") })]
                if !attentionOnly {
                    selections += [
                        ("image FFN input", { $0.hasSuffix(".ff.activation.proj") }),
                        ("image FFN output", { $0.hasSuffix(".ff.linearOut") }),
                        ("text FFN input", { $0.hasSuffix(".ffContext.activation.proj") }),
                        ("text FFN output", { $0.hasSuffix(".ffContext.linearOut") }),
                        ("all FFN", { $0.contains(".ff.") || $0.contains(".ffContext.") })]
                }
                selections.append(("all adapters", { _ in true }))
                for (label, selected) in selections {
                    for (name, lora) in adapters {
                        lora.loraScale = lora.originalLoraScale
                        // A synthetic nonzero B update; initial zero B would hide an incomplete disable.
                        lora.loraB = selected(name)
                            ? MLXArray((0..<lora.loraB.size).map { sin(Float($0) * 0.173 + 0.4) * 0.2 }).reshaped(lora.loraB.shape)
                            : MLXArray.zeros(lora.loraB.shape)
                    }
                    let student = forward(), before = digest(model)
                    if label != "zero B" { try require(delta(student, base) > 0.00001, label + " update was ineffective") }
                    model.disableLoRA()
                    let teacher = stopGradient(forward()); eval(teacher)
                    model.restoreLoRAScales()
                    let difference = delta(teacher, base)
                    try require(difference == 0, "\(label): teacher differs from base by \(difference)")
                    try require(delta(forward(), student) == 0, label + " did not restore student")
                    try require(digest(model) == before, label + " changed weights")
                    caseCount += 1
                }
                let customScales = adapters.indices.map { i -> Float in
                    i % 3 == 0 ? 0 : (i % 3 == 1 ? -0.4 : 0.65 + Float(i) * 0.01)
                }
                for (i, adapter) in adapters.enumerated() { adapter.1.loraScale = customScales[i] }
                let customStudent = forward(), before = digest(model)
                model.disableLoRA(); model.disableLoRA()
                try require(adapters.allSatisfy { $0.1.loraScale == 0 }, "disable missed an injected adapter")
                try require(delta(forward(), base) == 0, "heterogeneous-scale teacher differs from base")
                model.restoreLoRAScales()
                try require(adapters.map { $0.1.loraScale } == customScales, "individual scales were not restored")
                try require(delta(forward(), customStudent) == 0, "heterogeneous student changed")
                try require(digest(model) == before, "scale snapshots changed parameters")
                // A second pass must save new scales, not a stale snapshot.
                model.setAllLoRAScales(0.37); model.disableLoRA(); model.restoreLoRAScales()
                try require(adapters.allSatisfy { $0.1.loraScale == 0.37 }, "DOP snapshot was not cleared")
                // Standalone restore returns each original injection scale.
                model.restoreLoRAScales()
                try require(adapters.allSatisfy { $0.1.loraScale == $0.1.originalLoraScale }, "standalone restore contract")
                model.setAllLoRAScales(0)
                try require(adapters.allSatisfy { $0.1.loraScale == 0 } && delta(forward(), base) == 0,
                            "setAllLoRAScales missed an injected adapter")
                caseCount += 4
            }
        }
        print("PASS: \(caseCount) DOP cases; all/attention-only targets, four FFN projections, zero-B/no-LoRA, teacher/base equality, heterogeneous scale restoration and both checkpoint modes; random CPU tensors only")
    }
}
