import Foundation
import Security

/// Resolves the HuggingFace token for the gated Klein 9B model.
/// Priority: env var → Keychain. Stored in the Keychain, never in plaintext UserDefaults.
enum HFToken {
    // Read only to migrate an old plaintext value; never written.
    static let userDefaultsKey = "hfToken"

    private static let service = "com.personal.typhoonminigen"
    private static let account = "hfToken"
    private static let resolver = HFCredentialResolver(
        environmentToken: AppRuntime.isIsolated ? nil : ProcessInfo.processInfo.environment["HF_TOKEN"],
        read: { load() }, write: { store($0) }, erase: { delete() })
    static var hasEnvironmentOverride: Bool { resolver.effectiveInput(nil) != nil }
    static func effectiveInput(_ draft: String?) -> String? { resolver.effectiveInput(draft) }

    static func current(for tier: ModelTier) -> String? {
        // Downloaders receive explicit credentials without mutating the environment.
        guard tier.isGated else { return nil }
        if let env = resolver.effectiveInput(nil) {
            return env
        }
        // One-time migration from plaintext UserDefaults storage. The plaintext copy is
        // dropped only after the Keychain write is confirmed, so a failed write cannot
        // lose the token. Either way the in-hand value is returned for this session.
        if let saved = resolver.current {
            _ = clearPlaintextCopies()
            return saved
        }
        var legacyValue = AppRuntime.defaults.string(forKey: userDefaultsKey)
        if legacyValue == nil, !AppRuntime.isIsolated,
           !AppRuntime.defaults.bool(forKey: "legacyCredentialHandled"),
           DataMigration.shouldImportLegacy(into: AppPaths.appSupport) {
            // Credentials never pass through the ordinary preferences migration or journal.
            legacyValue = UserDefaults.standard.persistentDomain(forName: service)?[userDefaultsKey] as? String
        }
        if let legacy = legacyValue, !legacy.isEmpty {
            _ = save(legacy)
            return legacy
        }
        return resolver.current
    }

    /// Returns true only if the token is actually persisted to (or removed from) the Keychain,
    /// so callers can report honest success instead of an unconditional "Saved".
    @discardableResult
    static func save(_ token: String) -> Bool {
        guard resolver.save(token) else { return false }
        return clearPlaintextCopies()
    }

    /// A successful Keychain operation must also remove both legacy plaintext copies.
    /// Keep the migration marker unset if persistence fails so cleanup is retried.
    private static func clearPlaintextCopies() -> Bool {
        AppRuntime.defaults.removeObject(forKey: userDefaultsKey)
        AppRuntime.legacyDefaults.removeObject(forKey: userDefaultsKey)
        let currentCleared = AppRuntime.defaults.synchronize()
        let legacyCleared = AppRuntime.legacyDefaults.synchronize()
        guard currentCleared && legacyCleared else { return false }
        AppRuntime.defaults.set(true, forKey: "legacyCredentialHandled")
        return AppRuntime.defaults.synchronize()
    }

    private static func store(_ token: String) -> Bool {
        if AppRuntime.isIsolated { AppRuntime.defaults.set(token, forKey: "testCredential"); return true }
        guard let data = token.data(using: .utf8) else { return false }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData] = data
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        if AppRuntime.isIsolated {
            AppRuntime.defaults.removeObject(forKey: "testCredential")
            return clearPlaintextCopies()
        }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { return false }
        return clearPlaintextCopies()
    }

    /// The badge describes this exact input, independently of environment fallback.
    static func isStored(_ token: String) -> Bool {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && load()?.trimmingCharacters(in: .whitespacesAndNewlines) == value
    }

    private static func load() -> String? {
        if AppRuntime.isIsolated { return AppRuntime.defaults.string(forKey: "testCredential") }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else { return nil }
        return token
    }
}
