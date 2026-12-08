import Foundation

/// Preserve extension fields the current Codable model does not understand, while allowing
/// known optional fields and deleted records to be removed. Unknown schema versions are a
/// separate startup/read error, not permission to rewrite a future document.
enum PreservedJSON {
    static func encode<T: Codable>(_ value: T, at url: URL) throws -> Data {
        let before = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        return try encode(value, preserving: before)
    }
    static func encode<T: Codable>(_ value: T, preserving before: Data?) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(value)
        guard let before else { return encoded }
        let old = try JSONDecoder().decode(T.self, from: before)
        let raw = try JSONSerialization.jsonObject(with: before, options: .fragmentsAllowed)
        let known = try JSONSerialization.jsonObject(with: encoder.encode(old), options: .fragmentsAllowed)
        let new = try JSONSerialization.jsonObject(with: encoded, options: .fragmentsAllowed)
        return try JSONSerialization.data(withJSONObject: merge(raw: raw, known: known, new: new), options: [.sortedKeys, .fragmentsAllowed])
    }
    private static func identity(_ object: Any) -> String? {
        guard let dict = object as? [String: Any] else { return nil }
        for key in ["id", "fileName", "dirName", "step", "path", "name"] {
            if let value = dict[key] as? String { return key + ":" + value }
            if let value = dict[key] as? NSNumber { return key + ":" + value.stringValue }
        }
        return nil
    }
    private static func merge(raw: Any, known: Any, new: Any) -> Any {
        if let raw = raw as? [String: Any], let known = known as? [String: Any], let new = new as? [String: Any] {
            var result = raw.filter { known[$0.key] == nil }
            for (key, value) in new {
                if let previous = raw[key], let decoded = known[key] { result[key] = merge(raw: previous, known: decoded, new: value) }
                else { result[key] = value }
            }
            return result
        }
        if let raw = raw as? [Any], let known = known as? [Any], let new = new as? [Any] {
            return new.enumerated().map { index, value -> Any in
                if let id = identity(value),
                   let oldIndex = known.firstIndex(where: { identity($0) == id }),
                   let rawIndex = raw.firstIndex(where: { identity($0) == id }) {
                    return merge(raw: raw[rawIndex], known: known[oldIndex], new: value)
                }
                // Unkeyed fixed-position arrays (e.g. coordinates) have no extension fields.
                if identity(value) == nil, raw.count == known.count, known.count == new.count,
                   known.indices.contains(index) { return merge(raw: raw[index], known: known[index], new: value) }
                return value
            }
        }
        return new
    }
}
