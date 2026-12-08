import Foundation

/// Injected storage keeps credential tests independent of the user's Keychain.
struct HFCredentialResolver: Sendable {
    let environmentToken: String?
    let read: @Sendable () -> String?
    let write: @Sendable (String) -> Bool
    let erase: @Sendable () -> Bool
    private static func normalized(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
    func effectiveInput(_ draft: String?) -> String? {
        Self.normalized(environmentToken) ?? Self.normalized(draft)
    }
    var current: String? {
        if let environment = Self.normalized(environmentToken) { return environment }
        return Self.normalized(read())
    }
    func save(_ token: String) -> Bool {
        if let value = Self.normalized(token) { return write(value) }
        return erase()
    }
}
