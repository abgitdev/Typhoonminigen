import Foundation
import Observation

/// Stable language identifiers are preferences, never translated record identities.
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system, en, es, de, it, fr, uk, hi, ru, ko
    case zhHans = "zh-Hans"
    case ja
    case ptBR = "pt-BR"

    var id: String { rawValue }
    static var supported: [Self] { allCases.filter { $0 != .system } }

    /// Endonyms keep the picker recognizable even after an accidental language change.
    var nativeName: String {
        switch self {
        case .system: L10n.tr("System language")
        case .en: "English"
        case .es: "Español"
        case .de: "Deutsch"
        case .it: "Italiano"
        case .fr: "Français"
        case .uk: "Українська"
        case .hi: "हिन्दी"
        case .ru: "Русский"
        case .ko: "한국어"
        case .zhHans: "简体中文"
        case .ja: "日本語"
        case .ptBR: "Português (Brasil)"
        }
    }

    static func resolve(preferredLanguages: [String]) -> Self {
        for preferred in preferredLanguages {
            let base = preferred.replacingOccurrences(of: "_", with: "-")
                .lowercased().split(separator: "-").first.map(String.init) ?? ""
            switch base {
            case "zh": return .zhHans
            case "pt": return .ptBR
            default:
                if let language = Self(rawValue: base), language != .system { return language }
            }
        }
        return .en
    }
}

/// L10n is also used by background services. Synchronized access keeps their lookup
/// safe while Observation tracks the same selection in every existing SwiftUI body.
/// No default preference domain is opened by standalone presentation checks.
final class LanguagePreferences: Observable, @unchecked Sendable {
    static let preferenceKey = "appearance.language"
    private let lock = NSRecursiveLock()
    private let observation = ObservationRegistrar()
    private var revision = 0
    private var defaults: UserDefaults?
    private var chosen: AppLanguage = .system
    private var systemLanguages: [String]
    private var systemLocaleIdentifier: String

