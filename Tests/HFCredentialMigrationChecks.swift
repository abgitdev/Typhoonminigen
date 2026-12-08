import Foundation
import Security

final class FakeDefaults: @unchecked Sendable {
    static let standard = FakeDefaults()
    private var values: [String: Any] = [:]
    var canSynchronize = true
    func synchronize() -> Bool { canSynchronize }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func removeObject(forKey key: String) { values[key] = nil }
    func persistentDomain(forName: String) -> [String: Any]? { values }
    func reset() { values = [:]; canSynchronize = true }
}
enum AppRuntime {
    static let isIsolated = false
    static let defaults = FakeDefaults()
    static let legacyDefaults = FakeDefaults.standard
}
enum AppPaths { static let appSupport = URL(fileURLWithPath: "/synthetic") }
enum DataMigration { static func shouldImportLegacy(into: URL) -> Bool { true } }
enum ModelTier { case klein9B, klein4B; var isGated: Bool { self == .klein9B } }
final class Memory: @unchecked Sendable {
    static let shared = Memory()
    var value: Data?
    var canWrite = true
    var canDelete = true
    func reset() { value = nil; canWrite = true; canDelete = true }
}
func FakeSecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
    guard Memory.shared.canWrite else { return errSecAuthFailed }
    guard Memory.shared.value != nil else { return errSecItemNotFound }
    Memory.shared.value = (attributes as NSDictionary)[kSecValueData] as? Data
    return errSecSuccess
}
func FakeSecItemAdd(_ attributes: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard Memory.shared.canWrite else { return errSecAuthFailed }
    Memory.shared.value = (attributes as NSDictionary)[kSecValueData] as? Data
    return errSecSuccess
}
func FakeSecItemDelete(_ query: CFDictionary) -> OSStatus {
    guard Memory.shared.canDelete else { return errSecAuthFailed }
    guard Memory.shared.value != nil else { return errSecItemNotFound }
    Memory.shared.value = nil
    return errSecSuccess
}
func FakeSecItemCopyMatching(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard let value = Memory.shared.value else { return errSecItemNotFound }
    output?.pointee = value as CFData
    return errSecSuccess
}
@main enum Checks {
    static func reset() { Memory.shared.reset(); FakeDefaults.standard.reset(); AppRuntime.defaults.reset() }
    static func main() {
        reset()
        FakeDefaults.standard.set("synthetic-legacy", forKey: "hfToken")
        precondition(HFToken.current(for: .klein9B) == "synthetic-legacy")
        precondition(Memory.shared.value != nil)
        precondition(HFToken.isStored("synthetic-legacy"))
        precondition(!HFToken.isStored("synthetic-draft") && !HFToken.isStored(""))
        precondition(FakeDefaults.standard.string(forKey: "hfToken") == nil)
        print("PASS successful migration clears both plaintext domains")
        precondition(HFToken.save(""))
        precondition(Memory.shared.value == nil)
        precondition(HFToken.current(for: .klein9B) == nil)
        precondition(FakeDefaults.standard.string(forKey: "hfToken") == nil)
        print("PASS successful token removal clears both plaintext domains")

        reset()
        AppRuntime.defaults.set("synthetic-current-legacy", forKey: "hfToken")
        precondition(HFToken.current(for: .klein9B) == "synthetic-current-legacy")
        precondition(AppRuntime.defaults.string(forKey: "hfToken") == nil)
        print("PASS successful migration removes plaintext from current preferences")

        reset()
        Memory.shared.canWrite = false
        FakeDefaults.standard.set("synthetic-legacy", forKey: "hfToken")
        precondition(HFToken.current(for: .klein9B) == "synthetic-legacy")
        precondition(Memory.shared.value == nil)
        precondition(FakeDefaults.standard.string(forKey: "hfToken") != nil)
        precondition(!AppRuntime.defaults.bool(forKey: "legacyCredentialHandled"))
        precondition(!HFToken.isStored("synthetic-legacy"))
        print("PASS failed migration preserves legacy input for retry and session use")

        reset()
        Memory.shared.value = Data("synthetic-stored".utf8)
        FakeDefaults.standard.set("synthetic-legacy", forKey: "hfToken")
        precondition(HFToken.current(for: .klein9B) == "synthetic-stored")
        precondition(FakeDefaults.standard.string(forKey: "hfToken") == nil)
        print("PASS preexisting Keychain value also clears legacy plaintext")
        Memory.shared.canDelete = false
        precondition(!HFToken.delete())
        precondition(Memory.shared.value != nil)
        print("PASS failed deletion returns failure and preserves stored input")
        Memory.shared.canDelete = true
        precondition(HFToken.delete())
        precondition(HFToken.delete())
        print("PASS successful and already-absent deletion return success")

        reset()
        FakeDefaults.standard.set("synthetic-legacy", forKey: "hfToken")
        AppRuntime.defaults.set("synthetic-current", forKey: "hfToken")
        precondition(HFToken.delete())
        precondition(FakeDefaults.standard.string(forKey: "hfToken") == nil)
        precondition(AppRuntime.defaults.string(forKey: "hfToken") == nil)
        precondition(HFToken.current(for: .klein9B) == nil)
        print("PASS removal without an existing Keychain entry clears both domains")

        reset()
        FakeDefaults.standard.set("synthetic-legacy", forKey: "hfToken")
        AppRuntime.defaults.set("synthetic-current", forKey: "hfToken")
        Memory.shared.canDelete = false
        precondition(!HFToken.delete())
        precondition(FakeDefaults.standard.string(forKey: "hfToken") != nil)
        precondition(AppRuntime.defaults.string(forKey: "hfToken") != nil)
        precondition(!AppRuntime.defaults.bool(forKey: "legacyCredentialHandled"))
        print("PASS failed deletion retains both legacy inputs for retry")

        reset()
        FakeDefaults.standard.canSynchronize = false
        precondition(!HFToken.save("synthetic-new"))
        precondition(Memory.shared.value != nil)
        precondition(!AppRuntime.defaults.bool(forKey: "legacyCredentialHandled"))
        FakeDefaults.standard.canSynchronize = true
        precondition(HFToken.current(for: .klein9B) == "synthetic-new")
        precondition(AppRuntime.defaults.bool(forKey: "legacyCredentialHandled"))
        print("PASS preferences failure is reported and cleanup retries")

        reset()
        precondition(!HFToken.isStored("synthetic-environment"))
        print("PASS badge requires matching stored credential; environment-only and failed migration stay unsaved")

        let resolver = HFCredentialResolver(environmentToken: "  synthetic-environment\n", read: { nil }, write: { _ in false }, erase: { false })
        precondition(resolver.current == "synthetic-environment")
        precondition(resolver.effectiveInput("synthetic-draft") == "synthetic-environment")
        precondition(!resolver.save("synthetic-draft") && !resolver.save(""))
        let fallback = HFCredentialResolver(environmentToken: " \n", read: { "  synthetic-stored\n" }, write: { $0 == "synthetic-new" }, erase: { true })
        precondition(fallback.current == "synthetic-stored")
        precondition(fallback.effectiveInput("  synthetic-draft\n") == "synthetic-draft")
        precondition(fallback.save("  synthetic-new\n") && fallback.save("  \n"))
        print("PASS resolver normalization, environment precedence, write/erase failure reporting")
        precondition(HFToken.current(for: .klein4B) == nil)
        print("PASS ungated tier receives no stored credential")
    }
}
