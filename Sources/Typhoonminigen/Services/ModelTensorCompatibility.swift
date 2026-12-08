import Foundation
import CoreFoundation

/// Header-only contracts for the exact architectures consumed by the current loaders.
/// This checks structural loadability, not tensor values, model quality or provenance.
/// Keep these schemas in sync with Qwen3ForCausalLM and Flux2WeightLoader.
enum ModelTensorCompatibility {
    struct Tensor: Equatable, Sendable {
        let shape: [Int]
        let dtype: String
    }
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { L10n.tr("Incompatible model tensors: \(detail)") }
    }
    struct Report: Sendable {
        let architecture: String
        let storedPrecision: String
        let format: String
        let tensorCount: Int
        let isFullyChecked: Bool
    }

    private static let floats: Set<String> = ["F16", "BF16", "F32"]

    static func validate(_ tensors: [String: Tensor], config: [String: Any], component: ImportableComponent) throws -> Report {
        try validateFieldTypes(config)
        switch component {
        case .sam21Tiny: throw Failure(detail: "Core ML packages require their pinned package validation")
        case .qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit:
            try validateQwen(tensors, config: config, component: component)
        case .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase:
            guard config["_class_name"] as? String == "Flux2KleinPipeline" else { throw Failure(detail: "Klein pipeline configuration") }
            let base = component == .transformer4BBase || component == .transformer9BBase
            guard (config["is_distilled"] as? Bool ?? false) == !base else { throw Failure(detail: "distilled/base configuration") }
            try compare(tensors, expected: bfl(is9B: component == .transformer9B || component == .transformer9BBase))
        case .transformer4B:
            try validateTransformerConfig(config)
            try validateQuanto(tensors)
        case .vae:
            try validateVAEConfig(config)
            var expected = vae()
            // The PyTorch batch counter is not used during inference.
            if tensors["bn.num_batches_tracked"] != nil { expected["bn.num_batches_tracked"] = Tensor(shape: [], dtype: "I64") }
            try compare(tensors, expected: expected)
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            try validateVision(tensors, config: config, component: component)
        }
        let architecture: String, precision: String, format: String
        let fullyChecked: Bool
        switch component {
        case .sam21Tiny: throw Failure(detail: "Core ML packages require their pinned package validation")
        case .qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit:
            architecture = (component == .qwen8B || component == .qwen8B4bit) ? "Qwen3 8B" : "Qwen3 4B"
            precision = "MLX affine \(component == .qwen4B || component == .qwen8B ? 8 : 4)-bit · group 64"
            format = "safetensors / MLX"; fullyChecked = true
        case .transformer4B:
            architecture = "FLUX.2 Klein 4B"; precision = "Quanto int8"; format = "safetensors / Diffusers"; fullyChecked = true
        case .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase:
            architecture = (component == .transformer9B || component == .transformer9BBase) ? "FLUX.2 Klein 9B" : "FLUX.2 Klein 4B"
            precision = Set(tensors.values.map(\.dtype)).sorted().joined(separator: "/")
            format = "safetensors / BFL"; fullyChecked = true
        case .vae:
            architecture = "AutoencoderKLFlux2"
            precision = Set(tensors.values.map(\.dtype).filter { $0 != "I64" }).sorted().joined(separator: "/")
            format = "safetensors / Diffusers"; fullyChecked = true
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            let option = VisionModelCatalog.option(for: component)!
            architecture = option.name.components(separatedBy: " · ")[0] + " Vision"
            precision = "MLX affine \(option.quantizationBits)-bit · group 64; floating vision"
            format = "safetensors / MLX"; fullyChecked = true
        }
        return Report(architecture: architecture, storedPrecision: precision, format: format, tensorCount: tensors.count, isFullyChecked: fullyChecked)
    }

    private static func validateFieldTypes(_ config: [String: Any]) throws {
        let booleans = ["tie_word_embeddings", "attention_bias", "use_sliding_window", "guidance_embeds", "is_distilled", "mid_block_add_attention", "use_quant_conv", "use_post_quant_conv"]
        let numbers = ["hidden_size", "intermediate_size", "num_hidden_layers", "num_attention_heads", "num_key_value_heads", "head_dim", "vocab_size", "max_position_embeddings", "attention_dropout", "rms_norm_eps", "rope_theta", "num_layers", "num_single_layers", "attention_head_dim", "in_channels", "out_channels", "joint_attention_dim", "mlp_ratio", "timestep_guidance_channels", "latent_channels", "layers_per_block", "norm_num_groups"]
        for key in booleans {
            if let value = config[key], !(value is NSNull) {
                guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw Failure(detail: "configuration type of \(key)") }
            }
        }
        for key in numbers {
            if let value = config[key], !(value is NSNull) {
                guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { throw Failure(detail: "configuration type of \(key)") }
                if !["attention_dropout", "rms_norm_eps", "rope_theta", "mlp_ratio"].contains(key), value.doubleValue.rounded() != value.doubleValue {
                    throw Failure(detail: "configuration integer of \(key)")
                }
            }
        }
        for key in ["hidden_act", "activation_function", "act_fn"] {
            if let value = config[key], !(value is NSNull), !(value is String) { throw Failure(detail: "configuration type of \(key)") }
        }
        for key in ["axes_dims_rope", "block_out_channels"] {
            if let value = config[key], !(value is NSNull), !(value is [Int]) { throw Failure(detail: "configuration type of \(key)") }
        }
    }

    private static func compare(_ tensors: [String: Tensor], expected: [String: Tensor]) throws {
        let actualKeys = Set(tensors.keys), expectedKeys = Set(expected.keys)
        if let missing = expectedKeys.subtracting(actualKeys).sorted().first { throw Failure(detail: "missing \(missing)") }
        if let extra = actualKeys.subtracting(expectedKeys).sorted().first { throw Failure(detail: "unexpected \(extra)") }
        for key in expected.keys.sorted() {
            guard let actual = tensors[key], let wanted = expected[key], actual.shape == wanted.shape else {
                throw Failure(detail: "shape of \(key)")
            }
            // "float" means a loader-supported, uncompressed floating tensor.
            guard wanted.dtype == "float" ? floats.contains(actual.dtype) : actual.dtype == wanted.dtype else {
                throw Failure(detail: "dtype of \(key)")
            }
        }
    }

    private static func validateQwen(_ tensors: [String: Tensor], config: [String: Any], component: ImportableComponent) throws {
        let is8B = component == .qwen8B || component == .qwen8B4bit
        let bits = component == .qwen4B || component == .qwen8B ? 8 : 4
        guard config["model_type"] as? String == "qwen3",
              config["architectures"] as? [String] == ["Qwen3ForCausalLM"],
              config["hidden_size"] as? Int == (is8B ? 4096 : 2560),
              config["intermediate_size"] as? Int == (is8B ? 12288 : 9728),
              config["num_hidden_layers"] as? Int == 36,
              config["num_attention_heads"] as? Int == 32,
              config["num_key_value_heads"] as? Int == 8,
              config["head_dim"] as? Int == 128,
              config["vocab_size"] as? Int == 151936,
              let maxPositions = config["max_position_embeddings"] as? Int, maxPositions >= 512,
              (config["hidden_act"] as? String ?? "silu") == "silu",
              (config["attention_bias"] as? Bool ?? false) == false,
              (config["attention_dropout"] as? Double ?? 0) == 0,
              (config["rms_norm_eps"] as? Double ?? 1e-6) == 1e-6,
              (config["rope_theta"] as? Double ?? 1_000_000) == 1_000_000,
              (config["use_sliding_window"] as? Bool ?? false) == false,
              config["rope_scaling"] == nil || config["rope_scaling"] is NSNull else {
            throw Failure(detail: "unsupported Qwen3 configuration")
        }
        if let layers = config["layer_types"] {
            guard let values = layers as? [String], values.count == 36,
                  values.allSatisfy({ $0 == "full_attention" }) else { throw Failure(detail: "Qwen3 attention layout") }
        }
        if let rawRope = config["rope_parameters"], !(rawRope is NSNull) {
            guard let rope = rawRope as? [String: Any],
                  rope["rope_type"] == nil || rope["rope_type"] as? String == "default",
                  rope["rope_theta"] == nil || rope["rope_theta"] as? Double == 1_000_000 else { throw Failure(detail: "Qwen3 RoPE configuration") }
        }
        guard let quant = config["quantization"] as? [String: Any] else { throw Failure(detail: "MLX affine quantization is required") }
        try validateQuantization(quant, bits: bits)
        if let other = config["quantization_config"] {
            guard let quant = other as? [String: Any] else { throw Failure(detail: "quantization configuration") }
            try validateQuantization(quant, bits: bits)
        }
        let tied = config["tie_word_embeddings"] as? Bool ?? false
        let hasHead = tensors.keys.contains { $0.hasPrefix("lm_head.") }
        guard tied || hasHead else { throw Failure(detail: "missing untied lm_head") }
        try compare(tensors, expected: qwen(is8B: is8B, bits: bits, includeHead: hasHead))
        // MLX's quantizedMM requires scales and affine offsets of the same dtype.
        for (key, scale) in tensors where key.hasSuffix(".scales") {
            let bias = String(key.dropLast("scales".count)) + "biases"
            guard tensors[bias]?.dtype == scale.dtype else { throw Failure(detail: "affine dtype of \(key)") }
        }
    }

    private static func validateQuantization(_ config: [String: Any], bits: Int) throws {
        guard config["bits"] as? Int == bits, config["group_size"] as? Int == 64,
              config["mode"] == nil || config["mode"] as? String == "affine",
              Set(config.keys).isSubset(of: ["bits", "group_size", "mode"]) else {
            throw Failure(detail: "only uniform MLX affine \(bits)-bit/group64 is supported")
        }
    }

    private struct VisionShape {
        let hidden: Int, intermediate: Int, layers: Int, heads: Int, kvHeads: Int, valueHeads: Int
        let visionHidden: Int, visionIntermediate: Int, visionLayers: Int, visionHeads: Int
        let untiedHead: Bool
    }

    private static func visionShape(_ component: ImportableComponent) -> VisionShape? {
        switch component {
        case .qwenVLM3508B4bit:
            return VisionShape(hidden: 1024, intermediate: 3584, layers: 24, heads: 8, kvHeads: 2, valueHeads: 16,
                               visionHidden: 768, visionIntermediate: 3072, visionLayers: 12, visionHeads: 12, untiedHead: false)
        case .qwenVLM352B4bit:
            return VisionShape(hidden: 2048, intermediate: 6144, layers: 24, heads: 8, kvHeads: 2, valueHeads: 16,
                               visionHidden: 1024, visionIntermediate: 4096, visionLayers: 24, visionHeads: 16, untiedHead: false)
        case .qwenVLM35, .qwenVLM358bit:
            return VisionShape(hidden: 2560, intermediate: 9216, layers: 32, heads: 16, kvHeads: 4, valueHeads: 32,
                               visionHidden: 1024, visionIntermediate: 4096, visionLayers: 24, visionHeads: 16, untiedHead: false)
        case .qwenVLM359B4bit:
            return VisionShape(hidden: 4096, intermediate: 12288, layers: 32, heads: 16, kvHeads: 4, valueHeads: 32,
                               visionHidden: 1152, visionIntermediate: 4304, visionLayers: 27, visionHeads: 16, untiedHead: true)
        case .qwenVLM3827B4bit:
            return VisionShape(hidden: 5120, intermediate: 17408, layers: 64, heads: 24, kvHeads: 4, valueHeads: 48,
                               visionHidden: 1152, visionIntermediate: 4304, visionLayers: 27, visionHeads: 16, untiedHead: true)
        default: return nil
        }
    }

    /// Shared by discovery and full preflight so a text-only or differently sized
    /// Qwen3.5 checkpoint cannot be assigned a supported vision slot.
    static func validateVisionConfiguration(_ config: [String: Any], component: ImportableComponent) throws {
        guard let shape = visionShape(component), let option = VisionModelCatalog.option(for: component),
              config["model_type"] as? String == "qwen3_5",
              config["architectures"] as? [String] == ["Qwen3_5ForConditionalGeneration"],
              let text = config["text_config"] as? [String: Any], let vision = config["vision_config"] as? [String: Any],
              text["model_type"] as? String == "qwen3_5_text",
              vision["model_type"] as? String == "qwen3_5" else { throw Failure(detail: "unsupported Qwen3.5 vision architecture") }
        try validateFieldTypes(config); try validateFieldTypes(text); try validateFieldTypes(vision)
        func numbers(_ values: [String: Any], _ expected: [String: Double]) throws {
            for (key, wanted) in expected {
                guard let number = values[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number.doubleValue == wanted else { throw Failure(detail: "Qwen3.5 configuration \(key)") }
            }
        }
        func boolean(_ values: [String: Any], _ key: String, _ expected: Bool, required: Bool = true) throws {
            if !required && values[key] == nil { return }
            guard let value = values[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID(),
                  value.boolValue == expected else { throw Failure(detail: "Qwen3.5 configuration \(key)") }
        }
        try numbers(text, ["hidden_size": Double(shape.hidden), "intermediate_size": Double(shape.intermediate),
            "num_hidden_layers": Double(shape.layers), "num_attention_heads": Double(shape.heads),
            "num_key_value_heads": Double(shape.kvHeads), "head_dim": 256, "vocab_size": 248320,
            "full_attention_interval": 4, "linear_conv_kernel_dim": 4, "linear_key_head_dim": 128,
            "linear_num_key_heads": 16, "linear_num_value_heads": Double(shape.valueHeads),
            "linear_value_head_dim": 128, "rms_norm_eps": 1e-6, "eos_token_id": 248044])
        try numbers(vision, ["hidden_size": Double(shape.visionHidden), "intermediate_size": Double(shape.visionIntermediate),
            "depth": Double(shape.visionLayers), "num_heads": Double(shape.visionHeads), "out_hidden_size": Double(shape.hidden),
            "patch_size": 16, "spatial_merge_size": 2, "temporal_patch_size": 2, "in_channels": 3, "num_position_embeddings": 2304])
        try numbers(config, ["image_token_id": 248056, "video_token_id": 248057,
                             "vision_start_token_id": 248053, "vision_end_token_id": 248054])
        try boolean(text, "attention_bias", false)
        try boolean(text, "attn_output_gate", true)
        try boolean(config, "tie_word_embeddings", !shape.untiedHead)
        // The 9B source omits the nested flag; its explicit lm_head is mandatory.
        try boolean(text, "tie_word_embeddings", !shape.untiedHead, required: !shape.untiedHead)
        guard text["hidden_act"] as? String == "silu", (text["attention_dropout"] as? Double ?? 0) == 0,
              let positions = text["max_position_embeddings"] as? Int, positions >= 512,
              text["layer_types"] as? [String] == (0..<shape.layers).map({ ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" }),
              vision["hidden_act"] as? String == "gelu_pytorch_tanh",
              (vision["deepstack_visual_indexes"] as? [Int] ?? []).isEmpty,
              (text["mlp_only_layers"] as? [Int] ?? []).isEmpty,
              let rope = text["rope_parameters"] as? [String: Any],
              rope["rope_type"] as? String == "default", rope["mrope_section"] as? [Int] == [11,11,10],
              let quant = config["quantization"] as? [String: Any] else { throw Failure(detail: "Qwen3.5 attention or vision configuration") }
        for (values, key) in [(vision, "deepstack_visual_indexes"), (text, "mlp_only_layers")] {
            if let value = values[key], !(value is [Int]) { throw Failure(detail: "Qwen3.5 configuration \(key)") }
        }
        try numbers(rope, ["rope_theta": 10_000_000, "partial_rotary_factor": 0.25])
        try boolean(rope, "mrope_interleaved", true)
        try validateQuantization(quant, bits: option.quantizationBits)
        if let other = config["quantization_config"] {
            guard let quant = other as? [String: Any] else { throw Failure(detail: "quantization configuration") }
            try validateQuantization(quant, bits: option.quantizationBits)
        }
    }

    private static func validateVision(_ tensors: [String: Tensor], config: [String: Any], component: ImportableComponent) throws {
        try validateVisionConfiguration(config, component: component)
        let shape = visionShape(component)!
        let hasHead = tensors.keys.contains { $0.hasPrefix("language_model.lm_head.") }
        guard !shape.untiedHead || hasHead else { throw Failure(detail: "missing untied vision lm_head") }
        try compare(tensors, expected: visionTensors(shape, bits: VisionModelCatalog.option(for: component)!.quantizationBits, includeHead: hasHead))
        for (key, scale) in tensors where key.hasSuffix(".scales") {
            guard tensors[String(key.dropLast("scales".count)) + "biases"]?.dtype == scale.dtype else {
                throw Failure(detail: "affine dtype of \(key)")
            }
        }
    }

    /// Exact MLX language + floating vision layout, built only from small metadata.
    private static func visionTensors(_ s: VisionShape, bits: Int, includeHead: Bool) -> [String: Tensor] {
        var tensors: [String: Tensor] = [:]
        func plain(_ name: String, _ shape: [Int]) { tensors[name] = Tensor(shape: shape, dtype: "float") }
        func quant(_ name: String, _ output: Int, _ input: Int) {
            tensors[name + ".weight"] = Tensor(shape: [output, input * bits / 32], dtype: "U32")
            plain(name + ".scales", [output, input / 64]); plain(name + ".biases", [output, input / 64])
        }
        func pair(_ name: String, _ shape: [Int]) {
            plain(name + ".weight", shape); plain(name + ".bias", [shape[0]])
        }
        let language = "language_model.model."
        quant(language + "embed_tokens", 248320, s.hidden)
        plain(language + "norm.weight", [s.hidden])
        if includeHead { quant("language_model.lm_head", 248320, s.hidden) }
        for layer in 0..<s.layers {
            let p = language + "layers.\(layer)."
            plain(p + "input_layernorm.weight", [s.hidden]); plain(p + "post_attention_layernorm.weight", [s.hidden])
            quant(p + "mlp.gate_proj", s.intermediate, s.hidden); quant(p + "mlp.up_proj", s.intermediate, s.hidden)
            quant(p + "mlp.down_proj", s.hidden, s.intermediate)
            if (layer + 1) % 4 == 0 {
                quant(p + "self_attn.q_proj", 2 * s.heads * 256, s.hidden)
                quant(p + "self_attn.k_proj", s.kvHeads * 256, s.hidden); quant(p + "self_attn.v_proj", s.kvHeads * 256, s.hidden)
                quant(p + "self_attn.o_proj", s.hidden, s.heads * 256)
                plain(p + "self_attn.q_norm.weight", [256]); plain(p + "self_attn.k_norm.weight", [256])
            } else {
                let value = s.valueHeads * 128, convolution = 2 * 16 * 128 + value
                quant(p + "linear_attn.in_proj_qkv", convolution, s.hidden); quant(p + "linear_attn.in_proj_z", value, s.hidden)
                quant(p + "linear_attn.in_proj_a", s.valueHeads, s.hidden); quant(p + "linear_attn.in_proj_b", s.valueHeads, s.hidden)
                quant(p + "linear_attn.out_proj", s.hidden, value)
                plain(p + "linear_attn.conv1d.weight", [convolution, 4, 1]); plain(p + "linear_attn.norm.weight", [128])
                plain(p + "linear_attn.A_log", [s.valueHeads]); plain(p + "linear_attn.dt_bias", [s.valueHeads])
            }
        }
        let vision = "vision_tower.", d = s.visionHidden, merged = s.visionHidden * 4
        pair(vision + "patch_embed.proj", [d,2,16,16,3]); plain(vision + "pos_embed.weight", [2304,d])
        pair(vision + "merger.norm", [d]); pair(vision + "merger.linear_fc1", [merged,merged])
        pair(vision + "merger.linear_fc2", [s.hidden,merged])
        for layer in 0..<s.visionLayers {
            let p = vision + "blocks.\(layer)."
            pair(p + "norm1", [d]); pair(p + "norm2", [d])
            pair(p + "attn.qkv", [3*d,d]); pair(p + "attn.proj", [d,d])
            pair(p + "mlp.linear_fc1", [s.visionIntermediate,d]); pair(p + "mlp.linear_fc2", [d,s.visionIntermediate])
        }
        return tensors
    }

    private static func validateTransformerConfig(_ c: [String: Any]) throws {
        if let patch = c["patch_size"], !(patch is NSNull) {
            guard let number = patch as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == 1 else {
                throw Failure(detail: "transformer patch_size")
            }
        }
        guard c["_class_name"] as? String == "Flux2Transformer2DModel",
              c["num_layers"] as? Int == 5, c["num_single_layers"] as? Int == 20,
              c["num_attention_heads"] as? Int == 24, c["attention_head_dim"] as? Int == 128,
              c["in_channels"] as? Int == 128, c["joint_attention_dim"] as? Int == 7680,
              (c["patch_size"] as? Int ?? 1) == 1,
              (c["out_channels"] as? Int ?? 128) == 128,
              (c["guidance_embeds"] as? Bool ?? false) == false,
              (c["mlp_ratio"] as? Double ?? 3) == 3,
              (c["rope_theta"] as? Double ?? 2000) == 2000,
              (c["axes_dims_rope"] as? [Int] ?? [32,32,32,32]) == [32,32,32,32],
              (c["timestep_guidance_channels"] as? Int ?? 256) == 256,
              (c["activation_function"] as? String ?? "silu") == "silu" else {
            throw Failure(detail: "unsupported Klein 4B transformer configuration")
        }
    }

    private static func validateQuanto(_ tensors: [String: Tensor]) throws {
        // Current 4B int8 loader dequantizes per-output-channel quanto weights.
        // Accept exactly that layout; a raw BF16 transformer belongs in its BF16 slot.
        let plain = diffusers4B()
        var expected: [String: Tensor] = [:]
        for (key, tensor) in plain {
            if tensor.shape.count == 2 {
                expected[key + "._data"] = Tensor(shape: tensor.shape, dtype: "I8")
                expected[key + "._scale"] = Tensor(shape: [tensor.shape[0], 1], dtype: "float")
                let module = String(key.dropLast("weight".count))
                for suffix in ["input_scale", "output_scale"] where tensors[module + suffix] != nil {
                    expected[module + suffix] = Tensor(shape: [], dtype: "float")
                }
            } else { expected[key] = tensor }
        }
        try compare(tensors, expected: expected)
    }

    private static func validateVAEConfig(_ c: [String: Any]) throws {
        if let patch = c["patch_size"], !(patch is NSNull), patch as? [Int] != [2,2] {
            throw Failure(detail: "VAE patch_size")
        }
        guard c["_class_name"] as? String == "AutoencoderKLFlux2",
              (c["in_channels"] as? Int ?? 3) == 3, (c["out_channels"] as? Int ?? 3) == 3,
              (c["latent_channels"] as? Int ?? 32) == 32,
              (c["block_out_channels"] as? [Int] ?? [128,256,512,512]) == [128,256,512,512],
              (c["layers_per_block"] as? Int ?? 2) == 2,
              (c["norm_num_groups"] as? Int ?? 32) == 32,
              (c["act_fn"] as? String ?? "silu") == "silu",
              (c["mid_block_add_attention"] as? Bool ?? true),
              (c["use_quant_conv"] as? Bool ?? true), (c["use_post_quant_conv"] as? Bool ?? true),
              (c["patch_size"] as? [Int] ?? [2,2]) == [2,2] else {
            throw Failure(detail: "unsupported FLUX.2 VAE configuration")
        }
    }

    // These construct metadata only: never allocate weight arrays or initialize MLX.
    static func qwen(is8B: Bool, bits: Int, includeHead: Bool) -> [String: Tensor] {
        let hidden = is8B ? 4096 : 2560, intermediate = is8B ? 12288 : 9728
        var result: [String: Tensor] = [:]
        func norm(_ key: String, _ dim: Int) { result[key + ".weight"] = Tensor(shape: [dim], dtype: "float") }
        func quant(_ key: String, _ out: Int, _ input: Int) {
            result[key + ".weight"] = Tensor(shape: [out, input / (32 / bits)], dtype: "U32")
            result[key + ".scales"] = Tensor(shape: [out, input / 64], dtype: "float")
            result[key + ".biases"] = Tensor(shape: [out, input / 64], dtype: "float")
        }
        quant("model.embed_tokens", 151936, hidden)
        if includeHead { quant("lm_head", 151936, hidden) }
        norm("model.norm", hidden)
        for layer in 0..<36 {
            let p = "model.layers.\(layer)."
            norm(p + "input_layernorm", hidden); norm(p + "post_attention_layernorm", hidden)
            norm(p + "self_attn.q_norm", 128); norm(p + "self_attn.k_norm", 128)
            quant(p + "self_attn.q_proj", 4096, hidden)
            quant(p + "self_attn.k_proj", 1024, hidden); quant(p + "self_attn.v_proj", 1024, hidden)
            quant(p + "self_attn.o_proj", hidden, 4096)
            quant(p + "mlp.gate_proj", intermediate, hidden); quant(p + "mlp.up_proj", intermediate, hidden)
            quant(p + "mlp.down_proj", hidden, intermediate)
        }
        return result
    }

    static func bfl(is9B: Bool) -> [String: Tensor] {
        let d = is9B ? 4096 : 3072
        var r: [String: Tensor] = [:]
        func add(_ key: String, _ shape: [Int]) { r[key] = Tensor(shape: shape, dtype: "float") }
        add("img_in.weight", [d,128]); add("txt_in.weight", [d,is9B ? 12288 : 7680])
        add("time_in.in_layer.weight", [d,256]); add("time_in.out_layer.weight", [d,d])
        add("double_stream_modulation_img.lin.weight", [6*d,d]); add("double_stream_modulation_txt.lin.weight", [6*d,d])
        add("single_stream_modulation.lin.weight", [3*d,d])
        add("final_layer.adaLN_modulation.1.weight", [2*d,d]); add("final_layer.linear.weight", [128,d])
        for i in 0..<(is9B ? 8 : 5) {
            for stream in ["img", "txt"] {
                let p = "double_blocks.\(i).\(stream)"
                add(p + "_attn.qkv.weight", [3*d,d]); add(p + "_attn.proj.weight", [d,d])
                add(p + "_attn.norm.query_norm.scale", [128]); add(p + "_attn.norm.key_norm.scale", [128])
                add(p + "_mlp.0.weight", [6*d,d]); add(p + "_mlp.2.weight", [d,3*d])
            }
        }
        for i in 0..<(is9B ? 24 : 20) {
            let p = "single_blocks.\(i)."
            add(p + "linear1.weight", [9*d,d]); add(p + "linear2.weight", [d,4*d])
            add(p + "norm.query_norm.scale", [128]); add(p + "norm.key_norm.scale", [128])
        }
        return r
    }

    static func diffusers4B() -> [String: Tensor] {
        let d = 3072
        var r: [String: Tensor] = [:]
        func add(_ key: String, _ shape: [Int]) { r[key + ".weight"] = Tensor(shape: shape, dtype: "float") }
        add("x_embedder", [d,128]); add("context_embedder", [d,7680])
        add("time_guidance_embed.timestep_embedder.linear_1", [d,256]); add("time_guidance_embed.timestep_embedder.linear_2", [d,d])
        add("double_stream_modulation_img.linear", [6*d,d]); add("double_stream_modulation_txt.linear", [6*d,d])
        add("single_stream_modulation.linear", [3*d,d]); add("norm_out.linear", [2*d,d]); add("proj_out", [128,d])
        for i in 0..<5 {
            let p = "transformer_blocks.\(i)."
            for part in ["to_q", "to_k", "to_v", "add_q_proj", "add_k_proj", "add_v_proj", "to_out.0", "to_add_out"] { add(p + "attn." + part, [d,d]) }
            for part in ["norm_q", "norm_k", "norm_added_q", "norm_added_k"] { add(p + "attn." + part, [128]) }
            for stream in ["ff", "ff_context"] {
                add(p + stream + ".linear_in", [6*d,d]); add(p + stream + ".linear_out", [d,3*d])
            }
        }
        for i in 0..<20 {
            let p = "single_transformer_blocks.\(i).attn."
            add(p + "to_qkv_mlp_proj", [9*d,d]); add(p + "to_out", [d,4*d])
            add(p + "norm_q", [128]); add(p + "norm_k", [128])
        }
        return r
    }

    static func vae() -> [String: Tensor] {
        var r: [String: Tensor] = [:]
        func pair(_ key: String, _ shape: [Int]) {
            r[key + ".weight"] = Tensor(shape: shape, dtype: "float")
            r[key + ".bias"] = Tensor(shape: [shape[0]], dtype: "float")
        }
        func resnet(_ key: String, _ input: Int, _ out: Int) {
            pair(key + ".norm1", [input]); pair(key + ".conv1", [out,input,3,3])
            pair(key + ".norm2", [out]); pair(key + ".conv2", [out,out,3,3])
            if input != out { pair(key + ".conv_shortcut", [out,input,1,1]) }
        }
        for (side, channels) in [("encoder", [128,256,512,512]), ("decoder", [512,512,256,128])] {
            let encoder = side == "encoder"
            pair(side + ".conv_in", encoder ? [128,3,3,3] : [512,32,3,3])
            pair(side + ".conv_norm_out", [encoder ? 512 : 128])
            pair(side + ".conv_out", encoder ? [64,512,3,3] : [3,128,3,3])
            resnet(side + ".mid_block.resnets.0", 512, 512); resnet(side + ".mid_block.resnets.1", 512, 512)
            pair(side + ".mid_block.attentions.0.group_norm", [512])
            for part in ["to_q", "to_k", "to_v", "to_out.0"] { pair(side + ".mid_block.attentions.0." + part, [512,512]) }
            var previous = channels[0]
            for (i, out) in channels.enumerated() {
                let p = side + (encoder ? ".down_blocks." : ".up_blocks.") + "\(i)."
                for j in 0..<(encoder ? 2 : 3) {
                    resnet(p + "resnets.\(j)", previous, out); previous = out
                }
                if i < 3 { pair(p + (encoder ? "downsamplers" : "upsamplers") + ".0.conv", [out,out,3,3]) }
            }
        }
        pair("quant_conv", [64,64,1,1]); pair("post_quant_conv", [32,32,1,1])
        r["bn.running_mean"] = Tensor(shape: [128], dtype: "float")
        r["bn.running_var"] = Tensor(shape: [128], dtype: "float")
        return r
    }
}
