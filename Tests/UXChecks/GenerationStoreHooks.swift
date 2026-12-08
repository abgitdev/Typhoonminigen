extension GenerationStore {
    func fixtureAdoptPNG(_ file: URL) throws -> Generation {
        guard let parameters = PNGMetadata.parameters(fromPNGAt: file) else { throw CocoaError(.fileReadCorruptFile) }
        return try adoptedGeneration(from: PNGMetadata.recipe(from: parameters), file: file)
    }
    func fixtureClearedReferences(_ record: Generation, names: Set<String>) -> Generation {
        clearingReferences([record], to: names, ids: [])[0]
    }
    func fixtureClearedRawReferences(_ record: Generation, names: Set<String>) throws -> Generation {
        var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        row["unknownSyntheticExtension"] = true
        clearReferences(in: &row, to: names, ids: [])
        guard row["unknownSyntheticExtension"] as? Bool == true else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(Generation.self, from: JSONSerialization.data(withJSONObject: row))
    }
}
