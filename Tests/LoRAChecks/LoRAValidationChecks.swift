import Foundation

/// Header-only fixtures. No models, MLX runtime, network, preferences, or user files.
@main struct LoRAValidationChecks {
    static func header(_ pairs: [(String, [Int], [Int])]) -> [String:Any] {
        var result: [String:Any] = [:], offset = 0
        for (path, a, b) in pairs {
            for (suffix, shape) in [("A",a),("B",b)] {
                let end = offset + shape.reduce(4, *)
                result[path + ".lora_" + suffix + ".weight"] = ["dtype":"F32", "shape":shape, "data_offsets":[offset,end]]
                offset = end
            }
        }
        return result
    }
    static func reject(_ name: String, _ fixture: [String:Any]) {
        do { _ = try LoRAValidation.headerPairs(fixture); fatalError("Accepted invalid fixture: " + name) }
        catch { print("PASS rejection: " + name) }
    }
    static func main() throws {
        for (label, d, count, is9B) in [("4B",3072,5,false),("9B",4096,8,true)] {
            let fixtures: [(String,[Int],[Int])] = [
                ("transformer.transformer_blocks.0.attn.to_q",[2,d],[d,2]),
                ("diffusion_model.double_blocks.\(count-1).txt_attn.qkv",[2,d],[3*d,2]),
                ("single_transformer_blocks.0.attn.to_qkv_mlp_proj",[2,d],[9*d,2]),
                ("base_model.model.single_blocks.0.linear2",[2,4*d],[d,2]),
                ("transformer_blocks.0.ff.linear_in",[2,d],[6*d,2]),
                ("transformer_blocks.0.ff_context.linear_out",[2,3*d],[d,2]),
                ("time_in.in_layer",[2,256],[d,2]),
                ("norm_out.linear",[2,d],[2*d,2])]
            for entry in fixtures {
                let pairs = try LoRAValidation.headerPairs(header([entry]))
                precondition(LoRAValidation.matchesKlein(pairs,is9B:is9B))
                precondition(!LoRAValidation.matchesKlein(pairs,is9B:!is9B))
            }
            let outOfBounds = try LoRAValidation.headerPairs(header([("transformer_blocks.\(count).attn.to_q",[2,d],[d,2])]))
            precondition(!LoRAValidation.matchesKlein(outOfBounds,is9B:is9B))
            print("PASS exact \(label) subset shapes and block bounds")
        }
        let base = header([("x_embedder",[2,128],[3072,2])])
        for (label, value): (String, Any) in [("nonfloat","I8"),("unknown-dtype","unknown")] {
            var fixture = base, tensor = fixture["x_embedder.lora_A.weight"] as! [String:Any]
            tensor["dtype"] = value; fixture["x_embedder.lora_A.weight"] = tensor; reject(label,fixture)
        }
        for (label, shape): (String, [Any]) in [("zero-rank",[0,128]),("negative",[-1,128]),("boolean",[true,128]),("fractional",[2.5,128]),("huge",[Int.max,128]),("rank-one",[128])] {
            var fixture = base, tensor = fixture["x_embedder.lora_A.weight"] as! [String:Any]
            tensor["shape"] = shape; fixture["x_embedder.lora_A.weight"] = tensor; reject(label,fixture)
        }
        for (label, range) in [("hole",[1,1025]),("wrong-length",[0,1023]),("negative-range",[-1,1023]),("reversed",[1024,0])] {
            var fixture = base, tensor = fixture["x_embedder.lora_A.weight"] as! [String:Any]
            tensor["data_offsets"] = range; fixture["x_embedder.lora_A.weight"] = tensor; reject(label,fixture)
        }
        var orphan=base; orphan.removeValue(forKey:"x_embedder.lora_B.weight"); reject("orphan",orphan)
        reject("rank mismatch",header([("x_embedder",[2,128],[3072,3])]))
        reject("unknown layer",header([("unknown",[2,128],[3072,2])]))
        reject("overflow index",header([("transformer_blocks.999999999999999999999999.attn.to_q",[2,3072],[3072,2])]))
        reject("suffix",["x_embedder.lora_A.default.weight":base["x_embedder.lora_A.weight"]!])
        reject("duplicate aliases",header([("transformer_blocks.0.attn.to_out",[2,3072],[3072,2]),("transformer_blocks.0.attn.to_out.0",[2,3072],[3072,2])]))
        reject("QKV and split duplicate",header([("double_blocks.0.img_attn.qkv",[2,3072],[9216,2]),("transformer_blocks.0.attn.to_q",[2,3072],[3072,2])]))
        for value in ["nan","inf","-1","1e100"] {
            var fixture=base; fixture["__metadata__"]=["lora_alpha":value,"lora_rank":"2"]; reject("alpha " + value,fixture)
        }
        var badMetadata=base; badMetadata["__metadata__"]=["lora_alpha":2,"lora_rank":"2"] as [String:Any]; reject("metadata types",badMetadata)
        var emptyMetadata=base; emptyMetadata["__metadata__"]=NSNull(); _ = try LoRAValidation.headerPairs(emptyMetadata)
        do { _ = try LoRAValidation.headerPairs(base,dataLength:1); fatalError("Accepted truncated payload") } catch {}
        for s: Float in [.nan,.infinity,-.infinity,-1,1.5001] { precondition(!LoRAValidation.validStrength(s)) }
        for s: Float in [0,0.5,1.5] { precondition(LoRAValidation.validStrength(s)) }
        print("PASS all LoRA header and scale checks")
    }
}