    init(defaults: UserDefaults? = nil, preferredLanguages: [String] = Locale.preferredLanguages,
         systemLocaleIdentifier: String = Locale.current.identifier) {
        self.defaults = defaults
        self.systemLanguages = preferredLanguages
        self.systemLocaleIdentifier = systemLocaleIdentifier
        chosen = defaults?.string(forKey: Self.preferenceKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    var selection: AppLanguage {
        get {
            observation.access(self, keyPath: \.revision)
            lock.lock(); defer { lock.unlock() }; return chosen
        }
        set {
            lock.lock(); defer { lock.unlock() }
            guard newValue != chosen else { return }
            observation.withMutation(of: self, keyPath: \.revision) {
                chosen = newValue
                defaults?.set(newValue.rawValue, forKey: Self.preferenceKey)
                revision &+= 1
            }
        }
    }

    var resolvedLanguage: AppLanguage {
        snapshot.language
    }

    var snapshot: (language: AppLanguage, locale: Locale) {
        observation.access(self, keyPath: \.revision)
        lock.lock(); defer { lock.unlock() }
        return (chosen == .system ? AppLanguage.resolve(preferredLanguages: systemLanguages) : chosen,
                Locale(identifier: chosen == .system ? systemLocaleIdentifier : chosen.rawValue))
    }

    func configure(defaults: UserDefaults) {
        lock.lock(); defer { lock.unlock() }
        observation.withMutation(of: self, keyPath: \.revision) {
            self.defaults = defaults
            chosen = defaults.string(forKey: Self.preferenceKey).flatMap(AppLanguage.init(rawValue:)) ?? .system
            revision &+= 1
        }
    }

    func refreshSystemLocale(preferredLanguages: [String] = Locale.preferredLanguages,
                             identifier: String = Locale.current.identifier) {
        lock.lock(); defer { lock.unlock() }
        observation.withMutation(of: self, keyPath: \.revision) {
            systemLanguages = preferredLanguages
            systemLocaleIdentifier = identifier
            revision &+= 1
        }
    }
}

/// The only entry point for app-authored user-facing strings. Call with a literal,
/// never a prompt, identifier, filename or text returned by a model. Interpolated
/// values are inserted after lookup, so user data never becomes a translation key.
enum L10n {
    static let preferences = LanguagePreferences()
    static var locale: Locale { currentContext.locale }
    static func configure(defaults: UserDefaults) { preferences.configure(defaults: defaults) }
    static func message(_ value: Message) -> Message { value }

    /// Retain app-owned LocalizedError getters so a visible failure follows the
    /// selected language. Provider and operating-system errors keep their own text.
    struct ErrorMessage: Equatable, Sendable {
        private let id = UUID()
        let error: any Error
        var text: String { error.localizedDescription }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }
    static func error(_ value: any Error) -> ErrorMessage { ErrorMessage(error: value) }
    static func errorMessage(_ value: any Error) -> Message { Message(error: error(value)) }

    static func number<T: CVarArg>(_ value: T, specifier: String) -> String {
        String(format: specifier, locale: locale, value)
    }

    static func date(_ value: Date, date: Date.FormatStyle.DateStyle,
                     time: Date.FormatStyle.TimeStyle) -> String {
        value.formatted(Date.FormatStyle(date: date, time: time).locale(locale))
    }

    struct Message: ExpressibleByStringLiteral, ExpressibleByStringInterpolation, Equatable, Sendable {
        indirect enum Argument: Equatable, Sendable {
            case text(String)
            case number(Double, String)
            case trimmedNumber(Double, String)
            case message(Message)
            case error(ErrorMessage)
            func rendered(locale: Locale, translate: (Message) -> String) -> String {
                switch self {
                case .text(let text): return text
                case .number(let value, let specifier): return String(format: specifier, locale: locale, value)
                case .trimmedNumber(let value, let specifier):
                    var result = String(format: specifier, locale: locale, value)
                    let separator = locale.decimalSeparator ?? "."
                    if result.contains(separator) {
                        while result.hasSuffix("0") { result.removeLast() }
                        if result.hasSuffix(separator) { result.removeLast() }
                    }
                    return result
                case .message(let message): return translate(message)
                case .error(let error): return error.text
                }
            }
        }
        let key: String
        let arguments: [Argument]
        init(stringLiteral value: String) {
            key = Self.escape(value)
            arguments = []
        }
        init(stringInterpolation: StringInterpolation) {
            key = stringInterpolation.key
            arguments = stringInterpolation.arguments
        }
        fileprivate init(error: ErrorMessage) {
            key = "{0}"
            arguments = [.error(error)]
        }
        /// Byte-unit symbols are invariant; retain only their presentation number
        /// until lookup. This format contains no app-authored language words.
        static func byteSize(value: Double, decimals: Int, unit: String) -> Message {
            Message(key: "{0} " + Self.escape(unit),
                    arguments: [.trimmedNumber(value, "%.\(decimals)f")])
        }
        private init(key: String, arguments: [Argument]) { self.key = key; self.arguments = arguments }
        fileprivate static func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "{", with: "{{").replacingOccurrences(of: "}", with: "}}")
        }
        struct StringInterpolation: StringInterpolationProtocol {
            var key = ""
            var arguments: [Argument] = []
            init(literalCapacity: Int, interpolationCount: Int) {
                key.reserveCapacity(literalCapacity)
                arguments.reserveCapacity(interpolationCount)
            }
            mutating func appendLiteral(_ literal: String) { key += Message.escape(literal) }
            mutating func appendInterpolation<T>(_ value: T) {
                key += "{\(arguments.count)}"
                arguments.append(.text(String(describing: value)))
            }
            mutating func appendInterpolation(_ value: Message) {
                key += "{\(arguments.count)}"
                arguments.append(.message(value))
            }
            mutating func appendInterpolation(_ value: ErrorMessage) {
                key += "{\(arguments.count)}"
                arguments.append(.error(value))
            }
            mutating func appendInterpolation<T: CVarArg>(_ value: T, specifier: String) {
                // Keep floating presentation values until lookup, so stored action
                // messages also adopt the newly selected decimal separator.
                if let number = value as? Double {
                    key += "{\(arguments.count)}"; arguments.append(.number(number, specifier))
                } else if let number = value as? Float {
                    key += "{\(arguments.count)}"; arguments.append(.number(Double(number), specifier))
                } else {
                    appendInterpolation(String(format: specifier, locale: L10n.locale, value))
                }
            }
        }
    }

    static func tr(_ message: Message) -> String {
        translate(message, bundle: .module)
    }

    static func tr(_ messages: [Message], separator: String) -> String {
        let context = currentContext
        return messages.map { translate($0, bundle: .module, code: context.code, locale: context.locale) }
            .joined(separator: separator)
    }

