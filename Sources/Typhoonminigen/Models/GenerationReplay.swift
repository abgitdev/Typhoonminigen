import Foundation

/// Versioned effective inputs. Reference pixels remain separate assets; exports
/// retain their identities/count so missing inputs are never silently called complete.
struct GenerationReplay: Codable, Hashable, Sendable {
    var version = 1
    var rawPrompt: String
    var effectivePrompt: String
    var enhanceRequested: Bool
    var modelSelection: ModelBundleSelection?
    var loras: [LoRAUse]
    var referenceCount: Int
    var referencePixelHashes: [String]
    /// Local edits require their source pixels and selection; a text Remix cannot replay them.
    var localEdit: LocalImageEditReceipt? = nil
    var regionComposition: RegionComposition? = nil

    /// A saved edit stays an independent image. Only its obsolete gallery link is
    /// removed; pixel hashes and the edit's own effective inputs remain useful.
    @discardableResult mutating func forgetParentGenerations(_ ids: Set<UUID>) -> Bool {
        guard let parent = localEdit?.parentGenerationID, ids.contains(parent) else { return false }
        localEdit?.parentGenerationID = nil
        return true
    }

    /// Raw copies can contain extension fields or partially invalid old records.
    /// Do not round-trip them through Codable and lose their unrelated metadata.
    static func removingParentGenerations(_ ids: Set<UUID>, from replay: [String: Any]) -> [String: Any]? {
        guard var edit = replay["localEdit"] as? [String: Any],
              let text = edit["parentGenerationID"] as? String,
              let parent = UUID(uuidString: text), ids.contains(parent) else { return nil }
        edit.removeValue(forKey: "parentGenerationID")
        var result = replay
        result["localEdit"] = edit
        return result
    }

