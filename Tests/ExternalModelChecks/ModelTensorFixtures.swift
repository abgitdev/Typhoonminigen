import Foundation

/// Synthetic sparse tensors: complete loader layouts without allocating model payloads.
/// Shapes are specified independently of ModelTensorCompatibility's schema builders.
enum ModelTensorFixtures {
    struct Entry {
        var shape: [Int]
        var dtype: String = "BF16"
    }
    static func config(for component: ImportableComponent) -> [String: Any] {
        switch component {
        case .vae:
            return ["_class_name": "AutoencoderKLFlux2", "latent_channels": 32,
                    "block_out_channels": [128,256,512,512], "layers_per_block": 2]
        case .transformer4B:
            return ["_class_name": "Flux2Transformer2DModel", "num_layers": 5, "num_single_layers": 20,
                    "num_attention_heads": 24, "attention_head_dim": 128, "in_channels": 128, "joint_attention_dim": 7680]
        case .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase:
            return ["_class_name": "Flux2KleinPipeline", "is_distilled": component == .transformer4BBF16 || component == .transformer9B]
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            return visionConfig(for: component)
        default:
            let large = component == .qwen8B || component == .qwen8B4bit
            return ["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"],
                    "hidden_size": large ? 4096 : 2560, "intermediate_size": large ? 12288 : 9728,
                    "num_hidden_layers": 36, "num_attention_heads": 32, "num_key_value_heads": 8,
                    "head_dim": 128, "vocab_size": 151936, "max_position_embeddings": 40960,
                    "tie_word_embeddings": !large,
                    "quantization": ["bits": component == .qwen4B || component == .qwen8B ? 8 : 4, "group_size": 64]]
        }
    }

    static func weightName(for component: ImportableComponent) -> String {
        switch component {
        case .vae, .transformer4B: return "diffusion_pytorch_model.safetensors"
        case .transformer4BBF16: return "flux-2-klein-4b.safetensors"
        case .transformer4BBase: return "flux-2-klein-base-4b.safetensors"
        case .transformer9B: return "flux-2-klein-9b.safetensors"
        case .transformer9BBase: return "flux-2-klein-base-9b.safetensors"
        default: return "model.safetensors"
        }
    }
    static func write(at directory: URL, component: ImportableComponent) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let standalone = weightName(for: component).hasPrefix("flux-")
        try JSONSerialization.data(withJSONObject: config(for: component), options: .sortedKeys)
            .write(to: directory.appendingPathComponent(standalone ? "model_index.json" : "config.json"))
        if weightName(for: component) == "model.safetensors" {
            for name in ["tokenizer.json", "tokenizer_config.json"] {
                try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
            }
        }
        try weights(at: directory.appendingPathComponent(weightName(for: component)), component: component)
    }
    static func weights(at url: URL, component: ImportableComponent) throws {
        try writeTensors(tensors(for: component), at: url)
    }
    static func writeTensors(_ tensors: [String: Entry], at url: URL) throws {
        let widths = ["BF16": 2, "F16": 2, "F32": 4, "U32": 4, "I8": 1, "I64": 8]
        var offset: UInt64 = 0
        var header: [String: Any] = [:]
        for key in tensors.keys.sorted() {
            let t = tensors[key]!
            let length = t.shape.reduce(UInt64(widths[t.dtype]!), { $0 * UInt64($1) })
            header[key] = ["shape": t.shape, "dtype": t.dtype, "data_offsets": [offset,offset + length]]
            offset += length
        }
        var bytes = try JSONSerialization.data(withJSONObject: header, options: .sortedKeys)
        while bytes.count % 8 != 0 { bytes.append(0x20) }
        var count = UInt64(bytes.count).littleEndian
        var prefix = withUnsafeBytes(of: &count) { Data($0) }; prefix.append(bytes)
        try prefix.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(prefix.count) + offset)
    }
    static func tensors(for component: ImportableComponent) -> [String: Entry] {
        switch component {
        case .sam21Tiny: preconditionFailure("Core ML models use package fixtures, not synthetic safetensors")
        case .qwenVLM35, .qwenVLM358bit, .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM359B4bit, .qwenVLM3827B4bit:
            return visionTensors(for: component)
        case .qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit:
            let large = component == .qwen8B || component == .qwen8B4bit
            let h = large ? 4096 : 2560, f = large ? 12288 : 9728
            let bits = component == .qwen4B || component == .qwen8B ? 8 : 4
            var matrices: [String: [Int]] = ["model.embed_tokens": [151936,h]]
            var entries: [String: Entry] = ["model.norm.weight": Entry(shape: [h])]
            if large { matrices["lm_head"] = [151936,h] }
            let linears = ["self_attn.q_proj": [4096,h], "self_attn.k_proj": [1024,h], "self_attn.v_proj": [1024,h],
                           "self_attn.o_proj": [h,4096], "mlp.gate_proj": [f,h], "mlp.up_proj": [f,h], "mlp.down_proj": [h,f]]
            let norms = ["input_layernorm": h, "post_attention_layernorm": h, "self_attn.q_norm": 128, "self_attn.k_norm": 128]
            for i in 0..<36 {
                for (name, shape) in linears { matrices["model.layers.\(i)." + name] = shape }
                for (name, dim) in norms { entries["model.layers.\(i)." + name + ".weight"] = Entry(shape: [dim]) }
            }
            for (name, shape) in matrices {
                entries[name + ".weight"] = Entry(shape: [shape[0], shape[1] * bits / 32], dtype: "U32")
                for suffix in ["scales", "biases"] { entries[name + "." + suffix] = Entry(shape: [shape[0], shape[1]/64]) }
            }
            return entries
        case .transformer4B:
            var shapes: [String: [Int]] = ["x_embedder": [3072,128], "context_embedder": [3072,7680],
                "time_guidance_embed.timestep_embedder.linear_1": [3072,256], "time_guidance_embed.timestep_embedder.linear_2": [3072,3072],
                "double_stream_modulation_img.linear": [18432,3072], "double_stream_modulation_txt.linear": [18432,3072],
                "single_stream_modulation.linear": [9216,3072], "norm_out.linear": [6144,3072], "proj_out": [128,3072]]
            for i in 0..<5 {
                let p = "transformer_blocks.\(i)."
                for name in ["to_q", "to_k", "to_v", "add_q_proj", "add_k_proj", "add_v_proj", "to_out.0", "to_add_out"] { shapes[p + "attn." + name] = [3072,3072] }
                for name in ["norm_q", "norm_k", "norm_added_q", "norm_added_k"] { shapes[p + "attn." + name] = [128] }
                for name in ["ff", "ff_context"] { shapes[p + name + ".linear_in"] = [18432,3072]; shapes[p + name + ".linear_out"] = [3072,9216] }
            }
            for i in 0..<20 {
                let p = "single_transformer_blocks.\(i).attn."
                shapes[p + "to_qkv_mlp_proj"] = [27648,3072]; shapes[p + "to_out"] = [3072,12288]
                shapes[p + "norm_q"] = [128]; shapes[p + "norm_k"] = [128]
            }
            var result: [String: Entry] = [:]
            for (key, shape) in shapes {
                if shape.count == 2 {
                    result[key + ".weight._data"] = Entry(shape: shape, dtype: "I8")
                    result[key + ".weight._scale"] = Entry(shape: [shape[0],1])
                } else { result[key + ".weight"] = Entry(shape: shape) }
            }
            return result
        case .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase:
            let large = component == .transformer9B || component == .transformer9BBase
            let h = large ? 4096 : 3072
            var shapes: [String: [Int]] = ["img_in.weight": [h,128], "txt_in.weight": [h,large ? 12288 : 7680],
                "time_in.in_layer.weight": [h,256], "time_in.out_layer.weight": [h,h],
                "double_stream_modulation_img.lin.weight": [h*6,h], "double_stream_modulation_txt.lin.weight": [h*6,h],
                "single_stream_modulation.lin.weight": [h*3,h], "final_layer.adaLN_modulation.1.weight": [h*2,h], "final_layer.linear.weight": [128,h]]
            for i in 0..<(large ? 8 : 5) {
                for stream in ["img", "txt"] {
                    let p = "double_blocks.\(i).\(stream)"
                    for (name, shape) in ["_attn.qkv.weight": [h*3,h], "_attn.proj.weight": [h,h], "_mlp.0.weight": [h*6,h], "_mlp.2.weight": [h,h*3],
                                          "_attn.norm.query_norm.scale": [128], "_attn.norm.key_norm.scale": [128]] { shapes[p + name] = shape }
                }
            }
            for i in 0..<(large ? 24 : 20) {
                for (name, shape) in ["linear1.weight": [h*9,h], "linear2.weight": [h,h*4], "norm.query_norm.scale": [128], "norm.key_norm.scale": [128]] { shapes["single_blocks.\(i)." + name] = shape }
            }
            return shapes.mapValues { Entry(shape: $0) }
        case .vae:
            var pairs: [String: [Int]] = ["encoder.conv_in": [128,3,3,3], "encoder.conv_out": [64,512,3,3], "encoder.conv_norm_out": [512],
                "decoder.conv_in": [512,32,3,3], "decoder.conv_out": [3,128,3,3], "decoder.conv_norm_out": [128], "quant_conv": [64,64,1,1], "post_quant_conv": [32,32,1,1]]
            var resnets: [String: [Int]] = [:]
            for (side, channels, repeats, block, sampler) in [("encoder", [128,256,512,512], 2, "down_blocks", "downsamplers"), ("decoder", [512,512,256,128], 3, "up_blocks", "upsamplers")] {
                var input = channels[0]
                for i in 0..<4 {
                    for j in 0..<repeats { resnets["\(side).\(block).\(i).resnets.\(j)"] = [input,channels[i]]; input = channels[i] }
                    if i < 3 { pairs["\(side).\(block).\(i).\(sampler).0.conv"] = [input,input,3,3] }
                }
                for i in 0..<2 { resnets["\(side).mid_block.resnets.\(i)"] = [512,512] }
                pairs["\(side).mid_block.attentions.0.group_norm"] = [512]
                for name in ["to_q", "to_k", "to_v", "to_out.0"] { pairs["\(side).mid_block.attentions.0.\(name)"] = [512,512] }
            }
            for (key, io) in resnets {
                pairs[key + ".norm1"] = [io[0]]; pairs[key + ".norm2"] = [io[1]]
                pairs[key + ".conv1"] = [io[1],io[0],3,3]; pairs[key + ".conv2"] = [io[1],io[1],3,3]
                if io[0] != io[1] { pairs[key + ".conv_shortcut"] = [io[1],io[0],1,1] }
            }
            var result: [String: Entry] = ["bn.running_mean": Entry(shape: [128]), "bn.running_var": Entry(shape: [128]), "bn.num_batches_tracked": Entry(shape: [], dtype: "I64")]
            for (key, shape) in pairs { result[key + ".weight"] = Entry(shape: shape); result[key + ".bias"] = Entry(shape: [shape[0]]) }
            return result
        }
    }

    // Independent fixture dimensions, checked against the public checkpoint headers.
    private static func visionDimensions(_ component: ImportableComponent) -> (h: Int, f: Int, layers: Int, q: Int, kv: Int, values: Int, v: Int, vf: Int, vlayers: Int, vheads: Int) {
        switch component {
        case .qwenVLM3508B4bit: return (1024,3584,24,8,2,16,768,3072,12,12)
        case .qwenVLM352B4bit: return (2048,6144,24,8,2,16,1024,4096,24,16)
        case .qwenVLM359B4bit: return (4096,12288,32,16,4,32,1152,4304,27,16)
        case .qwenVLM3827B4bit: return (5120,17408,64,24,4,48,1152,4304,27,16)
        default: return (2560,9216,32,16,4,32,1024,4096,24,16)
        }
    }

    private static func visionConfig(for component: ImportableComponent) -> [String: Any] {
        let d = visionDimensions(component), tied = component != .qwenVLM359B4bit && component != .qwenVLM3827B4bit
        let text: [String: Any] = [
            "model_type": "qwen3_5_text", "hidden_size": d.h, "intermediate_size": d.f,
            "num_hidden_layers": d.layers, "num_attention_heads": d.q, "num_key_value_heads": d.kv,
            "head_dim": 256, "vocab_size": 248320, "max_position_embeddings": 262144,
            "full_attention_interval": 4, "linear_conv_kernel_dim": 4, "linear_key_head_dim": 128,
            "linear_num_key_heads": 16, "linear_num_value_heads": d.values, "linear_value_head_dim": 128,
            "rms_norm_eps": 1e-6, "eos_token_id": 248044, "attention_bias": false, "attention_dropout": 0,
            "attn_output_gate": true, "hidden_act": "silu", "tie_word_embeddings": tied,
            "layer_types": (0..<d.layers).map { $0 % 4 == 3 ? "full_attention" : "linear_attention" },
            "rope_parameters": ["rope_type": "default", "rope_theta": 10000000,
                "mrope_interleaved": true, "mrope_section": [11,11,10], "partial_rotary_factor": 0.25]]
        let vision: [String: Any] = ["model_type": "qwen3_5", "hidden_size": d.v, "intermediate_size": d.vf,
            "depth": d.vlayers, "num_heads": d.vheads, "out_hidden_size": d.h, "patch_size": 16,
            "spatial_merge_size": 2, "temporal_patch_size": 2, "in_channels": 3, "num_position_embeddings": 2304,
            "hidden_act": "gelu_pytorch_tanh", "deepstack_visual_indexes": [Int]()]
        return ["model_type": "qwen3_5", "architectures": ["Qwen3_5ForConditionalGeneration"],
            "text_config": text, "vision_config": vision, "tie_word_embeddings": tied,
            "image_token_id": 248056, "video_token_id": 248057, "vision_start_token_id": 248053, "vision_end_token_id": 248054,
            "quantization": ["group_size": 64, "bits": component == .qwenVLM358bit ? 8 : 4, "mode": "affine"]]
    }

    private static func visionTensors(for component: ImportableComponent) -> [String: Entry] {
        let d = visionDimensions(component), bits = component == .qwenVLM358bit ? 8 : 4
        var quantized: [String: [Int]] = ["language_model.model.embed_tokens": [248320,d.h]]
        var tensors: [String: Entry] = ["language_model.model.norm.weight": Entry(shape: [d.h])]
        if component == .qwenVLM359B4bit || component == .qwenVLM3827B4bit { quantized["language_model.lm_head"] = [248320,d.h] }
        for i in 0..<d.layers {
            let p = "language_model.model.layers.\(i)."
            tensors[p + "input_layernorm.weight"] = Entry(shape: [d.h])
            tensors[p + "post_attention_layernorm.weight"] = Entry(shape: [d.h])
            for (name, shape) in ["mlp.gate_proj": [d.f,d.h], "mlp.up_proj": [d.f,d.h], "mlp.down_proj": [d.h,d.f]] {
                quantized[p + name] = shape
            }
            if i % 4 == 3 {
                for (name, shape) in ["q_proj": [d.q*512,d.h], "k_proj": [d.kv*256,d.h], "v_proj": [d.kv*256,d.h], "o_proj": [d.h,d.q*256]] {
                    quantized[p + "self_attn." + name] = shape
                }
                for name in ["q_norm", "k_norm"] { tensors[p + "self_attn." + name + ".weight"] = Entry(shape: [256]) }
            } else {
                let conv = 4096 + d.values*128
                for (name, shape) in ["in_proj_qkv": [conv,d.h], "in_proj_z": [d.values*128,d.h],
                    "in_proj_a": [d.values,d.h], "in_proj_b": [d.values,d.h], "out_proj": [d.h,d.values*128]] {
                    quantized[p + "linear_attn." + name] = shape
                }
                tensors[p + "linear_attn.conv1d.weight"] = Entry(shape: [conv,4,1])
                tensors[p + "linear_attn.norm.weight"] = Entry(shape: [128])
                tensors[p + "linear_attn.A_log"] = Entry(shape: [d.values], dtype: "F32")
                tensors[p + "linear_attn.dt_bias"] = Entry(shape: [d.values])
            }
        }
        for (name, shape) in quantized {
            tensors[name + ".weight"] = Entry(shape: [shape[0],shape[1]*bits/32], dtype: "U32")
            for suffix in ["scales", "biases"] { tensors[name + "." + suffix] = Entry(shape: [shape[0],shape[1]/64]) }
        }
        var pairs: [String: [Int]] = ["patch_embed.proj": [d.v,2,16,16,3], "merger.norm": [d.v],
            "merger.linear_fc1": [d.v*4,d.v*4], "merger.linear_fc2": [d.h,d.v*4]]
        tensors["vision_tower.pos_embed.weight"] = Entry(shape: [2304,d.v])
        for i in 0..<d.vlayers {
            for (name, shape) in ["norm1": [d.v], "norm2": [d.v], "attn.qkv": [d.v*3,d.v], "attn.proj": [d.v,d.v],
                "mlp.linear_fc1": [d.vf,d.v], "mlp.linear_fc2": [d.v,d.vf]] { pairs["blocks.\(i)." + name] = shape }
        }
        for (name, shape) in pairs {
            tensors["vision_tower." + name + ".weight"] = Entry(shape: shape)
            tensors["vision_tower." + name + ".bias"] = Entry(shape: [shape[0]])
        }
        return tensors
    }
}
