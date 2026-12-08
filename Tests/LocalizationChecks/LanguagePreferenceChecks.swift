import Foundation
import Observation

extension Bundle {
    static let module = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[1]))!
}

private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.lock(); value = true; lock.unlock() }
    var changed: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private enum SyntheticFailure: LocalizedError {
    case check
    var errorDescription: String? { L10n.catalogText("Synthetic catalogue label") }
}

@main struct LanguagePreferenceChecks {
    static func main() throws {
        let file = URL(fileURLWithPath: CommandLine.arguments[2])
        let defaults = IsolatedPreferences(url: file)
        L10n.configure(defaults: defaults)
        let preferences = L10n.preferences
        if CommandLine.arguments[3] == "write" {
            defaults.set("synthetic {0} [trigger:7] 雨の街", forKey: "fixture.prompt")
            defaults.set(["queue-a", "queue-b"], forKey: "fixture.queue")
            preferences.selection = .ptBR
            print("PASS: language written to explicitly file-backed preferences")
            return
        }
        if CommandLine.arguments[3] == "read" {
            precondition(preferences.selection == .ptBR)
            precondition(L10n.catalogText("Synthetic catalogue label") == "catalogue:pt-BR")
            precondition(defaults.string(forKey: "fixture.prompt") == "synthetic {0} [trigger:7] 雨の街")
            precondition(defaults.stringArray(forKey: "fixture.queue") == ["queue-a", "queue-b"])
            print("PASS: language restored in a separate process; unrelated values retained")
            return
        }

        precondition(AppLanguage.supported.count == 12)
        precondition(L10n.render("{0}{0}", arguments: ["one"]) == nil)
        precondition(Set(AppLanguage.supported.map(\.rawValue)).count == 12)
        for (code, language) in [("en-US", AppLanguage.en), ("es-MX", .es), ("de_DE", .de),
                                 ("it-IT", .it), ("fr-CA", .fr), ("uk-UA", .uk), ("hi-IN", .hi),
                                 ("ru-RU", .ru), ("ko-KR", .ko), ("zh-Hans-CN", .zhHans),
                                 ("zh-Hant-TW", .zhHans), ("ja-JP", .ja), ("pt-PT", .ptBR), ("pt_BR", .ptBR)] {
            precondition(AppLanguage.resolve(preferredLanguages: [code]) == language)
        }
        precondition(AppLanguage.resolve(preferredLanguages: ["zz-ZZ", "ja-JP"]) == .ja)
        precondition(AppLanguage.resolve(preferredLanguages: []) == .en)
        precondition(AppLanguage.resolve(preferredLanguages: ["future-language"]) == .en)

        let payload = "{0} [trigger:7] 雨の街 Привет 100% %@"
        for language in AppLanguage.supported {
            preferences.selection = language
            precondition(LanguagePreferences(defaults: defaults).selection == language)
            precondition(preferences.resolvedLanguage == language)
            precondition(L10n.tr("Synthetic greeting \(payload)") == language.rawValue + ":" + payload)
            precondition(L10n.catalogText("Synthetic catalogue label") == "catalogue:" + language.rawValue)
            precondition(L10n.tr("Synthetic missing \(payload)") == "English only:" + payload)
            precondition(L10n.tr("Synthetic broken \(payload)") == "English fallback:" + payload)
            precondition(L10n.tr("Synthetic literal {0}") == language.rawValue + ":{0}")
        }

        preferences.selection = .en
        let observed = ChangeFlag()
        withObservationTracking {
            _ = L10n.tr("Synthetic greeting \(payload)")
        } onChange: { observed.mark() }
        preferences.selection = .ru
        precondition(observed.changed, "Existing view lookups must observe a language change")
        precondition(L10n.tr("Synthetic greeting \(payload)") == "ru:" + payload)
        preferences.selection = .de
        precondition(L10n.tr("Synthetic number \(1.25, specifier: "%.2f")").contains("1,25"))
        preferences.selection = .en
        precondition(L10n.tr("Synthetic number \(1.25, specifier: "%.2f")").contains("1.25"))
        let outcome = ActionMessage.ok(localized: "Synthetic number \(1.25, specifier: "%.2f")")
        let byteOutcome = ByteFormat.message(Int64(1_342_177_280))
        let word = L10n.message("Synthetic catalogue label")
        let nested = ActionMessage.ok(localized: "Synthetic greeting \(word)")
        let failure = ActionMessage.error(SyntheticFailure.check)
        let nestedFailure = ActionMessage.error(localized: "Synthetic greeting \(L10n.error(SyntheticFailure.check))")
        let generationFailure = L10n.errorMessage(SyntheticFailure.check)
        let joined = ActionMessage.ok(localizedParts: ["Synthetic greeting \(payload)", "Synthetic number \(1.25, specifier: "%.2f")"], separator: " / ")
        let storedFeedback = GenerationFeedback.localized("Synthetic greeting \(payload)")
        let storedChange = ChangeFlag()
        withObservationTracking { _ = outcome.text } onChange: { storedChange.mark() }
        preferences.selection = .de
        precondition(storedChange.changed && outcome.text.contains("1,25"))
        precondition(nested.text == "de:catalogue:de")
        precondition(failure.text == "catalogue:de" && nestedFailure.text == "de:catalogue:de")
        precondition(L10n.tr(generationFailure) == "catalogue:de")
        precondition(joined.text == "de:" + payload + " / de:1,25")
        precondition(storedFeedback.text(pendingCount: 2) == "de:" + payload)
        precondition(ByteFormat.string(Int64(1_342_177_280), locale: preferences.snapshot.locale) == "1,25 GB")
        precondition(L10n.tr(byteOutcome) == "1,25 GB")
        precondition(ByteFormat.string(Int64(1_342_177_280)) == "1.25 GB", "Stable export/log formatting changed")
        preferences.selection = .en
        precondition(outcome.text.contains("1.25"))
        precondition(L10n.tr(byteOutcome) == "1.25 GB")
        precondition(nested.text == "en:catalogue:en")
        precondition(failure.text == "catalogue:en" && nestedFailure.text == "en:catalogue:en")
        precondition(L10n.tr(generationFailure) == "catalogue:en")
        precondition(joined.text == "en:" + payload + " / en:1.25")
        let injected = L10n.translate("Synthetic greeting \(L10n.error(SyntheticFailure.check))",
                                      bundle: .module, languageCode: "ja")
        precondition(injected == "ja:catalogue:ja")
        precondition(preferences.selection == .en && L10n.catalogText("Synthetic catalogue label") == "catalogue:en",
                     "Nested lookup context must be restored without changing preferences")

        preferences.refreshSystemLocale(preferredLanguages: ["zz-ZZ", "uk-UA"], identifier: "uk-UA")
        preferences.selection = .system
        precondition(preferences.resolvedLanguage == .uk && preferences.snapshot.locale.identifier == "uk-UA")
        let systemChange = ChangeFlag()
        withObservationTracking { _ = L10n.catalogText("Synthetic catalogue label") }
            onChange: { systemChange.mark() }
        preferences.refreshSystemLocale(preferredLanguages: ["ja-JP"], identifier: "ja-JP")
        precondition(systemChange.changed && preferences.resolvedLanguage == .ja)

        defaults.set("future-language", forKey: LanguagePreferences.preferenceKey)
        let unknown = LanguagePreferences(defaults: defaults, preferredLanguages: ["ko-KR"])
        precondition(unknown.selection == .system && unknown.resolvedLanguage == .ko)
        precondition(defaults.string(forKey: LanguagePreferences.preferenceKey) == "future-language")

        DispatchQueue.concurrentPerform(iterations: 256) { index in
            preferences.selection = AppLanguage.supported[index % 12]
            let result = L10n.tr("Synthetic greeting \(payload)")
            precondition(result.hasSuffix(payload), "Concurrent lookup must preserve every argument")
            let number = L10n.tr("Synthetic number \(1.25, specifier: "%.2f")")
            let parts = number.split(separator: ":")
            precondition(parts.count == 2)
            let decimal = Locale(identifier: String(parts[0])).decimalSeparator ?? "."
            precondition(parts[1] == "1" + decimal + "25", "Language and number locale must come from the same snapshot")
            let failureParts = nestedFailure.text.split(separator: ":")
            precondition(failureParts.count == 3 && failureParts[0] == failureParts[2],
                         "Nested LocalizedError must use the prefix language snapshot")
        }
        precondition(defaults.string(forKey: "fixture.prompt") == "synthetic {0} [trigger:7] 雨の街")
        precondition(defaults.stringArray(forKey: "fixture.queue") == ["queue-a", "queue-b"])
        print("PASS: twelve languages, system resolution, unknown fallback, bundle lookup, safe interpolation, localized numbers, stored outcomes, live observation and concurrent access")
    }
}
