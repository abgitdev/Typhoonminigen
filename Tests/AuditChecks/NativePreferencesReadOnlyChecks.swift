import Foundation

// The complete production AppRuntime.swift is linked unchanged. These unrelated
// dependencies cannot access storage, and the probe never reads preference values.
enum L10n { static func tr(_ text: String) -> String { text } }
final class StorageFileLock {
    static func acquire(at: URL, wait: Bool) throws -> StorageFileLock {
        preconditionFailure("The read-only preferences probe must not open files.")
    }
}
@main enum NativePreferencesReadOnlyChecks {
    static func main() {
        precondition(!AppRuntime.isIsolated)
        switch CommandLine.arguments.last {
        case "legacy":
            precondition(Bundle.main.bundleIdentifier == "com.personal.typhoonminigen")
            precondition(AppRuntime.legacyDefaults === UserDefaults.standard)
        case "current":
            precondition(Bundle.main.bundleIdentifier == "com.personal.typhoonminigen.storage3")
            precondition(AppRuntime.defaults === UserDefaults.standard)
            precondition(AppRuntime.legacyDefaults !== UserDefaults.standard)
        default: preconditionFailure("Unknown read-only fixture mode.")
        }
        print("PASS native own-bundle preferences construction; no values read or written")
    }
}
