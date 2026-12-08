import Foundation

enum BuildIdentity {
    private struct Document: Decodable { let schema: Int; let app: String; let engine: String }
    private static let document: Document? = {
        guard let url = Bundle.module.url(forResource: "BuildIdentity", withExtension: "json"),
              let data = try? Data(contentsOf: url), let value = try? JSONDecoder().decode(Document.self, from: data),
              value.schema == 1 else { return nil }
        return value
    }()
    static var app: String? { document?.app }
    static var engine: String? { document?.engine }
}