    /// The PNG recipe is base64 JSON. A plain byte search cannot find its parent
    /// UUID. Change only matching recipe fields on the A1111 parameter line.
    static func removingParentGenerations(_ ids: Set<UUID>, fromParameters parameters: String) throws -> String? {
        guard !ids.isEmpty else { return nil }
        let lines = parameters.components(separatedBy: "\n")
        guard let line = lines.lastIndex(where: { $0.hasPrefix("Steps:") }) else { return nil }
        let expression = try NSRegularExpression(pattern: "(?:^|,\\s*)Typhoon recipe:\\s*([A-Za-z0-9+/=]+)", options: .caseInsensitive)
        let tail = lines[line] as NSString
        let matches = expression.matches(in: lines[line], range: NSRange(location: 0, length: tail.length))
        let updated = NSMutableString(string: lines[line])
        var changed = false
        for match in matches.reversed() {
            let range = match.range(at: 1)
            guard let bytes = Data(base64Encoded: tail.substring(with: range)) else { continue }
            guard let raw = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
                // An unrelated malformed recipe must not block deletion. If it
                // still names a requested parent, leave the journal for recovery.
                let text = String(decoding: bytes, as: UTF8.self)
                if ids.contains(where: { text.localizedCaseInsensitiveContains($0.uuidString) }) {
                    throw CocoaError(.fileReadCorruptFile)
                }
                continue
            }
            guard let cleaned = removingParentGenerations(ids, from: raw) else { continue }
            let encoded = try JSONSerialization.data(withJSONObject: cleaned, options: .sortedKeys)
            updated.replaceCharacters(in: range, with: encoded.base64EncodedString())
            changed = true
        }
        guard changed else { return nil }
        var result = lines
        result[line] = updated as String
        return result.joined(separator: "\n")
    }

    var portableJSON: String? {
        if regionComposition != nil, (try? validatePortableRecipe()) == nil { return nil }
        var copy = self
        copy.loras = loras.map { LoRAUse(path: "", name: $0.name, scale: $0.scale, sha256: $0.sha256) }
        return (try? JSONEncoder().encode(copy)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Missing recipes stay compatible with ordinary PNGs. Present malformed
    /// recipes never silently discard a Region composition.
    static func decodeRecipe(_ text: String?, recipePresent: Bool = false) throws -> Self? {
        guard let text else {
            if recipePresent { throw RegionValidationError.invalidRecipe }
            return nil
        }
        guard text.utf8.count <= 500_000 else { throw RegionValidationError.invalidRecipe }
        let value = try JSONDecoder().decode(Self.self, from: Data(text.utf8))
        try value.validatePortableRecipe()
        return value
    }
    func validatePortableRecipe() throws {
        guard version == 1, (0...4).contains(referenceCount), referencePixelHashes.count == referenceCount,
              loras.allSatisfy({ $0.scale.isFinite }) else { throw RegionValidationError.invalidRecipe }
        guard let composition = regionComposition else { return }
        let effective = try composition.effectiveGlobalPrompt(globalPrompt: rawPrompt)
        guard Data(effectivePrompt.utf8) == Data(effective.utf8), !enhanceRequested,
              modelSelection != nil, loras.isEmpty, referenceCount == 0, referencePixelHashes.isEmpty,
              localEdit == nil else { throw RegionValidationError.invalidRecipe }
    }

}

extension GenerationReplay {
    private enum CodingKeys: String, CodingKey {
        case version, rawPrompt, effectivePrompt, enhanceRequested, modelSelection, loras,
             referenceCount, referencePixelHashes, localEdit, regionComposition
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        rawPrompt = try values.decode(String.self, forKey: .rawPrompt)
        effectivePrompt = try values.decode(String.self, forKey: .effectivePrompt)
        enhanceRequested = try values.decode(Bool.self, forKey: .enhanceRequested)
        modelSelection = try values.decodeIfPresent(ModelBundleSelection.self, forKey: .modelSelection)
        loras = try values.decode([LoRAUse].self, forKey: .loras)
        referenceCount = try values.decode(Int.self, forKey: .referenceCount)
        referencePixelHashes = try values.decode([String].self, forKey: .referencePixelHashes)
        localEdit = try values.decodeIfPresent(LocalImageEditReceipt.self, forKey: .localEdit)
        regionComposition = values.contains(.regionComposition)
            ? try values.decode(RegionComposition.self, forKey: .regionComposition) : nil
        // Keep the legacy stored-record tolerance; strict new invariants apply to Region.
        if regionComposition != nil { try validatePortableRecipe() }
    }
}

struct LocalImageEditReceipt: Codable, Hashable, Sendable {
    var version = 1
    var method: String
    var isDeterministicRecolor: Bool {
        method == "recolor" || method == "texture-recolor-lab-v1" || method == "texture-recolor-lab-v2" || method == "hair-recolor-lab-v3" || method == "hair-recolor-lab-v4"
    }
    var sourcePixelSHA256: String
    var maskSHA256: String
    var parentGenerationID: UUID?
    var pointX: Double?
    var pointY: Double?
    var colorRGB: [Double]?
    var crop: [Int]? = nil // x, y, width, height in source pixels, origin top left
    var renderWidth: Int? = nil
    var renderHeight: Int? = nil
    var edgeSoftness: Double? = nil
    var editMode: String? = nil
    var generationMaskSHA256: String? = nil
    var colourMatching: Bool? = nil
    var sourceColourRGB: [Double]? = nil // legacy CPU recolour, source image RGB profile
    // Optional to retain decoding of edits saved before generative Modify.
    var editStrength: Double? = nil
    var editSeed: UInt64? = nil
    var editModelTier: String? = nil
    var sourceModelTier: String? = nil
    var referenceConditioning: String? = nil
    /// Bounds of the final editable mask, not the clicked point or context crop.
    /// Optional for edits created before bounds were recorded.
    var selectionBounds: [Int]? = nil
    /// Present only when the user explicitly saves a rejected preview.
    var savedUnverified: Bool? = nil
    var verificationIssue: String? = nil
}
