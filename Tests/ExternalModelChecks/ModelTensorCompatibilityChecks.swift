import Foundation

/// Checks the production importer against complete synthetic headers and independently
/// corrupted layouts. No model module, tensor payload, or real user source is loaded.
enum ModelTensorCompatibilityChecks {
    static func run(root: URL) throws {
        let fm = FileManager.default
        let area = root.appendingPathComponent("tensor-compatibility")
        try fm.createDirectory(at: area, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: area) }
        let components: [ImportableComponent] = [.qwen4B, .qwen4B4bit, .qwen8B, .qwen8B4bit,
            .transformer4B, .transformer4BBF16, .transformer4BBase, .transformer9B, .transformer9BBase, .vae,
            .qwenVLM3508B4bit, .qwenVLM352B4bit, .qwenVLM35, .qwenVLM358bit, .qwenVLM359B4bit, .qwenVLM3827B4bit]
        for component in components {
            let folder = area.appendingPathComponent(component.rawValue)
            try ModelTensorFixtures.write(at: folder, component: component)
            let report = try ExternalModelValidation.inspect(at: folder, component: component).compatibility
            try ExternalModelChecks.require(report.isFullyChecked, "tensor schema not checked")
            let expectedCount: Int
            switch component {
            case .qwen4B, .qwen4B4bit: expectedCount = 904
            case .qwen8B, .qwen8B4bit: expectedCount = 907
            case .transformer4BBF16, .transformer4BBase: expectedCount = 149
            case .transformer9B, .transformer9BBase: expectedCount = 201
            case .vae: expectedCount = 251
            case .qwenVLM3508B4bit: expectedCount = 847
            case .qwenVLM352B4bit: expectedCount = 991
            case .qwenVLM35, .qwenVLM358bit: expectedCount = 1221
            case .qwenVLM359B4bit: expectedCount = 1260
            case .qwenVLM3827B4bit: expectedCount = 2180
            default: expectedCount = 278 // Quanto without optional activation scales
            }
            try ExternalModelChecks.require(report.tensorCount == expectedCount, "unexpected complete-schema tensor count for \(component)")
            let weightURL = folder.appendingPathComponent(ModelTensorFixtures.weightName(for: component))
            let original = ModelTensorFixtures.tensors(for: component)
            let key = original.keys.filter { $0 != "bn.num_batches_tracked" }.sorted().first!
            var changed = original
            changed.removeValue(forKey: key)
            try reject(changed, at: weightURL, component: component, "missing tensor")
            changed = original
            changed["unrelated.weight"] = .init(shape: [4])
            try reject(changed, at: weightURL, component: component, "unexpected tensor")
            changed = original
            changed[key]!.shape = [3]
            try reject(changed, at: weightURL, component: component, "wrong shape")
            changed = original
            changed[key]!.dtype = original[key]!.dtype == "I8" ? "U32" : "I8"
            try reject(changed, at: weightURL, component: component, "wrong dtype")
            try ModelTensorFixtures.writeTensors(original, at: weightURL)
            try ExternalModelChecks.require(ModelImportService.scanSources(folder: folder, externalStore: .shared).found.count == 1, "valid source not importable")
        }
        print("PASS: \(components.count) full tensor schemas; missing/extra keys, shape and dtype mutations rejected by actual importer")