    /// Display-only catalogue fields. Callers explicitly exclude custom items; the
    /// original labels, prompts and IDs stay intact for persistence and generation.
    static func catalogText(_ value: String) -> String {
        translate(Message(stringLiteral: value), bundle: .module)
    }

    /// Explicit bundle injection keeps localization checks independent of application
    /// startup, storage, model loading, user defaults and credentials.
    static func translate(_ message: Message, bundle: Bundle, languageCode: String? = nil) -> String {
        let context = currentContext
        let code = languageCode ?? context.code
        return translate(message, bundle: bundle, code: code, locale: context.locale)
    }

    private static func translate(_ message: Message, bundle: Bundle, code: String, locale: Locale) -> String {
        // LocalizedError.errorDescription is synchronous and can call L10n again.
        // Scope that nested lookup to the same context, restoring the previous
        // thread value on return; no process-wide preference is temporarily changed.
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[contextKey]
        dictionary[contextKey] = LookupContext(code: code, locale: locale)
        defer {
            if let previous { dictionary[contextKey] = previous }
            else { dictionary.removeObject(forKey: contextKey) }
        }
        let english = bundles.localizedBundle(code: "en", in: bundle) ?? bundle
        let selected = bundles.localizedBundle(code: code, in: bundle) ?? english
        let fallback = english.localizedString(forKey: message.key, value: message.key, table: "Localizable")
        let translated = selected.localizedString(forKey: message.key, value: fallback, table: "Localizable")
        let arguments = message.arguments.map {
            $0.rendered(locale: locale) { translate($0, bundle: bundle, code: code, locale: locale) }
        }
        return render(translated, arguments: arguments)
            ?? render(fallback, arguments: arguments)
            ?? render(message.key, arguments: arguments)
            ?? message.key
    }

    private static let contextKey = "Typhoonminigen.L10n.lookupContext"
    private final class LookupContext: NSObject {
        let code: String
        let locale: Locale
        init(code: String, locale: Locale) { self.code = code; self.locale = locale }
    }
    private static var currentContext: LookupContext {
        if let active = Thread.current.threadDictionary[contextKey] as? LookupContext { return active }
        let snapshot = preferences.snapshot
        return LookupContext(code: snapshot.language.rawValue, locale: snapshot.locale)
    }

    private static let bundles = LanguageBundles()
    private final class LanguageBundles: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [String: Bundle] = [:]
        func localizedBundle(code: String, in bundle: Bundle) -> Bundle? {
            // Only app-defined locale identifiers can become bundle paths.
            guard AppLanguage.supported.contains(where: { $0.rawValue == code }) else { return nil }
            let key = bundle.bundleURL.path + "#" + code
            lock.lock()
            let cached = cache[key]
            lock.unlock()
            if let cached { return cached }
            // SwiftPM can normalize locale folder casing (pt-br / zh-hans).
            // Support both spellings even on a case-sensitive filesystem.
            let resourceNames = code == code.lowercased() ? [code] : [code, code.lowercased()]
            let locations = resourceNames.flatMap { name in
                [bundle.resourceURL?.appendingPathComponent(name + ".lproj"),
                 bundle.resourceURL?.appendingPathComponent("Localization/" + name + ".lproj")]
            }
            guard let url = locations.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
                  let localized = Bundle(url: url) else { return nil }
            lock.lock(); cache[key] = localized; lock.unlock()
            return localized
        }
    }

    /// Single pass: braces in an argument are never interpreted as placeholders.
    /// A malformed translation falls back to the original message, never drops data.
    static func render(_ template: String, arguments: [String]) -> String? {
        var output = ""
        var index = template.startIndex
        var used = Set<Int>()
        while index < template.endIndex {
            let char = template[index]
            let next = template.index(after: index)
            if char == "{" {
                if next < template.endIndex, template[next] == "{" {
                    output.append("{"); index = template.index(after: next); continue
                }
                guard let end = template[next...].firstIndex(of: "}"),
                      let slot = Int(template[next..<end]), arguments.indices.contains(slot),
                      !used.contains(slot) else { return nil }
                output += arguments[slot]
                used.insert(slot)
                index = template.index(after: end)
            } else if char == "}" {
                guard next < template.endIndex, template[next] == "}" else { return nil }
                output.append("}"); index = template.index(after: next)
            } else {
                output.append(char); index = next
            }
        }
        return used.count == arguments.count ? output : nil
    }
}
