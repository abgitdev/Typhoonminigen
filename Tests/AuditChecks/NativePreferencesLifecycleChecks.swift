import Foundation
import Security
import AppKit

/// Only test-owned preferences use the native CFPreferences path. File locations
/// are explicit, while Security calls have a memory-only boundary in the source copy.
enum NativePreferencesFixture {
    static var legacyDomain: String {
        guard let domain = Bundle.main.bundleIdentifier, domain.hasPrefix("org.typhoon.isolated.") else {
            preconditionFailure("Native preferences check requires a disposable app identity.")
        }
        return domain
    }
    static var currentDomain: String { legacyDomain + ".storage3" }
    static var root: URL {
        guard let value = ProcessInfo.processInfo.environment["TYPHOON_TEST_ROOT"] else {
            preconditionFailure("Native preferences check requires explicit fixture paths.")
        }
        return URL(fileURLWithPath: value)
    }
}
final class CredentialMemory: @unchecked Sendable {
    static let shared = CredentialMemory()
    var value: Data?
    var canWrite = true
}
func FakeSecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus {
    guard CredentialMemory.shared.canWrite else { return errSecAuthFailed }
    guard CredentialMemory.shared.value != nil else { return errSecItemNotFound }
    CredentialMemory.shared.value = (attributes as NSDictionary)[kSecValueData] as? Data
    return errSecSuccess
}
func FakeSecItemAdd(_ attributes: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard CredentialMemory.shared.canWrite else { return errSecAuthFailed }
    CredentialMemory.shared.value = (attributes as NSDictionary)[kSecValueData] as? Data
    return errSecSuccess
}
func FakeSecItemDelete(_ query: CFDictionary) -> OSStatus {
    CredentialMemory.shared.value = nil
    return errSecSuccess
}
func FakeSecItemCopyMatching(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    guard let value = CredentialMemory.shared.value else { return errSecItemNotFound }
    output?.pointee = value as CFData
    return errSecSuccess
}

@main enum NativePreferencesLifecycleChecks {
    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: message, code: 1) }
    }
    static func noPlaintext() throws {
        for domain in [NativePreferencesFixture.legacyDomain, NativePreferencesFixture.currentDomain] {
            try require(UserDefaults.standard.persistentDomain(forName: domain)?[HFToken.userDefaultsKey] == nil,
                        "Plaintext credential survived in a fixture domain")
        }
    }
    @MainActor static func run() throws {
        try require(!AppRuntime.isIsolated, "Native preferences branch was not exercised")
        try require(AppRuntime.legacyDefaults === UserDefaults.standard, "Legacy store is not standard")
        let legacy = NativePreferencesFixture.legacyDomain, current = NativePreferencesFixture.currentDomain
        if ProcessInfo.processInfo.environment["TYPHOON_NATIVE_PREFERENCES_PHASE"] == "relaunch" {
            for domain in [legacy, current] {
                try require(UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty != false,
                            "Fixture settings survived process restart")
            }
            try require(HFToken.current(for: .klein9B) == nil, "Credential survived fixture reset")
            try Data("passed".utf8).write(to: NativePreferencesFixture.root.appendingPathComponent("native-defaults-passed"))
            print("PASS launched app restart sees both native preference domains empty")
            return
        }
        var completed = false
        defer { if !completed {
            UserDefaults.standard.removePersistentDomain(forName: legacy)
            UserDefaults.standard.removePersistentDomain(forName: current)
            _ = UserDefaults.standard.synchronize()
        } }
        try AppRuntime.prepare()
        AppPaths.bootstrap()
        AppRuntime.legacyDefaults.set("synthetic-migration", forKey: HFToken.userDefaultsKey)
        try require(AppRuntime.legacyDefaults.synchronize(), "Fixture legacy write failed")
        try require(HFToken.current(for: .klein9B) == "synthetic-migration", "Native legacy migration failed")
        try noPlaintext()
        print("PASS launched app resolves legacy credential and removes plaintext")

        AppRuntime.legacyDefaults.set("synthetic-leftover", forKey: HFToken.userDefaultsKey)
        AppRuntime.defaults.set("synthetic-leftover", forKey: HFToken.userDefaultsKey)
        try require(HFToken.save("synthetic-replacement"), "Native credential save failed")
        try noPlaintext()
        AppRuntime.legacyDefaults.set("synthetic-leftover", forKey: HFToken.userDefaultsKey)
        try require(HFToken.current(for: .klein9B) == "synthetic-replacement", "Stored credential resolution failed")
        try noPlaintext()
        print("PASS launched app save and stored-token resolution clean both native domains")

        AppRuntime.legacyDefaults.set("synthetic-leftover", forKey: HFToken.userDefaultsKey)
        AppRuntime.defaults.set("synthetic-leftover", forKey: HFToken.userDefaultsKey)
        try require(HFToken.delete(), "Native credential delete failed")
        try noPlaintext()
        try require(CredentialMemory.shared.value == nil && HFToken.current(for: .klein9B) == nil,
                    "Credential deletion did not finish")
        print("PASS launched app token deletion leaves no plaintext or retained credential")

        AppRuntime.defaults.removeObject(forKey: "legacyCredentialHandled")
        AppRuntime.legacyDefaults.set("synthetic-retry", forKey: HFToken.userDefaultsKey)
        CredentialMemory.shared.canWrite = false
        try require(HFToken.current(for: .klein9B) == "synthetic-retry", "Failed write lost session credential")
        try require(AppRuntime.legacyDefaults.string(forKey: HFToken.userDefaultsKey) != nil,
                    "Failed write discarded retry input")
        CredentialMemory.shared.canWrite = true
        _ = HFToken.current(for: .klein9B)
        try noPlaintext()

        for preferences in [AppRuntime.defaults, AppRuntime.legacyDefaults] {
            preferences.set("synthetic-setting", forKey: "fixture-unrelated-setting")
            try require(preferences.synchronize(), "Fixture settings write failed")
        }
        let report = MaintenanceService.removeAllData()
        try require(report.failures.isEmpty, "Production Remove all data reported failure")
        try require(CredentialMemory.shared.value == nil, "Remove all data retained credential")
        for domain in [legacy, current] {
            try require(UserDefaults.standard.persistentDomain(forName: domain)?.isEmpty != false,
                        "Remove all data retained native preferences")
        }
        try require(!FileManager.default.fileExists(atPath: AppPaths.appSupport.path)
                    && !FileManager.default.fileExists(atPath: AppPaths.legacySupport.path),
                    "Remove all data retained fixture application data")
        print("PASS production Remove all data clears both native domains and fixture files without a crash")
        completed = true // Relaunch must observe production persistence, without fixture cleanup.
    }
    @MainActor static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do { try run(); app.terminate(nil) }
            catch { print("FAIL native preferences lifecycle check"); exit(1) }
        }
        app.run()
    }
}