        try ExternalModelChecks.require(VisionModelCatalog.all.count == 6, "vision catalog choice count")
        try ExternalModelChecks.require(VisionModelCatalog.option(preferenceID: "qwen35-4b-4bit")?.component == .qwenVLM35,
                                        "legacy 4-bit preference changed")
        try ExternalModelChecks.require(VisionModelCatalog.option(preferenceID: "qwen35-4b-8bit")?.component == .qwenVLM358bit,
                                        "legacy 8-bit preference changed")
        try ExternalModelChecks.require(VisionModelCatalog.option(preferenceID: "unrecognized") == nil, "unknown VLM preference accepted")
        for option in VisionModelCatalog.all {
            try ExternalModelChecks.require(VisionModelCatalog.option(for: option.component) == option,
                                            "vision component lookup")
            try ExternalModelChecks.require(option.downloadBytes > 0,
                                            "vision catalog metadata incomplete")
            let source = area.appendingPathComponent(option.component.rawValue)
            try ExternalModelChecks.require(ModelImportService.identify(source) == option.component, "vision model assigned wrong slot")
            try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: source, component: .qwen4B4bit) },
                                         "VLM accepted as FLUX text encoder")
        }
        let visionSource = area.appendingPathComponent(ImportableComponent.qwenVLM35.rawValue)
        let visionConfig = ModelTensorFixtures.config(for: .qwenVLM35)
        let badVisionConfigs: [(String?, String, Any)] = [
            (nil, "model_type", "qwen3_5_moe"), (nil, "architectures", ["Qwen3_5ForCausalLM"]),
            (nil, "quantization", ["bits": 4, "group_size": 128]),
            (nil, "quantization", ["bits": 4, "group_size": 64, "mode": "mxfp4"]),
            (nil, "quantization_config", ["bits": 8, "group_size": 64]),
            (nil, "vision_config", [String: Any]()), (nil, "image_token_id", 151655),
            ("text_config", "hidden_size", 4096), ("text_config", "num_hidden_layers", 40),
            ("text_config", "attention_bias", "false"), ("text_config", "attn_output_gate", false),
            ("text_config", "linear_num_value_heads", true), ("text_config", "linear_num_value_heads", 16),
            ("text_config", "layer_types", Array(repeating: "full_attention", count: 32)),
            ("text_config", "rope_parameters", ["rope_type": "default", "rope_theta": 10000000,
                "partial_rotary_factor": 0.25, "mrope_interleaved": false, "mrope_section": [11,11,10]]),
            ("vision_config", "out_hidden_size", 4096), ("vision_config", "deepstack_visual_indexes", [4,8]),
            ("vision_config", "deepstack_visual_indexes", "none"), ("vision_config", "temporal_patch_size", 1)
        ]
        for (section, key, value) in badVisionConfigs {
            var changed = visionConfig
            if let section {
                var nested = changed[section] as! [String: Any]; nested[key] = value; changed[section] = nested
            } else { changed[key] = value }
            try JSONSerialization.data(withJSONObject: changed).write(to: visionSource.appendingPathComponent("config.json"))
            try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: visionSource, component: .qwenVLM35) },
                                         "unsupported vision config accepted: \(key)")
            try ExternalModelChecks.require(ModelImportService.scanSources(folder: visionSource, externalStore: .shared).found.isEmpty,
                                            "unsupported vision config offered for import: \(key)")
        }
        try JSONSerialization.data(withJSONObject: visionConfig).write(to: visionSource.appendingPathComponent("config.json"))
        let visionWeights = visionSource.appendingPathComponent("model.safetensors")
        var visionTensors = ModelTensorFixtures.tensors(for: .qwenVLM35)
        visionTensors["vision_tower.patch_embed.proj.weight"]!.shape = [1024,3,2,16,16]
        try reject(visionTensors, at: visionWeights, component: .qwenVLM35, "PyTorch-layout vision convolution")
        visionTensors = ModelTensorFixtures.tensors(for: .qwenVLM35)
        visionTensors["language_model.model.layers.0.linear_attn.in_proj_a.biases"]!.dtype = "F32"
        try reject(visionTensors, at: visionWeights, component: .qwenVLM35, "VLM affine dtype mismatch")
        visionTensors = ModelTensorFixtures.tensors(for: .qwenVLM35).filter { !$0.key.hasPrefix("vision_tower.") }
        try reject(visionTensors, at: visionWeights, component: .qwenVLM35, "text-only VLM checkpoint")
        for component in [ImportableComponent.qwenVLM359B4bit, .qwenVLM3827B4bit] {
            let largeVision = area.appendingPathComponent(component.rawValue)
            let headless = ModelTensorFixtures.tensors(for: component).filter { !$0.key.hasPrefix("language_model.lm_head.") }
            try reject(headless, at: largeVision.appendingPathComponent("model.safetensors"), component: component, "missing untied output head")
        }
        print("PASS: \(VisionModelCatalog.all.count) VLM catalog choices, legacy preferences, exact architecture/quantization/vision checks; text encoder separation")

        let qwen = area.appendingPathComponent("qwen4B4bit")
        let qwenWeights = qwen.appendingPathComponent("model.safetensors")
        let original = ModelTensorFixtures.tensors(for: .qwen4B4bit)
        let config = ModelTensorFixtures.config(for: .qwen4B4bit)
        let invalidConfig: [(String, Any)] = [
            ("quantization", ["bits": 8, "group_size": 64]),
            ("quantization", ["bits": 4, "group_size": 128]),
            ("quantization", ["bits": 4, "group_size": 64, "mode": "mxfp4"]),
            ("quantization", ["bits": 4, "group_size": 64, "model.layers.0": ["bits": 8]]),
            ("quantization_config", ["bits": 8, "group_size": 64]),
            ("rope_scaling", ["rope_type": "yarn", "factor": 2]),
            ("rope_parameters", ["rope_type": "linear", "rope_theta": 1_000_000]),
            ("rope_parameters", ["rope_theta": "1000000"]), ("rope_parameters", "default"),
            ("quantization", ["bits": 4, "group_size": 64, "mode": 4]),
            ("num_hidden_layers", 35), ("num_hidden_layers", "36"), ("head_dim", 80), ("hidden_act", "gelu"),
            ("attention_bias", true), ("attention_bias", "false"),
            ("rms_norm_eps", 1e-5), ("max_position_embeddings", 128),
            ("tie_word_embeddings", false)
        ]
        for (key, value) in invalidConfig {
            var changed = config; changed[key] = value
            try JSONSerialization.data(withJSONObject: changed).write(to: qwen.appendingPathComponent("config.json"))
            try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit) }, "invalid config accepted: \(key)")
        }
        try JSONSerialization.data(withJSONObject: config).write(to: qwen.appendingPathComponent("config.json"))
        var changed = original
        changed["model.layers.17.self_attn.q_proj.biases"]!.dtype = "F32"
        try reject(changed, at: qwenWeights, component: .qwen4B4bit, "affine scale/offset dtypes differ")
        changed = original
        changed["lm_head.weight"] = changed["model.embed_tokens.weight"]
        try reject(changed, at: qwenWeights, component: .qwen4B4bit, "partial optional tied head")
        changed = original
        for suffix in ["weight", "scales", "biases"] { changed["lm_head." + suffix] = changed["model.embed_tokens." + suffix] }
        try ModelTensorFixtures.writeTensors(changed, at: qwenWeights)
        _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit)
        try ModelTensorFixtures.writeTensors(original, at: qwenWeights)
        print("PASS: MLX bit/group/mode contracts, conflicting quantization, Qwen config, tied/untied and partial head checks")

        let shard1 = "model-00001-of-00002.safetensors", shard2 = "model-00002-of-00002.safetensors"
        let keys = original.keys.sorted()
        let first = original.filter { keys.firstIndex(of: $0.key)! < 450 }
        let second = original.filter { first[$0.key] == nil }
        try fm.removeItem(at: qwenWeights)
        try ModelTensorFixtures.writeTensors(first, at: qwen.appendingPathComponent(shard1))
        try ModelTensorFixtures.writeTensors(second, at: qwen.appendingPathComponent(shard2))
        let map = original.mapValues { _ in shard2 }.merging(first.mapValues { _ in shard1 }) { _, new in new }
        func writeIndex(_ value: [String: String]) throws {
            try JSONSerialization.data(withJSONObject: ["weight_map": value]).write(to: qwen.appendingPathComponent("model.safetensors.index.json"))
        }
        try writeIndex(map)
        _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit)
        var wrongMap = map; wrongMap[keys[0]] = shard2
        try writeIndex(wrongMap)
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit) }, "wrong tensor shard accepted")
        try writeIndex(map)
        var duplicated = second; duplicated[keys[0]] = first[keys[0]]
        try ModelTensorFixtures.writeTensors(duplicated, at: qwen.appendingPathComponent(shard2))
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit) }, "duplicate cross-shard key accepted")
        try ModelTensorFixtures.writeTensors(second, at: qwen.appendingPathComponent(shard2))
        try ModelTensorFixtures.writeTensors(["extra": .init(shape: [1])], at: qwen.appendingPathComponent("unindexed.safetensors"))
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit) }, "unindexed file accepted")
        try fm.removeItem(at: qwen.appendingPathComponent("unindexed.safetensors"))
        let duplicateJSON = "{\"weight_map\":{},\"weight_map\":" + String(data: try JSONSerialization.data(withJSONObject: map), encoding: .utf8)! + "}"
        try Data(duplicateJSON.utf8).write(to: qwen.appendingPathComponent("model.safetensors.index.json"))
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: qwen, component: .qwen4B4bit) }, "duplicate index JSON key accepted")
        print("PASS: complete shards, exact weight-map coverage, duplicate JSON/tensor keys and unexpected file refusal")

        let duplicateHeader = area.appendingPathComponent("duplicate-header")
        try ModelTensorFixtures.write(at: duplicateHeader, component: .qwenVLM35)
        let rawTensor = "{\"dtype\":\"BF16\",\"shape\":[4],\"data_offsets\":[0,8]}"
        let duplicateTensorHeader = "{\"weight\":" + rawTensor + ",\"weight\":" + rawTensor + "}"
        let duplicateShapeHeader = "{\"weight\":{\"dtype\":\"BF16\",\"shape\":[4],\"shape\":[4],\"data_offsets\":[0,8]}}"
        let invalidMetadataHeader = "{\"__metadata__\":{\"revision\":7},\"weight\":" + rawTensor + "}"
        for header in [duplicateTensorHeader, duplicateShapeHeader, invalidMetadataHeader] {
            let bytes = Data(header.utf8)
            var length = UInt64(bytes.count).littleEndian
            var data = withUnsafeBytes(of: &length) { Data($0) }
            data.append(bytes); data.append(Data(repeating: 0, count: 8))
            try data.write(to: duplicateHeader.appendingPathComponent("model.safetensors"))
            try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: duplicateHeader, component: .qwenVLM35) }, "ambiguous safetensors JSON accepted")
        }
        print("PASS: duplicate tensor names/attributes and non-string safetensors metadata refused")

        let redirectRoot = area.appendingPathComponent("ambiguous-vae")
        let redirectChild = redirectRoot.appendingPathComponent("vae")
        try ModelTensorFixtures.write(at: redirectRoot, component: .vae)
        try ModelTensorFixtures.write(at: redirectChild, component: .vae)
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: redirectRoot, component: .vae) }, "nested VAE silently redirected validated weights")
        _ = try ExternalModelValidation.manifest(at: redirectChild, component: .vae)
        let acceptedVAEs = ModelImportService.scanSources(folder: redirectRoot, externalStore: .shared).found
        try ExternalModelChecks.require(acceptedVAEs.count == 1 && acceptedVAEs.first?.sourceURL.standardizedFileURL.path == redirectChild.standardizedFileURL.path, "exact VAE child not offered independently")
        try fm.removeItem(at: redirectChild)
        try Data("not a directory".utf8).write(to: redirectChild)
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: redirectRoot, component: .vae) }, "VAE child file did not match loader exists gate")
        print("PASS: ambiguous VAE parent/child-file refused; exact VAE child remains selectable")

        let base = area.appendingPathComponent("transformer4BBase")
        var baseConfig = ModelTensorFixtures.config(for: .transformer4BBase); baseConfig["is_distilled"] = "false"
        try JSONSerialization.data(withJSONObject: baseConfig).write(to: base.appendingPathComponent("model_index.json"))
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: base, component: .transformer4BBase) }, "malformed Base flag defaulted silently")
        let bfl = area.appendingPathComponent("transformer4BBF16")
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: bfl, component: .transformer9B) }, "renamed/wrong-tier BFL tensors accepted")
        let quanto = area.appendingPathComponent("transformer4B")
        var quant = ModelTensorFixtures.tensors(for: .transformer4B)
        quant.removeValue(forKey: "transformer_blocks.4.attn.to_q.weight._scale")
        try reject(quant, at: quanto.appendingPathComponent("diffusion_pytorch_model.safetensors"), component: .transformer4B, "missing quanto scale")
        let vae = area.appendingPathComponent("vae")
        for (key, invalid) in [("patch_size", "2"), ("block_out_channels", "128,256,512,512"), ("layers_per_block", "2"), ("act_fn", "") ] {
            var malformed = ModelTensorFixtures.config(for: .vae); malformed[key] = invalid
            try JSONSerialization.data(withJSONObject: malformed).write(to: vae.appendingPathComponent("config.json"))
            try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: vae, component: .vae) }, "malformed VAE defaulted silently")
        }
        var vaeConfig = ModelTensorFixtures.config(for: .vae); vaeConfig["latent_channels"] = 4
        try JSONSerialization.data(withJSONObject: vaeConfig).write(to: vae.appendingPathComponent("config.json"))
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: vae, component: .vae) }, "FLUX.1/SD VAE accepted")
        print("PASS: wrong-tier BFL, missing Quanto scale and wrong-latent VAE fail before ML allocation")
    }

    private static func rejectIncompatible(_ action: () throws -> Void, _ message: String) throws {
        do { try action() }
        catch is ModelTensorCompatibility.Failure { return }
        catch { try ExternalModelChecks.require(false, "\(message): \(error)"); return }
        try ExternalModelChecks.require(false, message)
    }

    private static func reject(_ tensors: [String: ModelTensorFixtures.Entry], at weights: URL,
                               component: ImportableComponent, _ reason: String) throws {
        try ModelTensorFixtures.writeTensors(tensors, at: weights)
        try rejectIncompatible({ _ = try ExternalModelValidation.manifest(at: weights.deletingLastPathComponent(), component: component) }, reason + " accepted")
        try ExternalModelChecks.require(ModelImportService.scanSources(folder: weights.deletingLastPathComponent(), externalStore: .shared).found.isEmpty, reason + " shown as importable")
    }
}
