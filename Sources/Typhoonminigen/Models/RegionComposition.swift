import Foundation

/// Portable FLUX.2 composition. Boxes use normalized XYXY, origin at the top left.
/// Regional attention operates on the full latent canvas; placement remains approximate.
struct RegionDescriptor: Codable, Hashable, Sendable, Identifiable {
    var id: UUID
    var prompt: String
    var box: [Double]

    init(id: UUID = UUID(), prompt: String, box: [Double]) {
        self.id = id; self.prompt = prompt; self.box = box
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && Data(lhs.prompt.utf8) == Data(rhs.prompt.utf8) && lhs.box == rhs.box
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(id); hasher.combine(Data(prompt.utf8)); hasher.combine(box)
    }
    func patchSelection(index: Int, columns: Int, rows: Int) throws -> RegionPatchSelection {
        guard columns > 0, rows > 0, box.count == 4,
              box.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              box[0] < box[2], box[1] < box[3] else {
            throw RegionValidationError.invalidBox(index: index)
        }
        let selectedRows = (0..<rows).filter {
            let center = (Double($0) + 0.5) / Double(rows)
            return center >= box[1] && center < box[3]
        }
        let selectedColumns = (0..<columns).filter {
            let center = (Double($0) + 0.5) / Double(columns)
            return center >= box[0] && center < box[2]
        }
        guard !selectedRows.isEmpty, !selectedColumns.isEmpty else {
            throw RegionValidationError.noPatch(index: index)
        }
        return RegionPatchSelection(rows: selectedRows, columns: selectedColumns, canvasColumns: columns)
    }
}

struct RegionPatchSelection: Hashable, Sendable {
    let rows: [Int]
    let columns: [Int]
    let canvasColumns: Int
    var globalIndices: [Int] { rows.flatMap { row in columns.map { row * canvasColumns + $0 } } }
}

enum RegionValidationError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedVersion
    case unsupportedAlgorithm
    case unsupportedCanvas
    case regionCount
    case duplicateIdentity
    case emptyGlobalPrompt
    case emptyPrompt(index: Int)
    case invalidBox(index: Int)
    case noPatch(index: Int)
    case fullyOccluded(index: Int)
    case oversizedPrompt
    case invalidRecipe

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion, .unsupportedAlgorithm: L10n.tr("This Region recipe uses an unsupported version.")
        case .unsupportedCanvas: L10n.tr("Region needs a canvas from 512 to 1536 pixels per side, in multiples of 32, and at most 1048576 pixels.")
        case .regionCount: L10n.tr("Add one to four object regions.")
        case .duplicateIdentity: L10n.tr("Each region must have a unique identifier.")
        case .emptyGlobalPrompt: L10n.tr("Enter a main prompt for the Region composition.")
        case .emptyPrompt: L10n.tr("Enter a prompt for every region.")
        case .invalidBox: L10n.tr("Region coordinates must form a rectangle inside the canvas.")
        case .noPatch: L10n.tr("A region is too small to contain a canvas patch.")
        case .fullyOccluded: L10n.tr("A region is completely covered by later regions.")
        case .oversizedPrompt: L10n.tr("The Region prompt is too long.")
        case .invalidRecipe: L10n.tr("The saved Region composition does not match its generation settings.")
        }
    }
}

/// Approximately one-megapixel formats aligned to the local renderer's 32-pixel grid.
struct RegionCanvasPreset: Identifiable, Sendable {
    let id: String
    let ratioWidth: Int
    let ratioHeight: Int
    let width: Int
    let height: Int
    var label: String { "\(ratioWidth):\(ratioHeight) · \(width) × \(height)" }
    static let all: [Self] = [
        .init(id: "square", ratioWidth: 1, ratioHeight: 1, width: 1024, height: 1024),
        .init(id: "landscape4x3", ratioWidth: 4, ratioHeight: 3, width: 1152, height: 864),
        .init(id: "landscape3x2", ratioWidth: 3, ratioHeight: 2, width: 1248, height: 832),
        .init(id: "wide16x9", ratioWidth: 16, ratioHeight: 9, width: 1312, height: 736),
        .init(id: "portrait3x4", ratioWidth: 3, ratioHeight: 4, width: 864, height: 1152),
        .init(id: "portrait2x3", ratioWidth: 2, ratioHeight: 3, width: 832, height: 1248),
        .init(id: "vertical9x16", ratioWidth: 9, ratioHeight: 16, width: 736, height: 1312),
    ]
    static func supports(width: Int, height: Int) -> Bool {
        (512...1536).contains(width) && (512...1536).contains(height)
            && width % 32 == 0 && height % 32 == 0 && width * height <= 1024 * 1024
    }
    /// A new composition starts at the native Region area instead of inheriting a
    /// low-resolution ordinary draft. Restored recipes keep their exact canvas.
    static func fullResolutionPreset(width: Int, height: Int) -> Self {
        let aspect = Double(max(1, width)) / Double(max(1, height))
        return all.min {
            abs(log(Double($0.width) / Double($0.height) / aspect))
                < abs(log(Double($1.width) / Double($1.height) / aspect))
        } ?? all[0]
    }
}

struct RegionComposition: Codable, Hashable, Sendable {
    static let currentVersion = 1
    static let legacyAlgorithm = "global-canvas-regional-attention-v1"
    static let currentAlgorithm = "global-canvas-regional-attention-scene-once-v2"
    private static let supportedAlgorithms: Set<String> = [legacyAlgorithm, currentAlgorithm]
    static let supportedWidth = 1024
    static let supportedHeight = 768
    let version: Int
    let algorithm: String
    let canvasWidth: Int
    let canvasHeight: Int
    let backgroundPrompt: String
    let regions: [RegionDescriptor] // Order is semantic: later regions own overlaps.

    init(version: Int = Self.currentVersion, algorithm: String = Self.currentAlgorithm,
         canvasWidth: Int = Self.supportedWidth, canvasHeight: Int = Self.supportedHeight,
         backgroundPrompt: String = "", regions: [RegionDescriptor]) {
        self.version = version; self.algorithm = algorithm
        self.canvasWidth = canvasWidth; self.canvasHeight = canvasHeight
        self.backgroundPrompt = backgroundPrompt; self.regions = regions
    }
    private enum CodingKeys: String, CodingKey { case version, algorithm, canvasWidth, canvasHeight, backgroundPrompt, regions }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        algorithm = try values.decode(String.self, forKey: .algorithm)
        canvasWidth = try values.decode(Int.self, forKey: .canvasWidth)
        canvasHeight = try values.decode(Int.self, forKey: .canvasHeight)
        backgroundPrompt = try values.decode(String.self, forKey: .backgroundPrompt)
        regions = try values.decode([RegionDescriptor].self, forKey: .regions)
        try validate()
    }
    func validate() throws {
        guard version == Self.currentVersion else { throw RegionValidationError.unsupportedVersion }
        guard Self.supportedAlgorithms.contains(algorithm) else { throw RegionValidationError.unsupportedAlgorithm }
        guard RegionCanvasPreset.supports(width: canvasWidth, height: canvasHeight) else {
            throw RegionValidationError.unsupportedCanvas
        }
        guard (1...4).contains(regions.count) else { throw RegionValidationError.regionCount }
        guard Set(regions.map(\.id)).count == regions.count else { throw RegionValidationError.duplicateIdentity }
        guard backgroundPrompt.utf8.count <= 32_000, regions.allSatisfy({ $0.prompt.utf8.count <= 32_000 }) else {
            throw RegionValidationError.oversizedPrompt
        }
        let columns = canvasWidth / 16, rows = canvasHeight / 16
        var owners = [Int](repeating: -1, count: columns * rows) // -1 only for cells outside every region.
        for (index, region) in regions.enumerated() {
            guard !region.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RegionValidationError.emptyPrompt(index: index)
            }
            let selection = try region.patchSelection(index: index, columns: columns, rows: rows)
            for cell in selection.globalIndices { owners[cell] = index }
        }
        var exclusiveCounts = [Int](repeating: 0, count: regions.count)
        for owner in owners where owner >= 0 { exclusiveCounts[owner] += 1 }
        for (index, count) in exclusiveCounts.enumerated() where count == 0 {
            throw RegionValidationError.fullyOccluded(index: index)
        }
    }
    func effectiveGlobalPrompt(globalPrompt: String) throws -> String {
        try validate()
        guard !globalPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RegionValidationError.emptyGlobalPrompt
        }
        guard globalPrompt.utf8.count <= 32_000 else { throw RegionValidationError.oversizedPrompt }
        let base = backgroundPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? globalPrompt : globalPrompt + "\n\n" + backgroundPrompt
        // Preserve the exact compiler for existing saved recipes and queued tasks.
        guard algorithm != Self.legacyAlgorithm else { return base }
        // Fixed English literals keep a saved recipe independent of the UI language.
        // Object text stays byte-exact; no generated paraphrase or prompt enhancement.
        let subjects = regions.map { region in
            let x = (region.box[0] + region.box[2]) / 2
            let y = (region.box[1] + region.box[3]) / 2
            let horizontal = x < 1.0 / 3.0 ? "left" : x < 2.0 / 3.0 ? "center" : "right"
            let vertical = y < 1.0 / 3.0 ? "top" : y < 2.0 / 3.0 ? "middle" : "bottom"
            return "At the \(vertical) \(horizontal): \(region.prompt)."
        }
        let effective = base + "\n\nThe scene contains all of the following subjects in one coherent image:\n"
            + subjects.joined(separator: "\n")
        guard effective.utf8.count <= 64_002 else { throw RegionValidationError.oversizedPrompt }
        return effective
    }
    func effectivePrompts(globalPrompt: String) throws -> [String] {
        let global = try effectiveGlobalPrompt(globalPrompt: globalPrompt)
        return [global] + regions.map { algorithm == Self.legacyAlgorithm ? $0.prompt + "\n\n" + global : $0.prompt }
    }
    var promptComponents: [String] { [backgroundPrompt] + regions.map(\.prompt) }
    /// Rejected older rows still contribute all their private prompt fields.
    static func promptComponents(in value: Any?) -> [String] {
        guard let composition = value as? [String: Any] else { return [] }
        return [composition["backgroundPrompt"] as? String].compactMap { $0 }
            + ((composition["regions"] as? [[String: Any]]) ?? []).compactMap { $0["prompt"] as? String }
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version == rhs.version && lhs.algorithm == rhs.algorithm && lhs.canvasWidth == rhs.canvasWidth
            && lhs.canvasHeight == rhs.canvasHeight && Data(lhs.backgroundPrompt.utf8) == Data(rhs.backgroundPrompt.utf8)
            && lhs.regions == rhs.regions
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(version); hasher.combine(algorithm); hasher.combine(canvasWidth); hasher.combine(canvasHeight)
        hasher.combine(Data(backgroundPrompt.utf8)); hasher.combine(regions)
    }
}
